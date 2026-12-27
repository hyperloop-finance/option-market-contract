# One-term Arbitrum rehearsal

**No funded deployment.** The contracts in [src/pilot](src/pilot) are a review candidate. All balances described below belong to a local EVM. The hosted site remains on its recorded testnet deployments. Do not use this checkout to reproduce the old deployed bytecode. The original ABI is preserved, but adding internal hooks changes compiled output.

## What one trade does

An order names a side, a price per BTC, lots of 0.001 WBTC and one of five strikes. The center is the opening BTC/USD reference rounded to the nearest $1,000, with two strikes above and below at $1,000 intervals. Calls and puts use the same expiry. The chosen 08:00 UTC expiry must be more than two hours and at most seven days from construction. Trading ends one hour before expiry.

A new put withdraws exactly quantity × strike in native USDC from a single-sided position. A covered call withdraws the quantity in WBTC. Only the relevant principal goes to the reserve. The NFT stays in its owner's wallet and surplus remains collectible there. A transferred long consumes no new reserve. The buyer pays premium in USDC. A resting bid escrows the unfilled premium. Settlement uses the original [book accounting](EXCHANGE.md), including aggregate rounding and holder quotas.

| Candidate parameter | Hard ceiling used in the large replay | Smaller releases |
| --- | ---: | --- |
| Outstanding put reserves | 10,000 USDC | Immutable constructor value |
| Outstanding covered call reserves | 0.1 WBTC | Immutable constructor value |
| Unfilled bid premium in custody | 1,000 USDC | Immutable constructor value |
| Lots per order | 10 | Immutable constructor value |
| Submitted premium at the limit | 100 USDC per order | Fixed in the code |

These engineering ceilings are unapproved for live use. They apply to one book across all accounts and strikes. Put collateral and escrow are separate, so USDC obligations can reach their **sum**. The limits bound outstanding obligations, not cumulative turnover, the total value of approved NFTs, or unsolicited token transfers.

## Control paths

- [ArbitrumPilotBook](src/pilot/ArbitrumPilotBook.sol) constructs its own fixing and controls. The only deployment inputs are expiry, the stop authority and the smaller or equal limits. The concrete constructor checks Arbitrum One, the manager, factory and pool. The cap checks run before each new escrow or reserve transfer. A failed later fill reverts the whole transaction. An order edit cannot leave the old bid half-refunded.
- [PilotControls](src/pilot/PilotControls.sol) has no upgrade, withdrawal, restart, oracle override or parameter editor. A contract address can permanently stop intake. Cancellations and already funded claims remain available. A contract address check alone does not prove that the intended threshold of independent signers controls it. Rehearse the actual multisig stop before any funded release.
- [PilotLens](src/pilot/PilotLens.sol) gives maturity, trading cutoff, headroom by asset and spot availability. A closed reading with zero displayed spot is unavailable. Never use it to settle. For a resting bid, the LP and resale capacity fields are alternatives against the same remaining size. Do not add these fields or sum competing offers against the same room. Recheck at execution.
- The canonical fee tier is 500 (0.05%). The manager must show explicit approval for the particular NFT. A blanket operator approval alone is insufficient. The book repeats ownership, side, liquidity and exact balance checks during a fill. Trading remains non-custodial until the relevant principal is removed. No faucet, CCIP or testnet scenario maker is part of this candidate.

## Price and downtime policy

