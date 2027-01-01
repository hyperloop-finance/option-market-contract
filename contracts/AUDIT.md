# Hyperloop Option Market · audit brief

**Decision requested from the reviewer** — assess the one-term Arbitrum One candidate with WBTC and native USDC. The current decision is **hold all funded deployments**. A fork exercise deliberately reproduces an unresolved first-recording failure. No live limits, stop authority, expiry, custody plan or production rollout have been approved. This is internal engineering evidence. Independent review remains open.

## Start with the two entry points

The compiler reports 20 Solidity inputs and 1,659 physical lines across the two entry points. The exact path, line count, compiler digest and file SHA-256 for each input are in the generated `manifest.json`. Some interfaces are only transitively imported. Source counts include comments and blank lines.

| Contract or group | Responsibility and review boundary |
| --- | --- |
| [ArbitrumPilotBook](src/pilot/ArbitrumPilotBook.sol) and [ArbitrumOne](src/pilot/ArbitrumOne.sol) | Concrete construction, canonical dependencies, token-specific approvals and cap hooks. Review the inherited trading methods in [OptionBook](src/exchange/OptionBook.sol) with these overrides active. |
| [PilotControls](src/pilot/PilotControls.sol) | Immutable expiry, strikes and caps. Any code-bearing address can be chosen at construction as the one-way stop authority. This check cannot establish signers, threshold, modules or control of a multisig. |
| [BoundFixing and PilotFixing](src/pilot/PilotFixing.sol) and [TermSettlement](src/settlement/TermSettlement.sol) | Admission, chain status, phase and time checks, one observation per expiry, sharing across strikes and call/put reserves. The market has no override price. |
| [V3Source](src/exchange/V3Source.sol), [ExactTransfer](src/libraries/ExactTransfer.sol) | Current owner, fee tier, pool, range and principal checks. Each fill moves an exact amount from the writer's NFT directly to the reserve. Principal above the required amount remains collectible through the manager. |
| [ClearingHouse](src/exchange/ClearingHouse.sol), [OptionReserve](src/exchange/OptionReserve.sol) | Factory, per-series balances, aggregate liabilities, holder accounting, rights transfer and pull payments. Only the book calls the clearing house. Only the clearing house can change a reserve. |
| [BookTypes](src/exchange/BookTypes.sol), [OptionMath](src/exchange/OptionMath.sol) | Order terms, key derivation, USDC ticks, lot conversions, aggregate rounding and cumulative allocation. |
| [PilotLens](src/pilot/PilotLens.sol) and [OptionLens](src/exchange/OptionLens.sol) | Read-only projections. Capacity is a point-in-time upper bound. Two fills may compete for the same remaining global room. An unavailable spot reported as zero cannot be used for settlement. |

The six remaining inputs are interfaces. The original [TLO paper](../whitepaper/Hyperloop%20-%20Term%20Liquidity%20Options%20-%20Research%20v1.pdf) describes the put. The WBTC-backed call is an additional economic rule. Compare [the exchange](EXCHANGE.md) and [the pilot](PILOT.md) before assessing it. The testnet adapters, faucet, CCIP relay, scenario maker and older market implementation are support code for other tests. No testnet deployment record describes this candidate. Private clients, order indexing and external systems require separate review.

## Cash flow and authority

1. **Entry.** The writer selects one NFT and explicitly approves the book for that token. A resting write leaves its principal at the manager. A bid transfers the unfilled premium into the book. A secondary offer reserves existing long lots. Approval is a separate wallet action and can outlive a cancelled order. An owner can revoke it at the manager.
2. **Fill.** A primary sale removes liquidity from the approved NFT and credits the exact principal to a reserve. A resale moves the long, leaving writer obligations and deposited collateral unchanged. The seller gets the buyer's USDC premium. Crossed resting orders use the earlier price with any price improvement returned to the buyer.
3. **Exit before settlement.** Cancellation refunds only the unfilled bid premium to its maker. An expired order can be cleared by any caller. Stopping intake does not accelerate order deadlines, release funded reserves, waive payment requirements or revoke an NFT approval.
4. **Expiry.** Anyone can request a valid first observation for a funded series. The clearing house records the price once per term. Every other series uses the cached observation. Anyone can trigger a holder payment, with the holder fixed as recipient. Keep the distinction between uncommitted order escrow and locked option principal throughout.
5. **Control.** The stop authority has no restart, asset withdrawal, cap adjustment or settlement override. A permanent stop cannot make a missing fixing payable. Test fixtures use a local test contract. A real stop account has neither been chosen nor rehearsed.

