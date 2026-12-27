// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {CappedFixture} from "./PilotBook.t.sol";
import {ReplayFeed} from "./PilotFixing.t.sol";
import {CappedBook} from "../../src/pilot/ArbitrumPilotBook.sol";
import {PilotControls, Limits, IntakeClosed, BadPilot} from "../../src/pilot/PilotControls.sol";
import {PilotFixing, IFeed, BadData, BadTime} from "../../src/pilot/PilotFixing.sol";
import {PilotLens} from "../../src/pilot/PilotLens.sol";
import {OptionMath} from "../../src/exchange/OptionMath.sol";
import {OptionReserve} from "../../src/exchange/OptionReserve.sol";
import {OptionBook} from "../../src/exchange/OptionBook.sol";
import {IFactory, IPositionManager} from "../../src/interfaces/IUniswapV3.sol";
import {ITermMarket} from "../../src/interfaces/ITermMarket.sol";
import {IToken} from "../../src/interfaces/IToken.sol";
import {
    Request,
    Series,
    Side,
    Policy,
    BadPage,
    NotFillable,
    InvalidSource,
    InvalidPhase,
    InvalidTerms,
    InexactFunding
} from "../../src/exchange/BookTypes.sol";

interface LocalResponses {
    function mockCall(address target, bytes calldata data, bytes calldata response) external;
    function clearMockedCalls() external;
}

