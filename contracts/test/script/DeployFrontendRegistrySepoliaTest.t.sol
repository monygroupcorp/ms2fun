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

        // deploy() is called externally (as `forge script`'s run() -> deploy() is not, but a test
        // calling deployer.deploy(...) is), so the addEnsName calls it makes are seen by the
        // registry as coming from `deployer`, not from this test contract. The owner it
        // initializes with must match that — exactly as a real run needs owner == the broadcaster
        // when nodes are supplied at deploy time (see DeployFrontendRegistrySepolia's own require).
        (, address proxy) = deployer.deploy(address(deployer), address(resolver), nodes);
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

    /// @dev Deploys with no nodes, owned by `owner`, then adds both directly as `owner` — deploying
    ///      with the nodes already populated would need owner == `deployer` (deploy()'s own
    ///      addEnsName calls land as `deployer`, the immediate caller, not as whoever called
    ///      `deployer.deploy(...)`), which is not the fact this helper is for.
    function _deployedWithTwoNodes() internal returns (FrontendRegistry registry, bytes32 node1, bytes32 node2) {
        node1 = keccak256("noesis.gwei.domains");
        node2 = keccak256("noesis.wei.domains");
        (, address proxy) = deployer.deploy(owner, address(resolver), new bytes32[](0));
        registry = FrontendRegistry(proxy);

        vm.prank(owner);
        registry.addEnsName(node1);
        vm.prank(owner);
        registry.addEnsName(node2);
    }

    function test_addNodes_addsEachNodeAsTheOwner() public {
        AddFrontendRegistryEnsName adder = new AddFrontendRegistryEnsName();
        // Registry owner is the adder script instance itself: that is what msg.sender reads as,
        // seen by the registry, once `adder.addNodes(...)` is called below — not whoever called
        // `adder.addNodes`, and not any address a `vm.prank` set before this `new` (a prank's
        // one-shot effect lands on the CREATE below, not on a call made after it).
        (, address proxy) = deployer.deploy(address(adder), address(resolver), new bytes32[](0));
        FrontendRegistry registry = FrontendRegistry(proxy);
        bytes32 node = keccak256("ms2fun.wei");

        bytes32[] memory toAdd = new bytes32[](1);
        toAdd[0] = node;
        adder.addNodes(registry, toAdd);

        assertTrue(registry.isEnsNode(node));
        assertEq(registry.getManagedNodes().length, 1);
    }

    function test_addNodes_revertsIfNotCalledByTheOwner() public {
        (FrontendRegistry registry,,) = _deployedWithTwoNodes();
        bytes32[] memory toAdd = new bytes32[](1);
        toAdd[0] = keccak256("ms2fun.wei");

        AddFrontendRegistryEnsName adder = new AddFrontendRegistryEnsName();
        vm.expectRevert();
        adder.addNodes(registry, toAdd);
    }

    function test_publish_pointsEveryManagedNodeInOneCall() public {
        PublishFrontendRegistryRelease publisher = new PublishFrontendRegistryRelease();
        bytes32 node1 = keccak256("noesis.gwei.domains");
        bytes32 node2 = keccak256("noesis.wei.domains");
        // Owned by the publisher script instance, so publisher.publish(...) below is an authorized
        // call; nodes are added directly as that same owner rather than at deploy time (deploy()'s
        // own addEnsName calls would land as `deployer`, not as `publisher`).
        (, address proxy) = deployer.deploy(address(publisher), address(resolver), new bytes32[](0));
        FrontendRegistry registry = FrontendRegistry(proxy);
        vm.prank(address(publisher));
        registry.addEnsName(node1);
        vm.prank(address(publisher));
        registry.addEnsName(node2);
        bytes memory contentHash = hex"e3010170122001020304";

        uint256 nodeCount = publisher.publish(registry, contentHash, "commit-abc1234", "");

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

        PublishFrontendRegistryRelease publisher = new PublishFrontendRegistryRelease();
        vm.expectRevert("PublishFrontendRegistryRelease: no managed ENS nodes");
        publisher.publish(registry, hex"e301", "commit-abc1234", "");
    }
}
