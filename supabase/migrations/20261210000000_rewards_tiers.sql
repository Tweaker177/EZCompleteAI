-- EZ Rewards: task tiers and per-game tasks (Penguin Parade, Nitro Rally, roulette, leaderboard likes).
-- Apply after 20261209000000_rewards.sql. Safe to run twice.

alter table public.ez_reward_state add column if not exists tier_base jsonb not null default '{}'::jsonb;
alter table public.ez_reward_game_features add column if not exists slot text
  check (slot ~ '^[a-z0-9_]{2,30}$');
update public.ez_reward_game_features set slot = 'penguin' where feature = 'brainrot_penguin_parade_slots';
update public.ez_reward_game_features set slot = 'nitro' where feature = 'brainrot_nitro_rally_slots';

-- Task tiers. A task may carry "tier": N (default 1). Tier N+1 tasks appear once every
-- task of tiers up to N has been claimed, and they count progress from the moment they
-- unlocked (the stats snapshot in ez_reward_state.tier_base), so earlier play never
-- completes them by surprise. A task with "gates": false (a long grind such as "complete
-- the set") does not hold the next tier back.
create or replace function public.ez_reward_tier(p_task jsonb)
returns integer
language sql
immutable
set search_path = pg_catalog, pg_temp
as $$
  select greatest(1, coalesce((p_task->>'tier')::integer, 1))
$$;

create or replace function public.ez_reward_unlocked_tier(p_cfg jsonb, p_claimed text[])
returns integer
language plpgsql
stable
set search_path = pg_catalog, pg_temp
as $$
declare
  v_max integer;
  v_tier integer := 1;
begin
  select coalesce(max(public.ez_reward_tier(e.t)), 1) into v_max
  from jsonb_array_elements(coalesce(p_cfg->'tasks', '[]'::jsonb)) as e(t);
  while v_tier < v_max and not exists (
    select 1 from jsonb_array_elements(p_cfg->'tasks') as e(t)
    where public.ez_reward_tier(e.t) = v_tier and not ((e.t->>'id') = any (p_claimed))
      and coalesce((e.t->>'gates')::boolean, true)
  ) loop
    v_tier := v_tier + 1;
  end loop;
  return v_tier;
end;
$$;

create or replace function public.ez_reward_tier_bases(p_cfg jsonb, p_claimed text[], p_stats jsonb, p_bases jsonb)
returns jsonb
language plpgsql
stable
set search_path = pg_catalog, pg_temp
as $$
declare
  v_bases jsonb := coalesce(p_bases, '{}'::jsonb);
  v_unlocked integer := public.ez_reward_unlocked_tier(p_cfg, p_claimed);
  v_t integer;
begin
  for v_t in 2..v_unlocked loop
    if not jsonb_exists(v_bases, v_t::text) then
      v_bases := jsonb_set(v_bases, array[v_t::text], coalesce(p_stats, '{}'::jsonb));
    end if;
  end loop;
  return v_bases;
end;
$$;

create or replace function public.ez_reward_progress(p_state public.ez_reward_state, p_cfg jsonb, p_task jsonb)
returns numeric
language plpgsql
stable
set search_path = pg_catalog, pg_temp
as $$
declare
  v_tier integer := public.ez_reward_tier(p_task);
  v_base jsonb;
begin
  if v_tier <= 1 then
    return public.ez_reward_stat(p_state.stats, p_cfg, p_task->>'stat');
  end if;
  v_base := p_state.tier_base->(v_tier::text);
  if v_base is null then
    return 0;
  end if;
  return greatest(0, public.ez_reward_stat(p_state.stats, p_cfg, p_task->>'stat')
                   - public.ez_reward_stat(v_base, p_cfg, p_task->>'stat'));
end;
$$;

create or replace function public.ez_reward_view(
  p_camp public.ez_reward_campaigns,
  p_state public.ez_reward_state,
  p_balance integer
) returns jsonb
language plpgsql
stable
set search_path = pg_catalog, pg_temp
as $$
declare
  v_tasks jsonb;
  v_items jsonb;
  v_boosts jsonb;
  v_unlocked integer := public.ez_reward_unlocked_tier(p_camp.config, p_state.claimed);
  v_locked integer;
begin
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', x.t->>'id', 'title', x.t->>'title', 'target', (x.t->>'target')::numeric,
      'progress', least(x.p, (x.t->>'target')::numeric),
      'claimed', (x.t->>'id') = any(p_state.claimed),
      'ready', x.p >= (x.t->>'target')::numeric and not ((x.t->>'id') = any(p_state.claimed)),
      'reward', x.t->'reward', 'tier', public.ez_reward_tier(x.t)) order by x.n), '[]'::jsonb)
  into v_tasks
  from (
    select t, n, public.ez_reward_progress(p_state, p_camp.config, t) as p
    from jsonb_array_elements(p_camp.config->'tasks') with ordinality as a(t, n)
    where public.ez_reward_tier(t) <= v_unlocked
  ) x;

  select count(*) into v_locked
  from jsonb_array_elements(p_camp.config->'tasks') as e(t)
  where public.ez_reward_tier(e.t) > v_unlocked;

  select coalesce(jsonb_agg((e - 'weight' - 'qty_scale') ||
      jsonb_build_object('count', coalesce((p_state.stats->>('item:' || (e->>'id')))::numeric, 0))
      order by n), '[]'::jsonb)
  into v_items
  from jsonb_array_elements(p_camp.config->'items') with ordinality as a(e, n);

  select coalesce(jsonb_object_agg(b.k, b.v), '{}'::jsonb) into v_boosts
  from jsonb_each_text(p_state.boosts) as b(k, v)
  where b.v::timestamptz > now();

  return jsonb_build_object(
    'campaign', (p_camp.config - 'items' - 'tasks') ||
      jsonb_build_object('id', p_camp.id, 'name', p_camp.name, 'ends_at', p_camp.ends_at),
    'balance', p_balance,
    'items', v_items,
    'tasks', v_tasks,
    'tier', v_unlocked,
    'locked_count', v_locked,
    'boosts', v_boosts,
    'boost_catalog', jsonb_build_object(
      'double', jsonb_build_object('name', 'Double Drops', 'desc', '2x items on every drop'),
      'lucky',  jsonb_build_object('name', 'Lucky Charm', 'desc', 'Drops happen twice as often'),
      'rare',   jsonb_build_object('name', 'Rare Hunter', 'desc', 'Rare items drop 3x as often')),
    'rounds', coalesce((p_state.stats->>'rounds')::numeric, 0),
    'wagered', coalesce((p_state.stats->>'wagered')::numeric, 0)
  );