## Accounting properties to verify independently

Let `n` be lots, `K` the strike, `p` the premium and `S` the fixing. Cash prices are integer micro-USDC per whole BTC. One lot is 100,000 WBTC atoms. One WBTC has 100,000,000 atoms. Put and call amounts have different units.

| Property | Expected behavior | Existing evidence |
| --- | --- | --- |
| Premium and escrow | Filled premium equals `p × n / 1000`. The sum of outstanding bid liabilities equals `escrowed`. Actual cash covers that liability. Unsolicited transfers do not create rights. | `invariantAllIntakeAndEscrowBounded`, `testNoOutsideAssetControlAndDonationsExcluded` |
| Put pool | Reserve is `K × n / 1000` in USDC atoms. Buyer pool is `ceil(n × max(K − S, 0) / 1000)`. The writer pool is the balance. | `testPutPaperAndCoveredCallUseOneFixing`, `testFuzzPayoffRounding` |
| Covered call pool | Reserve is `100000 × n` in WBTC atoms. Buyer pool is zero for `S ≤ K`, otherwise `ceil(reserve × (S − K) / S)`. The writer pool is the balance. | `testCoveredCallInBTCAndOTMPut`, `testOpenFillBothWingsStopRefundFixAndRedeem` |
| Share rounding | Cumulative integer quotas allocate each pool entirely once. A change in claim order can shift one atom for a holder. No positive unpaid amount remains after every claim succeeds. | `testFuzzAllClaimOrdersConserve`, `invariantEscrowBackingSupplyAndHolderRights` |
| Global room | Put reserves, call reserves and bid escrow each remain within their own immutable caps. The total USDC obligation can reach the sum of the put and bid caps. Turnover, fees, unsolicited balances and approved NFT values are outside these caps. | `testBothAssetsCappedAcrossStrikesAndResaleStillWorks`, `testCapacityDistinguishesIssuanceFromTransfer` |
| Atomicity | A failed later leg cannot leave an earlier fill, liquidity withdrawal or payment committed. A failed replace preserves the original order. A prior independent approval transaction remains separate. | `testMultiFillRollsBackFirstTransferAndLiquidityIfSecondExceedsCap`, `testEscrowCapAndAtomicReplace` |
| Oracle and stop | Unavailable prices block intake. A pending proposal cannot invalidate a still-active eligible fixing. The stop cannot intercept a refund or an already fixed payment. | `testPendingUpgradeStopsEntryAndKeepsEscrowAndExistingClaimsAvailable`, `testUnhealthyOrClosedMarketsPermitRefundsAndFixedClaims` |

The [acceptance suite](test/pilot/PilotAcceptance.t.sol) fills both sides at every strike, uses all configured put and call capacity, halts intake, allocates all ten series against one observation and verifies both balances return to zero. It also covers no delivery from a mock token, a missing pool, mixed principal, incomplete collections and insufficient reserve balance. The balance-deficit tests use a test-only burn and mint to check that a reverted payment preserves the holder's rights. A production reserve has no such recovery facility.

## Principal release blockers

