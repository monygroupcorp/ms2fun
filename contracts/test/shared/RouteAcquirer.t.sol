// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import { RouteAcquirer } from "../../src/shared/RouteAcquirer.sol";
import { MockZQuoter } from "../mocks/MockZQuoter.sol";
import { MockERC20 } from "../mocks/MockERC20.sol";

/// @notice zRouter stand-in that records which TYPED leg the acquirer dispatched to and mints the
///         configured output. Enforces `amountOut >= amountLimit` (like the real router) so a minOut
///         breach reverts here. Has NO snwap/snwapMulti — the acquirer must never reach for one.
contract AcquireRecordingRouter {
    enum Leg {
        NONE,
        V2,
        V3,
        V4,
        VZ
    }

    MockERC20 public immutable tokenOut;

    Leg public lastLeg;
    uint256 public lastFee; // v3/v4 swapFee or ZAMM feeOrHook
    int24 public lastTickSpace;
    uint256 public lastDeadline;
    address public lastTo;
    uint256 public lastValue;
    uint256 public refund; // ETH sent back to the caller after a swap, to model a refunding router

    // Configured outputs, keyed so a "deeper" pool can out-quote the hardcoded fallback fee.
    mapping(uint256 => uint256) public v4OutByFee;
    mapping(uint256 => uint256) public v3OutByFee;
    mapping(uint256 => uint256) public vzOutByFee;
    uint256 public v2Out;

    constructor(MockERC20 _tokenOut) {
        tokenOut = _tokenOut;
    }

    function setV4Out(uint24 fee, uint256 out) external {
        v4OutByFee[fee] = out;
    }

    function setV3Out(uint24 fee, uint256 out) external {
        v3OutByFee[fee] = out;
    }

    function setVZOut(uint256 feeOrHook, uint256 out) external {
        vzOutByFee[feeOrHook] = out;
    }

    function setV2Out(uint256 out) external {
        v2Out = out;
    }

    function setRefund(uint256 r) external {
        refund = r;
    }

    function _deliver(
        Leg leg,
        uint256 fee,
        int24 tickSpace,
        address to,
        uint256 amountOut,
        uint256 amountLimit,
        uint256 deadline
    ) internal returns (uint256) {
        require(amountOut >= amountLimit, "RecordingRouter: insufficient output");
        lastLeg = leg;
        lastFee = fee;
        lastTickSpace = tickSpace;
        lastTo = to;
        lastDeadline = deadline;
        lastValue = msg.value;
        tokenOut.mint(to, amountOut);
        if (refund != 0) {
            (bool ok,) = msg.sender.call{ value: refund }("");
            require(ok, "RecordingRouter: refund rejected");
        }
        return amountOut;
    }

    function swapV4(
        address to,
        bool,
        uint24 swapFee,
        int24 tickSpace,
        address,
        address,
        uint256,
        uint256 amountLimit,
        uint256 deadline
    ) external payable returns (uint256 amountIn, uint256 amountOut) {
        amountOut = _deliver(Leg.V4, swapFee, tickSpace, to, v4OutByFee[swapFee], amountLimit, deadline);
        amountIn = msg.value;
    }

    function swapV3(address to, bool, uint24 swapFee, address, address, uint256, uint256 amountLimit, uint256 deadline)
        external
        payable
        returns (uint256 amountIn, uint256 amountOut)
    {
        amountOut = _deliver(Leg.V3, swapFee, int24(0), to, v3OutByFee[swapFee], amountLimit, deadline);
        amountIn = msg.value;
    }

    function swapV2(address to, bool, address, address, uint256, uint256 amountLimit, uint256 deadline)
        external
        payable
        returns (uint256 amountIn, uint256 amountOut)
    {
        amountOut = _deliver(Leg.V2, 0, int24(0), to, v2Out, amountLimit, deadline);
        amountIn = msg.value;
    }

    address public lastVZTokenOut;
    uint256 public lastVZIdOut;

    function swapVZ(
        address to,
        bool,
        uint256 feeOrHook,
        address,
        address tokenOut_,
        uint256,
        uint256 idOut,
        uint256,
        uint256 amountLimit,
        uint256 deadline
    ) external payable returns (uint256 amountIn, uint256 amountOut) {
        lastVZTokenOut = tokenOut_;
        lastVZIdOut = idOut;
        amountOut = _deliver(Leg.VZ, feeOrHook, int24(0), to, vzOutByFee[feeOrHook], amountLimit, deadline);
        amountIn = msg.value;
    }

    receive() external payable { }
}

/// @notice Quoter whose reply is hand-encoded, so a test can put ANY word in the `source` slot —
///         including members that exist upstream and not in our mirror — and can truncate the reply.
///         A normal Solidity mock cannot express this: its own enum type would reject the value first.
///         It answers every selector the same way, so the per-venue sweep sees the same reply too.
contract RawReplyQuoter {
    uint256 public source;
    uint256 public feeBps;
    uint256 public amountOut;
    uint256 public replyWords = 5; // full head: four `best` words + the offset to `quotes`

    function set(uint256 _source, uint256 _feeBps, uint256 _amountOut) external {
        source = _source;
        feeBps = _feeBps;
        amountOut = _amountOut;
    }

    function setReplyWords(uint256 n) external {
        replyWords = n;
    }

    fallback(bytes calldata) external returns (bytes memory) {
        bytes memory full = abi.encode(source, feeBps, uint256(1 ether), amountOut, uint256(0xa0), uint256(0));
        uint256 n = replyWords * 32;
        if (n >= full.length) return full;
        bytes memory out = new bytes(n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = full[i];
        }
        return out;
    }
}

