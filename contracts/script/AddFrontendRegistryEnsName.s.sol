// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console } from "forge-std/Script.sol";
import { FrontendRegistry } from "../src/registry/FrontendRegistry.sol";

/// @notice Adds ENS nodes to an already-deployed `FrontendRegistry`, for the case where the nodes
///         were not yet confirmed at deploy time (see `DeployFrontendRegistrySepolia.s.sol`). Must be
///         broadcast by the registry's owner. Run with:
///
///           FRONTEND_REGISTRY=<proxy> FRONTEND_REGISTRY_ENS_NODES=<node1>,<node2> \
///           forge script script/AddFrontendRegistryEnsName.s.sol \
///             --account <keystore> --rpc-url sepolia --broadcast
contract AddFrontendRegistryEnsName is Script {
    function run() external {
        FrontendRegistry registry = FrontendRegistry(vm.envAddress("FRONTEND_REGISTRY"));
        bytes32[] memory nodes = vm.envBytes32("FRONTEND_REGISTRY_ENS_NODES", ",");
        require(nodes.length > 0, "AddFrontendRegistryEnsName: FRONTEND_REGISTRY_ENS_NODES is empty");

        vm.startBroadcast();
        addNodes(registry, nodes);
        vm.stopBroadcast();

        console.log(
            "Remaining manual step per node: the name's owner approves this registry with the "
            "resolver's own approval call so it can call setContenthash. See " "docs/SEPOLIA-DEPLOY-RUNBOOK.md."
        );
    }

    /// @dev The logic alone, with no broadcast cheatcode around it, so a test can exercise it
    ///      directly under whatever caller it sets up.
    function addNodes(FrontendRegistry registry, bytes32[] memory nodes) public {
        for (uint256 i; i < nodes.length; ++i) {
            registry.addEnsName(nodes[i]);
            console.log("Added ENS node:");
            console.logBytes32(nodes[i]);
        }
    }
}
