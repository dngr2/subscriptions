# Deploying SubscriptionManager

`script/Deploy.s.sol` deploys the single `SubscriptionManager` contract. Its
constructor is `(address initialFeeRecipient, uint256 initialFeeBps)` and it runs
`Ownable(msg.sender)`, so **the broadcasting deployer key becomes the contract owner**.

## Environment variables

| Var             | Required | Meaning |
| --------------- | -------- | ------- |
| `FEE_RECIPIENT` | yes      | Address that receives the protocol fee portion of each charge. Must be non-zero (enforced on-chain). |
| `FEE_BPS`       | yes      | Initial protocol fee in basis points. Must be `<= 500` (`MAX_FEE_BPS`, i.e. 5%). |
| `OWNER`         | no       | If set and different from the deployer, ownership is transferred to this address after deployment. Omit to leave the deployer as owner. |
| `RPC_URL`       | yes      | RPC endpoint for the target network. |

Example `.env` (never commit it — `.env` is git-ignored):

```sh
export RPC_URL="https://sepolia.infura.io/v3/<key>"
export FEE_RECIPIENT="0xYourFeeRecipient"
export FEE_BPS=100          # 1%
export OWNER="0xYourOwner"  # optional
```

## Use a dedicated deployer key

Do **not** reuse a personal or high-value key. Create a fresh key that only holds
enough native gas for the deployment. The command below reads the key from an
interactive prompt so it never lands in your shell history or the repo:

```sh
forge script script/Deploy.s.sol:Deploy \
  --rpc-url "$RPC_URL" \
  --interactive \
  --broadcast
```

Alternatives to `--interactive`: `--ledger` (hardware wallet) or
`--account <name>` (a `cast wallet` encrypted keystore). Avoid
`--private-key`/`PRIVATE_KEY` in plaintext.

## Testnet first

Deploy to a testnet (e.g. Sepolia) and exercise the full flow before touching
mainnet. Dry-run first by omitting `--broadcast`:

```sh
# simulation only, no broadcast
forge script script/Deploy.s.sol:Deploy --rpc-url "$RPC_URL"
```

The script logs the deployed address, owner, `feeRecipient`, and `feeBps`.

## After deployment

The contract ships empty — deployment only wires up the fee config. To make it
useful:

1. A merchant calls `createPlan(merchant, token, amount, period)` to register a
   plan and receives a `planId`.
2. A subscriber approves the SubscriptionManager address on the plan's ERC20
   (`token.approve(manager, ...)`), then calls `subscribe(planId)` (or
   `subscribeWithOptions(planId, maxTotal, delayFirstCharge)` for a spending cap
   / free trial) to receive a `subId`.
3. Anyone (a keeper, the merchant, a bot) calls `charge(subId)` once a charge is
   due; `chargeBatch(subIds)` charges several at once. Charges are permissionless
   and funds move only subscriber -> merchant + `feeRecipient`.

## Verification

Add Etherscan verification to the deploy command if you have an API key:

```sh
forge script script/Deploy.s.sol:Deploy \
  --rpc-url "$RPC_URL" \
  --interactive \
  --broadcast \
  --verify \
  --etherscan-api-key "$ETHERSCAN_API_KEY"
```

If verification is skipped or fails, you can verify later with
`forge verify-contract`. Verification only publishes source — it does not attest
to correctness.

## Security note

This code is **unaudited**. It has tests (including invariants) but has not had a
third-party security review. Deploy at your own risk, start on a testnet, use a
dedicated deployer key, and consider an audit before holding meaningful value.
