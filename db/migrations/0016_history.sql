-- Tasky · Team mode · 0016: the database writes the team lead's history. Runs after 0015.
-- Only adds triggers and a function; public.owner_log comes from 0010 (append-only; only the team lead reads it).
--
-- The functions already logged: take, return, approve and pay, "Check this", reject, suggestions and their decision,
-- cash outs, budget, imported handoffs, the viewer link and visits. Now these are also logged as they happen:
-- - tasks created, edited (which field, from what to what) and deleted, and status changes that skip those functions;
-- - agent sessions ("Leo's agent (cleanup) worked on R2 for 38 min");
-- - the first time a member joins ("Ana joined the team");
-- - who opened the "Please read this" guide.

alter publication supabase_realtime add table public.owner_log;

create or replace function private.status_name(p text) returns text
language sql immutable set search_path = '' as $$
  select case p when 'todo' then 'Open' when 'doing' then 'In progress' when 'review' then 'In review' when 'done' then 'Done' when 'needs-you' then 'Needs the owner' when 'blocked' then 'Blocked' else coalesce(p, '') end
$$;

-- Tasks: logged at the end of the transaction, so what a function already logged (take, approve…) is not repeated.
create or replace function private.log_task_change() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_team uuid; v_id text; v_title text; v_who text := coalesce(private.my_name(coalesce(new.team_id, old.team_id)), ''); v_changes text[] := '{}'; v_text text;
begin
  if current_setting('tasky.restoring', true) = 'on' then return null; end if;
  v_team := coalesce(new.team_id, old.team_id); v_id := coalesce(new.id, old.id); v_title := coalesce(new.title, old.title);
  if v_who = '' then v_who := 'Someone'; end if;
  -- Deleting a whole team or project takes its tasks with it: that is not logged task by task.
  if not exists (select 1 from public.teams t where t.id = v_team) then return null; end if;
  if tg_op = 'DELETE' and not exists (select 1 from public.projects p where p.team_id = v_team and p.id = old.project_id) then return null; end if;
  -- Skip what a function already logged about this task in this transaction.
  if exists (select 1 from public.owner_log l where l.team_id = v_team and l.at = now() and l.data ->> 'task' = v_id) then return null; end if;
  if tg_op = 'INSERT' then
    v_text := v_who || ' created ' || v_id || ' · ' || v_title || case when coalesce(new.reward, 0) > 0 then ' · $' || new.reward else '' end;
    insert into public.owner_log (team_id, actor, actor_name, kind, text, data) values (v_team, (select auth.uid()), v_who, 'task', left(v_text, 1000), jsonb_build_object('task', v_id, 'project', new.project_id, 'op', 'create'));
    return null;
  end if;
  if tg_op = 'DELETE' then
    insert into public.owner_log (team_id, actor, actor_name, kind, text, data) values (v_team, (select auth.uid()), v_who, 'task', left(v_who || ' deleted ' || v_id || ' · ' || v_title, 1000), jsonb_build_object('task', v_id, 'project', old.project_id, 'op', 'delete'));
    return null;
  end if;
  if new.title is distinct from old.title then v_changes := v_changes || ('title “' || left(old.title, 60) || '” → “' || left(new.title, 60) || '”'); end if;
  if new.mission is distinct from old.mission then v_changes := v_changes || 'mission'::text; end if;
  if coalesce(new.reward, 0) is distinct from coalesce(old.reward, 0) then v_changes := v_changes || ('price $' || coalesce(old.reward, 0) || ' → $' || coalesce(new.reward, 0)); end if;
  if coalesce(new.done_when, '') is distinct from coalesce(old.done_when, '') then v_changes := v_changes || 'done when'::text; end if;
  if coalesce(new.after_task, '') is distinct from coalesce(old.after_task, '') then v_changes := v_changes || ('after ' || coalesce(nullif(old.after_task, ''), 'nothing') || ' → ' || coalesce(nullif(new.after_task, ''), 'nothing')); end if;
  if new.deliverables is distinct from old.deliverables then v_changes := v_changes || 'deliverables'::text; end if;
  if new.workflow is distinct from old.workflow then v_changes := v_changes || ('workflow ' || old.workflow || ' → ' || new.workflow); end if;
  if new.assignee is distinct from old.assignee then
    v_changes := v_changes || ('person ' || coalesce((select m.name from public.members m where m.team_id = v_team and m.user_id = old.assignee), 'nobody') || ' → ' || coalesce((select m.name from public.members m where m.team_id = v_team and m.user_id = new.assignee), 'nobody'));
  end if;
  if new.status is distinct from old.status then v_changes := v_changes || ('status ' || private.status_name(old.status) || ' → ' || private.status_name(new.status)); end if;
  if cardinality(v_changes) = 0 then return null; end if;
  insert into public.owner_log (team_id, actor, actor_name, kind, text, data) values (v_team, (select auth.uid()), v_who, case when cardinality(v_changes) = 1 and new.status is distinct from old.status then 'status' else 'task' end,
    left(v_who || ' changed ' || v_id || ' · ' || v_title || ': ' || array_to_string(v_changes, ', '), 1000), jsonb_build_object('task', v_id, 'project', new.project_id, 'op', 'update'));
  return null;
