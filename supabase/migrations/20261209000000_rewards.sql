begin;

-- EZ Rewards: collectible items, tasks and boosts layered on top of the existing games.
--
-- Nothing here changes a game's own Edge Function or RPC. Every stake and payout
-- the games settle already lands in public.coin_transactions, so this layer reads
-- that ledger on the server: each stake debit can drop items, each credit counts
-- as a win. Clients can only ask for a sync; they never report rounds, choose
-- randomness or credit themselves. Campaigns (items, tasks, art, dates) are rows,
-- so a new holiday event is an INSERT, not an app update.

create table public.ez_reward_campaigns (
  id text primary key check (id ~ '^[a-z0-9_-]{2,40}$'),
  name text not null,
  enabled boolean not null default false,
  starts_at timestamptz not null,
  ends_at timestamptz not null check (ends_at > starts_at),
  config jsonb not null check (
    jsonb_typeof(config->'items') = 'array' and jsonb_typeof(config->'tasks') = 'array'
    and jsonb_array_length(config->'items') > 0
    and (config->>'drop_chance') is not null and (config->>'coins_per_item') is not null
    and (config->>'drop_chance')::numeric between 0 and 1
    and (config->>'coins_per_item')::numeric > 0
  ),
  created_at timestamptz not null default now()
);

-- Which ledger features count as games, and what the rewards layer calls them.
create table public.ez_reward_game_features (
  feature text primary key,
  game text not null check (game ~ '^[a-z0-9_]{2,30}$')
);

-- Everyday app features whose ledger rows can complete tasks (chat, voice clone,
-- text to speech...). They only count toward tasks, never toward item drops.
-- A prefix row ('image_') matches every feature that starts with it.
create table public.ez_reward_activity_features (
  feature text primary key,
  activity text not null check (activity ~ '^[a-z0-9_]{2,30}$'),
  is_prefix boolean not null default false
);

create table public.ez_reward_state (
  user_id uuid not null references auth.users(id) on delete cascade,
  campaign_id text not null references public.ez_reward_campaigns(id) on delete cascade,
  stats jsonb not null default '{}'::jsonb,
  claimed text[] not null default '{}',
  boosts jsonb not null default '{}'::jsonb,
  cursor_at timestamptz not null,
  recent_keys text[] not null default '{}',
  revision bigint not null default 0,
  updated_at timestamptz not null default now(),
  primary key (user_id, campaign_id)
);

alter table public.ez_reward_campaigns enable row level security;
alter table public.ez_reward_game_features enable row level security;
alter table public.ez_reward_activity_features enable row level security;
alter table public.ez_reward_state enable row level security;
revoke all on table public.ez_reward_campaigns from public, anon, authenticated, service_role;
revoke all on table public.ez_reward_game_features from public, anon, authenticated, service_role;
revoke all on table public.ez_reward_activity_features from public, anon, authenticated, service_role;
revoke all on table public.ez_reward_state from public, anon, authenticated, service_role;

insert into public.ez_reward_game_features (feature, game) values
  ('brainrot_slots', 'slots'),
  ('brainrot_penny_slots', 'slots'),
  ('brainrot_plunder_slots', 'slots'),
  ('brainrot_golden_mandarin_slots', 'slots'),
  ('brainrot_phoenix_pavilion_slots', 'slots'),
  ('brainrot_penguin_parade_slots', 'slots'),
  ('brainrot_nitro_rally_slots', 'slots'),
  ('brainrot_starlight_odyssey_slots', 'slots'),
  ('brainrot_midnight_foundry_slots', 'slots'),
  ('brainrot_custom_game', 'slots'),
  ('brainrot_blackjack', 'blackjack'),
  ('brainrot_roulette', 'roulette');

insert into public.ez_reward_activity_features (feature, activity, is_prefix) values
  ('chat_mini', 'chat', false),
  ('chat_standard', 'chat', false),
  ('chat_ultra', 'chat', false),
  ('voice_clone', 'voice_clone', false),
  ('tts', 'tts', false),
  ('sound_generation', 'sfx', false),
  ('music', 'music', false),
  ('image_', 'image', true),
  ('elevenlabs_dubbing_v1', 'dubbing', false),
  ('whisper_minute', 'transcribe', false);

