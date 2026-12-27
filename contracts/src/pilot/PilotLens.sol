// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {OptionLens} from "../exchange/OptionLens.sol";
import {OptionMath} from "../exchange/OptionMath.sol";
import {LimitOrder, Side} from "../exchange/BookTypes.sol";
import {CappedBook} from "./ArbitrumPilotBook.sol";
import {PilotControls} from "./PilotControls.sol";

/// @notice Read-only pilot limits. Unused capacity is global and can change at
/// execution. A resale transfers a funded long and does not consume new room.
contract PilotLens is OptionLens {
    PilotControls public immutable controls;

    struct Intake {
        PilotControls.Status status;
        uint64 maturity;
        uint64 closeAt;
        uint64 center;
        uint64 step;
        uint32 maxLots;
        uint128 maxPremium;
        uint128 spot;
        uint256 putRoom;
        uint256 callRoom;
        uint256 bidRoom;
    }

    constructor(CappedBook target) OptionLens(target) {
        controls = target.controls();
    }

    /// @dev Zero spot when admission is closed means unavailable. It is
    /// never a settlement value. Use settlement.observation for payouts.
    function intake() external view returns (Intake memory r) {
        r.status = controls.status();
        r.maturity = controls.maturity();
        r.closeAt = controls.closeAt();
        r.center = controls.center();
        r.step = controls.STEP();
        r.maxLots = controls.maxLots();
        r.maxPremium = controls.MAX_PREMIUM();
        if (r.status == PilotControls.Status.Open) r.spot = controls.index().spot();
        r.putRoom = controls.putCap() - clearing.lockedQuote();
        r.callRoom = controls.callCap() - clearing.lockedBase();
        r.bidRoom = controls.bidCap() - book.escrowed();
    }

    /// @return viaLP Lots that can fill using new LP principal in isolation.
    /// @return viaLong Lots that can fill using existing longs instead.
    /// The two alternatives share remaining size and must never be summed.
    function capacity(uint256 id) external view returns (uint32 viaLP, uint32 viaLong) {
        if (!book.executable(id)) return (0, 0);
        LimitOrder memory o = book.order(id);
        if (o.request.side != Side.Write) viaLong = o.remaining;
        if (o.request.side != Side.Resale) {
            uint256 room = o.request.series.isCall
                ? controls.callCap() - clearing.lockedBase()
                : controls.putCap() - clearing.lockedQuote();
            uint256 canIssue = room / OptionMath.collateral(o.request.series, 1);
            viaLP = canIssue >= o.remaining ? o.remaining : uint32(canIssue);
        }
    }
}
