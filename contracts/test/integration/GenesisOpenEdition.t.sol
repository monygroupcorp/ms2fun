// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { ERC1155Factory } from "../../src/factories/erc1155/ERC1155Factory.sol";
import { ERC1155Instance, EditionClosed, EditionNotOpen } from "../../src/factories/erc1155/ERC1155Instance.sol";
import { FreeMintParams } from "../../src/interfaces/IFactoryTypes.sol";
import { GatingScope } from "../../src/gating/IGatingModule.sol";
import { ComponentRegistry } from "../../src/registry/ComponentRegistry.sol";
import { MockMasterRegistry } from "../mocks/MockMasterRegistry.sol";
import { MockFamilyVault } from "../mocks/MockFamilyVault.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { CREATEX } from "../../src/shared/CreateXConstants.sol";
import { CREATEX_BYTECODE } from "createx-forge/script/CreateX.d.sol";

/// @notice The first collection as ruled for launch, replayed end to end before it meets real money:
///         a timed open edition on the ERC-1155 rail at 0.01 ETH a piece, open supply, minting for
///         72 hours, created and later withdrawn by the creator's own wallet.
/// @dev Created the way the app's wizard creates it: `ERC1155Factory.createInstance` from the creator,
///      then `addEdition` with the argument order `editionDraftToAddEditionArgs` produces
///      (title, price, supply, uri, model, rate, openTime, freeMintAlloc, closeTime, maxPerWallet).
contract GenesisOpenEditionTest is Test {
    uint256 internal constant PRICE = 0.01 ether;
    uint256 internal constant WINDOW = 72 hours;

    ERC1155Factory internal factory;
    MockMasterRegistry internal registry;
    MockFamilyVault internal vault;

    address internal protocol = makeAddr("protocol");
    address internal treasury = makeAddr("treasury");
    address internal creator = makeAddr("creator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    ERC1155Instance internal drop;
    uint256 internal editionId;
    uint256 internal openTime;
    uint256 internal closeTime;

    function setUp() public {
        vm.etch(CREATEX, CREATEX_BYTECODE);
        vm.warp(1_763_400_000);

        vm.startPrank(protocol);
        registry = new MockMasterRegistry();
        ComponentRegistry components = ComponentRegistry(LibClone.deployERC1967(address(new ComponentRegistry())));
        components.initialize(protocol);
        factory = new ERC1155Factory(
            address(registry), makeAddr("gmr"), address(components), address(0xBEEF), address(new ERC1155Instance())
        );
        factory.setProtocolTreasury(treasury);
        vm.stopPrank();

        // A liquidity-family alignment vault, as every launch target deploys.
        vault = new MockFamilyVault("UniswapV4LP");

        vm.prank(creator);
        drop = ERC1155Instance(
            payable(factory.createInstance(
                    bytes32(abi.encodePacked(address(factory), uint8(0x00), bytes11(uint88(1)))),
                    ERC1155Factory.CreateParams({
                        name: "Genesis",
                        symbol: "",
                        metadataURI: "ipfs://genesis",
                        creator: creator,
                        vault: address(vault),
                        styleUri: "",
                        gatingModule: address(0),
                        freeMint: FreeMintParams({ allocation: 0, scope: GatingScope.BOTH })
                    })
                ))
        );

        // Scheduled an hour out, so the test can stand before the open as well as after the close.
        openTime = block.timestamp + 1 hours;
        closeTime = openTime + WINDOW;
        vm.prank(creator);
        drop.addEdition(
            "Genesis",
            PRICE,
            0, // open supply
            "ipfs://genesis/1",
            ERC1155Instance.PricingModel.UNLIMITED,
            0,
            openTime,
            0, // no free-mint reserve
            closeTime,
            0 // no per-wallet ceiling
        );
        editionId = drop.nextEditionId() - 1;

        vm.deal(alice, 1 ether);
        vm.deal(bob, 1 ether);
        vm.deal(carol, 1 ether);
    }

    function _mint(address who, uint256 amount) internal {
        vm.prank(who);
        drop.mint{ value: PRICE * amount }(editionId, amount, "", "", 0);
    }

    function test_genesis_mintRevertsBeforeOpen() public {
        vm.warp(openTime - 1);
        vm.prank(alice);
        vm.expectRevert(EditionNotOpen.selector);
        drop.mint{ value: PRICE }(editionId, 1, "", "", 0);
    }

    function test_genesis_mintRevertsAtAndAfterClose() public {
        vm.warp(closeTime);
        vm.prank(alice);
        vm.expectRevert(EditionClosed.selector);
        drop.mint{ value: PRICE }(editionId, 1, "", "", 0);

        vm.warp(closeTime + 1 days);
        vm.prank(bob);
        vm.expectRevert(EditionClosed.selector);
        drop.mint{ value: PRICE }(editionId, 1, "", "", 0);
    }

    /// The whole drop: three collectors across the window, the window closes, the creator withdraws.
    function test_genesis_threeWalletsThenWithdrawPays80_19_1() public {
        vm.warp(openTime);
        _mint(alice, 1);
        vm.warp(openTime + 36 hours);
        _mint(bob, 3);
        vm.warp(closeTime - 1);
        _mint(carol, 7);

        assertEq(drop.balanceOf(alice, editionId), 1, "alice holds 1");
        assertEq(drop.balanceOf(bob, editionId), 3, "bob holds 3");
        assertEq(drop.balanceOf(carol, editionId), 7, "carol holds 7");

        uint256 raised = PRICE * 11;
        assertEq(address(drop).balance, raised, "every wei paid sits in the instance until withdraw");

        vm.warp(closeTime);
        uint256 creatorBefore = creator.balance;
        uint256 vaultBefore = address(vault).balance;
        uint256 treasuryBefore = treasury.balance;

        vm.prank(creator);
        drop.withdraw(raised);

        uint256 toCreator = creator.balance - creatorBefore;
        uint256 toVault = address(vault).balance - vaultBefore;
        uint256 toTreasury = treasury.balance - treasuryBefore;

        assertEq(toTreasury, raised / 100, "1% to the protocol treasury, to the wei");
        assertEq(toVault, (raised * 19) / 100, "19% to the alignment vault, to the wei");
        assertEq(toCreator, (raised * 80) / 100, "80% to the creator, to the wei");
        assertEq(toCreator + toVault + toTreasury, raised, "nothing created, nothing lost");
        assertEq(address(drop).balance, 0, "the instance keeps nothing");
    }

    function test_genesis_onlyTheCreatorWithdraws() public {
        vm.warp(openTime);
        _mint(alice, 1);
        vm.prank(alice);
        vm.expectRevert();
        drop.withdraw(PRICE);
    }
}
