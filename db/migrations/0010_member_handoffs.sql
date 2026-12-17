-- Tasky · Team mode · 0010: member handoffs, suggestions and the team lead's log. Runs after 0009.
-- Only adds tables and functions.
--
-- - The first handoff the team lead uploads is the project. Only the team lead replaces it (by writing the tables
--   directly; the 0001 RLS already requires this).
-- - A Member never replaces: their handoff is merged by public.member_handoff, which only touches status, notes
--   (needs), deliverables and files of their own or free tasks. Title, mission, price, done when and after do not
--   change. New tasks come in as suggestions. Nothing is deleted or renumbered.
-- - public.suggestions: what members propose (turning them into tasks is added later).
-- - public.owner_log: the team lead's log (other events are added later). The database writes it; only the team
--   lead reads it.

-- ============================================================================
-- Team lead's log
-- ============================================================================
create table if not exists public.owner_log (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  at timestamptz not null default now(),
  actor uuid,
  actor_name text not null default '',
  kind text not null check (length(kind) between 1 and 40),
  text text not null default '' check (length(text) <= 1000),
  data jsonb not null default '{}'
);
create index if not exists owner_log_team_at on public.owner_log (team_id, at desc);
alter table public.owner_log enable row level security;
revoke all on public.owner_log from anon, authenticated, public;
grant select on public.owner_log to authenticated;
drop policy if exists owner_log_select on public.owner_log;
create policy owner_log_select on public.owner_log for select to authenticated using ((select private.is_owner(team_id)));
-- Append-only: written by server functions (security definer). Nobody changes or deletes it from the app.

create or replace function private.owner_log_add(p_team uuid, p_kind text, p_text text, p_data jsonb default '{}') returns void
language sql security definer set search_path = '' as $$
  insert into public.owner_log (team_id, actor, actor_name, kind, text, data)
  values (p_team, (select auth.uid()), coalesce(private.my_name(p_team), ''), left(p_kind, 40), left(coalesce(p_text, ''), 1000), coalesce(p_data, '{}'))
$$;
revoke all on function private.owner_log_add(uuid, text, text, jsonb) from anon, authenticated, public;

-- ============================================================================
-- Member suggestions
-- ============================================================================
create table if not exists public.suggestions (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  project_id text not null default '',
  author uuid default auth.uid(),
  author_name text not null default '',
  kind text not null default 'task' check (kind in ('task', 'design', 'idea')),
  title text not null default '' check (length(title) <= 300),
  body text not null default '' check (length(body) <= 2000),
  workflow text not null default '' check (length(workflow) <= 40),
  files text[] not null default '{}' check (cardinality(files) <= 10),
  source text not null default 'app' check (source in ('app', 'handoff')),
  status text not null default 'open' check (status in ('open', 'accepted', 'declined')),
  task_id text,
  decided_at timestamptz,
  decided_by uuid,
  created_at timestamptz not null default now()
);
create index if not exists suggestions_team on public.suggestions (team_id, created_at desc);
alter table public.suggestions enable row level security;
revoke all on public.suggestions from anon, authenticated, public;
grant select, insert on public.suggestions to authenticated;
drop policy if exists suggestions_select on public.suggestions;
drop policy if exists suggestions_insert on public.suggestions;
-- Each person sees their own; the team lead sees all. A Member (or the team lead) proposes; nobody changes them
-- through the table: the team lead decides through a function.
create policy suggestions_select on public.suggestions for select to authenticated
  using ((author = (select auth.uid()) and (select private.is_member(team_id))) or (select private.is_owner(team_id)));
create policy suggestions_insert on public.suggestions for insert to authenticated
  with check ((select private.is_writer(team_id)) and author = (select auth.uid()));
-- What cannot be forged when proposing: who, the status, the created task, who decided and when.
create or replace function private.stamp_suggestion() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  new.author := (select auth.uid());
  new.author_name := coalesce(private.my_name(new.team_id), '');
  new.status := 'open'; new.task_id := null; new.decided_at := null; new.decided_by := null; new.created_at := now();
  new.title := left(btrim(new.title), 300); new.body := left(btrim(new.body), 2000);
  return new;
end $$;
drop trigger if exists suggestions_stamp on public.suggestions;
create trigger suggestions_stamp before insert on public.suggestions for each row execute function private.stamp_suggestion();
create or replace function private.log_suggestion() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  insert into public.owner_log (team_id, actor, actor_name, kind, text, data)
  values (new.team_id, new.author, new.author_name, 'suggestion', new.author_name || ' sent a suggestion · ' || initcap(new.kind) || coalesce(nullif(' · ' || new.title, ' · '), ''), jsonb_build_object('id', new.id, 'kind', new.kind, 'source', new.source));
  return new;
end $$;
drop trigger if exists suggestions_log on public.suggestions;
create trigger suggestions_log after insert on public.suggestions for each row execute function private.log_suggestion();

