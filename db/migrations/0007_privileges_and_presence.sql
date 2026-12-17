-- Tasky · Team mode · 0007: explicit privileges (not relying on the ones Supabase grants by default) and presence.
-- Runs after 0006. Only changes privileges and policies; does not touch data.
--
-- Why: a Supabase project grants select, insert, update and delete (in practice ALL) on every new table in public
-- to anon, authenticated and service_role by default, and EXECUTE on every new function. Migrations 0001 to 0006
-- revoked from anon and public, but not from authenticated: a "grant update (read_at)" restricted nothing, because
-- authenticated already had UPDATE on the whole table. notifications has no trigger to correct this, so each person
-- could change the type and text of their own notifications (found in a security review).
-- Source: https://supabase.com/docs/guides/database/postgres/column-level-security and the change notice
-- https://supabase.com/changelog/45329 (from 30 October 2026, future tables are no longer granted automatically).
--
-- Rule from here on: authenticated has exactly what is written below; nothing comes by default.

-- ============================================================================
-- 1. Tables: first revoke everything from anon, authenticated and public; then grant only what is needed.
-- ============================================================================
-- (REVOKE ALL on a table also removes column privileges; that is why they are granted again.)
-- service_role is left alone: it is the service key, which already bypasses RLS.
revoke all on public.teams, public.members, public.invitations, public.projects, public.workflows, public.tasks,
  public.events, public.agents, public.files, public.messages, public.notifications, public.password_resets, public.trash
  from anon, authenticated, public;

grant select on public.teams, public.members to authenticated;
grant select, insert, delete on public.invitations to authenticated;
grant select, insert, update, delete on public.projects, public.workflows, public.tasks, public.agents to authenticated;
grant select, insert on public.events to authenticated;
grant select, insert, update on public.files to authenticated;              -- trigger stamp_file: only "deleted" may change
grant select, insert on public.messages to authenticated;
grant update (body, deleted, edited_at) on public.messages to authenticated; -- trigger stamp_message sets the rest
grant select on public.notifications to authenticated;
grant update (read_at) on public.notifications to authenticated;            -- of a notification, only when it was read
grant select, insert, delete on public.trash to authenticated;
-- public.password_resets: nothing (only its functions, which are security definer).

-- ============================================================================
-- 2. Functions: EXECUTE only to whoever uses them.
-- ============================================================================
-- Those from 0001 to 0006 already revoked from anon and public; it is repeated here so it does not depend on that.
-- Only redeem_password_reset can be called without a session (the one-time link to sign back in).
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as f, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in ('accept_invitation', 'update_profile', 'set_member_role', 'remove_member',
      'set_task_status', 'take_task', 'tasky_before_user_created', 'create_password_reset', 'redeem_password_reset',
      'purge_trash', 'offboard_member', 'export_team', 'restore_team', 'set_agent_sharing', 'add_task_touched')
  loop
    execute format('revoke all on function %s from anon, public', r.f);
    if r.proname = 'tasky_before_user_created' then
      execute format('revoke all on function %s from authenticated', r.f);
      execute format('grant execute on function %s to supabase_auth_admin', r.f);
    elsif r.proname = 'redeem_password_reset' then
      execute format('grant execute on function %s to anon, authenticated', r.f);
    else
      execute format('grant execute on function %s to authenticated', r.f);
    end if;
  end loop;
end $$;
-- The private schema is not exposed by the Data API (only public is). anon has no USAGE on it; authenticated does,
-- because the policies call private.is_member and friends. bootstrap_team is only called from the SQL editor.
revoke all on schema private from anon, public;
revoke all on function private.bootstrap_team(text, text) from anon, authenticated, public;

-- Sequences: Tasky has none (ids are uuid or text).

-- ============================================================================
-- 3. Default privileges for anything created later in public
-- ============================================================================
-- What Supabase recommends to get ahead of the 30 October 2026 change. Every new table or function will have to
-- grant its own privileges, like the ones above. (EXECUTE to PUBLIC is a Postgres default that cannot be removed for
-- the public schema alone: every new function revokes it, as all of Tasky's do.) If the role running this cannot
-- change postgres's defaults, it raises a notice and continues: the code above already protects every existing table.
do $$
begin
  alter default privileges for role postgres in schema public revoke all on tables from anon, authenticated;
  alter default privileges for role postgres in schema public revoke all on sequences from anon, authenticated;
  alter default privileges for role postgres in schema public revoke all on functions from anon, authenticated;
exception when others then
  raise notice 'Tasky 0007: the default privileges were not changed (%); the existing tables are protected anyway.', sqlerrm;
end $$;

-- ============================================================================
-- 4. Presence: the private "team:<id>" channel
-- ============================================================================
-- When joining a private channel, Realtime checks with the person's session whether they can read messages on that
-- topic for broadcast and, if the channel has presence, for presence; it lets them in if either can be read
-- (docs: https://supabase.com/docs/guides/realtime/authorization). The 0001 policy depended on casting the topic
-- to uuid; now it is compared as text (an odd topic is no longer an error, just a "no") and members may read both
-- broadcast and presence. Writing (announcing yourself in presence) is still presence only.
-- Nobody may send broadcast: reading it exposes nothing.
create or replace function private.channel_member(p_topic text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.members m where m.user_id = (select auth.uid()) and 'team:' || m.team_id::text = p_topic)
$$;
revoke all on function private.channel_member(text) from anon, public;
grant execute on function private.channel_member(text) to authenticated;

drop policy if exists tasky_presence_select on realtime.messages;
drop policy if exists tasky_presence_insert on realtime.messages;
drop policy if exists tasky_channel_read on realtime.messages;
drop policy if exists tasky_presence_write on realtime.messages;
create policy tasky_channel_read on realtime.messages for select to authenticated using (
  realtime.messages.extension in ('presence', 'broadcast') and (select private.channel_member((select realtime.topic())))
);
create policy tasky_presence_write on realtime.messages for insert to authenticated with check (
  realtime.messages.extension = 'presence' and (select private.channel_member((select realtime.topic())))
);
