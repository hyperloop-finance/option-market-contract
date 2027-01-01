// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {BookFixture} from "./BookFixture.sol";
import {QuoteMaker, MakerQuote, QuoteBusy, QuoteInvalid} from "../../src/testnet/QuoteMaker.sol";
import {Side, Request, InvalidTerms, NotFillable} from "../../src/exchange/BookTypes.sol";

interface SignerFixture {
    function addr(uint256 key) external returns (address);
    function chainId(uint256 id) external;
    function sign(uint256 key, bytes32 hash) external returns (uint8, bytes32, bytes32);
}

contract QuoteMakerTest is BookFixture {
    SignerFixture private constant runner = SignerFixture(address(vm));
    uint256 private constant TEST_ONLY = 12345;
    QuoteMaker private maker;
    MakerQuote private q;

    function setUp() public override {
        super.setUp();
        maker = new QuoteMaker(book, runner.addr(TEST_ONLY));
        q = MakerQuote(
            expiry,
            80_000e6,
            false,
            1100e6,
            1300e6,
            6,
            42,
            80_250e6,
            uint64(block.timestamp - 10),
            uint64(block.timestamp),
            uint64(block.timestamp + 120)
        );
    }

    function signQuote() private returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = runner.sign(TEST_ONLY, maker.digest(q));
        return abi.encodePacked(r, s, v);
    }

    function bid(address taker, uint32 lots) private returns (uint256) {
        bytes memory sig = signQuote();
        vm.prank(taker);
        return maker.reserve(q, false, lots, sig);
    }

    function testDirectedBidFillsOnlyForRequesterAndUsesNormalClearing() external {
        uint256 id = bid(alice, 3);
        require(book.order(id).request.counterparty == alice && book.order(id).maker == address(maker));
        require(book.executable(id) && book.escrowed() == 3_300_000);
        Request memory other = write(bob, false, 3, 1100e6);
        vm.expectRevert();
        take(bob, other, id);
        take(alice, write(alice, false, 2, 1100e6), id);
        require(book.escrowed() == 1_100_000 && house.lockedQuote() == 160e6);
        vm.prank(alice);
        maker.release(id);
        require(book.order(id).cancelled && book.escrowed() == 0 && house.lockedQuote() == 160e6);
        require(cash.balanceOf(alice) == INITIAL + 2_200_000);
    }

    function testNoReplaysTermsSubstitutionOrUnrelatedRelease() external {
        bytes memory sig = signQuote();
        uint256 id = bid(alice, 1);
        vm.prank(bob);
        vm.expectRevert(QuoteInvalid.selector);
        maker.release(id);
        vm.prank(alice);
        maker.release(id);
        vm.prank(alice);
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, sig);
        q.bid += 1e6;
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, sig);
        require(book.orderCount() == 1 && book.escrowed() == 0);
    }

    function testSignatureBoundToMakerAndChain() external {
        bytes memory sig = signQuote();
        QuoteMaker another = new QuoteMaker(book, runner.addr(TEST_ONLY));
        vm.expectRevert(QuoteInvalid.selector);
        another.reserve(q, false, 1, sig);
        runner.chainId(46630);
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, sig);
        runner.chainId(42161);
        vm.expectRevert(InvalidTerms.selector);
        new QuoteMaker(book, alice);
    }

    function testInvalidReferenceClockSizeAndSpreadNeverEscrow() external {
        bytes memory sig = signQuote();
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 7, sig);
        q.updatedAt = uint64(block.timestamp - 3601);
        sig = signQuote();
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, sig);
        q.updatedAt = q.issuedAt;
        q.ask = q.bid;
        sig = signQuote();
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, sig);
        q.ask += 1e6;
        q.deadline += 1;
        sig = signQuote();
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, sig);
        q.deadline -= 1;
        sig = signQuote();
        vm.warp(block.timestamp + 100);
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, sig);
        require(book.orderCount() == 0 && book.escrowed() == 0);
    }

    function testBoundedSlotsAndExpiredBatchRestoresEveryAtom() external {
        for (uint160 i = 0; i < 16; i++) {
            bid(address(1000 + i), 1);
        }
        bytes memory sig = signQuote();
        vm.expectRevert(QuoteBusy.selector);
        maker.reserve(q, false, 1, sig);
        require(book.escrowed() == 16 * 1_100_000);
        vm.warp(q.deadline);
        q.issuedAt += 120;
        q.deadline += 120;
        uint256 fresh = bid(bob, 3);
        require(book.order(fresh).remaining == 3 && book.escrowed() == 3_300_000);
        for (uint256 i = 1; i <= 16; i++) {
            require(book.order(i).cancelled);
        }
        vm.warp(q.deadline);
        maker.sweep();
        maker.sweep();
        require(book.escrowed() == 0 && cash.balanceOf(address(maker)) == 1000e6);
    }

    function testCapIncludesFilledAndUnfilledAndReportAgeAtDeadline() external {
        q.maxLots = 10;
        q.updatedAt = q.issuedAt - 790;
        bytes memory sig = signQuote();
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, sig);
        q.updatedAt = q.issuedAt;
        for (uint160 i; i < 10; i++) {
            address user = address(1000 + i);
            uint256 id = bid(user, 10);
            if (i < 8) take(user, write(user, false, 10, q.bid), id);
        }
        sig = signQuote();
        vm.expectRevert(QuoteBusy.selector);
        maker.reserve(q, false, 1, sig);
        vm.prank(address(1008));
        maker.release(9);
        require(bid(alice, 10) == 11 && house.lockedQuote() == 6400e6);
    }

    function testRejectMalformedSignaturesAndDoubleReservation() external {
        bytes memory sig = signQuote();
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, hex"fe");
        sig[64] = 0;
        vm.expectRevert(QuoteInvalid.selector);
        maker.reserve(q, false, 1, sig);
        uint256 id = bid(bob, 3);
        q.bid -= 2e6;
        sig = signQuote();
        vm.prank(bob);
        vm.expectRevert(QuoteBusy.selector);
        maker.reserve(q, false, 2, sig);
        require(book.executable(id));
    }
}
