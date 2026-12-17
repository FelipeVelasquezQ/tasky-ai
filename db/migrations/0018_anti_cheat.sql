-- Tasky · Team mode · 0018: anti-cheat. Runs after 0017. Only replaces function bodies (same signatures) and adds a
-- private function. Does not touch data.
--
-- What it fixes (Postgres runs transactions concurrently; before, two simultaneous calls could slip through):
-- - take_it read and then wrote: two tabs could exceed the limit of 2 tasks in progress, and two people could take the
--   same task. Now: one lock per person (pg_advisory_xact_lock) and the task row is locked (for update).
-- - set_task_status and member_handoff: the same per-person lock (the limit of 2 in progress).
-- - review_task counted approvals after paying: two concurrent approvals for the same person could lose or duplicate
--   the bonus. Now a person's payments and bonuses are processed one at a time.
-- - A task is paid only once: if the team lead reopens it and approves it again, there is no second payment (it is
--   logged).
-- Already safe: approving twice (the second call sees the task is no longer in review), two cash outs (unique index),
-- marking paid twice (locked row and status), deciding a suggestion twice (locked row and status).

-- A per-person lock within a team, held until the end of the transaction.
create or replace function private.lock_person(p_team uuid, p_user uuid) returns void
language sql security definer set search_path = '' as $$
  select pg_advisory_xact_lock(hashtextextended(p_team::text || ':' || coalesce(p_user::text, ''), 20))
$$;
revoke all on function private.lock_person(uuid, uuid) from anon, authenticated, public;

create or replace function public.take_it(p_team uuid, p_project text, p_task text) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_role text := private.role_in(p_team); v_task public.tasks; v_me uuid := (select auth.uid());
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you cannot take tasks' using errcode = '42501'; end if;
  -- 0018: first the person's lock (their tasks in progress), then the row lock (nobody else takes it at the same time).
  perform private.lock_person(p_team, v_me);
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task for update;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  -- Open, blocked, waiting, or in progress with nobody on it (arrived that way in a handoff): it can be taken.
  -- In review or done: it cannot.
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

create or replace function public.set_task_status(p_team uuid, p_project text, p_task text, p_status text,
  p_needs text default null, p_review_note text default null) returns public.tasks
language plpgsql security definer set search_path = '' as $$
declare v_role text := private.role_in(p_team); v_task public.tasks; v_me uuid := (select auth.uid());
begin
  if v_role is null or v_role = 'viewer' then raise exception 'you cannot change tasks' using errcode = '42501'; end if;
  if p_status not in ('todo', 'doing', 'needs-you', 'review', 'blocked', 'done') then raise exception 'unknown status' using errcode = '22023'; end if;
  if p_status = 'done' and v_role <> 'owner' then raise exception 'only the owner can mark a task done: submit it for review' using errcode = '42501'; end if;
  perform private.lock_person(p_team, v_me); -- 0018: the limit of 2 in progress, even with two tabs at once
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task for update;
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

