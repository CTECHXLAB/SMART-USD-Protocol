// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

interface IAggregatorV3 {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );
}

/**
 * @title SmartUSD OracleAdapter
 * @notice Authenticated price-risk adapter for SUSD/USDC valuation (normalized to 1e6 USD units).
 *         Supports Chainlink-compatible on-chain feeds and ECDSA-signed oracle attestations with
 *         staleness bounds, monotonic nonce replay protection, jump-deviation circuit breakers,
 *         and fail-closed behavior during feed outages or compromise.
 */
contract OracleAdapter is AccessControl {
    using ECDSA for bytes32;
    using MessageHashUtils for bytes32;

    bytes32 public constant ORACLE_ADMIN_ROLE = keccak256("ORACLE_ADMIN_ROLE");
    bytes32 public constant ORACLE_SIGNER_ROLE = keccak256("ORACLE_SIGNER_ROLE");
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    uint256 public constant PEG_E6 = 1_000_000;
    uint256 public constant BPS_DENOMINATOR = 10_000;

    IAggregatorV3 public aggregatorFeed;

    uint256 public latestPriceE6;
    uint256 public latestUpdatedAt;
    uint256 public latestNonce;

    uint256 public maxStalenessSeconds = 900; // 15 minutes
    uint256 public depegAlertBps = 50; // 0.50%
    uint256 public criticalDepegBps = 300; // 3.00%
    uint256 public maxJumpBps = 500; // 5.00% max single-update jump before circuit breaker trips

    bool public circuitBreakerTripped;
    string public lastFailureReason;

    event OraclePriceUpdated(
        uint256 priceE6,
        uint256 observedAt,
        uint256 nonce,
        address indexed signer
    );
    event AggregatorFeedUpdated(address indexed oldFeed, address indexed newFeed);
    event OracleParamsUpdated(
        uint256 maxStalenessSeconds,
        uint256 depegAlertBps,
        uint256 criticalDepegBps,
        uint256 maxJumpBps
    );
    event CircuitBreakerTripped(string reason, uint256 candidatePriceE6, address indexed actor);
    event CircuitBreakerReset(address indexed admin, uint256 timestamp);

    constructor(address admin, address guardian, address initialSigner) {
        require(admin != address(0), "Oracle: zero admin");
        require(guardian != address(0), "Oracle: zero guardian");
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ORACLE_ADMIN_ROLE, admin);
        _grantRole(GUARDIAN_ROLE, guardian);
        if (initialSigner != address(0)) {
            _grantRole(ORACLE_SIGNER_ROLE, initialSigner);
        }
    }

    function setAggregatorFeed(address _feed) external onlyRole(ORACLE_ADMIN_ROLE) {
        address old = address(aggregatorFeed);
        aggregatorFeed = IAggregatorV3(_feed);
        emit AggregatorFeedUpdated(old, _feed);
    }

    function setOracleParams(
        uint256 _maxStalenessSeconds,
        uint256 _depegAlertBps,
        uint256 _criticalDepegBps,
        uint256 _maxJumpBps
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_maxStalenessSeconds >= 60 && _maxStalenessSeconds <= 86400, "Oracle: invalid staleness");
        require(
            _depegAlertBps > 0 && _depegAlertBps < _criticalDepegBps && _criticalDepegBps <= 2_000,
            "Oracle: invalid depeg bps"
        );
        require(_maxJumpBps >= 50 && _maxJumpBps <= 2_500, "Oracle: invalid jump bps");
        maxStalenessSeconds = _maxStalenessSeconds;
        depegAlertBps = _depegAlertBps;
        criticalDepegBps = _criticalDepegBps;
        maxJumpBps = _maxJumpBps;
        emit OracleParamsUpdated(_maxStalenessSeconds, _depegAlertBps, _criticalDepegBps, _maxJumpBps);
    }

    function tripCircuitBreaker(string calldata reason) external onlyRole(GUARDIAN_ROLE) {
        circuitBreakerTripped = true;
        lastFailureReason = reason;
        emit CircuitBreakerTripped(reason, latestPriceE6, msg.sender);
    }

    function resetCircuitBreaker() external onlyRole(DEFAULT_ADMIN_ROLE) {
        circuitBreakerTripped = false;
        lastFailureReason = "";
        emit CircuitBreakerReset(msg.sender, block.timestamp);
    }

    /**
     * @notice Direct authenticated push from an authorized ORACLE_SIGNER_ROLE account.
     */
    function submitOraclePrice(uint256 priceE6, uint256 observedAt)
        external
        onlyRole(ORACLE_SIGNER_ROLE)
    {
        _applySignedReport(priceE6, observedAt, latestNonce + 1, msg.sender);
    }

    /**
     * @notice Permissionless submission of an EIP-191 ECDSA-signed oracle attestation.
     */
    function submitSignedPrice(
        uint256 priceE6,
        uint256 observedAt,
        uint256 nonce,
        bytes calldata signature
    ) external {
        require(nonce == latestNonce + 1, "Oracle: invalid nonce");
        bytes32 digest = keccak256(
            abi.encodePacked(address(this), block.chainid, priceE6, observedAt, nonce)
        ).toEthSignedMessageHash();
        address recovered = digest.recover(signature);
        require(hasRole(ORACLE_SIGNER_ROLE, recovered), "Oracle: unauthorized signer");

        _applySignedReport(priceE6, observedAt, nonce, recovered);
    }

    function _applySignedReport(
        uint256 priceE6,
        uint256 observedAt,
        uint256 nonce,
        address signer
    ) internal {
        require(!circuitBreakerTripped, "Oracle: circuit breaker active");
        require(priceE6 > 0, "Oracle: zero price");
        require(observedAt > 0 && observedAt <= block.timestamp, "Oracle: future or zero timestamp");
        require(observedAt >= latestUpdatedAt, "Oracle: out-of-order report");
        require(block.timestamp - observedAt <= maxStalenessSeconds, "Oracle: report already stale");

        if (latestPriceE6 > 0) {
            uint256 diff = priceE6 >= latestPriceE6
                ? priceE6 - latestPriceE6
                : latestPriceE6 - priceE6;
            uint256 jumpBps = (diff * BPS_DENOMINATOR) / latestPriceE6;
            if (jumpBps > maxJumpBps) {
                circuitBreakerTripped = true;
                lastFailureReason = "MAX_JUMP_EXCEEDED";
                emit CircuitBreakerTripped("MAX_JUMP_EXCEEDED", priceE6, signer);
                return;
            }
        }

        latestPriceE6 = priceE6;
        latestUpdatedAt = observedAt;
        latestNonce = nonce;

        emit OraclePriceUpdated(priceE6, observedAt, nonce, signer);
    }

    /**
     * @notice Returns validated SUSD/USDC price normalized to 1e6 USD precision and fail-closed health flag.
     */
    function getValidatedPrice()
        external
        view
        returns (
            uint256 priceE6,
            uint256 updatedAt,
            bool healthy,
            uint256 deviationBps,
            string memory reason
        )
    {
        if (circuitBreakerTripped) {
            return (latestPriceE6, latestUpdatedAt, false, 10_000, "CIRCUIT_BREAKER_TRIPPED");
        }

        if (address(aggregatorFeed) != address(0)) {
            return _readAggregatorFeed();
        }

        priceE6 = latestPriceE6;
        updatedAt = latestUpdatedAt;

        if (priceE6 == 0 || updatedAt == 0) {
            return (0, 0, false, 10_000, "NO_ORACLE_REPORT");
        }
        if (updatedAt > block.timestamp || block.timestamp - updatedAt > maxStalenessSeconds) {
            return (priceE6, updatedAt, false, 0, "STALE_ORACLE");
        }

        uint256 diff = priceE6 >= PEG_E6 ? priceE6 - PEG_E6 : PEG_E6 - priceE6;
        deviationBps = (diff * BPS_DENOMINATOR) / PEG_E6;
        if (deviationBps >= criticalDepegBps) {
            return (priceE6, updatedAt, false, deviationBps, "CRITICAL_DEPEG");
        }
        if (deviationBps >= depegAlertBps) {
            return (priceE6, updatedAt, true, deviationBps, "DEPEG_ALERT");
        }
        return (priceE6, updatedAt, true, deviationBps, "NOMINAL");
    }

    function _readAggregatorFeed()
        internal
        view
        returns (
            uint256 priceE6,
            uint256 updatedAt,
            bool healthy,
            uint256 deviationBps,
            string memory reason
        )
    {
        try aggregatorFeed.decimals() returns (uint8 feedDecimals) {
            try aggregatorFeed.latestRoundData() returns (
                uint80 roundId,
                int256 answer,
                uint256,
                uint256 feedUpdatedAt,
                uint80 answeredInRound
            ) {
                if (answer <= 0 || feedUpdatedAt == 0 || answeredInRound < roundId) {
                    return (0, feedUpdatedAt, false, 10_000, "INVALID_FEED_ROUND");
                }
                uint256 raw = uint256(answer);
                if (feedDecimals > 6) {
                    priceE6 = raw / (10 ** (feedDecimals - 6));
                } else if (feedDecimals < 6) {
                    priceE6 = raw * (10 ** (6 - feedDecimals));
                } else {
                    priceE6 = raw;
                }
                if (priceE6 == 0) {
                    return (0, feedUpdatedAt, false, 10_000, "NORMALIZED_ZERO_PRICE");
                }
                if (
                    feedUpdatedAt > block.timestamp ||
                    block.timestamp - feedUpdatedAt > maxStalenessSeconds
                ) {
                    return (priceE6, feedUpdatedAt, false, 0, "STALE_ORACLE");
                }

                uint256 diff = priceE6 >= PEG_E6 ? priceE6 - PEG_E6 : PEG_E6 - priceE6;
                deviationBps = (diff * BPS_DENOMINATOR) / PEG_E6;
                if (deviationBps >= criticalDepegBps) {
                    return (priceE6, feedUpdatedAt, false, deviationBps, "CRITICAL_DEPEG");
                }
                if (deviationBps >= depegAlertBps) {
                    return (priceE6, feedUpdatedAt, true, deviationBps, "DEPEG_ALERT");
                }
                return (priceE6, feedUpdatedAt, true, deviationBps, "NOMINAL");
            } catch {
                return (0, 0, false, 10_000, "FEED_CALL_REVERTED");
            }
        } catch {
            return (0, 0, false, 10_000, "FEED_DECIMALS_REVERTED");
        }
    }
}
