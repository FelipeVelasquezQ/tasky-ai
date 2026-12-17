-- Tasky · Team mode · 0029: the bonus wheel and the "Star catch" duels. Runs after 0028. Adds tables and functions;
-- replaces review_task and bonus_left. Does not touch data.
--
-- Bonus wheel (replaces the automatic bonus):
-- - Every 4 approved tasks, review_task leaves a spin ready in public.bonus_spins, with the prize ALREADY chosen by the
--   server (60 % Iron, 30 % Crystal, 10 % Gold) and reserved from the project's bonus pool. The person sees a golden
--   gift; when it is opened, spin_bonus marks it spun and records it in the ledger (kind 'bonus'). The wheel only
--   shows the result. It cannot be spun again: spin_bonus always returns the same result.
--
-- Duels (team only; a Viewer neither plays nor sees the ranking):
-- - public.duels: one invitation, 3 rounds. In each round the server sets when the star appears (go_at, a random
--   delay). duel_tap records the SERVER time of each tap: tapping before go_at loses the round; otherwise whoever
--   taps first wins. Whoever wins 2 rounds wins the duel.
-- - Each pair plays once a day (unique index per pair and day).
-- - duel_week(p_team): the wins of the week. duel_week_close: when a week closes, one bonus wheel spin for the
--   winner (once per week).
-- - public.team_settings: the team lead turns the duels or the prize off.

create table if not exists public.team_settings (
  team_id uuid primary key references public.teams(id) on delete cascade,
  duels_on boolean not null default true,
  duel_prize_on boolean not null default true
);
alter table public.team_settings enable row level security;
revoke all on public.team_settings from anon, authenticated, public;
grant select on public.team_settings to authenticated;
drop policy if exists team_settings_select on public.team_settings;
create policy team_settings_select on public.team_settings for select to authenticated using ((select private.is_writer(team_id)));
create or replace function public.set_team_settings(p_team uuid, p_duels boolean default null, p_prize boolean default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v public.team_settings;
begin
  if not private.is_owner(p_team) then raise exception 'only the team lead changes this' using errcode = '42501'; end if;
  insert into public.team_settings (team_id) values (p_team) on conflict (team_id) do nothing;
  update public.team_settings s set duels_on = coalesce(p_duels, s.duels_on), duel_prize_on = coalesce(p_prize, s.duel_prize_on) where s.team_id = p_team returning * into v;
  return jsonb_build_object('duels', v.duels_on, 'prize', v.duel_prize_on);
end $$;
revoke all on function public.set_team_settings(uuid, boolean, boolean) from anon, public;
grant execute on function public.set_team_settings(uuid, boolean, boolean) to authenticated;
create or replace function private.duels_on(p_team uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select s.duels_on from public.team_settings s where s.team_id = p_team), true)
$$;

-- ============================================================================ The bonus wheel
create table if not exists public.bonus_spins (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  project_id text not null default '',
  user_id uuid not null,
  source text not null default 'tasks' check (source in ('tasks', 'duel')),
  task_id text,
  material text not null check (material in ('iron', 'crystal', 'gold')),
  amount integer not null check (amount > 0),
  status text not null default 'ready' check (status in ('ready', 'spun')),
  created_at timestamptz not null default now(),
  spun_at timestamptz
);
alter table public.bonus_spins enable row level security;
revoke all on public.bonus_spins from anon, authenticated, public;
grant select on public.bonus_spins to authenticated;
drop policy if exists bonus_spins_select on public.bonus_spins;
create policy bonus_spins_select on public.bonus_spins for select to authenticated using (user_id = (select auth.uid()) or (select private.is_owner(team_id)));
alter publication supabase_realtime add table public.bonus_spins;

-- What is left in the pool also subtracts the spins still waiting (they are already reserved).
create or replace function private.bonus_left(p_team uuid, p_project text) returns integer
language sql stable security definer set search_path = '' as $$
  select coalesce((select b.bonus_pool from public.budgets b where b.team_id = p_team and b.project_id = p_project), 60)
    - coalesce((select sum(l.amount) from public.ledger l where l.team_id = p_team and l.project_id = p_project and l.kind = 'bonus'), 0)::int
    - coalesce((select sum(s.amount) from public.bonus_spins s where s.team_id = p_team and s.project_id = p_project and s.status = 'ready'), 0)::int
