-- Tasky · Team mode · 0011: the lifecycle of a task. Runs after 0010. Only adds functions and a trigger, and
-- replaces the body of set_task_status (same signature).
--
-- Statuses: todo (Open), doing (In progress), review (In review), done, needs-you, blocked.
-- - Take ("Take it · $10"): public.take_it. A Member takes only priced tasks, at most 2 in progress, and never a
--   locked one. It is assigned to them and in progress.
-- - Submit: set_task_status(…, 'review') by whoever holds it. "Give it back": public.give_back (releases it).
-- - The team lead reviews with public.review_task: 'approve' (Done; payment is added in 0012), 'check' (back to
--   In progress with a note) or 'reject' (back to Open, free, unpaid).
-- - A priced task reaches Done only through the team lead's approval (the tasks_paid_done trigger enforces this, also
--   for the team lead writing the table). The team lead's own tasks (price 0) skip review: "Mark done".
-- - A Member only changes the status of their own tasks, never someone else's, and never sets Done.

-- How many tasks someone in the team has in progress (excluding one).
create or replace function private.doing_count(p_team uuid, p_user uuid, p_except text default '') returns integer
language sql stable security definer set search_path = '' as $$
  select count(*)::int from public.tasks t where t.team_id = p_team and t.assignee = p_user and t.status = 'doing' and t.id <> coalesce(p_except, '')
$$;
revoke all on function private.doing_count(uuid, uuid, text) from anon, public;

-- A priced task moves to Done only through approval (review_task sets tasky.approving in its transaction). Restoring
-- a backup (tasky.restoring) and inserting an already-done task (a project that arrives with finished work) do not
-- count.
create or replace function private.guard_paid_done() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if current_setting('tasky.restoring', true) = 'on' or current_setting('tasky.approving', true) = 'on' then return new; end if;
  if new.status = 'done' and old.status is distinct from 'done' and coalesce(new.reward, 0) > 0 then
    raise exception 'a paid task is done only when the owner approves it (Approve and pay)' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists tasks_paid_done on public.tasks;
create trigger tasks_paid_done before update on public.tasks for each row execute function private.guard_paid_done();

-- Change the status (as in 0001), plus: a Member only on their own tasks, never Done, and at most 2 in progress.
create or replace function public.set_task_status(p_team uuid, p_project text, p_task text, p_status text,
  p_needs text default null, p_review_note text default null) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_role text := private.role_in(p_team); v_task public.tasks; v_me uuid := (select auth.uid());
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you cannot change tasks' using errcode = '42501'; end if;
  if p_status not in ('todo', 'doing', 'needs-you', 'review', 'blocked', 'done') then raise exception 'unknown status' using errcode = '22023'; end if;
  if p_status = 'done' and v_role <> 'owner' then raise exception 'only the owner can mark a task done: submit it for review' using errcode = '42501'; end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if v_role = 'member' then
    if v_task.assignee is distinct from v_me then raise exception 'this task is not yours: take it first' using errcode = '42501'; end if;
    if v_task.status = 'done' then raise exception 'an approved task does not change' using errcode = '42501'; end if;
    if p_status = 'doing' and v_task.status <> 'doing' and private.doing_count(p_team, v_me, p_task) >= 2 then raise exception 'you already have two tasks in progress: finish one first' using errcode = '42501'; end if;
  end if;
  update public.tasks t set
    status = p_status,
    needs = case when p_status = 'needs-you' then coalesce(left(p_needs, 300), t.needs) else '' end,
    needs_since = case when p_status = 'needs-you' then coalesce(t.needs_since, now()) else null end,
    review_note = case when p_status = 'review' then coalesce(left(p_review_note, 2000), '') else t.review_note end,
    back_comment = case when p_status = 'review' then '' else t.back_comment end,
    assignee = case when p_status = 'review' and t.assignee is null then v_me else t.assignee end
  where t.team_id = p_team and t.project_id = p_project and t.id = p_task
  returning * into v_task;
  return v_task;
end $$;
revoke all on function public.set_task_status(uuid, text, text, text, text, text) from anon, public;
grant execute on function public.set_task_status(uuid, text, text, text, text, text) to authenticated;

-- "Take it · $10": assigned to you and in progress.
create or replace function public.take_it(p_team uuid, p_project text, p_task text) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_role text := private.role_in(p_team); v_task public.tasks; v_me uuid := (select auth.uid());
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you cannot take tasks' using errcode = '42501'; end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  -- Open, blocked, waiting, or in progress with nobody (it arrived that way in a handoff): can be taken. In review or
  -- done: no.
  if v_task.status in ('review', 'done') then raise exception 'this task is not open' using errcode = '42501'; end if;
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

