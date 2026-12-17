-- Tasky · Team mode · 0009: price per task, "done when" and dependencies. Runs after 0008.
-- Only adds columns (with defaults) and a function; replaces the body of take_task (same signature).
--
-- - tasks.reward: 0, 5, 10 or 20 (0 = unpaid). tasks.done_when: a checkable sentence. tasks.after_task: the id of
--   the task that must be approved (Done) first; empty = free.
-- - workflows.after_wf: the key of another workflow that must be complete first; empty = free.
-- The columns accept null (a backup from before 0009 brings it when restored): null counts as 0 or empty.
-- Who changes them: only the team lead, like the rest of the task (the tasks UPDATE policy is team lead only, 0001).

alter table public.tasks add column if not exists reward integer default 0;
alter table public.tasks add column if not exists done_when text default '';
alter table public.tasks add column if not exists after_task text default '';
alter table public.tasks drop constraint if exists tasks_reward_values;
alter table public.tasks add constraint tasks_reward_values check (reward is null or reward in (0, 5, 10, 20));
alter table public.tasks drop constraint if exists tasks_done_when_len;
alter table public.tasks add constraint tasks_done_when_len check (done_when is null or length(done_when) <= 300);
alter table public.tasks drop constraint if exists tasks_after_len;
alter table public.tasks add constraint tasks_after_len check (after_task is null or length(after_task) <= 40);
alter table public.workflows add column if not exists after_wf text default '';
alter table public.workflows drop constraint if exists workflows_after_len;
alter table public.workflows add constraint workflows_after_len check (after_wf is null or length(after_wf) <= 40);

-- A task in To do is locked if its after_task is not approved, or if its workflow has an after_wf and that
-- workflow is not finished. It is computed, not stored. (The app shows the same thing: Store.lockOf.)
create or replace function private.task_locked(p_team uuid, p_project text, p_task text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.tasks t
    where t.team_id = p_team and t.project_id = p_project and t.id = p_task and t.status = 'todo' and (
      (coalesce(t.after_task, '') <> '' and t.after_task <> t.id and exists (
        select 1 from public.tasks d where d.team_id = t.team_id and d.project_id = t.project_id and d.id = t.after_task and d.status <> 'done'))
      or exists (
        select 1 from public.workflows w
        join public.workflows dep on dep.team_id = w.team_id and dep.project_id = w.project_id and dep.id = w.after_wf
        where w.team_id = t.team_id and w.project_id = t.project_id and w.id = t.workflow
          and coalesce(w.after_wf, '') <> '' and w.after_wf <> w.id
          and exists (select 1 from public.tasks x where x.team_id = w.team_id and x.project_id = w.project_id and x.workflow = dep.id and x.status <> 'done'))
    )
  )
$$;
revoke all on function private.task_locked(uuid, text, text) from anon, public;
grant execute on function private.task_locked(uuid, text, text) to authenticated;

-- Take a free task ("I'm on it") or release your own: as in 0001, and a locked task cannot be taken.
create or replace function public.take_task(p_team uuid, p_project text, p_task text, p_take boolean default true) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_task public.tasks;
begin
  if not private.is_writer(p_team) then raise exception 'you cannot take tasks' using errcode = '42501'; end if;
  if p_take then
    if private.task_locked(p_team, p_project, p_task) then raise exception 'this task is locked until the task or workflow before it is finished' using errcode = '42501'; end if;
    update public.tasks t set assignee = (select auth.uid())
      where t.team_id = p_team and t.project_id = p_project and t.id = p_task and (t.assignee is null or t.assignee = (select auth.uid()))
      returning * into v_task;
    if v_task.id is null then raise exception 'that task already has someone' using errcode = '42501'; end if;
  else
    update public.tasks t set assignee = null
      where t.team_id = p_team and t.project_id = p_project and t.id = p_task and t.assignee = (select auth.uid())
      returning * into v_task;
  end if;
  return v_task;
end $$;
revoke all on function public.take_task(uuid, text, text, boolean) from anon, public;
grant execute on function public.take_task(uuid, text, text, boolean) to authenticated;
