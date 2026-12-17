-- Tasky · Team mode · 0015: Viewer mode through a link. Runs after 0014. Adds two tables, functions and the rules for
-- the visitors' live channel.
--
-- A visitor with no account can watch the project without changing anything, if the team lead has the "Viewer link" on.
-- - public.viewer_links: one link per team (token) that the team lead turns on, off and regenerates. Only they read it.
-- - The visitor has no Supabase session: they use the public (anon) key and the token. They read through a separate
--   route, public.viewer_data, which returns text fields only: projects, workflows and, for each task, title, mission,
--   "Done when", status and the first name of whoever has it. Never prices, materials, wallets, budget, cash outs,
--   suggestions, agents, agent time, files, internal notes, emails, history or anyone's local time.
--   Once the link is turned off or regenerated, that route stops answering immediately.
-- - public.viewer_sessions: each visitor gets the next free number ("Viewer 3"). Their name (optional) is seen only by
--   the team lead, in the history ("Viewer 3 joined (Carla)", "Viewer 2 joined · stayed 6 min").
-- - The visitors' live channel is "view:<token>": visitors and members join it; it carries only first names and ship
--   positions (what the apps send). The team channel is still members only.

create table if not exists public.viewer_links (
  team_id uuid primary key references public.teams(id) on delete cascade,
  token text not null unique default (replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '')),
  enabled boolean not null default false,
  updated_at timestamptz not null default now()
);
alter table public.viewer_links enable row level security;
revoke all on public.viewer_links from anon, authenticated, public;
grant select on public.viewer_links to authenticated;
drop policy if exists viewer_links_select on public.viewer_links;
create policy viewer_links_select on public.viewer_links for select to authenticated using ((select private.is_owner(team_id)));

create table if not exists public.viewer_sessions (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  n integer not null check (n > 0),
  name text not null default '' check (length(name) <= 40),
  joined_at timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  left_at timestamptz
);
create index if not exists viewer_sessions_team on public.viewer_sessions (team_id, left_at, last_seen);
alter table public.viewer_sessions enable row level security;
revoke all on public.viewer_sessions from anon, authenticated, public;
-- No policies: nobody reads or writes it from the app; only the functions below.

-- The team for a token, if its link is on.
create or replace function private.viewer_team(p_token text) returns uuid
language sql stable security definer set search_path = '' as $$
  select l.team_id from public.viewer_links l where l.token = coalesce(p_token, '') and l.enabled and length(coalesce(p_token, '')) >= 32
$$;
revoke all on function private.viewer_team(text) from anon, authenticated, public;

