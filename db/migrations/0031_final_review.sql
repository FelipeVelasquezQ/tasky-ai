-- Tasky · Team mode · 0031: the final pass before release. Runs after 0030. Adds a private table, a trigger and
-- functions; replaces take_it, review_task, viewer_data, viewer_join, viewer_topic, channel_member, stamp_file,
-- guard_paid_done, export_team, restore_team, create_password_reset, the chat and announcement notices, and the read
-- rules for projects, workflows, tasks, history, messages and people. Fixes impossible data ONCE (below).
--
-- - Needs you is not taken: a "Needs you" task waits for the team lead; a member cannot take it (the team lead
--   resolves it first).
-- - Nothing in progress without a person: a task is never In progress or In review without an assignee. A trigger
--   enforces it on every insert and update (it moves the task to Open), and the tasks already in that state are fixed
--   here, with one line per project in the team lead's history ("Data fix: …", with the ids).
-- - Approval says why it did not pay: when review_task approves without paying, it says why: 'no_reward' (no price),
--   'already_paid' (that person was already paid for that task) or 'no_person'. Payment is once per person and task
--   (before, once per task: if someone else redid it, they were not paid). The history line says what was actually
--   paid. guard_paid_done can no longer be bypassed by lowering the price to 0 in the same change that moves the task
--   to Done.
-- - Audit fixes: a file's path must belong to its own task (before, a row could point to another task's file and
--   download it); viewer_join accepts at most 20 new visits per minute per team; the backup also keeps the payment
--   ledger, chat, announcements, task details, budget, suggestions and the team lead's history; nobody comes back as
--   team lead from a backup; the team lead cannot create password links for someone in another team or for another
--   team lead.
-- - The viewer sees only the universe: what a viewer receives (by link or with a Viewer account) is, per task, its
--   status (done / doing / todo) and its galaxy, with opaque ids that are not the real ids: no text, prices, people
--   or agents. A Viewer account no longer reads the team tables (projects, workflows, tasks, history, messages,
--   people), only its own members row, and it does not join the team channels.
--   - private.view_salts: a random key per team, out of the API's reach (private schema). The opaque ids (md5) are
--     computed with it: stable while the team exists, impossible to guess from outside.
--   - public.viewer_data(token, session): the path for a visitor with a link, now with the minimal universe.
--   - public.viewer_view(team): the same path for an account with the Viewer role.
--   - public.viewer_keys(team): for the team (not viewers): the mapping from real ids to opaque ones, so their ships
--     in the visitors' channel can say which planet they are heading to without revealing which task it is.

-- ============================================================================ Nothing in progress without a person
create or replace function private.no_orphan_work() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.assignee is null and new.status in ('doing', 'review') then
    new.status := 'todo';
    new.review_note := '';
  end if;
  return new;
end $$;
revoke all on function private.no_orphan_work() from anon, authenticated, public;
drop trigger if exists tasks_no_orphan_work on public.tasks;
create trigger tasks_no_orphan_work before insert or update on public.tasks for each row execute function private.no_orphan_work();

-- One-time fix: tasks already in that state move to Open, and the team lead sees it in their history.
do $$
declare r record;
begin
  for r in
    select t.team_id, t.project_id, string_agg(t.id || ' (' || case t.status when 'doing' then 'In progress' else 'In review' end || ')', ', ' order by t.id) as ids, count(*) as n
    from public.tasks t where t.assignee is null and t.status in ('doing', 'review') group by t.team_id, t.project_id
  loop
    update public.tasks t set status = 'todo' where t.team_id = r.team_id and t.project_id = r.project_id and t.assignee is null and t.status in ('doing', 'review');
    insert into public.owner_log (team_id, actor, actor_name, kind, text, data)
      values (r.team_id, null, 'Tasky', 'fix', left('Data fix: ' || r.n || case when r.n = 1 then ' task was' else ' tasks were' end || ' in progress or in review with nobody on it, now Open: ' || r.ids, 1000),
        jsonb_build_object('project', r.project_id, 'count', r.n));
  end loop;
end $$;

