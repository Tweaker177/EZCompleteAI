begin;

create table public.ez_midnight_foundry_bonus (
  user_id uuid primary key references auth.users(id) on delete cascade,
  remaining integer not null default 0 check (remaining between 0 and 100),
  lines integer not null default 9 check (lines between 1 and 9),
  bet_per_line integer not null default 1 check (bet_per_line in (1,5,10,15,25,50,75,125)),
  multiplier integer not null default 0 check (multiplier in (0,2,3,5)),
  pick_pending boolean not null default false,
  bonus_total integer not null default 0 check (bonus_total >= 0),
  meter_eggs integer not null default 0 check (meter_eggs between 0 and 99),
  revision bigint not null default 0,
  updated_at timestamptz not null default now(),
  check ((remaining = 0 and not pick_pending and multiplier = 0 and bonus_total = 0)
    or (remaining > 0 and ((pick_pending and multiplier = 0) or (not pick_pending and multiplier in (2,3,5)))))
);

alter table public.ez_midnight_foundry_bonus enable row level security;
revoke all on table public.ez_midnight_foundry_bonus from public, anon, authenticated, service_role;

-- The Edge Function is the only application caller. It authenticates the player,
-- generates the outcome and passes its inputs here. Never grant this RPC to clients.
create function public.ez_midnight_foundry(p_user_id uuid, p_action text, p_data jsonb)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, pg_temp
as $foundry$
declare
  c_feature constant text := 'brainrot_midnight_foundry_slots';
  c_meter_size constant integer := 100;
  c_meter_prize constant integer := 4;
  v_state public.ez_midnight_foundry_bonus%rowtype;
  v_status jsonb;
  v_balance integer;
  v_vip integer;
  v_account_status text;
  v_email text;
  v_lines integer;
  v_bet integer;
  v_units integer;
  v_scatters integer;
  v_win_lines integer;
  v_awarded integer;
  v_pick integer;
  v_free boolean;
  v_total_bet integer;
  v_wager integer;
  v_line_payout integer;
  v_meter_payout integer := 0;
  v_stake_balance integer;
  v_line_balance integer;
  v_report_total integer;
  v_applied_mult integer;
  v_summary text;
