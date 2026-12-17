-- Tasky · Team mode · 0003: conversation (a thread per task and a chat per project) and notifications.
-- Run after 0002.
-- Notifications are created ONLY by the server (triggers), never by the browser, so nobody can fake one
-- for someone else.

create table public.messages (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  project_id text not null,
  task_id text,                       -- null = the project's general chat
  author uuid default auth.uid(),
  author_name text not null default '',
  body text not null check (length(body) between 1 and 4000),
  created_at timestamptz not null default now(),
  edited_at timestamptz,
  deleted boolean not null default false
);
create index messages_thread on public.messages (team_id, project_id, task_id, created_at);

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('assigned', 'mention', 'review', 'approved', 'sent_back', 'needs_you', 'message')),
  project_id text,
  task_id text,
  actor uuid,
  actor_name text not null default '',
  body text not null default '',
  created_at timestamptz not null default now(),
  read_at timestamptz
);
create index notifications_user on public.notifications (user_id, created_at desc);

alter table public.messages enable row level security;
alter table public.notifications enable row level security;
revoke all on public.messages, public.notifications from anon, public;
-- Columns: a message can only change its text and deleted flag; a notification, only when it was read.
grant select, insert on public.messages to authenticated;
grant update (body, deleted, edited_at) on public.messages to authenticated;
grant select on public.notifications to authenticated;
grant update (read_at) on public.notifications to authenticated;

-- Messages: every member reads; the team lead and Members write; each person edits (and deletes) only their own.
create policy messages_select on public.messages for select to authenticated using ((select private.is_member(team_id)));
create policy messages_insert on public.messages for insert to authenticated with check ((select private.is_writer(team_id)) and author = (select auth.uid()));
create policy messages_update on public.messages for update to authenticated using (author = (select auth.uid())) with check (author = (select auth.uid()) and (select private.is_writer(team_id)));
-- Notifications: each person sees and marks as read only their own.
create policy notifications_select on public.notifications for select to authenticated using (user_id = (select auth.uid()));
create policy notifications_update on public.notifications for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- The server sets the author and the edit time; a message never changes author or location.
create or replace function private.stamp_message() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    new.author := (select auth.uid());
    new.author_name := private.my_name(new.team_id);
    new.created_at := now();
    new.edited_at := null;
    new.deleted := false;
  else
    new.author := old.author; new.author_name := old.author_name; new.team_id := old.team_id;
    new.project_id := old.project_id; new.task_id := old.task_id; new.created_at := old.created_at;
    if new.body is distinct from old.body then new.edited_at := now(); end if;
  end if;
  return new;
end $$;
create trigger messages_stamp before insert or update on public.messages for each row execute function private.stamp_message();

-- One notification for a team member other than the person who made the change.
create or replace function private.notify(p_team uuid, p_user uuid, p_kind text, p_project text, p_task text, p_body text) returns void
language sql security definer set search_path = '' as $$
  insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
  select p_team, p_user, p_kind, p_project, p_task, (select auth.uid()), private.my_name(p_team), left(coalesce(p_body, ''), 300)
  where p_user is not null and p_user is distinct from (select auth.uid())
    and exists (select 1 from public.members m where m.team_id = p_team and m.user_id = p_user)
$$;

-- Task notifications: you are assigned; someone submits for review (to the team leads); your delivery is approved or
-- sent back; one of your tasks moves to Needs you.
create or replace function private.on_task_change() returns trigger
language plpgsql security definer set search_path = '' as $$
declare o record;
begin
  if tg_op = 'INSERT' then
    if new.assignee is not null then perform private.notify(new.team_id, new.assignee, 'assigned', new.project_id, new.id, new.title); end if;
    return null;
  end if;
  if new.assignee is distinct from old.assignee and new.assignee is not null then
    perform private.notify(new.team_id, new.assignee, 'assigned', new.project_id, new.id, new.title);
  end if;
  if new.status = 'review' and old.status <> 'review' then
    for o in select m.user_id from public.members m where m.team_id = new.team_id and m.role = 'owner' loop
      perform private.notify(new.team_id, o.user_id, 'review', new.project_id, new.id, coalesce(nullif(new.review_note, ''), new.title));
    end loop;
  end if;
  if old.status = 'review' and new.status = 'done' then
    perform private.notify(new.team_id, new.assignee, 'approved', new.project_id, new.id, new.title);
  end if;
  if old.status = 'review' and new.status in ('doing', 'todo') then
    perform private.notify(new.team_id, new.assignee, 'sent_back', new.project_id, new.id, coalesce(nullif(new.back_comment, ''), new.title));
  end if;
  if new.status = 'needs-you' and old.status <> 'needs-you' then
    perform private.notify(new.team_id, new.assignee, 'needs_you', new.project_id, new.id, coalesce(nullif(new.needs, ''), new.title));
  end if;
  return null;
end $$;
create trigger tasks_notify after insert or update on public.tasks for each row execute function private.on_task_change();

-- Message notifications: @name mentions that person; a message on a task notifies its assignee.
create or replace function private.on_message() returns trigger
language plpgsql security definer set search_path = '' as $$
declare m record; v_assignee uuid; v_told uuid[] := '{}';
begin
  for m in select mm.user_id, mm.name from public.members mm where mm.team_id = new.team_id loop
    if lower(new.body) ~ ('(^|[^[:alnum:]_])@' || regexp_replace(lower(m.name), '([^[:alnum:] ])', '\\\1', 'g') || '($|[^[:alnum:]_])') then
      v_told := v_told || m.user_id;
      perform private.notify(new.team_id, m.user_id, 'mention', new.project_id, new.task_id, left(new.body, 200));
    end if;
  end loop;
  if new.task_id is not null then
    select t.assignee into v_assignee from public.tasks t where t.team_id = new.team_id and t.project_id = new.project_id and t.id = new.task_id;
    if v_assignee is not null and not (v_assignee = any (v_told)) then
      perform private.notify(new.team_id, v_assignee, 'message', new.project_id, new.task_id, left(new.body, 200));
    end if;
  end if;
  return null;
end $$;
create trigger messages_notify after insert on public.messages for each row execute function private.on_message();

alter publication supabase_realtime add table public.messages, public.notifications;
