// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @title MockFeeUSDC (LOCAL AUTOMATED TEST ONLY)
 * @notice Simulates a non-standard fee-on-transfer token (1% transfer fee) to verify
 *         SmartUSD and Treasury balance-delta rejection logic.
 */
contract MockFeeUSDC is ERC20 {
    constructor() ERC20("Fee USDC (Test Only)", "FUSDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(this), fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}