end;
$$;

-- The Edge Function is the only caller. It authenticates the player and supplies the
-- randomness (p_data.entropy: integers 0..999999, three consumed per stake). Never
-- grant this RPC to clients.
create or replace function public.ez_rewards(p_user_id uuid, p_action text, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, pg_temp
as $rewards$
declare
  c_feature constant text := 'ez_rewards';
  v_camp public.ez_reward_campaigns%rowtype;
  v_state public.ez_reward_state%rowtype;
  v_balance integer;
  v_cfg jsonb;
  v_ent jsonb;
  v_ent_len integer;
  v_limit integer;
  v_i integer := 0;
  v_drops jsonb := '[]'::jsonb;
  v_keys text[];
  v_cursor timestamptz;
  v_stats jsonb;
  r record;
  v_chance numeric;
  v_lucky boolean;
  v_double boolean;
  v_rare boolean;
  v_total numeric;
  v_pick numeric;
  v_item jsonb;
  v_found jsonb;
  v_w numeric;
  v_x numeric;
  v_qty integer;
  v_task jsonb;
  v_tid text;
  v_reward jsonb;
  v_coins integer;
  v_pack_n integer;
  v_pack_hours integer;
  f text;
  v_boosts jsonb;
  b record;
  v_ends timestamptz;
  v_bases jsonb;
  v_n integer;
begin
  if p_user_id is null or p_action is null or p_action not in ('status', 'sync', 'claim') then
    raise exception using errcode = 'P0400', message = 'Invalid rewards action';
  end if;

  select * into v_camp from public.ez_reward_campaigns
  where enabled and starts_at <= now() and ends_at > now()
  order by starts_at desc limit 1;
  if not found then
    return jsonb_build_object('campaign', null);
  end if;
  v_cfg := v_camp.config;

  -- A player's tracking starts the first time they open the campaign; earlier
  -- ledger history is never back-filled into items.
  insert into public.ez_reward_state (user_id, campaign_id, cursor_at)
  values (p_user_id, v_camp.id, now())
  on conflict (user_id, campaign_id) do nothing;

  -- Always lock the shared wallet before the rewards row, like the games do.
  if p_action = 'claim' then
    select s.coins_balance into v_balance from public.subscriptions s
    where s.user_id = p_user_id for update;
  else
    select s.coins_balance into v_balance from public.subscriptions s
    where s.user_id = p_user_id;
  end if;
  if v_balance is null then
    raise exception using errcode = 'P0403', message = 'Rewards account unavailable';
  end if;

  select * into strict v_state from public.ez_reward_state
  where user_id = p_user_id and campaign_id = v_camp.id for update;

  if p_action = 'status' then
    return public.ez_reward_view(v_camp, v_state, v_balance) || jsonb_build_object('new_drops', '[]'::jsonb);
  end if;

  if p_action = 'sync' then
    v_ent := p_data->'entropy';
    if v_ent is null or jsonb_typeof(v_ent) <> 'array' then
      raise exception using errcode = 'P0400', message = 'Missing randomness';
    end if;
    v_ent_len := jsonb_array_length(v_ent);
    v_limit := least(400, v_ent_len / 3);
    v_lucky := coalesce((v_state.boosts->>'lucky')::timestamptz > now(), false);
    v_double := coalesce((v_state.boosts->>'double')::timestamptz > now(), false);
    v_rare := coalesce((v_state.boosts->>'rare')::timestamptz > now(), false);
    v_chance := least(0.95, (v_cfg->>'drop_chance')::numeric * case when v_lucky then 2 else 1 end);
    v_stats := v_state.stats;
    v_keys := v_state.recent_keys;
    v_cursor := v_state.cursor_at;

    if v_limit > 0 then
      for r in
        select q.* from (
          select ct.created_at, ct.direction, ct.amount, g.game, g.slot, ct.description as descr, null::text as activity, ct.id::text as k
          from public.coin_transactions ct
          join public.ez_reward_game_features g on g.feature = ct.feature
          where ct.user_id = p_user_id
          union all
          select ct.created_at, ct.direction, ct.amount, null::text, null::text, ct.description, a.activity, ct.id::text
          from public.coin_transactions ct
          join public.ez_reward_activity_features a
            on ct.feature = a.feature or (a.is_prefix and left(ct.feature, length(a.feature)) = a.feature)
          where ct.user_id = p_user_id
        ) q
        where q.direction in ('debit', 'credit')
          and q.amount > 0
          and q.created_at >= greatest(v_state.cursor_at - interval '2 minutes', v_camp.starts_at)
          and q.created_at < v_camp.ends_at
          and not (q.k = any (v_state.recent_keys))
        order by q.created_at, q.k
        limit v_limit
      loop
        v_keys := v_keys || r.k;
        if r.created_at > v_cursor then v_cursor := r.created_at; end if;

        if r.activity is not null then
          -- A debit is one use. A credit on these features is a refund for a failed
          -- run, so it takes that use back (never below zero).
          if r.direction = 'debit' then
            v_stats := public.ez_reward_inc(v_stats, 'uses:' || r.activity, 1);
          else
            v_stats := jsonb_set(v_stats, array['uses:' || r.activity],
              to_jsonb(greatest(0, coalesce((v_stats->>('uses:' || r.activity))::numeric, 0) - 1)));
          end if;
          continue;
        end if;

        if r.direction = 'credit' then
          v_stats := public.ez_reward_inc(v_stats, 'wins:' || r.game, 1);
          v_stats := public.ez_reward_inc(v_stats, 'winnings', r.amount);
          -- A meter payout (Penguin Parade egg meter, Nitro Rally nitro meter).
          if r.slot is not null and r.descr like '%meter:%' then
            v_stats := public.ez_reward_inc(v_stats, 'bonus:' || r.slot, 1);
          end if;
          continue;
        end if;

        v_stats := public.ez_reward_inc(v_stats, 'rounds:' || r.game, 1);
        v_stats := public.ez_reward_inc(v_stats, 'rounds', 1);
        v_stats := public.ez_reward_inc(v_stats, 'wagered', r.amount);
        if r.slot is not null then
          v_stats := public.ez_reward_inc(v_stats, 'spins:' || r.slot, 1);
          -- Nitro Rally notes how many nitro scatters landed ("Nitro this round: 3").
          v_n := coalesce(substring(r.descr from 'Nitro this round: ([0-9]+)')::integer, 0);
          if v_n >= 3 then
            v_stats := public.ez_reward_inc(v_stats, 'scatter3:' || r.slot, 1);
          end if;
        end if;

        -- Same drop chance at every stake; the stake only scales the quantity.
        if ((v_ent->>(v_i * 3))::numeric / 1000000) < v_chance then
          v_total := 0;
          for v_item in select e from jsonb_array_elements(v_cfg->'items') as e loop
            v_w := (v_item->>'weight')::numeric;
            if v_rare and v_w <= 10 then v_w := v_w * 3; end if;
            v_total := v_total + v_w;
          end loop;
          v_pick := ((v_ent->>(v_i * 3 + 1))::numeric / 1000000) * v_total;
          v_found := null;
          for v_item in select e from jsonb_array_elements(v_cfg->'items') as e loop
            v_w := (v_item->>'weight')::numeric;
            if v_rare and v_w <= 10 then v_w := v_w * 3; end if;
            v_pick := v_pick - v_w;
            if v_pick < 0 then v_found := v_item; exit; end if;
          end loop;
          if v_found is null then v_found := v_cfg->'items'->0; end if;

          v_x := r.amount::numeric / (v_cfg->>'coins_per_item')::numeric * (v_found->>'qty_scale')::numeric;
          v_qty := greatest(1, floor(v_x)::integer +
            case when ((v_ent->>(v_i * 3 + 2))::numeric / 1000000) < (v_x - floor(v_x)) then 1 else 0 end);
          if v_double then v_qty := v_qty * 2; end if;
          v_qty := least(v_qty, 100000);

          v_stats := public.ez_reward_inc(v_stats, 'item:' || (v_found->>'id'), v_qty);
          v_stats := public.ez_reward_inc(v_stats, 'drops', 1);
          v_drops := v_drops || jsonb_build_object('item_id', v_found->>'id', 'qty', v_qty,
            'game', r.game, 'stake', r.amount, 'doubled', v_double);
        end if;
        v_i := v_i + 1;
      end loop;
    end if;

    -- Counts that live in other tables are recounted on every sync (absolute, so a
    -- replay cannot double count): likes the player gave and roulette straight-up wins.
    v_stats := jsonb_set(v_stats, '{likesGiven}', to_jsonb((
      select count(*) from public.profile_likes pl
      where pl.liker_id = p_user_id and pl.created_at >= v_camp.starts_at and pl.created_at < v_camp.ends_at)));
    v_stats := jsonb_set(v_stats, '{straightWins}', to_jsonb((
      select count(*) from public.rl_bets rb
      join public.rl_round_history h on h.table_id = rb.table_id and h.round_no = rb.round_no
      where rb.user_id = p_user_id and rb.bet_type = 'straight' and rb.payout > 0
        and h.created_at >= v_camp.starts_at and h.created_at < v_camp.ends_at)));
    v_bases := public.ez_reward_tier_bases(v_cfg, v_state.claimed, v_stats, v_state.tier_base);

    if cardinality(v_keys) > 400 then
      v_keys := v_keys[cardinality(v_keys) - 399 : cardinality(v_keys)];
    end if;
    update public.ez_reward_state
    set stats = v_stats, recent_keys = v_keys, cursor_at = v_cursor, tier_base = v_bases,
        revision = revision + 1, updated_at = now()
    where user_id = p_user_id and campaign_id = v_camp.id
    returning * into v_state;
    return public.ez_reward_view(v_camp, v_state, v_balance) || jsonb_build_object('new_drops', v_drops);
  end if;

  -- claim
  v_tid := p_data->>'task_id';
  select t into v_task from jsonb_array_elements(v_cfg->'tasks') as t where t->>'id' = v_tid;
  if v_task is null then
    raise exception using errcode = 'P0400', message = 'Unknown task';
  end if;
  if v_tid = any (v_state.claimed) then
    raise exception using errcode = 'P0409', message = 'Reward already claimed';
  end if;
  if public.ez_reward_tier(v_task) > public.ez_reward_unlocked_tier(v_cfg, v_state.claimed) then
    raise exception using errcode = 'P0409', message = 'Task not available yet';
  end if;
  if public.ez_reward_progress(v_state, v_cfg, v_task) < (v_task->>'target')::numeric then
    raise exception using errcode = 'P0409', message = 'Task not complete yet';
  end if;

  v_reward := coalesce(v_task->'reward', '{}'::jsonb);
  v_coins := coalesce((v_reward->>'coins')::integer, 0);
  v_boosts := v_state.boosts;
  if jsonb_typeof(v_reward->'boost') = 'object' then
    for b in select k, val from jsonb_each_text(v_reward->'boost') as x(k, val) loop
      if b.k in ('double', 'lucky', 'rare') then
        v_ends := greatest(now(), coalesce((v_boosts->>b.k)::timestamptz, now()))
          + make_interval(secs => b.val::integer);
        v_boosts := jsonb_set(v_boosts, array[b.k], to_jsonb(v_ends));
      end if;
    end loop;
  end if;

  if v_coins > 0 then
    v_balance := v_balance + v_coins;
    update public.subscriptions set coins_balance = v_balance where user_id = p_user_id;
    insert into public.coin_transactions (user_id, amount, direction, feature, description, balance_after, ip_address)
    values (p_user_id, v_coins, 'credit', c_feature,
      format('%s reward: %s', v_camp.name, v_task->>'title'), v_balance, null);
  end if;

  -- Like power packs, the same ones the lounge sells: 'giving' strengthens the
  -- likes this player gives, 'receiving' the likes they receive. Granted packs
  -- last pack_hours (default 24, like bought ones) and show up on the profile
  -- through the existing like_packs counts. No likes are ever granted directly,
  -- so the Most Liked and Top Givers boards stay earned.
  v_pack_hours := coalesce((v_cfg->>'pack_hours')::integer, 24);
  foreach f in array array['giving', 'receiving'] loop
    v_pack_n := least(greatest(coalesce((v_reward->'packs'->>f)::integer, 0), 0), 10);
    if v_pack_n > 0 then
      insert into public.like_packs (user_id, flavor, expires_at)
      select p_user_id, f, now() + make_interval(hours => v_pack_hours)
      from generate_series(1, v_pack_n);
    end if;
  end loop;

  v_bases := public.ez_reward_tier_bases(v_cfg, v_state.claimed || v_tid, v_state.stats, v_state.tier_base);
  update public.ez_reward_state
  set claimed = claimed || v_tid, boosts = v_boosts, tier_base = v_bases,
      revision = revision + 1, updated_at = now()
  where user_id = p_user_id and campaign_id = v_camp.id
  returning * into v_state;

  return public.ez_reward_view(v_camp, v_state, v_balance)
    || jsonb_build_object('new_drops', '[]'::jsonb, 'claimed_task', v_tid, 'granted', v_reward);
end;
$rewards$;

revoke all on function public.ez_rewards(uuid,text,jsonb) from public, anon, authenticated;
grant execute on function public.ez_rewards(uuid,text,jsonb) to service_role;
revoke all on function public.ez_reward_view(public.ez_reward_campaigns, public.ez_reward_state, integer) from public, anon, authenticated;
revoke all on function public.ez_reward_tier(jsonb) from public, anon, authenticated;
revoke all on function public.ez_reward_unlocked_tier(jsonb, text[]) from public, anon, authenticated;
revoke all on function public.ez_reward_tier_bases(jsonb, text[], jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.ez_reward_progress(public.ez_reward_state, jsonb, jsonb) from public, anon, authenticated;

-- Tier 2 tasks for the winter campaign (appended once).
update public.ez_reward_campaigns
set config = jsonb_set(config, '{tasks}', (config->'tasks') || $t$[
      {"id": "pg5", "tier": 2, "title": "Play Penguin Parade 5 spins", "stat": "spins:penguin", "target": 5,
       "reward": {"coins": 10}},
      {"id": "nr5", "tier": 2, "title": "Play Nitro Rally 5 spins", "stat": "spins:nitro", "target": 5,
       "reward": {"coins": 10}},
      {"id": "pgegg", "tier": 2, "title": "Set off an Egg-sposion in Penguin Parade", "stat": "bonus:penguin", "target": 1,
       "reward": {"coins": 30, "boost": {"double": 1800}}},
      {"id": "nr3", "tier": 2, "title": "Land 3 or more nitro scatters in Nitro Rally", "stat": "scatter3:nitro", "target": 1,
       "reward": {"coins": 30, "boost": {"rare": 3600}}},
      {"id": "rlnum", "tier": 2, "title": "Pick the winning number in roulette", "stat": "straightWins", "target": 1,
       "reward": {"coins": 50, "packs": {"giving": 1}}},
      {"id": "like1", "tier": 2, "title": "Give someone a like on the leaderboard", "stat": "likesGiven", "target": 1,
       "reward": {"coins": 10, "packs": {"receiving": 1}}}
]$t$::jsonb)
where id = 'winter-2026'
  and not exists (select 1 from jsonb_array_elements(config->'tasks') x where x->>'id' = 'pg5');

-- "Complete the set" is a long grind, so it no longer holds tier 2 back.
update public.ez_reward_campaigns
set config = jsonb_set(config, '{tasks}', (
  select jsonb_agg(case when t->>'id' = 'set10' then t || '{"gates": false}'::jsonb else t end order by n)
  from jsonb_array_elements(config->'tasks') with ordinality as a(t, n)))
where id = 'winter-2026';
