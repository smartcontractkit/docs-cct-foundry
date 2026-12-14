// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console} from "forge-std/Script.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {TokenPool} from "@chainlink/contracts-ccip/contracts/pools/TokenPool.sol";
import {HelperConfig} from "../script/HelperConfig.s.sol";
import {ICrossChainToken, ILockReleasePool, IOwnable, IPool, ITimelock, Usd3Handoff} from "./Usd3Handoff.sol";

interface IRoleGrant {
    function grantRole(bytes32 role, address account) external;
}

/// @title Usd3SupplyRoles
/// @notice Moves the roles that can create or release USD3 outside the bridge to the 7d timelock, and makes the
///         Hypernative response wallet the pools' rateLimitAdmin so it can pause the lane. Pool owners and the TAR
///         admin stay on the 24h timelock so new chains can be added in a day.
///           Ethereum: lockbox owner -> 7d.
///           Base:     token DEFAULT_ADMIN -> 7d; 0x1B54 becomes a 7d executor, matching Ethereum.
///
///         Three Safe transactions per chain:
///           step 1: schedule the 24h operation and the 7d operation (the 7d one only accepts what 24h offers)
///           step 2 (>= 24h): execute the 24h operation
///           step 3 (>= 7d):  execute the 7d operation
///
/// Usage (no broadcast - writes ./output/*.json and simulates the full lifecycle):
///   forge script gnosis-txs/Usd3SupplyRoles.s.sol --rpc-url $ETHEREUM_MAINNET_RPC_URL
///   forge script gnosis-txs/Usd3SupplyRoles.s.sol --rpc-url $ETHEREUM_MAINNET_BASE_1_RPC_URL
contract Usd3SupplyRoles is Usd3Handoff {
    address internal constant RESPONSE_WALLET = 0x48c59b01Af01515E69460B6B5b55E557E914941d;
    address internal constant EXECUTOR_EOA = 0x1B542b6Ab19f169204a7226b3a452C98038bd384;
    uint256 internal constant DELAY_7D = 7 days;
    bytes32 internal constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");

    function run() external {
        require(block.chainid == ETHEREUM || block.chainid == BASE, "Ethereum or Base only");
        s_hc = new HelperConfig();
        address pool = s_hc.getDeployedTokenPool(block.chainid);
        uint256 remote = block.chainid == ETHEREUM ? BASE : ETHEREUM;
        uint64 remoteSelector = s_hc.getNetworkConfig(remote).chainSelector;
        _requireCode(pool, "pool");
        _requireLane(pool, remoteSelector, s_hc.getDeployedTokenPool(remote), s_hc.getDeployedToken(remote));
        require(IOwnable(pool).owner() == TIMELOCK_24H, "pool owner is not the 24h timelock");
        (address router, address rateLimitAdmin, address feeAdmin) = IPool(pool).getDynamicConfig();
        require(router == s_hc.getNetworkConfig(block.chainid).router, "pool router is not the network router");
        require(rateLimitAdmin == SAFE && feeAdmin == SAFE, "pool rateLimitAdmin/feeAdmin are not the Safe");
        _check7d();

        string memory name = string.concat(block.chainid == ETHEREUM ? "USD3-ethereum" : "USD3-base", "-supply-roles");
        Op memory op24 = _op(string.concat(name, "-24h"), 2);
        Op memory op7d;
        op24.targets[0] = pool;
        op24.payloads[0] = abi.encodeCall(TokenPool.setDynamicConfig, (router, RESPONSE_WALLET, SAFE));

        address lockBox = address(0);
        ICrossChainToken token = ICrossChainToken(address(0));
        if (block.chainid == ETHEREUM) {
            lockBox = ILockReleasePool(pool).getLockBox();
            require(lockBox == s_hc.getDeployedLockBox(ETHEREUM), "pool lockbox differs from the project store");
            require(IOwnable(lockBox).owner() == TIMELOCK_24H, "lockbox owner is not the 24h timelock");
            require(_pendingOwner(lockBox) == address(0), "lockbox has a pending owner");
            op24.targets[1] = lockBox;
            op24.payloads[1] = abi.encodeWithSignature("transferOwnership(address)", TIMELOCK_7D);
            op7d = _op(string.concat(name, "-7d"), 1);
            op7d.targets[0] = lockBox;
            op7d.payloads[0] = abi.encodeCall(IOwnable.acceptOwnership, ());
        } else {
            token = ICrossChainToken(s_hc.getDeployedToken(BASE));
            require(token.defaultAdmin() == TIMELOCK_24H, "token default admin is not the 24h timelock");
            // forge-lint: disable-next-line(unused-return) - with a zero admin delay the schedule is always reached
            (address pending,) = token.pendingDefaultAdmin();
            require(pending == address(0), "token has a pending default admin");
            require(!ITimelock(TIMELOCK_7D).hasRole(EXECUTOR_ROLE, EXECUTOR_EOA), "0x1B54 is already a 7d executor");
            op24.targets[1] = address(token);
            op24.payloads[1] = abi.encodeWithSignature("beginDefaultAdminTransfer(address)", TIMELOCK_7D);
            op7d = _op(string.concat(name, "-7d"), 2);
            op7d.targets[0] = address(token);
            op7d.payloads[0] = abi.encodeCall(ICrossChainToken.acceptDefaultAdminTransfer, ());
            op7d.targets[1] = TIMELOCK_7D;
            op7d.payloads[1] = abi.encodeCall(IRoleGrant.grantRole, (EXECUTOR_ROLE, EXECUTOR_EOA));
        }
        require(!ITimelock(TIMELOCK_24H).isOperation(_idOf(op24)), "24h operation already scheduled");
        require(!ITimelock(TIMELOCK_7D).isOperation(_idOf(op7d)), "7d operation already scheduled");
        console.log(string.concat(op24.name, " id: ", vm.toString(_idOf(op24))));
        console.log(string.concat(op7d.name, " id: ", vm.toString(_idOf(op7d))));

        _writeAndSimulateBoth(name, op24, op7d);

        // forge-lint: disable-next-line(unused-return) - the router is unchanged by the batch
        (, rateLimitAdmin, feeAdmin) = IPool(pool).getDynamicConfig();
        require(rateLimitAdmin == RESPONSE_WALLET && feeAdmin == SAFE, "SIM FAILED: dynamic config");
        require(IOwnable(pool).owner() == TIMELOCK_24H, "SIM FAILED: pool owner moved");
        if (block.chainid == ETHEREUM) {
            require(IOwnable(lockBox).owner() == TIMELOCK_7D, "SIM FAILED: lockbox owner is not the 7d timelock");
            require(_pendingOwner(lockBox) == address(0), "SIM FAILED: lockbox has a pending owner");
        } else {
            require(token.defaultAdmin() == TIMELOCK_7D, "SIM FAILED: token default admin is not the 7d timelock");
            require(!token.hasRole(bytes32(0), TIMELOCK_24H), "SIM FAILED: 24h still holds DEFAULT_ADMIN_ROLE");
            require(ITimelock(TIMELOCK_7D).hasRole(EXECUTOR_ROLE, EXECUTOR_EOA), "SIM FAILED: 0x1B54 not executor");
        }
        _checkPause(pool, remoteSelector);
        console.log("[OK] supply roles on the 7d timelock, pools on 24h, response wallet can pause");
    }

    function _check7d() internal view {
        ITimelock tl = ITimelock(TIMELOCK_7D);
        require(tl.getMinDelay() == DELAY_7D, "7d timelock minDelay is not 7d");
        require(tl.hasRole(tl.PROPOSER_ROLE(), SAFE), "Safe is not a 7d proposer");
        require(tl.hasRole(tl.EXECUTOR_ROLE(), SAFE), "Safe is not a 7d executor");
        ITimelock t24 = ITimelock(TIMELOCK_24H);
        require(t24.getMinDelay() == DELAY_24H, "24h timelock minDelay is not 24h");
        require(t24.hasRole(t24.PROPOSER_ROLE(), SAFE), "Safe is not a 24h proposer");
    }

    function _salt7(Op memory op) internal pure returns (bytes32) {
        return keccak256(bytes(string.concat("USD3 CCIP supply roles: ", op.name, " v1")));
    }

    /// @dev The id is the same on either timelock: hashOperationBatch is pure.
    function _idOf(Op memory op) internal pure returns (bytes32) {
        return ITimelock(TIMELOCK_24H)
            .hashOperationBatch(op.targets, new uint256[](op.targets.length), op.payloads, bytes32(0), _salt7(op));
    }

    function _scheduleTx(address timelock, Op memory op, uint256 delay, bool isLast)
        internal
        pure
        returns (string memory)
    {
        bytes memory data = _timelockScheduleBatchData(op.targets, op.payloads, bytes32(0), _salt7(op), delay);
        return _getGnosisTransaction(vm.toString(timelock), vm.toString(data), "0", isLast);
    }

    function _executeTx(address timelock, Op memory op) internal pure returns (string memory) {
        bytes memory data = _timelockExecuteBatchData(op.targets, op.payloads, bytes32(0), _salt7(op));
        return _getGnosisTransaction(vm.toString(timelock), vm.toString(data), "0", true);
    }

    function _writeAndSimulateBoth(string memory name, Op memory op24, Op memory op7d) internal {
        string memory prefix = string.concat(name, "-", vm.toString(block.chainid));
        string memory header = _getGnosisHeader(vm.toString(block.chainid), vm.toString(SAFE));
        string memory step1 = _writeBundle(
            string.concat(prefix, "-step1-schedule"),
            string.concat(
                header,
                _scheduleTx(TIMELOCK_24H, op24, DELAY_24H, false),
                _scheduleTx(TIMELOCK_7D, op7d, DELAY_7D, true)
            )
        );
        string memory step2 = _writeBundle(
            string.concat(prefix, "-step2-execute-24h"), string.concat(header, _executeTx(TIMELOCK_24H, op24))
        );
        string memory step3 = _writeBundle(
            string.concat(prefix, "-step3-execute-7d"), string.concat(header, _executeTx(TIMELOCK_7D, op7d))
        );
        console.log("Wrote", step1);
        console.log("Wrote", step2);
        console.log("Wrote", step3);

        // forge-lint: disable-next-line(environment-read-across-mutation) - t0 is meant to be the pre-warp schedule time
        uint256 t0 = block.timestamp;
        _executeGnosisTransactionBundle(step1);
        require(ITimelock(TIMELOCK_24H).isOperationPending(_idOf(op24)), "SIM FAILED: 24h op not pending");
        require(ITimelock(TIMELOCK_7D).isOperationPending(_idOf(op7d)), "SIM FAILED: 7d op not pending");
        vm.warp(t0 + DELAY_24H + 1);
        _executeGnosisTransactionBundle(step2);
        require(ITimelock(TIMELOCK_24H).isOperationDone(_idOf(op24)), "SIM FAILED: 24h op not done");
        require(!ITimelock(TIMELOCK_7D).isOperationReady(_idOf(op7d)), "SIM FAILED: 7d op ready after 24h");
        vm.warp(t0 + DELAY_7D + 1);
        _executeGnosisTransactionBundle(step3);
        require(ITimelock(TIMELOCK_7D).isOperationDone(_idOf(op7d)), "SIM FAILED: 7d op not done");
    }

    /// @dev The response wallet can pause (capacity 1, refill 0) both directions; the Safe no longer can. The owner
    ///      then restores the live limits so the rest of the simulation is unaffected.
    function _checkPause(address pool, uint64 remoteSelector) internal {
        (RateLimiter.TokenBucket memory outB, RateLimiter.TokenBucket memory inB) =
            TokenPool(pool).getCurrentRateLimiterState(remoteSelector, false);
        TokenPool.RateLimitConfigArgs[] memory pause = new TokenPool.RateLimitConfigArgs[](1);
        pause[0] = TokenPool.RateLimitConfigArgs({
            remoteChainSelector: remoteSelector,
            fastFinality: false,
            outboundRateLimiterConfig: RateLimiter.Config({isEnabled: true, capacity: 1, rate: 0}),
            inboundRateLimiterConfig: RateLimiter.Config({isEnabled: true, capacity: 1, rate: 0})
        });
        console.log("Response wallet pause calldata:");
        console.logBytes(abi.encodeCall(TokenPool.setRateLimitConfig, (pause)));

        vm.prank(SAFE);
        // solhint-disable-next-line avoid-low-level-calls
        (bool ok, bytes memory ret) = pool.call(abi.encodeCall(TokenPool.setRateLimitConfig, (pause)));
        require(!ok && bytes4(ret) == TokenPool.Unauthorized.selector, "SIM FAILED: Safe can still set rate limits");

        vm.prank(RESPONSE_WALLET);
        TokenPool(pool).setRateLimitConfig(pause);
        (RateLimiter.TokenBucket memory o, RateLimiter.TokenBucket memory i) =
            TokenPool(pool).getCurrentRateLimiterState(remoteSelector, false);
        require(o.isEnabled && o.capacity == 1 && o.rate == 0, "SIM FAILED: outbound not paused");
        require(i.isEnabled && i.capacity == 1 && i.rate == 0, "SIM FAILED: inbound not paused");

        pause[0].outboundRateLimiterConfig = RateLimiter.Config(outB.isEnabled, outB.capacity, outB.rate);
        pause[0].inboundRateLimiterConfig = RateLimiter.Config(inB.isEnabled, inB.capacity, inB.rate);
        vm.prank(TIMELOCK_24H);
        TokenPool(pool).setRateLimitConfig(pause);
    }
}
