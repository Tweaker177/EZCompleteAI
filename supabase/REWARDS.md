# EZ Rewards deploy

The iOS route is `/functions/v1/ez-rewards` (actions `status`, `sync`, `claim`). The Edge Function lives in the `ezcompleteai-functions` repo (Tweaker177/ezcompleteai-functions, PR #4), where merging to `main` deploys it. Apply the SQL migration first and merge that PR second. Nothing here changes an existing game's table, RPC or Edge Function.

## How it works

- Each game already writes its stakes (debits) and payouts (credits) to `coin_transactions`. `ez_rewards(... 'sync')` reads the new rows for the signed-in player, ignores anything that is not in `ez_reward_game_features`, and for every stake rolls a drop. Credits count as wins.
- The drop chance is the same at every stake (`drop_chance` in the campaign config). The stake only scales the quantity: `stake / coins_per_item * item.qty_scale`, with the fractional part rounded up at random. At `coins_per_item = 10` a 10-coin stake drops 1 Snowflake and a 100-coin stake drops 10.
- Free spins have no stake debit, so they do not drop items.
- Everyday features count toward tasks too (chat, voice clone, text to speech, sound effects, music, images, dubbing, transcription), read from the same ledger through `ez_reward_activity_features`. They never drop items. A refund credit on one of these features takes that use back, so a failed generation does not complete a task. These tasks update when the app syncs: after the next game round, when the app returns to the foreground, or when the Rewards screen opens.
- Randomness comes from the Edge Function (`crypto.getRandomValues`), never from the app. The app can only ask for a sync, so replaying one is harmless: already counted ledger rows are skipped by their `coin_transactions.id`, kept in `ez_reward_state.recent_keys`.
- Task coin rewards are paid through `subscriptions.coins_balance` and a `coin_transactions` credit with feature `ez_rewards`.
- Boosts: `double` (2x item quantity), `lucky` (2x drop chance), `rare` (rare items weighted 3x). They apply to rounds counted while they are active, and they stack in time when claimed again.
- Like power packs: a task can grant `packs: {giving, receiving}`. These insert rows into the same `like_packs` table the lounge's Buy and Gift buttons use, lasting 24 hours (`pack_hours` in the campaign config overrides that). 'Giving' strengthens the likes the player gives and 'receiving' the likes they receive, so the existing profile counts and like weight pick them up with no changes. Likes themselves are never granted directly, so the Most Liked and Top Givers boards stay earned.

## Deploy

1. Run the complete `migrations/20261209000000_rewards.sql` once on staging first (SQL Editor, or your usual migration process). It expects `subscriptions`, `coin_transactions`, `like_packs` and `auth.users`, and it needs `coin_transactions.id`, `.created_at`, `.direction`, `.amount` and `.feature`.
2. Merge the `ezcompleteai-functions` PR that adds `supabase/functions/ez-rewards` and its `[functions.ez-rewards] verify_jwt = false` block. The workflow deploys it. The gateway JWT check is off, as for the other game functions, because the function calls Supabase Auth `getUser` itself on every request.
3. Start the event: `update public.ez_reward_campaigns set enabled = true where id = 'winter-2026';`. The campaign ships disabled; until it is enabled every action returns `{"campaign": null}` and the Rewards screen says no event is running.

## New campaign

Insert a row into `ez_reward_campaigns` with its own `id`, dates and `config` (see the `winter-2026` seed). Item art is an SF Symbol name plus a hex color. Task `stat` values: `rounds`, `rounds:<game>`, `wagered`, `winnings`, `wins:<game>`, `drops`, `item:<item id>`, `minItem`, `gamesPlayed`, `uses:<activity>` (`chat`, `tts`, `sfx`, `voice_clone`, `music`, `image`, `dubbing`, `transcribe`), `activitiesUsed`, and `min:<stat>,<stat>` for a goal that needs several stats (for example `min:uses:tts,uses:sfx`). Add a feature to `ez_reward_activity_features` to make a new activity. Games are `slots`, `blackjack` and `roulette`. Rewards: `coins`, `packs` (`giving`, `receiving`) and `boost` (`double`, `lucky`, `rare`, in seconds). Only one enabled campaign is active at a time (the one that started most recently).

## Smoke test on staging

- Signed-out requests get 401; a fresh account's `status` returns zeroed tasks and no items.
- Play a few paid rounds, call `sync`, and confirm `new_drops` appears and the stats add up to the ledger rows. Call `sync` again immediately and confirm nothing is counted twice.
- Compare a 10-coin stake with a 100-coin stake over many rounds: the drop rate should match `drop_chance` for both while the quantity per drop is about 10x larger for the 100-coin stake.
- Claim a finished task and check the wallet change matches the ledger credit; a repeated claim returns 409 and an unfinished task returns 409.
- Confirm `anon` and `authenticated` cannot execute `ez_rewards` directly.

## Task tiers and per-game tasks

Migration `20261210000000_rewards_tiers.sql` adds:

- **Tiers.** A task may carry `"tier": 2` (default 1). Tier N+1 appears once every tier N task is claimed, and it counts progress from the moment it unlocked, so earlier play never completes it by surprise. A task with `"gates": false` (the long "complete the set" grind) does not hold the next tier back. The reply carries `tier` and `locked_count`.
- **Per-slot stats.** `ez_reward_game_features.slot` names a machine (`penguin`, `nitro`). Paid spins add `spins:<slot>`. A ledger credit whose note contains `meter:` (the Penguin Parade egg meter, which is the Egg-sposion, and the Nitro Rally nitro meter) adds `bonus:<slot>`. A Nitro Rally spin whose note says `Nitro this round: 3` or more adds `scatter3:nitro`.
- **Recounted stats.** `likesGiven` (rows in `profile_likes` the player gave) and `straightWins` (paid straight-up bets in `rl_bets`) are recounted on every sync, so replays cannot double count.

Free spins have no ledger debit, so only paid spins count.

## Known limits

- The "text-to-speech sample with sound effects" task completes once the player has used both text to speech and sound effects during the campaign. The ledger cannot tell whether they were combined in one sample.

- A blackjack double or split that writes its own debit row counts as another round.
- Rounds only count once the app (or anything else) calls `sync`; the iOS client does that after each game and when the rewards screen opens.