end $$;
drop trigger if exists tasks_owner_log on public.tasks;
create constraint trigger tasks_owner_log after insert or update or delete on public.tasks deferrable initially deferred for each row execute function private.log_task_change();

-- Agent sessions (recorded by the agent owner's app as an 'agentSession' event).
create or replace function private.log_agent_session() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_who text := coalesce(private.my_name(new.team_id), 'Someone'); v_agent text; v_min int; v_task text;
begin
  if new.kind <> 'agentSession' or current_setting('tasky.restoring', true) = 'on' then return new; end if;
  v_agent := left(coalesce(nullif(new.data ->> 'agentName', ''), nullif(new.data ->> 'who', ''), 'agent'), 60);
  v_min := greatest(0, coalesce((new.data ->> 'minutes')::numeric, 0))::int;
  v_task := coalesce(new.task_id, '');
  insert into public.owner_log (team_id, actor, actor_name, kind, text, data) values (new.team_id, (select auth.uid()), v_who, 'agent',
    left(v_who || '''s agent (' || v_agent || ') worked' || case when v_task <> '' then ' on ' || v_task else '' end || ' for ' || v_min || ' min', 1000), jsonb_build_object('task', v_task, 'minutes', v_min, 'agent', v_agent));
  return new;
end $$;
drop trigger if exists events_owner_log on public.events;
create trigger events_owner_log after insert on public.events for each row execute function private.log_agent_session();

-- The first time a member joins (when they accept their invitation).
create or replace function private.log_member_join() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  insert into public.owner_log (team_id, actor, actor_name, kind, text, data) values (new.team_id, new.user_id, coalesce(new.name, ''), 'member',
    coalesce(nullif(new.name, ''), 'Someone') || ' joined the team as ' || case new.role when 'owner' then 'Owner' when 'member' then 'Member' else 'Viewer' end, jsonb_build_object('user', new.user_id));
  return new;
end $$;
drop trigger if exists members_owner_log on public.members;
create trigger members_owner_log after insert on public.members for each row execute function private.log_member_join();

-- The "Please read this" guide: the button goes away for whoever clicks "Got it" (members.guide_read), and the team
-- lead sees in the history who opened it.
alter table public.members add column if not exists guide_read boolean not null default false;
create or replace function public.log_guide(p_team uuid, p_done boolean default false) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_member(p_team) then raise exception 'not in this team' using errcode = '42501'; end if;
  if p_done then update public.members m set guide_read = true where m.team_id = p_team and m.user_id = (select auth.uid()); end if;
  perform private.owner_log_add(p_team, 'guide', coalesce(private.my_name(p_team), 'Someone') || case when p_done then ' read “Please read this” (Got it)' else ' opened “Please read this”' end, '{}');
end $$;
revoke all on function public.log_guide(uuid, boolean) from anon, public;
grant execute on function public.log_guide(uuid, boolean) to authenticated;
