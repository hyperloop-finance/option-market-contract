// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {V3Manager, TestRunner} from "./UniswapIntegration.t.sol";
import {TestCoin, TestFixing} from "../test/Fixtures.sol";
import {IToken} from "../src/interfaces/IToken.sol";
import {IPositionManager} from "../src/interfaces/IUniswapV3.sol";
import {IFixing} from "../src/interfaces/IFixing.sol";
import {OptionBook} from "../src/exchange/OptionBook.sol";
import {OptionReserve} from "../src/exchange/OptionReserve.sol";
import {OptionMath} from "../src/exchange/OptionMath.sol";
import {Request, Series, Policy, Side} from "../src/exchange/BookTypes.sol";
import {MakerQuote, QuoteMaker} from "../src/testnet/QuoteMaker.sol";

interface QuoteVM {
    function addr(uint256 key) external returns (address);
    function sign(uint256 key, bytes32 hash) external returns (uint8, bytes32, bytes32);
}

contract BookV3Integration {
    TestRunner constant vm = TestRunner(address(uint160(uint256(keccak256("hevm cheat code")))));
    V3Manager private manager;
    OptionBook private book;
    TestCoin private base;
    TestCoin private quote;
    TestFixing private source;
    address private constant buyer = address(0xBEEF);
    address private constant another = address(0xCAFE);
    uint64 private expiry;

    function deploy(bytes memory code) private returns (address a) {
        assembly ("memory-safe") { a := create(0, add(code, 32), mload(code)) }
        require(a.code.length != 0);
    }

    function testBookQuoteFirst() external {
        exercise(address(type(uint160).max));
    }

    function testBookBaseFirst() external {
        exercise(address(0x1100));
    }

    function testMakerQuoteFirst() external {
        exerciseMaker(address(type(uint160).max));
    }

    function testMakerBaseFirst() external {
        exerciseMaker(address(0x1100));
    }

    function exerciseMaker(address btc) private {
        setupPool(btc);
        QuoteVM signer = QuoteVM(address(vm));
        QuoteMaker maker = new QuoteMaker(book, signer.addr(12345));
        for (uint256 i; i < 2; i++) {
            MakerQuote memory q = MakerQuote(
                expiry,
                80_000e6,
                i == 0,
                900e6,
                1100e6,
                10,
                1,
                80_000e6,
                uint64(block.timestamp - 1),
                uint64(block.timestamp),
                uint64(block.timestamp + 120)
            );
            (uint8 v, bytes32 r, bytes32 s) = signer.sign(12345, maker.digest(q));
            vm.prank(buyer);
            uint256 id = maker.reserve(q, true, 10, abi.encodePacked(r, s, v));
            uint256 nft = book.order(id).request.tokenId;
            require(book.executable(id) && book.inspect(nft, q.isCall).owner == address(maker));
            uint256[] memory ids = new uint256[](1);
            ids[0] = id;
            Request memory take =
                Request(Series(expiry, q.strike, q.isCall), Side.Bid, q.ask, 10, q.deadline, 0, 0, address(maker));
            vm.prank(buyer);
            (, uint32 filled) = book.submit(take, ids, Policy.FillOrKill);
            require(filled == 10 && book.order(id).remaining == 0 && book.escrowed() == 0);
            maker.sweep();
            require(manager.getApproved(nft) == address(0) && manager.ownerOf(nft) == address(maker));
        }
        require(book.clearing().lockedBase() == 1e6 && book.clearing().lockedQuote() == 800e6);
    }

    function setupPool(address btc) private returns (address a, address b) {
        vm.warp(1_800_000_000);
        expiry = uint64(block.timestamp) + 86400;
        vm.etch(btc, address(new TestCoin(8)).code);
        base = TestCoin(btc);
        quote = new TestCoin(6);
        source = new TestFixing();
        address factory = deploy(vm.readFileBinary("cache/upstream/UniswapV3Factory.bin"));
        manager = V3Manager(
            deploy(
                bytes.concat(
                    vm.readFileBinary("cache/upstream/NonfungiblePositionManager.bin"),
                    abi.encode(factory, address(0), address(0))
                )
            )
        );
        book = new OptionBook(manager, IToken(btc), IToken(address(quote)), IFixing(address(source)));
        bool quoteFirst = address(quote) < btc;
        (a, b) = quoteFirst ? (address(quote), btc) : (btc, address(quote));
        manager.createAndInitializePoolIfNecessary(
            a, b, 3000, quoteFirst ? uint160(2801138548739306995936596911) : uint160(2240910838991445596749277529098)
        );
        // Position ranges are entirely on one side of the 80k pool.
        for (uint256 i; i < 2; ++i) {
            address who = i == 0 ? buyer : another;
            quote.mint(who, 10_000e6);
            vm.prank(who);
            quote.approve(address(book), type(uint256).max);
        }
    }

    function exercise(address btc) private {
        (address a, address b) = setupPool(btc);
        OptionReserve call_ = deal(a, b, true);
        OptionReserve put = deal(a, b, false);
        require(book.clearing().lockedBase() == 1e6 && book.clearing().lockedQuote() == 800e6);
        require(book.escrowed() == 0 && book.tradeCount() == 4);
        vm.warp(expiry);
        source.set(97_313e6);
        for (uint256 i; i < 2; ++i) {
            OptionReserve v = i == 0 ? call_ : put;
            bytes32 k = OptionMath.key(v.terms());
            book.finalize(k, 1);
            uint256 prior = v.outstanding();
            TestCoin token = i == 0 ? base : quote;
            uint256 start = token.balanceOf(buyer) + token.balanceOf(another) + token.balanceOf(address(this));
            book.claim(k, another, true);
            book.claim(k, address(this), false);
            book.claim(k, buyer, true);
            require(token.balanceOf(buyer) + token.balanceOf(another) + token.balanceOf(address(this)) == start + prior);
            require(v.outstanding() == 0 && token.balanceOf(address(v)) == 0);
        }
        require(book.clearing().lockedBase() == 0 && book.clearing().lockedQuote() == 0);
    }

    function deal(address a, address b, bool isCall) private returns (OptionReserve v) {
        TestCoin asset = isCall ? base : quote;
        uint128 capital = isCall ? uint128(1_200_000) : uint128(900e6);
        bool first = address(asset) == a;
        // cash first means tick -66,849. Otherwise tick +66,849.
        bool negative = a == address(quote);
        int24 lower = negative ? (first ? int24(-66600) : int24(-67800)) : (first ? int24(67200) : int24(66000));
        asset.mint(address(this), capital);
        asset.approve(address(manager), capital);
        (uint256 nft, uint128 units,,) = manager.mint(
            V3Manager.Mint(
                a,
                b,
                3000,
                lower,
                lower + 600,
                first ? capital : 0,
                first ? 0 : capital,
                0,
                0,
                address(this),
                block.timestamp
            )
        );
        manager.decreaseLiquidity(IPositionManager.DecreaseLiquidityParams(nft, units / 100, 0, 0, block.timestamp));
        manager.approve(address(book), nft);
        uint128 prior = book.inspect(nft, isCall).owed;
        require(prior > 0);
        Series memory s = Series(expiry, 80_000e6, isCall);
        uint128 perLot = units * 9 / 100;
        Request memory r = Request(s, Side.Write, 3000e6, 10, expiry, nft, perLot, address(0));
        (uint256 id,) = book.submit(r, new uint256[](0), Policy.Limit);
        require(book.executable(id) && book.inspect(nft, isCall).liquidity == units - units / 100);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        r.side = Side.Bid;
        r.tokenId = 0;
        r.liquidityPerLot = 0;
        r.lots = 3;
        vm.prank(buyer);
        book.submit(r, ids, Policy.FillOrKill);
        require(book.executable(id) && book.order(id).remaining == 7);
        r.lots = 7;
        vm.prank(another);
        book.submit(r, ids, Policy.FillOrKill);
        require(!book.executable(id) && manager.ownerOf(nft) == address(this));
        require(
            book.inspect(nft, isCall).liquidity == units - units / 100 - perLot * 10
                && book.inspect(nft, isCall).owed >= prior
        );
        v = book.clearing().vault(OptionMath.key(s));
        require(asset.balanceOf(address(v)) == OptionMath.collateral(s, 10));
    }
}
