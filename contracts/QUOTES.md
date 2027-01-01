# Testnet request for quote

A quote is an offer to reserve a short-lived, directed order on the existing European order book. It conveys no authority over existing users, assets or settlement. A reservation uses public faucet assets only. Never send assets or grant approvals to the maker.

## Lifecycle

1. Read the two-sided surface, the report time, available size and deadline. Prices are six-decimal test USDC per BTC. The minimum price increment is 0.01 per BTC. Each lot represents 0.001 BTC.
2. Simulate and call `QuoteMaker.reserve`. For a purchase the maker sources a covered write from its own V3 position. For a sale it escrows the premium. The caller pays test gas. No premium changes hands yet.
3. Verify the emitted book order, counterparty, exact price, direction, quantity and expiry. Only the requesting wallet can trade against it. Use `OptionBook.submit` with that order ID and fill-or-kill. Only the existing book can receive a premium allowance or NFT approval. A fill enters ordinary segregated clearing. Selling a long transfers the existing option.
4. To abandon a reservation the requester may call `release`. Unfilled orders expire even without a keeper. Anyone may return their remaining premium to the maker via `sweep` or normal expiry cancellation. The next reservation also sweeps old slots. A refund never touches the reserve backing a matched position.

Each signed sheet lives for at most 120 seconds. A reservation needs over 25 seconds left. The entire lifespan must fit within 900 seconds of the underlying report. Terms end at 08:00 UTC within 45 days and intake closes at least ten minutes before expiry. One active reservation per wallet, one use per signed row per wallet, 16 active slots and ten lots maximum per request. Filled gross long and short positions plus outstanding reservations may not exceed 100 maker lots per series. Capacity can disappear between display and execution.

## Pricing and trust

The backend constructs two-sided demo premiums from verified BTC/USD observations, remaining time, an illustrative volatility smile, inventory and spread. No client chooses the model inputs. Indicative premiums can differ from resting orders. Indicative liquidity never counts toward executed volume. Zero rates, the volatility assumptions and the issuer inventory limits are conventions for testing and do not represent an external option market.

The unprivileged EIP-712 attestor is separate from all transaction signers. The domain uses `Hyperloop Test Quotes`, version `1`, destination chain ID and the deployed maker. The struct also binds the exact book. Arbitrum Sepolia verifies the current Chainlink round at reservation. Robinhood relies on the attested reference for quoting only. A bad attestor could offer unfavorable test prices or stop quoting. Neither an attestation nor a reservation can fix a position. Only the original Chainlink / CCIP adapters determine settlement.

## Reproduce

Run `forge test --match-contract QuoteMakerTest` and `python3 -B integration/uniswap.py` in this directory. Integration tests use pinned upstream Uniswap V3 bytecode and exercise both token orders. From a clean published build, pass only the dedicated public attestor address to `python3 -B script/quotes.py --chain 421614 --attestor "$ATTESTOR"`. Repeat for 46630. Without `--broadcast` these runs estimate gas only. A fresh release requires an encrypted test operator and independent confirmation of the destination book, artifact and public identity. Keep the transaction journal. Verify the resulting chain, book, maker, attestor, deployment transaction and runtime hash before pinning a release. No production network is enabled.
