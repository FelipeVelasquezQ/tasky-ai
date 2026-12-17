-- Tasky · Team mode · 0021: the team lead's per-member panel. Runs after 0020. Adds a table and three functions.
-- Does not change data.
--
-- Everything comes from data already stored: the ledger, cash outs, the team lead's log (owner_log: who took what,
-- what was approved, what was sent back), agent time (agent_time), suggestions, tasks and their details. The only
-- thing not stored before is time with the app open and active: public.app_time, one row per person per day.
--
-- Who sees what (enforced by the database):
-- - members_overview and member_report: team lead only. A member cannot read anyone's panel, not even their own
--   (their view is still the wallet and My work).
-- - app_time: only the team lead reads it; each person adds their own with add_app_time, which cannot add faster than
--   the clock (each call adds at most the time since the previous one, and never more than 2 minutes).

create table if not exists public.app_time (
  team_id uuid not null references public.teams(id) on delete cascade,
  user_id uuid not null,
  day date not null default current_date,
  seconds integer not null default 0 check (seconds between 0 and 86400),
  first_at timestamptz not null default now(),
  last_at timestamptz not null default now(),
  primary key (team_id, user_id, day)
);
alter table public.app_time enable row level security;
revoke all on public.app_time from anon, authenticated, public;
grant select on public.app_time to authenticated;
drop policy if exists app_time_select on public.app_time;
create policy app_time_select on public.app_time for select to authenticated using ((select private.is_owner(team_id)));

create or replace function public.add_app_time(p_team uuid, p_seconds integer) returns integer
language plpgsql security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v_row public.app_time; v_add integer;
begin
  if v_me is null or not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  v_add := least(greatest(coalesce(p_seconds, 0), 0), 120);
  select * into v_row from public.app_time a where a.team_id = p_team and a.user_id = v_me and a.day = current_date for update;
  if v_row.user_id is not null then
    -- No faster than the clock: at most the time since the last call (with a 5 s margin).
    v_add := least(v_add, greatest(0, floor(extract(epoch from (now() - v_row.last_at)))::integer + 5));
    update public.app_time a set seconds = least(86400, a.seconds + v_add), last_at = now()
      where a.team_id = p_team and a.user_id = v_me and a.day = current_date;
  else
    insert into public.app_time (team_id, user_id, day, seconds) values (p_team, v_me, current_date, v_add);
  end if;
  return v_add;
end $$;
revoke all on function public.add_app_time(uuid, integer) from anon, public;
grant execute on function public.add_app_time(uuid, integer) to authenticated;

-- One row per working person (team lead and members): finished, in progress, in review, money collected, money
-- waiting, and this week's time (agents + app). p_week: when "this week" starts (sent by the app, in the team lead's
-- local time); without it, this week's Monday.
create or replace function public.members_overview(p_team uuid, p_week timestamptz default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_week timestamptz := coalesce(p_week, date_trunc('week', now()));
begin
  if not private.is_owner(p_team) then raise exception 'only the owner sees the team panel' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(x order by x ->> 'name') from (
    select jsonb_build_object(
      'user', m.user_id, 'name', m.name, 'role', m.role,
      'finished', (select count(*) from public.owner_log o where o.team_id = p_team and o.kind = 'approve' and o.data ->> 'user' = m.user_id::text),
      'inProgress', (select count(*) from public.tasks t where t.team_id = p_team and t.assignee = m.user_id and t.status in ('doing', 'needs-you', 'blocked')),
      'inReview', (select count(*) from public.tasks t where t.team_id = p_team and t.assignee = m.user_id and t.status = 'review'),
      'collected', (select coalesce(sum(c.amount), 0) from public.cashouts c where c.team_id = p_team and c.user_id = m.user_id and c.status = 'paid'),
      'waiting', (select coalesce(sum(t.reward), 0) from public.tasks t where t.team_id = p_team and t.assignee = m.user_id and t.status = 'review'),
      'agentSeconds', (select coalesce(sum(a.seconds), 0) from public.agent_time a where a.team_id = p_team and a.owner = m.user_id and a.day >= v_week::date),
      'appSeconds', (select coalesce(sum(a.seconds), 0) from public.app_time a where a.team_id = p_team and a.user_id = m.user_id and a.day >= v_week::date),
      'lastSeen', (select max(a.last_at) from public.app_time a where a.team_id = p_team and a.user_id = m.user_id)
    ) x
    from public.members m where m.team_id = p_team and m.role in ('owner', 'member')) q), '[]'::jsonb);
end $$;
revoke all on function public.members_overview(uuid, timestamptz) from anon, public;
grant execute on function public.members_overview(uuid, timestamptz) to authenticated;

-- One person's panel since p_from (without it, all time).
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
    'money', jsonb_build_object(
      'earned', (select coalesce(sum(l.amount), 0) from public.ledger l where l.team_id = p_team and l.user_id = p_user and l.kind = 'pay' and l.at >= v_from),
      'bonuses', coalesce((select jsonb_agg(jsonb_build_object('at', l.at, 'iron', l.iron, 'crystal', l.crystal, 'gold', l.gold, 'amount', l.amount) order by l.at desc)
        from public.ledger l where l.team_id = p_team and l.user_id = p_user and l.kind = 'bonus' and l.at >= v_from), '[]'::jsonb),
      'collected', (select coalesce(sum(c.amount), 0) from public.cashouts c where c.team_id = p_team and c.user_id = p_user and c.status = 'paid' and c.paid_at >= v_from),
      'balance', coalesce((private.balance(p_team, p_user) ->> 'amount')::integer, 0),
      'asked', (select coalesce(sum(c.amount), 0) from public.cashouts c where c.team_id = p_team and c.user_id = p_user and c.status = 'asked'),
      'waiting', (select coalesce(sum(t.reward), 0) from public.tasks t where t.team_id = p_team and t.assignee = p_user and t.status = 'review')),
    'suggestions', jsonb_build_object(
      'sent', (select count(*) from public.suggestions s where s.team_id = p_team and s.author = p_user and s.created_at >= v_from),
      'tasks', (select count(*) from public.suggestions s where s.team_id = p_team and s.author = p_user and s.created_at >= v_from and s.status = 'accepted'))
  );
end $$;
revoke all on function public.member_report(uuid, uuid, timestamptz) from anon, public;
grant execute on function public.member_report(uuid, uuid, timestamptz) to authenticated;
