-- Tasky · Team mode · 0008: the private channel for live changes. Runs after 0007. Does not touch data.
--
-- Why: the production project has Realtime → Settings → "Allow public access" turned off, and Realtime rejects any
-- channel that is not private ("PrivateOnly: This project only allows private channels"). The app received the
-- team's changes (postgres_changes) on a public channel, "db:<id>": the channel failed and the app reported itself
-- offline, so the team lead could not edit or import. Now that channel is private and is called "team:<id>:db"
-- (it cannot be "team:<id>", which is the presence channel: the library would merge the two into one).
--
-- When joining a private channel, Realtime checks the person's session against the realtime.messages read policy
-- (tasky_channel_read, from 0007), which calls private.channel_member. Here that function also accepts the changes
-- topic. Each change still arrives filtered by its table's RLS, as before.
-- Writing to that topic (announcing yourself in presence, broadcast) has no use in the app; the 0007 write policy
-- allows only presence, and only for members.
create or replace function private.channel_member(p_topic text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.members m
    where m.user_id = (select auth.uid())
      and p_topic in ('team:' || m.team_id::text, 'team:' || m.team_id::text || ':db')
  )
$$;
revoke all on function private.channel_member(text) from anon, public;
grant execute on function private.channel_member(text) to authenticated;
