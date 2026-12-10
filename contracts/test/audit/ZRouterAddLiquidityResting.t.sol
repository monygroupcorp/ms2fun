// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { Test } from "forge-std/Test.sol";
import { zRouter, ChainConfig, PoolKey, TransferFromFailed } from "../../src/peripherals/zRouter.sol";

/// @dev ERC-20 with balances and allowances: enough for a balance to rest in the router and for
///      zAMM to pull it under the router's standing approval.
contract StubToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (allowance[from][msg.sender] != type(uint256).max) allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev ERC-6909 with operators, the other token shape a zAMM side can take.
contract StubERC6909 {
    mapping(address => mapping(uint256 => uint256)) public balanceOf;
    mapping(address => mapping(address => bool)) public isOperator;

    function mint(address to, uint256 id, uint256 amount) external {
        balanceOf[to][id] += amount;
    }

    function setOperator(address spender, bool approved) external returns (bool) {
        isOperator[msg.sender][spender] = approved;
        return true;
    }

    function transfer(address receiver, uint256 id, uint256 amount) external returns (bool) {
        balanceOf[msg.sender][id] -= amount;
        balanceOf[receiver][id] += amount;
        return true;
    }

    function transferFrom(address sender, address receiver, uint256 id, uint256 amount) external returns (bool) {
        require(sender == msg.sender || isOperator[sender][msg.sender], "operator");
        balanceOf[sender][id] -= amount;
        balanceOf[receiver][id] += amount;
        return true;
    }
}

/// @dev zAMM's `addLiquidity` funding as the real pool does it: the ETH side from `msg.value`, each
///      token side pulled from the caller (the router) with `transferFrom`, for the amount the pool's
///      ratio uses. `take0`/`take1` stand in for that ratio, capping each side below what was offered.
contract StubZAMMLiquidity {
    uint256 public take0 = type(uint256).max;
    uint256 public take1 = type(uint256).max;

    function setTake(uint256 take0_, uint256 take1_) external {
        (take0, take1) = (take0_, take1_);
    }

    function addLiquidity(
        PoolKey calldata key,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256,
        uint256,
        address,
        uint256
    ) external payable returns (uint256 amount0, uint256 amount1, uint256 liquidity) {
        amount0 = amount0Desired < take0 ? amount0Desired : take0;
        amount1 = amount1Desired < take1 ? amount1Desired : take1;
        if (key.token0 == address(0)) require(msg.value >= amount0, "eth");
        else _pull(key.token0, key.id0, amount0);
        _pull(key.token1, key.id1, amount1);
        liquidity = 1;
    }

    function _pull(address token, uint256 id, uint256 amount) internal {
        if (id == 0) StubToken(token).transferFrom(msg.sender, address(this), amount);
        else StubERC6909(token).transferFrom(msg.sender, address(this), id, amount);
    }
}

/**
 * @title ZRouterAddLiquidityResting
 * @notice `zRouter.addLiquidity` forwarded to zAMM without funding the token sides. zAMM pulls each
 *         token side from the router under the allowance the owner grants it, so a call that brought
 *         no token1 (or, for a token/token pool, no token0) was paid out of whatever an earlier
 *         transaction left resting in the router: the caller got the LP position, the resting
 *         balance paid for it.
 *
 *         Defended: each token side is funded before zAMM is called, from the router's credit of
 *         that token when this transaction staged one, otherwise pulled from the caller; what the
 *         pool does not take goes back to the caller. A call against a resting balance alone reverts.
 *
 * @dev    Scope: this is `src/peripherals/zRouter.sol`, the vendored fork deployed only on testnets.
 *         The ETH token0 side is out of scope here: it is paid from `msg.value`.
 *
 *         Every test runs isolated, so transient state clears between transactions as it does on chain.
 *
 * forge-config: default.isolate = true
 * forge-config: ci.isolate = true
 */
