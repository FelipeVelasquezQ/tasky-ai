-- Tasky · Team mode · 0014: everyone's live agents, and their time. Runs after 0013. Adds two tables and functions,
-- and changes who reads public.agents and what its activity stores.
--
-- Who sees what (enforced by the database, not the screen):
-- - Team lead: every agent of every person, with task, last action, note and time.
-- - Member: full detail only for their own agents; for the others, only that an agent is on that task and its state
--   ("Leo's agent is on it", the satellite and "needs OK").
-- - Viewer: no agents at all.
-- public.agents keeps only the public part (name, task, state). The detail goes to public.agent_activity: the note the
-- agent wrote with "tasky.mjs note", a summary of the last action ("editing tables.py", "running tests") and the activity
-- trimmed to what its owner shares (0005). Never the text of a prompt, paths outside the project or anything that looks
-- like a key.
-- public.agent_time: active time per session, task and day (each person's app adds it through its function; pauses
-- longer than 5 minutes do not count). The team lead reads it (and each person their own). It does not change pay.

-- ============================================================================
-- public.agents: no Viewers, and its activity holds only the state
-- ============================================================================
drop policy if exists agents_select on public.agents;
create policy agents_select on public.agents for select to authenticated using ((select private.is_writer(team_id)));

create or replace function private.public_activity(p_act jsonb) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare v jsonb := '{}';
begin
  if p_act is null or jsonb_typeof(p_act) <> 'object' then return '{}'; end if;
  if p_act ->> 'state' in ('working', 'waiting', 'paused') then v := v || jsonb_build_object('state', p_act ->> 'state'); end if;
  if p_act ->> 'waiting' in ('permission', 'answer') then v := v || jsonb_build_object('waiting', p_act ->> 'waiting'); end if;
  if jsonb_typeof(p_act -> 'since') = 'number' then v := v || jsonb_build_object('since', p_act -> 'since'); end if;
  if jsonb_typeof(p_act -> 'workingSince') = 'number' then v := v || jsonb_build_object('workingSince', p_act -> 'workingSince'); end if;
  -- The heartbeat (minute of the last signal): keeps the row fresh while the agent is alive.
  if jsonb_typeof(p_act -> 'beat') = 'number' then v := v || jsonb_build_object('beat', p_act -> 'beat'); end if;
  return v;
end $$;
create or replace function private.guard_agent_activity() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.activity := private.public_activity(coalesce(new.activity, '{}'));
  if tg_op = 'UPDATE' then new.updated_at := now(); end if;
  return new;
end $$;
drop trigger if exists agents_share on public.agents;
create trigger agents_share before insert or update on public.agents for each row execute function private.guard_agent_activity();
-- Trim what was already published right away.
update public.agents a set activity = a.activity;

-- ============================================================================
-- A clean line: no keys, no absolute paths, short
-- ============================================================================
create or replace function private.clean_line(p text, p_max integer) returns text
language sql immutable set search_path = '' as $$
  select left(btrim(regexp_replace(regexp_replace(regexp_replace(regexp_replace(coalesce(p, ''),
    '(sk|pk|rk|ghp|gho|github_pat|xox[abp]|AKIA|eyJ)[A-Za-z0-9_\-\.]{8,}', '[hidden]', 'g'),   -- known key formats
    '[A-Za-z0-9_\-+/=]{32,}', '[hidden]', 'g'),                                                 -- anything long that looks like a key
    '(([A-Za-z]:)?[\\/][^\s"''<>|]*[\\/])([^\\/\s"''<>|]+)', '\3', 'g'),                         -- paths: keep only the file name
    '\s+', ' ', 'g')), p_max)
$$;

-- ============================================================================
-- Each agent's detail (for the agent's owner and the team lead)
-- ============================================================================
create table if not exists public.agent_activity (
  team_id uuid not null references public.teams(id) on delete cascade,
  agent_id text not null check (length(agent_id) between 1 and 80),
  owner uuid not null default auth.uid(),
  agent_name text not null default '' check (length(agent_name) <= 80),
  project_id text,
  task_id text,
  note text not null default '' check (length(note) <= 200),
  note_at timestamptz,
  action text not null default '' check (length(action) <= 120),
  activity jsonb not null default '{}' check (pg_column_size(activity) < 8192),
  heartbeat_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (team_id, agent_id)
);
alter table public.agent_activity enable row level security;
revoke all on public.agent_activity from anon, authenticated, public;
grant select, insert, update, delete on public.agent_activity to authenticated;
drop policy if exists agent_activity_select on public.agent_activity;
drop policy if exists agent_activity_insert on public.agent_activity;
drop policy if exists agent_activity_update on public.agent_activity;
drop policy if exists agent_activity_delete on public.agent_activity;
create policy agent_activity_select on public.agent_activity for select to authenticated
  using ((owner = (select auth.uid()) and (select private.is_writer(team_id))) or (select private.is_owner(team_id)));
