// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/governance/TimelockController.sol";

/**
 * @title SmartUSD GovernanceTimelock
 * @notice Enforces time-delayed execution for sensitive SmartUSD, Treasury, and AIController changes.
 * @dev Wraps OpenZeppelin TimelockController with explicit minimum delay bounds.
 */
contract GovernanceTimelock is TimelockController {
    uint256 public constant MIN_ALLOWED_DELAY = 60; // 60s minimum for testnet reproducibility

    constructor(
        uint256 minDelay,
        address[] memory proposers,
        address[] memory executors,
        address admin
    ) TimelockController(minDelay, proposers, executors, admin) {
        require(minDelay >= MIN_ALLOWED_DELAY, "Timelock: delay below minimum");
    }
}
