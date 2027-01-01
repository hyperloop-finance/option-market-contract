// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {OptionBook} from "../exchange/OptionBook.sol";
import {OptionReserve} from "../exchange/OptionReserve.sol";
import {OptionMath} from "../exchange/OptionMath.sol";
import {Series, Request, LimitOrder, Side, Policy, Reentrant} from "../exchange/BookTypes.sol";
import {FaucetLiquidity} from "./ScenarioMaker.sol";

struct MakerQuote {
    uint64 expiry;
    uint64 strike;
    bool isCall;
    uint64 bid;
    uint64 ask;
    uint32 maxLots;
    uint80 round;
    uint64 spot;
    uint64 updatedAt;
    uint64 issuedAt;
    uint64 deadline;
}

interface ISpot {
    function latest() external view returns (uint80, uint128, uint64);
}

error QuoteBusy();
error QuoteInvalid();

/// @notice Test-only RFQ liquidity, with no access to a user's approvals.
/// Reserving posts a short-lived directed order. Only the book can match it.
/// The price service has no permission over execution, cancellation or settlement.
contract QuoteMaker is FaucetLiquidity {
    address public immutable attestor;
    bytes32 private constant DOMAIN =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant TYPEHASH = keccak256(
        "MakerQuote(address book,uint64 expiry,uint64 strike,bool isCall,uint64 bid,uint64 ask,uint32 maxLots,uint80 round,uint64 spot,uint64 updatedAt,uint64 issuedAt,uint64 deadline)"
    );
    mapping(bytes32 => mapping(address => bool)) public used;
    uint256[16] public orders;
    bool private entered;

    event Reserved(uint256 indexed orderId, address indexed requester, bytes32 indexed quoteHash);

    constructor(OptionBook market, address signer) FaucetLiquidity(market) {
        if (signer == address(0)) revert QuoteInvalid();
        attestor = signer;
    }

    modifier guard() {
        if (entered) revert Reentrant();
        entered = true;
        _;
        entered = false;
    }

    function digest(MakerQuote calldata q) public view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(DOMAIN, keccak256("Hyperloop Test Quotes"), keccak256("1"), block.chainid, address(this))
        );
        return keccak256(abi.encodePacked(hex"1901", domain, keccak256(abi.encode(TYPEHASH, address(book), q))));
    }

    function _verify(MakerQuote calldata q, uint32 lots, bytes calldata sig) private returns (bytes32 key) {
        if (
            block.chainid != 31337 && block.chainid != 421614 && block.chainid != 46630
                || q.deadline <= block.timestamp + 25 || q.issuedAt > block.timestamp
                || q.deadline > uint256(q.issuedAt) + 120 || q.updatedAt > q.issuedAt
                || q.deadline > uint256(q.updatedAt) + 900 || q.round == 0 || q.expiry % 1 days != 8 hours
                || q.expiry < uint256(q.deadline) + 600 || q.expiry > block.timestamp + 45 days || q.spot < 1000e6
                || q.spot > 500_000e6 || q.strike < q.spot / 2 || q.strike > q.spot * 2 || q.bid == 0 || q.bid >= q.ask
                || q.ask > (q.isCall ? q.spot : q.strike) || q.bid % 10000 != 0 || q.ask % 10000 != 0
                || q.strike % 10000 != 0 || lots == 0 || lots > q.maxLots || q.maxLots > 10 || sig.length != 65
        ) revert QuoteInvalid();
        key = digest(q);
        uint8 v = uint8(sig[64]);
        bytes32 s = bytes32(sig[32:64]);
        if (
            (v != 27 && v != 28) || uint256(s) > 0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0
                || ecrecover(key, v, bytes32(sig[:32]), s) != attestor || used[key][msg.sender]
        ) revert QuoteInvalid();
        if (block.chainid == 421614) {
            (uint80 round, uint128 price, uint64 updated) = ISpot(address(book.oracle())).latest();
            if (round != q.round || price != q.spot || updated != q.updatedAt) revert QuoteInvalid();
        }
        used[key][msg.sender] = true;
    }

    /// @notice Buy is from the requester's perspective. No user tokens move
    /// until the user submits their own explicit fill to the original book.
    function reserve(MakerQuote calldata q, bool buy, uint32 lots, bytes calldata signature)
        external
        guard
        returns (uint256 id)
    {
        bytes32 key = _verify(q, lots, signature);
        Series memory series = Series(q.expiry, q.strike, q.isCall);
        bytes32 seriesKey = OptionMath.key(series);
        (uint256 free, uint256 gross) = _clear(msg.sender, seriesKey);
        if (free == orders.length) revert QuoteBusy();
        // Count pending orders as well as both sides already held. Buying a
        // hedge never releases a writer's collateral in this book.
        OptionReserve vault = book.clearing().vault(seriesKey);
        if (address(vault) != address(0)) {
            (uint64 longs, uint64 shorts,,) = vault.position(address(this));
            gross += uint256(longs) + shorts;
        }
        if (gross + lots > 100) revert QuoteBusy();
        Request memory r =
            Request(series, buy ? Side.Write : Side.Bid, buy ? q.ask : q.bid, lots, q.deadline, 0, 0, msg.sender);
        if (buy) {
            (r.tokenId, r.liquidityPerLot) = position(series, lots);
            manager.approve(address(book), r.tokenId);
        } else {
            uint128 cashAmount = OptionMath.cash(q.bid, lots);
            fund(usd, cashAmount);
            require(usd.approve(address(book), cashAmount));
        }
        (id,) = book.submit(r, new uint256[](0), Policy.Limit);
        orders[free] = id;
        emit Reserved(id, msg.sender, key);
    }

    function _cancel(uint256 id) private {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        book.cancel(ids);
    }

    function _clear(address requester, bytes32 seriesKey) private returns (uint256 free, uint256 pending) {
        free = orders.length;
        for (uint256 i; i < orders.length; ++i) {
            uint256 id = orders[i];
            if (id != 0) {
                LimitOrder memory o = book.order(id);
                if (!o.cancelled && o.remaining != 0) {
                    if (block.timestamp < o.request.deadline) {
                        if (o.request.counterparty == requester) revert QuoteBusy();
                        if (OptionMath.key(o.request.series) == seriesKey) pending += o.remaining;
                        continue;
                    }
                    _cancel(id);
                }
                if (o.request.side == Side.Write) manager.approve(address(0), o.request.tokenId);
                delete orders[i];
            }
            if (free == orders.length) free = i;
        }
    }

    function release(uint256 id) external guard {
        LimitOrder memory o = book.order(id);
        if (o.maker != address(this) || o.request.counterparty != msg.sender) revert QuoteInvalid();
        _cancel(id);
        _clear(address(0), bytes32(0));
    }

    function sweep() external guard {
        _clear(address(0), bytes32(0));
    }
}