-- ============================================================================ Needs you is not taken
create or replace function public.take_it(p_team uuid, p_project text, p_task text) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_role text := private.role_in(p_team); v_task public.tasks; v_me uuid := (select auth.uid());
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you cannot take tasks' using errcode = '42501'; end if;
  perform private.lock_person(p_team, v_me);
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task for update;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if v_role <> 'owner' and coalesce(v_task.reward, 0) > 0 and not coalesce(v_task.ready, false) then
    raise exception 'this task is not ready yet: the team lead is still preparing it' using errcode = '42501';
  end if;
  if v_task.status in ('review', 'done') then raise exception 'this task is not open' using errcode = '42501'; end if;
  -- 0031: "Needs you" waits for the team lead; until they resolve it, a member cannot take it.
  if v_role <> 'owner' and v_task.status = 'needs-you' then raise exception 'this task is waiting for the team lead' using errcode = '42501'; end if;
  if v_task.assignee is not null and v_task.assignee <> v_me then raise exception 'that task already has someone' using errcode = '42501'; end if;
  if private.task_locked(p_team, p_project, p_task) then raise exception 'this task is locked until the task or workflow before it is finished' using errcode = '42501'; end if;
  if v_role = 'member' then
    if coalesce(v_task.reward, 0) = 0 then raise exception 'tasks without a price belong to the owner' using errcode = '42501'; end if;
    if private.doing_count(p_team, v_me, p_task) >= 2 then raise exception 'you already have two tasks in progress: finish one first' using errcode = '42501'; end if;
  end if;
  update public.tasks t set assignee = v_me, status = 'doing', needs = '', needs_since = null
    where t.team_id = p_team and t.project_id = p_project and t.id = p_task returning * into v_task;
  perform private.owner_log_add(p_team, 'take', coalesce(private.my_name(p_team), '') || ' took ' || v_task.id || ' · ' || v_task.title, jsonb_build_object('project', p_project, 'task', p_task));
  return v_task;
end $$;
revoke all on function public.take_it(uuid, text, text) from anon, public;
grant execute on function public.take_it(uuid, text, text) to authenticated;

-- ============================================================================ Approval says why it did not pay
create or replace function public.review_task(p_team uuid, p_project text, p_task text, p_decision text, p_note text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_task public.tasks; v_who text; v_reward int; v_budget jsonb; v_count int; v_roll double precision;
  v_mat text; v_val int; v_left int; v_bonus jsonb := null; v_unpaid text := null;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner reviews' using errcode = '42501'; end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task for update;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if v_task.status <> 'review' then raise exception 'this task is not waiting for review' using errcode = '42501'; end if;
  if v_task.assignee is not null then perform private.lock_person(p_team, v_task.assignee); end if;
  v_who := coalesce((select m.name from public.members m where m.team_id = p_team and m.user_id = v_task.assignee), 'someone');
  v_reward := coalesce(v_task.reward, 0);
  if p_decision = 'approve' then
    if v_reward > 0 and v_task.assignee is not null then
      v_budget := private.budget_of(p_team, p_project);
      if (v_budget ->> 'set')::boolean and (v_budget ->> 'free')::int < 0 then
        raise exception 'the budget would go below zero: raise the budget first (Free is $%)', (v_budget ->> 'free') using errcode = '42501';
      end if;
    end if;
    perform set_config('tasky.approving', 'on', true);
    update public.tasks t set status = 'done', back_comment = '' where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform set_config('tasky.approving', 'off', true);
    -- 0031: a task is paid once per person (before, once in total: if someone else redid it, they were not paid).
    if v_reward <= 0 then v_unpaid := 'no_reward'; v_reward := 0;
    elsif v_task.assignee is null then v_unpaid := 'no_person'; v_reward := 0;
    elsif exists (select 1 from public.ledger l where l.team_id = p_team and l.project_id = p_project and l.task_id = v_task.id and l.kind = 'pay' and l.user_id = v_task.assignee) then
      v_unpaid := 'already_paid'; v_reward := 0;
    end if;
    -- The history line says what was actually paid.
    perform private.owner_log_add(p_team, 'approve', 'You approved ' || v_task.id || ' · ' || v_task.title || ' (' || v_who || ')'
      || case when v_reward > 0 then ' · paid $' || v_reward when v_unpaid = 'already_paid' then ' · already paid once: no second payment' else ' · no payment (no reward)' end,
      jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee, 'amount', v_reward));
    if v_reward > 0 and v_task.assignee is not null then
      insert into public.ledger (team_id, project_id, user_id, user_name, kind, task_id, task_title, iron, crystal, amount, created_by)
        values (p_team, p_project, v_task.assignee, v_who, 'pay', v_task.id, left(v_task.title, 200), v_reward / 5, v_reward / 5 * 2, v_reward, (select auth.uid()));
      select count(*) into v_count from public.ledger l where l.team_id = p_team and l.user_id = v_task.assignee and l.kind = 'pay';
      if v_count % 4 = 0 then
        v_roll := random();
        if v_roll < 0.6 then v_mat := 'iron'; v_val := 1; elsif v_roll < 0.9 then v_mat := 'crystal'; v_val := 2; else v_mat := 'gold'; v_val := 5; end if;
        v_left := private.bonus_left(p_team, p_project);
        if v_left >= v_val then
          insert into public.bonus_spins (team_id, project_id, user_id, source, task_id, material, amount)
            values (p_team, p_project, v_task.assignee, 'tasks', v_task.id, v_mat, v_val);
          v_bonus := jsonb_build_object('ready', true);
          insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
            values (p_team, v_task.assignee, 'bonus', p_project, v_task.id, (select auth.uid()), coalesce(private.my_name(p_team), ''), 'Bonus ready: open your gift and spin the wheel');
        else
          insert into public.ledger (team_id, project_id, user_id, user_name, kind, task_id, task_title, note, created_by)
            values (p_team, p_project, v_task.assignee, v_who, 'bonus_empty', v_task.id, left(v_task.title, 200), 'The bonus pool is empty', (select auth.uid()));
          v_bonus := jsonb_build_object('empty', true);
        end if;
      end if;
    end if;
  elsif p_decision = 'check' then
    if coalesce(btrim(p_note), '') = '' then raise exception 'write what to check' using errcode = '22023'; end if;
    update public.tasks t set status = 'doing', back_comment = left(btrim(p_note), 2000) where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform private.owner_log_add(p_team, 'check', 'You asked ' || v_who || ' to check ' || v_task.id || ' · ' || v_task.title, jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee));
  elsif p_decision = 'reject' then
    update public.tasks t set status = 'todo', assignee = null, back_comment = left(coalesce(btrim(p_note), ''), 2000), review_note = '' where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform private.owner_log_add(p_team, 'reject', 'You rejected ' || v_task.id || ' · ' || v_task.title || ' (' || v_who || ')', jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee));
    if v_task.assignee is not null then
      insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
        values (p_team, v_task.assignee, 'rejected', p_project, v_task.id, (select auth.uid()), coalesce(private.my_name(p_team), ''), left(coalesce(btrim(p_note), ''), 300));
    end if;
  else
    raise exception 'unknown decision' using errcode = '22023';
  end if;
  return jsonb_build_object('task', p_task, 'decision', p_decision, 'paid', case when p_decision = 'approve' then v_reward else 0 end, 'bonus', v_bonus, 'unpaid', v_unpaid);
