-- Tasky · Team mode · 0028: a richer team lead panel, findings, levels and the leaderboard. Runs after 0027.
-- Adds a table, a column and functions; replaces three functions. Does not change data.
--
-- - Findings ("Finding": a bug, a risk or an idea about the code), as one more kind of suggestion, linked to the task
--   they refer to (suggestions.about_task). The team lead sees them together, by member and by task.
-- - Time with the app open and active, also per task (app_task_time): add_app_time receives the task on screen.
-- - member_report (team lead only): also includes deliveries, first-try approvals, rejections, time per task, findings,
--   suggestions, published announcements, and approvals by universe and by workflow.
-- - team_stats (whole team, no money; the team lead also sees earnings): total approvals, by universe and by workflow,
--   and first-try approvals. From this the app computes levels (the level ladder lives in one place in the app code)
--   and the leaderboard.
-- - notify_level: on reaching a new level, a notice to the team lead (once per person and level).
-- - The history used to say "Needs the owner": now "Needs the team lead".

create or replace function private.status_name(p text) returns text
language sql immutable set search_path = '' as $$
  select case p when 'todo' then 'Open' when 'doing' then 'In progress' when 'review' then 'In review' when 'done' then 'Done' when 'needs-you' then 'Needs the team lead' when 'blocked' then 'Blocked' else coalesce(p, '') end
$$;

alter table public.suggestions add column if not exists about_task text not null default '' check (length(about_task) <= 40);
alter table public.suggestions drop constraint if exists suggestions_kind_check;
alter table public.suggestions add constraint suggestions_kind_check check (kind in ('task', 'design', 'idea', 'finding'));

create table if not exists public.app_task_time (
  team_id uuid not null references public.teams(id) on delete cascade,
  user_id uuid not null,
  project_id text not null,
  task_id text not null,
  day date not null default current_date,
  seconds integer not null default 0 check (seconds between 0 and 86400),
  primary key (team_id, user_id, project_id, task_id, day)
);
alter table public.app_task_time enable row level security;
revoke all on public.app_task_time from anon, authenticated, public;
grant select on public.app_task_time to authenticated;
drop policy if exists app_task_time_select on public.app_task_time;
create policy app_task_time_select on public.app_task_time for select to authenticated using ((select private.is_owner(team_id)));

drop function if exists public.add_app_time(uuid, integer);
create or replace function public.add_app_time(p_team uuid, p_seconds integer, p_project text default null, p_task text default null) returns integer
language plpgsql security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v_row public.app_time; v_add integer;
begin
  if v_me is null or not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  v_add := least(greatest(coalesce(p_seconds, 0), 0), 120);
  select * into v_row from public.app_time a where a.team_id = p_team and a.user_id = v_me and a.day = current_date for update;
  if v_row.user_id is not null then
    v_add := least(v_add, greatest(0, floor(extract(epoch from (now() - v_row.last_at)))::integer + 5));
    update public.app_time a set seconds = least(86400, a.seconds + v_add), last_at = now()
      where a.team_id = p_team and a.user_id = v_me and a.day = current_date;
  else
    insert into public.app_time (team_id, user_id, day, seconds) values (p_team, v_me, current_date, v_add);
  end if;
  -- The task on screen (if it exists in the team) gets the same amount.
  if v_add > 0 and p_project is not null and p_task is not null
     and exists (select 1 from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task) then
    insert into public.app_task_time (team_id, user_id, project_id, task_id, day, seconds) values (p_team, v_me, p_project, p_task, current_date, v_add)
      on conflict (team_id, user_id, project_id, task_id, day) do update set seconds = least(86400, public.app_task_time.seconds + excluded.seconds);
  end if;
  return v_add;
end $$;
revoke all on function public.add_app_time(uuid, integer, text, text) from anon, public;
grant execute on function public.add_app_time(uuid, integer, text, text) to authenticated;

