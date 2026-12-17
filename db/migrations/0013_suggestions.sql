-- Tasky · Team mode · 0013: the team lead decides on suggestions. Runs after 0012. Adds a function, a notification
-- kind and realtime for public.suggestions (the table comes from 0010).
--
-- - A Member (or the team lead) proposes with an INSERT into public.suggestions: kind Task, Design or Idea, a short text
--   and optional files (paths in the team bucket). Nobody changes it through the table.
-- - The team lead decides with public.decide_suggestion: 'task' ("Make it a task": picks the workflow and price; the
--   server creates the task with the next id in that workflow) or 'not_now'. On 'task', the author gets "Your suggestion
--   became a task".
-- - A Member cannot create tasks by any route (the tasks RLS from 0001 already enforces it): suggestions carry no price.

alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in ('assigned', 'mention', 'review', 'approved', 'sent_back', 'needs_you', 'message', 'cashout', 'paid_out', 'bonus', 'rejected', 'suggestion'));

alter publication supabase_realtime add table public.suggestions;

create or replace function public.decide_suggestion(p_team uuid, p_id uuid, p_decision text, p_workflow text default null, p_reward integer default 0, p_title text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_s public.suggestions; v_n int; v_id text; v_pos int; v_title text; v_files text;
begin
  if not private.is_owner(p_team) then raise exception 'only the owner decides suggestions' using errcode = '42501'; end if;
  select * into v_s from public.suggestions s where s.team_id = p_team and s.id = p_id for update;
  if v_s.id is null then raise exception 'no such suggestion' using errcode = 'P0002'; end if;
  if v_s.status <> 'open' then raise exception 'this suggestion was already decided' using errcode = '42501'; end if;
  if p_decision = 'not_now' then
    update public.suggestions s set status = 'declined', decided_at = now(), decided_by = (select auth.uid()) where s.id = v_s.id;
    perform private.owner_log_add(p_team, 'suggestion', 'You said not now to ' || v_s.author_name || '''s suggestion' || coalesce(nullif(' · ' || v_s.title, ' · '), ''), jsonb_build_object('id', v_s.id));
    return jsonb_build_object('id', v_s.id, 'decision', 'not_now');
  end if;
  if p_decision <> 'task' then raise exception 'unknown decision' using errcode = '22023'; end if;
  if coalesce(p_reward, 0) not in (0, 5, 10, 20) then raise exception 'the price is 0, 5, 10 or 20' using errcode = '22023'; end if;
  if not exists (select 1 from public.projects p where p.team_id = p_team and p.id = v_s.project_id) then raise exception 'the suggestion has no project' using errcode = 'P0002'; end if;
  if not exists (select 1 from public.workflows w where w.team_id = p_team and w.project_id = v_s.project_id and w.id = p_workflow) then raise exception 'no such workflow' using errcode = 'P0002'; end if;
  -- The next id in the workflow: S7 if the highest is S6 (nothing is renumbered).
  select coalesce(max(((regexp_match(t.id, '^' || p_workflow || '([0-9]+)$'))[1])::int), 0) + 1 into v_n
    from public.tasks t where t.team_id = p_team and t.project_id = v_s.project_id;
  v_id := p_workflow || v_n;
  while exists (select 1 from public.tasks t where t.team_id = p_team and t.project_id = v_s.project_id and t.id = v_id) loop v_n := v_n + 1; v_id := p_workflow || v_n; end loop;
  select coalesce(max(t.position), 0) + 1 into v_pos from public.tasks t where t.team_id = p_team and t.project_id = v_s.project_id;
  v_title := left(coalesce(nullif(btrim(p_title), ''), nullif(v_s.title, ''), 'Suggestion'), 300);
  v_files := case when cardinality(v_s.files) > 0 then E'\n\nFiles from the suggestion: ' || array_to_string(array(select regexp_replace(f, '^.*/', '') from unnest(v_s.files) f), ', ') else '' end;
  insert into public.tasks (team_id, project_id, id, workflow, title, mission, status, reward, position)
    values (p_team, v_s.project_id, v_id, p_workflow, v_title, left(coalesce(v_s.body, '') || E'\n\nSuggested by ' || v_s.author_name || ' (' || initcap(v_s.kind) || ').' || v_files, 2000), 'todo', coalesce(p_reward, 0), v_pos);
  update public.suggestions s set status = 'accepted', task_id = v_id, decided_at = now(), decided_by = (select auth.uid()) where s.id = v_s.id;
  if v_s.author is not null and v_s.author <> (select auth.uid()) then
    insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
      values (p_team, v_s.author, 'suggestion', v_s.project_id, v_id, (select auth.uid()), coalesce(private.my_name(p_team), ''), 'Your suggestion became a task: ' || v_id || ' · ' || v_title);
  end if;
  perform private.owner_log_add(p_team, 'suggestion', 'You made ' || v_s.author_name || '''s suggestion a task: ' || v_id || ' · ' || v_title || case when coalesce(p_reward, 0) > 0 then ' · $' || p_reward else '' end,
    jsonb_build_object('id', v_s.id, 'task', v_id, 'project', v_s.project_id));
  return jsonb_build_object('id', v_s.id, 'decision', 'task', 'task', v_id);
end $$;
revoke all on function public.decide_suggestion(uuid, uuid, text, text, integer, text) from anon, public;
grant execute on function public.decide_suggestion(uuid, uuid, text, text, integer, text) to authenticated;
