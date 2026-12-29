alter table pd_admin_read_private.binder_launch_events
  alter column ws_account_id drop not null,
  add column guest_name_key bytea,
  add constraint binder_launch_event_identity
    check ((ws_account_id is null) <> (guest_name_key is null));

create index binder_launch_guest_name_recent_idx
  on pd_admin_read_private.binder_launch_events (guest_name_key, accepted_at)
  where guest_name_key is not null;
create index binder_launch_guest_recent_idx
  on pd_admin_read_private.binder_launch_events (accepted_at)
  where guest_name_key is not null;

create function public.pd_reserve_guest_binder_launch(p_event_id uuid, p_character_name text)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
  nickname_key bytea := sha256(convert_to(lower(p_character_name), 'UTF8'));
  received_at timestamptz;
  vk_id integer;
begin
  -- Use the authenticated handler's lock, event IDs, global quota, and VK sequence.
  perform pg_advisory_xact_lock(hashtext('pd-binder-launch'), 0);
  received_at := clock_timestamp();

  if exists (select 1 from pd_admin_read_private.binder_launch_events where event_id = p_event_id) then
    return jsonb_build_object('status', 'duplicate');
  end if;
  if exists (
    select 1 from pd_admin_read_private.binder_launch_events
    where guest_name_key = nickname_key and accepted_at > received_at - interval '5 minutes'
  ) then
    return jsonb_build_object('status', 'rate_limited', 'retry_after', 300);
  end if;
  if (
    select count(*) from pd_admin_read_private.binder_launch_events
    where guest_name_key is not null and accepted_at > received_at - interval '1 minute'
  ) >= 5 or (
    select count(*) from pd_admin_read_private.binder_launch_events
    where accepted_at > received_at - interval '1 minute'
  ) >= 30 then
    return jsonb_build_object('status', 'rate_limited', 'retry_after', 60);
  end if;

  insert into pd_admin_read_private.binder_launch_events (event_id, guest_name_key, accepted_at)
    values (p_event_id, nickname_key, received_at)
    returning vk_sequence into vk_id;

  return jsonb_build_object(
    'status', 'reserved', 'character_name', p_character_name,
    'accepted_at', received_at, 'random_id', -vk_id
  );
end;
$$;

revoke all on function public.pd_reserve_guest_binder_launch(uuid, text) from public, anon, authenticated;
grant execute on function public.pd_reserve_guest_binder_launch(uuid, text) to service_role;