The [pinned dependencies](src/pilot/ArbitrumOne.sol) are the canonical [Uniswap v3 contracts](https://developers.uniswap.org/docs/protocols/v3/deployments/v3-arbitrum-deployments), [native Circle USDC](https://developers.circle.com/stablecoins/usdc-contract-addresses), [WBTC](https://arbiscan.io/token/0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f), the [Arbitrum feed directory](https://reference-data-directory.vercel.app/feeds-ethereum-mainnet-arbitrum-1.json) and the [sequencer status proxy](https://docs.chain.link/data-feeds/l2-sequencer-feeds). Reconfirm support, proxy phases and update practices before proposing a term.

The economic convention is one WBTC per BTC and one USDC per USD. It is an assumption. BTC/USD alone fixes both wings. WBTC/BTC and USDC/USD can block new trades outside a ±1% band. They cannot change the payout on an existing option. Holders bear basis, bridge, issuer, freeze and depeg risk through expiry.

Intake requires an initialized, up sequencer past a one-hour grace period. BTC/USD, USDC/USD and WBTC/BTC must post after recovery, respectively within one hour, ten minutes and 26 hours of the execution block. Stale or malformed reports and unexpected phases close intake. The relatively slow wrapper feed can keep intake disabled well after recovery. These intervals are pilot policy choices.

[Fixing](src/pilot/PilotFixing.sol) checks two positive [historical reports](https://docs.chain.link/data-feeds/historical-data) in the opening phase. Their update times must satisfy `previous < expiry <= selected` with at most one hour on each side. Divide the selected 8-decimal answer by 100, rounding down. The first recording waits an hour after that report. It requires the current sequencer to be up and past grace and also checks historical uptime through the report. A later outage can delay recording but cannot replace the price at expiry. A first successful recording fixes all strikes and sides. Cached settlement and individual payments do not depend on further oracle calls.

**Unresolved liveness risk.** Missing observations, disputed history, a feed phase change before first recording, or a sequencer interruption around expiry can prevent settlement indefinitely. No one may substitute a current quote, a zero or a discretionary price. A confirmation delay cannot prove that every L1 message has reached L2. Before accepting funds, evaluate the outage and dispute policy with an independent reviewer and disclose any resulting hold to both sides. Any alternative rule must be agreed and encoded before opening the term.

## Reproduce

Use Solidity 0.8.28 and Foundry 1.7.1 under `contracts/`. The upstream loader verifies pinned archive digests. The archive endpoint needs state for both historical heights. Supply it through the environment, without committing credentials. No deployment key is needed.

```sh
python3 -B integration/uniswap.py
python3 -B script/pilot_check.py
# With ARB_ARCHIVE_RPC set to an HTTPS archive endpoint
python3 -B script/pilot_check.py --fork --deep
```

The local run covers formatting, the original and candidate ABIs, the exchange and oracle suites, size including constructor arguments, the four upstream integrations and the offline report tests. The deep profile runs 20,000 cases per fuzz property and 1,024 sequences of 128 operations per invariant. The fork profile additionally validates both headers before and after running the fork cases. A missing case, changed header, skipped test, failed receipt or unbalanced payout fails the run. Reports under `.local/` carry the Git revision, dirty state, build template digests and test counts. A creation template digest is not a deployed runtime hash. Use a clean, exact revision for review.

| Snapshot | Height | Hash |
| --- | ---: | --- |
| Opening | 536759517 | `0x55598e333c4b3fd122137c5b0a8ed24944a1dc7aa1aa792c9a9d8eb469a21006` |
| After expiry | 537059517 | `0x26aabcd1ad2e2b6ce6eba82b964f5af6bf2178bf1465a138b2bc46a457a3f459` |

[The replay](fork/PilotLifecycle.t.sol) wraps synthetic ETH and buys the two assets on the historical Uniswap router. It mints new single-sided NFTs at ranges based on the actual pool tick, takes partial fills, revokes NFT approvals, checks collectible surplus, stops intake and refunds an open bid. The local venue and token balances persist across the fork roll. Historical price feeds come from the new height. No test impersonates a funded holder or signs a transaction. This tests a synthetic book against historical contracts, not acceptance by the live sequencer.

For expiry 2026-12-26 08:00 UTC the adjacent BTC reports were at 07:59:09 and 08:01:39. The expected round is `36893488147419248164`, fixing 49,177.970000. Each example uses two lots. Each buyer pays 4 USDC up front, excluded from this reserve ledger.

| Wing | Principal | Buyer receives | Writer receives | Outstanding |
| --- | ---: | ---: | ---: | ---: |
| 50,000 put | 100 USDC | 1.644060 USDC | 98.355940 USDC | 0 |
| 48,000 call | 0.002 WBTC | 0.00004791 WBTC | 0.00195209 WBTC | 0 |

## Decisions and repeatable checks

The working method adapts the experiment and memory approach of [Google Research Harness²](https://github.com/google-research/harness2). Record each observed failure, the narrow change and the check that must keep passing. No third-party agent receives keys or release authority.

| Observed behavior | Kept change | Repeatable evidence |
| --- | --- | --- |
| An Arbitrum Sepolia wallet rejected approval before execution when the fee cap lagged the block | Refresh EIP-1559 fees per signature and require manual retry | Private wallet tests and browser fee rejection on both public testnets |
| The current sequencer could be healthy after a historical interruption | Verify the historical interval and the current recovery grace | `testRecoveredNowButDownAtExpiryMustFail` and `testSubsequentOutageDoesNotRewriteMaturity` |
| A listed quantity can exceed remaining reserve room | Return alternative sources separately and recheck each fill | `testCapacityDistinguishesIssuanceFromTransfer` and the multi-fill rollback case |
| A header read can succeed while the RPC has pruned contract state | Require actual swaps, issuance and claims | Three archive tests and receipt checks in `pilot_check.py` |
| A shared test import pulled file-dependent cases into the archive profile | Separate the shared manager interface and check test discovery | The local suite checks both profile inventories |

A passing run is evidence for review. A funded release still needs the final economic terms, a verified stop authority, independent contract and oracle review, an agreed response to lost fixing data, working keeper and refund procedures, and an explicit deployment decision. Record exact implementation pins, public addresses and verified release hashes separately. Never repoint either testnet or migrate its user assets.
