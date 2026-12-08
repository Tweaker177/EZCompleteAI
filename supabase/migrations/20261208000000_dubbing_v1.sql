-- Dubbing V1 reservations. Apply before deploying ez-dubbing.
-- Only the service role may access these objects. The function must validate
-- the actual audio bytes and duration before calling the reservation RPC.
begin;

create table public.ez_dubbing_jobs (
  id uuid primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  target_language text not null check (target_language ~ '^[a-z]{2,3}$'),
  source_sha256 text not null check (source_sha256 ~ '^[0-9a-f]{64}$'),
  duration_ms integer not null check (duration_ms between 1 and 600000),
  coins_reserved integer not null check (coins_reserved > 0),
  status text not null default 'reserved'
    check (status in ('reserved', 'submitting', 'unknown', 'submitted', 'complete', 'failed')),
  provider_reference text not null unique,
  provider_project_id text,
  provider_language_id text,
  output_path text,
  error_text text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz,
  check (status <> 'complete' or output_path is not null)
);
create index ez_dubbing_jobs_user_created_idx on public.ez_dubbing_jobs (user_id, created_at desc);
alter table public.ez_dubbing_jobs enable row level security;
revoke all on public.ez_dubbing_jobs from public, anon, authenticated;
grant select on public.ez_dubbing_jobs to service_role;

