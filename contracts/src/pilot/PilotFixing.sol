// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {IFixing, IRounds} from "../interfaces/IFixing.sol";

interface IFeed is IRounds {
    // Supported by the four pinned Arbitrum proxies. This is an intake
    // signal only. Proposal and confirmation can share a block.
    function proposedAggregator() external view returns (address);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

error BadData();
error BadPeg();
error BadTime();
error UnsafeSequencer();

/// @notice Single-expiry BTC/USD reference in six decimals. WBTC/BTC and
/// USDC/USD are intake checks only. Neither can reprice a funded position.
/// @dev Pinned Chainlink proxy phases. Missing history or an uncertain transition
/// blocks the first fixing. Once cached, claims never call this contract.
contract PilotFixing is IFixing {
    struct Report {
        uint80 id;
        int256 value;
        uint256 started;
        uint256 updated;
        uint80 answered;
    }

    uint256 public constant GRACE = 1 hours;
    uint256 public constant WINDOW = 1 hours;
    uint256 public constant CONFIRMATION = 1 hours;
    uint64 public immutable maturity;
    IFeed public immutable feed;
    IFeed public immutable usdcUsd;
    IFeed public immutable wbtcBtc;
    IFeed public immutable sequencer;
    uint80 public immutable openingRound;
    uint80 public immutable openingStatus;
    uint80 public immutable openingUsdc;
    uint80 public immutable openingWbtc;

    constructor(uint64 expiry, IFeed btc, IFeed cash, IFeed wrapper, IFeed status) {
        if (expiry <= block.timestamp) revert BadTime();
        maturity = expiry;
        feed = btc;
        usdcUsd = cash;
        wbtcBtc = wrapper;
        sequencer = status;
        openingRound = _latest(btc).id;
        openingStatus = _latest(status).id;
        openingUsdc = _latest(cash).id;
        openingWbtc = _latest(wrapper).id;
        spot();
    }

    function _check(Report memory r) private view {
        if (
            uint64(r.id) == 0 || r.id >> 64 == 0 || r.answered < r.id || r.started == 0 || r.started > r.updated
                || r.updated > block.timestamp
        ) revert BadData();
    }

    function _latest(IFeed src) private view returns (Report memory r) {
        (r.id, r.value, r.started, r.updated, r.answered) = src.latestRoundData();
        _check(r);
    }

    function _at(IFeed src, uint80 id) private view returns (Report memory r) {
        (r.id, r.value, r.started, r.updated, r.answered) = src.getRoundData(id);
        if (r.id != id) revert BadData();
        _check(r);
    }

    function _phase(uint80 id, uint80 start) private pure {
        if (id < start || (id >> 64) != (start >> 64)) revert BadData();
    }

    function _currentStatus() private view returns (Report memory r) {
        if (sequencer.decimals() != 0) revert BadData();
        r = _latest(sequencer);
        _phase(r.id, openingStatus);
        _up(r, block.timestamp);
    }

    function _up(Report memory r, uint256 at) private pure {
        if (r.value != 0 || r.started >= at || at - r.started <= GRACE || r.updated > at) revert UnsafeSequencer();
    }

    function _read(IFeed src, uint80 start, uint256 age, uint256 recovered) private view returns (uint256) {
        if (src.decimals() != 8) revert BadData();
        Report memory r = _latest(src);
        _phase(r.id, start);
        if (r.value <= 0 || r.updated <= recovered || block.timestamp - r.updated > age) revert BadData();
        return uint256(r.value);
    }

    function _price(uint256 raw) private pure returns (uint128) {
        uint256 p = raw / 100;
        if (p == 0 || p > type(uint128).max) revert BadData();
        return uint128(p);
    }

    /// @notice Reject stale prices, pre-recovery prices, and deviations over 1%.
    /// The latest BTC price is a trading indication only.
    function spot() public view returns (uint128) {
        // Never commit more collateral during an announced transition.
        // The active feeds remain authoritative for existing obligations.
        if (
            feed.proposedAggregator() != address(0) || sequencer.proposedAggregator() != address(0)
                || usdcUsd.proposedAggregator() != address(0) || wbtcBtc.proposedAggregator() != address(0)
        ) revert BadData();
        uint256 recovered = _currentStatus().started;
        uint256 btc = _read(feed, openingRound, 1 hours, recovered);
        uint256 cash = _read(usdcUsd, openingUsdc, 10 minutes, recovered);
        uint256 wrapper = _read(wbtcBtc, openingWbtc, 26 hours, recovered);
        if (cash < 99e6 || cash > 101e6 || wrapper < 99e6 || wrapper > 101e6) revert BadPeg();
        return _price(btc);
    }

    /// @dev Verify historical uptime at expiry and through the report. Starting
    /// from the deployment status bounds the lookup to at most 64 bisections.
    /// A later outage does not erase an earlier valid interval.
    function _uptime(uint256 reportTime) private view {
        Report memory current = _currentStatus();
        if (current.started <= maturity) {
            _up(current, maturity);
            return;
        }
        uint80 low = openingStatus;
        uint80 high = current.id;
        while (low < high) {
            uint80 mid = low + (high - low + 1) / 2;
            if (_at(sequencer, mid).started <= maturity) low = mid;
            else high = mid - 1;
        }
        _up(_at(sequencer, low), maturity);
        if (low >= current.id || _at(sequencer, low + 1).started <= reportTime) revert UnsafeSequencer();
    }

    function _reported(uint80 round) internal view virtual {
        _phase(_latest(feed).id, round);
    }

    function priceAt(uint64 expiry, uint80 round) public view returns (uint128) {
        if (expiry != maturity || block.timestamp < expiry) revert BadTime();
        if (round <= openingRound || feed.decimals() != 8) revert BadData();
        _phase(round, openingRound);
        _reported(round);
        Report memory before_ = _at(feed, round - 1);
        Report memory at = _at(feed, round);
        if (
            before_.value <= 0 || at.value <= 0 || before_.updated >= expiry || at.updated < expiry
                || expiry - before_.updated > WINDOW || at.updated - expiry > WINDOW
        ) revert BadData();
        if (block.timestamp - at.updated < CONFIRMATION) revert BadTime();
        _uptime(at.updated);
        return _price(uint256(at.value));
    }

    /// @notice Read convenience. Settlement rechecks every supplied hint.
    function locate(uint64 expiry) external view virtual returns (uint80 round, uint128 price) {
        if (expiry != maturity || block.timestamp < expiry) revert BadTime();
        uint80 hi = _latest(feed).id;
        uint80 lo = openingRound;
        _phase(hi, lo);
        while (lo < hi) {
            uint80 mid = lo + (hi - lo) / 2;
            if (_at(feed, mid).updated < expiry) lo = mid + 1;
            else hi = mid;
        }
        return (lo, priceAt(expiry, lo));
    }
}

interface IPhaseHistory {
    function phaseAggregators(uint16 phase) external view returns (address);
}

/// @notice A new term names the BTC source at inception, not the proxy's
/// current phase at the time the first keeper happens to arrive. The proxy
/// is still the only conduit. No caller may substitute a phase or a price.
contract BoundFixing is PilotFixing {
    address public immutable origin;
    bytes32 public immutable originCode;

    constructor(uint64 t, IFeed btc, IFeed cash, IFeed wrapper, IFeed status)
        PilotFixing(t, btc, cash, wrapper, status)
    {
        address source = _source();
        if (source.code.length == 0) revert BadData();
        origin = source;
        originCode = source.codehash;
    }

    function _source() private view returns (address) {
        return IPhaseHistory(address(feed)).phaseAggregators(uint16(openingRound >> 64));
    }

    function _reported(uint80) internal view override {
        if (_source() != origin || origin.codehash != originCode) revert BadData();
        // priceAt separately checks the opening phase, exact adjacent IDs,
        // both timestamps, both answers, confirmation and sequencer history.
    }

    /// @dev A retired phase may not have a discoverable last ID. Treat holes
    /// as upper bounds in this view only. No lookup result bypasses priceAt.
    function locate(uint64 expiry) external view override returns (uint80 round, uint128 price) {
        if (expiry != maturity || block.timestamp < expiry) revert BadTime();
        uint80 lo = openingRound + 1;
        uint80 hi = openingRound | uint80(type(uint64).max);
        while (lo < hi) {
            uint80 mid = lo + (hi - lo) / 2;
            try feed.getRoundData(mid) returns (uint80 id, int256, uint256, uint256 t, uint80) {
                if (id == mid && t != 0 && t < expiry) {
                    lo = mid + 1;
                    continue;
                }
            } catch {}
            hi = mid;
        }
        return (lo, priceAt(expiry, lo));
    }
}
