# SubscriptionManager

On-chain recurring billing in a single Solidity contract — the pull-payment
rails for SaaS-style subscriptions paid in ERC20. Merchants create plans;
subscribers approve once (card-on-file); anyone can trigger a due charge.

## Why this design

The hard problem with on-chain recurring payments is that a subscription is a
standing permission to pull funds. Once a subscriber has approved the contract,
what stops it — or whoever calls it — from taking too much? This contract's
answer is structural, not trust-based:

- **Over-charge-proof.** Each `charge` advances `nextChargeTime` by **exactly
  one `period`** — it never "catches up to now". So at most one `amount` is
  collected per elapsed period, no matter how many periods have passed or who
  calls. A subscription left dormant for three periods bills exactly three
  times (one `charge` each); a fourth call reverts as not-yet-due. Never early,
  never more than owed. This is asserted directly in the unit tests and held as
  a stateful invariant.

- **Non-custodial.** The contract never holds funds. `subscribe` moves nothing;
  it records a subscription against the subscriber's ERC20 allowance. Every
  charge is a direct `transferFrom(subscriber -> merchant + feeRecipient)`.
  There is no contract balance to drain and no admin path that can move user
  funds outside a due charge.

- **Permissionless keeper charge.** `charge(subId)` is callable by anyone once
  the subscription is due — a keeper, a bot, the merchant, a stranger. The
  caller receives nothing and cannot redirect funds; money only ever flows from
  the subscriber to the merchant and fee recipient. No privileged billing cron
  to run or trust.

- **Optional lifetime spending cap.** A subscriber can bind a subscription to a
  `maxTotal` — a hard ceiling on the cumulative amount ever pulled, enforced by
  the contract independently of the ERC20 allowance. It holds even under an
  unlimited `approve`: once the cap is reached, further charges revert. This is
  the protection an `approve(max)` alone cannot give.

- **Fee-on-transfer-safe.** Because charges are direct pass-through transfers
  and the contract keeps no internal token balance to reconcile, fee-on-transfer
  tokens can't corrupt accounting or strand funds. Covered by a fee-on-transfer
  token test.

## Features

- **Plans.** `createPlan(merchant, token, amount, period)` returns a `planId`;
  `amount` of `token` is pulled every `period` seconds. `deactivatePlan(planId)`
  (merchant only) blocks *new* subscriptions; existing ones keep running until
  canceled.
- **Subscribe.** `subscribe(planId)` — first charge is due immediately (set an
  allowance at or before subscribe). `cancel(subId)` by subscriber or merchant
  stops all further charges.
- **Charge.** `charge(subId)` pulls `amount` if due, splits off a bounded
  protocol fee, and advances one period. Insufficient allowance or balance
  reverts the whole call with no state change, so it can be retried after a
  top-up.
- **Bounded protocol fee.** Each charge routes `feeBps` (≤ `MAX_FEE_BPS` = 500,
  i.e. ≤ 5%) to `feeRecipient`, remainder to the merchant. Owner can update
  `feeBps` (bounded) and `feeRecipient`; neither can touch subscriber funds.

### v2 additions (opt-in, backward-compatible)

- **Lifetime spending cap** — `subscribeWithOptions(planId, maxTotal, ...)`.
  `remainingBudget(subId)` reports what's left; charges past the cap revert
  with `SpendingCapExceeded`.
- **Free trial / delayed first charge** — `subscribeWithOptions(planId, _, true)`
  defers the first charge by one `period` instead of billing on signup.
- **`chargeBatch(subIds[])`** — permissionless batch; each id settles through
  the same guarded `charge` path, and any individual failure (not due, canceled,
  cap reached, underfunded) is skipped without reverting the batch. Returns the
  count charged.
- **Views** — `isChargeable`, `dueAmount`, `nextCharge`, `remainingBudget`,
  `previewCharge`, `getPlan`, `getSubscription`. Plain `subscribe(planId)` is
  unchanged (uncapped, first-charge-now).

## Security & testing

Built and tested with [Foundry](https://book.getfoundry.sh/) (solc 0.8.26,
via-ir, cancun). `charge` uses checks-effects-interactions with a
`nonReentrant` guard and `SafeERC20`.

```bash
forge test
```

**39 tests pass — 36 functional plus 3 stateful invariants.** The functional
tests cover the fee split, the exact one-period advance, the over-charge bound
(3 due → 3 succeed, 4th reverts), dormant-sub catch-up billing exactly per
elapsed period, clean revert-and-retry on insufficient allowance/balance,
cancel by subscriber and by merchant, plan deactivation gating, a
fee-on-transfer token, permissionless charging by a random third party, the
spending cap (including that a failed charge consumes no budget), the free
trial, and batch behavior.

The invariant suite drives subscribe/charge/cancel/warp across multiple
subscriptions — including capped and trial subs — under a fuzzing handler and
asserts:

- **`invariant_conservation`** — every token pulled from subscribers is received
  by merchant + feeRecipient; nothing is left in the contract, and the total
  equals `charges × amount`.
- **`invariant_perSubMonotonicAndExact`** — `nextChargeTime` advances by exactly
  one `period` per charge, strictly increasing, never charged before due.
- **`invariant_capNeverBreached`** — a capped subscription's cumulative spend
  never exceeds its `maxTotal`, and `remainingBudget` stays consistent with it.

Gas (`forge test --gas-report`, this machine): a warm `charge` is ~31k gas
median (min ~29k; cold-slot and cap paths run higher). Not audited — see the
note below.

## Usage

```solidity
// Merchant: publish a plan — 10 USDC every 30 days.
uint256 planId = mgr.createPlan(merchant, USDC, 10e6, 30 days);

// Subscriber: approve the pull, then subscribe (first charge is due now).
IERC20(USDC).approve(address(mgr), type(uint256).max);
uint256 subId = mgr.subscribe(planId);

// ...or subscribe with a lifetime cap and a one-period free trial:
uint256 subId2 = mgr.subscribeWithOptions(planId, 120e6, true);

// Anyone (keeper/bot/merchant) charges a due subscription.
if (mgr.isChargeable(subId)) {
    mgr.charge(subId);
}

// Batch many at once; undue/underfunded ids are skipped, not reverted.
uint256 charged = mgr.chargeBatch(subIds);

// Subscriber or merchant can stop it at any time.
mgr.cancel(subId);
```

## License

MIT. See [LICENSE](LICENSE).

## Note

This is unaudited, independently developed software. The invariants above are
enforced by the included test suite, not by a third-party audit. Review it
yourself before putting funds at risk.
