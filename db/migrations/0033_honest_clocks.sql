-- 0033 · Time counters that follow the clock, and tasks that leave a person who becomes a Viewer.
-- Safe to run on the real project, and safe to run twice: no data is deleted.
--
-- From the 2026-12 audit:
-- C1 · add_app_time let every call add up to 5 seconds more than the time since the previous call. Calling it every
--      second counted six seconds per second. Now a call adds at most the whole seconds since the previous one. The app
--      sends once a minute, so an honest client loses under a second per minute to timer jitter.
-- C2 · add_agent_time had no clock at all: any number of calls of 300 seconds each were accepted. Now an agent cannot
--      log more time in a day than the wall-clock time since its first log of that day, plus five minutes (the longest
--      gap the app counts before its first send). Parallel tasks of one agent are not real, so the bound is per agent.
-- C3 · The "agent worked N min" line of the team lead's history trusted any number from the client, and a value that
--      was not a number made the event insert fail. Now it reads only plain numbers and caps them at one day.
-- C4 · Turning a member into a Viewer left their tasks "In progress" with someone who can no longer work on them.
--      Now those tasks go back to Open (the trigger from 0031 resets the status when the assignee is cleared). Tasks
--      "In review" keep their person, so the team lead can still approve or reject the work that was handed in.
-- tasky_schema reports version 33 and checks for 0032 and 0033, so the app tells the team lead what to apply.

-- ============================================================================ C1 · app time
create or replace function public.add_app_time(p_team uuid, p_seconds integer, p_project text default null, p_task text default null) returns integer
language plpgsql security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v_row public.app_time; v_add integer;
begin
  if v_me is null or not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  v_add := least(greatest(coalesce(p_seconds, 0), 0), 120);
  select * into v_row from public.app_time a where a.team_id = p_team and a.user_id = v_me and a.day = current_date for update;
  if v_row.user_id is not null then
    -- No grace on top of the clock: a grace added per call would grow with the number of calls.
    v_add := least(v_add, greatest(0, floor(extract(epoch from (now() - v_row.last_at)))::integer));
    update public.app_time a set seconds = least(86400, a.seconds + v_add), last_at = now()
      where a.team_id = p_team and a.user_id = v_me and a.day = current_date;
  else
    insert into public.app_time (team_id, user_id, day, seconds) values (p_team, v_me, current_date, v_add);
  end if;
  -- The task on screen (if it belongs to the team) gets the same seconds.
  if v_add > 0 and p_project is not null and p_task is not null
     and exists (select 1 from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task) then
    insert into public.app_task_time (team_id, user_id, project_id, task_id, day, seconds) values (p_team, v_me, p_project, p_task, current_date, v_add)
      on conflict (team_id, user_id, project_id, task_id, day) do update set seconds = least(86400, public.app_task_time.seconds + excluded.seconds);
  end if;
  return v_add;
end $$;
revoke all on function public.add_app_time(uuid, integer, text, text) from anon, public;
grant execute on function public.add_app_time(uuid, integer, text, text) to authenticated;

-- ============================================================================ C2 · agent time
-- When each row started. Rows that already exist count from the start of their day, so nothing logged before this
-- migration is lost or blocked.
alter table public.agent_time add column if not exists started_at timestamptz;
update public.agent_time set started_at = day::timestamptz where started_at is null;
alter table public.agent_time alter column started_at set default now();
alter table public.agent_time alter column started_at set not null;
create index if not exists agent_time_agent_day on public.agent_time (team_id, owner, agent_id, day);

