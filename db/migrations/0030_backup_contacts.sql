-- Tasky · 0030 · The team backup with emails
--
-- Since 0026, each person's email and full name live in public.member_contacts (only the team lead sees them) and
-- public.members keeps the first name. export_team still read members.email (now empty), so restoring a backup could
-- not invite anyone again. Now:
-- - export_team joins each member with their email and full name (only the team lead calls it, as before);
-- - restore_team uses the full name (the 0026 trigger splits it again) and skips rows without an email.
-- Only functions change: it is safe to apply as many times as needed.

create or replace function public.export_team(p_team uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can back up the team' using errcode = '42501'; end if;
  return jsonb_build_object(
    'format', 'tasky-team-backup', 'version', 1, 'exported_at', now(),
    'team', (select to_jsonb(t) from public.teams t where t.id = p_team),
    -- 0030: since 0026 the email and full name live in member_contacts; the backup joins them back.
    'members', coalesce((select jsonb_agg(to_jsonb(m) || jsonb_build_object('email', coalesce(nullif(c.email, ''), m.email), 'full_name', coalesce(c.full_name, '')) order by m.joined_at)
      from public.members m left join public.member_contacts c on c.team_id = m.team_id and c.user_id = m.user_id where m.team_id = p_team), '[]'),
    'invitations', coalesce((select jsonb_agg(jsonb_build_object('email', i.email, 'role', i.role) order by i.created_at) from public.invitations i where i.team_id = p_team and i.accepted_at is null), '[]'),
    'projects', coalesce((select jsonb_agg(to_jsonb(p) order by p.created_at) from public.projects p where p.team_id = p_team), '[]'),
    'workflows', coalesce((select jsonb_agg(to_jsonb(w) order by w.project_id, w.position) from public.workflows w where w.team_id = p_team), '[]'),
    'tasks', coalesce((select jsonb_agg(to_jsonb(x) order by x.project_id, x.position) from public.tasks x where x.team_id = p_team), '[]'),
    'events', coalesce((select jsonb_agg(to_jsonb(e) order by e.at) from public.events e where e.team_id = p_team), '[]'),
    'messages', coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at) from public.messages m where m.team_id = p_team), '[]'),
    'files', coalesce((select jsonb_agg(to_jsonb(f) order by f.uploaded_at) from public.files f where f.team_id = p_team), '[]'),
    'trash', coalesce((select jsonb_agg(to_jsonb(t) order by t.deleted_at) from public.trash t where t.team_id = p_team), '[]')
  );
end $$;

revoke all on function public.export_team(uuid) from anon, public;
grant execute on function public.export_team(uuid) to authenticated;