contract ZRouterAddLiquidityRestingTest is Test {
    StubZAMMLiquidity internal zamm;
    StubToken internal tokenA;
    StubToken internal tokenB;
    StubERC6909 internal multi;
    zRouter internal router;

    address internal owner = address(uint160(0x0FF1CE));
    address internal caller = address(uint160(0xBAD1));

    uint256 internal constant RESTING = 5 ether;
    uint256 internal constant ID = 7;

    function setUp() public {
        zamm = new StubZAMMLiquidity();
        tokenA = new StubToken();
        tokenB = new StubToken();
        multi = new StubERC6909();

        ChainConfig memory c;
        c.weth = address(uint160(0x3E7)); // bound but unused: no leg here wraps
        c.zamm = address(zamm);
        router = new zRouter(c, owner);

        // The approvals a deployment grants zAMM so the router can fund its pools.
        vm.startPrank(owner);
        router.ensureAllowance(address(tokenA), false, address(zamm));
        router.ensureAllowance(address(tokenB), false, address(zamm));
        router.ensureAllowance(address(multi), true, address(zamm));
        vm.stopPrank();

        // What an earlier transaction left behind.
        tokenA.mint(address(router), RESTING);
        tokenB.mint(address(router), RESTING);
        multi.mint(address(router), ID, RESTING);

        vm.deal(caller, 10 ether);
    }

    function _token0(address a, address b) internal pure returns (address, address) {
        return a < b ? (a, b) : (b, a);
    }

    function _ethKey(address token1, uint256 id1) internal pure returns (PoolKey memory) {
        return PoolKey(0, id1, address(0), token1, 30);
    }

    function _pairKey() internal view returns (PoolKey memory) {
        (address t0, address t1) = _token0(address(tokenA), address(tokenB));
        return PoolKey(0, 0, t0, t1, 30);
    }

    function _assertRestingUntouched() internal view {
        assertEq(tokenA.balanceOf(address(router)), RESTING, "resting tokenA stayed");
        assertEq(tokenB.balanceOf(address(router)), RESTING, "resting tokenB stayed");
        assertEq(multi.balanceOf(address(router), ID), RESTING, "resting 6909 stayed");
    }

    // ── a resting balance alone cannot fund a side ─────────────────────────────────────────────

    function test_Defended_RestingToken1CannotFundAnEthPool() public {
        vm.prank(caller);
        vm.expectRevert(TransferFromFailed.selector);
        router.addLiquidity{ value: 1 ether }(
            _ethKey(address(tokenB), 0), 1 ether, 2 ether, 0, 0, caller, block.timestamp
        );
    }

    function test_Defended_RestingTokensCannotFundATokenPair() public {
        vm.prank(caller);
        vm.expectRevert(TransferFromFailed.selector);
        router.addLiquidity(_pairKey(), 1 ether, 2 ether, 0, 0, caller, block.timestamp);
    }

    /// The caller pays token1 but not token0: the resting token0 must not make up the difference.
    function test_Defended_RestingToken0CannotFundATokenPair() public {
        PoolKey memory key = _pairKey();
        StubToken(key.token1).mint(caller, 2 ether);
        vm.prank(caller);
        StubToken(key.token1).approve(address(router), type(uint256).max);

        vm.prank(caller);
        vm.expectRevert(TransferFromFailed.selector);
        router.addLiquidity(key, 1 ether, 2 ether, 0, 0, caller, block.timestamp);
    }

    function test_Defended_Resting6909CannotFundAnEthPool() public {
        vm.prank(caller);
        vm.expectRevert(bytes("operator"));
        router.addLiquidity{ value: 1 ether }(
            _ethKey(address(multi), ID), 1 ether, 2 ether, 0, 0, caller, block.timestamp
        );
    }

    /// One deposit credit funds one leg; a second leg in the same multicall cannot fall through to
    /// the resting balance.
    function test_Defended_OneDepositCannotFundTwoLegs() public {
        tokenB.mint(caller, 2 ether);
        vm.prank(caller);
        tokenB.approve(address(router), 2 ether);

        bytes memory leg = abi.encodeCall(
            zRouter.addLiquidity, (_ethKey(address(tokenB), 0), 0, 2 ether, 0, 0, caller, block.timestamp)
        );
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(tokenB), 0, 2 ether));
        calls[1] = leg;
        calls[2] = leg;

        vm.prank(caller);
        vm.expectRevert(TransferFromFailed.selector);
        router.multicall(calls);
    }

    // ── the caller's own funding still works ───────────────────────────────────────────────────

    function test_CallerFundedToken1IsPulledAndChangeRefunded() public {
        tokenB.mint(caller, 2 ether);
        vm.prank(caller);
        tokenB.approve(address(router), type(uint256).max);
        zamm.setTake(type(uint256).max, 1.5 ether);

        vm.prank(caller);
        (, uint256 amount1,) = router.addLiquidity{ value: 1 ether }(
            _ethKey(address(tokenB), 0), 1 ether, 2 ether, 0, 0, caller, block.timestamp
        );

        assertEq(amount1, 1.5 ether, "the pool took its ratio");
        assertEq(tokenB.balanceOf(address(zamm)), 1.5 ether, "out of the caller's payment");
        assertEq(tokenB.balanceOf(caller), 0.5 ether, "and the change went back to the caller");
        _assertRestingUntouched();
    }

    function test_CallerFundedTokenPairIsPulledAndChangeRefunded() public {
        PoolKey memory key = _pairKey();
        StubToken t0 = StubToken(key.token0);
        StubToken t1 = StubToken(key.token1);
        t0.mint(caller, 1 ether);
        t1.mint(caller, 2 ether);
        vm.startPrank(caller);
        t0.approve(address(router), type(uint256).max);
        t1.approve(address(router), type(uint256).max);
        vm.stopPrank();
        zamm.setTake(0.25 ether, type(uint256).max);

        vm.prank(caller);
        router.addLiquidity(key, 1 ether, 2 ether, 0, 0, caller, block.timestamp);

        assertEq(t0.balanceOf(address(zamm)), 0.25 ether, "token0 at its ratio");
        assertEq(t1.balanceOf(address(zamm)), 2 ether, "token1 in full");
        assertEq(t0.balanceOf(caller), 0.75 ether, "token0 change back to the caller");
        _assertRestingUntouched();
    }

    function test_CallerFunded6909IsPulled() public {
        multi.mint(caller, ID, 2 ether);
        vm.prank(caller);
        multi.setOperator(address(router), true);

        vm.prank(caller);
        router.addLiquidity{ value: 1 ether }(
            _ethKey(address(multi), ID), 1 ether, 2 ether, 0, 0, caller, block.timestamp
        );

        assertEq(multi.balanceOf(address(zamm), ID), 2 ether, "the pool got the caller's 6909");
        _assertRestingUntouched();
    }

    /// The chained shape the leg is documented for: deposits staged earlier in the multicall fund both
    /// sides through the router's credit, with no second pull from the caller.
    function test_DepositThenAddLiquiditySpendsTheCredit() public {
        PoolKey memory key = _pairKey();
        StubToken t0 = StubToken(key.token0);
        StubToken t1 = StubToken(key.token1);
        t0.mint(caller, 1 ether);
        t1.mint(caller, 2 ether);
        vm.startPrank(caller);
        t0.approve(address(router), 1 ether);
        t1.approve(address(router), 2 ether);
        vm.stopPrank();
        zamm.setTake(type(uint256).max, 1.5 ether);

        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(zRouter.deposit, (address(t0), 0, 1 ether));
        calls[1] = abi.encodeCall(zRouter.deposit, (address(t1), 0, 2 ether));
        calls[2] = abi.encodeCall(zRouter.addLiquidity, (key, 1 ether, 2 ether, 0, 0, caller, block.timestamp));

        vm.prank(caller);
        router.multicall(calls);

        assertEq(t0.balanceOf(address(zamm)), 1 ether, "token0 from the deposit");
        assertEq(t1.balanceOf(address(zamm)), 1.5 ether, "token1 at its ratio of the deposit");
        assertEq(t1.balanceOf(caller), 0.5 ether, "and the change went back to the caller");
        assertEq(t1.allowance(caller, address(router)), 0, "pulled once, by the deposit");
        _assertRestingUntouched();
    }
}
