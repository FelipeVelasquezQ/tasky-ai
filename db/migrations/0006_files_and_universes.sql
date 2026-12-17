-- Tasky · Team mode · 0006: planned files per task, and universes.
-- Run after 0005, on a database already in use: adds columns with default values, and functions. Deletes nothing.
--   - tasks.files: the code files the task will touch (the "files" column of the handoff).
--   - tasks.touched: the files agents actually touched while working on it (from their activity). They are only added
--     through add_task_touched, and only if the sender shares file names ("Status, tools and file names").
--   - workflows.universe: the workflow's universe ("Main" if not given; existing workflows stay in "Main").

alter table public.tasks add column if not exists files text[] not null default '{}';
alter table public.tasks add column if not exists touched text[] not null default '{}';
alter table public.tasks drop constraint if exists tasks_files_size;
alter table public.tasks add constraint tasks_files_size check (cardinality(files) <= 50 and cardinality(touched) <= 200);
alter table public.workflows add column if not exists universe text not null default 'Main';
alter table public.workflows drop constraint if exists workflows_universe_name;
alter table public.workflows add constraint workflows_universe_name check (length(universe) between 1 and 60);

-- Files an agent touched while working on a task: they are appended (no duplicates). Team lead and Member; only if
-- the sender shares file names. Returns the resulting list.
create or replace function public.add_task_touched(p_team uuid, p_project text, p_task text, p_files text[]) returns text[]
language plpgsql security definer set search_path = '' as $$
declare v text[];
begin
  if not private.is_writer(p_team) then raise exception 'you cannot change tasks' using errcode = '42501'; end if;
  select t.touched into v from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
  if not found then raise exception 'no such task' using errcode = 'P0002'; end if;
  if private.sharing_of(p_team, (select auth.uid())) <> 'files' then return v; end if;
  update public.tasks t set touched = (
    select coalesce(array_agg(x order by first), '{}') from (
      select x, min(n) as first from unnest(t.touched || coalesce(p_files, '{}')) with ordinality as u(x, n)
      where length(x) between 1 and 200 group by x order by min(n) limit 200) q)
    where t.team_id = p_team and t.project_id = p_project and t.id = p_task
    returning t.touched into v;
  return v;
end $$;
revoke all on function public.add_task_touched(uuid, text, text, text[]) from anon, public;
grant execute on function public.add_task_touched(uuid, text, text, text[]) to authenticated;

-- restore_team (0004) copied columns by name: it now copies every column of each backup row (with the new team), so
-- what is added here (and in future migrations) also comes back on restore.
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
    if lower(r ->> 'email') = lower(coalesce((select u.email from auth.users u where u.id = (select auth.uid())), '')) then continue; end if;
    select u.id into v_uid from auth.users u where lower(u.email) = lower(r ->> 'email') limit 1;
    if v_uid is not null and r ? 'user_id' then
      insert into public.members (team_id, user_id, email, name, role, ship_shape, ship_color, timezone, onboarded)
        values (p_team, v_uid, lower(r ->> 'email'), left(coalesce(nullif(r ->> 'name', ''), split_part(r ->> 'email', '@', 1)), 60), r ->> 'role',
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
