-- Tasky · Team mode · 0005: live agent activity.
-- Run after 0004, on a database already in use: adds columns with default values, and functions. Deletes nothing.
--   - agents.activity: what the agent is doing now (a summary; never content, prompts or commands).
--   - members.agent_sharing: how much each person shares with the team:
--       'status' (Status only), 'tools' (Status and tools, the default) or 'files' (Status, tools and file names).
--   The SERVER trims the activity to that level (the app doing it is not enough): on every agent that is saved and
--   on the summary of every session kept in the history ('agentSession' events).

alter table public.agents add column if not exists activity jsonb not null default '{}';
alter table public.agents drop constraint if exists agents_activity_size;
alter table public.agents add constraint agents_activity_size check (pg_column_size(activity) < 8192);
alter table public.members add column if not exists agent_sharing text not null default 'tools';
alter table public.members drop constraint if exists members_agent_sharing;
alter table public.members add constraint members_agent_sharing check (agent_sharing in ('status', 'tools', 'files'));

-- What may be shared from an activity, by level. Only known keys pass, with a fixed shape.
create or replace function private.share_activity(p_act jsonb, p_level text) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare v jsonb := '{}'; v_line jsonb; v_tools jsonb := '{}'; k text; n jsonb; v_files jsonb := '[]'; f jsonb;
begin
  if p_act is null or jsonb_typeof(p_act) <> 'object' then return '{}'; end if;
  if p_act ->> 'state' in ('working', 'waiting', 'paused') then v := v || jsonb_build_object('state', p_act ->> 'state'); end if;
  if p_act ->> 'waiting' in ('permission', 'answer') then v := v || jsonb_build_object('waiting', p_act ->> 'waiting'); end if;
  if jsonb_typeof(p_act -> 'since') = 'number' then v := v || jsonb_build_object('since', p_act -> 'since'); end if;
  if jsonb_typeof(p_act -> 'workingSince') = 'number' then v := v || jsonb_build_object('workingSince', p_act -> 'workingSince'); end if;
  if jsonb_typeof(p_act -> 'subagents') = 'number' then v := v || jsonb_build_object('subagents', least(99, greatest(0, (p_act ->> 'subagents')::numeric))); end if;
  if p_level = 'status' then return v; end if;
  -- Tools: kind and counts (no files).
  v_line := p_act -> 'line';
  if jsonb_typeof(v_line) = 'object' and v_line ->> 'kind' ~ '^[a-z]{1,12}$' then
    v := v || jsonb_build_object('line', jsonb_strip_nulls(jsonb_build_object('kind', v_line ->> 'kind',
      'count', case when jsonb_typeof(v_line -> 'count') = 'number' then least(999, (v_line ->> 'count')::numeric) end,
      'file', case when p_level = 'files' and jsonb_typeof(v_line -> 'file') = 'string' then left(v_line ->> 'file', 200) end)));
  end if;
  if p_act ->> 'waitingTool' ~ '^[a-z]{1,12}$' then v := v || jsonb_build_object('waitingTool', p_act ->> 'waitingTool'); end if;
  if jsonb_typeof(p_act -> 'tools') = 'object' then
    for k, n in select * from jsonb_each(p_act -> 'tools') loop
      if k ~ '^[a-z]{1,12}$' and jsonb_typeof(n) = 'number' then v_tools := v_tools || jsonb_build_object(k, least(99999, greatest(0, (n #>> '{}')::numeric))); end if;
    end loop;
    v := v || jsonb_build_object('tools', v_tools);
  end if;
  if p_level <> 'files' then return v; end if;
  -- File names (paths relative to the project), at most 50.
  if jsonb_typeof(p_act -> 'touched') = 'array' then
    for f in select * from jsonb_array_elements(p_act -> 'touched') limit 50 loop
      if jsonb_typeof(f) = 'string' then v_files := v_files || to_jsonb(left(f #>> '{}', 200)); end if;
    end loop;
    v := v || jsonb_build_object('touched', v_files);
  end if;
  return v;
end $$;

create or replace function private.sharing_of(p_team uuid, p_user uuid) returns text
language sql stable security definer set search_path = '' as $$
  select coalesce((select m.agent_sharing from public.members m where m.team_id = p_team and m.user_id = p_user), 'status')
$$;

-- Every agent that is saved is trimmed to its owner's sharing level.
create or replace function private.guard_agent_activity() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.activity := private.share_activity(coalesce(new.activity, '{}'), private.sharing_of(new.team_id, new.owner));
  return new;
end $$;
drop trigger if exists agents_share on public.agents;
create trigger agents_share before insert or update on public.agents for each row execute function private.guard_agent_activity();

-- A session summary (history): no counts if the person shares status only; no files except at 'files'.
create or replace function private.guard_session_event() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_level text;
begin
  if new.kind <> 'agentSession' or current_setting('tasky.restoring', true) = 'on' then return new; end if;
  v_level := private.sharing_of(new.team_id, (select auth.uid()));
  if v_level = 'status' then new.data := coalesce(new.data, '{}') - 'tools' - 'files';
  elsif v_level = 'tools' then new.data := coalesce(new.data, '{}') - 'files';
  end if;
  return new;
end $$;
drop trigger if exists events_share on public.events;
create trigger events_share before insert on public.events for each row execute function private.guard_session_event();

-- Each person chooses how much they share (their own only).
create or replace function public.set_agent_sharing(p_team uuid, p_level text) returns public.members
language plpgsql security definer set search_path = '' as $$
declare v_member public.members;
begin
  if p_level not in ('status', 'tools', 'files') then raise exception 'unknown sharing level' using errcode = '22023'; end if;
  update public.members m set agent_sharing = p_level where m.team_id = p_team and m.user_id = (select auth.uid()) returning * into v_member;
  if v_member.user_id is null then raise exception 'not a member of this team' using errcode = '42501'; end if;
  -- What is already published is trimmed to the new level right away.
  update public.agents a set activity = a.activity where a.team_id = p_team and a.owner = (select auth.uid());
  return v_member;
end $$;
revoke all on function public.set_agent_sharing(uuid, text) from anon, public;
grant execute on function public.set_agent_sharing(uuid, text) to authenticated;
