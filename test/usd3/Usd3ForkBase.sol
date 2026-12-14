// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts@5.3.0/token/ERC20/IERC20.sol";
import {Router} from "@chainlink/contracts-ccip/contracts/Router.sol";
import {Client} from "@chainlink/contracts-ccip/contracts/libraries/Client.sol";
import {Pool} from "@chainlink/contracts-ccip/contracts/libraries/Pool.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {TokenPool} from "@chainlink/contracts-ccip/contracts/pools/TokenPool.sol";
import {HelperConfig} from "../../script/HelperConfig.s.sol";

/// @notice Fork tests for the live USD3 deployment: replay the committed output/ Safe bundles as the Safe (step 1,
///         then step 2 after 24h) and bridge in both directions on the forked chain. Chainlink's
///         off-chain delivery is stood in for by calling the pool as the router's registered OffRamp.
/// @dev Skipped unless the chain's RPC env var is set (ETHEREUM_MAINNET_RPC_URL, ETHEREUM_MAINNET_BASE_1_RPC_URL).
///      Meant for the window between the deployer's handoff transactions and the Safe executing the bundles; once
///      the Safe has executed them, the handoff part skips itself.
abstract contract Usd3ForkBase is Test {
    address internal constant SAFE = 0x33333333Bd7045F1A601A1E289D7AB21036fB5EF;
    address internal constant TIMELOCK_24H = 0x1dCcD4628d48a50C1A7adEA3848bcC869f08f8C2;
    address internal constant TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;
    address internal constant DEPLOYER = 0x1226858E04b9d077258F153275613734421cD06B;
    uint256 internal constant ETHEREUM = 1;
    uint256 internal constant BASE = 8453;
    uint64 internal constant ETHEREUM_SELECTOR = 5009297550715157269;
    uint64 internal constant BASE_SELECTOR = 15971525489660198786;

    HelperConfig internal s_hc;
    Router internal s_router;
    address internal s_pool;
    address internal s_token;
    address internal s_remotePool;
    address internal s_remoteToken;
    uint64 internal s_remoteSelector;

    /// @dev Forks the chain behind `rpcEnv` and loads this chain's and the remote chain's addresses from project/.
    function _setUpFork(string memory rpcEnv, uint256 chainId) internal returns (bool) {
        string memory rpc = vm.envOr(rpcEnv, string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return false;
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, chainId, "RPC is on the wrong chain");
        s_hc = new HelperConfig();
        uint256 remote = chainId == ETHEREUM ? BASE : ETHEREUM;
        s_router = Router(s_hc.getNetworkConfig(chainId).router);
        s_pool = s_hc.getDeployedTokenPool(chainId);
        s_token = s_hc.getDeployedToken(chainId);
        s_remotePool = s_hc.getDeployedTokenPool(remote);
        s_remoteToken = s_hc.getDeployedToken(remote);
        s_remoteSelector = chainId == ETHEREUM ? BASE_SELECTOR : ETHEREUM_SELECTOR;
        vm.deal(SAFE, 10 ether);
        return true;
    }

    /// @dev Replays output/<name>-<chainId>-step1-schedule.json, then after 24h step2-execute-24h.json, as the Safe.
    function _executeHandoffBundles(string memory name) internal {
        string memory prefix = string.concat(vm.projectRoot(), "/output/", name, "-", vm.toString(block.chainid));
        uint256 t0 = block.timestamp;
        _executeBundle(string.concat(prefix, "-step1-schedule.json"));
        vm.warp(t0 + 1 days + 1);
        _executeBundle(string.concat(prefix, "-step2-execute-24h.json"));
    }

    function _executeBundle(string memory path) internal {
        string memory json = vm.readFile(path);
        assertEq(vm.parseJsonAddress(json, ".safeAddress"), SAFE, "bundle is not for the Safe");
        assertEq(vm.parseJsonUint(json, ".chainId"), block.chainid, "bundle is for another chain");
        for (uint256 i = 0; vm.keyExistsJson(json, string.concat(".transactions[", vm.toString(i), "]")); i++) {
            string memory key = string.concat(".transactions[", vm.toString(i), "]");
            address to = vm.parseJsonAddress(json, string.concat(key, ".to"));
            bytes memory data = vm.parseJsonBytes(json, string.concat(key, ".data"));
            vm.prank(SAFE);
            (bool ok, bytes memory ret) = to.call{value: vm.parseJsonUint(json, string.concat(key, ".value"))}(data);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
    }

    /// @dev Chainlink's OffRamp registered on this chain's router for messages from `sourceSelector`.
    function _offRamp(uint64 sourceSelector) internal view returns (address) {
        Router.OffRamp[] memory ramps = s_router.getOffRamps();
        for (uint256 i = 0; i < ramps.length; i++) {
            if (ramps[i].sourceChainSelector == sourceSelector) return ramps[i].offRamp;
        }
        revert("no OffRamp registered for the source chain");
    }

    /// @dev A real ccipSend through the router to the remote chain, paying the fee in native gas.
    function _ccipSend(address sender, address receiver, uint256 amount) internal returns (bytes32 messageId) {
        Client.EVMTokenAmount[] memory amounts = new Client.EVMTokenAmount[](1);
        amounts[0] = Client.EVMTokenAmount({token: s_token, amount: amount});
        Client.EVM2AnyMessage memory message = Client.EVM2AnyMessage({
            receiver: abi.encode(receiver), data: "", tokenAmounts: amounts, feeToken: address(0), extraArgs: ""
        });
        uint256 fee = s_router.getFee(s_remoteSelector, message);
        vm.deal(sender, sender.balance + fee);
        vm.startPrank(sender);
        IERC20(s_token).approve(address(s_router), amount);
        messageId = s_router.ccipSend{value: fee}(s_remoteSelector, message);
        vm.stopPrank();
    }

    /// @dev Delivers an inbound transfer as the registered OffRamp would after Chainlink verified the message.
    function _deliver(address receiver, uint256 amount, bytes memory sourcePool) internal {
        vm.prank(_offRamp(s_remoteSelector));
        Pool.ReleaseOrMintOutV1 memory out = TokenPool(s_pool)
            .releaseOrMint(
                Pool.ReleaseOrMintInV1({
                    originalSender: abi.encode(makeAddr("remoteSender")),
                    remoteChainSelector: s_remoteSelector,
                    receiver: receiver,
                    sourceDenominatedAmount: amount,
                    localToken: s_token,
                    sourcePoolAddress: sourcePool,
                    sourcePoolData: abi.encode(uint256(6)),
                    offchainTokenData: ""
                })
            );
        assertEq(out.destinationAmount, amount, "6 -> 6 decimals must not rescale");
    }

    function _buckets() internal view returns (RateLimiter.TokenBucket memory out, RateLimiter.TokenBucket memory inb) {
        (out, inb) = TokenPool(s_pool).getCurrentRateLimiterState(s_remoteSelector, false);
    }

    /// @dev Roles every pool must have once the handoff has executed.
    function _assertPoolHandedOff() internal view {
        assertEq(TokenPool(s_pool).owner(), TIMELOCK_24H, "pool owner");
        (address router, address rateLimitAdmin, address feeAdmin) = TokenPool(s_pool).getDynamicConfig();
        assertEq(router, address(s_router), "pool router");
        assertEq(rateLimitAdmin, SAFE, "rateLimitAdmin");
        assertEq(feeAdmin, SAFE, "feeAdmin");
        uint64[] memory chains = TokenPool(s_pool).getSupportedChains();
        assertEq(chains.length, 1, "exactly one lane");
        assertEq(chains[0], s_remoteSelector, "lane is to the remote chain");
        bytes[] memory pools = TokenPool(s_pool).getRemotePools(s_remoteSelector);
        assertEq(pools.length, 1, "exactly one remote pool");
        assertEq(pools[0], abi.encode(s_remotePool), "remote pool");
        assertEq(TokenPool(s_pool).getRemoteToken(s_remoteSelector), abi.encode(s_remoteToken), "remote token");
    }
}
