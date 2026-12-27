// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";

interface ISmartUSDControl {
    function setCollateralRatioBps(uint256 newBps) external;
    function stabilizeFromOracle() external returns (uint256 newBps);
    function pause() external;
}

interface ITreasuryControl {
    function withdrawUSDC(address recipient, uint256 amount) external;
}

interface IOracleReader {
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
 * @title SmartUSD AIController V2
 * @notice On-chain policy gate for autonomous AI agents:
 *         - Reads exclusively from authenticated OracleAdapter (never trusts agent-supplied prices).
 *         - Enforces per-agent action allowlists, expiry, replay protection, and execution-boundary limits.
 *         - Enforces mandatory human/governance APPROVER_ROLE approval on high-risk actions
 *           (TREASURY_ALLOCATION, EMERGENCY_PAUSE, or notional above autonomous threshold).
 *         - Implements real execution logic for every ActionType without placeholders.
 */
contract AIController is AccessControl, Pausable {
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");
    bytes32 public constant APPROVER_ROLE = keccak256("APPROVER_ROLE");

    uint256 public constant PEG_E6 = 1_000_000;

    enum ActionType {
        UPDATE_CR,
        REBALANCE_LIQUIDITY,
        TREASURY_ALLOCATION,
        EMERGENCY_PAUSE
    }

    struct AgentConfig {
        bool registered;
        bool active;
        bytes32 roleTag;
        uint256 maxActionUsdc;
        uint256 dailyLimitUsdc;
        uint256 dailyUsedUsdc;
        uint256 windowStart;
        bool requiresHumanApproval;
        mapping(ActionType => bool) allowedActions;
    }

    struct ProposedAction {
        uint256 id;
        address agent;
        ActionType actionType;
        uint256 numericParam; // e.g., CR bps
        uint256 usdcNotional; // 6-decimal USDC notional bound checked at execution
        address targetRecipient; // used by TREASURY_ALLOCATION
        bytes32 rationaleHash;
        uint256 createdAt;
        uint256 expiry;
        bool approved;
        bool executed;
        bool rejected;
    }

    ISmartUSDControl public smartUSD;
    ITreasuryControl public treasury;
    IOracleReader public oracleAdapter;

    uint256 public autonomousNotionalThresholdUsdc = 25_000e6;
    uint256 public maxActionTtl = 1 days;

    uint256 public nextActionId = 1;
    mapping(address => AgentConfig) private _agents;
    mapping(uint256 => ProposedAction) public proposedActions;

    event AgentRegistered(
        address indexed agent,
        bytes32 roleTag,
        uint256 maxActionUsdc,
        uint256 dailyLimitUsdc,
        bool requiresHumanApproval
    );
    event AgentActionPermissionSet(address indexed agent, ActionType actionType, bool allowed);
    event AgentRevoked(address indexed agent, address indexed by);
    event ActionProposed(
        uint256 indexed actionId,
        address indexed agent,
        ActionType actionType,
        uint256 numericParam,
        uint256 usdcNotional,
        address targetRecipient,
        uint256 expiry,
        bytes32 rationaleHash
    );
    event ActionApproved(uint256 indexed actionId, address indexed approver);
    event ActionRejected(uint256 indexed actionId, address indexed approver);
    event ActionExecuted(
        uint256 indexed actionId,
        address indexed executor,
        ActionType actionType,
        uint256 usdcNotional
    );
    event OracleGuardTriggered(uint256 priceE6, uint256 deviationBps, string reason);
    event EmergencyShutdown(address indexed guardian, uint256 timestamp);

    constructor(
        address admin,
        address guardian,
        address approver,
        address _smartUSD,
        address _treasury,
        address _oracleAdapter
    ) {
        require(admin != address(0) && guardian != address(0) && approver != address(0), "AI: zero role");
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(GUARDIAN_ROLE, guardian);
        _grantRole(APPROVER_ROLE, approver);
        smartUSD = ISmartUSDControl(_smartUSD);
        treasury = ITreasuryControl(_treasury);
        oracleAdapter = IOracleReader(_oracleAdapter);
    }

    function setProtocolBindings(
        address _smartUSD,
        address _treasury,
        address _oracleAdapter
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_smartUSD != address(0) && _treasury != address(0) && _oracleAdapter != address(0), "AI: zero binding");
        smartUSD = ISmartUSDControl(_smartUSD);
        treasury = ITreasuryControl(_treasury);
        oracleAdapter = IOracleReader(_oracleAdapter);
    }

