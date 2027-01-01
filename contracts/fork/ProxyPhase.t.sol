// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {PinnedFork, IAsset} from "./ArbitrumAssets.t.sol";
import {V3Manager} from "../test/V3Manager.sol";
import {ArbitrumOne as A} from "../src/pilot/ArbitrumOne.sol";
import {ArbitrumPilotBook, CappedBook} from "../src/pilot/ArbitrumPilotBook.sol";
import {PilotControls, Limits, IntakeClosed} from "../src/pilot/PilotControls.sol";
import {PilotFixing, IFeed, BadData, BadTime} from "../src/pilot/PilotFixing.sol";
import {OptionReserve} from "../src/exchange/OptionReserve.sol";
import {OptionMath} from "../src/exchange/OptionMath.sol";
import {IPool, IPositionManager} from "../src/interfaces/IUniswapV3.sol";
import {IToken} from "../src/interfaces/IToken.sol";
import {Request, Series, Side, Policy} from "../src/exchange/BookTypes.sol";

/// @dev Keep the old selection rule as a negative control on the same blocks.
contract ControlBook is CappedBook {
    constructor(uint64 expiry, Limits memory caps)
        CappedBook(
            IPositionManager(A.MANAGER),
            IToken(A.WBTC),
            IToken(A.USDC),
            new PilotFixing(expiry, IFeed(A.BTC_USD), IFeed(A.USDC_USD), IFeed(A.WBTC_BTC), IFeed(A.SEQUENCER)),
            msg.sender,
            caps
        )
    {}
}