-- Lock the shared wallet first in every operation that can change a balance.
-- The duration must be established from the server-validated audio, not a
-- duration supplied by the client. Replays must match the original request.
create function public.ez_dubbing_reserve(
  p_user_id uuid, p_job_id uuid, p_target_language text,
  p_source_sha256 text, p_duration_ms integer
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_balance integer;
  v_coins integer;
  v_job public.ez_dubbing_jobs%rowtype;
begin
  if p_user_id is null or p_job_id is null or p_target_language is null
    or p_target_language !~ '^[a-z]{2,3}$' or p_source_sha256 is null
    or p_source_sha256 !~ '^[0-9a-f]{64}$' or p_duration_ms is null
    or p_duration_ms not between 1 and 600000 then
    raise exception 'invalid_dubbing_request';
  end if;
  select coins_balance into v_balance from public.subscriptions
    where user_id = p_user_id for update;
  if v_balance is null then raise exception 'no_coin_account'; end if;
  select * into v_job from public.ez_dubbing_jobs where id = p_job_id;
  if found then
    if v_job.user_id <> p_user_id or v_job.target_language <> p_target_language
      or v_job.source_sha256 <> p_source_sha256 or v_job.duration_ms <> p_duration_ms then
      raise exception 'dubbing_id_conflict';
    end if;
    return jsonb_build_object('replayed', true, 'status', v_job.status,
      'coins_reserved', v_job.coins_reserved, 'balance', v_balance);
  end if;
  -- Exact per-language price, prorated and rounded up to a whole coin.
  v_coins := ((p_duration_ms::bigint * 125 + 59999) / 60000)::integer;
  if v_balance < v_coins then raise exception 'insufficient_coins'; end if;
  v_balance := v_balance - v_coins;
  update public.subscriptions set coins_balance = v_balance where user_id = p_user_id;
  insert into public.ez_dubbing_jobs
    (id, user_id, target_language, source_sha256, duration_ms, coins_reserved, provider_reference)
    values (p_job_id, p_user_id, p_target_language, p_source_sha256, p_duration_ms, v_coins, p_job_id::text);
  insert into public.coin_transactions (user_id, amount, direction, feature, description, balance_after)
    values (p_user_id, v_coins, 'debit', 'elevenlabs_dubbing_v1',
      format('Dubbing V1: %s ms to %s', p_duration_ms, p_target_language), v_balance);
  return jsonb_build_object('replayed', false, 'status', 'reserved',
    'coins_reserved', v_coins, 'balance', v_balance);
end;
$$;

-- Atomically claim the one allowed provider submission. Never automatically
-- resubmit a job in submitting/unknown: the provider may have accepted it.
create function public.ez_dubbing_claim(p_user_id uuid, p_job_id uuid)
returns boolean language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  update public.ez_dubbing_jobs set status = 'submitting', updated_at = now()
    where id = p_job_id and user_id = p_user_id and status = 'reserved';
  return found;
end;
$$;

-- Persist a known provider ID or mark an ambiguous submission for manual or
-- provider-supported reconciliation. No balance is changed by this operation.
create function public.ez_dubbing_submission_result(
  p_user_id uuid, p_job_id uuid, p_status text,
  p_project_id text, p_language_id text
) returns boolean language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_status is null or p_status not in ('unknown', 'submitted') then raise exception 'invalid_dubbing_status'; end if;
  if p_status = 'submitted' and (p_project_id is null or p_project_id !~ '^[A-Za-z0-9_-]{1,200}$') then
    raise exception 'invalid_dubbing_project';
  end if;
  if p_language_id is not null and p_language_id !~ '^[A-Za-z0-9_-]{1,200}$' then
    raise exception 'invalid_dubbing_language';
  end if;
  update public.ez_dubbing_jobs
    set status = p_status, provider_project_id = p_project_id,
        provider_language_id = p_language_id, updated_at = now()
    where id = p_job_id and user_id = p_user_id
      and (status = 'submitting' or (status = 'unknown' and p_status = 'submitted'));
  return found;
end;
$$;

-- Settle exactly once. Only definitive failures may be refunded; transport
-- timeouts and unconfirmed provider outcomes must remain unknown/submitted.
-- A complete job requires an already persisted, owner-scoped output object.
create function public.ez_dubbing_settle(
  p_user_id uuid, p_job_id uuid, p_outcome text, p_output_path text, p_error_text text
) returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_balance integer;
  v_job public.ez_dubbing_jobs%rowtype;
  v_email text;
begin
  if p_user_id is null or p_job_id is null or p_outcome is null or p_outcome not in ('complete', 'failed') then
    raise exception 'invalid_dubbing_outcome';
  end if;
  select coins_balance into v_balance from public.subscriptions where user_id = p_user_id for update;
  if v_balance is null then raise exception 'no_coin_account'; end if;
  select * into v_job from public.ez_dubbing_jobs where id = p_job_id and user_id = p_user_id for update;
  if not found then raise exception 'dubbing_job_not_found'; end if;
  if v_job.status in ('complete', 'failed') then
    return jsonb_build_object('applied', false, 'status', v_job.status, 'balance', v_balance);
  end if;
  if p_outcome = 'complete' then
    if v_job.status <> 'submitted' or p_output_path is null
      or p_output_path <> p_user_id::text || '/' || p_job_id::text || '/dubbed' then
      raise exception 'invalid_dubbing_output';
    end if;
    select email into v_email from auth.users where id = p_user_id;
    insert into public.ez_usage_log
      (user_id, user_email, feature, model, prompt, coins_charged, quantity, running_balance, status)
      values (p_user_id, v_email, 'elevenlabs_dubbing_v1', 'dubbing_v1',
        format('Dubbing to %s (%s ms)', v_job.target_language, v_job.duration_ms),
        v_job.coins_reserved, 1, v_balance, 'complete');
  else
    if v_job.status not in ('reserved', 'submitting', 'submitted') then
      raise exception 'ambiguous_dubbing_outcome';
    end if;
    v_balance := v_balance + v_job.coins_reserved;
    update public.subscriptions set coins_balance = v_balance where user_id = p_user_id;
    insert into public.coin_transactions (user_id, amount, direction, feature, description, balance_after)
      values (p_user_id, v_job.coins_reserved, 'credit', 'elevenlabs_dubbing_v1',
        'Dubbing V1 refund: job did not complete', v_balance);
  end if;
  update public.ez_dubbing_jobs set status = p_outcome,
    output_path = case when p_outcome = 'complete' then p_output_path else null end,
    error_text = case when p_outcome = 'failed' then left(p_error_text, 500) else null end,
    updated_at = now(), completed_at = now() where id = p_job_id;
  return jsonb_build_object('applied', true, 'status', p_outcome, 'balance', v_balance);
end;
$$;

revoke all on function public.ez_dubbing_reserve(uuid,uuid,text,text,integer) from public, anon, authenticated;
revoke all on function public.ez_dubbing_claim(uuid,uuid) from public, anon, authenticated;
revoke all on function public.ez_dubbing_submission_result(uuid,uuid,text,text,text) from public, anon, authenticated;
revoke all on function public.ez_dubbing_settle(uuid,uuid,text,text,text) from public, anon, authenticated;
grant execute on function public.ez_dubbing_reserve(uuid,uuid,text,text,integer) to service_role;
grant execute on function public.ez_dubbing_claim(uuid,uuid) to service_role;
grant execute on function public.ez_dubbing_submission_result(uuid,uuid,text,text,text) to service_role;
grant execute on function public.ez_dubbing_settle(uuid,uuid,text,text,text) to service_role;
-- Output is accessible only through owner-checked, short-lived signed URLs
-- issued by the Edge Function. No client storage policies are installed.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('ez-dubbing-assets', 'ez-dubbing-assets', false, 67108864, array['audio/flac'])
on conflict (id) do update
set public = excluded.public,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

notify pgrst, 'reload schema';
commit;
