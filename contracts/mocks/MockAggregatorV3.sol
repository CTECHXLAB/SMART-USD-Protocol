// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title MockAggregatorV3 (LOCAL AUTOMATED TEST ONLY)
 * @notice Simulates a Chainlink-compatible AggregatorV3Interface feed for testing
 *         OracleAdapter decimal normalization, staleness, and round checks.
 */
contract MockAggregatorV3 {
    uint8 public immutable decimals;
    uint80 public roundId;
    int256 public answer;
    uint256 public updatedAt;
    uint80 public answeredInRound;

    constructor(uint8 _decimals, int256 _initialAnswer) {
        decimals = _decimals;
        roundId = 1;
        answer = _initialAnswer;
        updatedAt = block.timestamp;
        answeredInRound = 1;
    }

    function setRound(
        uint80 _roundId,
        int256 _answer,
        uint256 _updatedAt,
        uint80 _answeredInRound
    ) external {
        roundId = _roundId;
        answer = _answer;
        updatedAt = _updatedAt;
        answeredInRound = _answeredInRound;
    }

    function latestRoundData()
        external
        view
        returns (
            uint80,
            int256,
            uint256,
            uint256,
            uint80
        )
    {
        return (roundId, answer, updatedAt, updatedAt, answeredInRound);
    }
}
