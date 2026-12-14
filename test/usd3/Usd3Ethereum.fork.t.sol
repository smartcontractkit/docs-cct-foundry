// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts@5.3.0/token/ERC20/IERC20.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {TokenPool} from "@chainlink/contracts-ccip/contracts/pools/TokenPool.sol";
import {Usd3ForkBase} from "./Usd3ForkBase.sol";

interface ITokenAdminRegistryView {
    struct TokenConfig {
        address administrator;
        address pendingAdministrator;
        address tokenPool;
    }

    function getTokenConfig(address token) external view returns (TokenConfig memory);
}

interface ILockBoxView {
    function owner() external view returns (address);
    function getAllAuthorizedCallers() external view returns (address[] memory);
}

/// @notice Ethereum: execute the three handoff Safe bundles, then bridge USD3 out (lock into the lockbox) and in
///         (release from the lockbox).
contract Usd3EthereumForkTest is Usd3ForkBase {
    /// @dev sUSD3 holds USD3 on Ethereum; it funds the test sender.
    address internal constant SUSD3 = 0xf689555121e529Ff0463e191F9Bd9d1E496164a7;
    uint256 internal constant AMOUNT = 1_000e6;

    address internal s_lockBox;
    ITokenAdminRegistryView internal s_tar;

    function setUp() public {
        if (!_setUpFork("ETHEREUM_MAINNET_RPC_URL", ETHEREUM)) return;
        s_lockBox = s_hc.getDeployedLockBox(ETHEREUM);
        s_tar = ITokenAdminRegistryView(s_hc.getNetworkConfig(ETHEREUM).tokenAdminRegistry);
        if (TokenPool(s_pool).owner() != TIMELOCK_24H) _executeHandoffBundles("USD3-ethereum-handoff");
    }

    function test_handoffEndState() public view {
        _assertPoolHandedOff();
        ITokenAdminRegistryView.TokenConfig memory cfg = s_tar.getTokenConfig(s_token);
        assertEq(cfg.administrator, TIMELOCK_24H, "TAR administrator");
        assertEq(cfg.pendingAdministrator, address(0), "TAR pending administrator");
        assertEq(cfg.tokenPool, s_pool, "TAR pool");
        assertEq(ILockBoxView(s_lockBox).owner(), TIMELOCK_24H, "lockbox owner");
        address[] memory callers = ILockBoxView(s_lockBox).getAllAuthorizedCallers();
        assertEq(callers.length, 1, "lockbox callers");
        assertEq(callers[0], s_pool, "lockbox caller");
    }

    function test_outboundLocksIntoLockBox() public {
        address user = _fund(AMOUNT);
        uint256 lockBoxBefore = IERC20(s_token).balanceOf(s_lockBox);
        (RateLimiter.TokenBucket memory outBefore,) = _buckets();

        _ccipSend(user, makeAddr("baseReceiver"), AMOUNT);

        assertEq(IERC20(s_token).balanceOf(user), 0, "sender debited");
        assertEq(IERC20(s_token).balanceOf(s_lockBox), lockBoxBefore + AMOUNT, "locked in the lockbox");
        assertEq(IERC20(s_token).balanceOf(s_pool), 0, "the pool holds nothing");
        (RateLimiter.TokenBucket memory outAfter,) = _buckets();
        assertEq(outBefore.tokens - outAfter.tokens, AMOUNT, "outbound bucket consumed");
    }

    function test_inboundReleasesFromLockBox() public {
        _ccipSend(_fund(AMOUNT), makeAddr("baseReceiver"), AMOUNT);
        address receiver = makeAddr("ethReceiver");
        uint256 lockBoxBefore = IERC20(s_token).balanceOf(s_lockBox);
        (, RateLimiter.TokenBucket memory inBefore) = _buckets();

        _deliver(receiver, AMOUNT / 2, abi.encode(s_remotePool));

        assertEq(IERC20(s_token).balanceOf(receiver), AMOUNT / 2, "receiver credited");
        assertEq(IERC20(s_token).balanceOf(s_lockBox), lockBoxBefore - AMOUNT / 2, "released from the lockbox");
        (, RateLimiter.TokenBucket memory inAfter) = _buckets();
        assertEq(inBefore.tokens - inAfter.tokens, AMOUNT / 2, "inbound bucket consumed");
    }

    function test_inboundFromUnknownPoolReverts() public {
        _ccipSend(_fund(AMOUNT), makeAddr("baseReceiver"), AMOUNT);
        vm.expectRevert();
        this.deliverFrom(makeAddr("ethReceiver"), AMOUNT, abi.encode(makeAddr("forgedPool")));
    }

    function test_outboundAboveCapacityReverts() public {
        (RateLimiter.TokenBucket memory out,) = _buckets();
        address user = _fund(AMOUNT);
        deal(s_token, user, uint256(out.capacity) + 1);
        vm.expectRevert();
        this.sendFrom(user, uint256(out.capacity) + 1);
    }

    function sendFrom(address user, uint256 amount) external {
        _ccipSend(user, makeAddr("baseReceiver"), amount);
    }

    function deliverFrom(address receiver, uint256 amount, bytes calldata sourcePool) external {
        _deliver(receiver, amount, sourcePool);
    }

    function _fund(uint256 amount) internal returns (address) {
        return _fund("ethSender", amount);
    }

    function _fund(string memory name, uint256 amount) internal returns (address user) {
        user = makeAddr(name);
        require(IERC20(s_token).balanceOf(SUSD3) >= amount, "sUSD3 holds too little USD3 to fund the test");
        vm.prank(SUSD3);
        IERC20(s_token).transfer(user, amount);
    }
}
