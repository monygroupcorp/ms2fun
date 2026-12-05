// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import { console } from "forge-std/Script.sol";
import { DeployMainnet } from "./DeployMainnet.s.sol";
import { RouteAcquirer } from "../src/shared/RouteAcquirer.sol";
import { UniAlignmentVaultFactory } from "../src/vaults/uni/UniAlignmentVaultFactory.sol";
import { ZAMMAlignmentVaultFactory } from "../src/vaults/zamm/ZAMMAlignmentVaultFactory.sol";

interface IAcquiringVault {
    function acquirer() external view returns (address);
}

/// @title RotateAcquirer
/// @notice Moves every launch vault, and every vault the factories deploy from now on, onto a new
///         `RouteAcquirer`. This is the repair for a routing defect in how a vault buys its token: a
///         new acquirer and one governed batch, not new vaults.
///
/// @dev The acquirer is stateless and ownerless, so any key can deploy it. What it routes through
///      is fixed at construction, so a different route means a different acquirer. The vaults are
///      owned by their factory and the factories by the Timelock, so the rotation itself is a batch
///      the Safe proposes and the Timelock executes:
///
///        - `setDefaultAcquirer(new)` on the Uni and the ZAMM vault factory, for vaults deployed
///          after the batch;
///        - `setVaultAcquirer(vault, new)` on the owning factory, for every Uni and ZAMM vault in the
///          deploy record. The Aave endowment vaults buy nothing and have no acquirer.
///
///      Steps, each its own `--sig`:
///
///        `deployAcquirer()`     broadcast; builds the acquirer from `DeployMainnet`'s config (router,
///                               quoter and the known-venue table). Edit that config, or this function,
///                               first if the repair is a different route.
///        `printRotationBatch()` read-only; prints the batch, the Timelock `propose` calldata the Safe
///                               signs when `TIMELOCK_ADDRESS` is set, and writes the batch as JSON to
///                               `ROTATION_BATCH_OUT` when that is set
///                               (a path under `deployments/`, the one directory forge may write).
///        `verify()`             read-only; fails unless both factories and every vault read back the
///                               new acquirer.
///
///      Inputs: `DEPLOY_RECORD` (the deploy record, `deployments/mainnet.json`), `NEW_ACQUIRER` (for
///      the last two steps). The vault list is the record's: a vault the Timelock deploys after launch
///      is not in it and must be added to the batch by hand.
contract RotateAcquirer is DeployMainnet {
    /// @dev ERC-7821 single-batch mode, the one Solady's Timelock proposes and executes.
    bytes32 internal constant BATCH_MODE = bytes32(uint256(0x01) << 248);

    struct Call {
        address to;
        bytes data;
    }

    /// @dev Not the deploy: this script inherits `DeployMainnet` for its config alone.
    function run() public pure override {
        revert("RotateAcquirer: name a step with --sig: deployAcquirer(), printRotationBatch() or verify()");
    }

    function deployAcquirer() external returns (RouteAcquirer acquirer) {
        NetworkConfig memory cfg = _mainnetConfig();
        vm.startBroadcast();
        acquirer = new RouteAcquirer(cfg.zrouter, cfg.zQuoter, _knownVenues(cfg));
        vm.stopBroadcast();
        console.log("RouteAcquirer deployed at", address(acquirer));
    }

    function printRotationBatch() external {
        address acquirer = _newAcquirer();
        Call[] memory calls = rotationCalls(acquirer);
        console.log("=== The Timelock must execute these calls, as one batch ===");
        for (uint256 i; i < calls.length; i++) {
            console.log("  target:", calls[i].to);
            console.log("  calldata:");
            console.logBytes(calls[i].data);
        }
        bytes memory executionData = _executionData(calls);

        if (vm.envOr("TIMELOCK_ADDRESS", address(0)) != address(0)) {
            console.log("=== The Safe proposes this to the Timelock ===");
            console.log("  target:", vm.envAddress("TIMELOCK_ADDRESS"));
            console.log("  calldata (propose(bytes32,bytes,uint256), the 24h delay):");
            console.logBytes(
                abi.encodeWithSignature("propose(bytes32,bytes,uint256)", BATCH_MODE, executionData, uint256(86_400))
            );
            console.log("  then anyone executes, after the delay, with execute(bytes32,bytes) and the same data");
        }

        string memory out = vm.envOr("ROTATION_BATCH_OUT", string(""));
        if (bytes(out).length > 0) {
            string memory json = "[";
            for (uint256 i; i < calls.length; i++) {
                json = string.concat(
                    json,
                    i == 0 ? "" : ",",
                    '{"to":"',
                    vm.toString(calls[i].to),
                    '","data":"',
                    vm.toString(calls[i].data),
                    '"}'
                );
            }
            vm.writeFile(out, string.concat(json, "]"));
            console.log("batch written to", out);
        }
    }

    function verify() external view {
        address acquirer = _newAcquirer();
        NetworkConfig memory cfg = _mainnetConfig();
        require(
            RouteAcquirer(payable(acquirer)).zRouter() == cfg.zrouter,
            "RotateAcquirer: the new acquirer routes through a different zRouter"
        );
        require(
            RouteAcquirer(payable(acquirer)).zQuoter() == cfg.zQuoter,
            "RotateAcquirer: the new acquirer quotes through a different zQuoter"
        );

        (address uni, address zamm) = _factories();
        require(UniAlignmentVaultFactory(uni).defaultAcquirer() == acquirer, "RotateAcquirer: Uni factory default");
        require(ZAMMAlignmentVaultFactory(zamm).defaultAcquirer() == acquirer, "RotateAcquirer: ZAMM factory default");
        (address[] memory vaults,) = _acquiringVaults();
        for (uint256 i; i < vaults.length; i++) {
            if (IAcquiringVault(vaults[i]).acquirer() != acquirer) {
                console.log("vault not rotated:", vaults[i]);
                revert("RotateAcquirer: a vault still holds another acquirer");
            }
        }
        console.log("both factories and every vault in the record acquire through", acquirer);
        console.log("vaults rotated:", vaults.length);
    }

    /// @notice The rotation batch: both factory defaults, then each vault through its own factory.
    function rotationCalls(address acquirer) public view returns (Call[] memory calls) {
        (address uni, address zamm) = _factories();
        (address[] memory vaults, address[] memory owners) = _acquiringVaults();
        calls = new Call[](2 + vaults.length);
        calls[0] = Call(uni, abi.encodeCall(UniAlignmentVaultFactory.setDefaultAcquirer, (acquirer)));
        calls[1] = Call(zamm, abi.encodeCall(ZAMMAlignmentVaultFactory.setDefaultAcquirer, (acquirer)));
        for (uint256 i; i < vaults.length; i++) {
            calls[2 + i] =
                Call(owners[i], abi.encodeCall(UniAlignmentVaultFactory.setVaultAcquirer, (vaults[i], acquirer)));
        }
    }

    function _newAcquirer() internal view returns (address acquirer) {
        acquirer = vm.envAddress("NEW_ACQUIRER");
        require(acquirer.code.length > 0, "RotateAcquirer: NEW_ACQUIRER holds no code");
    }

    function _record() internal view returns (string memory) {
        return vm.readFile(vm.envString("DEPLOY_RECORD"));
    }

    function _factories() internal view returns (address uni, address zamm) {
        string memory record = _record();
        uni = vm.parseJsonAddress(record, ".factories.UNI");
        zamm = vm.parseJsonAddress(record, ".factories.ZAMM");
        require(uni != address(0) && zamm != address(0), "RotateAcquirer: the record names no Uni or ZAMM factory");
    }

    /// @dev Every Uni and ZAMM vault in the record, with the factory that owns it. The record keeps its
    ///      vault list as a JSON string (see `DeployCore._writeDeploymentJson`).
    function _acquiringVaults() internal view returns (address[] memory vaults, address[] memory owners) {
        (address uni, address zamm) = _factories();
        string memory list = vm.parseJsonString(_record(), ".vaults");
        uint256 total;
        while (vm.keyExistsJson(list, string.concat("$[", vm.toString(total), "]"))) ++total;

        vaults = new address[](total);
        owners = new address[](total);
        uint256 n;
        for (uint256 i; i < total; i++) {
            string memory at = string.concat("$[", vm.toString(i), "]");
            bytes32 kind = keccak256(bytes(vm.parseJsonString(list, string.concat(at, ".type"))));
            address owner = kind == keccak256("UNIv4") ? uni : kind == keccak256("ZAMM") ? zamm : address(0);
            if (owner == address(0)) continue;
            vaults[n] = vm.parseJsonAddress(list, string.concat(at, ".address"));
            owners[n++] = owner;
        }
        assembly {
            mstore(vaults, n)
            mstore(owners, n)
        }
        require(n > 0, "RotateAcquirer: the record lists no Uni or ZAMM vault");
    }

    function _executionData(Call[] memory calls) internal pure returns (bytes memory) {
        Execution[] memory batch = new Execution[](calls.length);
        for (uint256 i; i < calls.length; i++) {
            batch[i] = Execution(calls[i].to, 0, calls[i].data);
        }
        return abi.encode(batch);
    }

    struct Execution {
        address to;
        uint256 value;
        bytes data;
    }
}
