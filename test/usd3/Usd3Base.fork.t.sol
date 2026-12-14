// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts@5.3.0/token/ERC20/IERC20.sol";
import {ERC1967Utils} from "@openzeppelin/contracts@5.3.0/proxy/ERC1967/ERC1967Utils.sol";
import {RateLimiter} from "@chainlink/contracts-ccip/contracts/libraries/RateLimiter.sol";
import {Usd3ForkBase} from "./Usd3ForkBase.sol";

interface IBaseUsd3 {
    function defaultAdmin() external view returns (address);
    function pendingDefaultAdmin() external view returns (address, uint48);
    function getCCIPAdmin() external view returns (address);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function grantRole(bytes32 role, address account) external;
    function mint(address account, uint256 amount) external;
    function totalSupply() external view returns (uint256);
}

interface IOwnableView {
    function owner() external view returns (address);
}

interface ITokenAdminRegistryView {
    struct TokenConfig {
        address administrator;
        address pendingAdministrator;
        address tokenPool;
    }

    function getTokenConfig(address token) external view returns (TokenConfig memory);
}

/// @notice Base: execute the three handoff Safe bundles, then bridge USD3 in (mint) and out (burn).
contract Usd3BaseForkTest is Usd3ForkBase {
    uint256 internal constant AMOUNT = 1_000e6;

    function setUp() public {
        if (!_setUpFork("ETHEREUM_MAINNET_BASE_1_RPC_URL", BASE)) return;
        if (IOwnableView(s_pool).owner() != TIMELOCK_24H) _executeHandoffBundles("USD3-base-handoff");
    }

    function test_handoffEndState() public view {
        _assertPoolHandedOff();
        IBaseUsd3 token = IBaseUsd3(s_token);
        assertEq(token.defaultAdmin(), TIMELOCK_24H, "token default admin");
        (address pending,) = token.pendingDefaultAdmin();
        assertEq(pending, address(0), "no pending admin transfer");
        assertEq(token.getCCIPAdmin(), TIMELOCK_24H, "ccipAdmin");
        address proxyAdmin = address(uint160(uint256(vm.load(s_token, ERC1967Utils.ADMIN_SLOT))));
        assertEq(IOwnableView(proxyAdmin).owner(), TIMELOCK_7D, "ProxyAdmin owner");
        assertTrue(token.hasRole(keccak256("MINTER_ROLE"), s_pool), "pool can mint");
        assertTrue(token.hasRole(keccak256("BURNER_ROLE"), s_pool), "pool can burn");
        assertFalse(token.hasRole(bytes32(0), DEPLOYER), "deployer is not admin");
        assertFalse(token.hasRole(keccak256("MINTER_ROLE"), DEPLOYER), "deployer cannot mint");
        ITokenAdminRegistryView.TokenConfig memory cfg =
            ITokenAdminRegistryView(s_hc.getNetworkConfig(BASE).tokenAdminRegistry).getTokenConfig(s_token);
        assertEq(cfg.administrator, TIMELOCK_24H, "TAR administrator");
        assertEq(cfg.pendingAdministrator, address(0), "TAR pending administrator");
        assertEq(cfg.tokenPool, s_pool, "TAR pool");
    }

    function test_inboundMints() public {
        address receiver = makeAddr("baseReceiver");
        uint256 supplyBefore = IERC20(s_token).totalSupply();
        (, RateLimiter.TokenBucket memory inBefore) = _buckets();

        _deliver(receiver, AMOUNT, abi.encode(s_remotePool));

        assertEq(IERC20(s_token).balanceOf(receiver), AMOUNT, "receiver minted");
        assertEq(IERC20(s_token).totalSupply(), supplyBefore + AMOUNT, "supply grew by the transfer");
        (, RateLimiter.TokenBucket memory inAfter) = _buckets();
        assertEq(inBefore.tokens - inAfter.tokens, AMOUNT, "inbound bucket consumed");
    }

    function test_outboundBurns() public {
        address user = makeAddr("baseReceiver");
        _deliver(user, AMOUNT, abi.encode(s_remotePool));
        uint256 supplyBefore = IERC20(s_token).totalSupply();
        (RateLimiter.TokenBucket memory outBefore,) = _buckets();

        _ccipSend(user, makeAddr("ethReceiver"), AMOUNT);

        assertEq(IERC20(s_token).balanceOf(user), 0, "sender debited");
        assertEq(IERC20(s_token).totalSupply(), supplyBefore - AMOUNT, "burned");
        assertEq(IERC20(s_token).balanceOf(s_pool), 0, "the pool holds nothing");
        (RateLimiter.TokenBucket memory outAfter,) = _buckets();
        assertEq(outBefore.tokens - outAfter.tokens, AMOUNT, "outbound bucket consumed");
    }

    function test_inboundFromUnknownPoolReverts() public {
        vm.expectRevert();
        this.deliverFrom(makeAddr("baseReceiver"), AMOUNT, abi.encode(makeAddr("forgedPool")));
    }

    function test_deployerCannotMint() public {
        vm.startPrank(DEPLOYER);
        vm.expectRevert();
        IBaseUsd3(s_token).mint(DEPLOYER, 1);
        vm.expectRevert();
        IBaseUsd3(s_token).grantRole(keccak256("MINTER_ROLE"), DEPLOYER);
        vm.stopPrank();
    }

    function deliverFrom(address receiver, uint256 amount, bytes calldata sourcePool) external {
        _deliver(receiver, amount, sourcePool);
    }
}
