// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console} from "forge-std/Script.sol";
import {HelperConfig} from "../script/HelperConfig.s.sol";
import {GnosisHelpers} from "../script/utils/GnosisHelpers.sol";

interface ITimelock {
    function getMinDelay() external view returns (uint256);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function PROPOSER_ROLE() external view returns (bytes32);
    function EXECUTOR_ROLE() external view returns (bytes32);
    function hashOperationBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata payloads,
        bytes32 predecessor,
        bytes32 salt
    ) external pure returns (bytes32);
    function isOperation(bytes32 id) external view returns (bool);
    function isOperationPending(bytes32 id) external view returns (bool);
    function isOperationReady(bytes32 id) external view returns (bool);
    function isOperationDone(bytes32 id) external view returns (bool);
}

interface IOwnable {
    function owner() external view returns (address);
    function acceptOwnership() external;
}

interface ITokenAdminRegistry {
    struct TokenConfig {
        address administrator;
        address pendingAdministrator;
        address tokenPool;
    }

    function owner() external view returns (address);
    function getTokenConfig(address token) external view returns (TokenConfig memory);
    function proposeAdministrator(address localToken, address administrator) external;
    function acceptAdminRole(address localToken) external;
    function setPool(address localToken, address pool) external;
}

interface IPool {
    function getToken() external view returns (address);
    function isSupportedChain(uint64 remoteChainSelector) external view returns (bool);
    function getSupportedChains() external view returns (uint64[] memory);
    function getRemoteToken(uint64 remoteChainSelector) external view returns (bytes memory);
    function getRemotePools(uint64 remoteChainSelector) external view returns (bytes[] memory);
    function getDynamicConfig() external view returns (address router, address rateLimitAdmin, address feeAdmin);
}

interface ILockReleasePool {
    function getLockBox() external view returns (address);
}

interface ILockBox {
    function getToken() external view returns (address);
    function getAllAuthorizedCallers() external view returns (address[] memory);
}