/// @dev A synthetic venue and one locally funded put. The chain's historical
/// proxy, aggregator and sequencer storage is never carried across a fork roll.
contract ProxyPhaseTest is PinnedFork {
    uint64 private constant APRIL = 1776326400; // Apr 16 08:00 UTC
    uint64 private constant SEPTEMBER = 1788508800; // Sep 4 08:00 UTC
    address private constant BUYER = address(0xB0b);
    IAsset private constant CASH = IAsset(A.USDC);
    V3Manager private constant MANAGER = V3Manager(A.MANAGER);
    CappedBook private book;
    bool private control;
    PilotFixing private index;
    OptionReserve private put;
    bytes32 private key;
    uint256 private resting;

    event KeeperWindow(uint256 lastRejected, uint256 firstAccepted, uint80 round, uint128 buyer, uint128 writer);
    event PhaseOutcome(uint64 expiry, bool recorded, uint80 round, uint128 price, uint128 unpaid);
    event LateRecording(uint80 round, uint128 price, uint128 buyer, uint128 writer, uint128 unpaid);

    // Read from a fresh EVM call. Solidity normally treats the environment
    // as fixed for the duration of a transaction. Arbitrum's NUMBER opcode
    // reports the underlying L1 number. The runner pins the L2 RPC hash.
    function readClock() external view returns (uint256, uint256, uint256) {
        return (block.number, block.timestamp, block.chainid);
    }

    function _roll(uint256 n, uint256 l1, uint256 when) private {
        vm.rollFork(n);
        (uint256 height, uint256 stamp, uint256 chain) = this.readClock();
        require(height == l1 || height == n, "wrong L1 / L2 height");
        require(stamp == when && chain == A.CHAIN, "wrong archive state");
    }

    function _open(uint64 expiry) private {
        source(A.USDC, 0.5 ether, 150e6);
        // Small test limits for one issuance and a second unfilled bid.
        Limits memory limits = Limits(1000e6, 1000000, 100e6, 2);
        if (control) book = new ControlBook(expiry, limits);
        else book = new ArbitrumPilotBook(expiry, address(this), limits);
        index = book.controls().index();
        require(book.controls().status() == PilotControls.Status.Open);
        (, int24 tick,,,,,) = IPool(A.POOL).slot0();
        int24 low = tick / 10 * 10 - 800;
        require(CASH.approve(A.MANAGER, 100e6));
        (uint256 token, uint128 liq, uint256 x, uint256 y) = MANAGER.mint(
            V3Manager.Mint(
                A.WBTC, A.USDC, A.FEE, low, low + 600, 0, 100e6, 0, 100e6 - 1, address(this), block.timestamp
            )
        );
        require(x == 0 && y >= 100e6 - 1 && liq > 0);
        require(CASH.approve(A.MANAGER, 0));
        MANAGER.approve(address(book), token);
        Series memory s = Series(expiry, book.controls().center(), false);
        key = OptionMath.key(s);
        Request memory sale = Request(s, Side.Write, 2000e6, 1, expiry, token, liq * 9 / 10, address(0));
        (uint256 ask,) = book.submit(sale, new uint256[](0), Policy.Limit);
        require(CASH.transfer(BUYER, 4e6));
        vm.prank(BUYER);
        require(CASH.approve(address(book), 4e6));
        uint256[] memory ids = new uint256[](1);
        ids[0] = ask;
        Request memory bid = Request(s, Side.Bid, 2000e6, 2, expiry, 0, 0, address(0));
        vm.prank(BUYER);
        (uint256 posted, uint32 filled) = book.submit(bid, ids, Policy.Limit);
        resting = posted;
        require(filled == 1 && posted != 0 && book.executable(posted) && book.escrowed() == 2e6);
        MANAGER.approve(address(0), token);
        require(MANAGER.ownerOf(token) == address(this) && CASH.allowance(BUYER, address(book)) == 0);
        put = book.clearing().vault(key);
        require(put.outstanding() == s.strike / 1000 && CASH.balanceOf(address(put)) == put.outstanding());
        vm.makePersistent(A.USDC);
        vm.makePersistent(address(book));
        vm.makePersistent(address(book.controls()));
        vm.makePersistent(address(index));
        vm.makePersistent(address(book.clearing()));
        vm.makePersistent(address(book.clearing().settlement()));
        vm.makePersistent(address(put));
    }

    function _refund() private {
        require(!book.executable(resting) && book.escrowed() == 2e6);
        uint256[] memory ids = new uint256[](1);
        ids[0] = resting;
        uint256 prior = CASH.balanceOf(BUYER);
        vm.prank(BUYER);
        book.cancel(ids);
        require(book.escrowed() == 0 && CASH.balanceOf(BUYER) == prior + 2e6);
    }

    function _pay(uint128 price) private {
        uint128 reserve = put.outstanding();
        uint256 beforeBuyer = CASH.balanceOf(BUYER);
        uint256 beforeWriter = CASH.balanceOf(address(this));
        book.claim(key, BUYER, true);
        book.claim(key, address(this), false);
        uint128 buyer = put.longReceived(BUYER);
        uint128 writer = put.shortReceived(address(this));
        require(CASH.balanceOf(BUYER) == beforeBuyer + buyer && CASH.balanceOf(address(this)) == beforeWriter + writer);
        require(put.fixedPrice() && put.fixing() == price && buyer + writer == reserve && put.outstanding() == 0);
        require(book.clearing().lockedQuote() == 0 && CASH.balanceOf(address(put)) == 0);
    }

    function _april() private returns (uint80 round, uint128 price) {
        _roll(452912770, 24888605, 1776296952);
        _open(APRIL);
        require(index.openingRound() >> 64 == 1);
        _roll(453157231, 24893683, 1776358114);
        require(index.feed().proposedAggregator() == address(0));
        _roll(453157232, 24893683, 1776358115);
        address pending = index.feed().proposedAggregator();
        require(pending != address(0));
        _roll(453161770, 24893779, 1776359251);
        require(index.feed().proposedAggregator() == pending);
        _refund();
        // A proposal does not alter a valid, confirmed historical bracket.
        (round, price) = index.locate(APRIL);
        require(round >> 64 == 1 && price > 0);
    }

    function testUnprivilegedRecordingAtEarliestConfirmedBlockProtectsBothHolders() external {
        _roll(452912770, 24888605, 1776296952);
        _open(APRIL);
        uint80 hint = 18446744073710367183;
        address observer = address(0xA11CE);
        _roll(453044904, 24891350, 1776330032);
        vm.prank(observer);
        try book.finalize(key, hint) {
            revert("early recording");
        } catch (bytes memory data) {
            require(bytes4(data) == BadTime.selector);
        }
        require(!put.fixedPrice() && put.outstanding() == 75e6);
        _roll(453044905, 24891350, 1776330033);
        (uint80 round, uint128 price) = index.locate(APRIL);
        require(round == hint && price == 74_696_767260);
        vm.prank(observer);
        book.finalize(key, round);
        (bool recorded, uint80 saved, uint128 value) = book.clearing().settlement().observation(APRIL);
        require(recorded && saved == round && value == price);
        // A third party can now return the expired bid only to its original maker.
        uint256 prior = CASH.balanceOf(BUYER);
        uint256[] memory ids = new uint256[](1);
        ids[0] = resting;
        vm.prank(observer);
        book.cancel(ids);
        require(CASH.balanceOf(BUYER) == prior + 2e6 && book.escrowed() == 0);
        _roll(453161771, 24893779, 1776359252);
        _pay(price);
        require(put.longReceived(BUYER) == 303233 && put.shortReceived(address(this)) == 74696767);
        emit KeeperWindow(453044904, 453044905, round, put.longReceived(BUYER), put.shortReceived(address(this)));
    }

    function testBtcUpgradeAfterRecordingPreservesHolderClaims() external {
        (uint80 round, uint128 price) = _april();
        book.finalize(key, round);
        _roll(453161771, 24893779, 1776359252);
        (uint80 latest,,,,) = index.feed().latestRoundData();
        require(latest >> 64 == 2 && index.feed().proposedAggregator() == address(0));
        _pay(price);
        emit PhaseOutcome(APRIL, true, round, price, put.outstanding());
    }

    function testBtcUpgradeBeforeFirstRecordingKeepsPrincipalLocked() external {
        control = true;
        (uint80 round, uint128 price) = _april();
        _roll(453161771, 24893779, 1776359252);
        (uint80 latest,,,,) = index.feed().latestRoundData();
        require(latest >> 64 == 2);
        try book.finalize(key, round) {
            revert("old phase accepted after migration");
        } catch (bytes memory revertData) {
            require(bytes4(revertData) == BadData.selector);
        }
        (bool recorded,,) = book.clearing().settlement().observation(APRIL);
        require(!recorded && !put.fixedPrice() && put.outstanding() > 0);
        require(put.outstanding() == CASH.balanceOf(address(put)) && put.outstanding() == book.clearing().lockedQuote());
        // The hint was valid just before the switch but nothing was recorded.
        emit PhaseOutcome(APRIL, false, round, price, put.outstanding());
    }

    function testPinnedHistoryCanFirstRecordAfterTheSwitch() external {
        (uint80 expected, uint128 value) = _april();
        _roll(453161771, 24893779, 1776359252);
        (uint80 latest,,,,) = index.feed().latestRoundData();
        require(latest >> 64 == 2);
        (bool recorded,,) = book.clearing().settlement().observation(APRIL);
        require(!recorded && !put.fixedPrice() && put.outstanding() == 75e6);
        (uint80 round, uint128 price) = index.locate(APRIL);
        require(round == expected && price == value);
        vm.prank(address(0xA11CE));
        book.finalize(key, round);
        _pay(price);
        require(put.longReceived(BUYER) == 303233 && put.shortReceived(address(this)) == 74696767);
        emit LateRecording(round, price, put.longReceived(BUYER), put.shortReceived(address(this)), put.outstanding());
    }

    function testCashUpgradeWithoutAdvanceSignalAllowsRefundAndBtcSettlement() external {
        _roll(501430018, 25899074, 1788466141);
        _open(SEPTEMBER);
        require(index.openingUsdc() >> 64 == 2 && index.usdcUsd().proposedAggregator() == address(0));
        _roll(501430019, 25899074, 1788466141);
        (uint80 current,,,,) = index.usdcUsd().latestRoundData();
        require(current >> 64 == 3 && book.controls().status() == PilotControls.Status.Unavailable);
        Request memory order = book.order(resting).request;
        try book.submit(order, new uint256[](0), Policy.Limit) {
            revert("new intake after migration");
        } catch (bytes memory revertData) {
            require(bytes4(revertData) == IntakeClosed.selector);
        }
        _refund();
        _roll(501900019, 25908992, 1788585558);
        (uint80 round, uint128 price) = index.locate(SEPTEMBER);
        require(round == 0x20000000000010d8a && price == 80_678_832360);
        book.finalize(key, round);
        _pay(price);
        emit PhaseOutcome(SEPTEMBER, true, round, price, put.outstanding());
    }
}
