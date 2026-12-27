// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {BookFixture, MockPositions, TestCoin} from "../exchange/BookFixture.sol";
import {PilotFixing} from "../../src/pilot/PilotFixing.sol";
import {PilotFeedFixture} from "./PilotFixing.t.sol";
import {PilotLens} from "../../src/pilot/PilotLens.sol";
import {CappedBook, ArbitrumPilotBook} from "../../src/pilot/ArbitrumPilotBook.sol";
import {PilotControls, Limits, IntakeClosed, CapExceeded, BadPilot} from "../../src/pilot/PilotControls.sol";
import {IPositionManager} from "../../src/interfaces/IUniswapV3.sol";
import {IToken} from "../../src/interfaces/IToken.sol";
import {Request, Series, Policy, Side, InvalidSource, NotAuthorized} from "../../src/exchange/BookTypes.sol";
import {OptionReserve} from "../../src/exchange/OptionReserve.sol";

contract LocalPilot is CappedBook {
    constructor(
        MockPositions manager_,
        TestCoin btc_,
        TestCoin usd_,
        PilotFixing source,
        address guardian,
        Limits memory caps
    )
        CappedBook(
            IPositionManager(address(manager_)), IToken(address(btc_)), IToken(address(usd_)), source, guardian, caps
        )
    {}
}

abstract contract CappedFixture is BookFixture, PilotFeedFixture {
    PilotControls internal controls;

    function limits() internal pure returns (Limits memory) {
        return Limits(400e6, 500_000, 20e6, 4);
    }

    function setUp() public virtual override {
        vm.warp(NOW);
        expiry = T;
        deadline = T;
        feeds();
        btc = new TestCoin(8);
        cash = new TestCoin(6);
        npm = new MockPositions(btc, cash);
        npm.setFee(500);
        LocalPilot pilot = new LocalPilot(npm, btc, cash, fixing, address(this), limits());
        book = pilot;
        controls = pilot.controls();
        house = book.clearing();
        fund(alice);
        fund(bob);
        fund(chris);
        fund(dan);
    }
}

