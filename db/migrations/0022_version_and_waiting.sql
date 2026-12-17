-- Tasky · Team mode · 0022: the database version and "Waiting on you" computed on the server. Runs after 0021.
-- Adds three functions. Does not change data.
--
-- - public.tasky_schema(): which migrations are missing, by checking that their tables, columns and functions exist. The
--   app calls it on sign-in: the team lead sees "Database update needed: apply migrations …"; a member sees "Tasky is
--   being updated…". This way nobody gets a bare "Could not find the function … in the schema cache". Every new
--   migration updates this function.
-- - public.tasky_rpc_signatures(): the name and arguments of every public function. service_role only: the security
--   check compares every call the app makes with what exists in the database.
-- - public.waiting_on_me(p_team): what is waiting for the caller, and nothing else. Team lead: deliveries to review and
--   tasks in Needs you. Member: what the team lead asked them to check ("Check this"), their tasks in progress and their
--   waiting agents. Viewer: nothing.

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
  return jsonb_build_object('version', 22, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;

create or replace function public.tasky_rpc_signatures() returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('name', p.proname, 'args', coalesce(to_jsonb(p.proargnames[1:p.pronargs]), '[]'::jsonb), 'defaults', p.pronargdefaults) order by p.proname), '[]'::jsonb)
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'
$$;
revoke all on function public.tasky_rpc_signatures() from anon, authenticated, public;
grant execute on function public.tasky_rpc_signatures() to service_role;

create or replace function public.waiting_on_me(p_team uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v_owner boolean;
begin
  if v_me is null or not private.is_member(p_team) then raise exception 'not in this team' using errcode = '42501'; end if;
  if not private.is_writer(p_team) then return '[]'::jsonb; end if;
  v_owner := private.is_owner(p_team);
  return coalesce((select jsonb_agg(x order by x ->> 'rank', x ->> 'since') from (
    -- Team lead: deliveries to review and Needs you (except "Agent waiting" on someone else's agent: that one waits for
    -- its owner).
    select jsonb_build_object('kind', case when t.status = 'review' then 'review' else 'needs' end, 'rank', case when t.status = 'review' then '1' else '2' end,
      'project', t.project_id, 'task', t.id, 'since', coalesce(t.needs_since, t.updated_at)) x
    from public.tasks t
    where v_owner and t.team_id = p_team and (t.status = 'review' or (t.status = 'needs-you' and (t.needs <> 'Agent waiting' or t.assignee is null or t.assignee = v_me)))
    union all
    -- Member: their own tasks.
    select jsonb_build_object('kind', case when t.status = 'needs-you' then 'agent' when t.back_comment <> '' then 'check' else 'doing' end,
      'rank', case when t.back_comment <> '' then '1' when t.status = 'needs-you' then '2' else '3' end,
      'project', t.project_id, 'task', t.id, 'since', coalesce(t.needs_since, t.updated_at))
    from public.tasks t
    where not v_owner and t.team_id = p_team and t.assignee = v_me and (t.status = 'doing' or (t.status = 'needs-you' and t.needs = 'Agent waiting'))
  ) q), '[]'::jsonb);
end $$;
revoke all on function public.waiting_on_me(uuid) from anon, public;
grant execute on function public.waiting_on_me(uuid) to authenticated;
