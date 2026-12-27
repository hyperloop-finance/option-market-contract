// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {CappedFixture} from "./PilotBook.t.sol";
import {BookVm, MockPositions} from "../exchange/BookFixture.sol";
import {ReplayFeed} from "./PilotFixing.t.sol";
import {CappedBook} from "../../src/pilot/ArbitrumPilotBook.sol";
import {PilotControls, CapExceeded, IntakeClosed} from "../../src/pilot/PilotControls.sol";
import {OptionReserve} from "../../src/exchange/OptionReserve.sol";
import {LimitOrder, Series, Request, Policy, Side} from "../../src/exchange/BookTypes.sol";
import {OptionMath} from "../../src/exchange/OptionMath.sol";

/// @dev Bounded small caps make both the success and the rejection paths common.
/// All rejection selectors are asserted. Unexpected reverts fail the campaign.
contract IntakeActions {
    BookVm private constant vm = BookVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    CappedBook private immutable book;
    PilotControls private immutable panel;
    MockPositions private immutable manager;
    ReplayFeed private immutable peg;
    address private immutable buyer;
    address private immutable writer;
    uint256 public tradesAtStop;

    constructor(CappedBook b, ReplayFeed usd, address long_, address short_) {
        book = b;
        panel = b.controls();
        manager = MockPositions(address(b.manager()));
        peg = usd;
        buyer = long_;
        writer = short_;
    }

    function _terms(bool call_, uint32 qty) private view returns (Request memory) {
        uint64 expiry = panel.maturity();
        return Request(Series(expiry, 80_000e6, call_), Side.Bid, 3000e6, qty, expiry, 0, 0, address(0));
    }

    function _one(uint256 id) private pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = id;
    }

    function _bidCheck(uint256 escrow, uint32 qty) private {
        if (panel.status() != PilotControls.Status.Open) vm.expectRevert(IntakeClosed.selector);
        else if (escrow + uint256(qty) * 3e6 > panel.bidCap()) vm.expectRevert(CapExceeded.selector);
    }

    function bid(bool call_, uint8 raw) external {
        if (book.orderCount() >= 24) return;
        uint32 qty = 1 + raw % 4;
        Request memory r = _terms(call_, qty);
        _bidCheck(book.escrowed(), qty);
        vm.prank(buyer);
        book.submit(r, new uint256[](0), Policy.Limit);
    }

    function revise(uint8 index, uint8 raw) external {
        uint256 n = book.orderCount();
        if (n == 0 || n >= 24) return;
        uint256 id = 1 + index % n;
        LimitOrder memory o = book.order(id);
        if (o.cancelled || o.remaining == 0 || o.request.side != Side.Bid) return;
        uint32 qty = 1 + raw % 4;
        Request memory r = _terms(o.request.series.isCall, qty);
        _bidCheck(book.escrowed() - uint256(o.remaining) * 3e6, qty);
        vm.prank(buyer);
        book.replace(id, o.remaining, r, new uint256[](0), Policy.Limit);
    }

    function hit(bool call_, uint8 raw, bool throughBook) external {
        if (book.orderCount() >= 23 || panel.status() != PilotControls.Status.Open) return;
        uint32 qty = 1 + raw % 4;
        Request memory bid_ = _terms(call_, qty);
        Request memory ask = _terms(call_, qty);
        ask.side = Side.Write;
        ask.liquidityPerLot = OptionMath.collateral(ask.series, 1) + 1;
        vm.prank(writer);
        ask.tokenId = manager.open(call_, ask.liquidityPerLot * qty, address(book));
        vm.prank(writer);
        (uint256 id,) = book.submit(ask, new uint256[](0), Policy.Limit);
        uint256 headroom =
            call_ ? panel.callCap() - book.clearing().lockedBase() : panel.putCap() - book.clearing().lockedQuote();
        bool tooLarge = headroom < OptionMath.collateral(ask.series, qty);
        if (throughBook && book.escrowed() + uint256(qty) * 3e6 <= panel.bidCap()) {
            vm.prank(buyer);
            (uint256 second,) = book.submit(bid_, new uint256[](0), Policy.Limit);
            if (tooLarge) vm.expectRevert(CapExceeded.selector);
            book.cross(id, second);
        } else {
            if (tooLarge) vm.expectRevert(CapExceeded.selector);
            vm.prank(buyer);
            book.submit(bid_, _one(id), Policy.FillOrKill);
        }
        if (tooLarge) require(book.order(id).remaining == qty && manager.ownerOf(ask.tokenId) == writer);
        else require(book.order(id).remaining == 0);
    }

    function cancel(uint8 index) external {
        uint256 n = book.orderCount();
        if (n == 0) return;
        uint256 id = 1 + index % n;
        LimitOrder memory o = book.order(id);
        if (o.cancelled || o.remaining == 0) return;
        vm.prank(o.maker);
        book.cancel(_one(id));
    }

    function update(bool ok) external {
        peg.set(peg.top(), ok ? int256(1e8) : int256(91e6), block.timestamp);
    }

    function stop() external {
        if (panel.stopped() || book.tradeCount() < 2) return;
        tradesAtStop = book.tradeCount();
        vm.prank(panel.guardian());
        panel.stop();
    }
}