/// @notice The canonical zQuoter's per-venue surface, with the aggregate `getQuotes` reverting by
///         default — the mainnet shape for CULT, where one broken candidate takes the aggregate down.
///         Each candidate can be told to answer, revert, or burn every unit of gas it is given.
contract VenueQuoter {
    enum Mode {
        QUOTE,
        REVERT,
        BURN
    }

    // venue: 0 UNI_V2, 1 SUSHI, 2 ZAMM, 3 UNI_V3, 4 UNI_V4; tier in bps (V2 legs use 0).
    mapping(uint256 => mapping(uint256 => uint256)) public out;
    mapping(uint256 => mapping(uint256 => Mode)) public mode;
    uint256 public calls;

    function setOut(uint256 venue, uint256 tier, uint256 amountOut) external {
        out[venue][tier] = amountOut;
    }

    function setMode(uint256 venue, uint256 tier, Mode m) external {
        mode[venue][tier] = m;
    }

    function getQuotes(bool, address, address, uint256) external pure returns (uint256) {
        revert("aggregate walks a broken pool");
    }

    function _answer(uint256 venue, uint256 tier) internal view returns (uint256, uint256) {
        Mode m = mode[venue][tier];
        if (m == Mode.REVERT) revert("broken pool");
        if (m == Mode.BURN) {
            assembly {
                invalid()
            }
        }
        return (1 ether, out[venue][tier]);
    }

    function quoteV2(bool, address, address, uint256, bool sushi) external view returns (uint256, uint256) {
        return _answer(sushi ? 1 : 0, 0);
    }

    function quoteZAMM(bool, uint256 feeOrHook, address, address, uint256, uint256, uint256)
        external
        view
        returns (uint256, uint256)
    {
        return _answer(2, feeOrHook);
    }

    function quoteV3(bool, address, address, uint24 fee, uint256) external view returns (uint256, uint256) {
        return _answer(3, fee / 100);
    }

    function quoteV4(bool, address, address, uint24 fee, int24 tickSpacing, address, uint256)
        external
        view
        returns (uint256, uint256)
    {
        // A wrong pairing would quote a pool the dispatch then cannot reach.
        uint256 tier = fee / 100;
        int24 want = tier == 1 ? int24(1) : tier == 5 ? int24(10) : tier == 30 ? int24(60) : int24(200);
        require(tickSpacing == want, "fee/spacing pairing");
        return _answer(4, tier);
    }
}

/// @notice The decode shape the acquisition leg used to have: the reply read through a typed
///         FIVE-member enum inside a `try`/`catch` whose stated contract was "a quoter that reverts
///         or is not a contract degrades to the fallback". Kept as a CONTROL so the tests below are
///         not vacuous — it shows the same inputs that now degrade used to revert past the catch.
interface ILegacyFiveMemberQuoter {
    enum AMM {
        UNI_V2,
        SUSHI,
        ZAMM,
        UNI_V3,
        UNI_V4
    }

    struct Quote {
        AMM source;
        uint256 feeBps;
        uint256 amountIn;
        uint256 amountOut;
    }

    function getQuotes(bool exactOut, address tokenIn, address tokenOut, uint256 swapAmount)
        external
        view
        returns (Quote memory best, Quote[] memory quotes);
}

contract LegacyFiveMemberDecode {
    /// @return caught true if the `catch` clause actually ran. For a REPLY-decode failure it does
    ///         not: the callee returned fine and the decode runs in this frame, past the catch — so
    ///         this function reverts rather than returning either value.
    function readCaught(address q) external view returns (bool caught) {
        try ILegacyFiveMemberQuoter(q).getQuotes(false, address(0), address(1), 1 ether) returns (
            ILegacyFiveMemberQuoter.Quote memory, ILegacyFiveMemberQuoter.Quote[] memory
        ) {
            return false;
        } catch {
            return true;
        }
    }
}

