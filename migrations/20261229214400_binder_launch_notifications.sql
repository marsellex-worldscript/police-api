create table pd_admin_read_private.binder_launch_events (
  event_id uuid primary key,
  ws_account_id uuid not null,
  accepted_at timestamptz not null,
  vk_sequence integer generated always as identity
);

alter table pd_admin_read_private.binder_launch_events enable row level security;
revoke all on pd_admin_read_private.binder_launch_events from public, anon, authenticated;
grant select, insert on pd_admin_read_private.binder_launch_events to service_role;
revoke all on sequence pd_admin_read_private.binder_launch_events_vk_sequence_seq from public, anon, authenticated;
grant usage on sequence pd_admin_read_private.binder_launch_events_vk_sequence_seq to service_role;

create index binder_launch_events_recent_idx
  on pd_admin_read_private.binder_launch_events (accepted_at);
create index binder_launch_events_account_recent_idx
  on pd_admin_read_private.binder_launch_events (ws_account_id, accepted_at);

create function public.pd_reserve_binder_launch(p_session_hash text, p_event_id uuid, p_character_name text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  account_id uuid;
  profile_name text;
  received_at timestamptz;
  vk_id integer;
begin
  select p.ps_chat_account_id, regexp_replace(btrim(p.nickname), '[ _]+', ' ', 'g')
    into account_id, profile_name
    from public.ws_sessions s
    join public.ws_profiles p on lower(p.login) = lower(s.login)
    where s.token_hash = p_session_hash and s.expires_at > clock_timestamp();

  if not found then
    return jsonb_build_object('status', 'unauthorized');
  end if;
  if lower(profile_name) is distinct from lower(p_character_name) then
    return jsonb_build_object('status', 'character_mismatch');
  end if;

  -- Serialize the short reservation transaction so both quotas hold across Render instances.
  perform pg_advisory_xact_lock(hashtext('pd-binder-launch'), 0);
  received_at := clock_timestamp();

  if exists (select 1 from pd_admin_read_private.binder_launch_events where event_id = p_event_id) then
    return jsonb_build_object('status', 'duplicate');
  end if;
  if exists (
    select 1 from pd_admin_read_private.binder_launch_events
    where ws_account_id = account_id and accepted_at > received_at - interval '30 seconds'
  ) then
    return jsonb_build_object('status', 'rate_limited', 'retry_after', 30);
  end if;
  if (
    select count(*) from pd_admin_read_private.binder_launch_events
    where ws_account_id = account_id and accepted_at > received_at - interval '1 hour'
  ) >= 20 then
    return jsonb_build_object('status', 'rate_limited', 'retry_after', 3600);
  end if;
  if (
    select count(*) from pd_admin_read_private.binder_launch_events
    where accepted_at > received_at - interval '1 minute'
  ) >= 30 then
    return jsonb_build_object('status', 'rate_limited', 'retry_after', 60);
  end if;

  insert into pd_admin_read_private.binder_launch_events (event_id, ws_account_id, accepted_at)
    values (p_event_id, account_id, received_at)
    returning vk_sequence into vk_id;

  -- A negative random_id keeps the namespace separate from positive chief outbox IDs.
  return jsonb_build_object(
    'status', 'reserved', 'character_name', profile_name,
    'accepted_at', received_at, 'random_id', -vk_id
  );
end;
$$;
revoke all on function public.pd_reserve_binder_launch(text, uuid, text) from public, anon, authenticated;
grant execute on function public.pd_reserve_binder_launch(text, uuid, text) to service_role;