create or replace function public.restore_team(p_team uuid, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r jsonb; v_uid uuid; v_back integer := 0; v_invited jsonb := '[]'; v_code text; n_events integer; n_files integer; n_messages integer;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can restore a backup' using errcode = '42501'; end if;
  if coalesce(p_data ->> 'format', '') <> 'tasky-team-backup' then raise exception 'this is not a Tasky team backup' using errcode = '22023'; end if;
  if exists (select 1 from public.projects p where p.team_id = p_team) or exists (select 1 from public.trash t where t.team_id = p_team) then
    raise exception 'a backup can only be restored on an empty team (no projects, nothing in the trash)' using errcode = '42501';
  end if;
  perform set_config('tasky.restoring', 'on', true);
  insert into public.projects select (jsonb_populate_record(null::public.projects, x || jsonb_build_object('team_id', p_team))).*
    from jsonb_array_elements(coalesce(p_data -> 'projects', '[]')) x;
  insert into public.workflows select (jsonb_populate_record(null::public.workflows, x || jsonb_build_object('team_id', p_team, 'universe', coalesce(nullif(x ->> 'universe', ''), 'Main')))).*
    from jsonb_array_elements(coalesce(p_data -> 'workflows', '[]')) x;
  insert into public.tasks select (jsonb_populate_record(null::public.tasks, x || jsonb_build_object('team_id', p_team,
      'assignee', case when exists (select 1 from auth.users u where u.id::text = x ->> 'assignee') then x -> 'assignee' else 'null'::jsonb end,
      'files', coalesce(x -> 'files', '[]'::jsonb), 'touched', coalesce(x -> 'touched', '[]'::jsonb)))).*
    from jsonb_array_elements(coalesce(p_data -> 'tasks', '[]')) x;
  insert into public.events (id, team_id, at, actor, actor_name, kind, project_id, task_id, data)
    select case when exists (select 1 from public.events e where e.id = x.id) then left(x.id, 60) || '_' || left(replace(p_team::text, '-', ''), 12) else x.id end,
      p_team, x.at, x.actor, x.actor_name, x.kind, x.project_id, x.task_id, coalesce(x.data, '{}')
    from jsonb_populate_recordset(null::public.events, coalesce(p_data -> 'events', '[]')) x;
  get diagnostics n_events = row_count;
  insert into public.messages (id, team_id, project_id, task_id, author, author_name, body, created_at, edited_at, deleted)
    select case when exists (select 1 from public.messages m where m.id = x.id) then gen_random_uuid() else x.id end,
      p_team, x.project_id, x.task_id, x.author, x.author_name, x.body, x.created_at, x.edited_at, x.deleted
    from jsonb_populate_recordset(null::public.messages, coalesce(p_data -> 'messages', '[]')) x;
  get diagnostics n_messages = row_count;
  insert into public.files (id, team_id, project_id, task_id, name, version, kind, path, size, mime, note, uploaded_by, uploaded_by_name, uploaded_at, deleted, deleted_by)
    select case when exists (select 1 from public.files f where f.id = x.id) then gen_random_uuid() else x.id end,
      p_team, x.project_id, x.task_id, x.name, x.version, x.kind, x.path, x.size, x.mime, x.note, x.uploaded_by, x.uploaded_by_name, x.uploaded_at, x.deleted, x.deleted_by
    from jsonb_populate_recordset(null::public.files, coalesce(p_data -> 'files', '[]')) x;
  get diagnostics n_files = row_count;
  insert into public.trash (team_id, id, kind, project_id, task_id, name, data, deleted_at, deleted_by, deleted_by_name)
    select p_team, x.id, x.kind, x.project_id, x.task_id, x.name, coalesce(x.data, '{}'), x.deleted_at, x.deleted_by, x.deleted_by_name
    from jsonb_populate_recordset(null::public.trash, coalesce(p_data -> 'trash', '[]')) x;
  for r in select * from jsonb_array_elements(coalesce(p_data -> 'members', '[]') || coalesce(p_data -> 'invitations', '[]')) loop
    -- 0030: a backup made with 0026 but without 0030 has an empty email; that person cannot be re-invited from it.
    if coalesce(r ->> 'email', '') = '' then continue; end if;
    if lower(r ->> 'email') = lower(coalesce((select u.email from auth.users u where u.id = (select auth.uid())), '')) then continue; end if;
    select u.id into v_uid from auth.users u where lower(u.email) = lower(r ->> 'email') limit 1;
    if v_uid is not null and r ? 'user_id' then
      insert into public.members (team_id, user_id, email, name, role, ship_shape, ship_color, timezone, onboarded)
        values (p_team, v_uid, lower(r ->> 'email'), left(coalesce(nullif(r ->> 'full_name', ''), nullif(r ->> 'name', ''), split_part(r ->> 'email', '@', 1)), 120), r ->> 'role',
          r ->> 'ship_shape', r ->> 'ship_color', r ->> 'timezone', coalesce((r ->> 'onboarded')::boolean, false))
        on conflict do nothing;
      v_back := v_back + 1;
    elsif not exists (select 1 from public.invitations i where i.team_id = p_team and lower(i.email) = lower(r ->> 'email')) then
      insert into public.invitations (team_id, email, role, invited_by) values (p_team, lower(r ->> 'email'), case when r ->> 'role' = 'owner' then 'member' else r ->> 'role' end, (select auth.uid()))
        returning code into v_code;
      v_invited := v_invited || jsonb_build_object('email', lower(r ->> 'email'), 'role', case when r ->> 'role' = 'owner' then 'member' else r ->> 'role' end, 'code', v_code);
    end if;
    v_uid := null;
  end loop;
  perform set_config('tasky.restoring', 'off', true);
  return jsonb_build_object('projects', jsonb_array_length(coalesce(p_data -> 'projects', '[]')), 'tasks', jsonb_array_length(coalesce(p_data -> 'tasks', '[]')),
    'events', n_events, 'messages', n_messages, 'files', n_files, 'members', v_back, 'invited', v_invited);
end $$;
revoke all on function public.restore_team(uuid, jsonb) from anon, public;
grant execute on function public.restore_team(uuid, jsonb) to authenticated;

create or replace function public.tasky_schema() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_missing text[] := '{}';
  col_ok constant text := 'select exists (select 1 from information_schema.columns where table_schema = ''public'' and table_name = $1 and column_name = $2)';
  ok boolean;
begin
  if (select auth.uid()) is null and coalesce(current_setting('request.jwt.claims', true)::jsonb ->> 'role', '') <> 'service_role' then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  if to_regclass('public.files') is null then v_missing := v_missing || '0002'; end if;
  if to_regclass('public.messages') is null then v_missing := v_missing || '0003'; end if;
  if to_regclass('public.trash') is null then v_missing := v_missing || '0004'; end if;
  execute col_ok into ok using 'agents', 'activity'; if not ok then v_missing := v_missing || '0005'; end if;
  execute col_ok into ok using 'tasks', 'touched'; if not ok then v_missing := v_missing || '0006'; end if;
  if to_regprocedure('private.channel_member(text)') is null then v_missing := v_missing || '0007'; end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'private' and p.proname = 'channel_member' and p.prosrc like '%:db%') then v_missing := v_missing || '0008'; end if;
  execute col_ok into ok using 'tasks', 'reward'; if not ok then v_missing := v_missing || '0009'; end if;
  if to_regclass('public.owner_log') is null then v_missing := v_missing || '0010'; end if;
  if to_regprocedure('public.take_it(uuid,text,text)') is null then v_missing := v_missing || '0011'; end if;
  if to_regprocedure('public.review_task(uuid,text,text,text,text)') is null or to_regclass('public.ledger') is null then v_missing := v_missing || '0012'; end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'decide_suggestion') then v_missing := v_missing || '0013'; end if;
  if to_regclass('public.agent_activity') is null then v_missing := v_missing || '0014'; end if;
  if to_regclass('public.viewer_links') is null then v_missing := v_missing || '0015'; end if;
  execute col_ok into ok using 'members', 'guide_read'; if not ok then v_missing := v_missing || '0016'; end if;
  execute col_ok into ok using 'members', 'emails_on'; if not ok then v_missing := v_missing || '0017'; end if;
  if to_regprocedure('private.lock_person(uuid,uuid)') is null then v_missing := v_missing || '0018'; end if;
  if to_regclass('public.task_details') is null then v_missing := v_missing || '0019'; end if;
  execute col_ok into ok using 'files', 'link'; if not ok then v_missing := v_missing || '0020'; end if;
  if to_regclass('public.app_time') is null then v_missing := v_missing || '0021'; end if;
  if to_regprocedure('public.waiting_on_me(uuid)') is null then v_missing := v_missing || '0022'; end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'member_handoff' and p.prosrc like '%team lead brings in handoffs%') then v_missing := v_missing || '0023'; end if;
  execute col_ok into ok using 'tasks', 'ready'; if not ok then v_missing := v_missing || '0024'; end if;
  if to_regclass('public.chat') is null or to_regclass('public.announcements') is null then v_missing := v_missing || '0025'; end if;
  if to_regclass('public.member_contacts') is null then v_missing := v_missing || '0026'; end if;
  execute col_ok into ok using 'viewer_links', 'on_signin'; if not ok then v_missing := v_missing || '0027'; end if;
  if to_regclass('public.app_task_time') is null then v_missing := v_missing || '0028'; end if;
  if to_regclass('public.bonus_spins') is null or to_regclass('public.duels') is null then v_missing := v_missing || '0029'; end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'export_team' and p.prosrc like '%member_contacts%') then v_missing := v_missing || '0030'; end if;
  return jsonb_build_object('version', 30, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;
