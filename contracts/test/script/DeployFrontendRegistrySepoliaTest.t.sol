// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { DeployFrontendRegistrySepolia } from "../../script/DeployFrontendRegistrySepolia.s.sol";
import { AddFrontendRegistryEnsName } from "../../script/AddFrontendRegistryEnsName.s.sol";
import { PublishFrontendRegistryRelease } from "../../script/PublishFrontendRegistryRelease.s.sol";
import { FrontendRegistry } from "../../src/registry/FrontendRegistry.sol";
import { MockENSResolver } from "../registry/FrontendRegistry.t.sol";

/// @notice The three scripts a Sepolia-owned `FrontendRegistry` is operated with: deploy, add a
///         managed name once it is confirmed, and point every managed name at a release in one
///         call. Each is driven through its own public logic function (`deploy`, `addNodes`,
///         `publish`) rather than through `run()` — `run()`'s `vm.startBroadcast()` has no fixed
///         meaning for `msg.sender` under `forge test` (only `forge script` gives it one via
///         `--account`/`--sender`), which is also why `DeployCore`'s own tests call `deploy()`
///         directly rather than going through `DeploySepolia.run()`. What differs here is a fact
///         about the registry's owner, which these tests control explicitly instead of assuming.
contract DeployFrontendRegistrySepoliaTest is Test {
    MockENSResolver resolver;
    DeployFrontendRegistrySepolia deployer;
    address owner = address(0xDA0);

    function setUp() public {
        resolver = new MockENSResolver();
        deployer = new DeployFrontendRegistrySepolia();
    }

    function test_deploy_initializesWithTheGivenOwnerAndResolver() public {
        (address impl, address proxy) = deployer.deploy(owner, address(resolver), new bytes32[](0));

        FrontendRegistry registry = FrontendRegistry(proxy);
        assertTrue(impl != proxy, "proxy is not the implementation");
        assertEq(registry.owner(), owner);
        assertEq(address(registry.ensResolver()), address(resolver));
        assertEq(registry.getManagedNodes().length, 0);
    }

    function test_deploy_addsEveryNodeSuppliedAtDeployTime() public {
        bytes32[] memory nodes = new bytes32[](2);
        nodes[0] = keccak256("noesis.gwei.domains");
        nodes[1] = keccak256("noesis.wei.domains");

        // deploy() calls addEnsName as the deploying account, so the owner it initializes with
        // must be this test contract — exactly as a real run needs owner == the broadcaster when
        // nodes are supplied at deploy time (see DeployFrontendRegistrySepolia's own require).
        (, address proxy) = deployer.deploy(address(this), address(resolver), nodes);
        FrontendRegistry registry = FrontendRegistry(proxy);

        assertTrue(registry.isEnsNode(nodes[0]));
        assertTrue(registry.isEnsNode(nodes[1]));
        assertEq(registry.getManagedNodes().length, 2);
    }

    function test_deploy_revertsAddingANodeForAnUnrelatedOwner() public {
        bytes32[] memory nodes = new bytes32[](1);
        nodes[0] = keccak256("noesis.gwei.domains");

        // owner is not this test contract, so the registry's own onlyOwner guard refuses the
        // addEnsName call deploy() makes as msg.sender — the same failure a real deploy hits if
        // FRONTEND_REGISTRY_OWNER is set to something other than the broadcasting account.
        vm.expectRevert();
        deployer.deploy(owner, address(resolver), nodes);
    }

    function _deployedWithTwoNodes() internal returns (FrontendRegistry registry, bytes32 node1, bytes32 node2) {
        node1 = keccak256("noesis.gwei.domains");
        node2 = keccak256("noesis.wei.domains");
        bytes32[] memory nodes = new bytes32[](2);
        nodes[0] = node1;
        nodes[1] = node2;
        (, address proxy) = deployer.deploy(owner, address(resolver), nodes);
        registry = FrontendRegistry(proxy);
    }

    function test_addNodes_addsEachNodeAsTheOwner() public {
        (FrontendRegistry registry,,) = _deployedWithTwoNodes();
        bytes32 node3 = keccak256("ms2fun.wei");

        bytes32[] memory toAdd = new bytes32[](1);
        toAdd[0] = node3;
        vm.prank(owner);
        new AddFrontendRegistryEnsName().addNodes(registry, toAdd);

        assertTrue(registry.isEnsNode(node3));
        assertEq(registry.getManagedNodes().length, 3);
    }

    function test_addNodes_revertsIfNotCalledByTheOwner() public {
        (FrontendRegistry registry,,) = _deployedWithTwoNodes();
        bytes32[] memory toAdd = new bytes32[](1);
        toAdd[0] = keccak256("ms2fun.wei");

        vm.expectRevert();
        new AddFrontendRegistryEnsName().addNodes(registry, toAdd);
    }

    function test_publish_pointsEveryManagedNodeInOneCall() public {
        (FrontendRegistry registry, bytes32 node1, bytes32 node2) = _deployedWithTwoNodes();
        bytes memory contentHash = hex"e3010170122001020304";

        vm.prank(owner);
        uint256 nodeCount = new PublishFrontendRegistryRelease().publish(registry, contentHash, "commit-abc1234", "");

        assertEq(nodeCount, 2);
        assertEq(registry.releaseCount(), 1);
        assertEq(resolver.contenthash(node1), contentHash);
        assertEq(resolver.contenthash(node2), contentHash);
        assertEq(registry.nodeRelease(node1), 1);
        assertEq(registry.nodeRelease(node2), 1);
    }

    function test_publish_revertsWithNoManagedNodes() public {
        (, address proxy) = deployer.deploy(owner, address(resolver), new bytes32[](0));
        FrontendRegistry registry = FrontendRegistry(proxy);

        vm.prank(owner);
        vm.expectRevert("PublishFrontendRegistryRelease: no managed ENS nodes");
        new PublishFrontendRegistryRelease().publish(registry, hex"e301", "commit-abc1234", "");
    }
}
