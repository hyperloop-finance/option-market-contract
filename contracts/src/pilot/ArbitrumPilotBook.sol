// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {OptionBook} from "../exchange/OptionBook.sol";
import {OptionMath} from "../exchange/OptionMath.sol";
import {Request, Series, Side} from "../exchange/BookTypes.sol";
import {IPositionManager, IFactory} from "../interfaces/IUniswapV3.sol";
import {IToken} from "../interfaces/IToken.sol";
import {ArbitrumOne as A} from "./ArbitrumOne.sol";
import {PilotFixing, BoundFixing, IFeed} from "./PilotFixing.sol";
import {PilotControls, Limits, CapExceeded, BadPilot} from "./PilotControls.sol";

abstract contract CappedBook is OptionBook {
    PilotControls public immutable controls;

    constructor(IPositionManager npm, IToken btc, IToken usd, PilotFixing source, address guardian, Limits memory caps)
        OptionBook(npm, btc, usd, source)
    {
        controls = new PilotControls(source, guardian, caps);
    }

    function _approved(uint256 tokenId, address, uint24 fee) internal view override returns (bool) {
        return fee == A.FEE && manager.getApproved(tokenId) == address(this);
    }

    function _admit(Series memory s, uint32 lots, uint64 price) internal view override {
        controls.validate(s, lots, price);
    }

    function _checkBid(uint128 premium) internal view override {
        if (escrowed + premium > controls.bidCap()) revert CapExceeded();
    }

    function _fits(Series memory s, uint32 lots) private view returns (bool) {
        uint128 amount = OptionMath.collateral(s, lots);
        return s.isCall
            ? clearing.lockedBase() + amount <= controls.callCap()
            : clearing.lockedQuote() + amount <= controls.putCap();
    }

    function _checkIssue(Series memory s, uint32 lots) internal view override {
        if (!_fits(s, lots)) revert CapExceeded();
    }

    function _listed(Request storage r) internal view override returns (bool) {
        return controls.status() == PilotControls.Status.Open && (r.side != Side.Write || _fits(r.series, 1));
    }
}

/// @notice Research candidate for a single capped Arbitrum One term.
/// No testnet asset, substitute feed, cross-chain relay or privileged price input.
contract ArbitrumPilotBook is CappedBook {
    constructor(uint64 expiry, address guardian, Limits memory caps)
        CappedBook(IPositionManager(A.MANAGER), IToken(A.WBTC), IToken(A.USDC), _sourceForChain(expiry), guardian, caps)
    {}

    function _sourceForChain(uint64 expiry) private returns (PilotFixing) {
        if (
            block.chainid != A.CHAIN || IPositionManager(A.MANAGER).factory() != A.FACTORY
                || IFactory(A.FACTORY).getPool(A.WBTC, A.USDC, A.FEE) != A.POOL || A.POOL.code.length == 0
        ) {
            revert BadPilot();
        }
        return new BoundFixing(expiry, IFeed(A.BTC_USD), IFeed(A.USDC_USD), IFeed(A.WBTC_BTC), IFeed(A.SEQUENCER));
    }
}