create or replace function public.add_agent_time(p_team uuid, p_agent text, p_session text, p_project text, p_task text, p_seconds integer) returns void
language plpgsql security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v_agent text := left(p_agent, 80); v_add integer; v_start timestamptz; v_used integer;
begin
  if not private.is_writer(p_team) then raise exception 'you cannot add agent time here' using errcode = '42501'; end if;
  if not exists (select 1 from public.agents a where a.team_id = p_team and a.id = p_agent and a.owner = v_me) then raise exception 'not your agent' using errcode = '42501'; end if;
  v_add := least(coalesce(p_seconds, 0), 300);
  if v_add <= 0 then return; end if;
  -- Serialize the calls of one agent, so two at once cannot both spend the same room.
  perform pg_advisory_xact_lock(hashtextextended(p_team::text || '|' || v_agent, 0));
  select min(a.started_at), coalesce(sum(a.seconds), 0) into v_start, v_used from public.agent_time a
    where a.team_id = p_team and a.owner = v_me and a.agent_id = v_agent and a.day = current_date;
  v_add := least(v_add, greatest(0, floor(extract(epoch from (now() - coalesce(v_start, now()))))::integer + 300 - v_used));
  if v_add <= 0 then return; end if;
  insert into public.agent_time (team_id, owner, agent_id, session, project_id, task_id, day, seconds)
  values (p_team, v_me, v_agent, left(coalesce(p_session, p_agent), 200), left(coalesce(p_project, ''), 40), left(coalesce(p_task, ''), 40), current_date, v_add)
  on conflict (team_id, session, task_id, day) do update set seconds = public.agent_time.seconds + excluded.seconds, updated_at = now();
end $$;
revoke all on function public.add_agent_time(uuid, text, text, text, text, integer) from anon, public;
grant execute on function public.add_agent_time(uuid, text, text, text, text, integer) to authenticated;

-- ============================================================================ C3 · agent sessions in the history
create or replace function private.log_agent_session() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_who text := coalesce(private.my_name(new.team_id), 'Someone'); v_agent text; v_min int; v_task text; v_raw text;
begin
  if new.kind <> 'agentSession' or current_setting('tasky.restoring', true) = 'on' then return new; end if;
  v_agent := left(coalesce(nullif(new.data ->> 'agentName', ''), nullif(new.data ->> 'who', ''), 'agent'), 60);
  v_raw := new.data ->> 'minutes';
  v_min := case when v_raw ~ '^\d{1,9}(\.\d+)?$' then least(round(v_raw::numeric), 1440)::int else 0 end;
  v_task := coalesce(new.task_id, '');
  insert into public.owner_log (team_id, actor, actor_name, kind, text, data) values (new.team_id, (select auth.uid()), v_who, 'agent',
    left(v_who || '''s agent (' || v_agent || ') worked' || case when v_task <> '' then ' on ' || v_task else '' end || ' for ' || v_min || ' min', 1000), jsonb_build_object('task', v_task, 'minutes', v_min, 'agent', v_agent));
  return new;
end $$;
revoke all on function private.log_agent_session() from anon, authenticated, public;

-- ============================================================================ C4 · demoted to Viewer
create or replace function public.set_member_role(p_team uuid, p_user uuid, p_role text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can change roles' using errcode = '42501'; end if;
  if p_user = (select auth.uid()) then raise exception 'you cannot change your own role' using errcode = '42501'; end if;
  if p_role not in ('owner', 'member', 'viewer') then raise exception 'unknown role' using errcode = '22023'; end if;
  update public.members set role = p_role where team_id = p_team and user_id = p_user;
  if p_role = 'viewer' then
    update public.tasks t set assignee = null where t.team_id = p_team and t.assignee = p_user and t.status in ('todo', 'doing');
  end if;
end $$;
revoke all on function public.set_member_role(uuid, uuid, text) from anon, public;
grant execute on function public.set_member_role(uuid, uuid, text) to authenticated;

-- One time: people who are already Viewers and still hold open work.
update public.tasks t set assignee = null
  from public.members m
  where m.team_id = t.team_id and m.user_id = t.assignee and m.role = 'viewer' and t.status in ('todo', 'doing');

-- ============================================================================ Schema check
-- The same as in 0031, plus 0032 (the three-argument duel_tap) and 0033 (agent_time.started_at).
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
  if to_regclass('private.view_salts') is null then v_missing := v_missing || '0031'; end if;
  if to_regprocedure('public.duel_tap(uuid,uuid,integer)') is null then v_missing := v_missing || '0032'; end if;
  execute col_ok into ok using 'agent_time', 'started_at'; if not ok then v_missing := v_missing || '0033'; end if;
  return jsonb_build_object('version', 33, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;
