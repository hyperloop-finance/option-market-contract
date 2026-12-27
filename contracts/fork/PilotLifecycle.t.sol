// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {PinnedFork, IAsset} from "./ArbitrumAssets.t.sol";
import {V3Manager} from "../test/V3Manager.sol";
import {ArbitrumOne as A} from "../src/pilot/ArbitrumOne.sol";
import {ArbitrumPilotBook} from "../src/pilot/ArbitrumPilotBook.sol";
import {PilotFixing} from "../src/pilot/PilotFixing.sol";
import {PilotControls, Limits} from "../src/pilot/PilotControls.sol";
import {IPositionManager, IPool} from "../src/interfaces/IUniswapV3.sol";
import {OptionMath} from "../src/exchange/OptionMath.sol";
import {OptionReserve} from "../src/exchange/OptionReserve.sol";
import {Request, Series, Side, Policy} from "../src/exchange/BookTypes.sol";

/// @dev The fork EVM alone retains the locally issued balances. The second
/// snapshot supplies real subsequent Chainlink history, with no mocked calls.
contract PilotLifecycleTest is PinnedFork {
    uint64 constant EXPIRY = 1798272000; // 2026-12-26 08:00 UTC
    address constant BUYER = address(0xB0b);
    V3Manager constant MANAGER = V3Manager(A.MANAGER);
    ArbitrumPilotBook private book;

    event SurplusReturned(bool isCall, uint128 amount);
    event Fixing(uint80 round, uint128 price);
    event Payment(bool isCall, uint128 initial, uint128 longReceived, uint128 shortReceived);

    function testOpenFillBothWingsStopRefundFixAndRedeem() external {
        checkStart();
        source(A.USDC, 0.5 ether, 200e6);
        source(A.WBTC, 0.2 ether, 250000);
        book = new ArbitrumPilotBook(EXPIRY, address(this), Limits(10_000e6, 10_000_000, 1000e6, 10));
        PilotControls control = book.controls();
        PilotFixing index = control.index();
        require(control.center() == 49_000e6 && index.spot() == 49_356_871000);
        require(control.status() == PilotControls.Status.Open);
        require(IAsset(A.USDC).transfer(BUYER, 11e6));
        vm.prank(BUYER);
        require(IAsset(A.USDC).approve(address(book), 11e6));

        OptionReserve put = this.issue(false, false);
        OptionReserve call_ = this.issue(true, false);
        require(book.clearing().lockedQuote() == 100e6 && book.clearing().lockedBase() == 200000);
        require(book.tradeCount() == 4);
        Request memory bid = Request(put.terms(), Side.Bid, 3000e6, 1, EXPIRY, 0, 0, address(0));
        vm.prank(BUYER);
        (uint256 id,) = book.submit(bid, new uint256[](0), Policy.Limit);
        require(book.escrowed() == 3e6 && IAsset(A.USDC).allowance(BUYER, address(book)) == 0);
        control.stop();
        require(!book.executable(id));
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint256 cashBefore = IAsset(A.USDC).balanceOf(BUYER);
        vm.prank(BUYER);
        book.cancel(ids);
        require(book.escrowed() == 0 && IAsset(A.USDC).balanceOf(BUYER) == cashBefore + 3e6);

        // Preserve synthetic market state and token balances only. Never
        // persist the feed proxies, aggregators or their history.
        vm.makePersistent(A.USDC);
        vm.makePersistent(A.WBTC);
        vm.makePersistent(address(book));
        vm.makePersistent(address(control));
        vm.makePersistent(address(index));
        vm.makePersistent(address(book.clearing()));
        vm.makePersistent(address(book.clearing().settlement()));
        vm.makePersistent(address(put));
        vm.makePersistent(address(call_));
        vm.rollFork(END);
        require(block.timestamp == 1798348154 && block.chainid == A.CHAIN);
        (uint80 round, uint128 price) = index.locate(EXPIRY);
        require(round == 36893488147419248164 && price == 49_177_970000);
        emit Fixing(round, price);
        _redeem(put, round, price);
        _redeem(call_, 0, price); // must use the same cached fixing
        require(book.clearing().lockedQuote() == 0 && book.clearing().lockedBase() == 0);
    }

    function testExactSizingAsInClient() external {
        checkStart();
        source(A.USDC, 0.5 ether, 200e6);
        source(A.WBTC, 0.2 ether, 250000);
        book = new ArbitrumPilotBook(EXPIRY, address(this), Limits(10_000e6, 10_000_000, 1000e6, 10));
        require(IAsset(A.USDC).transfer(BUYER, 8e6));
        vm.prank(BUYER);
        require(IAsset(A.USDC).approve(address(book), 8e6));
        this.issue(false, true);
        this.issue(true, true);
        require(IAsset(A.USDC).allowance(BUYER, address(book)) == 0);
    }

    function issue(bool isCall, bool exact) external returns (OptionReserve vault) {
        require(msg.sender == address(this));
        (, int24 tick,,,,,) = IPool(A.POOL).slot0();
        int24 edge = tick / 10 * 10;
        int24 lower = edge + (isCall ? int24(200) : int24(-800));
        IAsset token = IAsset(isCall ? A.WBTC : A.USDC);
        uint256 amount = isCall ? 250000 : 125e6;
        require(token.approve(A.MANAGER, amount));
        (uint256 id, uint128 liquidity, uint256 x, uint256 y) = MANAGER.mint(
            V3Manager.Mint(
                A.WBTC,
                A.USDC,
                A.FEE,
                lower,
                lower + 600,
                isCall ? amount : 0,
                isCall ? 0 : amount,
                isCall ? amount - 1 : 0,
                isCall ? 0 : amount - 1,
                address(this),
                block.timestamp
            )
        );
        require(liquidity > 0 && (isCall ? y : x) == 0);
        require(token.approve(A.MANAGER, 0));
        MANAGER.approve(address(book), id);
        Series memory s = Series(EXPIRY, isCall ? 48_000e6 : 50_000e6, isCall);
        uint128 units = liquidity * 41 / 100;
        if (exact) {
            uint256 state = vm.snapshotState();
            (uint256 a, uint256 b) = MANAGER.decreaseLiquidity(
                IPositionManager.DecreaseLiquidityParams(id, liquidity, 0, 0, block.timestamp)
            );
            require(vm.revertToState(state));
            uint256 principal = isCall ? a : b;
            uint256 amountPerLot = OptionMath.collateral(s, 1);
            units = uint128((amountPerLot * liquidity + principal - 1) / principal);
        }
        Request memory ask = Request(s, Side.Write, 2000e6, 2, EXPIRY, id, units, address(0));
        (uint256 order,) = book.submit(ask, new uint256[](0), Policy.Limit);
        require(book.executable(order));
        Request memory bid = Request(s, Side.Bid, 2000e6, 1, EXPIRY, 0, 0, address(0));
        uint256[] memory ids = new uint256[](1);
        ids[0] = order;
        for (uint256 i = 0; i < 2; ++i) {
            vm.prank(BUYER);
            (, uint32 filled) = book.submit(bid, ids, Policy.FillOrKill);
            require(filled == 1);
        }
        require(!book.executable(order) && MANAGER.ownerOf(id) == address(this));
        require(book.inspect(id, isCall).liquidity == liquidity - 2 * units);
        MANAGER.approve(address(0), id);
        require(!book.inspect(id, isCall).approved);
        _collectSurplus(id, isCall, exact);
        vault = book.clearing().vault(OptionMath.key(s));
        require(token.balanceOf(address(vault)) == OptionMath.collateral(s, 2));
    }

    function _collectSurplus(uint256 id, bool isCall, bool exact) private {
        uint128 owed = book.inspect(id, isCall).owed;
        if (exact) require(owed <= 2);
        else require(owed == (isCall ? 4998 : 2499998));
        IAsset token = IAsset(isCall ? A.WBTC : A.USDC);
        uint256 start = token.balanceOf(address(this));
        if (owed != 0) {
            MANAGER.collect(IPositionManager.CollectParams(id, address(this), type(uint128).max, type(uint128).max));
            require(token.balanceOf(address(this)) == start + owed);
        }
        require(book.inspect(id, isCall).owed == 0);
        emit SurplusReturned(isCall, owed);
    }

    function _redeem(OptionReserve v, uint80 round, uint128 price) private {
        Series memory s = v.terms();
        bytes32 key = OptionMath.key(s);
        uint128 initial = v.outstanding();
        uint256 writer = v.asset().balanceOf(address(this));
        uint256 buyer = v.asset().balanceOf(BUYER);
        book.settleAndClaim(key, round, BUYER, true);
        book.claim(key, address(this), false);
        require(v.fixedPrice() && v.fixing() == price && v.outstanding() == 0);
        require(v.longReceived(BUYER) > 0 && v.shortReceived(address(this)) > 0);
        require(v.longReceived(BUYER) + v.shortReceived(address(this)) == initial);
        require(v.asset().balanceOf(address(this)) == writer + v.shortReceived(address(this)));
        require(v.asset().balanceOf(BUYER) == buyer + v.longReceived(BUYER));
        require(v.asset().balanceOf(address(v)) == 0);
        // Independently computed integer-atom payouts for this exact pair of rounds.
        require(v.longReceived(BUYER) == (s.isCall ? 4791 : 1644060));
        require(v.shortReceived(address(this)) == (s.isCall ? 195209 : 98355940));
        emit Payment(s.isCall, initial, v.longReceived(BUYER), v.shortReceived(address(this)));
    }
}