create policy agent_activity_insert on public.agent_activity for insert to authenticated with check (owner = (select auth.uid()) and (select private.is_writer(team_id)));
create policy agent_activity_update on public.agent_activity for update to authenticated using (owner = (select auth.uid())) with check (owner = (select auth.uid()) and (select private.is_writer(team_id)));
create policy agent_activity_delete on public.agent_activity for delete to authenticated using (owner = (select auth.uid()));
create or replace function private.stamp_agent_activity() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  new.owner := (select auth.uid());
  new.agent_name := private.clean_line(new.agent_name, 80);
  new.note := private.clean_line(new.note, 200);
  new.action := private.clean_line(new.action, 120);
  new.activity := private.share_activity(coalesce(new.activity, '{}'), private.sharing_of(new.team_id, new.owner));
  if new.heartbeat_at is null or new.heartbeat_at > now() + interval '1 minute' then new.heartbeat_at := now(); end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists agent_activity_stamp on public.agent_activity;
create trigger agent_activity_stamp before insert or update on public.agent_activity for each row execute function private.stamp_agent_activity();
alter publication supabase_realtime add table public.agent_activity;

-- ============================================================================
-- Agent time
-- ============================================================================
create table if not exists public.agent_time (
  team_id uuid not null references public.teams(id) on delete cascade,
  owner uuid not null,
  agent_id text not null,
  session text not null check (length(session) between 1 and 200),
  project_id text not null default '',
  task_id text not null default '',
  day date not null default current_date,
  seconds integer not null default 0 check (seconds >= 0),
  updated_at timestamptz not null default now(),
  primary key (team_id, session, task_id, day)
);
create index if not exists agent_time_team_day on public.agent_time (team_id, day);
alter table public.agent_time enable row level security;
revoke all on public.agent_time from anon, authenticated, public;
grant select on public.agent_time to authenticated;
drop policy if exists agent_time_select on public.agent_time;
create policy agent_time_select on public.agent_time for select to authenticated
  using ((owner = (select auth.uid()) and (select private.is_writer(team_id))) or (select private.is_owner(team_id)));

-- Add active time for one of your own agents (at most 5 minutes per call: longer pauses do not count).
create or replace function public.add_agent_time(p_team uuid, p_agent text, p_session text, p_project text, p_task text, p_seconds integer) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_writer(p_team) then raise exception 'you cannot add agent time here' using errcode = '42501'; end if;
  if not exists (select 1 from public.agents a where a.team_id = p_team and a.id = p_agent and a.owner = (select auth.uid())) then raise exception 'not your agent' using errcode = '42501'; end if;
  if coalesce(p_seconds, 0) <= 0 then return; end if;
  insert into public.agent_time (team_id, owner, agent_id, session, project_id, task_id, day, seconds)
  values (p_team, (select auth.uid()), left(p_agent, 80), left(coalesce(p_session, p_agent), 200), left(coalesce(p_project, ''), 40), left(coalesce(p_task, ''), 40), current_date, least(p_seconds, 300))
  on conflict (team_id, session, task_id, day) do update set seconds = public.agent_time.seconds + least(excluded.seconds, 300), updated_at = now();
end $$;
revoke all on function public.add_agent_time(uuid, text, text, text, text, integer) from anon, public;
grant execute on function public.add_agent_time(uuid, text, text, text, text, integer) to authenticated;

-- "Agent time · this week" (team lead only): hours, agents and tasks per person since Monday.
create or replace function public.agent_time_week(p_team uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner sees agent time' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(x order by x ->> 'seconds' desc) from (
    select jsonb_build_object('user', t.owner, 'name', coalesce(m.name, ''), 'seconds', sum(t.seconds), 'agents', count(distinct t.agent_id), 'tasks', count(distinct nullif(t.project_id || '|' || t.task_id, '|'))) as x
    from public.agent_time t left join public.members m on m.team_id = t.team_id and m.user_id = t.owner
    where t.team_id = p_team and t.day >= date_trunc('week', now())::date
    group by t.owner, m.name) y), '[]'::jsonb);
end $$;
revoke all on function public.agent_time_week(uuid) from anon, public;
grant execute on function public.agent_time_week(uuid) to authenticated;

-- Total agent time per task in a project (team lead only).
create or replace function public.agent_time_tasks(p_team uuid, p_project text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner sees agent time' using errcode = '42501'; end if;
  return coalesce((select jsonb_object_agg(task_id, s) from (select t.task_id, sum(t.seconds) s from public.agent_time t where t.team_id = p_team and t.project_id = p_project and t.task_id <> '' group by t.task_id) y), '{}'::jsonb);
end $$;
revoke all on function public.agent_time_tasks(uuid, text) from anon, public;
grant execute on function public.agent_time_tasks(uuid, text) to authenticated;