create or replace function public.member_report(p_team uuid, p_user uuid, p_from timestamptz default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_from timestamptz := coalesce(p_from, '-infinity'::timestamptz); v_m public.members; v_taken integer; v_approved integer;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner sees the team panel' using errcode = '42501'; end if;
  select * into v_m from public.members m where m.team_id = p_team and m.user_id = p_user;
  if v_m.user_id is null then raise exception 'no such person in this team' using errcode = 'P0002'; end if;
  select count(distinct (o.data ->> 'project') || '|' || (o.data ->> 'task')) into v_taken from public.owner_log o
    where o.team_id = p_team and o.kind = 'take' and o.actor = p_user and o.at >= v_from;
  select count(*) into v_approved from public.owner_log o where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = p_user::text and o.at >= v_from;
  return jsonb_build_object(
    'user', p_user, 'name', v_m.name, 'role', v_m.role, 'joinedAt', v_m.joined_at,
    'lastSeen', (select max(a.last_at) from public.app_time a where a.team_id = p_team and a.user_id = p_user),
    'agentSeconds', (select coalesce(sum(a.seconds), 0) from public.agent_time a where a.team_id = p_team and a.owner = p_user and (p_from is null or a.day >= p_from::date)),
    'appSeconds', (select coalesce(sum(a.seconds), 0) from public.app_time a where a.team_id = p_team and a.user_id = p_user and (p_from is null or a.day >= p_from::date)),
    -- Finished: each approval, with its price and how long it took since the person took the task.
    'finished', coalesce((select jsonb_agg(jsonb_build_object('project', o.data ->> 'project', 'task', o.data ->> 'task',
        'title', coalesce((select t.title from public.tasks t where t.team_id = p_team and t.project_id = o.data ->> 'project' and t.id = o.data ->> 'task'), ''),
        'at', o.at, 'amount', coalesce((o.data ->> 'amount')::integer, 0),
        'takenAt', (select max(k.at) from public.owner_log k where k.team_id = p_team and k.kind = 'take' and k.actor = p_user and k.data ->> 'task' = o.data ->> 'task' and k.data ->> 'project' = o.data ->> 'project' and k.at <= o.at))
        order by o.at desc)
      from public.owner_log o where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = p_user::text and o.at >= v_from), '[]'::jsonb),
    -- Unfinished: the tasks the person has now, since when, the last change and checkbox progress.
    'open', coalesce((select jsonb_agg(jsonb_build_object('project', t.project_id, 'task', t.id, 'title', t.title, 'status', t.status, 'reward', coalesce(t.reward, 0),
        'takenAt', (select max(k.at) from public.owner_log k where k.team_id = p_team and k.kind = 'take' and k.actor = p_user and k.data ->> 'task' = t.id and k.data ->> 'project' = t.project_id),
        'movedAt', greatest(t.updated_at, d.updated_at),
        'steps', coalesce(jsonb_array_length(case when jsonb_typeof(d.details -> 'steps') = 'array' then d.details -> 'steps' end), 0),
        'stepsDone', (select count(*) from jsonb_array_elements_text(case when jsonb_typeof(d.details -> 'steps') = 'array' then d.details -> 'steps' else '[]'::jsonb end) s
                       where coalesce(d.checks -> 'steps', '[]'::jsonb) ? s))
        order by t.updated_at)
      from public.tasks t left join public.task_details d on d.team_id = t.team_id and d.project_id = t.project_id and d.task_id = t.id
      where t.team_id = p_team and t.assignee = p_user and t.status in ('todo', 'doing', 'needs-you', 'blocked')), '[]'::jsonb),
    'review', coalesce((select jsonb_agg(jsonb_build_object('project', t.project_id, 'task', t.id, 'title', t.title, 'reward', coalesce(t.reward, 0), 'since', t.updated_at) order by t.updated_at)
      from public.tasks t where t.team_id = p_team and t.assignee = p_user and t.status = 'review'), '[]'::jsonb),
    'returned', coalesce((select jsonb_agg(jsonb_build_object('kind', o.kind, 'project', o.data ->> 'project', 'task', o.data ->> 'task', 'at', o.at) order by o.at desc)
      from public.owner_log o where o.team_id = p_team and o.kind in ('check', 'reject') and o.data ->> 'user' = p_user::text and o.at >= v_from), '[]'::jsonb),
    'taken', v_taken, 'approved', v_approved,
    -- 0028: deliveries (each move to review), first-try approvals, rejections, time per task, findings, suggestions,
    -- and approvals by universe and by workflow.
    'delivered', coalesce((select jsonb_agg(jsonb_build_object('task', o.data ->> 'task', 'at', o.at) order by o.at desc) from public.owner_log o
      where o.team_id = p_team and o.actor = p_user and o.kind in ('status', 'task') and o.text like '%→ In review%' and o.at >= v_from), '[]'::jsonb),
    'firstTry', (select count(*) from public.owner_log o where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = p_user::text and o.at >= v_from
      and not exists (select 1 from public.owner_log k where k.team_id = p_team and k.kind in ('check', 'reject') and k.data ->> 'user' = p_user::text and k.data ->> 'task' = o.data ->> 'task' and k.data ->> 'project' = o.data ->> 'project' and k.at < o.at)),
    'rejected', (select count(*) from public.owner_log o where o.team_id = p_team and o.kind = 'reject' and o.data ->> 'user' = p_user::text and o.at >= v_from),
    'tasksTime', coalesce((select jsonb_agg(x order by (x ->> 'agent')::int + (x ->> 'app')::int desc) from (
        select jsonb_build_object('project', k.project_id, 'task', k.task_id, 'agent', sum(k.agent)::int, 'app', sum(k.app)::int) x from (
          select a.project_id, a.task_id, a.seconds as agent, 0 as app from public.agent_time a where a.team_id = p_team and a.owner = p_user and a.task_id <> '' and (p_from is null or a.day >= p_from::date)
          union all
          select a.project_id, a.task_id, 0, a.seconds from public.app_task_time a where a.team_id = p_team and a.user_id = p_user and (p_from is null or a.day >= p_from::date)
        ) k group by k.project_id, k.task_id) q), '[]'::jsonb),
    'findings', coalesce((select jsonb_agg(jsonb_build_object('title', s.title, 'body', s.body, 'task', nullif(s.about_task, ''), 'at', s.created_at, 'status', s.status) order by s.created_at desc)
      from public.suggestions s where s.team_id = p_team and s.author = p_user and s.kind = 'finding' and s.created_at >= v_from), '[]'::jsonb),
    'suggestionsList', coalesce((select jsonb_agg(jsonb_build_object('title', s.title, 'kind', s.kind, 'status', s.status, 'task', s.task_id, 'at', s.created_at) order by s.created_at desc)
      from public.suggestions s where s.team_id = p_team and s.author = p_user and s.kind <> 'finding' and s.created_at >= v_from), '[]'::jsonb),
    'byUniverse', coalesce((select jsonb_object_agg(u, n) from (select coalesce(nullif(w.universe, ''), 'Main') u, count(*) n from public.owner_log o
        join public.tasks t on t.team_id = o.team_id and t.project_id = o.data ->> 'project' and t.id = o.data ->> 'task'
        left join public.workflows w on w.team_id = t.team_id and w.project_id = t.project_id and w.id = t.workflow
        where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = p_user::text and o.at >= v_from group by 1) z), '{}'::jsonb),
    'byWorkflow', coalesce((select jsonb_object_agg(wf, n) from (select coalesce(w.name, t.workflow) wf, count(*) n from public.owner_log o
        join public.tasks t on t.team_id = o.team_id and t.project_id = o.data ->> 'project' and t.id = o.data ->> 'task'
        left join public.workflows w on w.team_id = t.team_id and w.project_id = t.project_id and w.id = t.workflow
        where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = p_user::text and o.at >= v_from group by 1) z), '{}'::jsonb),
    'money', jsonb_build_object(
      'earned', (select coalesce(sum(l.amount), 0) from public.ledger l where l.team_id = p_team and l.user_id = p_user and l.kind = 'pay' and l.at >= v_from),
      'bonuses', coalesce((select jsonb_agg(jsonb_build_object('at', l.at, 'iron', l.iron, 'crystal', l.crystal, 'gold', l.gold, 'amount', l.amount) order by l.at desc)
        from public.ledger l where l.team_id = p_team and l.user_id = p_user and l.kind = 'bonus' and l.at >= v_from), '[]'::jsonb),
      'collected', (select coalesce(sum(c.amount), 0) from public.cashouts c where c.team_id = p_team and c.user_id = p_user and c.status = 'paid' and c.paid_at >= v_from),
      'balance', coalesce((private.balance(p_team, p_user) ->> 'amount')::integer, 0),
      'asked', (select coalesce(sum(c.amount), 0) from public.cashouts c where c.team_id = p_team and c.user_id = p_user and c.status = 'asked'),
      'waiting', (select coalesce(sum(t.reward), 0) from public.tasks t where t.team_id = p_team and t.assignee = p_user and t.status = 'review')),
    'announcements', (select count(*) from public.announcements a where a.team_id = p_team and a.author = p_user and a.created_at >= v_from),
    'suggestions', jsonb_build_object(
      'sent', (select count(*) from public.suggestions s where s.team_id = p_team and s.author = p_user and s.kind <> 'finding' and s.created_at >= v_from),
      'tasks', (select count(*) from public.suggestions s where s.team_id = p_team and s.author = p_user and s.created_at >= v_from and s.status = 'accepted'))
  );
end $$;
revoke all on function public.member_report(uuid, uuid, timestamptz) from anon, public;
grant execute on function public.member_report(uuid, uuid, timestamptz) to authenticated;

create or replace function public.team_stats(p_team uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_owner boolean;
begin
  if not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  v_owner := private.is_owner(p_team);
  return coalesce((select jsonb_agg(x order by (x ->> 'approved')::int desc, x ->> 'name') from (
    select jsonb_build_object(
      'user', m.user_id, 'name', m.name, 'role', m.role,
      'approved', (select count(*) from public.owner_log o where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = m.user_id::text),
      'firstTry', (select count(*) from public.owner_log o where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = m.user_id::text
        and not exists (select 1 from public.owner_log k where k.team_id = p_team and k.kind in ('check', 'reject') and k.data ->> 'user' = m.user_id::text and k.data ->> 'task' = o.data ->> 'task' and k.data ->> 'project' = o.data ->> 'project' and k.at < o.at)),
      'byUniverse', coalesce((select jsonb_object_agg(u, n) from (select coalesce(nullif(w.universe, ''), 'Main') u, count(*) n from public.owner_log o
          join public.tasks t on t.team_id = o.team_id and t.project_id = o.data ->> 'project' and t.id = o.data ->> 'task'
          left join public.workflows w on w.team_id = t.team_id and w.project_id = t.project_id and w.id = t.workflow
          where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = m.user_id::text group by 1) z), '{}'::jsonb),
      'byWorkflow', coalesce((select jsonb_object_agg(wf, n) from (select coalesce(w.name, t.workflow) wf, count(*) n from public.owner_log o
          join public.tasks t on t.team_id = o.team_id and t.project_id = o.data ->> 'project' and t.id = o.data ->> 'task'
          left join public.workflows w on w.team_id = t.team_id and w.project_id = t.project_id and w.id = t.workflow
          where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = m.user_id::text group by 1) z), '{}'::jsonb)
    ) || case when v_owner then jsonb_build_object('earned', (select coalesce(sum(l.amount), 0) from public.ledger l where l.team_id = p_team and l.user_id = m.user_id and l.kind in ('pay', 'bonus'))) else '{}'::jsonb end x
    from public.members m where m.team_id = p_team and m.role in ('owner', 'member')) q), '[]'::jsonb);
end $$;
revoke all on function public.team_stats(uuid) from anon, public;
grant execute on function public.team_stats(uuid) to authenticated;

create or replace function public.notify_level(p_team uuid, p_level text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v_name text; v_body text; o record;
begin
  if v_me is null or not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  v_name := coalesce(private.my_name(p_team), 'Someone');
  v_body := left(v_name || ' reached ' || left(btrim(coalesce(p_level, '')), 60), 300);
  if exists (select 1 from public.notifications n where n.team_id = p_team and n.kind = 'level' and n.actor = v_me and n.body = v_body) then return false; end if;
  for o in select m.user_id from public.members m where m.team_id = p_team and m.role = 'owner' and m.user_id <> v_me loop
    insert into public.notifications (team_id, user_id, kind, actor, actor_name, body) values (p_team, o.user_id, 'level', v_me, v_name, v_body);
  end loop;
  return true;
end $$;
revoke all on function public.notify_level(uuid, text) from anon, public;
grant execute on function public.notify_level(uuid, text) to authenticated;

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
  return jsonb_build_object('version', 28, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;