create or replace function public.member_handoff(p_team uuid, p_project text, p_tasks jsonb, p_file text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_role text := private.role_in(p_team);
  v_me uuid := (select auth.uid());
  x jsonb; v_task public.tasks; v_status text; v_changed boolean;
  v_updated int := 0; v_suggested int := 0; v_ignored int := 0; v_ids text[] := '{}'; v_doing int;
begin
  if v_role is distinct from 'member' then raise exception 'only a member merges a handoff here (the owner imports it)' using errcode = '42501'; end if;
  if not exists (select 1 from public.projects p where p.team_id = p_team and p.id = p_project) then raise exception 'no such project' using errcode = 'P0002'; end if;
  perform private.lock_person(p_team, v_me); -- 0018
  for x in select * from jsonb_array_elements(coalesce(p_tasks, '[]')) loop
    select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = x ->> 'id' for update;
    if v_task.id is null then
      -- A new task comes in as a suggestion (the team lead decides whether it becomes a task and what it pays).
      if coalesce(btrim(x ->> 'title'), '') <> '' then
        insert into public.suggestions (team_id, project_id, kind, title, body, workflow, source)
        values (p_team, p_project, 'task', left(btrim(x ->> 'title'), 300), left(coalesce(x ->> 'mission', ''), 2000), left(coalesce(x ->> 'workflow', ''), 40), 'handoff');
        v_suggested := v_suggested + 1;
      end if;
      continue;
    end if;
    if v_task.assignee is not null and v_task.assignee <> v_me then
      -- Not theirs: leave it alone.
      if (x ->> 'status') is distinct from v_task.status or coalesce(x ->> 'needs', '') <> coalesce(v_task.needs, '')
        or coalesce(x -> 'files', '[]'::jsonb) <> to_jsonb(coalesce(v_task.files, '{}')) or coalesce(x -> 'deliverables', '[]'::jsonb) <> to_jsonb(coalesce(v_task.deliverables, '{}')) then
        v_ignored := v_ignored + 1; v_ids := v_ids || v_task.id;
      end if;
      continue;
    end if;
    v_status := coalesce(x ->> 'status', v_task.status);
    if v_status not in ('todo', 'doing', 'needs-you', 'review', 'blocked', 'done') then v_status := v_task.status; end if;
    if v_status = 'done' and v_task.status <> 'done' then v_status := 'review'; end if; -- a Member cannot approve: send it to review
    if v_task.status = 'done' then v_status := 'done'; end if; -- a handoff cannot undo an approval
    if v_task.assignee is null and v_status in ('doing', 'review', 'needs-you') then
      -- An unassigned task that the file marks as started: that means taking it (with the take rules).
      if private.task_locked(p_team, p_project, v_task.id) then v_ignored := v_ignored + 1; v_ids := v_ids || v_task.id; continue; end if;
      select count(*) into v_doing from public.tasks t where t.team_id = p_team and t.assignee = v_me and t.status = 'doing';
      if v_doing >= 2 and v_status = 'doing' then v_ignored := v_ignored + 1; v_ids := v_ids || v_task.id; continue; end if;
    end if;
    v_changed := v_status <> v_task.status or coalesce(x ->> 'needs', v_task.needs) <> v_task.needs
      or (x ? 'files' and coalesce(x -> 'files', '[]'::jsonb) <> to_jsonb(coalesce(v_task.files, '{}')))
      or (x ? 'deliverables' and coalesce(x -> 'deliverables', '[]'::jsonb) <> to_jsonb(coalesce(v_task.deliverables, '{}')));
    if not v_changed then continue; end if;
    update public.tasks t set
      status = v_status,
      needs = case when v_status = 'needs-you' then left(coalesce(x ->> 'needs', t.needs), 300) else '' end,
      needs_since = case when v_status = 'needs-you' then coalesce(t.needs_since, now()) else null end,
      files = case when x ? 'files' then (select coalesce(array_agg(left(v, 200)), '{}') from (select jsonb_array_elements_text(x -> 'files') v limit 50) f) else t.files end,
      deliverables = case when x ? 'deliverables' then (select coalesce(array_agg(left(v, 200)), '{}') from (select jsonb_array_elements_text(x -> 'deliverables') v limit 30) d) else t.deliverables end,
      assignee = case when t.assignee is null and v_status in ('doing', 'review', 'needs-you') then v_me else t.assignee end
    where t.team_id = p_team and t.project_id = p_project and t.id = v_task.id;
    v_updated := v_updated + 1;
  end loop;
  perform private.owner_log_add(p_team, 'handoff',
    coalesce(private.my_name(p_team), 'A member') || ' imported a handoff' || coalesce(nullif(' (' || left(p_file, 80) || ')', ' ()'), '') || ' · '
      || v_updated || ' updated, ' || v_suggested || ' sent as suggestions, ' || v_ignored || ' ignored',
    jsonb_build_object('project', p_project, 'updated', v_updated, 'suggested', v_suggested, 'ignored', v_ignored, 'ignoredIds', to_jsonb(v_ids)));
  return jsonb_build_object('updated', v_updated, 'suggested', v_suggested, 'ignored', v_ignored, 'ignoredIds', to_jsonb(v_ids));
end $$;
revoke all on function public.member_handoff(uuid, text, jsonb, text) from anon, public;
grant execute on function public.member_handoff(uuid, text, jsonb, text) to authenticated;

create or replace function public.review_task(p_team uuid, p_project text, p_task text, p_decision text, p_note text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_task public.tasks; v_who text; v_reward int; v_budget jsonb; v_count int; v_roll double precision;
  v_mat text; v_val int; v_left int; v_bonus jsonb := null;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner reviews' using errcode = '42501'; end if;
  select * into v_task from public.tasks t where t.team_id = p_team and t.project_id = p_project and t.id = p_task for update;
  if v_task.id is null then raise exception 'no such task' using errcode = 'P0002'; end if;
  if v_task.status <> 'review' then raise exception 'this task is not waiting for review' using errcode = '42501'; end if;
  -- 0018: a person's payment and bonus, one at a time (two concurrent approvals neither lose nor duplicate the bonus).
  if v_task.assignee is not null then perform private.lock_person(p_team, v_task.assignee); end if;
  v_who := coalesce((select m.name from public.members m where m.team_id = p_team and m.user_id = v_task.assignee), 'someone');
  v_reward := coalesce(v_task.reward, 0);
  if p_decision = 'approve' then
    if v_reward > 0 and v_task.assignee is not null then
      -- The payment moves from Committed to Paid: Free does not change, but if it is already negative, do not approve.
      v_budget := private.budget_of(p_team, p_project);
      if (v_budget ->> 'set')::boolean and (v_budget ->> 'free')::int < 0 then
        raise exception 'the budget would go below zero: raise the budget first (Free is $%)', (v_budget ->> 'free') using errcode = '42501';
      end if;
    end if;
    perform set_config('tasky.approving', 'on', true);
    update public.tasks t set status = 'done', back_comment = '' where t.team_id = p_team and t.project_id = p_project and t.id = p_task;
    perform set_config('tasky.approving', 'off', true);
    perform private.owner_log_add(p_team, 'approve', 'You approved ' || v_task.id || ' · ' || v_task.title || ' (' || v_who || ')' || case when v_reward > 0 then ' · paid $' || v_reward else '' end,
      jsonb_build_object('project', p_project, 'task', p_task, 'user', v_task.assignee, 'amount', v_reward));
    -- 0018: a task is paid only once, even if it is reopened and approved again.
    if v_reward > 0 and v_task.assignee is not null and exists (select 1 from public.ledger l where l.team_id = p_team and l.project_id = p_project and l.task_id = v_task.id and l.kind = 'pay') then
      perform private.owner_log_add(p_team, 'approve', v_task.id || ' was already paid once: no second payment', jsonb_build_object('project', p_project, 'task', p_task));
      v_reward := 0;
    end if;
    if v_reward > 0 and v_task.assignee is not null then
      insert into public.ledger (team_id, project_id, user_id, user_name, kind, task_id, task_title, iron, crystal, amount, created_by)
        values (p_team, p_project, v_task.assignee, v_who, 'pay', v_task.id, left(v_task.title, 200), v_reward / 5, v_reward / 5 * 2, v_reward, (select auth.uid()));
      -- Every 4 approvals, a random bonus from the project's bonus pool
      select count(*) into v_count from public.ledger l where l.team_id = p_team and l.user_id = v_task.assignee and l.kind = 'pay';
      if v_count % 4 = 0 then
        v_roll := random();
        if v_roll < 0.6 then v_mat := 'iron'; v_val := 1; elsif v_roll < 0.9 then v_mat := 'crystal'; v_val := 2; else v_mat := 'gold'; v_val := 5; end if;
        v_left := private.bonus_left(p_team, p_project);
        if v_left >= v_val then
          insert into public.ledger (team_id, project_id, user_id, user_name, kind, task_id, task_title, iron, crystal, gold, amount, note, created_by)
            values (p_team, p_project, v_task.assignee, v_who, 'bonus', v_task.id, left(v_task.title, 200),
              case when v_mat = 'iron' then 1 else 0 end, case when v_mat = 'crystal' then 1 else 0 end, case when v_mat = 'gold' then 1 else 0 end, v_val, 'Bonus for ' || v_count || ' approved tasks', (select auth.uid()));
          v_bonus := jsonb_build_object('material', v_mat, 'amount', v_val);
          insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
            values (p_team, v_task.assignee, 'bonus', p_project, v_task.id, (select auth.uid()), coalesce(private.my_name(p_team), ''), 'Bonus: 1 ' || initcap(v_mat));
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
  return jsonb_build_object('task', p_task, 'decision', p_decision, 'paid', case when p_decision = 'approve' then v_reward else 0 end, 'bonus', v_bonus);
end $$;
revoke all on function public.review_task(uuid, text, text, text, text) from anon, public;
grant execute on function public.review_task(uuid, text, text, text, text) to authenticated;
