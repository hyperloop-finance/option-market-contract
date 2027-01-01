// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {PilotFeedFixture, ReplayFeed} from "./PilotFixing.t.sol";
import {BoundFixing, IFeed, BadData, BadTime, UnsafeSequencer} from "../../src/pilot/PilotFixing.sol";

contract HistoryProxy is ReplayFeed {
    mapping(uint16 => address) public phaseAggregators;

    function map(uint16 phase, address source) external {
        phaseAggregators[phase] = source;
    }
}

contract BoundHistoryTest is PilotFeedFixture {
    HistoryProxy private proxy;
    uint80 private constant SWITCH = (uint80(3) << 64) + 1;

    function setUp() external {
        time.warp(NOW);
        feeds();
        proxy = new HistoryProxy();
        proxy.set(FIRST, 80_000e8, NOW - 30);
        proxy.map(2, address(btcFeed));
        fixing = new BoundFixing(
            T, IFeed(address(proxy)), IFeed(address(usdFeed)), IFeed(address(wrappedFeed)), IFeed(address(seq))
        );
    }

    function roll() internal {
        time.warp(T + 2 hours);
        proxy.set(NEXT - 1, 80_500e8, T - 5 minutes);
        proxy.set(NEXT, 78_000_12345678, T + 1);
        proxy.map(3, address(usdFeed));
        proxy.set(SWITCH, 94_000e8, T + 300);
    }

    function testBoundHistoryAllowsLateFirstFixingAndStopsIntake() external {
        roll();
        time.expectRevert(BadData.selector);
        fixing.spot();
        require(fixing.priceAt(T, NEXT) == 78_000_123456);
        (uint80 round, uint128 price) = fixing.locate(T);
        require(round == NEXT && price == 78_000_123456);
    }

    function testRemappingTheOpeningPhaseInvalidatesTheHint() external {
        roll();
        proxy.map(2, address(usdFeed));
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT);
        time.expectRevert(BadData.selector);
        fixing.locate(T);
    }

    function testReplacementRoundCanNeverSupplyTheStrikeOutcome() external {
        roll();
        proxy.set(SWITCH, 92_500e8, T - 10);
        proxy.set(SWITCH + 1, 90_000e8, T);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, SWITCH + 1);
        require(fixing.priceAt(T, NEXT) == 78_000_123456);
    }

    function testAbsentOpeningBracketStillBlocksAfterRetirement() external {
        roll();
        proxy.set(NEXT, 0, 0);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT);
        time.expectRevert(BadData.selector);
        fixing.locate(T);
    }

    function testRetirementPreservesUptimeAndConfirmationRequirements() external {
        roll();
        time.warp(T + 3600);
        time.expectRevert(BadTime.selector);
        fixing.priceAt(T, NEXT);
        time.warp(T + 7200);
        seq.set(UP + 1, 1, T - 10);
        time.expectRevert(UnsafeSequencer.selector);
        fixing.priceAt(T, NEXT);
    }

    function testRetirementDoesNotMakeALateOrOutOfOrderReportValid() external {
        roll();
        proxy.set(NEXT, 79_000e8, T + 3601);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT);
        proxy.set(NEXT - 1, 79_000e8, T);
        proxy.set(NEXT, 79_100e8, T + 100);
        time.expectRevert(BadData.selector);
        fixing.priceAt(T, NEXT);
    }
}
