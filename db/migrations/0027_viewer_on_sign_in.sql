-- Tasky · Team mode · 0027: "Look around as a viewer" on the sign-in screen. Runs after 0026. Adds a column and two
-- functions. Does not change data.
--
-- Until now a visitor could only get in through the link with its token (#view=…). Now the team lead can turn on
-- "Viewers: on": the link is enabled and, in addition, the sign-in screen shows "Look around as a viewer" to anyone.
-- - viewer_links.on_signin: whether the sign-in screen offers the button.
-- - public.viewer_signin_link(): with the public key, returns the token of the team that offers it (only if there is
--   exactly one, and only while the link is on). This is the same thing the team lead already shares with the link: the
--   visitor view (text only, no prices, nothing to change).
-- - public.viewer_signin_set(p_team, p_on): the team lead's switch (turns the link and the button on or off together).

alter table public.viewer_links add column if not exists on_signin boolean not null default false;

-- viewer_link also says whether the sign-in screen offers the button.
create or replace function public.viewer_link(p_team uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v public.viewer_links;
begin
  if not private.is_owner(p_team) then raise exception 'only the team lead manages the viewer link' using errcode = '42501'; end if;
  select * into v from public.viewer_links l where l.team_id = p_team;
  if v.team_id is null then return jsonb_build_object('enabled', false, 'token', null, 'onSignin', false); end if;
  return jsonb_build_object('enabled', v.enabled, 'token', v.token, 'onSignin', v.on_signin);
end $$;
revoke all on function public.viewer_link(uuid) from anon, public;
grant execute on function public.viewer_link(uuid) to authenticated;

create or replace function public.viewer_signin_link() returns text
language sql stable security definer set search_path = '' as $$
  select case when count(*) = 1 then max(v.token) else null end from public.viewer_links v where v.enabled and v.on_signin
$$;
revoke all on function public.viewer_signin_link() from public;
grant execute on function public.viewer_signin_link() to anon, authenticated;

create or replace function public.viewer_signin_set(p_team uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the team lead turns viewers on or off' using errcode = '42501'; end if;
  insert into public.viewer_links (team_id, enabled, on_signin) values (p_team, coalesce(p_on, false), coalesce(p_on, false))
    on conflict (team_id) do update set enabled = coalesce(p_on, false), on_signin = coalesce(p_on, false), updated_at = now();
  if not coalesce(p_on, false) then update public.viewer_sessions s set left_at = coalesce(s.left_at, now()) where s.team_id = p_team and s.left_at is null; end if;
  perform private.owner_log_add(p_team, 'viewer', case when p_on then 'You turned viewers on (the sign-in screen offers Look around as a viewer)' else 'You turned viewers off' end, '{}');
  return public.viewer_link(p_team);
end $$;
revoke all on function public.viewer_signin_set(uuid, boolean) from anon, public;
grant execute on function public.viewer_signin_set(uuid, boolean) to authenticated;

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
  return jsonb_build_object('version', 27, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;
