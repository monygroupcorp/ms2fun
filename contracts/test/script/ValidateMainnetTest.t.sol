// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { Test } from "forge-std/Test.sol";
import { ValidateMainnet } from "../../script/ValidateMainnet.s.sol";
import { SepoliaSalts } from "../../script/SepoliaSalts.sol";
import { CREATEX, ICreateX } from "../../src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";

/// @dev Runs the real `ValidateMainnet` checks against an in-memory deployment record. Only the record
///      is overridden, never a check.
contract ValidateMainnetHarness is ValidateMainnet {
    string private record;

    function setRecord(string memory record_) external {
        record = record_;
    }

    function _deploymentJson() internal view override returns (string memory) {
        return record;
    }
}

/// @notice The registry leg of the mainnet validator, which needs no deployed protocol: the six
///         proxy addresses are a function of the salt set and the deployer alone, so they are etched
///         here at the addresses CreateX derives and the record is varied around them.
///
///         The other three legs (presets, governance, vaults) read a whole mainnet deploy and are
///         proven against the fork rehearsal, which runs the validator green and then reds it on
///         four altered forks (`app/scripts/dev-chain/fork-rehearsal-mainnet.ts`, step 9).
///
///         Vacuity check: delete the address comparison in `_checkRegistry` and
///         `test_redsWhenTheRecordMovesARegistry` passes `checkRegistries()`; delete the
///         implementation read and `test_redsOnAProxyWithNoImplementation` does.
contract ValidateMainnetTest is Test {
    bytes32 constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes constant SOME_CODE = hex"6001600055";

    ValidateMainnetHarness validator;
    address[6] registries;
    address implementation = makeAddr("implementation");

    function setUp() public {
        vm.etch(CREATEX, CREATEX_BYTECODE);
        vm.etch(implementation, SOME_CODE);
        bytes32[6] memory salts = [
            SepoliaSalts.MASTER_REGISTRY,
            SepoliaSalts.TREASURY,
            SepoliaSalts.QUEUE_MANAGER,
            SepoliaSalts.GLOBAL_MSG_REG,
            SepoliaSalts.ALIGNMENT_REG,
            SepoliaSalts.COMPONENT_REG
        ];
        for (uint256 i; i < 6; i++) {
            registries[i] = ICreateX(CREATEX)
                .computeCreate3Address(
                    keccak256(abi.encodePacked(uint256(uint160(SepoliaSalts.DEPLOYER)), salts[i])), CREATEX
                );
            vm.etch(registries[i], SOME_CODE);
            vm.store(registries[i], IMPLEMENTATION_SLOT, bytes32(uint256(uint160(implementation))));
        }
        validator = new ValidateMainnetHarness();
        validator.setRecord(_record(SepoliaSalts.DEPLOYER, registries));
    }

    function test_greenOnTheDerivedAddresses() public view {
        validator.checkRegistries();
    }

    function test_redsWhenTheRecordMovesARegistry() public {
        address[6] memory moved = registries;
        moved[4] = makeAddr("elsewhere");
        vm.etch(moved[4], SOME_CODE);
        validator.setRecord(_record(SepoliaSalts.DEPLOYER, moved));
        vm.expectPartialRevert(bytes4(keccak256("Error(string)")));
        validator.checkRegistries();
    }

    function test_redsOnAProxyWithNoImplementation() public {
        vm.store(registries[0], IMPLEMENTATION_SLOT, bytes32(0));
        vm.expectRevert(bytes("MasterRegistry: the proxy points at no implementation with code"));
        validator.checkRegistries();
    }

    function test_redsOnAnEmptyRegistryAddress() public {
        vm.etch(registries[5], "");
        vm.expectRevert(bytes("ComponentRegistry: no code at the derived address"));
        validator.checkRegistries();
    }

    function test_redsOnAForeignDeployer() public {
        validator.setRecord(_record(makeAddr("another deployer"), registries));
        vm.expectRevert(bytes("ValidateMainnet: the record's deployer is not the address the salt set is bound to"));
        validator.checkRegistries();
    }

    function test_runRefusesAnotherChain() public {
        vm.chainId(11155111);
        vm.expectRevert(bytes("ValidateMainnet: not running against chain id 1"));
        validator.run();
    }

    function _record(address deployer, address[6] memory r) internal pure returns (string memory) {
        return string.concat(
            '{"chainId":1,"deployer":"',
            vm.toString(deployer),
            '","contracts":{"MasterRegistry":"',
            vm.toString(r[0]),
            '","ProtocolTreasury":"',
            vm.toString(r[1]),
            '","FeaturedQueueManager":"',
            vm.toString(r[2]),
            '","GlobalMessageRegistry":"',
            vm.toString(r[3]),
            '","AlignmentRegistry":"',
            vm.toString(r[4]),
            '","ComponentRegistry":"',
            vm.toString(r[5]),
            '"},"vaults":"[]"}'
        );
    }
}