-- "Give it back": releases it (back to Open).
create or replace function public.give_back(p_team uuid, p_project text, p_task text) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_role text := private.role_in(p_team); v_task public.tasks; v_me uuid := (select auth.uid());
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you cannot change tasks' using errcode = '42501'; end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if v_role <> 'owner' and v_task.assignee is distinct from v_me then raise exception 'this task is not yours' using errcode = '42501'; end if;
  if v_task.status = 'done' then raise exception 'an approved task does not change' using errcode = '42501'; end if;
  update public.tasks t set assignee = null, status = 'todo', needs = '', needs_since = null, back_comment = '', review_note = ''
    where t.team_id = p_team and t.project_id = p_project and t.id = p_task returning * into v_task;
  perform private.owner_log_add(p_team, 'giveback', coalesce(private.my_name(p_team), '') || ' gave back ' || v_task.id || ' · ' || v_task.title, jsonb_build_object('project', p_project, 'task', p_task));
  return v_task;
end $$;
revoke all on function public.give_back(uuid, text, text) from anon, public;
grant execute on function public.give_back(uuid, text, text) to authenticated;

-- The team lead's review: 'approve', 'check' (with a note) or 'reject'. Only on a task in review.
create or replace function public.review_task(p_team uuid, p_project text, p_task text, p_decision text, p_note text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_task public.tasks; v_who text;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner reviews' using errcode = '42501'; end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task for update;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if v_task.status <> 'review' then raise exception 'this task is not waiting for review' using errcode = '42501'; end if;
  v_who := coalesce((select m.name from public.members m where m.team_id = p_team and m.user_id = v_task.assignee), 'someone');
  if p_decision = 'approve' then
    perform set_config('tasky.approving', 'on', true);
    update public.tasks t set status = 'done', back_comment = '' where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform set_config('tasky.approving', 'off', true);
    perform private.owner_log_add(p_team, 'approve', 'You approved ' || v_task.id || ' · ' || v_task.title || ' (' || v_who || ')', jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee));
  elsif p_decision = 'check' then
    if coalesce(btrim(p_note), '') = '' then raise exception 'write what to check' using errcode = '22023'; end if;
    update public.tasks t set status = 'doing', back_comment = left(btrim(p_note), 2000) where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform private.owner_log_add(p_team, 'check', 'You asked ' || v_who || ' to check ' || v_task.id || ' · ' || v_task.title, jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee));
  elsif p_decision = 'reject' then
    update public.tasks t set status = 'todo', assignee = null, back_comment = left(coalesce(btrim(p_note), ''), 2000), review_note = '' where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform private.owner_log_add(p_team, 'reject', 'You rejected ' || v_task.id || ' · ' || v_task.title || ' (' || v_who || ')', jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee));
  else
    raise exception 'unknown decision' using errcode = '22023';
  end if;
  return jsonb_build_object('task', p_task, 'decision', p_decision);
end $$;
revoke all on function public.review_task(uuid, text, text, text, text) from anon, public;
grant execute on function public.review_task(uuid, text, text, text, text) to authenticated;

-- take_task (0001/0009) still exists for older versions of the app, with the same rules as take_it for a Member
-- (only priced tasks, not in review or done). Releasing with p_take = false is give_back.
create or replace function public.take_task(p_team uuid, p_project text, p_task text, p_take boolean default true) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_role text := private.role_in(p_team); v_task public.tasks;
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you cannot take tasks' using errcode = '42501'; end if;
  if not p_take then return public.give_back(p_team, p_project, p_task); end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if v_task.status in ('review', 'done') then raise exception 'this task is not open' using errcode = '42501'; end if;
  if private.task_locked(p_team, p_project, p_task) then raise exception 'this task is locked until the task or workflow before it is finished' using errcode = '42501'; end if;
  if v_role = 'member' and coalesce(v_task.reward, 0) = 0 then raise exception 'tasks without a price belong to the owner' using errcode = '42501'; end if;
  update public.tasks t set assignee = (select auth.uid())
    where t.team_id = p_team and t.project_id = p_project and t.id = p_task and (t.assignee is null or t.assignee = (select auth.uid()))
    returning * into v_task;
  if v_task.id is null then raise exception 'that task already has someone' using errcode = '42501'; end if;
  return v_task;
end $$;
revoke all on function public.take_task(uuid, text, text, boolean) from anon, public;
grant execute on function public.take_task(uuid, text, text, boolean) to authenticated;
