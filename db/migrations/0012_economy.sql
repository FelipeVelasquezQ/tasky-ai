-- Tasky · Team mode · 0012: the economy. Runs after 0011. Adds tables and functions, replaces the body of
-- review_task (same signature) and extends the notification kinds.
--
-- Tasky does not move money: it keeps the accounts. Everything is enforced here; the app only displays it.
-- - Materials: Iron $1, Crystal $2, Gold $5 (Gold only comes from bonuses). A task pays in Crystal and Iron:
--   Small $5 = 2 Crystal + 1 Iron · Medium $10 = 4 Crystal + 2 Iron · Large $20 = 8 Crystal + 4 Iron.
-- - public.ledger: the ledger. Append-only: nobody inserts, changes or deletes from the app; the functions below
--   write it. A person's wallet is the sum of their entries. Each person reads their own; the team lead reads all.
-- - Payment happens on approval (review_task 'approve'), to whoever holds the task (also if their agent submitted it).
-- - Bonus: every 4 approved tasks of a person in the team, a random material (Iron 60 %, Crystal 30 %, Gold 10 %),
--   decided here. It comes from the project's bonus pool (public.budgets.bonus_pool). If the result does not fit in
--   what is left of the pool, there is no bonus (and a 'bonus_empty' entry records it).
-- - Budget per project (public.budgets): total, bonus pool and reserve; only the team lead sets and reads it.
--   Free = total − Paid − Committed − what is left of the pool − Reserve. An approval that would leave Free negative
--   is rejected. With no budget set (total 0) nothing is checked.
-- - Cash out (public.cashouts): from $20, one open at a time. The team lead pays outside the app and marks it paid:
--   then the requested amount is subtracted in the ledger.

-- ============================================================================
-- New notification kinds
-- ============================================================================
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in ('assigned', 'mention', 'review', 'approved', 'sent_back', 'needs_you', 'message', 'cashout', 'paid_out', 'bonus', 'rejected'));

-- ============================================================================
-- Budget per project (team lead only)
-- ============================================================================
create table if not exists public.budgets (
  team_id uuid not null references public.teams(id) on delete cascade,
  project_id text not null,
  total integer not null default 0 check (total between 0 and 10000000),
  bonus_pool integer not null default 60 check (bonus_pool between 0 and 1000000),
  reserve integer not null default 0 check (reserve between 0 and 10000000),
  updated_at timestamptz not null default now(),
  primary key (team_id, project_id)
);
alter table public.budgets enable row level security;
revoke all on public.budgets from anon, authenticated, public;
grant select on public.budgets to authenticated;
drop policy if exists budgets_select on public.budgets;
create policy budgets_select on public.budgets for select to authenticated using ((select private.is_owner(team_id)));

-- ============================================================================
-- The ledger
-- ============================================================================
create table if not exists public.ledger (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  project_id text not null default '',
  user_id uuid not null,
  user_name text not null default '',
  at timestamptz not null default now(),
  kind text not null check (kind in ('pay', 'bonus', 'bonus_empty', 'cashout')),
  task_id text,
  task_title text not null default '',
  iron integer not null default 0,
  crystal integer not null default 0,
  gold integer not null default 0,
  amount integer not null default 0,
  note text not null default '' check (length(note) <= 300),
  created_by uuid
);
create index if not exists ledger_team_user on public.ledger (team_id, user_id, at);
alter table public.ledger enable row level security;
revoke all on public.ledger from anon, authenticated, public;
grant select on public.ledger to authenticated;
drop policy if exists ledger_select on public.ledger;
create policy ledger_select on public.ledger for select to authenticated
  using ((user_id = (select auth.uid()) and (select private.is_member(team_id))) or (select private.is_owner(team_id)));

-- ============================================================================
-- Cash outs
-- ============================================================================
create table if not exists public.cashouts (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  user_id uuid not null,
  user_name text not null default '',
  amount integer not null check (amount >= 20),
  iron integer not null default 0,
  crystal integer not null default 0,
  gold integer not null default 0,
  status text not null default 'asked' check (status in ('asked', 'paid')),
  asked_at timestamptz not null default now(),
  paid_at timestamptz
);
create index if not exists cashouts_team on public.cashouts (team_id, asked_at desc);
create unique index if not exists cashouts_one_open on public.cashouts (team_id, user_id) where status = 'asked';
alter table public.cashouts enable row level security;
revoke all on public.cashouts from anon, authenticated, public;
grant select on public.cashouts to authenticated;
drop policy if exists cashouts_select on public.cashouts;
create policy cashouts_select on public.cashouts for select to authenticated
  using ((user_id = (select auth.uid()) and (select private.is_member(team_id))) or (select private.is_owner(team_id)));