/// @dev Isolated acceptance tests with synthetic tokens and mock V3 positions.
/// No RPC, external wallet or non-local contracts are used by this suite.
contract PilotAcceptanceTest is CappedFixture {
    LocalResponses private constant responses = LocalResponses(address(vm));

    function _source(uint64 t) private returns (PilotFixing) {
        return new PilotFixing(
            t, IFeed(address(btcFeed)), IFeed(address(usdFeed)), IFeed(address(wrappedFeed)), IFeed(address(seq))
        );
    }

    function _reject(Limits memory caps) private {
        vm.expectRevert(BadPilot.selector);
        new PilotControls(fixing, address(this), caps);
    }

    function testTermAndCapBoundariesAtAllFiveStrikes() external {
        // The highest strike of the five must be coverable by at least one lot.
        _reject(Limits(82e6 - 1, 100000, 1e6, 1));
        _reject(Limits(10000e6 + 1, 100000, 1e6, 1));
        _reject(Limits(82e6, 99999, 1e6, 1));
        _reject(Limits(82e6, 100000, 1000e6 + 1, 1));
        _reject(Limits(82e6, 100000, 1e6, 11));
        PilotControls minimum = new PilotControls(fixing, address(this), Limits(82e6, 100000, 1e6, 1));
        for (uint64 i; i < 5; ++i) {
            uint64 strike = 78000e6 + i * 1000e6;
            minimum.validate(Series(T, strike, false), 1, 1000e6);
            minimum.validate(Series(T, strike, true), 1, 1000e6);
        }
        PilotFixing offHour = _source(T + 1);
        vm.expectRevert(BadPilot.selector);
        new PilotControls(offHour, address(this), limits());
        PilotFixing longTerm = _source(T + 6 days);
        vm.expectRevert(BadPilot.selector);
        new PilotControls(longTerm, address(this), limits());
        vm.warp(T - 2 hours);
        vm.expectRevert(BadPilot.selector);
        new PilotControls(fixing, address(this), limits());
    }

    function testFullTenSeriesTermUsesOnePriceAndBothCapsClear() external {
        bytes32[] memory keys = new bytes32[](10);
        uint80[] memory rounds = new uint80[](10);
        rounds[0] = NEXT;
        for (uint64 i; i < 10; ++i) {
            bool call_ = i >= 5;
            Request memory sale = request(Side.Write, call_, 1, 3000e6);
            sale.series.strike = 78000e6 + (i % 5) * 1000e6;
            sale.liquidityPerLot = OptionMath.collateral(sale.series, 1) + 1;
            vm.prank(alice);
            sale.tokenId = npm.open(call_, sale.liquidityPerLot, address(book));
            uint256 id = post(alice, sale);
            Request memory bid = request(Side.Bid, call_, 1, 3000e6);
            bid.series = sale.series;
            take(bob, bid, id);
            keys[i] = OptionMath.key(sale.series);
        }
        require(book.seriesCount() == 10 && book.tradeCount() == 10);
        require(house.lockedQuote() == controls.putCap() && house.lockedBase() == controls.callCap());
        require(cash.balanceOf(bob) == INITIAL - 30e6 && cash.balanceOf(alice) == INITIAL + 30e6);
        controls.stop();
        mature();
        vm.prank(bob);
        require(book.claimAll(keys, rounds) == 10);
        vm.prank(alice);
        require(book.claimAll(keys, new uint80[](10)) == 10);
        (bool recorded, uint80 round, uint128 price) = house.settlement().observation(T);
        require(recorded && round == NEXT && price == 78_000_123456);
        for (uint256 i; i < keys.length; ++i) {
            OptionReserve v = house.vault(keys[i]);
            require(v.fixing() == price && v.outstanding() == 0);
            require(v.longReceived(bob) + v.shortReceived(alice) == OptionMath.collateral(v.terms(), 1));
        }
        require(house.lockedQuote() == 0 && house.lockedBase() == 0);
    }

    function testOneWayStopCannotPreventExpiryRefundByAnotherAccount() external {
        uint256 bid = post(bob, request(Side.Bid, false, 2, 3000e6));
        controls.stop();
        vm.expectRevert(IntakeClosed.selector);
        controls.stop();
        vm.warp(T);
        vm.prank(chris);
        book.cancel(one(bid));
        require(book.escrowed() == 0 && cash.balanceOf(bob) == INITIAL && cash.balanceOf(chris) == INITIAL);
    }

    function testRejectsIdenticalTokenContractsAtConstruction() external {
        vm.expectRevert(InvalidTerms.selector);
        new OptionBook(IPositionManager(address(npm)), IToken(address(cash)), IToken(address(cash)), fixing);
    }

    function testMalformedRequestOrBatchLeavesPremiumAndInventoryAlone() external {
        Request memory bid = request(Side.Bid, false, 1, 3000e6);
        vm.expectRevert(InvalidTerms.selector);
        book.submit(bid, new uint256[](17), Policy.Limit);
        vm.expectRevert(InvalidTerms.selector);
        book.cancel(new uint256[](0));
        vm.expectRevert(InvalidTerms.selector);
        book.cancel(new uint256[](17));
        bid.tokenId = 1;
        vm.expectRevert(InvalidSource.selector);
        post(bob, bid);
        vm.expectRevert(InvalidSource.selector);
        post(alice, request(Side.Write, false, 1, 3000e6));
        require(book.orderCount() == 0 && book.escrowed() == 0 && cash.balanceOf(bob) == INITIAL);
    }

    function testAbsentSeriesHasNoPaymentAndNoObservation() external {
        mature();
        bytes32 none = key(true);
        vm.expectRevert(InvalidPhase.selector);
        book.finalize(none, NEXT);
        vm.expectRevert(InvalidPhase.selector);
        book.claim(none, alice, false);
        vm.expectRevert(NotFillable.selector);
        book.settleAndClaim(none, NEXT, bob, true);
        (bool recorded,,) = house.settlement().observation(T);
        require(!recorded && house.lockedBase() == 0 && house.lockedQuote() == 0);
    }

    function testSummaryAgreesWithActualTwoAssetObligations() external {
        issue(false, 1);
        issue(true, 2);
        post(chris, request(Side.Bid, false, 1, 3000e6));
        PilotLens viewer = new PilotLens(CappedBook(address(book)));
        (
            address market,
            address manager,
            address base,
            address quote,
            address oracle,
            address clearing,
            address settlement,
            uint256 seriesCount,
            uint256 orders,
            uint256 trades,
            uint256 escrow,
            uint256 lockedBase,
            uint256 lockedQuote
        ) = viewer.summary();
        require(market == address(book) && manager == address(npm) && base == address(btc) && quote == address(cash));
        require(oracle == address(fixing) && clearing == address(house) && settlement == address(house.settlement()));
        require(
            seriesCount == 2 && orders == 3 && trades == 2 && escrow == 3e6 && lockedBase == 200000
                && lockedQuote == 80e6
        );
        require(OptionMath.key(book.series(1)) == key(false) && OptionMath.key(book.series(2)) == key(true));
        vm.expectRevert(BadPage.selector);
        viewer.positions(bob, new bytes32[](65));
        require(viewer.positions(bob, new bytes32[](64)).length == 64);
    }

    function testBalanceDeficitDefersAllocationAndClaimWithoutLosingRights() external {
        OptionReserve v = issue(false, 1);
        mature();
        bytes32 series = key(false);
        cash.burn(address(v), 1);
        vm.expectRevert(InexactFunding.selector);
        book.finalize(series, NEXT);
        (bool recorded,,) = house.settlement().observation(T);
        require(!recorded && !v.fixedPrice() && v.outstanding() == 80e6);
        cash.mint(address(v), 1);
        book.finalize(series, NEXT);
        cash.burn(address(v), 1);
        vm.expectRevert(InexactFunding.selector);
        book.claim(series, bob, true);
        (uint64 lots, uint128 due) = v.claimable(bob, true);
        require(lots == 1 && due > 0 && v.longReceived(bob) == 0 && v.outstanding() == 80e6);
        cash.mint(address(v), 1);
        book.claim(series, bob, true);
        book.claim(series, alice, false);
        require(v.outstanding() == 0 && house.lockedQuote() == 0 && v.longReceived(bob) == due);
    }

    function testNoPremiumCreditedWhenMockTransferDeliversNothing() external {
        responses.mockCall(address(cash), abi.encodeWithSelector(IToken.transferFrom.selector), abi.encode(true));
        vm.expectRevert(ITermMarket.TransferMismatch.selector);
        post(bob, request(Side.Bid, true, 1, 3000e6));
        responses.clearMockedCalls();
        require(cash.balanceOf(bob) == INITIAL && cash.balanceOf(address(book)) == 0);
        require(book.escrowed() == 0 && book.orderCount() == 0);
    }

    function testUnavailableV3PoolOrMalformedPositionSuppressesQuote() external {
        Request memory offer = write(alice, false, 2, 3000e6);
        uint256 id = post(alice, offer);
        require(book.executable(id));
        responses.mockCall(address(npm), abi.encodeWithSelector(IFactory.getPool.selector), abi.encode(address(0)));
        require(!book.executable(id));
        responses.clearMockedCalls();
        responses.mockCall(
            address(npm),
            abi.encodeWithSelector(IPositionManager.positions.selector),
            abi.encode(
                uint96(0),
                address(0),
                address(cash),
                address(cash),
                uint24(500),
                int24(100),
                int24(100),
                uint128(1),
                uint256(0),
                uint256(0),
                uint128(0),
                uint128(0)
            )
        );
        require(!book.executable(id));
        responses.clearMockedCalls();
        require(book.executable(id) && book.order(id).remaining == 2);
    }

    function testMixedPrincipalFailsAtQuoteAndAtExecution() external {
        Request memory offer = write(alice, false, 1, 3000e6);
        bytes memory fn = abi.encodeWithSelector(IPositionManager.decreaseLiquidity.selector);
        responses.mockCall(address(npm), fn, abi.encode(uint256(1), uint256(1)));
        vm.expectRevert(InvalidSource.selector);
        post(alice, offer);
        responses.clearMockedCalls();
        uint256 id = post(alice, offer);
        responses.mockCall(address(npm), fn, abi.encode(uint256(1), uint256(1)));
        vm.expectRevert(InvalidSource.selector);
        take(bob, request(Side.Bid, false, 1, 3000e6), id);
        responses.clearMockedCalls();
        require(book.executable(id) && house.lockedQuote() == 0 && cash.balanceOf(bob) == INITIAL);
    }

    function testWrongCollectionAmountRestoresTheOpenQuoteAndOwnerLiquidity() external {
        Request memory offer = write(alice, true, 1, 3000e6);
        uint256 id = post(alice, offer);
        uint128 units = book.inspect(offer.tokenId, true).liquidity;
        responses.mockCall(
            address(npm), abi.encodeWithSelector(IPositionManager.collect.selector), abi.encode(uint256(0), uint256(0))
        );
        vm.expectRevert(InexactFunding.selector);
        take(bob, request(Side.Bid, true, 1, 3000e6), id);
        responses.clearMockedCalls();
        require(book.executable(id) && house.lockedBase() == 0 && cash.balanceOf(bob) == INITIAL);
        require(book.inspect(offer.tokenId, true).liquidity == units && book.tradeCount() == 0);
    }

    function testNoEarlyLocationAndNoReusedOpeningReport() external {
        vm.expectRevert(BadTime.selector);
        _source(NOW);
        vm.expectRevert(BadTime.selector);
        fixing.locate(T);
        mature();
        vm.expectRevert(BadData.selector);
        fixing.priceAt(T, FIRST);
        vm.expectRevert(BadTime.selector);
        fixing.locate(T + 60);
        btcFeed.corrupt(NEXT, ReplayFeed.Report(NEXT + 1, 78000e8, T, T, NEXT + 1));
        vm.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT);
    }

    function testUnsupportedUnitsAndZeroRoundedReferenceBlockNewOrders() external {
        seq.setDecimals(1);
        vm.expectRevert(BadData.selector);
        fixing.spot();
        seq.setDecimals(0);
        btcFeed.set(FIRST, 99, NOW);
        vm.expectRevert(BadData.selector);
        fixing.spot();
        btcFeed.set(FIRST, type(int256).max, NOW);
        vm.expectRevert(BadData.selector);
        fixing.spot();
    }
}
