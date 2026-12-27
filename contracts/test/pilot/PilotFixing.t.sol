// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {PilotFixing, IFeed, BadData, UnsafeSequencer, BadPeg, BadTime} from "../../src/pilot/PilotFixing.sol";

interface Clock {
    function warp(uint256) external;
    function expectRevert(bytes4) external;
    function expectRevert() external;
}

contract ReplayFeed {
    struct Report {
        uint80 id;
        int256 answer;
        uint256 started;
        uint256 updated;
        uint80 answered;
    }

    mapping(uint80 => Report) internal reports;
    uint8 public decimals = 8;
    uint80 public top;
    address public proposedAggregator;

    function propose(address next) external {
        proposedAggregator = next;
    }

    function setDecimals(uint8 d) external {
        decimals = d;
    }

    function set(uint80 id, int256 answer, uint256 t) public {
        reports[id] = Report(id, answer, t, t, id);
        if (id > top) top = id;
    }

    function corrupt(uint80 id, Report memory r) external {
        reports[id] = r;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return getRoundData(top);
    }

    function getRoundData(uint80 id) public view returns (uint80, int256, uint256, uint256, uint80) {
        Report memory r = reports[id];
        return (r.id, r.answer, r.started, r.updated, r.answered);
    }
}

abstract contract PilotFeedFixture {
    Clock internal constant time = Clock(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint64 internal constant NOW = 1_799_971_200; // divisible by one day
    uint64 internal constant T = NOW + 1 days + 8 hours;
    uint80 internal constant FIRST = (uint80(2) << 64) + 572;
    uint80 internal constant NEXT = FIRST + 2;
    uint80 internal constant UP = (uint80(1) << 64) + 9;
    ReplayFeed internal btcFeed;
    ReplayFeed internal usdFeed;
    ReplayFeed internal wrappedFeed;
    ReplayFeed internal seq;
    PilotFixing internal fixing;

    function feeds() internal {
        btcFeed = new ReplayFeed();
        usdFeed = new ReplayFeed();
        wrappedFeed = new ReplayFeed();
        seq = new ReplayFeed();
        seq.setDecimals(0);
        seq.set(UP, 0, NOW - 2 days);
        btcFeed.set(FIRST, 80_000e8, NOW - 30);
        usdFeed.set(FIRST, 1e8, NOW - 120);
        wrappedFeed.set(FIRST, 1e8, NOW - 10 hours);
        fixing = new PilotFixing(
            T, IFeed(address(btcFeed)), IFeed(address(usdFeed)), IFeed(address(wrappedFeed)), IFeed(address(seq))
        );
    }

    function mature() internal {
        time.warp(T + 2 hours);
        btcFeed.set(NEXT - 1, 80_500e8, T - 5 minutes);
        btcFeed.set(NEXT, 78_000_12345678, T + 1);
        btcFeed.set(NEXT + 1, 101_000e8, T + 100);
    }
}

contract PilotFixingTest is PilotFeedFixture {
    function setUp() external {
        time.warp(NOW);
        feeds();
    }

    function testSpotAndSingleHistoricalFixingWithoutLatestFallback() external {
        require(fixing.spot() == 80_000e6);
        mature();
        require(fixing.priceAt(T, NEXT) == 78_000_123456);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT + 1);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT - 1);
        time.expectRevert(BadTime.selector);
        fixing.priceAt(T - 60, NEXT);
    }

    function testBlockTradingDuringSequencerDowntimeAndGrace() external {
        seq.set(UP + 1, 1, NOW - 300);
        time.expectRevert(UnsafeSequencer.selector);
        fixing.spot();
        seq.set(UP + 2, 0, NOW - 200);
        time.expectRevert(UnsafeSequencer.selector);
        fixing.spot();
        seq.set(UP + 2, 0, 0);
        time.expectRevert();
        fixing.spot();
    }

    function testGraceAloneDoesNotRefreshPrices() external {
        seq.set(UP + 1, 1, NOW - 5000);
        seq.set(UP + 2, 0, NOW - 4200);
        time.expectRevert(BadData.selector);
        fixing.spot();
        wrappedFeed.set(FIRST + 1, 1e8, NOW);
        require(fixing.spot() > 0);
    }

    function testRejectPegAndFreshnessFailuresForNewRiskOnly() external {
        usdFeed.set(FIRST, 98_999_999, NOW);
        time.expectRevert(BadPeg.selector);
        fixing.spot();
        usdFeed.set(FIRST, 100_000_000, NOW);
        wrappedFeed.set(FIRST, 101_000_001, NOW);
        time.expectRevert(BadPeg.selector);
        fixing.spot();
        wrappedFeed.set(FIRST, 1e8, NOW);
        time.warp(NOW + 601);
        time.expectRevert(BadData.selector);
        fixing.spot();
        mature();
        usdFeed.set(FIRST + 1, 20_000_000, T + 1);
        require(fixing.priceAt(T, NEXT) == 78_000_123456);
    }

    function testRejectMalformedOrFutureReportsAndChangedPhase() external {
        btcFeed.corrupt(FIRST, ReplayFeed.Report(FIRST, 80_000e8, NOW, NOW, FIRST - 1));
        time.expectRevert(BadData.selector);
        fixing.spot();
        btcFeed.set(FIRST, 80_000e8, NOW + 1);
        time.expectRevert(BadData.selector);
        fixing.spot();
        btcFeed.set(FIRST, 80_000e8, NOW);
        btcFeed.setDecimals(6);
        time.expectRevert(BadData.selector);
        fixing.spot();
        btcFeed.setDecimals(8);
        btcFeed.set((uint80(3) << 64) + 2, 80_000e8, NOW);
        time.expectRevert(BadData.selector);
        fixing.spot();
    }

    function testPendingReplacementStopsEveryNewRiskCheckWithoutChangingFixing() external {
        ReplayFeed[4] memory feeds_ = [btcFeed, usdFeed, wrappedFeed, seq];
        for (uint256 i; i < feeds_.length; i++) {
            feeds_[i].propose(address(0x123));
            time.expectRevert(BadData.selector);
            fixing.spot();
            feeds_[i].propose(address(0));
            require(fixing.spot() == 80_000e6);
        }
        btcFeed.propose(address(0x456));
        seq.propose(address(0x789));
        mature();
        (uint80 round, uint128 price) = fixing.locate(T);
        require(round == NEXT && price == 78_000_123456);
    }

    function testNoFirstRecordingAfterBtcProxyTransitionEvenWithOldReports() external {
        mature();
        require(fixing.priceAt(T, NEXT) == 78_000_123456);
        uint80 replacement = (uint80(3) << 64) + 11;
        btcFeed.set(replacement - 1, 81_000e8, T - 1);
        btcFeed.set(replacement, 85_000e8, T + 1);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, replacement);
        time.expectRevert(BadData.selector);
        fixing.locate(T);
    }

    function testNoEarlyFinalizationOrMissingNeighbor() external {
        mature();
        time.warp(T + 1 hours);
        time.expectRevert(BadTime.selector);
        fixing.priceAt(T, NEXT);
        time.warp(T + 1 hours + 1);
        require(fixing.priceAt(T, NEXT) > 0);
        btcFeed.set(NEXT - 1, 0, T - 1);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT);
        btcFeed.set(NEXT - 1, 80_000e8, T - 3601);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT);
        btcFeed.set(NEXT - 1, 80_000e8, T - 1);
        btcFeed.set(NEXT, 78_000e8, T + 3601);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT);
    }

    function testRecoveredNowButDownAtExpiryMustFail() external {
        mature();
        seq.set(UP + 1, 1, T - 1);
        seq.set(UP + 2, 0, T + 10);
        time.expectRevert(UnsafeSequencer.selector);
        fixing.priceAt(T, NEXT);
    }

    function testTransitionBeforeSelectedReportMustFail() external {
        mature();
        seq.set(UP + 1, 1, T + 1);
        seq.set(UP + 2, 0, T + 2);
        time.expectRevert(UnsafeSequencer.selector);
        fixing.priceAt(T, NEXT);
    }

    function testSubsequentOutageDoesNotRewriteMaturity() external {
        mature();
        for (uint80 i = 1; i <= 6; ++i) {
            seq.set(UP + i, int256(uint256(i % 2)), T + 100 * i);
        }
        require(fixing.priceAt(T, NEXT) == 78_000_123456);
    }

    function testHistoricalGraceAtExpiry() external {
        mature();
        seq.set(UP + 1, 1, T - 8000);
        seq.set(UP + 2, 0, T - 3600);
        time.expectRevert(UnsafeSequencer.selector);
        fixing.priceAt(T, NEXT);
        seq.set(UP + 2, 0, T - 3601);
        require(fixing.priceAt(T, NEXT) > 0);
    }

    function testFuzzAdjacentRound(uint16 offset, uint16 before_) external {
        uint256 lag = offset % 3700;
        uint256 prior = before_ % 3700;
        mature();
        btcFeed.set(NEXT - 1, 80_000e8, T - prior);
        btcFeed.set(NEXT, 70_000e8, T + lag);
        if (prior == 0 || prior > 3600 || lag > 3600) {
            time.expectRevert(BadData.selector);
            fixing.priceAt(T, NEXT);
        } else {
            require(fixing.priceAt(T, NEXT) == 70_000e6);
        }
    }
}
