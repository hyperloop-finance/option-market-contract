// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Series, NotAuthorized} from "../exchange/BookTypes.sol";
import {OptionMath} from "../exchange/OptionMath.sol";
import {PilotFixing} from "./PilotFixing.sol";

/// @dev All cash fields are in USDC atoms. Calls are in satoshis, lots in 0.001 WBTC.
struct Limits {
    uint128 puts;
    uint128 calls;
    uint128 bids;
    uint32 lots;
}

error IntakeClosed();
error CapExceeded();
error BadPilot();

/// @notice One maturity, five strikes. The guardian can permanently stop trading
/// but has no control of prices, market parameters, escrow or any exit.
contract PilotControls {
    enum Status {
        Open,
        Stopped,
        Closed,
        Unavailable
    }
    event Stopped(address indexed by);
    uint64 public constant STEP = 1000e6;
    uint128 public constant MAX_PREMIUM = 100e6;
    address public immutable guardian;
    PilotFixing public immutable index;
    uint64 public immutable center;
    uint64 public immutable maturity;
    uint64 public immutable closeAt;
    uint128 public immutable putCap;
    uint128 public immutable callCap;
    uint128 public immutable bidCap;
    uint32 public immutable maxLots;
    bool public stopped;

    constructor(PilotFixing source, address stopAuthority, Limits memory caps) {
        uint64 expiry = source.maturity();
        if (
            stopAuthority.code.length == 0 || expiry % 1 days != 8 hours || expiry <= block.timestamp + 2 hours
                || expiry > block.timestamp + 7 days || caps.puts == 0 || caps.puts > 10_000e6 || caps.calls < 100_000
                || caps.calls > 10_000_000 || caps.bids == 0 || caps.bids > 1000e6 || caps.lots == 0 || caps.lots > 10
        ) revert BadPilot();
        uint256 strike = (uint256(source.spot()) + STEP / 2) / STEP * STEP;
        if (strike <= 2 * STEP || strike > type(uint64).max - 2 * STEP || caps.puts < (strike + 2 * STEP) / 1000) {
            revert BadPilot();
        }
        center = uint64(strike);
        maturity = expiry;
        closeAt = expiry - 1 hours;
        putCap = caps.puts;
        callCap = caps.calls;
        bidCap = caps.bids;
        maxLots = caps.lots;
        guardian = stopAuthority;
        index = source;
    }

    function status() public view returns (Status) {
        if (stopped) return Status.Stopped;
        if (block.timestamp >= closeAt) return Status.Closed;
        try index.spot() returns (uint128) {
            return Status.Open;
        } catch {
            return Status.Unavailable;
        }
    }

    function validate(Series calldata s, uint32 lots, uint64 price) external view {
        if (status() != Status.Open) revert IntakeClosed();
        if (
            s.expiry != maturity || s.strike % STEP != 0 || s.strike < center - 2 * STEP || s.strike > center + 2 * STEP
        ) {
            revert BadPilot();
        }
        if (lots > maxLots || OptionMath.cash(price, lots) > MAX_PREMIUM) revert CapExceeded();
    }

    function stop() external {
        if (msg.sender != guardian) revert NotAuthorized();
        if (stopped) revert IntakeClosed();
        stopped = true;
        emit Stopped(msg.sender);
    }
}
