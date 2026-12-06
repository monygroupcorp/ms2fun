// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { ERC1155Factory } from "../../src/factories/erc1155/ERC1155Factory.sol";
import { ERC1155Instance, EditionClosed, EditionAlreadyMinted } from "../../src/factories/erc1155/ERC1155Instance.sol";
import { MockMasterRegistry } from "../mocks/MockMasterRegistry.sol";
import { FreeMintParams } from "../../src/interfaces/IFactoryTypes.sol";
import { GatingScope } from "../../src/gating/IGatingModule.sol";
import { ComponentRegistry } from "../../src/registry/ComponentRegistry.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { CREATEX } from "../../src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";

contract EditionPathReviewVault {
    uint256 public received;

    function supportsCapability(bytes32) external pure returns (bool) {
        return true;
    }

    function vaultType() external pure returns (string memory) {
        return "UniswapV4LP";
    }

    function receiveContribution(Currency, uint256 amount, address) external payable {
        received += amount;
    }

    receive() external payable { }
}

/// @notice Proofs for the 2026-11-10 review of the ERC1155 edition path
///         (`contracts/audits/2026-11-10-erc1155-edition-path.md`). Each test PASSES when the behaviour
///         the report describes is present.
contract ERC1155EditionPathReviewTest is Test {
    ERC1155Factory internal factory;
    MockMasterRegistry internal registry;
    EditionPathReviewVault internal vault;

    address internal protocol = makeAddr("protocol");
    address internal creator = makeAddr("creator");
    address internal stranger = makeAddr("stranger");

    uint256 internal constant PRICE = 0.01 ether;
    uint256 internal _salt;

    function setUp() public {
        vm.etch(CREATEX, CREATEX_BYTECODE);
        vm.startPrank(protocol);
        registry = new MockMasterRegistry();
        vault = new EditionPathReviewVault();
        ComponentRegistry componentImpl = new ComponentRegistry();
        ComponentRegistry components = ComponentRegistry(LibClone.deployERC1967(address(componentImpl)));
        components.initialize(protocol);
        // No `setProtocolTreasury`: the factory as it stands between its constructor and that call.
        factory = new ERC1155Factory(
            address(registry), makeAddr("gmr"), address(components), address(0xBEEF), address(new ERC1155Instance())
        );
        vm.stopPrank();
        vm.warp(1_700_000_000);
    }

    function _deploy() internal returns (ERC1155Instance) {
        _salt++;
        vm.prank(creator);
        address inst = factory.createInstance(
            bytes32(_salt),
            ERC1155Factory.CreateParams({
                name: string(abi.encodePacked("Review", vm.toString(_salt))),
                symbol: "",
                metadataURI: "ipfs://meta",
                creator: creator,
                vault: address(vault),
                styleUri: "",
                gatingModule: address(0),
                freeMint: FreeMintParams({ allocation: 0, scope: GatingScope.BOTH })
            })
        );
        return ERC1155Instance(payable(inst));
    }

    function _addEdition(ERC1155Instance inst, uint256 openTime, uint256 closeTime, uint256 maxPerWallet)
        internal
        returns (uint256)
    {
        vm.prank(creator);
        inst.addEdition(
            "Piece",
            PRICE,
            0,
            "ipfs://edition",
            ERC1155Instance.PricingModel.UNLIMITED,
            0,
            openTime,
            0,
            closeTime,
            maxPerWallet
        );
        return inst.nextEditionId() - 1;
    }

    function _mint(ERC1155Instance inst, address who, uint256 id, uint256 amount) internal {
        vm.deal(who, 10 ether);
        vm.prank(who);
        inst.mint{ value: PRICE * amount }(id, amount, "", "", 0);
    }

    /// I-1: `_validateSchedule` compares the close time against a non-zero `openTime` and never against
    ///      the clock, so an `openTime` already in the past lets an edition be created already closed,
    ///      against the comment that it is "never created ... into a window already over".
    function test_I1_anEditionCanBeCreatedAlreadyClosed() public {
        ERC1155Instance inst = _deploy();
        uint256 id = _addEdition(inst, block.timestamp - 2 days, block.timestamp - 1 days, 0);

        assertEq(inst.editionCloseTime(id), block.timestamp - 1 days, "created with a close time in the past");
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        vm.expectRevert(EditionClosed.selector);
        inst.mint{ value: PRICE }(id, 1, "", "", 0);
    }

    /// I-2: the schedule locks at the first mint, and anyone can make that mint, so a creator's
    ///      correction window on an edition that opens at once is as long as nobody else buys.
    function test_I2_aStrangersFirstMintFreezesTheSchedule() public {
        ERC1155Instance inst = _deploy();
        // The creator meant a week and typed an hour.
        uint256 id = _addEdition(inst, 0, block.timestamp + 1 hours, 0);

        _mint(inst, stranger, id, 1);

        vm.prank(creator);
        vm.expectRevert(EditionAlreadyMinted.selector);
        inst.setEditionSchedule(id, block.timestamp + 7 days, 0);
    }

    /// I-3: the per-wallet ceiling counts per address, so one person with N addresses takes N times it.
    function test_I3_theCeilingBindsAnAddressNotAPerson() public {
        ERC1155Instance inst = _deploy();
        uint256 id = _addEdition(inst, 0, 0, 1);

        for (uint256 i = 0; i < 5; i++) {
            _mint(inst, address(uint160(0xA000 + i)), id, 1);
        }
        assertEq(inst.getEdition(id).minted, 5, "five addresses, five tokens, under a ceiling of one");
    }

    /// I-4 (carried from the 2026-09-17 audit, Info): a collection created while the factory's
    ///      treasury is unset is bound to a zero treasury for life, since the clone's copy is set once
    ///      in `initialize` with no setter, and every withdraw leaves its 1% in the collection.
    function test_I4_aZeroTreasuryCollectionStrandsTheProtocolLeg() public {
        assertEq(factory.protocolTreasury(), address(0));
        ERC1155Instance inst = _deploy();
        uint256 id = _addEdition(inst, 0, 0, 0);
        _mint(inst, stranger, id, 100);

        uint256 proceeds = PRICE * 100;
        vm.prank(creator);
        inst.withdraw(proceeds);

        assertEq(inst.protocolTreasury(), address(0), "bound to no treasury");
        assertEq(inst.totalWithdrawn(), proceeds, "all proceeds booked as withdrawn");
        assertEq(address(inst).balance, proceeds / 100, "the 1% leg stays in the collection");

        // Setting the factory's treasury afterwards does not reach a collection already created.
        vm.prank(protocol);
        factory.setProtocolTreasury(makeAddr("treasury"));
        assertEq(inst.protocolTreasury(), address(0), "still none");
    }
}
