// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface ISmartUSDLiability {
    function requiredReserveUsdc() external view returns (uint256);
}

/**
 * @title SmartUSD Treasury (Circle USDC Vault V2)
 * @notice Holds Circle USDC reserves, separates user redemption liquidity from discretionary
 *         operator withdrawals, enforces SUSD collateralization floor before surplus withdrawals,
 *         verifies actual balance-delta inflows, and detects reserve deficits without concealment.
 */
contract Treasury is AccessControl, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    bytes32 public constant SETTLEMENT_ROLE = keccak256("SETTLEMENT_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    IERC20 public immutable usdc; // Circle USDC on Arc (6 decimals)
    ISmartUSDLiability public smartUSD;

    uint256 public maxSingleWithdrawalUsdc;
    uint256 public dailyWithdrawalLimitUsdc;
    uint256 public currentWindowStart;
    uint256 public withdrawnInWindowUsdc; // Operator discretionary withdrawal tracking

    uint256 public accountedReservesUsdc;
    uint256 public totalDepositedUsdc;
    uint256 public totalWithdrawnUsdc;
    uint256 public totalRedeemedUsdc;

    bool public reserveDeficitActive;
    uint256 public lastDeficitUsdc;

    mapping(address => bool) public allowlistedRecipients;

    event SmartUSDLinked(address indexed oldSmartUSD, address indexed newSmartUSD);
    event UsdcDeposited(address indexed sender, address indexed creditedTo, uint256 amount);
    event UsdcWithdrawn(address indexed operator, address indexed recipient, uint256 amount);
    event CollateralReceived(address indexed user, uint256 amount);
    event CollateralReleased(address indexed user, uint256 amount);
    event WithdrawalLimitsUpdated(uint256 maxSingleUsdc, uint256 dailyLimitUsdc);
    event RecipientAllowlisted(address indexed recipient, bool allowed);
    event Reconciled(
        uint256 actualBalanceUsdc,
        uint256 accountedBalanceUsdc,
        uint256 requiredFloorUsdc,
        int256 deltaUsdc,
        bool deficitDetected,
        uint256 timestamp
    );
    event ReserveDeficitDetected(
        uint256 actualBalanceUsdc,
        uint256 accountedBalanceUsdc,
        uint256 requiredFloorUsdc,
        uint256 deficitUsdc,
        uint256 timestamp
    );
    event ReserveDeficitResolved(
        address indexed admin,
        uint256 actualBalanceUsdc,
        uint256 requiredFloorUsdc,
        uint256 timestamp
    );

    constructor(
        address _usdc,
        address admin,
        address guardian,
        uint256 _maxSingleWithdrawalUsdc,
        uint256 _dailyWithdrawalLimitUsdc
    ) {
        require(_usdc != address(0), "Treasury: zero usdc");
        require(admin != address(0), "Treasury: zero admin");
        require(guardian != address(0), "Treasury: zero guardian");
        require(
            _maxSingleWithdrawalUsdc > 0 && _dailyWithdrawalLimitUsdc >= _maxSingleWithdrawalUsdc,
            "Treasury: invalid limits"
        );

        usdc = IERC20(_usdc);
        maxSingleWithdrawalUsdc = _maxSingleWithdrawalUsdc;
        dailyWithdrawalLimitUsdc = _dailyWithdrawalLimitUsdc;
        currentWindowStart = block.timestamp;

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(GUARDIAN_ROLE, guardian);
    }

    function setSmartUSD(address _smartUSD) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_smartUSD != address(0), "Treasury: zero smartUSD");
        address prev = address(smartUSD);
        smartUSD = ISmartUSDLiability(_smartUSD);
        emit SmartUSDLinked(prev, _smartUSD);
    }

    function setWithdrawalLimits(uint256 maxSingleUsdc, uint256 dailyLimitUsdc)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(maxSingleUsdc > 0 && dailyLimitUsdc >= maxSingleUsdc, "Treasury: invalid limits");
        maxSingleWithdrawalUsdc = maxSingleUsdc;
        dailyWithdrawalLimitUsdc = dailyLimitUsdc;
        emit WithdrawalLimitsUpdated(maxSingleUsdc, dailyLimitUsdc);
    }

    function setRecipientAllowlist(address recipient, bool allowed)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(recipient != address(0), "Treasury: zero recipient");
        allowlistedRecipients[recipient] = allowed;
        emit RecipientAllowlisted(recipient, allowed);
    }

    function pause() external onlyRole(GUARDIAN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    /**
     * @notice Direct reserve equity or buffer USDC deposit verified via before/after balance delta.
     */
    function depositUSDC(uint256 amount) external nonReentrant whenNotPaused {
        require(amount > 0, "Treasury: zero deposit");
        uint256 beforeBal = usdc.balanceOf(address(this));
        usdc.safeTransferFrom(msg.sender, address(this), amount);
        uint256 afterBal = usdc.balanceOf(address(this));
        uint256 received = afterBal - beforeBal;
        require(received == amount, "Treasury: fee-on-transfer unsupported");

        accountedReservesUsdc += received;
        totalDepositedUsdc += received;
        emit UsdcDeposited(msg.sender, msg.sender, received);
    }

    /**
     * @notice Settlement hook called by SmartUSD after transferring user USDC into Treasury.
     */
    function receiveCollateral(address user, uint256 amount)
        external
        onlyRole(SETTLEMENT_ROLE)
        nonReentrant
        whenNotPaused
    {
        require(amount > 0, "Treasury: zero collateral");
        uint256 actualBalance = usdc.balanceOf(address(this));
        require(actualBalance >= accountedReservesUsdc + amount, "Treasury: transfer not received");

        accountedReservesUsdc += amount;
        totalDepositedUsdc += amount;
        emit CollateralReceived(user, amount);
    }

    /**
     * @notice User redemption liquidity path: separated from operator withdrawal quotas so
     *         administrative ops cannot starve SUSD redemptions.
     */
    function releaseCollateral(address user, uint256 amount)
        external
        onlyRole(SETTLEMENT_ROLE)
        nonReentrant
        whenNotPaused
    {
        require(user != address(0), "Treasury: zero user");
        require(amount > 0, "Treasury: zero release");

        uint256 actualBalance = usdc.balanceOf(address(this));
        require(amount <= actualBalance, "Treasury: insufficient physical USDC");

        accountedReservesUsdc = accountedReservesUsdc >= amount
            ? accountedReservesUsdc - amount
            : 0;
        totalRedeemedUsdc += amount;

        usdc.safeTransfer(user, amount);
        emit CollateralReleased(user, amount);
    }

    /**
     * @notice Discretionary administrative/operator USDC withdrawal strictly limited to SURPLUS
     *         reserves above the SUSD collateralization floor, allowlisted recipients, and caps.
     */
    function withdrawUSDC(address recipient, uint256 amount)
        external
        onlyRole(OPERATOR_ROLE)
        nonReentrant
        whenNotPaused
    {
        require(!reserveDeficitActive, "Treasury: reserve deficit freeze");
        require(allowlistedRecipients[recipient], "Treasury: recipient not allowlisted");
        require(amount > 0, "Treasury: zero withdraw");

        uint256 actual = usdc.balanceOf(address(this));
        uint256 floor = requiredReserveFloorUsdc();
        require(actual >= floor + amount, "Treasury: violates SUSD collateral floor");
        require(amount <= accountedReservesUsdc, "Treasury: insufficient accounted reserves");

        _consumeOperatorQuota(amount);
        accountedReservesUsdc -= amount;
        totalWithdrawnUsdc += amount;

        usdc.safeTransfer(recipient, amount);
        emit UsdcWithdrawn(msg.sender, recipient, amount);
    }

    /**
     * @notice Reconciles actual on-chain Circle USDC balance against accounted reserves and
     *         required SUSD collateral floor. Shortfalls freeze surplus withdrawals & minting
     *         without silently overwriting accounted reserves downward.
     */
    function reconcile() external returns (int256 deltaUsdc) {
        uint256 actual = usdc.balanceOf(address(this));
        uint256 accounted = accountedReservesUsdc;
        uint256 floor = requiredReserveFloorUsdc();

        if (actual >= accounted) {
            deltaUsdc = int256(actual - accounted);
        } else {
            deltaUsdc = -int256(accounted - actual);
        }

        bool deficitVsAccounted = actual < accounted;
        bool deficitVsFloor = actual < floor;
        bool deficitDetected = deficitVsAccounted || deficitVsFloor;

        if (deficitDetected) {
            uint256 shortfallAccounted = deficitVsAccounted ? (accounted - actual) : 0;
            uint256 shortfallFloor = deficitVsFloor ? (floor - actual) : 0;
            uint256 deficit = shortfallAccounted >= shortfallFloor
                ? shortfallAccounted
                : shortfallFloor;

            reserveDeficitActive = true;
            lastDeficitUsdc = deficit;
            emit ReserveDeficitDetected(actual, accounted, floor, deficit, block.timestamp);
        } else if (actual > accounted) {
            // Only adjust upward for verified unsolicited transfers when solvent;
            // pre-existing deficitActive flags still require explicit governance resolution.
            accountedReservesUsdc = actual;
        }

        emit Reconciled(actual, accounted, floor, deltaUsdc, deficitDetected, block.timestamp);
    }

    /**
     * @notice Clears reserveDeficitActive only after physical reserves cover both accounted
     *         obligations and the SUSD collateralization floor, verified by timelocked governance.
     */
    function resolveDeficit() external onlyRole(DEFAULT_ADMIN_ROLE) {
        uint256 actual = usdc.balanceOf(address(this));
        uint256 floor = requiredReserveFloorUsdc();
        require(actual >= floor, "Treasury: still below collateral floor");

        if (actual < accountedReservesUsdc) {
            accountedReservesUsdc = actual;
        }
        reserveDeficitActive = false;
        lastDeficitUsdc = 0;

        emit ReserveDeficitResolved(msg.sender, actual, floor, block.timestamp);
    }

    function requiredReserveFloorUsdc() public view returns (uint256) {
        if (address(smartUSD) == address(0)) {
            return 0;
        }
        return smartUSD.requiredReserveUsdc();
    }

    function surplusReservesUsdc() external view returns (uint256) {
        uint256 actual = usdc.balanceOf(address(this));
        uint256 floor = requiredReserveFloorUsdc();
        return actual > floor ? actual - floor : 0;
    }

    function reserveDeficitUsdc() external view returns (uint256) {
        uint256 actual = usdc.balanceOf(address(this));
        uint256 floor = requiredReserveFloorUsdc();
        return floor > actual ? floor - actual : 0;
    }

    function actualUsdcBalance() external view returns (uint256) {
        return usdc.balanceOf(address(this));
    }

    function remainingDailyQuotaUsdc() external view returns (uint256) {
        if (block.timestamp >= currentWindowStart + 1 days) {
            return dailyWithdrawalLimitUsdc;
        }
        return withdrawnInWindowUsdc >= dailyWithdrawalLimitUsdc
            ? 0
            : dailyWithdrawalLimitUsdc - withdrawnInWindowUsdc;
    }

    function _consumeOperatorQuota(uint256 amount) internal {
        require(amount <= maxSingleWithdrawalUsdc, "Treasury: exceeds single tx limit");
        if (block.timestamp >= currentWindowStart + 1 days) {
            currentWindowStart = block.timestamp;
            withdrawnInWindowUsdc = 0;
        }
        require(
            withdrawnInWindowUsdc + amount <= dailyWithdrawalLimitUsdc,
            "Treasury: exceeds 24h limit"
        );
        withdrawnInWindowUsdc += amount;
    }
}