contract PilotInvariantTest is CappedFixture {
    address[] private targets;
    IntakeActions private model;

    function setUp() public override {
        super.setUp();
        model = new IntakeActions(CappedBook(address(book)), usdFeed, bob, alice);
        targets.push(address(model));
    }

    function targetContracts() external view returns (address[] memory) {
        return targets;
    }

    function invariantAllIntakeAndEscrowBounded() external view {
        require(book.escrowed() <= controls.bidCap() && cash.balanceOf(address(book)) == book.escrowed());
        require(house.lockedBase() <= controls.callCap() && house.lockedQuote() <= controls.putCap());
        if (controls.stopped()) require(book.tradeCount() == model.tradesAtStop());
        uint256 refunds;
        for (uint256 i = 1; i <= book.orderCount(); ++i) {
            LimitOrder memory o = book.order(i);
            if (!o.cancelled && o.request.side == Side.Bid) refunds += uint256(o.remaining) * 3e6;
        }
        require(refunds == book.escrowed());
        for (uint256 i = 0; i < 2; i++) {
            bool call_ = i == 1;
            OptionReserve v = house.vault(key(call_));
            uint256 locked = call_ ? house.lockedBase() : house.lockedQuote();
            if (address(v) == address(0)) {
                require(locked == 0);
            } else {
                require(v.outstanding() == locked && v.asset().balanceOf(address(v)) == locked);
                require(uint256(v.totalLots()) * (call_ ? 100000 : 80e6) == locked);
            }
        }
    }

    /// @dev At the end of *every* random sequence, exercise refunds under
    /// a halt, fix once and pay both claimants in both possible orderings.
    function afterInvariant() external {
        if (!controls.stopped()) controls.stop();
        for (uint256 i = 1; i <= book.orderCount(); ++i) {
            LimitOrder memory o = book.order(i);
            if (o.cancelled || o.remaining == 0) continue;
            vm.prank(o.maker);
            book.cancel(one(i));
        }
        require(book.escrowed() == 0 && cash.balanceOf(address(book)) == 0);
        mature();
        for (uint256 i = 0; i < 2; i++) {
            bytes32 k = key(i == 1);
            OptionReserve v = house.vault(k);
            if (address(v) == address(0)) continue;
            uint128 prior = v.outstanding();
            book.finalize(k, NEXT);
            book.claim(k, i == 0 ? bob : alice, i == 0);
            book.claim(k, i == 0 ? alice : bob, i != 0);
            require(v.longReceived(bob) + v.shortReceived(alice) == prior && v.outstanding() == 0);
        }
        require(house.lockedBase() == 0 && house.lockedQuote() == 0);
    }
}
