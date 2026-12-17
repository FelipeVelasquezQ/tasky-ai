-- Tasky · Team mode · 0001: team, members, invitations, shared universe, history and agents.
-- Paste into the Supabase SQL Editor (Dashboard → SQL Editor) and run once, before 0002 and 0003.
-- Security lives here: every table has RLS, and every Member action goes through a function that checks the role.
-- Roles: owner (team lead, can do everything), member (works and delivers), viewer (read-only).

create schema if not exists private;

-- ============================================================================
-- Tables
-- ============================================================================
create table public.teams (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(name) between 1 and 120),
  created_at timestamptz not null default now()
);

create table public.members (
  team_id uuid not null references public.teams(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  email text not null,
  name text not null check (length(name) between 1 and 60),
  role text not null check (role in ('owner', 'member', 'viewer')),
  ship_shape text check (ship_shape in ('arrow', 'saucer', 'rocket', 'delta', 'orb', 'wing')),
  ship_color text check (ship_color ~ '^#[0-9A-Fa-f]{6}$'),
  timezone text check (length(timezone) <= 64),
  onboarded boolean not null default false,
  joined_at timestamptz not null default now(),
  primary key (team_id, user_id)
);

create table public.invitations (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  email text not null check (position('@' in email) > 1),
  role text not null check (role in ('owner', 'member', 'viewer')),
  code text not null default replace(gen_random_uuid()::text, '-', ''),
  invited_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  unique (team_id, email)
);

create table public.projects (
  team_id uuid not null references public.teams(id) on delete cascade,
  id text not null check (length(id) between 1 and 40),
  name text not null check (length(name) between 1 and 200),
  status text not null default 'active' check (status in ('active', 'paused', 'done')),
  done_when text not null default '',
  notes text not null default '',
  color text,
  archived boolean not null default false,
  source text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (team_id, id)
);

create table public.workflows (
  team_id uuid not null,
  project_id text not null,
  id text not null check (length(id) between 1 and 40),
  name text not null check (length(name) between 1 and 200),
  mission text not null default '',
  position integer not null default 0,
  primary key (team_id, project_id, id),
  foreign key (team_id, project_id) references public.projects(team_id, id) on delete cascade
);

create table public.tasks (
  team_id uuid not null,
  project_id text not null,
  id text not null check (length(id) between 1 and 40),
  workflow text not null,
  title text not null check (length(title) between 1 and 300),
  mission text not null default '',
  status text not null default 'todo' check (status in ('todo', 'doing', 'needs-you', 'review', 'blocked', 'done')),
  needs text not null default '',
  needs_since timestamptz,
  deliverables text[] not null default '{}',
  assignee uuid references auth.users(id) on delete set null,
  review_note text not null default '',
  back_comment text not null default '',
  position integer not null default 0,
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid(),
  primary key (team_id, project_id, id),
  foreign key (team_id, project_id) references public.projects(team_id, id) on delete cascade
);

-- History: one row per change. actor and actor_name are set by the server (trigger), not by the browser.
create table public.events (
  id text primary key check (length(id) between 1 and 80),
  team_id uuid not null references public.teams(id) on delete cascade,
  at timestamptz not null default now(),
  actor uuid default auth.uid(),
  actor_name text not null default '',
  kind text not null check (length(kind) <= 40),
  project_id text,
  task_id text,
  data jsonb not null default '{}'
);
create index events_team_at on public.events (team_id, at desc);

-- Claude Code agents published by each person's app (not by the bridge). Only the person who owns them can change them.
create table public.agents (
  team_id uuid not null references public.teams(id) on delete cascade,
  id text not null check (length(id) between 1 and 80),
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text not null check (length(name) between 1 and 80),
  icon text check (icon in ('circle', 'square', 'triangle', 'diamond', 'star', 'hexagon', 'heart', 'bolt')),
  color text check (color ~ '^#[0-9A-Fa-f]{6}$'),
  status text not null default 'waiting' check (status in ('working', 'waiting')),
  away boolean not null default false,
  source text not null default 'bridge',
  session text,
  project_id text,
  task_id text,
  updated_at timestamptz not null default now(),
  primary key (team_id, id)
);

-- ============================================================================
-- Helper functions (private schema, security definer, empty search_path)
-- ============================================================================
create or replace function private.role_in(p_team uuid) returns text
language sql stable security definer set search_path = '' as $$
  select m.role from public.members m where m.team_id = p_team and m.user_id = (select auth.uid())
$$;
create or replace function private.is_member(p_team uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.members m where m.team_id = p_team and m.user_id = (select auth.uid()))
$$;
create or replace function private.is_writer(p_team uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.members m where m.team_id = p_team and m.user_id = (select auth.uid()) and m.role in ('owner', 'member'))
$$;
create or replace function private.is_owner(p_team uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.members m where m.team_id = p_team and m.user_id = (select auth.uid()) and m.role = 'owner')
$$;
create or replace function private.my_name(p_team uuid) returns text
language sql stable security definer set search_path = '' as $$
  select coalesce((select m.name from public.members m where m.team_id = p_team and m.user_id = (select auth.uid())), '')
$$;
grant usage on schema private to authenticated;
grant execute on all functions in schema private to authenticated;

-- ============================================================================
-- Grants and RLS
-- ============================================================================
alter table public.teams enable row level security;
alter table public.members enable row level security;
alter table public.invitations enable row level security;
alter table public.projects enable row level security;
alter table public.workflows enable row level security;
alter table public.tasks enable row level security;
alter table public.events enable row level security;
alter table public.agents enable row level security;

revoke all on public.teams, public.members, public.invitations, public.projects, public.workflows, public.tasks, public.events, public.agents from anon, public;
grant select on public.teams, public.members to authenticated;
grant select, insert, delete on public.invitations to authenticated;
grant select, insert, update, delete on public.projects, public.workflows, public.tasks, public.agents to authenticated;
grant select, insert on public.events to authenticated;

-- Only team members can read anything. An authenticated stranger sees nothing.
create policy teams_select on public.teams for select to authenticated using ((select private.is_member(id)));
create policy members_select on public.members for select to authenticated using ((select private.is_member(team_id)));
-- (members has no write policies: it changes only through the functions below)

-- Invitations: only the team lead can see, create and delete them.
create policy invitations_select on public.invitations for select to authenticated using ((select private.is_owner(team_id)));
create policy invitations_insert on public.invitations for insert to authenticated
  with check ((select private.is_owner(team_id)) and role in ('member', 'viewer') and invited_by = (select auth.uid()));
create policy invitations_delete on public.invitations for delete to authenticated using ((select private.is_owner(team_id)));

-- Projects and workflows: every member reads; only the team lead creates, edits or deletes.
create policy projects_select on public.projects for select to authenticated using ((select private.is_member(team_id)));
create policy projects_insert on public.projects for insert to authenticated with check ((select private.is_owner(team_id)));
create policy projects_update on public.projects for update to authenticated using ((select private.is_owner(team_id))) with check ((select private.is_owner(team_id)));
create policy projects_delete on public.projects for delete to authenticated using ((select private.is_owner(team_id)));
create policy workflows_select on public.workflows for select to authenticated using ((select private.is_member(team_id)));
create policy workflows_insert on public.workflows for insert to authenticated with check ((select private.is_owner(team_id)));
create policy workflows_update on public.workflows for update to authenticated using ((select private.is_owner(team_id))) with check ((select private.is_owner(team_id)));
create policy workflows_delete on public.workflows for delete to authenticated using ((select private.is_owner(team_id)));

-- Tasks: everyone reads; the team lead can do everything. A Member changes statuses and takes tasks ONLY through
-- set_task_status and take_task (below), which check what they are allowed to do.
create policy tasks_select on public.tasks for select to authenticated using ((select private.is_member(team_id)));
create policy tasks_insert on public.tasks for insert to authenticated with check ((select private.is_owner(team_id)));
create policy tasks_update on public.tasks for update to authenticated using ((select private.is_owner(team_id))) with check ((select private.is_owner(team_id)));
create policy tasks_delete on public.tasks for delete to authenticated using ((select private.is_owner(team_id)));

-- History: everyone reads; the team lead and Members write their own entries; nobody can change or delete them.
create policy events_select on public.events for select to authenticated using ((select private.is_member(team_id)));
create policy events_insert on public.events for insert to authenticated
  with check ((select private.is_writer(team_id)) and actor = (select auth.uid()));

-- Agents: everyone reads; each person publishes and changes only their own (a Viewer, none).
create policy agents_select on public.agents for select to authenticated using ((select private.is_member(team_id)));
create policy agents_insert on public.agents for insert to authenticated with check (owner = (select auth.uid()) and (select private.is_writer(team_id)));
create policy agents_update on public.agents for update to authenticated using (owner = (select auth.uid())) with check (owner = (select auth.uid()) and (select private.is_writer(team_id)));
create policy agents_delete on public.agents for delete to authenticated using (owner = (select auth.uid()));

-- ============================================================================
-- Triggers: the server records who did what
-- ============================================================================
create or replace function private.stamp_event() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.actor := (select auth.uid());
  new.actor_name := private.my_name(new.team_id);
  return new;
end $$;
create trigger events_stamp before insert on public.events for each row execute function private.stamp_event();

create or replace function private.stamp_task() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.updated_at := now();
  new.updated_by := (select auth.uid());
  return new;
end $$;
create trigger tasks_stamp before insert or update on public.tasks for each row execute function private.stamp_task();

-- ============================================================================
-- Functions called by the app
-- ============================================================================
-- Accept an invitation: the signed-in email must be the invited one, and the code must match.
create or replace function public.accept_invitation(p_code text, p_name text) returns public.members
language plpgsql security definer set search_path = '' as $$
declare
  v_email text := lower(coalesce((select u.email from auth.users u where u.id = (select auth.uid())), ''));
  v_inv public.invitations;
  v_member public.members;
begin
  if (select auth.uid()) is null then raise exception 'not signed in' using errcode = '42501'; end if;
  select * into v_inv from public.invitations i
    where i.code = p_code and lower(i.email) = v_email and i.accepted_at is null limit 1;
  if v_inv.id is null then raise exception 'this invitation does not exist, was already used, or is for another email' using errcode = '42501'; end if;
  insert into public.members (team_id, user_id, email, name, role)
    values (v_inv.team_id, (select auth.uid()), v_email, left(coalesce(nullif(trim(p_name), ''), split_part(v_email, '@', 1)), 60), v_inv.role)
    returning * into v_member;
  update public.invitations set accepted_at = now() where id = v_inv.id;
  return v_member;
end $$;

-- Own profile: name, ship, time zone, onboarding seen. The role is not changed here.
create or replace function public.update_profile(p_team uuid, p_name text default null, p_ship_shape text default null,
  p_ship_color text default null, p_timezone text default null, p_onboarded boolean default null) returns public.members
language plpgsql security definer set search_path = '' as $$
declare v_member public.members;
begin
  update public.members m set
    name = coalesce(left(nullif(trim(p_name), ''), 60), m.name),
    ship_shape = coalesce(p_ship_shape, m.ship_shape),
    ship_color = coalesce(p_ship_color, m.ship_color),
    timezone = coalesce(p_timezone, m.timezone),
    onboarded = coalesce(p_onboarded, m.onboarded)
  where m.team_id = p_team and m.user_id = (select auth.uid())
  returning * into v_member;
  if v_member.user_id is null then raise exception 'not a member of this team' using errcode = '42501'; end if;
  return v_member;
end $$;

-- Change someone's role: team lead only, and not their own (so the team is never left without a team lead).
create or replace function public.set_member_role(p_team uuid, p_user uuid, p_role text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can change roles' using errcode = '42501'; end if;
  if p_user = (select auth.uid()) then raise exception 'you cannot change your own role' using errcode = '42501'; end if;
  if p_role not in ('owner', 'member', 'viewer') then raise exception 'unknown role' using errcode = '22023'; end if;
  update public.members set role = p_role where team_id = p_team and user_id = p_user;
end $$;

-- Remove someone from the team: team lead only, and not themselves.
create or replace function public.remove_member(p_team uuid, p_user uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can remove people' using errcode = '42501'; end if;
  if p_user = (select auth.uid()) then raise exception 'you cannot remove yourself' using errcode = '42501'; end if;
  delete from public.members where team_id = p_team and user_id = p_user;
  update public.tasks set assignee = null where team_id = p_team and assignee = p_user;
end $$;

-- Change a task's status. Team lead: any. Member: any except Done (they submit it for review instead).
-- Viewer: none.
create or replace function public.set_task_status(p_team uuid, p_project text, p_task text, p_status text,
  p_needs text default null, p_review_note text default null) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_role text := private.role_in(p_team); v_task public.tasks;
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you cannot change tasks' using errcode = '42501'; end if;
  if p_status not in ('todo', 'doing', 'needs-you', 'review', 'blocked', 'done') then raise exception 'unknown status' using errcode = '22023'; end if;
  if p_status = 'done' and v_role <> 'owner' then raise exception 'only the owner can mark a task done: submit it for review' using errcode = '42501'; end if;
  update public.tasks t set
    status = p_status,
    needs = case when p_status = 'needs-you' then coalesce(left(p_needs, 300), t.needs) else '' end,
    needs_since = case when p_status = 'needs-you' then coalesce(t.needs_since, now()) else null end,
    review_note = case when p_status = 'review' then coalesce(left(p_review_note, 2000), '') else t.review_note end,
    back_comment = case when p_status = 'review' then '' else t.back_comment end,
    -- whoever submits an unassigned task for review becomes its assignee (so Approve and Send back reach them)
    assignee = case when p_status = 'review' and t.assignee is null then (select auth.uid()) else t.assignee end
  where t.team_id = p_team and t.project_id = p_project and t.id = p_task
  returning * into v_task;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  return v_task;
end $$;

-- Take an unassigned task ("I'm on it") or release your own. The team lead assigns anyone by editing the task.
create or replace function public.take_task(p_team uuid, p_project text, p_task text, p_take boolean default true) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_task public.tasks;
begin
  if not private.is_writer(p_team) then raise exception 'you cannot take tasks' using errcode = '42501'; end if;
  if p_take then
    update public.tasks t set assignee = (select auth.uid())
      where t.team_id = p_team and t.project_id = p_project and t.id = p_task and (t.assignee is null or t.assignee = (select auth.uid()))
      returning * into v_task;
    if v_task.id is null then raise exception 'that task already has someone' using errcode = '42501'; end if;
  else
    update public.tasks t set assignee = null
      where t.team_id = p_team and t.project_id = p_project and t.id = p_task and t.assignee = (select auth.uid())
      returning * into v_task;
  end if;
  return v_task;
end $$;

revoke all on function public.accept_invitation(text, text), public.update_profile(uuid, text, text, text, text, boolean),
  public.set_member_role(uuid, uuid, text), public.remove_member(uuid, uuid),
  public.set_task_status(uuid, text, text, text, text, text), public.take_task(uuid, text, text, boolean) from anon, public;
grant execute on function public.accept_invitation(text, text), public.update_profile(uuid, text, text, text, text, boolean),
  public.set_member_role(uuid, uuid, text), public.remove_member(uuid, uuid),
  public.set_task_status(uuid, text, text, text, text, text), public.take_task(uuid, text, text, boolean) to authenticated;

-- ============================================================================
-- Invitation only
-- ============================================================================
-- Supabase Auth "Before User Created" hook: an account can only be created with an invited email.
-- Enable it in Dashboard → Authentication → Hooks → Before User Created → Postgres → public.tasky_before_user_created.
create or replace function public.tasky_before_user_created(event jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_email text := lower(coalesce(event -> 'user' ->> 'email', ''));
begin
  if exists (select 1 from public.invitations i where lower(i.email) = v_email and i.accepted_at is null) then
    return '{}'::jsonb;
  end if;
  return jsonb_build_object('error', jsonb_build_object('http_code', 403, 'message', 'This email has not been invited to Tasky.'));
end $$;
revoke all on function public.tasky_before_user_created(jsonb) from anon, authenticated, public;
grant execute on function public.tasky_before_user_created(jsonb) to supabase_auth_admin;

-- Bootstrap: the project admin runs this ONCE in the SQL Editor (which runs as an administrator).
-- It creates the team and the team lead's invitation; with that code, the team lead creates their account in the app.
--   select * from private.bootstrap_team('My team', 'you@example.com');
create or replace function private.bootstrap_team(p_name text, p_owner_email text)
returns table (team_id uuid, owner_code text)
language plpgsql security definer set search_path = '' as $$
declare v_team uuid;
begin
  if exists (select 1 from public.teams) then raise exception 'a team already exists'; end if;
  insert into public.teams (name) values (p_name) returning id into v_team;
  return query insert into public.invitations (team_id, email, role) values (v_team, lower(p_owner_email), 'owner')
    returning invitations.team_id, invitations.code;
end $$;
revoke all on function private.bootstrap_team(text, text) from anon, authenticated, public;

-- ============================================================================
-- Realtime
-- ============================================================================
-- Table changes: Realtime checks each subscriber's RLS before sending them a change.
alter publication supabase_realtime add table public.teams, public.members, public.invitations, public.projects,
  public.workflows, public.tasks, public.events, public.agents;

-- Presence (ships): private channel "team:<id>". Only team members can join.
-- Requires turning off "Allow public access" in Realtime → Settings.
create policy tasky_presence_select on realtime.messages for select to authenticated using (
  realtime.messages.extension = 'presence' and (select realtime.topic()) like 'team:%'
  and (select private.is_member(substring((select realtime.topic()) from 6)::uuid))
);
create policy tasky_presence_insert on realtime.messages for insert to authenticated with check (
  realtime.messages.extension = 'presence' and (select realtime.topic()) like 'team:%'
  and (select private.is_member(substring((select realtime.topic()) from 6)::uuid))
);