end $$;
revoke all on function public.review_task(uuid, text, text, text, text) from anon, public;
grant execute on function public.review_task(uuid, text, text, text, text) to authenticated;

-- A task that had a price does not move to Done outside approval, nor by lowering the price to 0 in the same change.
create or replace function private.guard_paid_done() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' or current_setting('tasky.approving', true) = 'on' then return new; end if;
  if new.status = 'done' and old.status is distinct from 'done' and greatest(coalesce(new.reward, 0), coalesce(old.reward, 0)) > 0 then
    raise exception 'a paid task is done only when the owner approves it (Approve and pay)' using errcode = '42501';
  end if;
  return new;
end $$;
revoke all on function private.guard_paid_done() from anon, authenticated, public;

-- ============================================================================ Files: the path belongs to its task
-- Before, a files row could point to the path of a file from ANOTHER task (and the Storage rule, which checks the row,
-- allowed downloading it). Now the path must be <team>/<project>/<task>/… of the row itself, with the same character
-- changes the app makes (safe(): no accents; anything that is not a letter, digit, _ . or - becomes "_").
create or replace function private.safe_seg(p text) returns text
language sql immutable set search_path = '' as $$
  select coalesce(nullif(left(regexp_replace(regexp_replace(normalize(coalesce(p, ''), NFKD), '[^A-Za-z0-9_.-]+', '_', 'g'), '^[.]+', ''), 100), ''), 'file')
$$;
revoke all on function private.safe_seg(text) from anon, authenticated, public;
create or replace function private.stamp_file() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_deleted boolean := new.deleted;
begin
  if tg_op = 'INSERT' then
    if current_setting('tasky.restoring', true) = 'on' then return new; end if;
    if new.task_id is not null and split_part(new.path, '/', 1) || '/' || split_part(new.path, '/', 2) || '/' || split_part(new.path, '/', 3)
        is distinct from new.team_id::text || '/' || private.safe_seg(new.project_id) || '/' || private.safe_seg(new.task_id) then
      raise exception 'this file path does not belong to this task' using errcode = '42501';
    end if;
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
revoke all on function private.stamp_file() from anon, authenticated, public;

