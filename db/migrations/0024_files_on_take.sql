-- Tasky · Team mode · 0024: a task's files, only for the person who took it. Runs after 0023.
-- Adds two columns and a function; replaces two policies and three functions. Does not change data.
--
-- - File contents (storage): the team lead can download them, and for a task only the person who has taken it. Releasing
--   the task removes access. File names stay visible to the whole team (public.files), so before taking a task you can
--   see how many files it has and which ones. A suggestion's attachments: the team lead and the person who sent it.
-- - Delivering (public.files, kind 'delivery'): only the person who has the task (or the team lead).
-- - tasks.ready: a priced task cannot be taken until the team lead marks it Ready. set_task_ready checks that it has
--   Steps, Expected outcomes and How to test, and that every file named in Resources is attached (or that the team lead
--   says "No files needed": tasks.no_files). If something is missing, it says what.
-- - take_it: also applies the Ready rule. take_task (0011) is no longer a separate path: it goes through take_it.
-- - Existing tasks start without Ready: the team lead marks them.

alter table public.tasks add column if not exists ready boolean not null default false;
alter table public.tasks add column if not exists no_files boolean not null default false;

drop policy if exists tasky_files_read on storage.objects;
create policy tasky_files_read on storage.objects for select to authenticated using (
  bucket_id = 'tasky-files' and (
    (select private.is_owner(private.path_team(objects.name)))
    or exists (select 1 from public.files f join public.tasks t on t.team_id = f.team_id and t.project_id = f.project_id and t.id = f.task_id
               where f.team_id = private.path_team(objects.name) and f.path = objects.name and t.assignee = (select auth.uid()))
    or (split_part(objects.name, '/', 2) = 'suggestions' and exists (select 1 from public.suggestions s
               where s.team_id = private.path_team(objects.name) and s.author = (select auth.uid()) and objects.name = any(s.files)))
  ));

drop policy if exists files_insert on public.files;
create policy files_insert on public.files for insert to authenticated with check (
  (select private.is_owner(team_id))
  or ((select private.is_writer(team_id)) and kind = 'delivery' and exists (select 1 from public.tasks t
        where t.team_id = files.team_id and t.project_id = files.project_id and t.id = files.task_id and t.assignee = (select auth.uid())))
);

create or replace function public.set_task_ready(p_team uuid, p_project text, p_task text, p_ready boolean, p_no_files boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_task public.tasks; v_d jsonb; v_missing text[] := '{}'; r text; v_name text;
begin
  if not private.is_owner(p_team) then raise exception 'only the team lead marks a task ready' using errcode = '42501'; end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task for update;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if not coalesce(p_ready, false) then
    update public.tasks t set ready = false where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    return jsonb_build_object('ok', true, 'ready', false);
  end if;
  select coalesce(d.details, '{}'::jsonb) into v_d from public.task_details d where d.team_id = p_team and d.project_id = p_project and d.task_id = p_task;
  v_d := coalesce(v_d, '{}'::jsonb);
  if jsonb_typeof(v_d -> 'steps') is distinct from 'array' or jsonb_array_length(v_d -> 'steps') = 0 then v_missing := v_missing || 'Steps'::text; end if;
  if jsonb_typeof(v_d -> 'outcomes') is distinct from 'array' or jsonb_array_length(v_d -> 'outcomes') = 0 then v_missing := v_missing || 'Expected outcomes'::text; end if;
  if jsonb_typeof(v_d -> 'tests') is distinct from 'array' or jsonb_array_length(v_d -> 'tests') = 0 then v_missing := v_missing || 'How to test'::text; end if;
  -- Every file named in Resources (a name with an extension that is not a link) must be attached.
  if not coalesce(p_no_files, false) and jsonb_typeof(v_d -> 'resources') = 'array' then
    for r in select jsonb_array_elements_text(v_d -> 'resources') loop
      if r ~* '^https?://' then continue; end if;
      v_name := substring(r from '([A-Za-z0-9_.-]+\.[A-Za-z0-9]{1,8})(\s|,|\)|$)');
      if v_name is null then continue; end if;
      if not exists (select 1 from public.files f where f.team_id = p_team and f.project_id = p_project and f.task_id = p_task and f.kind = 'starting' and not f.deleted and lower(f.name) = lower(v_name)) then
        v_missing := v_missing || ('file ' || v_name);
      end if;
    end loop;
  end if;
  if cardinality(v_missing) > 0 then return jsonb_build_object('ok', false, 'missing', to_jsonb(v_missing)); end if;
  update public.tasks t set ready = true, no_files = coalesce(p_no_files, false) where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
  return jsonb_build_object('ok', true, 'ready', true);
end $$;
revoke all on function public.set_task_ready(uuid, text, text, boolean, boolean) from anon, public;
grant execute on function public.set_task_ready(uuid, text, text, boolean, boolean) to authenticated;

create or replace function public.take_it(p_team uuid, p_project text, p_task text) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_role text := private.role_in(p_team); v_task public.tasks; v_me uuid := (select auth.uid());
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you cannot take tasks' using errcode = '42501'; end if;
  -- 0018: lock the person first (their tasks in progress), then the row (nobody else takes it at the same time).
  perform private.lock_person(p_team, v_me);
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task for update;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  -- 0024: a priced task can be taken only after the team lead has marked it Ready.
  if v_role <> 'owner' and coalesce(v_task.reward, 0) > 0 and not coalesce(v_task.ready, false) then
    raise exception 'this task is not ready yet: the team lead is still preparing it' using errcode = '42501';
  end if;
  -- Open, blocked, waiting, or in progress with nobody on it (it came that way in a handoff): it can be taken. In review
  -- or done: it cannot.
  if v_task.status in ('review', 'done') then raise exception 'this task is not open' using errcode = '42501'; end if;
  if v_task.assignee is not null and v_task.assignee <> v_me then raise exception 'that task already has someone' using errcode = '42501'; end if;
  if private.task_locked(p_team, p_project, p_task) then raise exception 'this task is locked until the task or workflow before it is finished' using errcode = '42501'; end if;
  if v_role = 'member' then
    if coalesce(v_task.reward, 0) = 0 then raise exception 'tasks without a price belong to the owner' using errcode = '42501'; end if;
    if private.doing_count(p_team, v_me, p_task) >= 2 then raise exception 'you already have two tasks in progress: finish one first' using errcode = '42501'; end if;
  end if;
  update public.tasks t set assignee = v_me, status = 'doing', needs = '', needs_since = null
    where t.team_id = p_team and t.project_id = p_project and t.id = p_task returning * into v_task;
  perform private.owner_log_add(p_team, 'take', coalesce(private.my_name(p_team), '') || ' took ' || v_task.id || ' · ' || v_task.title, jsonb_build_object('project', p_project, 'task', p_task));
  return v_task;
end $$;
revoke all on function public.take_it(uuid, text, text) from anon, public;
grant execute on function public.take_it(uuid, text, text) to authenticated;

create or replace function public.take_task(p_team uuid, p_project text, p_task text, p_take boolean default true) returns public.tasks
language plpgsql security definer set search_path = '' as $$
begin
  if not p_take then return public.give_back(p_team, p_project, p_task); end if;
  return public.take_it(p_team, p_project, p_task);
end $$;
revoke all on function public.take_task(uuid, text, text, boolean) from anon, public;
grant execute on function public.take_task(uuid, text, text, boolean) to authenticated;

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
  return jsonb_build_object('version', 24, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;
