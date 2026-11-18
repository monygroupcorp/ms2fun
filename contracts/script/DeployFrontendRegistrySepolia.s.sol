// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console } from "forge-std/Script.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { FrontendRegistry } from "../src/registry/FrontendRegistry.sol";

/// @notice Deploys a Sepolia-only `FrontendRegistry`, owned by rth's own key rather than a Timelock —
///         there is no DAO on Sepolia, so the mainnet-governance shape the contract was written for
///         does not apply here. Run with:
///
///           FRONTEND_REGISTRY_ENS_RESOLVER=<resolver> \
///           forge script script/DeployFrontendRegistrySepolia.s.sol \
///             --account <keystore-holding-the-names> --rpc-url sepolia --broadcast
///
///         The owner is the broadcasting account (`msg.sender`), not a separately named address:
///         "owned by your own key directly" means whoever signs this deploy is the one who can
///         later call `addEnsName` and `publishRelease`, so `--account` must be the keystore that
///         holds noesis.gwei.domains and noesis.wei.domains — not the protocol's Sepolia deployer
///         key (`SepoliaSalts.DEPLOYER`), which is a different, unrelated key.
///
///         `FRONTEND_REGISTRY_ENS_RESOLVER` names the contract that actually holds `setContenthash`
///         for noesis.gwei.domains and noesis.wei.domains — the gwei.domains/wei.domains naming
///         system's own resolver, not necessarily the canonical Ethereum Foundation ENS deployment.
///         It is required and never defaulted: a wrong guess here deploys a registry that can never
///         reach the names it is meant to steer, and nothing on chain would say so until the first
///         `publishRelease` call reverts.
///
///         `FRONTEND_REGISTRY_ENS_NODES` is optional — a comma-separated list of the `bytes32` node
///         identifiers the resolver expects (however that system derives them; this script does not
///         assume ENSIP-137 recursive namehash or a flat hash of the name string). Supplying it adds
///         each node with `addEnsName` in the same broadcast. Left unset, the registry deploys with
///         no managed nodes and `addEnsName` is called later, once the two nodes are confirmed.
contract DeployFrontendRegistrySepolia is Script {
    string internal constant DEPLOYMENT_PATH = "./deployments/sepolia-frontend-registry.json";

    function run() external {
        address owner = vm.envOr("FRONTEND_REGISTRY_OWNER", msg.sender);
        address resolver = vm.envAddress("FRONTEND_REGISTRY_ENS_RESOLVER");
        bytes32[] memory nodes = vm.envOr("FRONTEND_REGISTRY_ENS_NODES", ",", new bytes32[](0));
        require(
            nodes.length == 0 || owner == msg.sender,
            "DeployFrontendRegistrySepolia: FRONTEND_REGISTRY_ENS_NODES needs an owner the broadcaster "
            "can call addEnsName as; add nodes later with AddFrontendRegistryEnsName.s.sol instead"
        );

        vm.startBroadcast();
        (address impl, address proxy) = deploy(owner, resolver, nodes);
        vm.stopBroadcast();

        console.log("FrontendRegistry implementation:", impl);
        console.log("FrontendRegistry proxy:", proxy);
        console.log("Owner:", owner);
        console.log("ENS resolver:", resolver);
        console.log("Managed nodes added this run:", nodes.length);
        console.log(
            "Remaining manual step: on each managed name, the name's owner approves this proxy "
            "address with the resolver's own approval call so the registry can call setContenthash. "
            "No contract can self-authorize that; see docs/SEPOLIA-DEPLOY-RUNBOOK.md."
        );

        _writeDeploymentRecord(impl, proxy, owner, resolver, nodes);
    }

    /// @dev The deploy logic alone, with no broadcast cheatcode around it, so a test can exercise it
    ///      directly under whatever caller it sets up rather than through `forge script`'s notion of
    ///      the broadcasting account.
    function deploy(address owner, address resolver, bytes32[] memory nodes)
        public
        returns (address impl, address proxy)
    {
        FrontendRegistry implementation = new FrontendRegistry();
        proxy = LibClone.deployERC1967(address(implementation));
        FrontendRegistry registry = FrontendRegistry(proxy);
        registry.initialize(owner, resolver);

        for (uint256 i; i < nodes.length; ++i) {
            registry.addEnsName(nodes[i]);
        }

        impl = address(implementation);
    }

    function _writeDeploymentRecord(
        address impl,
        address proxy,
        address owner,
        address resolver,
        bytes32[] memory nodes
    ) internal {
        string memory root = "frontendRegistrySepolia";
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeAddress(root, "implementation", impl);
        vm.serializeAddress(root, "proxy", proxy);
        vm.serializeAddress(root, "owner", owner);
        vm.serializeAddress(root, "ensResolver", resolver);
        string memory out = vm.serializeBytes32(root, "ensNodesAddedAtDeploy", nodes);
        vm.writeJson(out, DEPLOYMENT_PATH);
    }
}
