-- Tasky · Team mode · 0017: emails. Runs after 0016. Adds columns with default values, two tables and functions.
-- Emails are sent by the server (the tasky-email Supabase edge function with an email provider), never by the browser.
-- The project admin stores the provider key as a Supabase secret; it is not here.
--
-- - members.emails_on: each person turns their emails off in Settings. members.email_hour: the hour of the team lead's
--   digest (default 8:00 in their time zone, members.timezone).
-- - public.email_outbox: what must be sent to a member right away: task approved and paid, "Check this", rejection,
--   suggestion turned into a task, cash out marked as paid, bonus received. The database fills it when it creates the
--   in-app notification; each email is only about the person who receives it (never other people's data).
-- - public.email_state: whether emails are set up yet (the edge function marks it when it runs with its key) and when
--   each team lead's last digest went out. Until then, Settings says "Emails are not set up yet".
-- Nobody reads or writes these tables from the app: only the functions below and the edge function (service key).

alter table public.members add column if not exists emails_on boolean not null default true;
alter table public.members add column if not exists email_hour integer not null default 8;
alter table public.members drop constraint if exists members_email_hour;
alter table public.members add constraint members_email_hour check (email_hour between 0 and 23);

create table if not exists public.email_outbox (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  user_id uuid not null,
  kind text not null check (kind in ('approved', 'check', 'rejected', 'suggestion', 'paid_out', 'bonus', 'daily')),
  data jsonb not null default '{}',
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  attempts integer not null default 0,
  error text not null default ''
);
create index if not exists email_outbox_pending on public.email_outbox (sent_at, created_at);
alter table public.email_outbox enable row level security;
revoke all on public.email_outbox from anon, authenticated, public;

create table if not exists public.email_state (
  team_id uuid primary key references public.teams(id) on delete cascade,
  configured boolean not null default false,
  last_run timestamptz,
  last_daily jsonb not null default '{}'
);
alter table public.email_state enable row level security;
revoke all on public.email_state from anon, authenticated, public;

-- Are emails set up yet? (any member may know this; nothing more)
create or replace function public.emails_status(p_team uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select case when private.is_member(p_team) then jsonb_build_object('configured', coalesce((select s.configured from public.email_state s where s.team_id = p_team), false),
    'on', coalesce((select m.emails_on from public.members m where m.team_id = p_team and m.user_id = (select auth.uid())), true),
    'hour', coalesce((select m.email_hour from public.members m where m.team_id = p_team and m.user_id = (select auth.uid())), 8)) end
$$;
revoke all on function public.emails_status(uuid) from anon, public;
grant execute on function public.emails_status(uuid) to authenticated;

-- Each person turns their emails on or off (and the team lead picks the hour of their digest).
create or replace function public.set_email_prefs(p_team uuid, p_on boolean, p_hour integer default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_member(p_team) then raise exception 'not in this team' using errcode = '42501'; end if;
  update public.members m set emails_on = coalesce(p_on, m.emails_on), email_hour = coalesce(least(23, greatest(0, p_hour)), m.email_hour)
    where m.team_id = p_team and m.user_id = (select auth.uid());
  return public.emails_status(p_team);
end $$;
revoke all on function public.set_email_prefs(uuid, boolean, integer) from anon, public;
grant execute on function public.set_email_prefs(uuid, boolean, integer) to authenticated;

-- From in-app notification to email: only a member's own notifications, and only if their emails are on.
create or replace function private.queue_email() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_kind text; v_on boolean; v_task public.tasks;
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  v_kind := case new.kind when 'approved' then 'approved' when 'sent_back' then 'check' when 'rejected' then 'rejected' when 'suggestion' then 'suggestion' when 'paid_out' then 'paid_out' when 'bonus' then 'bonus' else null end;
  if v_kind is null then return new; end if;
  select m.emails_on into v_on from public.members m where m.team_id = new.team_id and m.user_id = new.user_id;
  if not coalesce(v_on, false) then return new; end if;
  if new.task_id is not null then select * into v_task from public.tasks t where t.team_id = new.team_id and t.project_id = new.project_id and t.id = new.task_id; end if;
  insert into public.email_outbox (team_id, user_id, kind, data) values (new.team_id, new.user_id, v_kind, jsonb_strip_nulls(jsonb_build_object(
    'task', new.task_id, 'title', v_task.title, 'reward', nullif(coalesce(v_task.reward, 0), 0), 'note', nullif(left(new.body, 500), ''), 'from', nullif(new.actor_name, ''), 'project', new.project_id)));
  return new;
end $$;
drop trigger if exists notifications_email on public.notifications;
create trigger notifications_email after insert on public.notifications for each row execute function private.queue_email();
