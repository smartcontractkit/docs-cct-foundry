// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Utils} from "@openzeppelin/contracts@5.3.0/proxy/ERC1967/ERC1967Utils.sol";
import {ProxyAdmin} from "@openzeppelin/contracts@5.3.0/proxy/transparent/ProxyAdmin.sol";
import {
    TransparentUpgradeableProxy
} from "@openzeppelin/contracts@5.3.0/proxy/transparent/TransparentUpgradeableProxy.sol";
import {
    BurnMintERC20Transparent
} from "@chainlink/contracts/src/v0.8/shared/token/ERC20/upgradeable/BurnMintERC20Transparent.sol";
import {ERC20LockBox} from "@chainlink/contracts-ccip/contracts/pools/ERC20LockBox.sol";
import {LockReleaseTokenPool} from "@chainlink/contracts-ccip/contracts/pools/LockReleaseTokenPool.sol";
import {BurnMintTokenPool} from "@chainlink/contracts-ccip/contracts/pools/BurnMintTokenPool.sol";
import {IBurnMintERC20} from "@chainlink/contracts-ccip/contracts/interfaces/IBurnMintERC20.sol";
import {HelperConfig} from "../script/HelperConfig.s.sol";
import {BytecodeChecker} from "../script/utils/BytecodeChecker.sol";

/// @title USD3 CCIP bytecode verification
/// @notice Proves the deployed USD3 CCIP contracts were built from this repo's source with the expected constructor
///         arguments: deploys each locally from source and compares runtime code with the chain the RPC points at.
///         Addresses come from project/; router and RMN proxy from the repo's network config.
///
/// Usage (default profile, the settings the contracts were deployed with):
///   forge script bytecode-checks/VerifyUsd3Bytecode.s.sol --rpc-url $ETHEREUM_MAINNET_RPC_URL
///   forge script bytecode-checks/VerifyUsd3Bytecode.s.sol --rpc-url $ETHEREUM_MAINNET_BASE_1_RPC_URL
contract VerifyUsd3Bytecode is Script, BytecodeChecker {
    uint256 internal constant ETHEREUM = 1;
    uint256 internal constant BASE = 8453;
    uint8 internal constant DECIMALS = 6;
    address internal constant TIMELOCK_7D = 0x3D3C41419Ab401cd25055E8f9421D7D96d887885;
    /// @dev The initial admin passed to the token's initialize() through the proxy constructor.
    address internal constant DEPLOYER = 0x1226858E04b9d077258F153275613734421cD06B;

    function run() external {
        HelperConfig hc = new HelperConfig();
        HelperConfig.NetworkConfig memory cfg = hc.getNetworkConfig(block.chainid);
        address token = hc.getDeployedToken(block.chainid);
        address pool = hc.getDeployedTokenPool(block.chainid);

        if (block.chainid == ETHEREUM) {
            address lockBox = hc.getDeployedLockBox(ETHEREUM);
            _requireExactCodeMatch("ERC20LockBox", lockBox, address(new ERC20LockBox(token)));
            _requireExactCodeMatch(
                "LockReleaseTokenPool",
                pool,
                address(
                    new LockReleaseTokenPool(IERC20(token), DECIMALS, address(0), cfg.rmnProxy, cfg.router, lockBox)
                )
            );
        } else if (block.chainid == BASE) {
            address impl = _implementation(token);
            address proxyAdmin = address(uint160(uint256(vm.load(token, ERC1967Utils.ADMIN_SLOT))));
            _requireExactCodeMatch("BurnMintERC20Transparent", impl, address(new BurnMintERC20Transparent()));
            _requireExactCodeMatch("ProxyAdmin", proxyAdmin, address(new ProxyAdmin(TIMELOCK_7D)));
            // Ownership is storage, so the code match alone does not prove who can upgrade.
            require(ProxyAdmin(proxyAdmin).owner() == TIMELOCK_7D, "ProxyAdmin is not owned by the 7d timelock");
            // The proxy embeds its ProxyAdmin's address, which differs for a local deploy; the reconciled window must
            // hold ProxyAdmin code.
            bytes memory init =
                abi.encodeCall(BurnMintERC20Transparent.initialize, ("USD3", "USD3", DECIMALS, 0, 0, DEPLOYER));
            _requireCodeMatch(
                "USD3 proxy",
                token,
                address(new TransparentUpgradeableProxy(impl, TIMELOCK_7D, init)),
                MatchMode.AllowAddressEmbeds
            );
            _requireExactCodeMatch(
                "BurnMintTokenPool",
                pool,
                address(new BurnMintTokenPool(IBurnMintERC20(token), DECIMALS, address(0), cfg.rmnProxy, cfg.router))
            );
        } else {
            revert("Ethereum or Base only");
        }
    }
}