    function setAutonomousGuardrails(uint256 _thresholdUsdc, uint256 _maxActionTtl)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(_maxActionTtl >= 60 && _maxActionTtl <= 7 days, "AI: invalid TTL");
        autonomousNotionalThresholdUsdc = _thresholdUsdc;
        maxActionTtl = _maxActionTtl;
    }

    function registerAgent(
        address agent,
        bytes32 roleTag,
        uint256 maxActionUsdc,
        uint256 dailyLimitUsdc,
        bool requiresHumanApproval
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(agent != address(0), "AI: zero agent");
        require(dailyLimitUsdc >= maxActionUsdc, "AI: invalid limits");

        AgentConfig storage cfg = _agents[agent];
        cfg.registered = true;
        cfg.active = true;
        cfg.roleTag = roleTag;
        cfg.maxActionUsdc = maxActionUsdc;
        cfg.dailyLimitUsdc = dailyLimitUsdc;
        cfg.windowStart = block.timestamp;
        cfg.requiresHumanApproval = requiresHumanApproval;

        emit AgentRegistered(agent, roleTag, maxActionUsdc, dailyLimitUsdc, requiresHumanApproval);
    }

    function setAgentPermission(address agent, ActionType actionType, bool allowed)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(_agents[agent].registered, "AI: unknown agent");
        _agents[agent].allowedActions[actionType] = allowed;
        emit AgentActionPermissionSet(agent, actionType, allowed);
    }

    function setAgentApprovalMode(address agent, bool requiresHumanApproval)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        require(_agents[agent].registered, "AI: unknown agent");
        _agents[agent].requiresHumanApproval = requiresHumanApproval;
        emit AgentRegistered(
            agent,
            _agents[agent].roleTag,
            _agents[agent].maxActionUsdc,
            _agents[agent].dailyLimitUsdc,
            requiresHumanApproval
        );
    }

    function revokeAgent(address agent) external onlyRole(GUARDIAN_ROLE) {
        require(_agents[agent].registered, "AI: unknown agent");
        _agents[agent].active = false;
        emit AgentRevoked(agent, msg.sender);
    }

    function triggerEmergencyShutdown() external onlyRole(GUARDIAN_ROLE) {
        _pause();
        if (address(smartUSD) != address(0)) {
            try smartUSD.pause() {} catch {}
        }
        emit EmergencyShutdown(msg.sender, block.timestamp);
    }

    function resumeController() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function getAgentStatus(address agent)
        external
        view
        returns (
            bool registered,
            bool active,
            bytes32 roleTag,
            uint256 maxActionUsdc,
            uint256 dailyLimitUsdc,
            uint256 dailyUsedUsdc,
            bool requiresHumanApproval
        )
    {
        AgentConfig storage cfg = _agents[agent];
        return (
            cfg.registered,
            cfg.active,
            cfg.roleTag,
            cfg.maxActionUsdc,
            cfg.dailyLimitUsdc,
            cfg.dailyUsedUsdc,
            cfg.requiresHumanApproval
        );
    }

    function isActionAllowed(address agent, ActionType actionType) external view returns (bool) {
        return _agents[agent].active && _agents[agent].allowedActions[actionType];
    }

    function isHighRiskAction(ActionType actionType, uint256 usdcNotional)
        public
        view
        returns (bool)
    {
        if (
            actionType == ActionType.TREASURY_ALLOCATION ||
            actionType == ActionType.EMERGENCY_PAUSE
        ) {
            return true;
        }
        return usdcNotional > autonomousNotionalThresholdUsdc;
    }

    /**
     * @notice Authorized agent submits an action proposal. Authenticated oracle health is checked
     *         via OracleAdapter (agents cannot pass self-certified price data).
     */
    function proposeAction(
        ActionType actionType,
        uint256 numericParam,
        uint256 usdcNotional,
        address targetRecipient,
        uint256 expiry,
        bytes32 rationaleHash
    ) external whenNotPaused returns (uint256 actionId) {
        AgentConfig storage cfg = _agents[msg.sender];
        require(cfg.registered && cfg.active, "AI: agent inactive or revoked");
        require(cfg.allowedActions[actionType], "AI: action not permitted");
        require(expiry > block.timestamp && expiry <= block.timestamp + maxActionTtl, "AI: invalid expiry");
        require(usdcNotional <= cfg.maxActionUsdc, "AI: exceeds per-action cap");

        if (actionType == ActionType.TREASURY_ALLOCATION) {
            require(targetRecipient != address(0) && usdcNotional > 0, "AI: invalid treasury params");
        }

        _validateOracleForProposal(actionType);

        bool needsApproval = cfg.requiresHumanApproval || isHighRiskAction(actionType, usdcNotional);

        actionId = nextActionId++;
        proposedActions[actionId] = ProposedAction({
            id: actionId,
            agent: msg.sender,
            actionType: actionType,
            numericParam: numericParam,
            usdcNotional: usdcNotional,
            targetRecipient: targetRecipient,
            rationaleHash: rationaleHash,
            createdAt: block.timestamp,
            expiry: expiry,
            approved: !needsApproval,
            executed: false,
            rejected: false
        });

        emit ActionProposed(
            actionId,
            msg.sender,
            actionType,
            numericParam,
            usdcNotional,
            targetRecipient,
            expiry,
            rationaleHash
        );
    }

    /**
     * @notice Bounded autonomous 1-step propose & execute for low-risk operational actions
     *         (requiresHumanApproval == false and !isHighRiskAction).
     */
    function proposeAndExecute(
        ActionType actionType,
        uint256 numericParam,
        uint256 usdcNotional,
        address targetRecipient,
        uint256 expiry,
        bytes32 rationaleHash
    ) external whenNotPaused returns (uint256 actionId) {
        AgentConfig storage cfg = _agents[msg.sender];
        require(cfg.registered && cfg.active, "AI: agent inactive or revoked");
        require(!cfg.requiresHumanApproval, "AI: human approval required");
        require(!isHighRiskAction(actionType, usdcNotional), "AI: high-risk requires approval");
        require(cfg.allowedActions[actionType], "AI: action not permitted");
        require(expiry > block.timestamp && expiry <= block.timestamp + maxActionTtl, "AI: invalid expiry");

        _validateOracleForProposal(actionType);

        actionId = nextActionId++;
        proposedActions[actionId] = ProposedAction({
            id: actionId,
            agent: msg.sender,
            actionType: actionType,
            numericParam: numericParam,
            usdcNotional: usdcNotional,
            targetRecipient: targetRecipient,
            rationaleHash: rationaleHash,
            createdAt: block.timestamp,
            expiry: expiry,
            approved: true,
            executed: false,
            rejected: false
        });

        emit ActionProposed(
            actionId,
            msg.sender,
            actionType,
            numericParam,
            usdcNotional,
            targetRecipient,
            expiry,
            rationaleHash
        );
        _executeInternal(actionId);
    }

    function approveAction(uint256 actionId) external onlyRole(APPROVER_ROLE) whenNotPaused {
        ProposedAction storage act = proposedActions[actionId];
        require(act.id != 0, "AI: missing action");
        require(!act.executed && !act.rejected, "AI: already finalized");
        require(block.timestamp <= act.expiry, "AI: action expired");
        act.approved = true;
        emit ActionApproved(actionId, msg.sender);
    }

    function rejectAction(uint256 actionId) external onlyRole(APPROVER_ROLE) {
        ProposedAction storage act = proposedActions[actionId];
        require(act.id != 0, "AI: missing action");
        require(!act.executed && !act.rejected, "AI: already finalized");
        act.rejected = true;
        emit ActionRejected(actionId, msg.sender);
    }

    function executeAction(uint256 actionId) external whenNotPaused {
        _executeInternal(actionId);
    }

    function _validateOracleForProposal(ActionType actionType) internal {
        if (actionType == ActionType.EMERGENCY_PAUSE) {
            return;
        }
        require(address(oracleAdapter) != address(0), "AI: oracle unset");
        (uint256 priceE6, , bool healthy, uint256 devBps, string memory reason) =
            oracleAdapter.getValidatedPrice();
        if (!healthy) {
            emit OracleGuardTriggered(priceE6, devBps, reason);
            revert(string.concat("AI: oracle guard ", reason));
        }
    }

    function _consumeAgentLimitAtExecution(address agentAddr, uint256 usdcNotional) internal {
        AgentConfig storage cfg = _agents[agentAddr];
        require(usdcNotional <= cfg.maxActionUsdc, "AI: exceeds per-action cap");
        if (block.timestamp >= cfg.windowStart + 1 days) {
            cfg.windowStart = block.timestamp;
            cfg.dailyUsedUsdc = 0;
        }
        require(cfg.dailyUsedUsdc + usdcNotional <= cfg.dailyLimitUsdc, "AI: exceeds daily cap");
        cfg.dailyUsedUsdc += usdcNotional;
    }

    function _executeInternal(uint256 actionId) internal {
        ProposedAction storage act = proposedActions[actionId];
        require(act.id != 0, "AI: missing action");
        require(act.approved && !act.rejected && !act.executed, "AI: not approved or finalized");
        require(block.timestamp <= act.expiry, "AI: action expired");

        AgentConfig storage cfg = _agents[act.agent];
        require(cfg.registered && cfg.active, "AI: proposing agent revoked");
        require(cfg.allowedActions[act.actionType], "AI: permission revoked");

        // Re-validate oracle health & enforce spending limit AT EXECUTION BOUNDARY
        _validateOracleForProposal(act.actionType);
        _consumeAgentLimitAtExecution(act.agent, act.usdcNotional);

        act.executed = true;

        if (act.actionType == ActionType.UPDATE_CR) {
            require(address(smartUSD) != address(0), "AI: smartUSD unset");
            smartUSD.setCollateralRatioBps(act.numericParam);
        } else if (act.actionType == ActionType.REBALANCE_LIQUIDITY) {
            require(address(smartUSD) != address(0), "AI: smartUSD unset");
            smartUSD.stabilizeFromOracle();
        } else if (act.actionType == ActionType.TREASURY_ALLOCATION) {
            require(address(treasury) != address(0), "AI: treasury unset");
            require(act.targetRecipient != address(0) && act.usdcNotional > 0, "AI: invalid allocation");
            treasury.withdrawUSDC(act.targetRecipient, act.usdcNotional);
        } else if (act.actionType == ActionType.EMERGENCY_PAUSE) {
            require(address(smartUSD) != address(0), "AI: smartUSD unset");
            smartUSD.pause();
        }

        emit ActionExecuted(actionId, msg.sender, act.actionType, act.usdcNotional);
    }
}
