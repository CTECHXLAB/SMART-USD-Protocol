// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title Smart Governance (SGOV) V2
 * @notice Governance & reserve-funded staking vault for the SmartUSD algorithmic stablecoin.
 * @dev Staking rewards are strictly bounded by funded rewardReserve; emergencyUnstake() accrues
 *      exact pending rewards prior to forfeiture and preserves contract solvency.
 */
contract SGov is ERC20, AccessControl, Pausable, ReentrancyGuard {
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 public constant BURNER_ROLE = keccak256("BURNER_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant REWARD_DISTRIBUTOR_ROLE = keccak256("REWARD_DISTRIBUTOR_ROLE");

    uint256 public constant PRECISION = 1e18;
    uint256 public constant MAX_SUPPLY = 100_000_000e18;

    struct StakePosition {
        uint256 amount;
        uint256 rewardPerTokenPaid;
        uint256 rewards;
        uint256 stakedAt;
    }

    mapping(address => StakePosition) public stakes;
    uint256 public totalStaked;

    // Funded reward reserve accounting (no unbacked minting on claim)
    uint256 public rewardReserve;
    uint256 public totalForfeitedRewards;
    uint256 public rewardRatePerSecond;
    uint256 public periodFinish;
    uint256 public lastUpdateTime;
    uint256 public rewardPerTokenStored;

    event Staked(address indexed user, uint256 amount);
    event Unstaked(address indexed user, uint256 amount);
    event EmergencyUnstaked(address indexed user, uint256 amount, uint256 forfeitedRewards);
    event RewardNotified(uint256 rewardAmount, uint256 durationSeconds, uint256 rewardRate);
    event RewardClaimed(address indexed user, uint256 amount);

    constructor(address admin) ERC20("Smart Governance", "SGOV") {
        require(admin != address(0), "SGOV: zero admin");
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(PAUSER_ROLE, admin);
        _grantRole(REWARD_DISTRIBUTOR_ROLE, admin);
        lastUpdateTime = block.timestamp;
    }

    modifier updateReward(address account) {
        rewardPerTokenStored = rewardPerToken();
        lastUpdateTime = lastTimeRewardApplicable();
        if (account != address(0)) {
            stakes[account].rewards = earned(account);
            stakes[account].rewardPerTokenPaid = rewardPerTokenStored;
        }
        _;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        if (totalStaked == 0) {
            return rewardPerTokenStored;
        }
        uint256 elapsed = lastTimeRewardApplicable() - lastUpdateTime;
        return rewardPerTokenStored + ((elapsed * rewardRatePerSecond * PRECISION) / totalStaked);
    }

    function earned(address account) public view returns (uint256) {
        StakePosition memory pos = stakes[account];
        return ((pos.amount * (rewardPerToken() - pos.rewardPerTokenPaid)) / PRECISION) + pos.rewards;
    }

    function votingPower(address user) external view returns (uint256) {
        return balanceOf(user) + stakes[user].amount;
    }

    function solvencyCheck()
        external
        view
        returns (bool solvent, uint256 contractBalance, uint256 liabilities)
    {
        contractBalance = balanceOf(address(this));
        liabilities = totalStaked + rewardReserve;
        solvent = contractBalance >= liabilities;
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function mintReward(address to, uint256 amount) external onlyRole(MINTER_ROLE) whenNotPaused {
        require(to != address(0), "SGOV: zero recipient");
        require(totalSupply() + amount <= MAX_SUPPLY, "SGOV: max supply exceeded");
        _mint(to, amount);
    }

    function burnFromProtocol(address from, uint256 amount) external onlyRole(BURNER_ROLE) whenNotPaused {
        _burn(from, amount);
    }

    /**
     * @notice Fund staking rewards explicitly up-front within MAX_SUPPLY so claims never overdraw principal.
     */
    function notifyRewardAmount(uint256 rewardAmount, uint256 durationSeconds)
        external
        onlyRole(REWARD_DISTRIBUTOR_ROLE)
        updateReward(address(0))
    {
        require(rewardAmount > 0 && durationSeconds >= 1 hours, "SGOV: invalid reward params");
        require(totalSupply() + rewardAmount <= MAX_SUPPLY, "SGOV: max supply exceeded");

        _mint(address(this), rewardAmount);
        rewardReserve += rewardAmount;

        if (block.timestamp >= periodFinish) {
            rewardRatePerSecond = rewardAmount / durationSeconds;
        } else {
            uint256 remaining = periodFinish - block.timestamp;
            uint256 leftover = remaining * rewardRatePerSecond;
            rewardRatePerSecond = (rewardAmount + leftover) / durationSeconds;
        }
        require(rewardRatePerSecond > 0, "SGOV: zero reward rate");
        require(rewardRatePerSecond * durationSeconds <= rewardReserve, "SGOV: insufficient reserve");

        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp + durationSeconds;
        emit RewardNotified(rewardAmount, durationSeconds, rewardRatePerSecond);
    }

    function stake(uint256 amount) external nonReentrant whenNotPaused updateReward(msg.sender) {
        require(amount > 0, "SGOV: zero stake");
        require(balanceOf(msg.sender) >= amount, "SGOV: insufficient balance");

        stakes[msg.sender].amount += amount;
        stakes[msg.sender].stakedAt = block.timestamp;
        totalStaked += amount;

        _transfer(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function unstake(uint256 amount) external nonReentrant whenNotPaused updateReward(msg.sender) {
        require(amount > 0, "SGOV: zero unstake");
        require(stakes[msg.sender].amount >= amount, "SGOV: insufficient staked");

        stakes[msg.sender].amount -= amount;
        totalStaked -= amount;

        _transfer(address(this), msg.sender, amount);
        emit Unstaked(msg.sender, amount);
    }

    function claimReward() external nonReentrant whenNotPaused updateReward(msg.sender) {
        uint256 reward = stakes[msg.sender].rewards;
        require(reward > 0, "SGOV: no reward");
        require(reward <= rewardReserve, "SGOV: reward exceeds reserve");

        stakes[msg.sender].rewards = 0;
        rewardReserve -= reward;

        _transfer(address(this), msg.sender, reward);
        emit RewardClaimed(msg.sender, reward);
    }

    /**
     * @notice Allows principal withdrawal even when paused, updating accrued pending rewards
     *         before forfeiting them cleanly to rewardReserve to protect contract solvency.
     */
    function emergencyUnstake() external nonReentrant {
        rewardPerTokenStored = rewardPerToken();
        lastUpdateTime = lastTimeRewardApplicable();

        StakePosition storage pos = stakes[msg.sender];
        uint256 principal = pos.amount;
        require(principal > 0, "SGOV: nothing staked");

        uint256 forfeited =
            ((principal * (rewardPerTokenStored - pos.rewardPerTokenPaid)) / PRECISION) + pos.rewards;

        pos.amount = 0;
        pos.rewards = 0;
        pos.rewardPerTokenPaid = rewardPerTokenStored;
        totalStaked -= principal;
        totalForfeitedRewards += forfeited;

        _transfer(address(this), msg.sender, principal);
        emit EmergencyUnstaked(msg.sender, principal, forfeited);
    }
}
