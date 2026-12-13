# Midnight Foundry deploy

The iOS route is `/functions/v1/ez-midnight-foundry-spin`. Deploy the SQL migration first and the Edge Function second. Neither changes Penguin Parade's table, RPCs, or Edge Function. Both games still use the same EZ Coins wallet; Foundry has its own bonus, meter and ledger feature (`brainrot_midnight_foundry_slots`).

## Dashboard + CLI

1. From the intended Supabase project's SQL Editor (staging first), run the complete `migrations/20261202000000_midnight_foundry.sql` once. It expects the existing `subscriptions`, `coin_transactions`, and `ez_usage_log` tables. If your Supabase project tracks migrations in another repository, add this migration to that repository and use its normal release process instead of applying it twice.
2. From this checkout, run `supabase link` and select the same project. If the CLI needs an initialized project, run `supabase init` first. Then deploy:

   ```sh
   supabase functions deploy ez-midnight-foundry-spin --no-verify-jwt
   ```

   The flag disables only the gateway's JWT check. The function itself calls Supabase Auth `getUser` on every request and rejects missing or invalid tokens. It uses the hosted project's standard `SUPABASE_URL`, `SUPABASE_ANON_KEY`, and `SUPABASE_SERVICE_ROLE_KEY`, which must remain server-side. Do not add the service role key to the app. No forced-bonus route is included.
3. Smoke-test on staging before releasing the iOS branch: signed-out requests get 401; signed-in `status` returns zeroed state for a fresh account; a valid spin returns 5 columns of 3 symbols; the wallet change equals `-wager + payout + meter_payout`; an unfunded paid spin returns 402. Verify clients cannot execute the settlement RPC directly as `anon` or `authenticated`. With staging bonus fixtures, test a pending core pick, a repeated pick (409), a locked free-spin wager, the final free spin, and a Forge Meter rollover. Confirm none of those touches Penguin Parade bonus state.

The current iOS client doesn't use idempotency keys. A network timeout does not prove the spin failed to settle; refresh state and check the ledger before attempting another paid spin. Foundry uses the shared C paytable and base reel weights; VIP access gates the same higher bets as Penguin Parade's exported settlement RPC and does not adjust Foundry reel weights. Existing leaderboards with an explicit feature allowlist may need a separate server-side update to include Foundry.