create function public.ez_reward_inc(p_stats jsonb, p_key text, p_n numeric)
returns jsonb
language sql
immutable
set search_path = pg_catalog, pg_temp
as $$
  select jsonb_set(coalesce(p_stats, '{}'::jsonb), array[p_key],
    to_jsonb(coalesce((p_stats->>p_key)::numeric, 0) + p_n))
$$;

-- Progress for one task stat. 'minItem' is the smallest count across the campaign's
-- items (a "complete the set" goal); 'gamesPlayed' counts distinct games played.
create function public.ez_reward_stat(p_stats jsonb, p_cfg jsonb, p_key text)
returns numeric
language plpgsql
stable
set search_path = pg_catalog, pg_temp
as $$
declare v numeric;
begin
  if p_key = 'minItem' then
    select min(coalesce((p_stats->>('item:' || (e->>'id')))::numeric, 0)) into v
    from jsonb_array_elements(p_cfg->'items') as e;
    return coalesce(v, 0);
  elsif p_key = 'activitiesUsed' then
    select count(*) into v
    from jsonb_each_text(coalesce(p_stats, '{}'::jsonb)) as s(k, val)
    where s.k like 'uses:%' and s.val::numeric > 0;
    return coalesce(v, 0);
  elsif p_key like 'min:%' then
    -- 'min:uses:tts,uses:sfx' is the smaller of the listed stats: a goal that needs all of them.
    select min(coalesce((p_stats->>u.k)::numeric, 0)) into v
    from unnest(string_to_array(substr(p_key, 5), ',')) as u(k);
    return coalesce(v, 0);
  elsif p_key = 'gamesPlayed' then
    select count(*) into v
    from jsonb_each_text(coalesce(p_stats, '{}'::jsonb)) as s(k, val)
    where s.k like 'rounds:%' and s.val::numeric > 0;
    return coalesce(v, 0);
  end if;
  return coalesce((p_stats->>p_key)::numeric, 0);
end;
$$;

create function public.ez_reward_view(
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
begin
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', x.t->>'id', 'title', x.t->>'title', 'target', (x.t->>'target')::numeric,
      'progress', least(x.p, (x.t->>'target')::numeric),
      'claimed', (x.t->>'id') = any(p_state.claimed),
      'ready', x.p >= (x.t->>'target')::numeric and not ((x.t->>'id') = any(p_state.claimed)),
      'reward', x.t->'reward') order by x.n), '[]'::jsonb)
  into v_tasks
  from (
    select t, n, public.ez_reward_stat(p_state.stats, p_camp.config, t->>'stat') as p
    from jsonb_array_elements(p_camp.config->'tasks') with ordinality as a(t, n)
  ) x;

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
create function public.ez_rewards(p_user_id uuid, p_action text, p_data jsonb)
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
          select ct.created_at, ct.direction, ct.amount, g.game, null::text as activity, ct.id::text as k
          from public.coin_transactions ct
          join public.ez_reward_game_features g on g.feature = ct.feature
          where ct.user_id = p_user_id
          union all
          select ct.created_at, ct.direction, ct.amount, null::text, a.activity, ct.id::text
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
          continue;
        end if;

        v_stats := public.ez_reward_inc(v_stats, 'rounds:' || r.game, 1);
        v_stats := public.ez_reward_inc(v_stats, 'rounds', 1);
        v_stats := public.ez_reward_inc(v_stats, 'wagered', r.amount);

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

    if cardinality(v_keys) > 400 then
      v_keys := v_keys[cardinality(v_keys) - 399 : cardinality(v_keys)];
    end if;
    update public.ez_reward_state
    set stats = v_stats, recent_keys = v_keys, cursor_at = v_cursor,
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
  if public.ez_reward_stat(v_state.stats, v_cfg, v_task->>'stat') < (v_task->>'target')::numeric then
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

  update public.ez_reward_state
  set claimed = claimed || v_tid, boosts = v_boosts,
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
revoke all on function public.ez_reward_stat(jsonb, jsonb, text) from public, anon, authenticated;
revoke all on function public.ez_reward_inc(jsonb, text, numeric) from public, anon, authenticated;