alter publication supabase_realtime add table public.ledger, public.cashouts, public.budgets;

-- ============================================================================
-- Calculations
-- ============================================================================
-- A person's balance per material in the team.
create or replace function private.balance(p_team uuid, p_user uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('iron', coalesce(sum(l.iron), 0), 'crystal', coalesce(sum(l.crystal), 0), 'gold', coalesce(sum(l.gold), 0), 'amount', coalesce(sum(l.amount), 0))
  from public.ledger l where l.team_id = p_team and l.user_id = p_user
$$;
revoke all on function private.balance(uuid, uuid) from anon, authenticated, public;

-- What is left of a project's bonus pool.
create or replace function private.bonus_left(p_team uuid, p_project text) returns integer
language sql stable security definer set search_path = '' as $$
  select coalesce((select b.bonus_pool from public.budgets b where b.team_id = p_team and b.project_id = p_project), 60)
    - coalesce((select sum(l.amount) from public.ledger l where l.team_id = p_team and l.project_id = p_project and l.kind = 'bonus'), 0)::int
$$;
revoke all on function private.bonus_left(uuid, text) from anon, authenticated, public;

-- The breakdown of a project's budget.
create or replace function private.budget_of(p_team uuid, p_project text) returns jsonb
language sql stable security definer set search_path = '' as $$
  with b as (select coalesce((select x.total from public.budgets x where x.team_id = p_team and x.project_id = p_project), 0) as total,
                    coalesce((select x.reserve from public.budgets x where x.team_id = p_team and x.project_id = p_project), 0) as reserve,
                    coalesce((select x.bonus_pool from public.budgets x where x.team_id = p_team and x.project_id = p_project), 60) as pool),
       paid as (select coalesce(sum(l.amount), 0)::int as v from public.ledger l where l.team_id = p_team and l.project_id = p_project and l.kind in ('pay', 'bonus')),
       com as (select coalesce(sum(t.reward), 0)::int as v from public.tasks t where t.team_id = p_team and t.project_id = p_project
                 and t.assignee is not null and t.status in ('doing', 'review', 'needs-you', 'blocked')),
       lft as (select private.bonus_left(p_team, p_project) as v)
  select jsonb_build_object('total', b.total, 'paid', paid.v, 'committed', com.v, 'bonusPool', b.pool, 'bonusLeft', greatest(lft.v, 0), 'reserve', b.reserve,
    'free', b.total - paid.v - com.v - greatest(lft.v, 0) - b.reserve, 'set', b.total > 0)
  from b, paid, com, lft
$$;
revoke all on function private.budget_of(uuid, text) from anon, authenticated, public;

-- ============================================================================
-- Functions for the app
-- ============================================================================
-- The wallet: your own (any member who is not a Viewer) or anyone's (the team lead).
create or replace function public.wallet(p_team uuid, p_user uuid default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_user uuid := coalesce(p_user, (select auth.uid())); v_bal jsonb; v_approved int; v_review int; v_paid int; v_open public.cashouts;
begin
  if not private.is_member(p_team) then raise exception 'not in this team' using errcode = '42501'; end if;
  if v_user <> (select auth.uid()) and not private.is_owner(p_team) then raise exception 'only the owner sees other wallets' using errcode = '42501'; end if;
  v_bal := private.balance(p_team, v_user);
  select count(*) into v_approved from public.ledger l where l.team_id = p_team and l.user_id = v_user and l.kind = 'pay';
  select coalesce(sum(t.reward), 0) into v_review from public.tasks t where t.team_id = p_team and t.assignee = v_user and t.status = 'review';
  select coalesce(sum(l.amount), 0) into v_paid from public.ledger l where l.team_id = p_team and l.user_id = v_user and l.kind = 'cashout';
  select * into v_open from public.cashouts c where c.team_id = p_team and c.user_id = v_user and c.status = 'asked';
  return v_bal || jsonb_build_object('user', v_user, 'approved', v_approved, 'toBonus', 4 - (v_approved % 4), 'inReview', v_review,
    'paidOut', -v_paid, 'cashout', case when v_open.id is null then null else jsonb_build_object('id', v_open.id, 'amount', v_open.amount, 'at', v_open.asked_at) end);
end $$;
revoke all on function public.wallet(uuid, uuid) from anon, public;
grant execute on function public.wallet(uuid, uuid) to authenticated;

-- A project's budget (team lead only).
create or replace function public.budget(p_team uuid, p_project text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner sees the budget' using errcode = '42501'; end if;
  return private.budget_of(p_team, p_project);
end $$;
revoke all on function public.budget(uuid, text) from anon, public;
grant execute on function public.budget(uuid, text) to authenticated;

create or replace function public.set_budget(p_team uuid, p_project text, p_total integer, p_bonus_pool integer default null, p_reserve integer default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner sets the budget' using errcode = '42501'; end if;
  if not exists (select 1 from public.projects p where p.team_id = p_team and p.id = p_project) then raise exception 'no such project' using errcode = 'P0002'; end if;
  insert into public.budgets (team_id, project_id, total, bonus_pool, reserve) values (p_team, p_project, greatest(coalesce(p_total, 0), 0), coalesce(p_bonus_pool, 60), coalesce(p_reserve, 0))
  on conflict (team_id, project_id) do update set total = greatest(coalesce(p_total, 0), 0), bonus_pool = coalesce(p_bonus_pool, public.budgets.bonus_pool),
    reserve = coalesce(p_reserve, public.budgets.reserve), updated_at = now();
  perform private.owner_log_add(p_team, 'budget', 'You set the budget of ' || p_project || ' to $' || greatest(coalesce(p_total, 0), 0), jsonb_build_object('project', p_project));
  return private.budget_of(p_team, p_project);
end $$;
revoke all on function public.set_budget(uuid, text, integer, integer, integer) from anon, public;
grant execute on function public.set_budget(uuid, text, integer, integer, integer) to authenticated;

-- Ask to cash out the whole balance (from $20).
create or replace function public.ask_cashout(p_team uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v_role text := private.role_in(p_team); v_bal jsonb; v_id uuid; v_name text := coalesce(private.my_name(p_team), ''); v_owner uuid;
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you have no wallet here' using errcode = '42501'; end if;
  v_bal := private.balance(p_team, v_me);
  if (v_bal ->> 'amount')::int < 20 then raise exception 'cash out starts at $20' using errcode = '42501'; end if;
  if exists (select 1 from public.cashouts c where c.team_id = p_team and c.user_id = v_me and c.status = 'asked') then raise exception 'you already asked to cash out' using errcode = '42501'; end if;
  insert into public.cashouts (team_id, user_id, user_name, amount, iron, crystal, gold)
    values (p_team, v_me, v_name, (v_bal ->> 'amount')::int, (v_bal ->> 'iron')::int, (v_bal ->> 'crystal')::int, (v_bal ->> 'gold')::int) returning id into v_id;
  perform private.owner_log_add(p_team, 'cashout', v_name || ' asked to cash out $' || (v_bal ->> 'amount'), jsonb_build_object('cashout', v_id, 'user', v_me));
  for v_owner in select m.user_id from public.members m where m.team_id = p_team and m.role = 'owner' and m.user_id <> v_me loop
    insert into public.notifications (team_id, user_id, kind, actor, actor_name, body) values (p_team, v_owner, 'cashout', v_me, v_name, 'Cash out · ' || v_name || ' · $' || (v_bal ->> 'amount'));
  end loop;
  return jsonb_build_object('id', v_id, 'amount', (v_bal ->> 'amount')::int);
end $$;
revoke all on function public.ask_cashout(uuid) from anon, public;
grant execute on function public.ask_cashout(uuid) to authenticated;

-- The team lead paid outside the app: the wallet goes down by the requested amount.
create or replace function public.mark_cashout_paid(p_team uuid, p_cashout uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_c public.cashouts;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner marks a cash out as paid' using errcode = '42501'; end if;
  select * into v_c from public.cashouts c where c.team_id = p_team and c.id = p_cashout for update;
  if v_c.id is null then raise exception 'no such cash out' using errcode = 'P0002'; end if;
  if v_c.status <> 'asked' then raise exception 'this cash out is already paid' using errcode = '42501'; end if;
  update public.cashouts c set status = 'paid', paid_at = now() where c.id = v_c.id;
  insert into public.ledger (team_id, user_id, user_name, kind, iron, crystal, gold, amount, note, created_by)
    values (p_team, v_c.user_id, v_c.user_name, 'cashout', -v_c.iron, -v_c.crystal, -v_c.gold, -v_c.amount, 'Cash out paid', (select auth.uid()));
  insert into public.notifications (team_id, user_id, kind, actor, actor_name, body)
    values (p_team, v_c.user_id, 'paid_out', (select auth.uid()), coalesce(private.my_name(p_team), ''), 'Your cash out of $' || v_c.amount || ' was paid');
  perform private.owner_log_add(p_team, 'paid', 'You paid ' || v_c.user_name || ' $' || v_c.amount, jsonb_build_object('cashout', v_c.id, 'user', v_c.user_id));
  return jsonb_build_object('id', v_c.id, 'amount', v_c.amount);
end $$;
revoke all on function public.mark_cashout_paid(uuid, uuid) from anon, public;
grant execute on function public.mark_cashout_paid(uuid, uuid) to authenticated;

-- ============================================================================
-- Approval pays (replaces review_task from 0011, same signature)
-- ============================================================================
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
  v_who := coalesce((select m.name from public.members m where m.team_id = p_team and m.user_id = v_task.assignee), 'someone');
  v_reward := coalesce(v_task.reward, 0);
  if p_decision = 'approve' then
    if v_reward > 0 and v_task.assignee is not null then
      -- The payment moves from Committed to Paid: Free does not change, but if it is already negative the
      -- approval is refused.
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
    if v_reward > 0 and v_task.assignee is not null then
      insert into public.ledger (team_id, project_id, user_id, user_name, kind, task_id, task_title, iron, crystal, amount, created_by)
        values (p_team, p_project, v_task.assignee, v_who, 'pay', v_task.id, left(v_task.title, 200), v_reward / 5, v_reward / 5 * 2, v_reward, (select auth.uid()));
      -- Every 4 approvals, a random bonus from the project's pool
      select count(*) into v_count from public.ledger l where l.team_id = p_team and l.user_id = v_task.assignee and l.kind = 'pay';
      if v_count % 4 = 0 then
        v_roll := random();
        if v_roll < 0.6 then v_mat := 'iron'; v_val := 1; elsif v_roll < 0.9 then v_mat := 'crystal'; v_val := 2; else v_mat := 'gold'; v_val := 5; end if;
        v_left := private.bonus_left(p_team, p_project);
        if v_left >= v_val then
          insert into public.ledger (team_id, project_id, user_id, user_name, kind, task_id, task_title, iron, crystal, gold, amount, note, created_by)
            values (p_team, p_project, v_task.assignee, v_who, 'bonus', v_task.id, left(v_task.title, 200),
              case when v_mat = 'iron' then 1 else 0 end, case when v_mat = 'crystal' then 1 else 0 end, case when v_mat = 'gold' then 1 else 0 end, v_val, 'Bonus for ' || v_count || ' approved tasks', (select auth.uid()));
          v_bonus := jsonb_build_object('material', v_mat, 'amount', v_val);
          insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
            values (p_team, v_task.assignee, 'bonus', p_project, v_task.id, (select auth.uid()), coalesce(private.my_name(p_team), ''), 'Bonus: 1 ' || initcap(v_mat));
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

-- The team lead's full statement (for CSV export): every ledger entry in the team.
-- (The public.ledger RLS already lets them read the entries; this function only sorts them and adds the project
-- name.)
create or replace function public.ledger_statement(p_team uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner exports the statement' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('at', l.at, 'person', l.user_name, 'kind', l.kind, 'project', coalesce(p.name, l.project_id),
      'task', coalesce(nullif(coalesce(l.task_id, '') || ' · ' || l.task_title, ' · '), ''), 'iron', l.iron, 'crystal', l.crystal, 'gold', l.gold, 'amount', l.amount, 'note', l.note) order by l.at)
    from public.ledger l left join public.projects p on p.team_id = l.team_id and p.id = l.project_id where l.team_id = p_team), '[]'::jsonb);
end $$;
revoke all on function public.ledger_statement(uuid) from anon, public;
grant execute on function public.ledger_statement(uuid) to authenticated;
