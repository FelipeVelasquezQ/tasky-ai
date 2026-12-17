-- Tasky · Team mode · 0026: first names only; emails and full names are for the team lead only. Runs after 0025.
-- Adds a table and a trigger; moves data (without losing any).
--
-- Before, anyone on the team could read everyone's email and full name from public.members. Now:
-- - public.members stores only the first name (name) and an empty email. Everything that copies the name (notices,
--   messages, the ledger, the history) copies the first name from now on.
-- - public.member_contacts stores the email and full name. The team lead reads it (and each person their own row).
-- - A trigger does the split on every insert or name change, so no older function has to change.
-- Names already copied into old rows (for example, the author name of an old message) are not rewritten.

create table if not exists public.member_contacts (
  team_id uuid not null references public.teams(id) on delete cascade,
  user_id uuid not null,
  email text not null default '',
  full_name text not null default '' check (length(full_name) <= 120),
  primary key (team_id, user_id)
);
alter table public.member_contacts enable row level security;
revoke all on public.member_contacts from anon, authenticated, public;
grant select on public.member_contacts to authenticated;
drop policy if exists member_contacts_select on public.member_contacts;
create policy member_contacts_select on public.member_contacts for select to authenticated
  using ((select private.is_owner(team_id)) or user_id = (select auth.uid()));

create or replace function private.first_name(p text) returns text
language sql immutable set search_path = '' as $$
  select left(coalesce(nullif(split_part(btrim(regexp_replace(coalesce(p, ''), '\s+', ' ', 'g')), ' ', 1), ''), 'Someone'), 60)
$$;

create or replace function private.member_private() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' or new.name is distinct from old.name or coalesce(new.email, '') <> '' then
    insert into public.member_contacts (team_id, user_id, email, full_name)
      values (new.team_id, new.user_id, coalesce(nullif(new.email, ''), ''), left(btrim(coalesce(new.name, '')), 120))
      on conflict (team_id, user_id) do update set
        email = case when excluded.email <> '' then excluded.email else public.member_contacts.email end,
        full_name = case when excluded.full_name <> '' and excluded.full_name <> private.first_name(excluded.full_name) then excluded.full_name
                         when excluded.full_name <> '' and public.member_contacts.full_name = '' then excluded.full_name
                         else public.member_contacts.full_name end;
    new.name := private.first_name(new.name);
    new.email := '';
  end if;
  return new;
end $$;
drop trigger if exists members_private on public.members;
create trigger members_private before insert or update on public.members for each row execute function private.member_private();

create or replace function private.member_private_gone() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  delete from public.member_contacts c where c.team_id = old.team_id and c.user_id = old.user_id;
  return null;
end $$;
drop trigger if exists members_private_gone on public.members;
create trigger members_private_gone after delete on public.members for each row execute function private.member_private_gone();

-- Existing rows: the email and full name move to member_contacts; members keeps the first name.
insert into public.member_contacts (team_id, user_id, email, full_name)
  select m.team_id, m.user_id, m.email, left(btrim(m.name), 120) from public.members m
  on conflict (team_id, user_id) do nothing;
update public.members set name = name;

-- The history says "Team lead", not "Owner" (only the visible text; internally the role is still called owner).
create or replace function private.log_member_join() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  insert into public.owner_log (team_id, actor, actor_name, kind, text, data) values (new.team_id, new.user_id, coalesce(new.name, ''), 'member',
    coalesce(nullif(new.name, ''), 'Someone') || ' joined the team as ' || case new.role when 'owner' then 'Team lead' when 'member' then 'Member' else 'Viewer' end, jsonb_build_object('user', new.user_id));
  return new;
end $$;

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
  return jsonb_build_object('version', 26, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;