$$;
revoke all on function private.bonus_left(uuid, text) from anon, authenticated, public;

create or replace function public.spin_bonus(p_team uuid, p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v public.bonus_spins; v_name text;
begin
  select * into v from public.bonus_spins s where s.team_id = p_team and s.id = p_id for update;
  if v.id is null or v.user_id is distinct from (select auth.uid()) then raise exception 'no such gift' using errcode = 'P0002'; end if;
  if v.status = 'ready' then
    v_name := coalesce(private.my_name(p_team), '');
    insert into public.ledger (team_id, project_id, user_id, user_name, kind, task_id, iron, crystal, gold, amount, note, created_by)
      values (p_team, v.project_id, v.user_id, v_name, 'bonus', v.task_id,
        case when v.material = 'iron' then 1 else 0 end, case when v.material = 'crystal' then 1 else 0 end, case when v.material = 'gold' then 1 else 0 end, v.amount,
        case when v.source = 'duel' then 'Duel of the week: the wheel' else 'Bonus wheel' end, v.user_id);
    update public.bonus_spins s set status = 'spun', spun_at = now() where s.id = v.id returning * into v;
  end if;
  return jsonb_build_object('id', v.id, 'material', v.material, 'amount', v.amount, 'spunAt', v.spun_at, 'source', v.source);
end $$;
revoke all on function public.spin_bonus(uuid, uuid) from anon, public;
grant execute on function public.spin_bonus(uuid, uuid) to authenticated;

create or replace function public.review_task(p_team uuid, p_project text, p_task text, p_decision text, p_note text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_task public.tasks; v_who text; v_reward int; v_budget jsonb; v_count int; v_roll double precision;
  v_mat text; v_val int; v_left int; v_bonus jsonb := null;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner reviews' using errcode = '42501'; end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task for update;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if v_task.status <> 'review' then raise exception 'this task is not waiting for review' using errcode = '42501'; end if;
  -- 0018: one person's payment and bonus are handled one at a time (two approvals at once neither lose nor duplicate
  -- the bonus).
  if v_task.assignee is not null then perform private.lock_person(p_team, v_task.assignee); end if;
  v_who := coalesce((select m.name from public.members m where m.team_id = p_team and m.user_id = v_task.assignee), 'someone');
  v_reward := coalesce(v_task.reward, 0);
  if p_decision = 'approve' then
    if v_reward > 0 and v_task.assignee is not null then
      -- The payment moves from Committed to Paid: Free does not change, but if it is already negative, approval
      -- is refused.
      v_budget := private.budget_of(p_team, p_project);
      if (v_budget ->> 'set')::boolean and (v_budget ->> 'free')::int < 0 then
        raise exception 'the budget would go below zero: raise the budget first (Free is $%)', (v_budget ->> 'free') using errcode = '42501';
      end if;
    end if;
    perform set_config('tasky.approving', 'on', true);
    update public.tasks t set status = 'done', back_comment = '' where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform set_config('tasky.approving', 'off', true);
    perform private.owner_log_add(p_team, 'approve', 'You approved ' || v_task.id || ' · ' || v_task.title || ' (' || v_who || ')' || case when v_reward > 0 then ' · paid $' || v_reward else '' end,
      jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee, 'amount', v_reward));
    -- 0018: a task is paid only once, even if it is reopened and approved again.
    if v_reward > 0 and v_task.assignee is not null and exists (select 1 from public.ledger l where l.team_id = p_team and l.project_id = p_project and l.task_id = v_task.id and l.kind = 'pay') then
      perform private.owner_log_add(p_team, 'approve', v_task.id || ' was already paid once: no second payment', jsonb_build_object('project', p_project, 'task', p_task));
      v_reward := 0;
    end if;
    if v_reward > 0 and v_task.assignee is not null then
      insert into public.ledger (team_id, project_id, user_id, user_name, kind, task_id, task_title, iron, crystal, amount, created_by)
        values (p_team, p_project, v_task.assignee, v_who, 'pay', v_task.id, left(v_task.title, 200), v_reward / 5, v_reward / 5 * 2, v_reward, (select auth.uid()));
      -- Every 4 approved tasks, a random bonus from the project's pool
      select count(*) into v_count from public.ledger l where l.team_id = p_team and l.user_id = v_task.assignee and l.kind = 'pay';
      if v_count % 4 = 0 then
        v_roll := random();
        if v_roll < 0.6 then v_mat := 'iron'; v_val := 1; elsif v_roll < 0.9 then v_mat := 'crystal'; v_val := 2; else v_mat := 'gold'; v_val := 5; end if;
        v_left := private.bonus_left(p_team, p_project);
        if v_left >= v_val then
          -- 0029: the server picks the prize now; the person discovers it by spinning the wheel (and is paid then).
          insert into public.bonus_spins (team_id, project_id, user_id, source, task_id, material, amount)
            values (p_team, p_project, v_task.assignee, 'tasks', v_task.id, v_mat, v_val);
          v_bonus := jsonb_build_object('ready', true);
          insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
            values (p_team, v_task.assignee, 'bonus', p_project, v_task.id, (select auth.uid()), coalesce(private.my_name(p_team), ''), 'Bonus ready: open your gift and spin the wheel');
        else
          insert into public.ledger (team_id, project_id, user_id, user_name, kind, task_id, task_title, note, created_by)
            values (p_team, p_project, v_task.assignee, v_who, 'bonus_empty', v_task.id, left(v_task.title, 200), 'The bonus pool is empty', (select auth.uid()));
          v_bonus := jsonb_build_object('empty', true);
        end if;
      end if;
    end if;
  elsif p_decision = 'check' then
    if coalesce(btrim(p_note), '') = '' then raise exception 'write what to check' using errcode = '22023'; end if;
    update public.tasks t set status = 'doing', back_comment = left(btrim(p_note), 2000) where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform private.owner_log_add(p_team, 'check', 'You asked ' || v_who || ' to check ' || v_task.id || ' · ' || v_task.title, jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee));
  elsif p_decision = 'reject' then
    update public.tasks t set status = 'todo', assignee = null, back_comment = left(coalesce(btrim(p_note), ''), 2000), review_note = '' where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform private.owner_log_add(p_team, 'reject', 'You rejected ' || v_task.id || ' · ' || v_task.title || ' (' || v_who || ')', jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee));
    if v_task.assignee is not null then
      insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
        values (p_team, v_task.assignee, 'rejected', p_project, v_task.id, (select auth.uid()), coalesce(private.my_name(p_team), ''), left(coalesce(btrim(p_note), ''), 300));
    end if;
  else
    raise exception 'unknown decision' using errcode = '22023';
  end if;
  return jsonb_build_object('task', p_task, 'decision', p_decision, 'paid', case when p_decision = 'approve' then v_reward else 0 end, 'bonus', v_bonus);
