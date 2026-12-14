// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {console} from "forge-std/Script.sol";
import {ERC1967Utils} from "@openzeppelin/contracts@5.3.0/proxy/ERC1967/ERC1967Utils.sol";
import {HelperConfig} from "../script/HelperConfig.s.sol";
import {ICrossChainToken, IOwnable, IPool, ITokenAdminRegistry, Usd3Handoff} from "./Usd3Handoff.sol";

/// @title Usd3BaseHandoff
/// @notice Base handoff to the 24h timelock, two Safe transactions:
///           step 1: schedule the handoff operation
///           step 2 (>= 24h): pool.acceptOwnership(), TAR.acceptAdminRole(token), token.acceptDefaultAdminTransfer().
///                            Execute before Ethereum's step 2, which opens the lane.
///         The token's ProxyAdmin is owned by the 7d timelock from deploy, so upgrades stay behind 7 days. The token
///         admin moves to the 7d timelock later, in a separate handoff.
///
/// Usage (no broadcast - writes ./output/*.json and simulates):
///   forge script gnosis-txs/Usd3BaseHandoff.s.sol --rpc-url $ETHEREUM_MAINNET_BASE_1_RPC_URL
contract Usd3BaseHandoff is Usd3Handoff {
    bytes32 internal constant DEFAULT_ADMIN_ROLE = 0x00;

    function run() external {
        require(block.chainid == BASE, "Base only");
        s_hc = new HelperConfig();
        ICrossChainToken token = ICrossChainToken(s_hc.getDeployedToken(BASE));
        address pool = s_hc.getDeployedTokenPool(BASE);
        ITokenAdminRegistry tar = ITokenAdminRegistry(s_hc.getNetworkConfig(BASE).tokenAdminRegistry);
        _requireCode(address(token), "Base token");
        _requireCode(pool, "Base pool");
        address deployer = token.defaultAdmin();

        require(IPool(pool).getToken() == address(token), "pool is not bound to the store token");
        _requireLane(
            pool,
            s_hc.getNetworkConfig(ETHEREUM).chainSelector,
            s_hc.getDeployedTokenPool(ETHEREUM),
            s_hc.getDeployedToken(ETHEREUM)
        );
        // forge-lint: disable-next-line(unused-return) - the router is checked by the lane, not here
        (, address rateLimitAdmin, address feeAdmin) = IPool(pool).getDynamicConfig();
        require(rateLimitAdmin == SAFE && feeAdmin == SAFE, "pool rateLimitAdmin/feeAdmin are not the Safe");
        require(_pendingOwner(pool) == TIMELOCK_24H, "pool pending owner is not the 24h timelock");
        ITokenAdminRegistry.TokenConfig memory cfg = tar.getTokenConfig(address(token));
        require(cfg.tokenPool == pool, "TAR does not point the token at the store pool");
        require(cfg.pendingAdministrator == TIMELOCK_24H, "TAR pending administrator is not the 24h timelock");
        require(token.getCCIPAdmin() == TIMELOCK_24H, "token ccipAdmin is not the 24h timelock");
        // forge-lint: disable-next-line(unused-return) - with a zero admin delay the schedule is always reached
        (address pending,) = token.pendingDefaultAdmin();
        require(pending == TIMELOCK_24H, "token pending default admin is not the 24h timelock");
        address proxyAdmin = address(uint160(uint256(vm.load(address(token), ERC1967Utils.ADMIN_SLOT))));
        require(IOwnable(proxyAdmin).owner() == TIMELOCK_7D, "token ProxyAdmin is not owned by the 7d timelock");
        require(
            token.hasRole(keccak256("MINTER_ROLE"), pool) && token.hasRole(keccak256("BURNER_ROLE"), pool),
            "pool lacks MINTER_ROLE or BURNER_ROLE"
        );
        require(
            !token.hasRole(keccak256("MINTER_ROLE"), deployer) && !token.hasRole(keccak256("BURNER_ROLE"), deployer),
            "deployer holds MINTER_ROLE or BURNER_ROLE"
        );

        Op memory handoff = _op("USD3-base-handoff", 3);
        handoff.targets[0] = pool;
        handoff.payloads[0] = abi.encodeCall(IOwnable.acceptOwnership, ());
        handoff.targets[1] = address(tar);
        handoff.payloads[1] = abi.encodeCall(ITokenAdminRegistry.acceptAdminRole, (address(token)));
        handoff.targets[2] = address(token);
        handoff.payloads[2] = abi.encodeCall(ICrossChainToken.acceptDefaultAdminTransfer, ());
        _writeAndSimulate("USD3-base-handoff", handoff);

        require(IOwnable(pool).owner() == TIMELOCK_24H, "SIM FAILED: pool owner is not the 24h timelock");
        cfg = tar.getTokenConfig(address(token));
        require(
            cfg.administrator == TIMELOCK_24H && cfg.pendingAdministrator == address(0) && cfg.tokenPool == pool,
            "SIM FAILED: TAR is not (24h timelock, none pending, pool)"
        );
        require(token.defaultAdmin() == TIMELOCK_24H, "SIM FAILED: default admin is not the 24h timelock");
        require(!token.hasRole(DEFAULT_ADMIN_ROLE, deployer), "SIM FAILED: deployer still holds DEFAULT_ADMIN_ROLE");
        console.log("[OK] 24h owns the pool, is the token admin and administers it in the TAR; 7d owns its ProxyAdmin");
    }
}
