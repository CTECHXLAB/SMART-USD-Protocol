// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IAccessControlMinimal {
    function DEFAULT_ADMIN_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function grantRole(bytes32 role, address account) external;
    function revokeRole(bytes32 role, address account) external;
}

interface ISmartUSDBootstrap is IAccessControlMinimal {
    function CONTROLLER_ROLE() external view returns (bytes32);
    function PAUSER_ROLE() external view returns (bytes32);
    function setSGovToken(address _sgov) external;
    function setOracleAdapter(address _oracle) external;
}

interface ISGovBootstrap is IAccessControlMinimal {
    function MINTER_ROLE() external view returns (bytes32);
    function BURNER_ROLE() external view returns (bytes32);
    function PAUSER_ROLE() external view returns (bytes32);
    function REWARD_DISTRIBUTOR_ROLE() external view returns (bytes32);
}

interface ITreasuryBootstrap is IAccessControlMinimal {
    function SETTLEMENT_ROLE() external view returns (bytes32);
    function OPERATOR_ROLE() external view returns (bytes32);
    function setSmartUSD(address _smartUSD) external;
}

interface IOracleBootstrap is IAccessControlMinimal {
    function ORACLE_ADMIN_ROLE() external view returns (bytes32);
}

interface IAIControllerBootstrap is IAccessControlMinimal {
    function registerAgent(
        address agent,
        bytes32 roleTag,
        uint256 maxActionUsdc,
        uint256 dailyLimitUsdc,
        bool requiresHumanApproval
    ) external;
    function setAgentPermission(address agent, uint8 actionType, bool allowed) external;
}

/**
 * @title SmartUSD V2 Atomic ProtocolBootstrapper
 * @notice Executes the entire Step 07 wiring, role grant, agent registration, GovernanceTimelock
 *         authority transfer, and temporary-admin revocation in a single atomic transaction so
 *         browser wallets only confirm 1 signature instead of 28 sequential popups.
 */
contract ProtocolBootstrapper {
    address public immutable deployer;
    bool public completed;

    event ProtocolWired(
        address indexed timelock,
        address indexed smartUSD,
        address indexed treasury,
        address oracleAdapter,
        address sgov,
        address aiController
    );

    constructor(address _deployer) {
        require(_deployer != address(0), "Bootstrap: zero deployer");
        deployer = _deployer;
    }

    function wireAndTransferAdmin(
        address timelockAddr,
        address oracleAddr,
        address sgovAddr,
        address treasuryAddr,
        address smartUsdAddr,
        address aiControllerAddr,
        address guardianAddr
    ) external {
        require(msg.sender == deployer, "Bootstrap: only deployer");
        require(!completed, "Bootstrap: already executed");
        require(
            timelockAddr != address(0) &&
                oracleAddr != address(0) &&
                sgovAddr != address(0) &&
                treasuryAddr != address(0) &&
                smartUsdAddr != address(0) &&
                aiControllerAddr != address(0) &&
                guardianAddr != address(0),
            "Bootstrap: zero address"
        );
        completed = true;

        ISmartUSDBootstrap smartUsd = ISmartUSDBootstrap(smartUsdAddr);
        ISGovBootstrap sgov = ISGovBootstrap(sgovAddr);
        ITreasuryBootstrap treasury = ITreasuryBootstrap(treasuryAddr);
        IOracleBootstrap oracle = IOracleBootstrap(oracleAddr);
        IAIControllerBootstrap aiController = IAIControllerBootstrap(aiControllerAddr);

        // 1. Wire bidirectional V2 contract links
        smartUsd.setSGovToken(sgovAddr);
        smartUsd.setOracleAdapter(oracleAddr);
        treasury.setSmartUSD(smartUsdAddr);

        // 2. Grant least-privilege runtime roles
        sgov.grantRole(sgov.MINTER_ROLE(), smartUsdAddr);
        sgov.grantRole(sgov.BURNER_ROLE(), smartUsdAddr);
        sgov.grantRole(sgov.PAUSER_ROLE(), guardianAddr);

        treasury.grantRole(treasury.SETTLEMENT_ROLE(), smartUsdAddr);
        treasury.grantRole(treasury.OPERATOR_ROLE(), aiControllerAddr);

        smartUsd.grantRole(smartUsd.CONTROLLER_ROLE(), aiControllerAddr);
        smartUsd.grantRole(smartUsd.PAUSER_ROLE(), aiControllerAddr);
        smartUsd.grantRole(smartUsd.PAUSER_ROLE(), guardianAddr);

        // 3. Register autonomous core agent & permissions (UPDATE_CR, REBALANCE_LIQUIDITY, TREASURY_ALLOCATION)
        aiController.registerAgent(
            guardianAddr,
            bytes32("AUTONOMOUS_CORE"),
            25_000e6,
            100_000e6,
            false
        );
        aiController.setAgentPermission(guardianAddr, 0, true);
        aiController.setAgentPermission(guardianAddr, 1, true);
        aiController.setAgentPermission(guardianAddr, 2, true);

        // 4. Transfer DEFAULT_ADMIN_ROLE & administrative privileges to GovernanceTimelock
        bytes32 defaultAdmin = smartUsd.DEFAULT_ADMIN_ROLE();
        oracle.grantRole(defaultAdmin, timelockAddr);
        sgov.grantRole(defaultAdmin, timelockAddr);
        treasury.grantRole(defaultAdmin, timelockAddr);
        smartUsd.grantRole(defaultAdmin, timelockAddr);
        aiController.grantRole(defaultAdmin, timelockAddr);

        oracle.grantRole(oracle.ORACLE_ADMIN_ROLE(), timelockAddr);
        sgov.grantRole(sgov.REWARD_DISTRIBUTOR_ROLE(), timelockAddr);

        // 5. Revoke all temporary bootstrapper privileges across all 5 contracts
        smartUsd.revokeRole(smartUsd.CONTROLLER_ROLE(), address(this));
        smartUsd.revokeRole(smartUsd.PAUSER_ROLE(), address(this));
        sgov.revokeRole(sgov.PAUSER_ROLE(), address(this));
        sgov.revokeRole(sgov.REWARD_DISTRIBUTOR_ROLE(), address(this));
        oracle.revokeRole(oracle.ORACLE_ADMIN_ROLE(), address(this));

        oracle.revokeRole(defaultAdmin, address(this));
        sgov.revokeRole(defaultAdmin, address(this));
        treasury.revokeRole(defaultAdmin, address(this));
        smartUsd.revokeRole(defaultAdmin, address(this));
        aiController.revokeRole(defaultAdmin, address(this));

        // 6. Verify clean ownership transfer on-chain
        require(
            oracle.hasRole(defaultAdmin, timelockAddr) &&
                sgov.hasRole(defaultAdmin, timelockAddr) &&
                treasury.hasRole(defaultAdmin, timelockAddr) &&
                smartUsd.hasRole(defaultAdmin, timelockAddr) &&
                aiController.hasRole(defaultAdmin, timelockAddr),
            "Bootstrap: timelock admin check failed"
        );
        require(
            !oracle.hasRole(defaultAdmin, address(this)) &&
                !sgov.hasRole(defaultAdmin, address(this)) &&
                !treasury.hasRole(defaultAdmin, address(this)) &&
                !smartUsd.hasRole(defaultAdmin, address(this)) &&
                !aiController.hasRole(defaultAdmin, address(this)),
            "Bootstrap: bootstrapper still admin"
        );

        emit ProtocolWired(
            timelockAddr,
            smartUsdAddr,
            treasuryAddr,
            oracleAddr,
            sgovAddr,
            aiControllerAddr
        );
    }
}
