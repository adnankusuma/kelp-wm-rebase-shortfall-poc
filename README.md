# Kelp rsETH — post-unlock negative rebase freezes tail stETH withdrawers

Proof-of-concept for a withdrawal-completion freeze in Kelp DAO's
`LRTWithdrawalManager` (Ethereum mainnet). Fork test against live state,
block 26,575,248.

## Summary

`unlockQueue` fixes each unlocked request's payout (`expectedAssetAmount`)
and redeems exactly that sum of stETH from `LRTUnstakingVault` into the
WithdrawalManager. Completion later pays the fixed amount with
`safeTransfer`. stETH is rebasing: a negative rebase (Lido slashing loss)
between unlock and completion shrinks the WithdrawalManager balance below
the sum of fixed payouts. Head-of-queue completions succeed; tail
completions revert on insufficient balance. No in-protocol path tops the
balance up: `DepositPool` transfers go only to node delegators or the
vault, `unlockQueue` redeems exactly the newly unlocked sum, and
`sweepRemainingAssets` reverts while unlocked withdrawals exist. Only a
discretionary external transfer restores completions.

## Live state at fork block 26,575,248 (7 Dec 2026)

| Quantity | Value |
| --- | --- |
| WithdrawalManager stETH balance B | 795.643507969610282267 stETH |
| Sum of unlocked payouts P (281 requests, nonces 6458–7948, 275 users) | 770.406943132750814158 stETH |
| Surplus S = B − P | 25.236564836859468109 stETH |
| Freeze threshold f* = S/B | 3.1718% |
| rsETH price | 1.085971508510203797 |
| stETH share of protocol TVL | ≈43.0% |

The surplus is accumulated positive rebase that was never swept (the
documented surplus-to-treasury path needs zero unlocked requests). In
steady state the buffer is only the rebase accrued over the completion
lag, so f* sits far lower; the steady-state test below measures f* = 18 bps
after a fresh unlock batch.

## Tests

Negative rebase is simulated by transferring stETH out of every Kelp
holder (DepositPool, WithdrawalManager, UnstakingVault, node delegators,
converter, and the EigenLayer stETH strategy — strategy-held stETH
rebases too) to a dead address. This reproduces the balance effect of a
Lido negative rebase on Kelp's accounting; Lido's pooled total does not
enter Kelp's math.

Role-gated calls are pranked from the live role holders, verified with
`hasRole` reads on 7 Dec 2026 (operator `0xF2099c4783921f44Ac988B67e743DAeFd4A00efd`,
manager `0xCbcdd778AA25476F203814214dD3E9b9c46829A1`,
admin `0xb3696a817D01C8623E66D156B6798291fa10a46d`,
asset-transfer `0x4E24A7E8B276b8ed42124C9e09C811f3eDC98c62`).

- `test_census` — verifies all 281 unlocked payouts on-fork against the
  census in `data/unlocked.json`; B, P, S, f* as above.
- `test_control_smallSlash_allComplete` — f = 1% on today's state: all 281
  complete, 17.280129757163365459 stETH left in the WithdrawalManager.
- `test_shortfall_todayState_f5_pauseThenFreeze` — f = 5%: price falls
  1.085971508510203797 → 1.062679906359031998 (−2.145%), the downside
  breaker pauses the protocol. After admin recovery (unpause oracle,
  disable limit, update price, unpause), 277 completions succeed and the
  tail freezes: first revert at nonce 7944, 4 requests totaling
  43.724492818837523974 stETH remain against a 29.178882257216478139 stETH
  balance — shortfall 14.545610561621045835 stETH. `sweepRemainingAssets`
  reverts. An external top-up of the shortfall restores all completions.
- `test_shortfall_steadyState_f1_noPause` — fresh 10×500 rsETH unlock batch
  dilutes f* to 18 bps. f = 1% then freezes the tail with no pause at all:
  301 completions succeed, first revert at nonce 7969, one 542.985754255101898500
  stETH claim remains against 434.811147220511750093 stETH — shortfall
  108.174607034590148407 stETH. External top-up restores it.

All four tests pass. Evidence frames in `evidence/`.

## Run

```
forge test -vvv
```

Fork RPC: `https://ethereum-rpc.publicnode.com`, block 26,575,248
(pinned in the test). Census data in `data/`; `fetch_cast.py` and
`fetch_users.py` regenerate it (cast + Multicall3 for payouts,
Blockscout logs for nonce→user mapping).

## Suggested fixes

- Scale unlocked payouts pro-rata by `balance / sum(claims)` at completion
  when the balance is short, instead of reverting.
- Or top up from the UnstakingVault at completion time when the balance
  is short.
- Or denominate unlocked claims in stETH shares so a rebase moves claims
  and balance together.

## Disclosure note

The `initiateWithdrawal` NatSpec mentions an edge case where the withdrawn
asset gets slashed, but the code has no handling for it: payouts stay fixed
and completions revert. The ETH leg has the same shape through Aave
bad-debt shrinkage (`InsufficientLiquidityForWithdrawal`); the ETHx leg is
immune because ETHx does not rebase.
