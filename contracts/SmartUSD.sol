// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

interface ISGovToken {
    function mintReward(address to, uint256 amount) external;
    function burnFromProtocol(address from, uint256 amount) external;
}

interface IUSDCVault {
    function receiveCollateral(address from, uint256 amount) external;
    function releaseCollateral(address to, uint256 amount) external;
    function actualUsdcBalance() external view returns (uint256);
    function reserveDeficitActive() external view returns (bool);
}

interface IOracleAdapter {
    function getValidatedPrice()
        external
        view
        returns (
            uint256 priceE6,
            uint256 updatedAt,
            bool healthy,
            uint256 deviationBps,
            string memory reason
        );
}

/**
 * @title SmartUSD ($SUSD) V2 — Collateral-Accounted Algorithmic DeFi Stablecoin
 * @notice Settled against Circle USDC via Treasury.sol on Arc. Mathematically enforces the
 *         configured collateralization invariant across all minting routes, measures actual
 *         USDC inflows (rejecting fee-on-transfer assets), enforces slippage/deadline guards,
 *         reads authenticated oracle feeds, and isolates SGOV rewards with non-blocking emission.
 */
contract SmartUSD is ERC20, AccessControl, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant BURNER_ROLE = keccak256("BURNER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant CONTROLLER_ROLE = keccak256("CONTROLLER_ROLE");

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant MIN_COLLATERAL_RATIO_BPS = 10_500; // 105.00%
    uint256 public constant MAX_COLLATERAL_RATIO_BPS = 15_000; // 150.00%
    uint256 public constant MAX_FEE_BPS = 200; // 2.00% hard ceiling
    uint256 public constant USDC_TO_SUSD_SCALE = 1e12; // 6 decimals -> 18 decimals

    IERC20 public immutable usdc;
    IUSDCVault public treasury;
    ISGovToken public sgovToken;
    IOracleAdapter public oracleAdapter;

    uint256 public collateralRatioBps = 115_00; // 115.00% required collateral ratio
    uint256 public mintFeeBps = 10; // 0.10%
    uint256 public burnFeeBps = 30; // 0.30%
    uint256 public sgovRewardBps = 100; // 1.00% of gross mint
    uint256 public mintCap = 50_000_000e18;
    uint256 public singleMintMax = 1_000_000e18;
    uint256 public minMintUsdc = 1e6; // 1.00 USDC minimum
    bool public rewardsEnabled = true;

    uint256 public totalProtocolMinted;
    uint256 public totalProtocolBurned;

    event MintedWithUSDC(
        address indexed user,
        uint256 usdcDeposited,
        uint256 susdMinted,
        uint256 feeUsdc,
        uint256 sgovRewarded
    );
    event SGovRewardSkipped(address indexed user, uint256 intendedAmount);
    event RedeemedToUSDC(
        address indexed user,
        uint256 susdBurned,
        uint256 usdcReturned,
        uint256 feeUsdc
    );
    event CollateralRatioUpdated(uint256 oldBps, uint256 newBps, address indexed updater);
    event MintBoundsUpdated(uint256 newMintCap, uint256 newSingleMintMax, uint256 newMinMintUsdc);
    event FeesUpdated(uint256 mintFeeBps, uint256 burnFeeBps);
    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event SGovTokenUpdated(address indexed oldSGov, address indexed newSGov);
    event OracleAdapterUpdated(address indexed oldOracle, address indexed newOracle);
    event RewardsModeUpdated(bool enabled, uint256 sgovRewardBps);
    event PegStabilized(uint256 oraclePriceE6, uint256 newCollateralRatioBps, address indexed controller);

    constructor(address _usdc, address admin, address _treasury)
        ERC20("Smart USD", "SUSD")
    {
        require(_usdc != address(0), "SUSD: zero usdc");
        require(admin != address(0), "SUSD: zero admin");

        usdc = IERC20(_usdc);
        if (_treasury != address(0)) {
            treasury = IUSDCVault(_treasury);
        }

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(PAUSER_ROLE, admin);
        _grantRole(CONTROLLER_ROLE, admin);
    }

    function setTreasury(address _treasury) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_treasury != address(0), "SUSD: zero treasury");
        address prev = address(treasury);
        treasury = IUSDCVault(_treasury);
        emit TreasuryUpdated(prev, _treasury);
    }

    function setSGovToken(address _sgov) external onlyRole(DEFAULT_ADMIN_ROLE) {
        address prev = address(sgovToken);
        sgovToken = ISGovToken(_sgov);
        emit SGovTokenUpdated(prev, _sgov);
    }

    function setOracleAdapter(address _oracle) external onlyRole(DEFAULT_ADMIN_ROLE) {
        address prev = address(oracleAdapter);
        oracleAdapter = IOracleAdapter(_oracle);
        emit OracleAdapterUpdated(prev, _oracle);
    }

    function setRewardsConfig(bool _enabled, uint256 _sgovRewardBps)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(_sgovRewardBps <= 500, "SUSD: reward bps too high");
        rewardsEnabled = _enabled;
        sgovRewardBps = _sgovRewardBps;
        emit RewardsModeUpdated(_enabled, _sgovRewardBps);
    }

    function setCollateralRatioBps(uint256 newBps) external onlyRole(CONTROLLER_ROLE) {
        require(
            newBps >= MIN_COLLATERAL_RATIO_BPS && newBps <= MAX_COLLATERAL_RATIO_BPS,
            "SUSD: CR out of bounds"
        );
        uint256 oldBps = collateralRatioBps;
        collateralRatioBps = newBps;
        emit CollateralRatioUpdated(oldBps, newBps, msg.sender);
    }

    /**
     * @notice Algorithmic collateral ratio stabilizer reading exclusively from authenticated OracleAdapter.
     *         Tightens CR upward when peg trades below $1.00 and relaxes toward 115% at par.
     */
    function stabilizeFromOracle()
        external
        onlyRole(CONTROLLER_ROLE)
        whenNotPaused
        returns (uint256 newBps)
    {
        require(address(oracleAdapter) != address(0), "SUSD: oracle unset");
        (uint256 oraclePriceE6, , bool healthy, , ) = oracleAdapter.getValidatedPrice();
        require(healthy && oraclePriceE6 > 0, "SUSD: oracle unhealthy");

        uint256 pegE6 = 1_000_000;
        if (oraclePriceE6 >= pegE6) {
            uint256 premiumBps = ((oraclePriceE6 - pegE6) * 10_000) / pegE6;
            uint256 relaxed = 115_00 > premiumBps ? 115_00 - (premiumBps / 2) : MIN_COLLATERAL_RATIO_BPS;
            newBps = relaxed < MIN_COLLATERAL_RATIO_BPS ? MIN_COLLATERAL_RATIO_BPS : relaxed;
        } else {
            uint256 discountBps = ((pegE6 - oraclePriceE6) * 10_000) / pegE6;
            uint256 tightened = 115_00 + (discountBps * 2);
            newBps = tightened > MAX_COLLATERAL_RATIO_BPS ? MAX_COLLATERAL_RATIO_BPS : tightened;
        }
        uint256 oldBps = collateralRatioBps;
        collateralRatioBps = newBps;
        emit CollateralRatioUpdated(oldBps, newBps, msg.sender);
        emit PegStabilized(oraclePriceE6, newBps, msg.sender);
    }

    function eligibleReservesUsdc() public view returns (uint256) {
        if (address(treasury) == address(0)) return 0;
        return treasury.actualUsdcBalance();
    }

    /**
     * @notice Conservative ceiling-rounded USDC reserves required to satisfy collateralRatioBps
     *         against totalSupply() SUSD liabilities.
     */
    function requiredReserveUsdc() public view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return 0;
        uint256 denom = BPS_DENOMINATOR * USDC_TO_SUSD_SCALE;
        return ((supply * collateralRatioBps) + (denom - 1)) / denom;
    }

    /**
     * @notice Current actual collateral ratio in bps (returns type(uint256).max when supply == 0 and reserves > 0).
     */
    function collateralRatioActualBps() external view returns (uint256) {
        uint256 supply = totalSupply();
        uint256 reserves = eligibleReservesUsdc();
        if (supply == 0) {
            return reserves > 0 ? MAX_COLLATERAL_RATIO_BPS : 0;
        }
        return (reserves * USDC_TO_SUSD_SCALE * BPS_DENOMINATOR) / supply;
    }

    function _satisfiesCollateralRatio(
        uint256 reservesUsdc,
        uint256 susdSupply,
        uint256 targetCrBps
    ) internal pure returns (bool) {
        if (susdSupply == 0) return true;
        return reservesUsdc * USDC_TO_SUSD_SCALE * BPS_DENOMINATOR >= susdSupply * targetCrBps;
    }

    function _enforceMintRiskGuards(uint256 postMintReservesUsdc, uint256 postMintSupply)
        internal
        view
    {
        require(address(treasury) != address(0), "SUSD: treasury unset");
        require(!treasury.reserveDeficitActive(), "SUSD: reserve deficit freeze");
        if (address(oracleAdapter) != address(0)) {
            (, , bool healthy, , ) = oracleAdapter.getValidatedPrice();
            require(healthy, "SUSD: oracle unhealthy or frozen");
        }
        require(
            _satisfiesCollateralRatio(postMintReservesUsdc, postMintSupply, collateralRatioBps),
            "SUSD: insufficient collateral ratio"
        );
    }

    function quoteMint(uint256 usdcAmount)
        external
        view
        returns (uint256 susdNet, uint256 feeUsdc, uint256 sgovReward)
    {
        feeUsdc = (usdcAmount * mintFeeBps) / BPS_DENOMINATOR;
        uint256 netUsdc = usdcAmount - feeUsdc;
        susdNet = netUsdc * USDC_TO_SUSD_SCALE; // conservative floor rounding
        sgovReward = rewardsEnabled ? (susdNet * sgovRewardBps) / BPS_DENOMINATOR : 0;
    }

    function quoteRedeem(uint256 susdAmount)
        external
        view
        returns (uint256 usdcNet, uint256 feeUsdc)
    {
        uint256 usdcGross = susdAmount / USDC_TO_SUSD_SCALE; // conservative floor rounding
        feeUsdc = (usdcGross * burnFeeBps) / BPS_DENOMINATOR;
        usdcNet = usdcGross - feeUsdc;
    }

    function setMintBounds(
        uint256 newMintCap,
        uint256 newSingleMintMax,
        uint256 newMinMintUsdc
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(newSingleMintMax > 0 && newSingleMintMax <= newMintCap, "SUSD: invalid mint bounds");
        require(newMinMintUsdc >= 1e6, "SUSD: min mint below 1 USDC");
        mintCap = newMintCap;
        singleMintMax = newSingleMintMax;
        minMintUsdc = newMinMintUsdc;
        emit MintBoundsUpdated(newMintCap, newSingleMintMax, newMinMintUsdc);
    }

    function setFees(uint256 newMintFeeBps, uint256 newBurnFeeBps)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(newMintFeeBps <= MAX_FEE_BPS && newBurnFeeBps <= MAX_FEE_BPS, "SUSD: fee above max");
        mintFeeBps = newMintFeeBps;
        burnFeeBps = newBurnFeeBps;
        emit FeesUpdated(newMintFeeBps, newBurnFeeBps);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    /**
     * @notice Controlled privileged minting subject to identical CR invariant, reserve deficit,
     *         oracle health, and supply cap guards as user minting.
     */
    function mint(address to, uint256 amount) external onlyRole(MINTER_ROLE) whenNotPaused {
        require(to != address(0), "SUSD: mint to zero");
        require(amount > 0 && amount <= singleMintMax, "SUSD: invalid mint amount");
        uint256 postSupply = totalSupply() + amount;
        require(postSupply <= mintCap, "SUSD: mint cap exceeded");

        _enforceMintRiskGuards(eligibleReservesUsdc(), postSupply);

        totalProtocolMinted += amount;
        _mint(to, amount);
    }

    function burn(uint256 amount) external whenNotPaused {
        require(amount > 0, "SUSD: zero burn");
        totalProtocolBurned += amount;
        _burn(msg.sender, amount);
    }

    function burnFrom(address account, uint256 amount) external onlyRole(BURNER_ROLE) whenNotPaused {
        require(amount > 0, "SUSD: zero burn");
        totalProtocolBurned += amount;
        _burn(account, amount);
    }

    /**
     * @notice Deposit Circle USDC into Treasury and mint SUSD with balance-delta verification,
     *         post-mint collateral ratio invariant enforcement, slippage & deadline protection,
     *         and non-blocking SGOV reward emission.
     */
    function mintWithUSDC(
        uint256 usdcAmount,
        uint256 minSusdOut,
        uint256 deadline
    ) external nonReentrant whenNotPaused returns (uint256 susdNet) {
        require(block.timestamp <= deadline, "SUSD: deadline expired");
        require(address(treasury) != address(0), "SUSD: treasury unset");
        require(usdcAmount >= minMintUsdc, "SUSD: below min USDC");

        uint256 balanceBefore = usdc.balanceOf(address(treasury));
        usdc.safeTransferFrom(msg.sender, address(treasury), usdcAmount);
        uint256 balanceAfter = usdc.balanceOf(address(treasury));
        uint256 actualReceived = balanceAfter - balanceBefore;
        require(actualReceived == usdcAmount, "SUSD: fee-on-transfer unsupported");

        uint256 feeUsdc = (actualReceived * mintFeeBps) / BPS_DENOMINATOR;
        uint256 netUsdc = actualReceived - feeUsdc;
        susdNet = netUsdc * USDC_TO_SUSD_SCALE;

        require(susdNet > 0 && susdNet <= singleMintMax, "SUSD: exceeds single mint max");
        require(susdNet >= minSusdOut, "SUSD: slippage exceeded");

        uint256 postSupply = totalSupply() + susdNet;
        require(postSupply <= mintCap, "SUSD: mint cap reached");

        _enforceMintRiskGuards(balanceAfter, postSupply);

        treasury.receiveCollateral(msg.sender, actualReceived);
        totalProtocolMinted += susdNet;
        _mint(msg.sender, susdNet);

        uint256 sgovReward = rewardsEnabled ? (susdNet * sgovRewardBps) / BPS_DENOMINATOR : 0;
        uint256 sgovMintedActual = 0;
        if (address(sgovToken) != address(0) && sgovReward > 0) {
            try sgovToken.mintReward(msg.sender, sgovReward) {
                sgovMintedActual = sgovReward;
            } catch {
                emit SGovRewardSkipped(msg.sender, sgovReward);
            }
        }

        emit MintedWithUSDC(msg.sender, actualReceived, susdNet, feeUsdc, sgovMintedActual);
    }

    /**
     * @notice Burn SUSD and release Circle USDC from Treasury with slippage & deadline protection
     *         and strict burn-before-transfer ordering.
     */
    function redeemToUSDC(
        uint256 susdAmount,
        uint256 minUsdcOut,
        uint256 deadline
    ) external nonReentrant whenNotPaused returns (uint256 usdcNet) {
        require(block.timestamp <= deadline, "SUSD: deadline expired");
        require(address(treasury) != address(0), "SUSD: treasury unset");
        require(susdAmount >= USDC_TO_SUSD_SCALE, "SUSD: burn below 1 SUSD");

        uint256 usdcGross = susdAmount / USDC_TO_SUSD_SCALE;
        uint256 feeUsdc = (usdcGross * burnFeeBps) / BPS_DENOMINATOR;
        usdcNet = usdcGross - feeUsdc;
        require(usdcNet > 0 && usdcNet >= minUsdcOut, "SUSD: slippage exceeded");

        totalProtocolBurned += susdAmount;
        _burn(msg.sender, susdAmount);

        treasury.releaseCollateral(msg.sender, usdcNet);

        emit RedeemedToUSDC(msg.sender, susdAmount, usdcNet, feeUsdc);
    }
}