-- ---- Team lead: turn the link on, off and regenerate it ----
create or replace function public.viewer_link(p_team uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v public.viewer_links;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner manages the viewer link' using errcode = '42501'; end if;
  select * into v from public.viewer_links l where l.team_id = p_team;
  if v.team_id is null then return jsonb_build_object('enabled', false, 'token', null); end if;
  return jsonb_build_object('enabled', v.enabled, 'token', v.token);
end $$;
create or replace function public.viewer_link_set(p_team uuid, p_enabled boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner manages the viewer link' using errcode = '42501'; end if;
  insert into public.viewer_links (team_id, enabled) values (p_team, coalesce(p_enabled, false))
    on conflict (team_id) do update set enabled = coalesce(p_enabled, false), updated_at = now();
  if not coalesce(p_enabled, false) then update public.viewer_sessions s set left_at = coalesce(s.left_at, now()) where s.team_id = p_team and s.left_at is null; end if;
  perform private.owner_log_add(p_team, 'viewer', case when p_enabled then 'You turned the viewer link on' else 'You turned the viewer link off' end, '{}');
  return public.viewer_link(p_team);
end $$;
create or replace function public.viewer_link_regenerate(p_team uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner manages the viewer link' using errcode = '42501'; end if;
  insert into public.viewer_links (team_id, enabled) values (p_team, true) on conflict (team_id) do nothing;
  update public.viewer_links l set token = replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', ''), updated_at = now() where l.team_id = p_team;
  update public.viewer_sessions s set left_at = coalesce(s.left_at, now()) where s.team_id = p_team and s.left_at is null;
  perform private.owner_log_add(p_team, 'viewer', 'You made a new viewer link (the old one stopped working)', '{}');
  return public.viewer_link(p_team);
end $$;
revoke all on function public.viewer_link(uuid), public.viewer_link_set(uuid, boolean), public.viewer_link_regenerate(uuid) from anon, public;
grant execute on function public.viewer_link(uuid), public.viewer_link_set(uuid, boolean), public.viewer_link_regenerate(uuid) to authenticated;

-- Members (not visitors) also join the visitors' channel to see and be seen: this returns the channel token.
create or replace function public.viewer_topic(p_team uuid) returns text
language sql stable security definer set search_path = '' as $$
  select case when private.is_writer(p_team) then (select 'view:' || l.token from public.viewer_links l where l.team_id = p_team and l.enabled) end
$$;
revoke all on function public.viewer_topic(uuid) from anon, public;
grant execute on function public.viewer_topic(uuid) to authenticated;

-- ---- Visitor (public key + token) ----
-- Is the link valid? Reveals only the team name.
create or replace function public.viewer_check(p_token text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select case when private.viewer_team(p_token) is null then jsonb_build_object('ok', false)
    else jsonb_build_object('ok', true, 'team', (select t.name from public.teams t where t.id = private.viewer_team(p_token))) end
$$;

-- Join: the next free number. First, close and log the visits that stopped sending signals (2 minutes).
create or replace function public.viewer_join(p_token text, p_name text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_team uuid := private.viewer_team(p_token); v_n int := 1; v_id uuid; v_old record; v_name text := left(btrim(coalesce(p_name, '')), 40);
begin
  if v_team is null then raise exception 'the viewer link is off' using errcode = '42501'; end if;
  for v_old in select * from public.viewer_sessions s where s.team_id = v_team and s.left_at is null and s.last_seen < now() - interval '2 minutes' loop
    update public.viewer_sessions s set left_at = v_old.last_seen where s.id = v_old.id;
    insert into public.owner_log (team_id, actor_name, kind, text, data) values (v_team, 'Viewer ' || v_old.n, 'viewer',
      'Viewer ' || v_old.n || ' joined · stayed ' || greatest(1, round(extract(epoch from (v_old.last_seen - v_old.joined_at)) / 60))::int || ' min', jsonb_build_object('n', v_old.n));
  end loop;
  while exists (select 1 from public.viewer_sessions s where s.team_id = v_team and s.left_at is null and s.n = v_n) loop v_n := v_n + 1; end loop;
  insert into public.viewer_sessions (team_id, n, name) values (v_team, v_n, v_name) returning id into v_id;
  insert into public.owner_log (team_id, actor_name, kind, text, data) values (v_team, 'Viewer ' || v_n, 'viewer',
    'Viewer ' || v_n || ' joined' || case when v_name <> '' then ' (' || v_name || ')' else '' end, jsonb_build_object('n', v_n, 'session', v_id));
  return jsonb_build_object('session', v_id, 'n', v_n, 'team', (select t.name from public.teams t where t.id = v_team), 'topic', 'view:' || p_token);
end $$;

create or replace function public.viewer_leave(p_token text, p_session uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare v_team uuid := private.viewer_team(p_token); v public.viewer_sessions;
begin
  if v_team is null then return; end if;
  update public.viewer_sessions s set left_at = now(), last_seen = now() where s.id = p_session and s.team_id = v_team and s.left_at is null returning * into v;
  if v.id is null then return; end if;
  insert into public.owner_log (team_id, actor_name, kind, text, data) values (v_team, 'Viewer ' || v.n, 'viewer',
    'Viewer ' || v.n || ' joined · stayed ' || greatest(1, round(extract(epoch from (now() - v.joined_at)) / 60))::int || ' min', jsonb_build_object('n', v.n));
end $$;

-- What a visitor can read: text fields only. Each read keeps their visit alive.
create or replace function public.viewer_data(p_token text, p_session uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_team uuid := private.viewer_team(p_token);
begin
  if v_team is null then raise exception 'the viewer link is off' using errcode = '42501'; end if;
  if p_session is not null then
    update public.viewer_sessions s set last_seen = now() where s.id = p_session and s.team_id = v_team and s.left_at is null;
    if not found then raise exception 'this visit ended: open the viewer link again' using errcode = '42501'; end if;
  end if;
  return jsonb_build_object(
    'team', (select t.name from public.teams t where t.id = v_team),
    'projects', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'status', p.status) order by p.created_at) from public.projects p where p.team_id = v_team and not coalesce(p.archived, false)), '[]'::jsonb),
    'workflows', coalesce((select jsonb_agg(jsonb_build_object('project_id', w.project_id, 'id', w.id, 'name', w.name, 'mission', w.mission, 'universe', coalesce(w.universe, ''), 'after', coalesce(w.after_wf, ''), 'position', w.position) order by w.position)
      from public.workflows w join public.projects p on p.team_id = w.team_id and p.id = w.project_id where w.team_id = v_team and not coalesce(p.archived, false)), '[]'::jsonb),
    'tasks', coalesce((select jsonb_agg(jsonb_build_object('project_id', t.project_id, 'id', t.id, 'workflow', t.workflow, 'title', t.title, 'mission', t.mission, 'done_when', coalesce(t.done_when, ''),
        'status', t.status, 'after', coalesce(t.after_task, ''), 'position', t.position, 'owner', coalesce(split_part(btrim(m.name), ' ', 1), '')) order by t.position)
      from public.tasks t join public.projects p on p.team_id = t.team_id and p.id = t.project_id left join public.members m on m.team_id = t.team_id and m.user_id = t.assignee
      where t.team_id = v_team and not coalesce(p.archived, false)), '[]'::jsonb));
end $$;
revoke all on function public.viewer_check(text), public.viewer_join(text, text), public.viewer_leave(text, uuid), public.viewer_data(text, uuid) from public;
grant execute on function public.viewer_check(text), public.viewer_join(text, text), public.viewer_leave(text, uuid), public.viewer_data(text, uuid) to anon, authenticated;

-- ---- The visitors' live channel: "view:<token>" (presence only; nobody sends broadcasts) ----
-- The private schema is out of anon's reach (0007), so the topic check lives in public. It only answers yes or no.
create or replace function public.viewer_topic_ok(p_topic text) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce(p_topic, '') like 'view:%' and private.viewer_team(substr(p_topic, 6)) is not null
$$;
revoke all on function public.viewer_topic_ok(text) from public;
grant execute on function public.viewer_topic_ok(text) to anon, authenticated;
drop policy if exists tasky_viewer_presence_select on realtime.messages;
drop policy if exists tasky_viewer_presence_insert on realtime.messages;
create policy tasky_viewer_presence_select on realtime.messages for select to anon, authenticated using (
  realtime.messages.extension = 'presence' and (select public.viewer_topic_ok(realtime.topic()))
);
create policy tasky_viewer_presence_insert on realtime.messages for insert to anon, authenticated with check (
  realtime.messages.extension = 'presence' and (select public.viewer_topic_ok(realtime.topic()))
);