-- Winter Market 2026, shipped disabled. Switch it on when the iOS build is out:
--   update public.ez_reward_campaigns set enabled = true where id = 'winter-2026';
insert into public.ez_reward_campaigns (id, name, enabled, starts_at, ends_at, config) values (
  'winter-2026', 'Winter Market', false,
  '2026-12-10T00:00:00Z', '2027-01-06T00:00:00Z',
  $cfg${
    "tagline": "Collect snowflakes, bells and golden stars while you play.",
    "drop_chance": 0.10,
    "coins_per_item": 10,
    "accent": "#d23b4a",
    "theme": {"bgTop": "#0a1a3a", "bgBottom": "#2a679c", "card": "#10264a", "snow": true},
    "items": [
      {"id": "flake", "name": "Snowflake", "plural": "Snowflakes", "rarity": "Common",
       "weight": 70, "qty_scale": 1.0, "symbol": "snowflake", "color": "#8fd3f4"},
      {"id": "bell", "name": "Bell", "plural": "Bells", "rarity": "Uncommon",
       "weight": 25, "qty_scale": 0.4, "symbol": "bell.fill", "color": "#e0b04f"},
      {"id": "star", "name": "Golden Star", "plural": "Golden Stars", "rarity": "Rare",
       "weight": 5, "qty_scale": 0.15, "symbol": "star.fill", "color": "#ffd35a"}
    ],
    "tasks": [
      {"id": "rounds10", "title": "Play 10 rounds", "stat": "rounds", "target": 10,
       "reward": {"coins": 15}},
      {"id": "flake25", "title": "Gather 25 Snowflakes", "stat": "item:flake", "target": 25,
       "reward": {"coins": 30}},
      {"id": "hop", "title": "Play 2 different games", "stat": "gamesPlayed", "target": 2,
       "reward": {"boost": {"rare": 3600}}},
      {"id": "rou3", "title": "Spin the roulette wheel 3 times", "stat": "rounds:roulette", "target": 3,
       "reward": {"boost": {"double": 1800}}},
      {"id": "wager2k", "title": "Wager 2,000 coins in total", "stat": "wagered", "target": 2000,
       "reward": {"packs": {"giving": 1}, "boost": {"lucky": 900}}},
      {"id": "bell5", "title": "Hang 5 Bells", "stat": "item:bell", "target": 5,
       "reward": {"coins": 50, "packs": {"receiving": 1}}},
      {"id": "win1k", "title": "Win 1,000 coins in total", "stat": "winnings", "target": 1000,
       "reward": {"boost": {"double": 1800}}},
      {"id": "star1", "title": "Catch a Golden Star", "stat": "item:star", "target": 1,
       "reward": {"packs": {"giving": 1, "receiving": 1}, "boost": {"double": 1800}}},
      {"id": "set10", "title": "Complete the set: 10 of each item", "stat": "minItem", "target": 10,
       "reward": {"coins": 200, "packs": {"giving": 2, "receiving": 2}, "boost": {"double": 1800, "lucky": 900}}},
      {"id": "chat1", "title": "Ask the chatbot a question", "stat": "uses:chat", "target": 1,
       "reward": {"coins": 5}},
      {"id": "tts1", "title": "Make a text-to-speech sample", "stat": "uses:tts", "target": 1,
       "reward": {"coins": 8}},
      {"id": "sfx1", "title": "Generate a sound effect", "stat": "uses:sfx", "target": 1,
       "reward": {"coins": 8}},
      {"id": "ttsfx", "title": "Make a text-to-speech sample with sound effects", "stat": "min:uses:tts,uses:sfx", "target": 1,
       "reward": {"packs": {"giving": 1}, "boost": {"lucky": 900}}},
      {"id": "clone1", "title": "Make a voice clone", "stat": "uses:voice_clone", "target": 1,
       "reward": {"coins": 20, "packs": {"receiving": 1}}},
      {"id": "music1", "title": "Generate a music track", "stat": "uses:music", "target": 1,
       "reward": {"coins": 10}},
      {"id": "explore4", "title": "Try 4 different tools", "stat": "activitiesUsed", "target": 4,
       "reward": {"boost": {"double": 1800}}}
    ]
  }$cfg$::jsonb
);

notify pgrst, 'reload schema';
commit;