end $$;
revoke all on function public.review_task(uuid, text, text, text, text) from anon, public;
grant execute on function public.review_task(uuid, text, text, text, text) to authenticated;

-- ============================================================================ Duels
create table if not exists public.duels (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  a uuid not null,
  b uuid not null,
  a_name text not null default '',
  b_name text not null default '',
  day date not null default current_date,
  status text not null default 'invited' check (status in ('invited', 'playing', 'done', 'declined')),
  round integer not null default 0,
  go_at timestamptz,
  a_at timestamptz,
  b_at timestamptz,
  a_score integer not null default 0,
  b_score integer not null default 0,
  rounds jsonb not null default '[]',
  winner uuid,
  created_at timestamptz not null default now(),
  check (a <> b)
);
create unique index if not exists duels_once_a_day on public.duels (team_id, least(a, b), greatest(a, b), day) where status <> 'declined';
alter table public.duels enable row level security;
revoke all on public.duels from anon, authenticated, public;
grant select on public.duels to authenticated;
drop policy if exists duels_select on public.duels;
create policy duels_select on public.duels for select to authenticated using ((select private.is_writer(team_id)));
alter publication supabase_realtime add table public.duels;

create or replace function public.duel_invite(p_team uuid, p_other uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v public.duels;
begin
  if v_me is null or not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  if not private.duels_on(p_team) then raise exception 'duels are off in this team' using errcode = '42501'; end if;
  if p_other is null or p_other = v_me or not exists (select 1 from public.members m where m.team_id = p_team and m.user_id = p_other and m.role in ('owner', 'member')) then
    raise exception 'you can only duel someone in the team' using errcode = '22023'; end if;
  if exists (select 1 from public.duels d where d.team_id = p_team and least(d.a, d.b) = least(v_me, p_other) and greatest(d.a, d.b) = greatest(v_me, p_other) and d.day = current_date and d.status <> 'declined') then
    raise exception 'you already played with this person today' using errcode = '42501'; end if;
  insert into public.duels (team_id, a, b, a_name, b_name) values (p_team, v_me, p_other, coalesce(private.my_name(p_team), ''), coalesce((select m.name from public.members m where m.team_id = p_team and m.user_id = p_other), ''))
    returning * into v;
  return to_jsonb(v);
end $$;
revoke all on function public.duel_invite(uuid, uuid) from anon, public;
grant execute on function public.duel_invite(uuid, uuid) to authenticated;

-- The next round: the star appears after a random delay chosen by the server (2 to 5 s, plus the pause).
create or replace function private.duel_next_round(p_id uuid, p_pause interval) returns void
language sql security definer set search_path = '' as $$
  update public.duels d set round = d.round + 1, a_at = null, b_at = null, go_at = now() + p_pause + make_interval(secs => 2 + random() * 3) where d.id = p_id
$$;
revoke all on function private.duel_next_round(uuid, interval) from anon, authenticated, public;

create or replace function public.duel_answer(p_team uuid, p_id uuid, p_accept boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v public.duels;
begin
  select * into v from public.duels d where d.team_id = p_team and d.id = p_id for update;
  if v.id is null or v.b is distinct from (select auth.uid()) then raise exception 'no such duel' using errcode = 'P0002'; end if;
  if v.status <> 'invited' then return to_jsonb(v); end if;
  if not coalesce(p_accept, false) then update public.duels d set status = 'declined' where d.id = v.id returning * into v; return to_jsonb(v); end if;
  update public.duels d set status = 'playing' where d.id = v.id;
  perform private.duel_next_round(v.id, interval '1 second');
  select * into v from public.duels d where d.id = p_id;
  return to_jsonb(v);
end $$;
revoke all on function public.duel_answer(uuid, uuid, boolean) from anon, public;
grant execute on function public.duel_answer(uuid, uuid, boolean) to authenticated;

-- A tap: the time is the server's. Tapping before the star loses the round; after it, the first tap wins.
create or replace function public.duel_tap(p_team uuid, p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v public.duels; v_win uuid; v_early boolean;
begin
  select * into v from public.duels d where d.team_id = p_team and d.id = p_id for update;
  if v.id is null or (v_me is distinct from v.a and v_me is distinct from v.b) then raise exception 'no such duel' using errcode = 'P0002'; end if;
  if v.status <> 'playing' or v.go_at is null then return to_jsonb(v); end if;
  if (v_me = v.a and v.a_at is not null) or (v_me = v.b and v.b_at is not null) then return to_jsonb(v); end if;
  v_early := now() < v.go_at;
  v_win := case when v_early then (case when v_me = v.a then v.b else v.a end) else v_me end;
  if v_me = v.a then update public.duels d set a_at = now() where d.id = v.id; else update public.duels d set b_at = now() where d.id = v.id; end if;
  update public.duels d set
    a_score = d.a_score + case when v_win = d.a then 1 else 0 end,
    b_score = d.b_score + case when v_win = d.b then 1 else 0 end,
    rounds = d.rounds || jsonb_build_array(jsonb_build_object('round', d.round, 'winner', v_win, 'early', v_early, 'by', v_me))
    where d.id = v.id returning * into v;
  if v.a_score >= 2 or v.b_score >= 2 or v.round >= 3 then
    update public.duels d set status = 'done', go_at = null, winner = case when d.a_score > d.b_score then d.a when d.b_score > d.a_score then d.b else null end where d.id = v.id returning * into v;
  else
    perform private.duel_next_round(v.id, interval '1.5 seconds');
    select * into v from public.duels d where d.id = p_id;
  end if;
  return to_jsonb(v) || jsonb_build_object('now', now());
end $$;
revoke all on function public.duel_tap(uuid, uuid) from anon, public;
grant execute on function public.duel_tap(uuid, uuid) to authenticated;

-- The server time, so every browser shows the star at the right moment.
create or replace function public.duel_clock() returns timestamptz
language sql stable security definer set search_path = '' as $$ select now() $$;
revoke all on function public.duel_clock() from anon, public;
grant execute on function public.duel_clock() to authenticated;

create or replace function public.duel_week(p_team uuid, p_week timestamptz default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_from date := coalesce(p_week, date_trunc('week', now()))::date;
begin
  if not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('user', m.user_id, 'name', m.name, 'wins', w.n, 'played', p.n) order by w.n desc, m.name)
    from public.members m
    cross join lateral (select count(*) n from public.duels d where d.team_id = p_team and d.status = 'done' and d.winner = m.user_id and d.day >= v_from and d.day < v_from + 7) w
    cross join lateral (select count(*) n from public.duels d where d.team_id = p_team and d.status = 'done' and (d.a = m.user_id or d.b = m.user_id) and d.day >= v_from and d.day < v_from + 7) p
    where m.team_id = p_team and m.role in ('owner', 'member') and p.n > 0), '[]'::jsonb);
end $$;
revoke all on function public.duel_week(uuid, timestamptz) from anon, public;
grant execute on function public.duel_week(uuid, timestamptz) to authenticated;

-- When the week closes: one spin for the winner of the previous week (once; on a tie, nobody).
create table if not exists public.duel_awards (
  team_id uuid not null references public.teams(id) on delete cascade,
  week date not null,
  user_id uuid,
  primary key (team_id, week)
);
alter table public.duel_awards enable row level security;
revoke all on public.duel_awards from anon, authenticated, public;
create or replace function public.duel_week_close(p_team uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_week date := (date_trunc('week', now()) - interval '7 days')::date; v_top uuid; v_n int; v_second int; v_project text;
begin
  if not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  if exists (select 1 from public.duel_awards a where a.team_id = p_team and a.week = v_week) then return jsonb_build_object('done', true); end if;
  select d.winner, count(*) into v_top, v_n from public.duels d where d.team_id = p_team and d.status = 'done' and d.winner is not null and d.day >= v_week and d.day < v_week + 7 group by d.winner order by count(*) desc limit 1;
  select count(*) into v_second from (select d.winner from public.duels d where d.team_id = p_team and d.status = 'done' and d.winner is not null and d.day >= v_week and d.day < v_week + 7 group by d.winner having count(*) = v_n) z;
  insert into public.duel_awards (team_id, week, user_id) values (p_team, v_week, case when v_second = 1 then v_top else null end);
  if v_top is null or v_second <> 1 or not coalesce((select s.duel_prize_on from public.team_settings s where s.team_id = p_team), true) then return jsonb_build_object('done', true, 'winner', null); end if;
  select p.id into v_project from public.projects p where p.team_id = p_team and not coalesce(p.archived, false) order by p.created_at limit 1;
  insert into public.bonus_spins (team_id, project_id, user_id, source, material, amount)
    select p_team, coalesce(v_project, ''), v_top, 'duel', m, v from (select case when r < 0.6 then 'iron' when r < 0.9 then 'crystal' else 'gold' end m, case when r < 0.6 then 1 when r < 0.9 then 2 else 5 end v from (select random() r) q) z;
  insert into public.notifications (team_id, user_id, kind, actor, actor_name, body) values (p_team, v_top, 'bonus', null, '', 'You won the duels of the week: open your gift and spin the wheel');
  return jsonb_build_object('done', true, 'winner', v_top);
end $$;
revoke all on function public.duel_week_close(uuid) from anon, public;
grant execute on function public.duel_week_close(uuid) to authenticated;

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
  return jsonb_build_object('version', 29, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;