interface ICrossChainToken {
    function getCCIPAdmin() external view returns (address);
    function defaultAdmin() external view returns (address);
    function pendingDefaultAdmin() external view returns (address newAdmin, uint48 schedule);
    function acceptDefaultAdminTransfer() external;
    function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @notice Shared plumbing for the USD3 handoff on one chain: one 24h-timelock operation, scheduled by one Safe
///         transaction and executed by another once the delay has passed. The whole lifecycle is simulated on a fork
///         as the Safe before any bundle is signed.
///
///           output/<name>-<chainId>-step1-schedule.json     Safe: schedule the handoff operation
///           output/<name>-<chainId>-step2-execute-24h.json  Safe: execute it (>= 24h after step 1)
abstract contract Usd3Handoff is GnosisHelpers {
    address internal constant USD3 = 0x056B269Eb1f75477a8666ae8C7fE01b64dD55eCc;
    address internal constant SAFE = 0x33333333Bd7045F1A601A1E289D7AB21036fB5EF;
    address internal constant TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;
    address internal constant TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;
    uint256 internal constant DELAY_24H = 1 days;
    uint256 internal constant ETHEREUM = 1;
    uint256 internal constant BASE = 8453;

    struct Op {
        string name;
        address[] targets;
        bytes[] payloads;
    }

    HelperConfig internal s_hc;

    function _op(string memory name, uint256 n) internal pure returns (Op memory op) {
        op.name = name;
        op.targets = new address[](n);
        op.payloads = new bytes[](n);
    }

    /// @dev Non-zero so the same payload can be scheduled again after a cancel or a redeploy: an id stays
    ///      `isOperation` forever once scheduled. Both bundles derive the id from it, so they cannot drift.
    function _salt(Op memory op) internal pure returns (bytes32) {
        return keccak256(bytes(string.concat("USD3 CCIP handoff: ", op.name, " v2")));
    }

    function _id(Op memory op) internal pure returns (bytes32) {
        return ITimelock(TIMELOCK_24H)
            .hashOperationBatch(op.targets, new uint256[](op.targets.length), op.payloads, bytes32(0), _salt(op));
    }

    /// @notice Checks the timelock, writes both bundles, then simulates schedule -> 24h -> execute as the Safe.
    function _writeAndSimulate(string memory name, Op memory op) internal {
        _checkTimelock(op);
        string memory prefix = string.concat(name, "-", vm.toString(block.chainid));
        string memory header = _getGnosisHeader(vm.toString(block.chainid), vm.toString(SAFE));
        string memory schedule =
            _writeBundle(string.concat(prefix, "-step1-schedule"), string.concat(header, _scheduleTx(op)));
        string memory execute =
            _writeBundle(string.concat(prefix, "-step2-execute-24h"), string.concat(header, _executeTx(op)));
        console.log("Wrote", schedule);
        console.log("Wrote", execute);

        // forge-lint: disable-next-line(environment-read-across-mutation) - t0 is meant to be the pre-warp schedule time
        uint256 t0 = block.timestamp;
        console.log("=== Simulating step 1 (schedule) ===");
        _executeGnosisTransactionBundle(schedule);
        require(_pending(op) && !_ready(op), "SIM FAILED: not pending after schedule");
        vm.warp(t0 + DELAY_24H + 1);
        require(_ready(op), "SIM FAILED: not ready after 24h");
        console.log("=== Simulating step 2 (execute) ===");
        _executeGnosisTransactionBundle(execute);
        require(_done(op), "SIM FAILED: operation not done");
    }

    function _pending(Op memory op) internal view returns (bool) {
        return ITimelock(TIMELOCK_24H).isOperationPending(_id(op));
    }

    function _ready(Op memory op) internal view returns (bool) {
        return ITimelock(TIMELOCK_24H).isOperationReady(_id(op));
    }

    function _done(Op memory op) internal view returns (bool) {
        return ITimelock(TIMELOCK_24H).isOperationDone(_id(op));
    }

    function _scheduleTx(Op memory op) internal pure returns (string memory) {
        return _getGnosisTransaction(vm.toString(TIMELOCK_24H), vm.toString(_scheduleData(op)), "0", true);
    }

    function _executeTx(Op memory op) internal pure returns (string memory) {
        return _getGnosisTransaction(
            vm.toString(TIMELOCK_24H),
            vm.toString(_timelockExecuteBatchData(op.targets, op.payloads, bytes32(0), _salt(op))),
            "0",
            true
        );
    }

    function _checkTimelock(Op memory op) internal view {
        ITimelock tl = ITimelock(TIMELOCK_24H);
        require(tl.getMinDelay() == DELAY_24H, "24h timelock minDelay is not 24h");
        require(tl.hasRole(tl.PROPOSER_ROLE(), SAFE), "Safe is not a timelock proposer");
        require(tl.hasRole(tl.EXECUTOR_ROLE(), SAFE), "Safe is not a timelock executor");
        require(!tl.isOperation(_id(op)), "operation already scheduled");
        console.log(string.concat(op.name, " operation id: ", vm.toString(_id(op))));
    }

    function _scheduleData(Op memory op) internal pure returns (bytes memory) {
        return _timelockScheduleBatchData(op.targets, op.payloads, bytes32(0), _salt(op), DELAY_24H);
    }

    /// @dev Chainlink Ownable2Step has no pendingOwner getter: one of slots 0/1 is the owner, the other the
    ///      pending owner (the same self-checked read the repo's roles auditor uses).
    function _pendingOwner(address target) internal view returns (address) {
        address owner = IOwnable(target).owner();
        address s0 = address(uint160(uint256(vm.load(target, bytes32(uint256(0))))));
        address s1 = address(uint160(uint256(vm.load(target, bytes32(uint256(1))))));
        if (s0 == owner) return s1;
        if (s1 == owner) return s0;
        revert("could not read the pending owner from storage");
    }

    /// @dev The pool must have exactly one lane, to the other chain's recorded pool and token: an extra chain or pool
    ///      (e.g. from an abandoned deployment) would release or mint for messages it never should.
    function _requireLane(address pool, uint64 remoteSelector, address remotePool, address remoteToken) internal view {
        uint64[] memory chains = IPool(pool).getSupportedChains();
        require(chains.length == 1 && chains[0] == remoteSelector, "pool lanes are not exactly the remote chain");
        require(
            keccak256(IPool(pool).getRemoteToken(remoteSelector)) == keccak256(abi.encode(remoteToken)),
            "lane remote token differs from the remote project store"
        );
        bytes[] memory pools = IPool(pool).getRemotePools(remoteSelector);
        require(
            pools.length == 1 && keccak256(pools[0]) == keccak256(abi.encode(remotePool)),
            "lane remote pools are not exactly the remote project store pool"
        );
    }

    function _requireCode(address a, string memory what) internal view {
        require(a.code.length != 0, string.concat(what, " has no code - not deployed or not in the project store"));
    }
}