contract RouteAcquirerTest is Test {
    AcquireRecordingRouter internal router;
    MockZQuoter internal quoter;
    MockERC20 internal token;
    RouteAcquirer internal acquirer;

    uint256 internal constant ETH_IN = 1 ether;
    // Uni fixed-pool fallback params (mirror the vault's zRouterFee / zRouterTickSpacing 3000/60).
    uint24 internal constant FIXED_FEE = 3000;
    int24 internal constant FIXED_TICK = 60;
    // ZAMM fixed-pool fallback feeOrHook.
    uint256 internal constant FIXED_FEEORHOOK = 100;

    function setUp() public {
        token = new MockERC20("Align", "ALGN");
        router = new AcquireRecordingRouter(token);
        quoter = new MockZQuoter();
        acquirer = new RouteAcquirer(address(router), address(quoter), new RouteAcquirer.KnownVenue[](0));
        vm.deal(address(this), 100 ether);
    }

    function _with(address zQuoter) internal returns (RouteAcquirer) {
        return new RouteAcquirer(address(router), zQuoter, new RouteAcquirer.KnownVenue[](0));
    }

    function _callV4(RouteAcquirer a, uint256 minOut) internal returns (uint256) {
        return a.acquireV4{ value: ETH_IN }(address(token), minOut, FIXED_FEE, FIXED_TICK);
    }

    function _callV4(uint256 minOut) internal returns (uint256) {
        return _callV4(acquirer, minOut);
    }

    // ── Construction ────────────────────────────────────────────────────────────────────────────

    function test_constructor_rejectsZeroRouter() public {
        vm.expectRevert(RouteAcquirer.InvalidAddress.selector);
        new RouteAcquirer(address(0), address(quoter), new RouteAcquirer.KnownVenue[](0));
    }

    // ── Typed dispatch: each reachable source maps to its own leg ──────────────────────────────

    function test_dispatch_uniV4() public {
        // feeBps 5 -> fee 500 / spacing 10
        router.setV4Out(500, 3e18);
        quoter.setBest(MockZQuoter.AMM.UNI_V4, 5, ETH_IN, 3e18);
        uint256 got = _callV4(1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V4), "V4 leg");
        assertEq(router.lastFee(), 500, "fee 500");
        assertEq(router.lastTickSpace(), int24(10), "spacing 10");
        assertEq(got, 3e18, "returns router output");
        assertEq(token.balanceOf(address(this)), 3e18, "tokens to caller");
    }

    function test_dispatch_zamm() public {
        router.setVZOut(30, 4e18);
        quoter.setBest(MockZQuoter.AMM.ZAMM, 30, ETH_IN, 4e18);
        uint256 got = _callV4(1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.VZ), "VZ leg");
        assertEq(router.lastFee(), 30, "feeOrHook 30");
        assertTrue(router.lastDeadline() != type(uint256).max, "hooked ZAMM (deadline != max)");
        assertEq(got, 4e18, "returns router output");
    }

    function test_dispatch_uniV3() public {
        router.setV3Out(3000, 5e18); // feeBps 30 -> v3 fee 3000
        quoter.setBest(MockZQuoter.AMM.UNI_V3, 30, ETH_IN, 5e18);
        uint256 got = _callV4(1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V3), "V3 leg");
        assertEq(router.lastFee(), 3000, "v3 fee 3000");
        assertEq(got, 5e18);
    }

    function test_dispatch_uniV2_normalDeadline() public {
        router.setV2Out(2e18);
        quoter.setBest(MockZQuoter.AMM.UNI_V2, 30, ETH_IN, 2e18);
        _callV4(1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V2), "V2 leg");
        assertTrue(router.lastDeadline() != type(uint256).max, "uni v2 uses a normal deadline");
    }

    function test_dispatch_sushi_maxDeadlineSentinel() public {
        router.setV2Out(2e18);
        quoter.setBest(MockZQuoter.AMM.SUSHI, 30, ETH_IN, 2e18);
        _callV4(1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V2), "V2 leg");
        assertEq(router.lastDeadline(), type(uint256).max, "sushi uses the max-deadline sentinel");
    }

    // ── Selection: best route picks the deeper pool, not the hardcoded fixed one ────────────────

    function test_selection_picksDeeperPoolNotHardcoded() public {
        // Deeper pool is fee 500 (200e18); the vault's hardcoded fixed fee is 3000 (100e18).
        router.setV4Out(500, 200e18);
        router.setV4Out(FIXED_FEE, 100e18);
        quoter.setBest(MockZQuoter.AMM.UNI_V4, 5, ETH_IN, 200e18);

        uint256 got = _callV4(100e18);
        assertEq(router.lastFee(), 500, "chose the deeper (fee 500) pool, not the hardcoded 3000");
        assertEq(got, 200e18, "received the deeper pool's larger output");
    }

    // ── Fallback: engages when the quoter is unavailable, and only then ─────────────────────────

    function test_fallback_whenQuoterUnset() public {
        router.setV4Out(FIXED_FEE, 100e18);
        uint256 got = _callV4(_with(address(0)), 100e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V4));
        assertEq(router.lastFee(), FIXED_FEE, "fixed fallback fee");
        assertEq(router.lastTickSpace(), FIXED_TICK, "fixed fallback spacing");
        assertEq(router.lastDeadline(), type(uint256).max, "Uni fallback preserves max deadline");
        assertEq(got, 100e18);
    }

    function test_fallback_whenQuoterEmpty() public {
        router.setV4Out(FIXED_FEE, 100e18);
        quoter.setBest(MockZQuoter.AMM.UNI_V4, 5, 0, 0); // amountOut == 0 -> no viable route
        uint256 got = _callV4(100e18);
        assertEq(router.lastFee(), FIXED_FEE, "empty quote -> fixed fallback");
        assertEq(got, 100e18);
    }

    // ── Widened / malformed quoter replies: degrade, never revert ───────────────────────────────
    //
    // The mainnet `zQuoter.AMM` carries NINE members; the acquirer mirrors them and maps the first
    // five. The four it does not map, a tenth member it has never seen, an address with no code, and
    // a truncated reply must all reach the fixed-pool fallback. `test_control_*` below is the proof
    // that the old decode reverted on these instead.

    /// A source the mirror has a NAME for but no typed leg. Quoted, unmapped, degraded — not reverted.
    function test_fallback_whenSourceIsQuotedButUnmapped() public {
        RawReplyQuoter raw = new RawReplyQuoter();
        RouteAcquirer a = _with(address(raw));
        router.setV4Out(FIXED_FEE, 100e18);
        // 5..8 = CURVE, LIDO, WETH_WRAP, V4_HOOKED.
        for (uint256 src = 5; src <= 8; src++) {
            raw.set(src, 30, 200e18);
            uint256 got = _callV4(a, 100e18);
            assertEq(router.lastFee(), FIXED_FEE, "unmapped source -> fixed fallback");
            assertEq(got, 100e18);
        }
    }

    /// A member that does not exist upstream TODAY degrades like any other.
    function test_fallback_whenSourceIsBeyondTheWidenedEnum() public {
        RawReplyQuoter raw = new RawReplyQuoter();
        RouteAcquirer a = _with(address(raw));
        router.setV4Out(FIXED_FEE, 100e18);
        raw.set(9, 30, 200e18);
        assertEq(_callV4(a, 100e18), 100e18, "source 9 -> fixed fallback");
        assertEq(router.lastFee(), FIXED_FEE);
        raw.set(type(uint256).max, 30, 200e18);
        assertEq(_callV4(a, 100e18), 100e18, "source 2^256-1 -> fixed fallback");
        assertEq(router.lastFee(), FIXED_FEE);
    }

    /// A quoter address that holds no code: every call succeeds with empty returndata, the aggregate
    /// and each per-venue read alike.
    function test_fallback_whenQuoterHasNoCode() public {
        router.setV4Out(FIXED_FEE, 100e18);
        uint256 got = _callV4(_with(address(0xDEAD)), 100e18);
        assertEq(router.lastFee(), FIXED_FEE, "no-code quoter -> fixed fallback");
        assertEq(got, 100e18);
    }

    function test_fallback_whenReplyIsTruncated() public {
        RawReplyQuoter raw = new RawReplyQuoter();
        router.setV4Out(FIXED_FEE, 100e18);
        raw.set(uint256(uint8(MockZQuoter.AMM.UNI_V4)), 5, 200e18);
        raw.setReplyWords(4); // `best` complete but the `quotes` offset missing -> not a whole head
        assertEq(_callV4(_with(address(raw)), 100e18), 100e18, "short reply -> fixed fallback");
        assertEq(router.lastFee(), FIXED_FEE);
    }

    /// A fee word too wide for the casts the V4 leg makes. `uint24(feeBps * 100)` and
    /// `uint16(feeBps)` truncate DIFFERENTLY, so a swap would go to one pool with another pool's
    /// tick spacing. Refused, not routed.
    function test_fallback_whenFeeBpsWouldTruncate() public {
        RawReplyQuoter raw = new RawReplyQuoter();
        router.setV4Out(FIXED_FEE, 100e18);
        raw.set(uint256(uint8(MockZQuoter.AMM.UNI_V4)), uint256(type(uint16).max) + 1, 200e18);
        assertEq(_callV4(_with(address(raw)), 100e18), 100e18, "oversized feeBps -> fixed fallback");
        assertEq(router.lastFee(), FIXED_FEE);
    }

    /// A widened reply still ROUTES when the source is one we map — the guard degrades the unknown,
    /// it does not disable best-route selection.
    function test_widenedReply_stillDispatchesMappedSource() public {
        RawReplyQuoter raw = new RawReplyQuoter();
        router.setV4Out(100 * 100, 7e18); // 100 bps -> fee 10000, spacing 200
        raw.set(uint256(uint8(MockZQuoter.AMM.UNI_V4)), 100, 200e18);
        uint256 got = _callV4(_with(address(raw)), 1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V4));
        assertEq(router.lastFee(), 100 * 100, "best route still taken");
        assertEq(router.lastTickSpace(), int24(200));
        assertEq(got, 7e18);
    }

    // ── Control: the decode shape this replaced, on the same inputs ──────────────────────────────

    /// NON-VACUITY. Reading the same replies through a typed five-member enum inside a `try`/`catch`
    /// reverts — the catch does NOT run, so an "unmappable source -> fallback" branch behind it was
    /// unreachable. The tests above are its absence.
    function test_control_legacyTypedDecodeRevertsPastTheCatch() public {
        LegacyFiveMemberDecode control = new LegacyFiveMemberDecode();
        RawReplyQuoter raw = new RawReplyQuoter();

        raw.set(5, 30, 200e18); // CURVE: in range for nine members, out of range for five
        vm.expectRevert();
        control.readCaught(address(raw));

        vm.expectRevert();
        control.readCaught(address(0xDEAD)); // no code: empty returndata, decode fails past the catch
    }

    /// The one case the old `try`/`catch` genuinely did handle, kept so the control is honest about
    /// what it proves: an EXPLICIT revert inside the quoter is a failed call, and that the catch does
    /// catch.
    function test_control_legacyTypedDecodeCatchesAnExplicitRevert() public {
        LegacyFiveMemberDecode control = new LegacyFiveMemberDecode();
        quoter.setShouldRevert(true);
        assertTrue(control.readCaught(address(quoter)), "explicit revert IS caught");
    }

    /// A reverting aggregate with no per-venue surface behind it (MockZQuoter, like the Sepolia route
    /// quoter, implements `getQuotes` alone): the sweep finds nothing and the fixed leg runs.
    function test_fallback_whenQuoterReverts() public {
        router.setV4Out(FIXED_FEE, 100e18);
        quoter.setBest(MockZQuoter.AMM.UNI_V4, 5, ETH_IN, 200e18);
        quoter.setShouldRevert(true); // getQuotes reverts; quoteV2/V3/V4/ZAMM do not exist
        uint256 got = _callV4(100e18);
        assertEq(router.lastFee(), FIXED_FEE, "reverting quoter -> fixed fallback");
        assertEq(got, 100e18);
    }

    /// A best route on one of the four sources the acquirer cannot map — CURVE, LIDO, WETH_WRAP,
    /// V4_HOOKED — degrades to the fixed pool, the same answer an unset quoter gets.
    function test_fallback_whenSourceIsOffTheMappableFive() public {
        MockZQuoter.AMM[4] memory unmappable =
            [MockZQuoter.AMM.CURVE, MockZQuoter.AMM.LIDO, MockZQuoter.AMM.WETH_WRAP, MockZQuoter.AMM.V4_HOOKED];

        for (uint256 i = 0; i < unmappable.length; i++) {
            router.setV4Out(FIXED_FEE, 100e18);
            quoter.setBest(unmappable[i], 5, ETH_IN, 200e18); // a REAL route, on a venue we cannot call
            uint256 got = _callV4(100e18);
            assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V4), "fixed fallback leg");
            assertEq(router.lastFee(), FIXED_FEE, "unmappable source -> fixed fallback pool");
            assertEq(got, 100e18, "the fallback's output, not the unreachable quote's");
        }
    }

    // ── minOut floor: enforced by the router; a breach on the best route reverts (not swallowed) ─

    function test_minOut_enforcedOnBestRoute() public {
        router.setV4Out(500, 150e18);
        router.setV4Out(FIXED_FEE, 999e18); // fixed pool COULD satisfy, but must NOT be silently used
        quoter.setBest(MockZQuoter.AMM.UNI_V4, 5, ETH_IN, 150e18);

        // minOut above the chosen best route's output must revert, not fall back to the fixed pool.
        vm.expectRevert(bytes("RecordingRouter: insufficient output"));
        _callV4(200e18);
    }

    function test_minOut_enforcedOnFallback() public {
        router.setV4Out(FIXED_FEE, 100e18);
        RouteAcquirer a = _with(address(0));
        vm.expectRevert(bytes("RecordingRouter: insufficient output"));
        _callV4(a, 150e18); // fixed fallback, minOut too high
    }

    // ── ZAMM-family entry point (acquireVZ) ─────────────────────────────────────────────────────

    function test_vz_bestRoute() public {
        router.setVZOut(5, 7e18);
        quoter.setBest(MockZQuoter.AMM.ZAMM, 5, ETH_IN, 7e18);
        uint256 got = acquirer.acquireVZ{ value: ETH_IN }(address(token), 1e18, FIXED_FEEORHOOK);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.VZ));
        assertEq(router.lastFee(), 5, "best-route ZAMM fee tier");
        assertEq(got, 7e18);
    }

    function test_vz_fallbackWhenUnset() public {
        router.setVZOut(FIXED_FEEORHOOK, 6e18);
        uint256 got = _with(address(0)).acquireVZ{ value: ETH_IN }(address(token), 1e18, FIXED_FEEORHOOK);
        assertEq(router.lastFee(), FIXED_FEEORHOOK, "fixed ZAMM feeOrHook fallback");
        assertEq(router.lastDeadline(), block.timestamp + 15 minutes, "ZAMM fallback deadline is +15 minutes");
        assertEq(got, 6e18);
    }

    // ── Per-venue sweep: runs only when the aggregate call fails ────────────────────────────────

    function _venueAcquirer() internal returns (VenueQuoter vq, RouteAcquirer a) {
        vq = new VenueQuoter();
        a = _with(address(vq));
    }

    /// The CULT shape: the aggregate reverts, the deepest single venue is V3 1%, and the sweep finds
    /// and executes it instead of falling to the thin fixed pool.
    function test_sweep_picksDeepestVenueWhenAggregateReverts() public {
        (VenueQuoter vq, RouteAcquirer a) = _venueAcquirer();
        vq.setOut(0, 0, 65e18); // V2
        vq.setOut(3, 30, 27_714e18); // V3 0.3%
        vq.setOut(3, 100, 872_870e18); // V3 1%
        vq.setOut(4, 100, 300_000e18); // V4 1%
        router.setV3Out(10_000, 872_870e18);
        router.setV4Out(FIXED_FEE, 1e18);

        uint256 got = _callV4(a, 500_000e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V3), "V3 leg");
        assertEq(router.lastFee(), 10_000, "the 1% pool");
        assertEq(got, 872_870e18);
    }

    /// Every candidate maps to its own typed leg with the pool the quote named.
    function test_sweep_dispatchesEachVenueToItsLeg() public {
        // ZAMM 5
        (VenueQuoter vq, RouteAcquirer a) = _venueAcquirer();
        vq.setOut(2, 5, 9e18);
        router.setVZOut(5, 9e18);
        _callV4(a, 1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.VZ));
        assertEq(router.lastFee(), 5);

        // V4 (3000, 60)
        (vq, a) = _venueAcquirer();
        vq.setOut(4, 30, 9e18);
        router.setV4Out(3000, 9e18);
        _callV4(a, 1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V4));
        assertEq(router.lastFee(), 3000);
        assertEq(router.lastTickSpace(), int24(60));

        // Sushi
        (vq, a) = _venueAcquirer();
        vq.setOut(1, 0, 9e18);
        router.setV2Out(9e18);
        _callV4(a, 1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V2));
        assertEq(router.lastDeadline(), type(uint256).max, "sushi sentinel");

        // Uni V2
        (vq, a) = _venueAcquirer();
        vq.setOut(0, 0, 9e18);
        _callV4(a, 1e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V2));
        assertTrue(router.lastDeadline() != type(uint256).max, "uni v2 deadline");
    }

    /// One broken pool — the shape of CULT's V4 1% quote — scores zero; the others still quote.
    function test_sweep_survivesARevertingCandidate() public {
        (VenueQuoter vq, RouteAcquirer a) = _venueAcquirer();
        vq.setMode(4, 100, VenueQuoter.Mode.REVERT);
        vq.setOut(4, 100, 1_000_000e18); // would win if it answered
        vq.setOut(3, 100, 5e18);
        router.setV3Out(10_000, 5e18);

        assertEq(_callV4(a, 1e18), 5e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V3));
    }

    /// A candidate that burns all the gas it is given costs QUOTE_GAS and no more; the rest of the
    /// sweep still runs and the acquisition completes inside an ordinary transaction budget.
    function test_sweep_survivesAGasBurningCandidate() public {
        (VenueQuoter vq, RouteAcquirer a) = _venueAcquirer();
        vq.setMode(4, 100, VenueQuoter.Mode.BURN);
        vq.setMode(2, 1, VenueQuoter.Mode.BURN);
        vq.setOut(3, 100, 5e18);
        router.setV3Out(10_000, 5e18);

        uint256 gasBefore = gasleft();
        uint256 got = a.acquireV4{ value: ETH_IN, gas: 5_000_000 }(address(token), 1e18, FIXED_FEE, FIXED_TICK);
        uint256 used = gasBefore - gasleft();
        assertEq(got, 5e18);
        assertLt(used, 2 * a.QUOTE_GAS() + 1_000_000, "two burners cost two caps, not the transaction");
    }

    function test_sweep_everyCandidateFails_usesFixedLeg() public {
        (VenueQuoter vq, RouteAcquirer a) = _venueAcquirer();
        uint256[5] memory venues = [uint256(0), 1, 2, 3, 4];
        uint256[4] memory tiers = [uint256(1), 5, 30, 100];
        for (uint256 i; i < 5; ++i) {
            if (venues[i] < 2) {
                vq.setMode(venues[i], 0, VenueQuoter.Mode.REVERT);
            } else {
                for (uint256 t; t < 4; ++t) {
                    vq.setMode(venues[i], tiers[t], VenueQuoter.Mode.REVERT);
                }
            }
        }
        router.setV4Out(FIXED_FEE, 100e18);
        assertEq(_callV4(a, 100e18), 100e18);
        assertEq(router.lastFee(), FIXED_FEE, "fixed leg");
        assertEq(router.lastDeadline(), type(uint256).max, "with the fixed leg's own deadline");
    }

    /// The deepest venue cannot meet the floor: the sweep does not dispatch a doomed swap; the fixed
    /// leg gets its chance and the floor still binds there.
    function test_sweep_bestBelowMinOut_usesFixedLeg() public {
        (VenueQuoter vq, RouteAcquirer a) = _venueAcquirer();
        vq.setOut(3, 100, 50e18);
        router.setV3Out(10_000, 50e18);
        router.setV4Out(FIXED_FEE, 100e18);
        assertEq(_callV4(a, 80e18), 100e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V4), "fixed leg, not the V3 quote");
    }

    /// The sweep is a fallback for a FAILED aggregate, not a second opinion on a working one: a
    /// healthy reply naming an unmapped source goes straight to the fixed leg.
    function test_sweep_notRunWhenAggregateAnswers() public {
        quoter.setBest(MockZQuoter.AMM.CURVE, 5, ETH_IN, 200e18);
        router.setV4Out(FIXED_FEE, 100e18);
        assertEq(_callV4(100e18), 100e18);
        assertEq(router.lastFee(), FIXED_FEE);
    }

    function test_sweep_zammFamilyFallsBackToItsOwnLeg() public {
        (, RouteAcquirer a) = _venueAcquirer();
        router.setVZOut(FIXED_FEEORHOOK, 6e18);
        assertEq(a.acquireVZ{ value: ETH_IN }(address(token), 1e18, FIXED_FEEORHOOK), 6e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.VZ));
        assertEq(router.lastFee(), FIXED_FEEORHOOK);
    }

    // ── Known venue: a named pool the quoter does not search ────────────────────────────────────

    uint256 internal constant KNOWN_FEE = 320_000;
    int24 internal constant KNOWN_TICK = 3200;
    address internal constant COINS = address(0xC015);
    uint256 internal constant V0_FEE = 100;

    function _v4Venue(uint256 fee, int24 tick) internal pure returns (RouteAcquirer.Venue memory) {
        return RouteAcquirer.Venue({
            kind: RouteAcquirer.VenueKind.UNI_V4, feeOrHook: fee, tickSpacing: tick, coin: address(0), coinId: 0
        });
    }

    function _zammV0CoinVenue(address t) internal pure returns (RouteAcquirer.Venue memory) {
        return RouteAcquirer.Venue({
            kind: RouteAcquirer.VenueKind.ZAMM_V0,
            feeOrHook: V0_FEE,
            tickSpacing: 0,
            coin: COINS,
            coinId: uint256(uint160(t))
        });
    }

    function _one(address t, RouteAcquirer.Venue memory v) internal pure returns (RouteAcquirer.KnownVenue[] memory l) {
        l = new RouteAcquirer.KnownVenue[](1);
        l[0] = RouteAcquirer.KnownVenue({ token: t, venue: v });
    }

    function _withKnown(address zQuoter) internal returns (RouteAcquirer) {
        return new RouteAcquirer(address(router), zQuoter, _one(address(token), _v4Venue(KNOWN_FEE, KNOWN_TICK)));
    }

    function _assertKnownLeg() internal view {
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.V4), "V4 leg");
        assertEq(router.lastFee(), KNOWN_FEE, "the known pool's fee");
        assertEq(router.lastTickSpace(), KNOWN_TICK, "the known pool's tick spacing");
        assertTrue(router.lastDeadline() != type(uint256).max, "a normal deadline, not the fixed leg's");
        assertEq(router.lastTo(), address(this), "tokens to the caller");
    }

    function test_knownVenue_readBack() public {
        RouteAcquirer a = _withKnown(address(quoter));
        (RouteAcquirer.VenueKind kind, uint256 fee, int24 tick,,) = a.knownVenueOf(address(token));
        assertEq(uint256(kind), uint256(RouteAcquirer.VenueKind.UNI_V4));
        assertEq(fee, KNOWN_FEE);
        assertEq(tick, KNOWN_TICK);
        (kind,,,,) = a.knownVenueOf(address(0xBEEF));
        assertEq(uint256(kind), uint256(RouteAcquirer.VenueKind.NONE), "a token with no known venue reads none");
    }

    /// The aggregate answers with no route, and the known pool is used rather than the vault's fixed
    /// tier.
    function test_knownVenue_usedWhenAggregateHasNoRoute() public {
        quoter.setBest(MockZQuoter.AMM.UNI_V4, 5, 0, 0);
        router.setV4Out(uint24(KNOWN_FEE), 7e18);
        router.setV4Out(FIXED_FEE, 100e18);
        assertEq(_callV4(_withKnown(address(quoter)), 1e18), 7e18);
        _assertKnownLeg();
    }

    function test_knownVenue_usedWhenAggregateNamesAnUnmappedSource() public {
        quoter.setBest(MockZQuoter.AMM.CURVE, 5, ETH_IN, 200e18);
        router.setV4Out(uint24(KNOWN_FEE), 7e18);
        assertEq(_callV4(_withKnown(address(quoter)), 1e18), 7e18);
        _assertKnownLeg();
    }

    /// Checked before the sweep: a failed aggregate goes to the known pool, even where a swept
    /// candidate would quote.
    function test_knownVenue_usedBeforeTheSweep() public {
        VenueQuoter vq = new VenueQuoter();
        vq.setOut(3, 100, 50e18);
        router.setV3Out(10_000, 50e18);
        router.setV4Out(uint24(KNOWN_FEE), 7e18);
        assertEq(_callV4(_withKnown(address(vq)), 1e18), 7e18);
        _assertKnownLeg();
    }

    function test_knownVenue_usedWithNoQuoter() public {
        router.setV4Out(uint24(KNOWN_FEE), 7e18);
        assertEq(_callV4(_withKnown(address(0)), 1e18), 7e18);
        _assertKnownLeg();
    }

    /// A quoted route still wins: the known pool is where the token is bought when nothing better
    /// is quoted, not a pin over a working aggregate.
    function test_knownVenue_yieldsToAQuotedRoute() public {
        quoter.setBest(MockZQuoter.AMM.UNI_V4, 5, ETH_IN, 3e18);
        router.setV4Out(500, 3e18);
        router.setV4Out(uint24(KNOWN_FEE), 7e18);
        assertEq(_callV4(_withKnown(address(quoter)), 1e18), 3e18);
        assertEq(router.lastFee(), 500, "the quoted pool");
    }

    /// A quoted route short of the floor yields to the known pool. The known pool is one the quoter
    /// cannot see, so a dust pool it can see would otherwise be dispatched and revert every buy.
    function test_knownVenue_takesOverFromAQuotedRouteUnderTheFloor() public {
        quoter.setBest(MockZQuoter.AMM.UNI_V4, 5, ETH_IN, 1e15);
        router.setV4Out(500, 1e15);
        router.setV4Out(uint24(KNOWN_FEE), 7e18);
        assertEq(_callV4(_withKnown(address(quoter)), 5e18), 7e18);
        _assertKnownLeg();
    }

    /// Acquiring a token is family-independent: the ZAMM entry uses the same known pool.
    function test_knownVenue_usedByTheZammFamily() public {
        router.setV4Out(uint24(KNOWN_FEE), 7e18);
        router.setVZOut(FIXED_FEEORHOOK, 100e18);
        assertEq(_withKnown(address(0)).acquireVZ{ value: ETH_IN }(address(token), 1e18, FIXED_FEEORHOOK), 7e18);
        _assertKnownLeg();
    }

    /// A ZAMM V0 pool keyed by a coin id: `swapVZ` with the coin's ledger as token-out, the coin id
    /// as id-out, and the max-deadline sentinel that selects the original deployment.
    function test_knownVenue_zammV0CoinPool() public {
        RouteAcquirer a =
            new RouteAcquirer(address(router), address(0), _one(address(token), _zammV0CoinVenue(address(token))));
        router.setVZOut(V0_FEE, 9e18);
        router.setV4Out(FIXED_FEE, 100e18);
        assertEq(_callV4(a, 1e18), 9e18);
        assertEq(uint256(router.lastLeg()), uint256(AcquireRecordingRouter.Leg.VZ), "VZ leg");
        assertEq(router.lastFee(), V0_FEE, "the pool's feeOrHook");
        assertEq(router.lastVZTokenOut(), COINS, "the coin's ledger as token-out");
        assertEq(router.lastVZIdOut(), uint256(uint160(address(token))), "the coin id as id-out");
        assertEq(router.lastDeadline(), type(uint256).max, "the sentinel that selects ZAMM V0");
        assertEq(router.lastTo(), address(this), "tokens to the caller");
    }

    /// A ZAMM pool keyed by the ERC-20 itself on the current deployment: the token is token-out, id 0,
    /// and a normal deadline.
    function test_knownVenue_zammErc20Pool() public {
        RouteAcquirer.Venue memory v = RouteAcquirer.Venue({
            kind: RouteAcquirer.VenueKind.ZAMM, feeOrHook: 1234, tickSpacing: 0, coin: address(0), coinId: 0
        });
        RouteAcquirer a = new RouteAcquirer(address(router), address(0), _one(address(token), v));
        router.setVZOut(1234, 9e18);
        assertEq(_callV4(a, 1e18), 9e18);
        assertEq(router.lastVZTokenOut(), address(token), "the token itself");
        assertEq(router.lastVZIdOut(), 0);
        assertTrue(router.lastDeadline() != type(uint256).max, "a normal deadline selects the current ZAMM");
    }

    function test_knownVenue_otherTokensKeepTheirFallback() public {
        RouteAcquirer a =
            new RouteAcquirer(address(router), address(0), _one(address(0xBEEF), _v4Venue(KNOWN_FEE, KNOWN_TICK)));
        router.setV4Out(FIXED_FEE, 100e18);
        assertEq(_callV4(a, 100e18), 100e18);
        assertEq(router.lastFee(), FIXED_FEE, "fixed leg");
    }

    function test_knownVenue_minOutEnforced() public {
        router.setV4Out(uint24(KNOWN_FEE), 7e18);
        router.setV4Out(FIXED_FEE, 999e18); // could satisfy the floor, but is not silently used
        RouteAcquirer a = _withKnown(address(0));
        vm.expectRevert(bytes("RecordingRouter: insufficient output"));
        _callV4(a, 8e18);

        a = new RouteAcquirer(address(router), address(0), _one(address(token), _zammV0CoinVenue(address(token))));
        router.setVZOut(V0_FEE, 9e18);
        vm.expectRevert(bytes("RecordingRouter: insufficient output"));
        _callV4(a, 10e18);
    }

    function _expectInvalid(address t, RouteAcquirer.Venue memory v) internal {
        vm.expectRevert(RouteAcquirer.InvalidVenue.selector);
        new RouteAcquirer(address(router), address(0), _one(t, v));
    }

    function test_knownVenue_constructorRefusesAnUnusableVenue() public {
        address t = address(token);
        _expectInvalid(address(0), _v4Venue(KNOWN_FEE, KNOWN_TICK));
        _expectInvalid(t, _v4Venue(0, KNOWN_TICK));
        _expectInvalid(t, _v4Venue(1_000_001, KNOWN_TICK));
        _expectInvalid(t, _v4Venue(KNOWN_FEE, 0));
        _expectInvalid(t, _v4Venue(KNOWN_FEE, int24(type(int16).max) + 1));

        RouteAcquirer.Venue memory v = _v4Venue(KNOWN_FEE, KNOWN_TICK);
        v.coin = COINS; // a V4 pool has no coin key
        _expectInvalid(t, v);

        v = _zammV0CoinVenue(t);
        v.tickSpacing = 60; // a ZAMM pool has no tick spacing
        _expectInvalid(t, v);
        v = _zammV0CoinVenue(t);
        v.coin = address(0); // an id with no ledger to read it from
        _expectInvalid(t, v);

        RouteAcquirer.Venue memory none;
        _expectInvalid(t, none); // NONE is not a venue

        RouteAcquirer.KnownVenue[] memory twice = new RouteAcquirer.KnownVenue[](2);
        twice[0] = RouteAcquirer.KnownVenue({ token: t, venue: _v4Venue(KNOWN_FEE, KNOWN_TICK) });
        twice[1] = RouteAcquirer.KnownVenue({ token: t, venue: _zammV0CoinVenue(t) });
        vm.expectRevert(RouteAcquirer.InvalidVenue.selector);
        new RouteAcquirer(address(router), address(0), twice);
    }

    // ── Custody: nothing rests in the acquirer ──────────────────────────────────────────────────

    function test_custody_ethForwardedAndTokensToCaller() public {
        (VenueQuoter vq, RouteAcquirer a) = _venueAcquirer();
        vq.setOut(3, 100, 5e18);
        router.setV3Out(10_000, 5e18);
        address vault = makeAddr("vault");
        vm.deal(vault, ETH_IN);
        vm.prank(vault);
        a.acquireV4{ value: ETH_IN }(address(token), 1e18, FIXED_FEE, FIXED_TICK);

        assertEq(router.lastTo(), vault, "router pays the caller directly");
        assertEq(router.lastValue(), ETH_IN, "all of msg.value forwarded");
        assertEq(token.balanceOf(vault), 5e18);
        assertEq(token.balanceOf(address(a)), 0, "no tokens rest in the acquirer");
        assertEq(address(a).balance, 0, "no ETH rests in the acquirer");
    }

    /// No `receive()`: a router that sends ETH back reverts the acquisition instead of leaving it here.
    function test_custody_refundRevertsRatherThanResting() public {
        router.setRefund(0.1 ether);
        vm.deal(address(router), 1 ether);
        router.setV4Out(FIXED_FEE, 100e18);
        RouteAcquirer a = _with(address(0));
        vm.expectRevert(bytes("RecordingRouter: refund rejected"));
        _callV4(a, 1e18);
    }

    function test_custody_rejectsPlainEth() public {
        (bool ok,) = address(acquirer).call{ value: 1 }("");
        assertFalse(ok, "no receive()");
    }

    /// The generic executor legs are not in the acquirer's bytecode at all.
    function test_noSnwapSelectorInRuntime() public view {
        bytes memory code = address(acquirer).code;
        bytes4[2] memory banned = [
            bytes4(keccak256("snwap(address,uint256,address,address,uint256,address,bytes)")),
            bytes4(keccak256("snwapMulti(address,uint256,address,address[],uint256[],address,bytes)"))
        ];
        for (uint256 b; b < 2; ++b) {
            for (uint256 i; i + 4 <= code.length; ++i) {
                bool hit = code[i] == banned[b][0] && code[i + 1] == banned[b][1] && code[i + 2] == banned[b][2]
                    && code[i + 3] == banned[b][3];
                assertFalse(hit, "snwap selector present in RouteAcquirer runtime");
            }
        }
    }
}
