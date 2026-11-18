// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console } from "forge-std/Script.sol";
import { FrontendRegistry } from "../src/registry/FrontendRegistry.sol";
import { IFrontendRegistry } from "../src/registry/interfaces/IFrontendRegistry.sol";

/// @notice Points every ENS node `FrontendRegistry` manages at one new release, in one broadcast
///         instead of one wallet signature per name. This is the call `pnpm release:point <cid>`
///         wraps (see `app/scripts/release-point.ts`) — that script derives `CONTENT_HASH` from the
///         CID using the ENSIP-7 `ipfs-ns` encoding and shells out here. Must be broadcast by the
///         registry's owner. Run with:
///
///           FRONTEND_REGISTRY=<proxy> CONTENT_HASH=<ensip7-hex> VERSION=<semver> NOTES=<text> \
///           forge script script/PublishFrontendRegistryRelease.s.sol \
///             --account <keystore> --rpc-url sepolia --broadcast
contract PublishFrontendRegistryRelease is Script {
    function run() external {
        FrontendRegistry registry = FrontendRegistry(vm.envAddress("FRONTEND_REGISTRY"));
        bytes memory contentHash = vm.envBytes("CONTENT_HASH");
        string memory version = vm.envString("VERSION");
        string memory notes = vm.envOr("NOTES", string(""));

        vm.startBroadcast();
        uint256 nodeCount = publish(registry, contentHash, version, notes);
        vm.stopBroadcast();

        console.log("Published release", version);
        console.log("Nodes updated:", nodeCount);
        console.log("Release count is now:", registry.releaseCount());
    }

    /// @dev The logic alone, with no broadcast cheatcode around it, so a test can exercise it
    ///      directly under whatever caller it sets up.
    function publish(FrontendRegistry registry, bytes memory contentHash, string memory version, string memory notes)
        public
        returns (uint256 nodeCount)
    {
        bytes32[] memory nodes = registry.getManagedNodes();
        require(nodes.length > 0, "PublishFrontendRegistryRelease: no managed ENS nodes");

        registry.publishRelease(
            IFrontendRegistry.ReleaseType.SITE_ONLY, contentHash, version, notes, new address[](0), nodes
        );
        nodeCount = nodes.length;
    }
}