-- ============================================================================ The viewer link is rate-limited
-- viewer_join is called without an account: at most 20 new visits per minute per team (each one writes to the
-- history).
-- It no longer returns the team name (the viewer view does not show it).
create or replace function public.viewer_join(p_token text, p_name text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_team uuid := private.viewer_team(p_token); v_n int := 1; v_id uuid; v_old record; v_name text := left(btrim(coalesce(p_name, '')), 40);
begin
  if v_team is null then raise exception 'the viewer link is off' using errcode = '42501'; end if;
  if (select count(*) from public.viewer_sessions s where s.team_id = v_team and s.joined_at > now() - interval '1 minute') >= 20 then
    raise exception 'too many visits right now: try again in a minute' using errcode = '42501';
  end if;
  for v_old in select * from public.viewer_sessions s where s.team_id = v_team and s.left_at is null and s.last_seen < now() - interval '2 minutes' loop
    update public.viewer_sessions s set left_at = v_old.last_seen where s.id = v_old.id;
    insert into public.owner_log (team_id, actor_name, kind, text, data) values (v_team, 'Viewer ' || v_old.n, 'viewer',
      'Viewer ' || v_old.n || ' joined · stayed ' || greatest(1, round(extract(epoch from (v_old.last_seen - v_old.joined_at)) / 60))::int || ' min', jsonb_build_object('n', v_old.n));
  end loop;
  while exists (select 1 from public.viewer_sessions s where s.team_id = v_team and s.left_at is null and s.n = v_n) loop v_n := v_n + 1; end loop;
  insert into public.viewer_sessions (team_id, n, name) values (v_team, v_n, v_name) returning id into v_id;
  insert into public.owner_log (team_id, actor_name, kind, text, data) values (v_team, 'Viewer ' || v_n, 'viewer',
    'Viewer ' || v_n || ' joined' || case when v_name <> '' then ' (' || v_name || ')' else '' end, jsonb_build_object('n', v_n, 'session', v_id));
  return jsonb_build_object('session', v_id, 'n', v_n, 'topic', 'view:' || p_token);
end $$;
revoke all on function public.viewer_join(text, text) from public;
grant execute on function public.viewer_join(text, text) to anon, authenticated;

-- ============================================================================ The viewer sees only the universe
create table if not exists private.view_salts (
  team_id uuid primary key references public.teams(id) on delete cascade,
  salt text not null default encode(extensions.gen_random_bytes(24), 'hex')
);
revoke all on private.view_salts from anon, authenticated, public;

create or replace function private.view_salt(p_team uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare v text;
begin
  select s.salt into v from private.view_salts s where s.team_id = p_team;
  if v is null then
    insert into private.view_salts (team_id) values (p_team) on conflict (team_id) do nothing;
    select s.salt into v from private.view_salts s where s.team_id = p_team;
  end if;
  return v;
end $$;
revoke all on function private.view_salt(uuid) from anon, authenticated, public;

-- An opaque id: the kind letter and 12 characters of an md5 keyed with the team's salt.
-- kind: p (project), w (workflow), t (task), u (universe).
create or replace function private.vkey(p_salt text, p_kind text, p_project text, p_id text) returns text
language sql immutable set search_path = '' as $$
  select p_kind || left(md5(p_salt || '|' || p_kind || '|' || coalesce(p_project, '') || '|' || coalesce(p_id, '')), 12)
$$;
revoke all on function private.vkey(text, text, text, text) from anon, authenticated, public;

-- A team's minimal universe: projects, galaxies and planets with opaque ids; for each task, only its status in
-- three values (done; doing: someone is working on it or it is in review; todo: the rest). No text.
create or replace function private.viewer_universe(p_team uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s text := private.view_salt(p_team);
begin
  return jsonb_build_object(
    'projects', coalesce((select jsonb_agg(jsonb_build_object('id', private.vkey(s, 'p', p.id, '')) order by p.created_at)
      from public.projects p where p.team_id = p_team and not coalesce(p.archived, false)), '[]'::jsonb),
    'workflows', coalesce((select jsonb_agg(jsonb_build_object('project_id', private.vkey(s, 'p', w.project_id, ''), 'id', private.vkey(s, 'w', w.project_id, w.id),
        'universe', case when coalesce(w.universe, '') = '' then '' else private.vkey(s, 'u', w.project_id, w.universe) end, 'position', w.position) order by w.position)
      from public.workflows w join public.projects p on p.team_id = w.team_id and p.id = w.project_id where w.team_id = p_team and not coalesce(p.archived, false)), '[]'::jsonb),
    'tasks', coalesce((select jsonb_agg(jsonb_build_object('project_id', private.vkey(s, 'p', t.project_id, ''), 'id', private.vkey(s, 't', t.project_id, t.id),
        'workflow', private.vkey(s, 'w', t.project_id, t.workflow),
        'status', case when t.status = 'done' then 'done' when t.status = 'review' or (t.assignee is not null and t.status <> 'todo') then 'doing' else 'todo' end,
        'position', t.position) order by t.position)
      from public.tasks t join public.projects p on p.team_id = t.team_id and p.id = t.project_id where t.team_id = p_team and not coalesce(p.archived, false)), '[]'::jsonb));
end $$;
revoke all on function private.viewer_universe(uuid) from anon, authenticated, public;

-- The visitor with a link: renews the visit and gets the minimal universe (no longer the team name or any text).
create or replace function public.viewer_data(p_token text, p_session uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_team uuid := private.viewer_team(p_token);
begin
  if v_team is null then raise exception 'the viewer link is off' using errcode = '42501'; end if;
  if p_session is not null then
    update public.viewer_sessions s set last_seen = now() where s.id = p_session and s.team_id = v_team and s.left_at is null;
    if not found then raise exception 'this visit ended: open the viewer link again' using errcode = '42501'; end if;
  end if;
  return private.viewer_universe(v_team);
end $$;
revoke all on function public.viewer_data(text, uuid) from public;
grant execute on function public.viewer_data(text, uuid) to anon, authenticated;

-- An account with the Viewer role: the same, for its team.
create or replace function public.viewer_view(p_team uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_member(p_team) then raise exception 'not in this team' using errcode = '42501'; end if;
  return private.viewer_universe(p_team);
end $$;
revoke all on function public.viewer_view(uuid) from anon, public;
grant execute on function public.viewer_view(uuid) to authenticated;

-- The team (not a Viewer): real id to opaque id, for what their ships say in the visitors' channel.
create or replace function public.viewer_keys(p_team uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s text;
begin
  if not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  s := private.view_salt(p_team);
  return jsonb_build_object(
    'projects', coalesce((select jsonb_object_agg(p.id, private.vkey(s, 'p', p.id, '')) from public.projects p where p.team_id = p_team), '{}'::jsonb),
    'workflows', coalesce((select jsonb_object_agg(w.project_id || '/' || w.id, private.vkey(s, 'w', w.project_id, w.id)) from public.workflows w where w.team_id = p_team), '{}'::jsonb),
    'tasks', coalesce((select jsonb_object_agg(t.project_id || '/' || t.id, private.vkey(s, 't', t.project_id, t.id)) from public.tasks t where t.team_id = p_team), '{}'::jsonb),
    'universes', coalesce((select jsonb_object_agg(x.project_id || '/' || x.universe, private.vkey(s, 'u', x.project_id, x.universe))
      from (select distinct w.project_id, w.universe from public.workflows w where w.team_id = p_team and coalesce(w.universe, '') <> '') x), '{}'::jsonb));
end $$;
revoke all on function public.viewer_keys(uuid) from anon, public;
grant execute on function public.viewer_keys(uuid) to authenticated;

-- The visitors' channel: also for a Viewer account (before, only the team).
create or replace function public.viewer_topic(p_team uuid) returns text
language sql stable security definer set search_path = '' as $$
  select case when private.is_member(p_team) then (select 'view:' || l.token from public.viewer_links l where l.team_id = p_team and l.enabled) end
$$;
revoke all on function public.viewer_topic(uuid) from anon, public;
grant execute on function public.viewer_topic(uuid) to authenticated;

-- A Viewer account no longer reads the team: projects, workflows, tasks, history, messages; from members, only its
-- own row.
drop policy if exists projects_select on public.projects;
create policy projects_select on public.projects for select to authenticated using ((select private.is_writer(team_id)));
drop policy if exists workflows_select on public.workflows;
create policy workflows_select on public.workflows for select to authenticated using ((select private.is_writer(team_id)));
drop policy if exists tasks_select on public.tasks;
create policy tasks_select on public.tasks for select to authenticated using ((select private.is_writer(team_id)));
drop policy if exists events_select on public.events;
create policy events_select on public.events for select to authenticated using ((select private.is_writer(team_id)));
drop policy if exists messages_select on public.messages;
create policy messages_select on public.messages for select to authenticated using ((select private.is_writer(team_id)));
drop policy if exists members_select on public.members;
create policy members_select on public.members for select to authenticated using ((select private.is_writer(team_id)) or user_id = (select auth.uid()));

-- Nor the team channels (live changes and named ships): only the team lead and members. The channel rules
-- (tasky_channel_read and tasky_presence_write, from 0007) ask this function.
create or replace function private.channel_member(p_topic text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.members m
    where m.user_id = (select auth.uid()) and m.role in ('owner', 'member')
      and p_topic in ('team:' || m.team_id::text, 'team:' || m.team_id::text || ':db')
  )
$$;
revoke all on function private.channel_member(text) from anon, public;
grant execute on function private.channel_member(text) to authenticated;

-- ============================================================================ The backup keeps everything
-- export_team and restore_team (0030) left out the payment ledger, chat, announcements, task details, budget,
-- cash outs, suggestions, the team lead's history, bonus spins and settings: now they are all included. On restore,
-- nobody comes back as team lead (only the person restoring is), and chat and announcements keep author and date.
create or replace function private.stamp_chat() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    new.author := (select auth.uid()); new.author_name := coalesce(private.my_name(new.team_id), ''); new.created_at := now(); new.deleted := false;
    if exists (select 1 from unnest(new.files) x where split_part(x, '/', 1) <> new.team_id::text or split_part(x, '/', 2) <> 'chat') then
      raise exception 'chat files live in the chat folder of this team' using errcode = '22023';
    end if;
  end if;
  return new;
end $$;
create or replace function private.on_chat() returns trigger
language plpgsql security definer set search_path = '' as $$
declare m record; v_body text := coalesce(nullif(left(new.body, 160), ''), 'sent a file');
begin
  if current_setting('tasky.restoring', true) = 'on' then return null; end if;
  if new.to_user is not null then perform private.notify(new.team_id, new.to_user, 'chat', null, null, v_body);
  else
    for m in select mm.user_id from public.members mm where mm.team_id = new.team_id and mm.role in ('owner', 'member') loop
      perform private.notify(new.team_id, m.user_id, 'chat', null, null, 'Team · ' || v_body);
    end loop;
  end if;
  return null;
end $$;
create or replace function private.on_announcement() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    new.author := (select auth.uid()); new.author_name := coalesce(private.my_name(new.team_id), ''); new.created_at := now();
  else
    new.author := old.author; new.author_name := old.author_name; new.created_at := old.created_at; new.team_id := old.team_id;
  end if;
  return new;
end $$;
create or replace function private.on_announcement_notify() returns trigger
language plpgsql security definer set search_path = '' as $$
declare m record;
begin
  if current_setting('tasky.restoring', true) = 'on' then return null; end if;
  for m in select mm.user_id from public.members mm where mm.team_id = new.team_id and mm.role in ('owner', 'member') and (new.audience is null or mm.user_id = any(new.audience)) loop
    perform private.notify(new.team_id, m.user_id, 'announcement', null, null, coalesce(nullif(new.title, ''), left(new.body, 160)));
  end loop;
  return null;
end $$;

create or replace function public.export_team(p_team uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can back up the team' using errcode = '42501'; end if;
  return jsonb_build_object(
    'format', 'tasky-team-backup', 'version', 1, 'exported_at', now(),
    'team', (select to_jsonb(t) from public.teams t where t.id = p_team),
    -- 0030: since 0026 the email and full name live in member_contacts; the backup joins them back.
    'members', coalesce((select jsonb_agg(to_jsonb(m) || jsonb_build_object('email', coalesce(nullif(c.email, ''), m.email), 'full_name', coalesce(c.full_name, '')) order by m.joined_at)
      from public.members m left join public.member_contacts c on c.team_id = m.team_id and c.user_id = m.user_id where m.team_id = p_team), '[]'),
    'invitations', coalesce((select jsonb_agg(jsonb_build_object('email', i.email, 'role', i.role) order by i.created_at) from public.invitations i where i.team_id = p_team and i.accepted_at is null), '[]'),
    'projects', coalesce((select jsonb_agg(to_jsonb(p) order by p.created_at) from public.projects p where p.team_id = p_team), '[]'),
    'workflows', coalesce((select jsonb_agg(to_jsonb(w) order by w.project_id, w.position) from public.workflows w where w.team_id = p_team), '[]'),
    'tasks', coalesce((select jsonb_agg(to_jsonb(x) order by x.project_id, x.position) from public.tasks x where x.team_id = p_team), '[]'),
    'events', coalesce((select jsonb_agg(to_jsonb(e) order by e.at) from public.events e where e.team_id = p_team), '[]'),
    'messages', coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at) from public.messages m where m.team_id = p_team), '[]'),
    'files', coalesce((select jsonb_agg(to_jsonb(f) order by f.uploaded_at) from public.files f where f.team_id = p_team), '[]'),
    'trash', coalesce((select jsonb_agg(to_jsonb(t) order by t.deleted_at) from public.trash t where t.team_id = p_team), '[]'),
    -- 0031: also the task details, the payment ledger, cash outs, budget, chat, announcements, suggestions,
    -- the team lead's history, bonus spins and team settings.
    'task_details', coalesce((select jsonb_agg(to_jsonb(d)) from public.task_details d where d.team_id = p_team), '[]'),
    'ledger', coalesce((select jsonb_agg(to_jsonb(l) order by l.at) from public.ledger l where l.team_id = p_team), '[]'),
    'cashouts', coalesce((select jsonb_agg(to_jsonb(c)) from public.cashouts c where c.team_id = p_team), '[]'),
    'budgets', coalesce((select jsonb_agg(to_jsonb(b)) from public.budgets b where b.team_id = p_team), '[]'),
    'chat', coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at) from public.chat c where c.team_id = p_team), '[]'),
    'announcements', coalesce((select jsonb_agg(to_jsonb(a) order by a.created_at) from public.announcements a where a.team_id = p_team), '[]'),
    'suggestions', coalesce((select jsonb_agg(to_jsonb(s) order by s.created_at) from public.suggestions s where s.team_id = p_team), '[]'),
    'owner_log', coalesce((select jsonb_agg(to_jsonb(o) order by o.at) from public.owner_log o where o.team_id = p_team), '[]'),
    'bonus_spins', coalesce((select jsonb_agg(to_jsonb(b)) from public.bonus_spins b where b.team_id = p_team), '[]'),
    'team_settings', (select to_jsonb(s) from public.team_settings s where s.team_id = p_team)
  );
end $$;
revoke all on function public.export_team(uuid) from anon, public;
grant execute on function public.export_team(uuid) to authenticated;

create or replace function public.restore_team(p_team uuid, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r jsonb; v_uid uuid; v_back integer := 0; v_invited jsonb := '[]'; v_code text; n_events integer; n_files integer; n_messages integer; n_ledger integer; n_chat integer;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can restore a backup' using errcode = '42501'; end if;
  if coalesce(p_data ->> 'format', '') <> 'tasky-team-backup' then raise exception 'this is not a Tasky team backup' using errcode = '22023'; end if;
  if exists (select 1 from public.projects p where p.team_id = p_team) or exists (select 1 from public.trash t where t.team_id = p_team) then
    raise exception 'a backup can only be restored on an empty team (no projects, nothing in the trash)' using errcode = '42501';
  end if;
  perform set_config('tasky.restoring', 'on', true);
  insert into public.projects select (jsonb_populate_record(null::public.projects, x || jsonb_build_object('team_id', p_team))).*
    from jsonb_array_elements(coalesce(p_data -> 'projects', '[]')) x;
  insert into public.workflows select (jsonb_populate_record(null::public.workflows, x || jsonb_build_object('team_id', p_team, 'universe', coalesce(nullif(x ->> 'universe', ''), 'Main')))).*
    from jsonb_array_elements(coalesce(p_data -> 'workflows', '[]')) x;
  insert into public.tasks select (jsonb_populate_record(null::public.tasks, x || jsonb_build_object('team_id', p_team,
      'assignee', case when exists (select 1 from auth.users u where u.id::text = x ->> 'assignee') then x -> 'assignee' else 'null'::jsonb end,
      'files', coalesce(x -> 'files', '[]'::jsonb), 'touched', coalesce(x -> 'touched', '[]'::jsonb)))).*
    from jsonb_array_elements(coalesce(p_data -> 'tasks', '[]')) x;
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
  -- 0031: the rest of the team data. Rows with their own id get a new one (the backup may be restored into the same
  -- Supabase project); rows identified by team and task do not.
  insert into public.task_details select (jsonb_populate_record(null::public.task_details, x || jsonb_build_object('team_id', p_team))).*
    from jsonb_array_elements(coalesce(p_data -> 'task_details', '[]')) x
    where exists (select 1 from public.tasks t where t.team_id = p_team and t.project_id = x ->> 'project_id' and t.id = x ->> 'task_id')
    on conflict do nothing;
  insert into public.ledger select (jsonb_populate_record(null::public.ledger, x || jsonb_build_object('team_id', p_team, 'id', gen_random_uuid()))).*
    from jsonb_array_elements(coalesce(p_data -> 'ledger', '[]')) x;
  get diagnostics n_ledger = row_count;
  insert into public.cashouts select (jsonb_populate_record(null::public.cashouts, x || jsonb_build_object('team_id', p_team, 'id', gen_random_uuid()))).*
    from jsonb_array_elements(coalesce(p_data -> 'cashouts', '[]')) x on conflict do nothing;
  insert into public.budgets select (jsonb_populate_record(null::public.budgets, x || jsonb_build_object('team_id', p_team))).*
    from jsonb_array_elements(coalesce(p_data -> 'budgets', '[]')) x on conflict do nothing;
  insert into public.chat select (jsonb_populate_record(null::public.chat, x || jsonb_build_object('team_id', p_team, 'id', gen_random_uuid()))).*
    from jsonb_array_elements(coalesce(p_data -> 'chat', '[]')) x;
  get diagnostics n_chat = row_count;
  insert into public.announcements select (jsonb_populate_record(null::public.announcements, x || jsonb_build_object('team_id', p_team, 'id', gen_random_uuid()))).*
    from jsonb_array_elements(coalesce(p_data -> 'announcements', '[]')) x;
  insert into public.suggestions select (jsonb_populate_record(null::public.suggestions, x || jsonb_build_object('team_id', p_team, 'id', gen_random_uuid()))).*
    from jsonb_array_elements(coalesce(p_data -> 'suggestions', '[]')) x;
  insert into public.owner_log select (jsonb_populate_record(null::public.owner_log, x || jsonb_build_object('team_id', p_team, 'id', gen_random_uuid()))).*
    from jsonb_array_elements(coalesce(p_data -> 'owner_log', '[]')) x;
  insert into public.bonus_spins select (jsonb_populate_record(null::public.bonus_spins, x || jsonb_build_object('team_id', p_team, 'id', gen_random_uuid()))).*
    from jsonb_array_elements(coalesce(p_data -> 'bonus_spins', '[]')) x on conflict do nothing;
  if jsonb_typeof(p_data -> 'team_settings') = 'object' then
    insert into public.team_settings select (jsonb_populate_record(null::public.team_settings, (p_data -> 'team_settings') || jsonb_build_object('team_id', p_team))).*
      on conflict (team_id) do nothing;
  end if;
  for r in select * from jsonb_array_elements(coalesce(p_data -> 'members', '[]') || coalesce(p_data -> 'invitations', '[]')) loop
    -- 0030: a backup made with 0026 but without 0030 has an empty email; that person cannot be re-invited from it.
    if coalesce(r ->> 'email', '') = '' then continue; end if;
    if lower(r ->> 'email') = lower(coalesce((select u.email from auth.users u where u.id = (select auth.uid())), '')) then continue; end if;
    select u.id into v_uid from auth.users u where lower(u.email) = lower(r ->> 'email') limit 1;
    if v_uid is not null and r ? 'user_id' then
      insert into public.members (team_id, user_id, email, name, role, ship_shape, ship_color, timezone, onboarded)
        values (p_team, v_uid, lower(r ->> 'email'), left(coalesce(nullif(r ->> 'full_name', ''), nullif(r ->> 'name', ''), split_part(r ->> 'email', '@', 1)), 120), case when r ->> 'role' = 'owner' then 'member' else r ->> 'role' end,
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
    'events', n_events, 'messages', n_messages, 'files', n_files, 'ledger', n_ledger, 'chat', n_chat, 'members', v_back, 'invited', v_invited);
end $$;
revoke all on function public.restore_team(uuid, jsonb) from anon, public;
grant execute on function public.restore_team(uuid, jsonb) to authenticated;

-- ============================================================================ Password links
-- The team lead cannot create a password link for someone who is also in another team, or for another team lead:
-- that way, bringing a person into their team (for example, with a hand-made backup) does not give them that account.
create or replace function public.create_password_reset(p_team uuid, p_user uuid, p_hours integer default 24) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_token text; v_exp timestamptz;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner can create password links' using errcode = '42501'; end if;
  if not exists (select 1 from public.members m where m.team_id = p_team and m.user_id = p_user) then raise exception 'that person is not in this team' using errcode = '42501'; end if;
  if exists (select 1 from public.members m where m.user_id = p_user and (m.team_id <> p_team or m.role = 'owner')) then
    raise exception 'that person also leads or belongs to another team: they reset their own password' using errcode = '42501';
  end if;
  update public.password_resets set used_at = now() where user_id = p_user and used_at is null;
  v_token := encode(extensions.gen_random_bytes(24), 'hex');
  v_exp := now() + make_interval(hours => greatest(1, least(coalesce(p_hours, 24), 72)));
  insert into public.password_resets (team_id, user_id, token_hash, expires_at)
    values (p_team, p_user, encode(extensions.digest(v_token, 'sha256'), 'hex'), v_exp);
  return jsonb_build_object('token', v_token, 'expires_at', v_exp);
end $$;
revoke all on function public.create_password_reset(uuid, uuid, integer) from anon, public;
grant execute on function public.create_password_reset(uuid, uuid, integer) to authenticated;

-- ============================================================================ Nothing from the team reaches a Viewer
-- Independent review: an @name mention or an assigned task left a Viewer a notice with the message text, the real
-- task id and the author's name; and a Viewer assigned to a task could download its files.
-- Now: notices are only for the team lead and members; a task can only be assigned to them; and a Viewer (including
-- one who used to be a member) does not read notices, the ledger, cash outs or suggestions.
create or replace function private.notify(p_team uuid, p_user uuid, p_kind text, p_project text, p_task text, p_body text) returns void
language sql security definer set search_path = '' as $$
  insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
  select p_team, p_user, p_kind, p_project, p_task, (select auth.uid()), private.my_name(p_team), left(coalesce(p_body, ''), 300)
  where p_user is not null and p_user is distinct from (select auth.uid())
    and exists (select 1 from public.members m where m.team_id = p_team and m.user_id = p_user and m.role in ('owner', 'member'))
$$;
revoke all on function private.notify(uuid, uuid, text, text, text, text) from anon, public;

create or replace function private.assignee_is_writer() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' then return new; end if;
  if new.assignee is not null and new.assignee is distinct from (case when tg_op = 'UPDATE' then old.assignee end)
     and not exists (select 1 from public.members m where m.team_id = new.team_id and m.user_id = new.assignee and m.role in ('owner', 'member')) then
    raise exception 'a task can only be given to the team lead or a member' using errcode = '42501';
  end if;
  return new;
end $$;
revoke all on function private.assignee_is_writer() from anon, authenticated, public;
drop trigger if exists tasks_assignee_writer on public.tasks;
create trigger tasks_assignee_writer before insert or update on public.tasks for each row execute function private.assignee_is_writer();

drop policy if exists notifications_select on public.notifications;
create policy notifications_select on public.notifications for select to authenticated
  using (user_id = (select auth.uid()) and (select private.is_writer(team_id)));
drop policy if exists ledger_select on public.ledger;
create policy ledger_select on public.ledger for select to authenticated
  using ((user_id = (select auth.uid()) and (select private.is_writer(team_id))) or (select private.is_owner(team_id)));
drop policy if exists cashouts_select on public.cashouts;
create policy cashouts_select on public.cashouts for select to authenticated
  using ((user_id = (select auth.uid()) and (select private.is_writer(team_id))) or (select private.is_owner(team_id)));
drop policy if exists suggestions_select on public.suggestions;
create policy suggestions_select on public.suggestions for select to authenticated
  using ((author = (select auth.uid()) and (select private.is_writer(team_id))) or (select private.is_owner(team_id)));

-- ============================================================================ Schema version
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
  if to_regclass('public.app_task_time') is null then v_missing := v_missing || '0028'; end if;
  if to_regclass('public.bonus_spins') is null or to_regclass('public.duels') is null then v_missing := v_missing || '0029'; end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'export_team' and p.prosrc like '%member_contacts%') then v_missing := v_missing || '0030'; end if;
  if to_regclass('private.view_salts') is null then v_missing := v_missing || '0031'; end if;
  return jsonb_build_object('version', 31, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;