begin
  if p_user_id is null or p_action is null or p_action not in ('status','pick','spin') then
    raise exception using errcode = 'P0400', message = 'Invalid Midnight Foundry action';
  end if;

  if p_action = 'status' then
    select jsonb_build_object(
      'balance', s.coins_balance,
      'free_spins_remaining', coalesce(b.remaining, 0),
      'lines', coalesce(b.lines, 9), 'bet_per_line', coalesce(b.bet_per_line, 1),
      'multiplier', coalesce(b.multiplier, 0), 'pick_pending', coalesce(b.pick_pending, false),
      'bonus_total', coalesce(b.bonus_total, 0), 'meter_eggs', coalesce(b.meter_eggs, 0),
      'meter_size', c_meter_size, 'revision', coalesce(b.revision, 0)::text
    ) into v_status
    from public.subscriptions s
    left join public.ez_midnight_foundry_bonus b on b.user_id = s.user_id
    where s.user_id = p_user_id and s.coins_balance is not null;
    if not found then
      raise exception using errcode = 'P0403', message = 'Slot account unavailable';
    end if;
    return v_status;
  end if;

  -- Always lock the shared wallet before locking the Foundry bonus row.
  select s.coins_balance, s.vip_points, s.status::text
    into v_balance, v_vip, v_account_status
  from public.subscriptions s where s.user_id = p_user_id for update;
  if v_balance is null then
    raise exception using errcode = 'P0403', message = 'Slot account unavailable';
  end if;
  insert into public.ez_midnight_foundry_bonus (user_id) values (p_user_id)
    on conflict (user_id) do nothing;
  select * into strict v_state from public.ez_midnight_foundry_bonus
    where user_id = p_user_id for update;

  if p_action = 'pick' then
    v_pick := (p_data->>'multiplier')::integer;
    if v_pick is null or v_pick not in (2,3,5) then
      raise exception using errcode = 'P0400', message = 'Invalid core pick';
    end if;
    if v_state.remaining <= 0 or not v_state.pick_pending then
      raise exception using errcode = 'P0409', message = 'No core pick pending';
    end if;
    update public.ez_midnight_foundry_bonus
    set multiplier = v_pick, pick_pending = false, revision = revision + 1, updated_at = now()
    where user_id = p_user_id;
    return jsonb_build_object('multiplier', v_pick, 'free_spins_remaining', v_state.remaining);
  end if;

  if (p_data->>'revision') is distinct from v_state.revision::text then
    raise exception using errcode = 'P0409', message = 'Foundry state changed; refresh and try again';
  end if;
  v_lines := (p_data->>'lines')::integer;
  v_bet := (p_data->>'bet_per_line')::integer;
  v_units := (p_data->>'pay_units')::integer;
  v_scatters := (p_data->>'scatter_count')::integer;
  v_win_lines := (p_data->>'win_lines')::integer;
  v_awarded := (p_data->>'free_spins_awarded')::integer;
  if v_lines is null or v_lines not between 1 and 9
     or v_bet is null or v_bet not in (1,5,10,15,25,50,75,125)
     or v_win_lines is null or v_win_lines not between 0 and v_lines
     or v_units is null or v_units not between 11 * v_win_lines and 3200 * v_win_lines
     or v_scatters is null or v_scatters not between 0 and 5
     or v_awarded is null or not (case v_scatters
       when 3 then v_awarded between 5 and 8
       when 4 then v_awarded between 14 and 16
       when 5 then v_awarded between 25 and 30
       else v_awarded = 0 end) then
    raise exception using errcode = 'P0400', message = 'Invalid Midnight Foundry spin';
  end if;

  v_free := v_state.remaining > 0;
  if v_free then
    if v_state.pick_pending then
      raise exception using errcode = 'P0409', message = 'Pick a core before playing free spins';
    end if;
    if v_lines <> v_state.lines or v_bet <> v_state.bet_per_line then
      raise exception using errcode = 'P0409', message = 'Free spin bet changed; refresh and try again';
    end if;
  elsif v_bet in (50,75,125) and coalesce(v_vip, 0) < 50000 and coalesce(v_account_status, '') <> 'active' then
    raise exception using errcode = 'P0403', message = 'This bet requires VIP access';
  end if;

  v_total_bet := v_lines * v_bet;
  v_wager := case when v_free then 0 else v_total_bet end;
  if v_balance < v_wager then
    raise exception using errcode = 'P0402', message = 'Insufficient EZ Coins';
  end if;
  v_applied_mult := case when v_free then v_state.multiplier else 1 end;
  v_line_payout := v_units * v_bet * v_applied_mult;
  v_stake_balance := v_balance - v_wager;
  v_line_balance := v_stake_balance + v_line_payout;
  v_state.meter_eggs := v_state.meter_eggs + v_scatters;
  if v_state.meter_eggs >= c_meter_size then
    v_state.meter_eggs := v_state.meter_eggs - c_meter_size;
    v_meter_payout := v_total_bet * c_meter_prize;
  end if;
  v_balance := v_line_balance + v_meter_payout;

  if v_free then
    v_state.remaining := v_state.remaining - 1;
    v_state.bonus_total := v_state.bonus_total + v_line_payout;
  elsif v_awarded > 0 then
    v_state.lines := v_lines;
    v_state.bet_per_line := v_bet;
    v_state.pick_pending := true;
  end if;
  v_awarded := least(v_awarded, 100 - v_state.remaining);
  v_state.remaining := v_state.remaining + v_awarded;
  v_report_total := v_state.bonus_total;
  if v_state.remaining = 0 then
    v_state.multiplier := 0;
    v_state.pick_pending := false;
    v_state.bonus_total := 0;
  end if;

  update public.subscriptions set coins_balance = v_balance where user_id = p_user_id;
  update public.ez_midnight_foundry_bonus set
    remaining = v_state.remaining, lines = v_state.lines, bet_per_line = v_state.bet_per_line,
    multiplier = v_state.multiplier, pick_pending = v_state.pick_pending, bonus_total = v_state.bonus_total,
    meter_eggs = v_state.meter_eggs, revision = revision + 1, updated_at = now()
  where user_id = p_user_id;

  select email into v_email from auth.users where id = p_user_id;
  v_summary := format('Winning lines: %s · Molten cores: %s · Free spins +%s, %s left',
    v_win_lines, v_scatters, v_awarded, v_state.remaining);
  if v_wager > 0 then
    insert into public.coin_transactions (user_id, amount, direction, feature, description, balance_after, ip_address)
    values (p_user_id, v_wager, 'debit', c_feature,
      format(E'Midnight Foundry stake: %s coins\n%s', v_wager, v_summary), v_stake_balance, null);
  end if;
  if v_line_payout > 0 then
    insert into public.coin_transactions (user_id, amount, direction, feature, description, balance_after, ip_address)
    values (p_user_id, v_line_payout, 'credit', c_feature,
      format(E'Midnight Foundry %spayout: %s coins\n%s', case when v_free then 'free-spin ' else '' end,
        v_line_payout, v_summary), v_line_balance, null);
  end if;
  if v_meter_payout > 0 then
    insert into public.coin_transactions (user_id, amount, direction, feature, description, balance_after, ip_address)
    values (p_user_id, v_meter_payout, 'credit', c_feature,
      format('Midnight Foundry Forge Meter: %s coins', v_meter_payout), v_balance, null);
  end if;
  insert into public.ez_usage_log (user_id, user_email, feature, model, prompt, coins_charged,
    quantity, running_balance, api_cost_usd, status, ip_address)
  values (p_user_id, v_email, c_feature, '5 reels · 9 paylines',
    format(E'%s\n%s\nLine payout: %s coins · Forge Meter payout: %s coins',
      case when v_free then format('Free spin · line wins ×%s', v_applied_mult)
        else format('Stake: %s coins', v_wager) end, v_summary, v_line_payout, v_meter_payout),
    v_wager, 1, v_stake_balance, 0, 'complete', null);

  return jsonb_build_object(
    'balance', v_balance, 'payout', v_line_payout, 'wager', v_wager,
    'lines', v_lines, 'bet_per_line', v_bet,
    'multiplier', case when v_free then v_applied_mult else 0 end,
    'free_spins_remaining', v_state.remaining, 'free_spins_awarded', v_awarded,
    'pick_pending', v_state.pick_pending, 'bonus_total', v_report_total,
    'meter_eggs', v_state.meter_eggs, 'meter_size', c_meter_size,
    'meter_filled', v_meter_payout > 0, 'meter_payout', v_meter_payout
  );
end;
$foundry$;

revoke all on function public.ez_midnight_foundry(uuid,text,jsonb) from public, anon, authenticated;
grant execute on function public.ez_midnight_foundry(uuid,text,jsonb) to service_role;
notify pgrst, 'reload schema';
commit;
