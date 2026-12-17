-- Tasky · Team mode · 0004: hardening.
-- Run after 0003, on a database already in use: it only adds tables, columns and functions, and replaces the body
-- of some functions from 0001 to 0003 (same name and same arguments). It does not delete or change data.
--   1. Invitation code required to create an account (Before User Created hook).
--   2. Passwords: the team lead generates a single-use, expiring link so a member can set a new one.
--   3. Trash: deleted projects and tasks stay 30 days; the team lead confirms permanent deletion.
--   4. Offboarding a member in one step: reassign their tasks, remove their agents and close their sessions.
--   5. Team backup (export_team) and restore onto an empty team (restore_team).
-- Uses pgcrypto, which Supabase installs in the "extensions" schema.

-- ============================================================================
-- 1. Invitation code required
-- ============================================================================
-- The app sends the code in the account data (signUp → options.data.invite_code, which Supabase stores in
-- user_metadata). Without the right code for that email, the account is not created: nobody can register an invited
-- person's email before they do.
create or replace function public.tasky_before_user_created(event jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_email text := lower(coalesce(event -> 'user' ->> 'email', ''));
  v_code text := coalesce(event -> 'user' -> 'user_metadata' ->> 'invite_code', event -> 'user' -> 'raw_user_meta_data' ->> 'invite_code', '');
begin
  if v_code <> '' and exists (select 1 from public.invitations i where lower(i.email) = v_email and i.code = trim(v_code) and i.accepted_at is null) then
    return '{}'::jsonb;
  end if;
  if exists (select 1 from public.invitations i where lower(i.email) = v_email and i.accepted_at is null) then
    return jsonb_build_object('error', jsonb_build_object('http_code', 403, 'message', 'The invitation code is missing or does not match this email.'));
  end if;
  return jsonb_build_object('error', jsonb_build_object('http_code', 403, 'message', 'This email has not been invited to Tasky.'));
end $$;
revoke all on function public.tasky_before_user_created(jsonb) from anon, authenticated, public;
grant execute on function public.tasky_before_user_created(jsonb) to supabase_auth_admin;

-- ============================================================================
-- 2. Links to set a new password (no email)
-- ============================================================================
-- Only the hash (sha256) of the link is stored, so whoever reads the table cannot use it. The app never reads it.
create table public.password_resets (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  token_hash text not null unique,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  used_at timestamptz
);
alter table public.password_resets enable row level security;
revoke all on public.password_resets from anon, authenticated, public;

-- The team lead requests a link for someone on the team. Returns the code ONCE; any earlier unused one stops working.
create or replace function public.create_password_reset(p_team uuid, p_user uuid, p_hours integer default 24) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_token text; v_exp timestamptz;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can create password links' using errcode = '42501'; end if;
  if not exists (select 1 from public.members m where m.team_id = p_team and m.user_id = p_user) then raise exception 'that person is not in this team' using errcode = '42501'; end if;
  update public.password_resets set used_at = now() where user_id = p_user and used_at is null;
  v_token := encode(extensions.gen_random_bytes(24), 'hex');
  v_exp := now() + make_interval(hours => greatest(1, least(coalesce(p_hours, 24), 72)));
  insert into public.password_resets (team_id, user_id, token_hash, expires_at)
    values (p_team, p_user, encode(extensions.digest(v_token, 'sha256'), 'hex'), v_exp);
  return jsonb_build_object('token', v_token, 'expires_at', v_exp);
end $$;

-- Whoever holds the link sets a new password, without a session. Single use; closes that account's open sessions.
create or replace function public.redeem_password_reset(p_token text, p_password text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_row public.password_resets; v_email text;
begin
  if length(coalesce(p_password, '')) < 8 or length(p_password) > 72 then raise exception 'use a password with 8 to 72 characters' using errcode = '22023'; end if;
  select * into v_row from public.password_resets r
    where r.token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex') and r.used_at is null and r.expires_at > now()
    for update;
  if v_row.id is null then raise exception 'this link is not valid anymore: ask the owner for a new one' using errcode = '42501'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')), updated_at = now() where id = v_row.user_id
    returning email into v_email;
  update public.password_resets set used_at = now() where id = v_row.id;
  begin delete from auth.sessions where user_id = v_row.user_id; exception when others then null; end;
  return jsonb_build_object('email', v_email);
end $$;

revoke all on function public.create_password_reset(uuid, uuid, integer), public.redeem_password_reset(text, text) from anon, public;
grant execute on function public.create_password_reset(uuid, uuid, integer) to authenticated;
grant execute on function public.redeem_password_reset(text, text) to anon, authenticated;

-- ============================================================================
-- 3. Trash
-- ============================================================================
-- When a project or task is deleted, the app saves a snapshot here (project, workflows and tasks) before deleting
-- the rows. Its files, threads and history are left alone: they stay in their tables and show again on restore.
create table public.trash (
  team_id uuid not null references public.teams(id) on delete cascade,
  id text not null check (length(id) between 1 and 80),
  kind text not null check (kind in ('project', 'task')),
  project_id text not null,
  task_id text,
  name text not null default '' check (length(name) <= 300),
  data jsonb not null default '{}',
  deleted_at timestamptz not null default now(),
  deleted_by uuid default auth.uid(),
  deleted_by_name text not null default '',
  primary key (team_id, id)
);
alter table public.trash enable row level security;
revoke all on public.trash from anon, public;
grant select, insert, delete on public.trash to authenticated;
create policy trash_select on public.trash for select to authenticated using ((select private.is_owner(team_id)));
create policy trash_insert on public.trash for insert to authenticated with check ((select private.is_owner(team_id)));
create policy trash_delete on public.trash for delete to authenticated using ((select private.is_owner(team_id)));

create or replace function private.stamp_trash() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  new.deleted_at := now();
  new.deleted_by := (select auth.uid());
  new.deleted_by_name := private.my_name(new.team_id);
  return new;
end $$;
create trigger trash_stamp before insert on public.trash for each row execute function private.stamp_trash();

-- Permanent deletion, confirmed by the team lead and only after 30 days in the trash. Also deletes the files (rows)
-- and messages of that project or task, and returns the Storage paths the app must remove.
create or replace function public.purge_trash(p_team uuid, p_id text) returns text[]
language plpgsql security definer set search_path = '' as $$
declare v_row public.trash; v_paths text[];
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can empty the trash' using errcode = '42501'; end if;
  select * into v_row from public.trash t where t.team_id = p_team and t.id = p_id for update;
  if v_row.id is null then raise exception 'no such item in the trash' using errcode = 'P0002'; end if;
  if v_row.deleted_at > now() - interval '30 days' then raise exception 'items stay 30 days in the trash before they can be deleted forever' using errcode = '42501'; end if;
  if v_row.kind = 'project' then
    if exists (select 1 from public.projects p where p.team_id = p_team and p.id = v_row.project_id) then raise exception 'that project exists again: it was restored' using errcode = '42501'; end if;
    select coalesce(array_agg(f.path), '{}') into v_paths from public.files f where f.team_id = p_team and f.project_id = v_row.project_id;
    delete from public.files f where f.team_id = p_team and f.project_id = v_row.project_id;
    delete from public.messages m where m.team_id = p_team and m.project_id = v_row.project_id;
    delete from public.trash t where t.team_id = p_team and t.kind = 'task' and t.project_id = v_row.project_id;
  else
    if exists (select 1 from public.tasks x where x.team_id = p_team and x.project_id = v_row.project_id and x.id = v_row.task_id) then raise exception 'that task exists again: it was restored' using errcode = '42501'; end if;
    select coalesce(array_agg(f.path), '{}') into v_paths from public.files f where f.team_id = p_team and f.project_id = v_row.project_id and f.task_id = v_row.task_id;
    delete from public.files f where f.team_id = p_team and f.project_id = v_row.project_id and f.task_id = v_row.task_id;
    delete from public.messages m where m.team_id = p_team and m.project_id = v_row.project_id and m.task_id = v_row.task_id;
  end if;
  delete from public.trash t where t.team_id = p_team and t.id = p_id;
  return v_paths;
end $$;

-- ============================================================================
-- 4. Offboarding a member, in one step
-- ============================================================================
-- p_reassign: [{ "project": "...", "task": "...", "to": "<user id or null>" }].
-- Tasks that are not reassigned are left unassigned.
-- Removes their agents from this team, removes them from the team and closes their sessions (they must sign in
-- again, and will no longer see anything).
create or replace function public.offboard_member(p_team uuid, p_user uuid, p_reassign jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r jsonb; v_to uuid; v_moved integer := 0; v_freed integer := 0; v_agents integer := 0; v_sessions integer := 0; n integer;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can remove people' using errcode = '42501'; end if;
  if p_user = (select auth.uid()) then raise exception 'you cannot remove yourself' using errcode = '42501'; end if;
  if not exists (select 1 from public.members m where m.team_id = p_team and m.user_id = p_user) then raise exception 'that person is not in this team' using errcode = 'P0002'; end if;
  for r in select * from jsonb_array_elements(case when jsonb_typeof(p_reassign) = 'array' then p_reassign else '[]'::jsonb end) loop
    v_to := nullif(r ->> 'to', '')::uuid;
    if v_to is not null and not exists (select 1 from public.members m where m.team_id = p_team and m.user_id = v_to and m.role in ('owner', 'member') and m.user_id <> p_user) then
      raise exception 'tasks can only go to an owner or a member of this team' using errcode = '22023';
    end if;
    update public.tasks t set assignee = v_to where t.team_id = p_team and t.project_id = r ->> 'project' and t.id = r ->> 'task' and t.assignee = p_user;
    get diagnostics n = row_count; if v_to is not null then v_moved := v_moved + n; end if;
  end loop;
  update public.tasks t set assignee = null where t.team_id = p_team and t.assignee = p_user;
  get diagnostics v_freed = row_count;
  delete from public.agents a where a.team_id = p_team and a.owner = p_user;
  get diagnostics v_agents = row_count;
  delete from public.members m where m.team_id = p_team and m.user_id = p_user;
  delete from public.notifications n where n.team_id = p_team and n.user_id = p_user;
  update public.password_resets set used_at = now() where user_id = p_user and used_at is null;
  -- Their sessions: only if they are in no other team. If Supabase refuses, carry on (they see nothing anyway).
  if not exists (select 1 from public.members m where m.user_id = p_user) then
    begin delete from auth.sessions s where s.user_id = p_user; get diagnostics v_sessions = row_count; exception when others then v_sessions := -1; end;
  end if;
  return jsonb_build_object('reassigned', v_moved, 'unassigned', v_freed, 'agents', v_agents, 'sessions', v_sessions);
end $$;

-- Fix for 0003: notifications were visible to their recipient even after that person left the team (a departed
-- member could still read old notifications, with task titles and message snippets). Now the recipient must still
-- be on the team.
drop policy if exists notifications_select on public.notifications;
drop policy if exists notifications_update on public.notifications;
create policy notifications_select on public.notifications for select to authenticated
  using (user_id = (select auth.uid()) and (select private.is_member(team_id)));
create policy notifications_update on public.notifications for update to authenticated
  using (user_id = (select auth.uid()) and (select private.is_member(team_id))) with check (user_id = (select auth.uid()));

-- ============================================================================
-- 5. Team backup and restore
-- ============================================================================
-- Everything about the team in one object (team lead only). Files travel separately: the app downloads them
-- from Storage, one per version.
create or replace function public.export_team(p_team uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can back up the team' using errcode = '42501'; end if;
  return jsonb_build_object(
    'format', 'tasky-team-backup', 'version', 1, 'exported_at', now(),
    'team', (select to_jsonb(t) from public.teams t where t.id = p_team),
    'members', coalesce((select jsonb_agg(to_jsonb(m) order by m.joined_at) from public.members m where m.team_id = p_team), '[]'),
    'invitations', coalesce((select jsonb_agg(jsonb_build_object('email', i.email, 'role', i.role) order by i.created_at) from public.invitations i where i.team_id = p_team and i.accepted_at is null), '[]'),
    'projects', coalesce((select jsonb_agg(to_jsonb(p) order by p.created_at) from public.projects p where p.team_id = p_team), '[]'),
    'workflows', coalesce((select jsonb_agg(to_jsonb(w) order by w.project_id, w.position) from public.workflows w where w.team_id = p_team), '[]'),
    'tasks', coalesce((select jsonb_agg(to_jsonb(x) order by x.project_id, x.position) from public.tasks x where x.team_id = p_team), '[]'),
    'events', coalesce((select jsonb_agg(to_jsonb(e) order by e.at) from public.events e where e.team_id = p_team), '[]'),
    'messages', coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at) from public.messages m where m.team_id = p_team), '[]'),
    'files', coalesce((select jsonb_agg(to_jsonb(f) order by f.uploaded_at) from public.files f where f.team_id = p_team), '[]'),
    'trash', coalesce((select jsonb_agg(to_jsonb(t) order by t.deleted_at) from public.trash t where t.team_id = p_team), '[]')
  );
end $$;

-- While restoring, the server keeps who did each thing (instead of replacing it with whoever restores) and sends no
-- notifications. tasky.restoring is set only by restore_team, inside its own transaction.
create or replace function private.stamp_event() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  new.actor := (select auth.uid());
  new.actor_name := private.my_name(new.team_id);
  return new;
end $$;
create or replace function private.stamp_message() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    if current_setting('tasky.restoring', true) = 'on' then return new; end if;
    new.author := (select auth.uid());
    new.author_name := private.my_name(new.team_id);
    new.created_at := now();
    new.edited_at := null;
    new.deleted := false;
  else
    new.author := old.author; new.author_name := old.author_name; new.team_id := old.team_id;
    new.project_id := old.project_id; new.task_id := old.task_id; new.created_at := old.created_at;
    if new.body is distinct from old.body then new.edited_at := now(); end if;
  end if;
  return new;
end $$;
create or replace function private.stamp_file() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_deleted boolean := new.deleted;
begin
  if tg_op = 'INSERT' then
    if current_setting('tasky.restoring', true) = 'on' then return new; end if;
    new.uploaded_by := (select auth.uid());
    new.uploaded_by_name := private.my_name(new.team_id);
    new.uploaded_at := now();
    new.deleted := false;
    new.deleted_by := null;
  else
    new := old;
    new.deleted := v_deleted;
    new.deleted_by := case when v_deleted then (select auth.uid()) else null end;
  end if;
  return new;
end $$;
create or replace function private.on_task_change() returns trigger
language plpgsql security definer set search_path = '' as $$
declare o record;
begin
  if current_setting('tasky.restoring', true) = 'on' then return null; end if;
  if tg_op = 'INSERT' then
    if new.assignee is not null then perform private.notify(new.team_id, new.assignee, 'assigned', new.project_id, new.id, new.title); end if;
    return null;
  end if;
  if new.assignee is distinct from old.assignee and new.assignee is not null then
    perform private.notify(new.team_id, new.assignee, 'assigned', new.project_id, new.id, new.title);
  end if;
  if new.status = 'review' and old.status <> 'review' then
    for o in select m.user_id from public.members m where m.team_id = new.team_id and m.role = 'owner' loop
      perform private.notify(new.team_id, o.user_id, 'review', new.project_id, new.id, coalesce(nullif(new.review_note, ''), new.title));
    end loop;
  end if;
  if old.status = 'review' and new.status = 'done' then
    perform private.notify(new.team_id, new.assignee, 'approved', new.project_id, new.id, new.title);
  end if;
  if old.status = 'review' and new.status in ('doing', 'todo') then
    perform private.notify(new.team_id, new.assignee, 'sent_back', new.project_id, new.id, coalesce(nullif(new.back_comment, ''), new.title));
  end if;
  if new.status = 'needs-you' and old.status <> 'needs-you' then
    perform private.notify(new.team_id, new.assignee, 'needs_you', new.project_id, new.id, coalesce(nullif(new.needs, ''), new.title));
  end if;
  return null;
end $$;
create or replace function private.on_message() returns trigger
language plpgsql security definer set search_path = '' as $$
declare m record; v_assignee uuid; v_told uuid[] := '{}';
begin
  if current_setting('tasky.restoring', true) = 'on' then return null; end if;
  for m in select mm.user_id, mm.name from public.members mm where mm.team_id = new.team_id loop
    if lower(new.body) ~ ('(^|[^[:alnum:]_])@' || regexp_replace(lower(m.name), '([^[:alnum:] ])', '\\\1', 'g') || '($|[^[:alnum:]_])') then
      v_told := v_told || m.user_id;
      perform private.notify(new.team_id, m.user_id, 'mention', new.project_id, new.task_id, left(new.body, 200));
    end if;
  end loop;
  if new.task_id is not null then
    select t.assignee into v_assignee from public.tasks t where t.team_id = new.team_id and t.project_id = new.project_id and t.id = new.task_id;
    if v_assignee is not null and not (v_assignee = any (v_told)) then
      perform private.notify(new.team_id, v_assignee, 'message', new.project_id, new.task_id, left(new.body, 200));
    end if;
  end if;
  return null;
end $$;

-- Restore a backup onto an empty team (no projects, nothing in the trash). The app first uploads the files to Storage
-- under this team's paths and sends the rows here with those paths. People who still have an account in this
-- Supabase project come back with their role; the rest are invited (the app shows their links).
create or replace function public.restore_team(p_team uuid, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r jsonb; v_uid uuid; v_back integer := 0; v_invited jsonb := '[]'; v_code text; n_events integer; n_files integer; n_messages integer;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can restore a backup' using errcode = '42501'; end if;
  if coalesce(p_data ->> 'format', '') <> 'tasky-team-backup' then raise exception 'this is not a Tasky team backup' using errcode = '22023'; end if;
  if exists (select 1 from public.projects p where p.team_id = p_team) or exists (select 1 from public.trash t where t.team_id = p_team) then
    raise exception 'a backup can only be restored on an empty team (no projects, nothing in the trash)' using errcode = '42501';
  end if;
  perform set_config('tasky.restoring', 'on', true);

  insert into public.projects (team_id, id, name, status, done_when, notes, color, archived, source, created_at, updated_at)
    select p_team, x.id, x.name, x.status, x.done_when, x.notes, x.color, x.archived, x.source, coalesce(x.created_at, now()), coalesce(x.updated_at, now())
    from jsonb_populate_recordset(null::public.projects, coalesce(p_data -> 'projects', '[]')) x;
  insert into public.workflows (team_id, project_id, id, name, mission, position)
    select p_team, x.project_id, x.id, x.name, x.mission, x.position from jsonb_populate_recordset(null::public.workflows, coalesce(p_data -> 'workflows', '[]')) x;
  insert into public.tasks (team_id, project_id, id, workflow, title, mission, status, needs, needs_since, deliverables, assignee, review_note, back_comment, position)
    select p_team, x.project_id, x.id, x.workflow, x.title, x.mission, x.status, x.needs, x.needs_since, coalesce(x.deliverables, '{}'),
      case when exists (select 1 from auth.users u where u.id = x.assignee) then x.assignee end, x.review_note, x.back_comment, x.position
    from jsonb_populate_recordset(null::public.tasks, coalesce(p_data -> 'tasks', '[]')) x;
  -- History, message and file ids are unique across the whole database: if one already exists (same Supabase
  -- project), a new id is used.
  insert into public.events (id, team_id, at, actor, actor_name, kind, project_id, task_id, data)
    select case when exists (select 1 from public.events e where e.id = x.id) then left(x.id, 60) || '_' || left(replace(p_team::text, '-', ''), 12) else x.id end,
      p_team, x.at, x.actor, x.actor_name, x.kind, x.project_id, x.task_id, coalesce(x.data, '{}')
    from jsonb_populate_recordset(null::public.events, coalesce(p_data -> 'events', '[]')) x;
  get diagnostics n_events = row_count;
  insert into public.messages (id, team_id, project_id, task_id, author, author_name, body, created_at, edited_at, deleted)
    select case when exists (select 1 from public.messages m where m.id = x.id) then gen_random_uuid() else x.id end,
      p_team, x.project_id, x.task_id, x.author, x.author_name, x.body, x.created_at, x.edited_at, x.deleted
    from jsonb_populate_recordset(null::public.messages, coalesce(p_data -> 'messages', '[]')) x;
  get diagnostics n_messages = row_count;
  insert into public.files (id, team_id, project_id, task_id, name, version, kind, path, size, mime, note, uploaded_by, uploaded_by_name, uploaded_at, deleted, deleted_by)
    select case when exists (select 1 from public.files f where f.id = x.id) then gen_random_uuid() else x.id end,
      p_team, x.project_id, x.task_id, x.name, x.version, x.kind, x.path, x.size, x.mime, x.note, x.uploaded_by, x.uploaded_by_name, x.uploaded_at, x.deleted, x.deleted_by
    from jsonb_populate_recordset(null::public.files, coalesce(p_data -> 'files', '[]')) x;
  get diagnostics n_files = row_count;
  insert into public.trash (team_id, id, kind, project_id, task_id, name, data, deleted_at, deleted_by, deleted_by_name)
    select p_team, x.id, x.kind, x.project_id, x.task_id, x.name, coalesce(x.data, '{}'), x.deleted_at, x.deleted_by, x.deleted_by_name
    from jsonb_populate_recordset(null::public.trash, coalesce(p_data -> 'trash', '[]')) x;

  -- People: with an account → back with their role; without one → an invitation with their role.
  for r in select * from jsonb_array_elements(coalesce(p_data -> 'members', '[]') || coalesce(p_data -> 'invitations', '[]')) loop
    if lower(r ->> 'email') = lower(coalesce((select u.email from auth.users u where u.id = (select auth.uid())), '')) then continue; end if;
    select u.id into v_uid from auth.users u where lower(u.email) = lower(r ->> 'email') limit 1;
    if v_uid is not null and r ? 'user_id' then
      insert into public.members (team_id, user_id, email, name, role, ship_shape, ship_color, timezone, onboarded)
        values (p_team, v_uid, lower(r ->> 'email'), left(coalesce(nullif(r ->> 'name', ''), split_part(r ->> 'email', '@', 1)), 60), r ->> 'role',
          r ->> 'ship_shape', r ->> 'ship_color', r ->> 'timezone', coalesce((r ->> 'onboarded')::boolean, false))
        on conflict do nothing;
      v_back := v_back + 1;
    elsif not exists (select 1 from public.invitations i where i.team_id = p_team and lower(i.email) = lower(r ->> 'email')) then
      insert into public.invitations (team_id, email, role, invited_by) values (p_team, lower(r ->> 'email'), case when r ->> 'role' = 'owner' then 'member' else r ->> 'role' end, (select auth.uid()))
        returning code into v_code;
      v_invited := v_invited || jsonb_build_object('email', lower(r ->> 'email'), 'role', case when r ->> 'role' = 'owner' then 'member' else r ->> 'role' end, 'code', v_code);
    end if;
    v_uid := null;
  end loop;
  perform set_config('tasky.restoring', 'off', true);
  return jsonb_build_object('projects', jsonb_array_length(coalesce(p_data -> 'projects', '[]')), 'tasks', jsonb_array_length(coalesce(p_data -> 'tasks', '[]')),
    'events', n_events, 'messages', n_messages, 'files', n_files, 'members', v_back, 'invited', v_invited);
end $$;

revoke all on function public.purge_trash(uuid, text), public.offboard_member(uuid, uuid, jsonb), public.export_team(uuid), public.restore_team(uuid, jsonb) from anon, public;
grant execute on function public.purge_trash(uuid, text), public.offboard_member(uuid, uuid, jsonb), public.export_team(uuid), public.restore_team(uuid, jsonb) to authenticated;

alter publication supabase_realtime add table public.trash;
