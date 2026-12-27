// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/**
 * @title MockUSDC (LOCAL AUTOMATED TEST ONLY)
 * @notice Used strictly in local EVM unit tests to mimic Circle USDC (6 decimals).
 *         On Circle Arc Testnet, the real Circle USDC contract at
 *         0x3600000000000000000000000000000000000000 MUST be used instead.
 */
contract MockUSDC is ERC20 {
    constructor() ERC20("USD Coin (Local Test)", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
