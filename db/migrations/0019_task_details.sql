-- Tasky · Team mode · 0019: task details and their checkboxes. Runs after 0018. Adds a table and a function. Does not
-- touch data.
--
-- Why a separate table and not columns on public.tasks: a Viewer with an account reads public.tasks (title, mission,
-- status). The details (Context, Steps, Expected outcomes, How to test, Resources, Out of scope, Notes) are for the
-- people doing the work: only the team lead and members (is_writer) read them. A visitor with a viewer link gets none
-- of this (viewer_data does not change).
--
-- Who writes what (enforced by the database):
-- - The team lead writes the details (direct insert, update, delete; the app sends only the details column).
-- - Checkboxes are not written directly: set_task_check. Steps and How to test, by whoever has the task; the team lead's
--   review list (owner_checks), by the team lead. A finished task no longer changes its checkboxes.
-- - Checkboxes are stored by text (the list of checked items), so reordering the steps does not move the checks.

create table if not exists public.task_details (
  team_id uuid not null,
  project_id text not null,
  task_id text not null,
  details jsonb not null default '{}' check (jsonb_typeof(details) = 'object' and pg_column_size(details) < 65536),
  checks jsonb not null default '{}' check (jsonb_typeof(checks) = 'object' and pg_column_size(checks) < 32768),
  owner_checks jsonb not null default '{}' check (jsonb_typeof(owner_checks) = 'object' and pg_column_size(owner_checks) < 32768),
  updated_at timestamptz not null default now(),
  primary key (team_id, project_id, task_id),
  foreign key (team_id, project_id, task_id) references public.tasks(team_id, project_id, id) on delete cascade on update cascade
);
alter table public.task_details enable row level security;
revoke all on public.task_details from anon;
grant select, insert, update, delete on public.task_details to authenticated;

drop policy if exists task_details_select on public.task_details;
drop policy if exists task_details_insert on public.task_details;
drop policy if exists task_details_update on public.task_details;
drop policy if exists task_details_delete on public.task_details;
create policy task_details_select on public.task_details for select to authenticated using ((select private.is_writer(team_id)));
create policy task_details_insert on public.task_details for insert to authenticated with check ((select private.is_owner(team_id)));
create policy task_details_update on public.task_details for update to authenticated using ((select private.is_owner(team_id))) with check ((select private.is_owner(team_id)));
create policy task_details_delete on public.task_details for delete to authenticated using ((select private.is_owner(team_id)));

alter publication supabase_realtime add table public.task_details;

-- One checkbox: p_list 'steps' | 'tests' (whoever has the task) | 'owner' (the team lead's How to test list for review).
create or replace function public.set_task_check(p_team uuid, p_project text, p_task text, p_list text, p_item text, p_on boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_me uuid := (select auth.uid());
  v_task public.tasks;
  v_row public.task_details;
  v_key text;
  v_arr jsonb;
begin
  if v_me is null or not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_list is null or p_list not in ('steps', 'tests', 'owner') then raise exception 'unknown list' using errcode = '22023'; end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if v_task.status = 'done' then raise exception 'this task is already done' using errcode = '42501'; end if;
  if p_list = 'owner' then
    if not private.is_owner(p_team) then raise exception 'only the owner ticks the review list' using errcode = '42501'; end if;
  elsif v_task.assignee is distinct from v_me then
    raise exception 'this task is not yours: take it first' using errcode = '42501';
  end if;
  select * into v_row from public.task_details d where d.team_id = p_team and d.project_id = p_project and d.task_id = p_task for update;
  if v_row.task_id is null then raise exception 'this task has no steps or tests' using errcode = 'P0002'; end if;
  v_key := case when p_list = 'owner' then 'tests' else p_list end;
  if jsonb_typeof(v_row.details -> v_key) is distinct from 'array' or not ((v_row.details -> v_key) ? coalesce(p_item, '')) then
    raise exception 'that box is not in the list' using errcode = '22023';
  end if;
  v_arr := coalesce((case when p_list = 'owner' then v_row.owner_checks else v_row.checks end) -> v_key, '[]'::jsonb);
  if jsonb_typeof(v_arr) <> 'array' then v_arr := '[]'::jsonb; end if;
  if p_on then
    v_arr := (select coalesce(jsonb_agg(e order by e), '[]'::jsonb) from (select distinct e from (select jsonb_array_elements_text(v_arr) e union all select p_item) a) b);
  else
    v_arr := (select coalesce(jsonb_agg(e), '[]'::jsonb) from jsonb_array_elements_text(v_arr) e where e <> p_item);
  end if;
  if jsonb_array_length(v_arr) > 100 then raise exception 'too many boxes' using errcode = '22023'; end if;
  if p_list = 'owner' then
    update public.task_details d set owner_checks = jsonb_set(d.owner_checks, array[v_key], v_arr), updated_at = now()
      where d.team_id = p_team and d.project_id = p_project and d.task_id = p_task returning * into v_row;
  else
    update public.task_details d set checks = jsonb_set(d.checks, array[v_key], v_arr), updated_at = now()
      where d.team_id = p_team and d.project_id = p_project and d.task_id = p_task returning * into v_row;
  end if;
  return jsonb_build_object('checks', v_row.checks, 'owner_checks', v_row.owner_checks);
end $$;
revoke all on function public.set_task_check(uuid, text, text, text, text, boolean) from anon, public;
grant execute on function public.set_task_check(uuid, text, text, text, text, boolean) to authenticated;