| Priority | Condition | Required decision or evidence |
| --- | --- | --- |
| Critical to liveness | Missing or inconsistent opening-phase BTC history, a sequencer phase switch or an interruption near expiry can block funds indefinitely. The [historical replay](fork/ProxyPhase.t.sol) compares the old 75 USDC hold with the new bound source under the same conditions. Review continued reporting after retirement. Code and mapping identity alone cannot prove activation times. | Independent review of a precommitted outage and dispute rule, its economics, and recovery drills. The current contract cannot substitute a spot quote, arbitrary decision or zero. Successful early recording reduces operational delay risk but cannot guarantee recovery. |
| High | BTC/USD fixes both wings under 1 WBTC = 1 BTC and 1 USDC = 1 USD assumptions. ±1% admission bands do not hedge a subsequent dislocation. Token upgrades, freezes, blacklist policy and bridge events can disrupt payments. | Validate accepted basis and issuer exposure, payout precision, handling of delayed transfers and disclosures. No revaluation is performed at exercise. |
| High | Reports depend on proxy behavior, historical availability, timestamp ordering, status relay and network recovery. A one-hour delay cannot prove finality or timely delivery. | Review the [Chainlink history model](https://docs.chain.link/data-feeds/historical-data), [sequencer conditions](https://docs.chain.link/data-feeds/l2-sequencer-feeds), phase pins, equal timestamps and unavailable reads. Evaluate independent settlement operators and failure reporting. |
| High | An authorized NFT may be worth more than its funded principal. Read capacity and available liquidity can change before inclusion. | Confirm owner, particular NFT approval, tick direction, min amounts, rounding, surplus recovery, order cancellation and wallet revocation with production clients. Verify independent claim paths when a batch cannot complete. |
| Operational | Immutable caps and one-way stop control remain unassigned. No real deployment artifacts or client routes exist. | Agree the final risk terms, verify authority and operational procedures and commission independent review before any funding decision. Never infer authorization from the sample caps or a green CI run. |

Track findings with a stable ID, affected revision, impacted asset, unmet property, severity, owner, proposed correction, regression case and independent retest status. Preserve failures and unresolved findings when creating a new review package.

## Reproduction

The exported archive has a list of file hashes and a fork report. Its regression source set is sufficient for the local Solidity tests. The full report additionally needs a clean checkout at the manifest revision, Python 3.10+, Foundry 1.7.1, solc 0.8.28, npm and an HTTPS Arbitrum One archive provider with state at all twelve pinned heights. Never supply a wallet, deployment key or funded account. A generic current RPC can return a block header while lacking historical state.

From the exact public checkout, run these commands under `contracts/`. Set `ARB_ARCHIVE_RPC` in the process environment for the archive command. The Uniswap loader verifies the two pinned release digests.

```sh
python3 -B integration/uniswap.py
python3 -B script/pilot_check.py --fork --deep
python3 -B script/review_bundle.py
```

Check all 95 local Solidity cases, four upstream integrations and eight fork cases, with no skips. The three invariant campaigns each execute 1,024 sequences of depth 128. This gives 393,216 handler calls across the pilot, exchange and legacy suites. It is not a count of live transactions. The deep profile requests 20,000 trials per fuzz property. The report binds creation templates, compiler settings and tested amounts to the reviewed inputs. No deployed runtime address is implied.

The bundle command instruments a separate copy using `forge coverage --offline --ir-minimum --exclude-tests --threads 1 --fuzz-seed 0x958514 --report lcov`. It counts the twelve compiler inputs with executable code in scope. Six interfaces, the type definitions and the constants-only library have no instrumented lines. The local suite excludes the upstream and fork profiles. Minimal IR optimization may shift source mappings. Treat `evidence/coverage.json` as a guide to further review. In particular, compare the uncovered hooks inherited from the base book with the actual pilot overrides, and review the manager and reserve balance checks even if a branch is marked covered.

**Read the unsuccessful case first.** In the April negative control, `recorded=false` and `remainingUSDCAtoms=75000000` must be preserved. In the earliest successful case the first accepted L2 block is 453044905. The split is 303233 and 74696767 USDC atoms, excluding premium. In the September case an unfilled bid returns to its original maker while the funded option uses the BTC/USD fixing. The December replay checks both reserve assets to zero. A green result confirms those observed outcomes, including the hold under the old rule. In the bound-source run, require `lateRecording` to show the identical split after the phase switch with zero remaining. Neither run simulates every possible dispute.