-- ============================================================================
-- A Member's handoff: merged, never replaced
-- ============================================================================
-- p_tasks: [{ id, workflow, title, status, mission, needs, deliverables, files }] (what the file contains).
-- Returns { updated, suggested, ignored, ignoredIds, notYours }.
create or replace function public.member_handoff(p_team uuid, p_project text, p_tasks jsonb, p_file text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_role text := private.role_in(p_team);
  v_me uuid := (select auth.uid());
  x jsonb; v_task public.tasks; v_status text; v_changed boolean;
  v_updated int := 0; v_suggested int := 0; v_ignored int := 0; v_ids text[] := '{}'; v_doing int;
begin
  if v_role is distinct from 'member' then raise exception 'only a member merges a handoff here (the owner imports it)' using errcode = '42501'; end if;
  if not exists (select 1 from public.projects p where p.team_id = p_team and p.id = p_project) then raise exception 'no such project' using errcode = 'P0002'; end if;
  for x in select * from jsonb_array_elements(coalesce(p_tasks, '[]')) loop
    select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = x ->> 'id';
    if v_task.id is null then
      -- A new task: comes in as a suggestion (the team lead decides whether it is a task and what it pays).
      if coalesce(btrim(x ->> 'title'), '') <> '' then
        insert into public.suggestions (team_id, project_id, kind, title, body, workflow, source)
        values (p_team, p_project, 'task', left(btrim(x ->> 'title'), 300), left(coalesce(x ->> 'mission', ''), 2000), left(coalesce(x ->> 'workflow', ''), 40), 'handoff');
        v_suggested := v_suggested + 1;
      end if;
      continue;
    end if;
    if v_task.assignee is not null and v_task.assignee <> v_me then
      -- Not theirs: left untouched.
      if (x ->> 'status') is distinct from v_task.status or coalesce(x ->> 'needs', '') <> coalesce(v_task.needs, '')
        or coalesce(x -> 'files', '[]'::jsonb) <> to_jsonb(coalesce(v_task.files, '{}')) or coalesce(x -> 'deliverables', '[]'::jsonb) <> to_jsonb(coalesce(v_task.deliverables, '{}')) then
        v_ignored := v_ignored + 1; v_ids := v_ids || v_task.id;
      end if;
      continue;
    end if;
    v_status := coalesce(x ->> 'status', v_task.status);
    if v_status not in ('todo', 'doing', 'needs-you', 'review', 'blocked', 'done') then v_status := v_task.status; end if;
    if v_status = 'done' and v_task.status <> 'done' then v_status := 'review'; end if; -- a Member does not approve: it goes to review
    if v_task.status = 'done' then v_status := 'done'; end if; -- a handoff never undoes an approval
    if v_task.assignee is null and v_status in ('doing', 'review', 'needs-you') then
      -- A free task the file marks as started: this takes it (under the rules for taking).
      if private.task_locked(p_team, p_project, v_task.id) then v_ignored := v_ignored + 1; v_ids := v_ids || v_task.id; continue; end if;
      select count(*) into v_doing from public.tasks t where t.team_id = p_team and t.assignee = v_me and t.status = 'doing';
      if v_doing >= 2 and v_status = 'doing' then v_ignored := v_ignored + 1; v_ids := v_ids || v_task.id; continue; end if;
    end if;
    v_changed := v_status <> v_task.status or coalesce(x ->> 'needs', v_task.needs) <> v_task.needs
      or (x ? 'files' and coalesce(x -> 'files', '[]'::jsonb) <> to_jsonb(coalesce(v_task.files, '{}')))
      or (x ? 'deliverables' and coalesce(x -> 'deliverables', '[]'::jsonb) <> to_jsonb(coalesce(v_task.deliverables, '{}')));
    if not v_changed then continue; end if;
    update public.tasks t set
      status = v_status,
      needs = case when v_status = 'needs-you' then left(coalesce(x ->> 'needs', t.needs), 300) else '' end,
      needs_since = case when v_status = 'needs-you' then coalesce(t.needs_since, now()) else null end,
      files = case when x ? 'files' then (select coalesce(array_agg(left(v, 200)), '{}') from (select jsonb_array_elements_text(x -> 'files') v limit 50) f) else t.files end,
      deliverables = case when x ? 'deliverables' then (select coalesce(array_agg(left(v, 200)), '{}') from (select jsonb_array_elements_text(x -> 'deliverables') v limit 30) d) else t.deliverables end,
      assignee = case when t.assignee is null and v_status in ('doing', 'review', 'needs-you') then v_me else t.assignee end
    where t.team_id = p_team and t.project_id = p_project and t.id = v_task.id;
    v_updated := v_updated + 1;
  end loop;
  perform private.owner_log_add(p_team, 'handoff',
    coalesce(private.my_name(p_team), 'A member') || ' imported a handoff' || coalesce(nullif(' (' || left(p_file, 80) || ')', ' ()'), '') || ' · '
      || v_updated || ' updated, ' || v_suggested || ' sent as suggestions, ' || v_ignored || ' ignored',
    jsonb_build_object('project', p_project, 'updated', v_updated, 'suggested', v_suggested, 'ignored', v_ignored, 'ignoredIds', to_jsonb(v_ids)));
  return jsonb_build_object('updated', v_updated, 'suggested', v_suggested, 'ignored', v_ignored, 'ignoredIds', to_jsonb(v_ids));
end $$;
revoke all on function public.member_handoff(uuid, text, jsonb, text) from anon, public;
grant execute on function public.member_handoff(uuid, text, jsonb, text) to authenticated;

-- The team lead imports by writing the tables; this function records the summary in their log.
create or replace function public.log_import(p_team uuid, p_project text, p_summary text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner logs an import' using errcode = '42501'; end if;
  perform private.owner_log_add(p_team, 'handoff', 'You imported a handoff · ' || left(coalesce(p_summary, ''), 300), jsonb_build_object('project', p_project));
end $$;
revoke all on function public.log_import(uuid, text, text) from anon, public;
grant execute on function public.log_import(uuid, text, text) to authenticated;