contract PilotBookTest is CappedFixture {
    function testCapacityDistinguishesIssuanceFromTransfer() external {
        PilotLens panel = new PilotLens(CappedBook(address(book)));
        issue(false, 4);
        uint256 offer = post(alice, write(alice, false, 4, 3000e6));
        uint256 bid = post(chris, request(Side.Bid, false, 4, 3000e6));
        (uint32 fromLP, uint32 fromLong) = panel.capacity(offer);
        require(fromLP == 1 && fromLong == 0);
        (fromLP, fromLong) = panel.capacity(bid);
        require(fromLP == 1 && fromLong == 4);
        take(dan, request(Side.Bid, false, 1, 3000e6), offer);
        (fromLP, fromLong) = panel.capacity(bid);
        require(fromLP == 0 && fromLong == 4);
        PilotLens.Intake memory intake = panel.intake();
        require(intake.putRoom == 0 && intake.callRoom == 500_000 && intake.bidRoom == 8e6);
        require(intake.status == PilotControls.Status.Open && intake.spot == 80_000e6);
        controls.stop();
        (fromLP, fromLong) = panel.capacity(bid);
        require(fromLP == 0 && fromLong == 0 && panel.intake().spot == 0);
    }

    function testEnforceSeriesOrderSizeAndPremium() external {
        Request memory r = request(Side.Bid, false, 5, 3000e6);
        vm.expectRevert(CapExceeded.selector);
        post(bob, r);
        r.lots = 1;
        r.series.expiry += 60;
        vm.expectRevert(BadPilot.selector);
        post(bob, r);
        r.series.expiry = expiry;
        r.series.strike = 80_500e6;
        vm.expectRevert(BadPilot.selector);
        post(bob, r);
        r.series.strike = 83_000e6;
        vm.expectRevert(BadPilot.selector);
        post(bob, r);
        r.series.strike = 80_000e6;
        r.price = 120_000e6;
        vm.expectRevert(CapExceeded.selector);
        post(bob, r);
        require(book.orderCount() == 0 && cash.balanceOf(bob) == INITIAL);
    }

    function testEscrowCapAndAtomicReplace() external {
        uint256 id = post(bob, request(Side.Bid, true, 4, 4000e6));
        post(chris, request(Side.Bid, false, 1, 4000e6));
        require(book.escrowed() == 20e6);
        vm.prank(bob);
        vm.expectRevert(CapExceeded.selector);
        book.replace(id, 4, request(Side.Bid, true, 4, 4100e6), new uint256[](0), Policy.Limit);
        require(book.executable(id) && cash.balanceOf(bob) == INITIAL - 16e6);
        vm.prank(bob);
        book.replace(id, 4, request(Side.Bid, false, 2, 4000e6), new uint256[](0), Policy.Limit);
        require(book.escrowed() == 12e6 && !book.executable(id));
    }

    function testBothAssetsCappedAcrossStrikesAndResaleStillWorks() external {
        for (uint256 i; i < 2; ++i) {
            bool call_ = i == 0;
            issue(call_, 4);
            Request memory other = write(alice, call_, 2, 3000e6);
            other.series.strike = 79_000e6;
            uint256 id = post(alice, other);
            Request memory bid = request(Side.Bid, call_, 2, 3000e6);
            bid.series = other.series;
            require(book.executable(id));
            vm.expectRevert(CapExceeded.selector);
            take(chris, bid, id);
            require(book.order(id).remaining == 2);
            bid.lots = 1;
            take(chris, bid, id);
            require(!book.executable(id));
            uint256 resale = post(bob, request(Side.Resale, call_, 2, 4000e6));
            take(dan, request(Side.Bid, call_, 2, 4000e6), resale);
            require(book.available(key(call_), dan) == 2);
        }
        require(house.lockedBase() == 500_000 && house.lockedQuote() == 399e6);
    }

    function testMultiFillRollsBackFirstTransferAndLiquidityIfSecondExceedsCap() external {
        issue(false, 4);
        uint256[] memory ids = new uint256[](2);
        ids[0] = post(alice, write(alice, false, 1, 3000e6));
        ids[1] = post(chris, write(chris, false, 1, 3000e6));
        uint128 before_ = book.inspect(book.order(ids[0]).request.tokenId, false).liquidity;
        uint256 balance = cash.balanceOf(bob);
        vm.prank(bob);
        vm.expectRevert(CapExceeded.selector);
        book.submit(request(Side.Bid, false, 2, 3000e6), ids, Policy.ImmediateOrCancel);
        require(book.tradeCount() == 1 && house.lockedQuote() == 320e6);
        require(book.order(ids[0]).remaining == 1 && cash.balanceOf(bob) == balance);
        require(book.inspect(book.order(ids[0]).request.tokenId, false).liquidity == before_);
    }

    function testRestingCrossAndHaltCannotMoveEscrow() external {
        issue(true, 4);
        uint256 bid = post(bob, request(Side.Bid, true, 2, 3200e6));
        uint256 ask = post(alice, write(alice, true, 2, 3000e6));
        vm.expectRevert(CapExceeded.selector);
        book.cross(bid, ask);
        vm.prank(dan);
        vm.expectRevert(NotAuthorized.selector);
        controls.stop();
        controls.stop();
        vm.expectRevert(IntakeClosed.selector);
        book.cross(bid, ask);
        vm.expectRevert(IntakeClosed.selector);
        post(chris, request(Side.Bid, false, 1, 1000e6));
        vm.prank(bob);
        vm.expectRevert(IntakeClosed.selector);
        book.replace(bid, 2, request(Side.Bid, true, 1, 3000e6), new uint256[](0), Policy.Limit);
        require(!book.executable(ask) && !book.executable(bid) && book.escrowed() == 6400000);
        vm.prank(bob);
        book.cancel(one(bid));
        require(book.escrowed() == 0 && cash.balanceOf(bob) == INITIAL - 12e6);
    }

    function testUnhealthyOrClosedMarketsPermitRefundsAndFixedClaims() external {
        OptionReserve put = issue(false, 2);
        OptionReserve call_ = issue(true, 2);
        uint256 bid = post(chris, request(Side.Bid, true, 1, 3000e6));
        usdFeed.set(FIRST, 95_000_000, NOW);
        require(!book.executable(bid));
        vm.expectRevert(IntakeClosed.selector);
        post(bob, request(Side.Bid, false, 1, 3000e6));
        vm.prank(chris);
        book.cancel(one(bid));
        require(cash.balanceOf(chris) == INITIAL);
        controls.stop();
        mature();
        vm.expectRevert();
        book.finalize(key(false), NEXT + 1);
        require(put.outstanding() == 160e6 && !put.fixedPrice());
        book.settleAndClaim(key(false), NEXT, bob, true);
        seq.set(UP + 1, 1, T + 200);
        btcFeed.setDecimals(6);
        book.claim(key(false), alice, false);
        book.settleAndClaim(key(true), 0, bob, true);
        book.claim(key(true), alice, false);
        require(call_.fixing() == put.fixing() && put.fixing() == 78_000_123456);
        require(
            house.lockedBase() == 0 && house.lockedQuote() == 0 && put.outstanding() == 0 && call_.outstanding() == 0
        );
    }

    function testPendingUpgradeStopsEntryAndKeepsEscrowAndExistingClaimsAvailable() external {
        OptionReserve funded = issue(false, 1);
        uint256 bid = post(chris, request(Side.Bid, true, 1, 3000e6));
        btcFeed.propose(address(0x1234));
        require(controls.status() == PilotControls.Status.Unavailable && !book.executable(bid));
        vm.expectRevert(IntakeClosed.selector);
        post(dan, request(Side.Bid, true, 1, 3000e6));
        vm.prank(chris);
        book.cancel(one(bid));
        require(book.escrowed() == 0 && cash.balanceOf(chris) == INITIAL);
        mature();
        book.finalize(key(false), NEXT);
        btcFeed.set((uint80(3) << 64) + 77, 91_000e8, T + 200);
        book.claim(key(false), bob, true);
        book.claim(key(false), alice, false);
        require(funded.outstanding() == 0 && funded.fixing() == 78_000_123456);
    }

    function testPoolFeeAndCutoff() external {
        npm.setFee(3000);
        Request memory r = write(alice, true, 1, 2000e6);
        vm.expectRevert(InvalidSource.selector);
        post(alice, r);
        npm.setFee(500);
        uint256 id = post(alice, r);
        vm.warp(T - 1 hours);
        require(controls.status() == PilotControls.Status.Closed);
        require(!book.executable(id));
        vm.expectRevert(IntakeClosed.selector);
        take(bob, request(Side.Bid, true, 1, 3000e6), id);
        vm.prank(alice);
        book.cancel(one(id));
    }

    function testInvalidLaunchConfiguration() external {
        Limits memory caps = limits();
        caps.calls = 10_000_001;
        vm.expectRevert(BadPilot.selector);
        new LocalPilot(npm, btc, cash, fixing, address(this), caps);
        vm.expectRevert(BadPilot.selector);
        new LocalPilot(npm, btc, cash, fixing, alice, limits());
        vm.expectRevert();
        new ArbitrumPilotBook(T, address(this), limits());
    }
}
