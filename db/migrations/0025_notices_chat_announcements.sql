-- Tasky · Team mode · 0025: personal notices, team chat and announcements. Runs after 0024.
-- Adds two tables and functions; replaces a function, a policy and the list of notice kinds. Does not change data.
--
-- Notices (public.notifications, always for a single person; the RLS from 0003 already enforces that):
-- - to the team lead: someone took a task ('took'), uploaded files to a task ('uploaded', at most one every 10 minutes
--   per task and person), delivered ('review', already existed), sent a suggestion ('suggested'), asked for a cash out
--   ('cashout', already existed), and a task taken more than 3 days ago with no activity ('stale', also to its holder);
-- - to a member: approved and paid, Check this, rejected, their suggestion became a task, cash out paid, bonus (these
--   already existed), an announcement for them ('announcement') and new chat messages ('chat').
-- - public.check_stale(p_team): checks for idle tasks and notifies only once each time a task goes idle. The app
--   calls it on sign-in and every half hour (no cron needed).
--
-- Chat (public.chat): a "Team" channel for the whole team (to_user null) and direct messages between two people. Text,
-- images and files (in the same bucket, with the same limits). Read by the team lead and the members involved; a Viewer
-- cannot see it or know it exists.
--
-- Announcements (public.announcements): only the team lead posts, pins and deletes them, and chooses who sees each one
-- (everyone or specific people).

alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in ('assigned', 'mention', 'review', 'approved', 'sent_back', 'needs_you', 'message', 'cashout', 'paid_out', 'bonus', 'rejected', 'suggestion',
  'took', 'uploaded', 'suggested', 'stale', 'announcement', 'chat', 'level', 'finding'));

create or replace function private.on_task_change() returns trigger
language plpgsql security definer set search_path = '' as $$
declare o record;
begin
  if current_setting('tasky.restoring', true) = 'on' then return null; end if;
  if tg_op = 'INSERT' then
    if new.assignee is not null then perform private.notify(new.team_id, new.assignee, 'assigned', new.project_id, new.id, new.title); end if;
    return null;
  end if;
  if new.assignee is distinct from old.assignee and new.assignee is not null then
    perform private.notify(new.team_id, new.assignee, 'assigned', new.project_id, new.id, new.title);
    -- 0025: someone took a task: notify the team lead (the notice row says who, which task and when).
    if new.assignee = (select auth.uid()) then
      for o in select m.user_id from public.members m where m.team_id = new.team_id and m.role = 'owner' loop
        perform private.notify(new.team_id, o.user_id, 'took', new.project_id, new.id, new.id || ' · ' || new.title);
      end loop;
    end if;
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

-- Files uploaded to a task: notify the team lead (unless they uploaded them), at most once every 10 minutes per task
-- and person.
create or replace function private.on_file_upload() returns trigger
language plpgsql security definer set search_path = '' as $$
declare o record; v_title text;
begin
  if current_setting('tasky.restoring', true) = 'on' or private.is_owner(new.team_id) then return null; end if;
  select t.title into v_title from public.tasks t where t.team_id = new.team_id and t.project_id = new.project_id and t.id = new.task_id;
  for o in select m.user_id from public.members m where m.team_id = new.team_id and m.role = 'owner' loop
    if not exists (select 1 from public.notifications n where n.team_id = new.team_id and n.user_id = o.user_id and n.kind = 'uploaded'
                     and n.project_id = new.project_id and n.task_id = new.task_id and n.actor = (select auth.uid()) and n.created_at > now() - interval '10 minutes') then
      perform private.notify(new.team_id, o.user_id, 'uploaded', new.project_id, new.task_id, new.task_id || ' · ' || coalesce(v_title, '') || ' · ' || new.name);
    end if;
  end loop;
  return null;
end $$;
drop trigger if exists files_notify on public.files;
create trigger files_notify after insert on public.files for each row execute function private.on_file_upload();

-- A new suggestion: notify the team lead.
create or replace function private.on_suggestion() returns trigger
language plpgsql security definer set search_path = '' as $$
declare o record;
begin
  if current_setting('tasky.restoring', true) = 'on' then return null; end if;
  for o in select m.user_id from public.members m where m.team_id = new.team_id and m.role = 'owner' loop
    perform private.notify(new.team_id, o.user_id, case when new.kind = 'finding' then 'finding' else 'suggested' end, nullif(new.project_id, ''), null, coalesce(nullif(new.title, ''), left(new.body, 120)));
  end loop;
  return null;
end $$;
drop trigger if exists suggestions_notify on public.suggestions;
create trigger suggestions_notify after insert on public.suggestions for each row execute function private.on_suggestion();

-- Tasks taken more than 3 days ago with no activity: notify the team lead and the holder, once each time a task goes
-- idle.
create or replace function public.check_stale(p_team uuid) returns integer
language plpgsql security definer set search_path = '' as $$
declare r record; o record; v_n integer := 0; v_who text; v_body text;
begin
  if not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  for r in
    select t.project_id, t.id, t.title, t.assignee, greatest(t.updated_at, coalesce(d.updated_at, t.updated_at),
             coalesce((select max(f.uploaded_at) from public.files f where f.team_id = t.team_id and f.project_id = t.project_id and f.task_id = t.id), t.updated_at)) as moved,
           (select max(k.at) from public.owner_log k where k.team_id = t.team_id and k.kind = 'take' and k.data ->> 'task' = t.id and k.data ->> 'project' = t.project_id) as taken
    from public.tasks t left join public.task_details d on d.team_id = t.team_id and d.project_id = t.project_id and d.task_id = t.id
    where t.team_id = p_team and t.assignee is not null and t.status in ('doing', 'needs-you', 'blocked')
  loop
    if r.moved > now() - interval '3 days' then continue; end if;
    if exists (select 1 from public.notifications n where n.team_id = p_team and n.kind = 'stale' and n.project_id = r.project_id and n.task_id = r.id and n.created_at > r.moved) then continue; end if;
    select m.name into v_who from public.members m where m.team_id = p_team and m.user_id = r.assignee;
    v_body := coalesce(v_who, 'Someone') || ' took ' || r.id || ' ' || greatest(3, floor(extract(epoch from now() - coalesce(r.taken, r.moved)) / 86400))::int || ' days ago and has not delivered';
    insert into public.notifications (team_id, user_id, kind, project_id, task_id, actor, actor_name, body)
      select p_team, m.user_id, 'stale', r.project_id, r.id, r.assignee, coalesce(v_who, ''), left(v_body, 300)
      from public.members m where m.team_id = p_team and (m.role = 'owner' or m.user_id = r.assignee);
    v_n := v_n + 1;
  end loop;
  return v_n;
end $$;
revoke all on function public.check_stale(uuid) from anon, public;
grant execute on function public.check_stale(uuid) to authenticated;

-- ============================================================================ Chat
create table if not exists public.chat (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  author uuid not null default auth.uid(),
  author_name text not null default '',
  to_user uuid,
  body text not null default '' check (length(body) <= 4000),
  files text[] not null default '{}' check (cardinality(files) <= 10),
  created_at timestamptz not null default now(),
  deleted boolean not null default false,
  check (length(body) > 0 or cardinality(files) > 0)
);
create index if not exists chat_team_at on public.chat (team_id, created_at desc);
alter table public.chat enable row level security;
revoke all on public.chat from anon, authenticated, public;
grant select, insert on public.chat to authenticated;
grant update (deleted) on public.chat to authenticated;
drop policy if exists chat_select on public.chat;
drop policy if exists chat_insert on public.chat;
drop policy if exists chat_update on public.chat;
create policy chat_select on public.chat for select to authenticated
  using ((select private.is_writer(team_id)) and (to_user is null or to_user = (select auth.uid()) or author = (select auth.uid())));
create policy chat_insert on public.chat for insert to authenticated
  with check ((select private.is_writer(team_id)) and author = (select auth.uid())
    and (to_user is null or exists (select 1 from public.members m where m.team_id = chat.team_id and m.user_id = chat.to_user and m.role in ('owner', 'member'))));
create policy chat_update on public.chat for update to authenticated using (author = (select auth.uid())) with check (author = (select auth.uid()));

create or replace function private.stamp_chat() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    new.author := (select auth.uid()); new.author_name := coalesce(private.my_name(new.team_id), ''); new.created_at := now(); new.deleted := false;
    -- A message's files live in <team>/chat/…
    if exists (select 1 from unnest(new.files) x where split_part(x, '/', 1) <> new.team_id::text or split_part(x, '/', 2) <> 'chat') then
      raise exception 'chat files live in the chat folder of this team' using errcode = '22023';
    end if;
  end if;
  return new;
end $$;
-- An update can only delete the message (deleted); nothing else changes.
create or replace function private.stamp_chat_update() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  new.author := old.author; new.author_name := old.author_name; new.team_id := old.team_id; new.to_user := old.to_user;
  new.body := old.body; new.files := old.files; new.created_at := old.created_at;
  return new;
end $$;
drop trigger if exists chat_stamp on public.chat;
drop trigger if exists chat_stamp_update on public.chat;
create trigger chat_stamp before insert on public.chat for each row execute function private.stamp_chat();
create trigger chat_stamp_update before update on public.chat for each row execute function private.stamp_chat_update();

-- A new message: notify the recipient (direct message) or the team (Team channel).
create or replace function private.on_chat() returns trigger
language plpgsql security definer set search_path = '' as $$
declare m record; v_body text := coalesce(nullif(left(new.body, 160), ''), 'sent a file');
begin
  if new.to_user is not null then perform private.notify(new.team_id, new.to_user, 'chat', null, null, v_body);
  else
    for m in select mm.user_id from public.members mm where mm.team_id = new.team_id and mm.role in ('owner', 'member') loop
      perform private.notify(new.team_id, m.user_id, 'chat', null, null, 'Team · ' || v_body);
    end loop;
  end if;
  return null;
end $$;
drop trigger if exists chat_notify on public.chat;
create trigger chat_notify after insert on public.chat for each row execute function private.on_chat();

-- ============================================================================ Announcements
create table if not exists public.announcements (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  author uuid not null default auth.uid(),
  author_name text not null default '',
  title text not null default '' check (length(title) <= 200),
  body text not null default '' check (length(body) <= 4000),
  audience uuid[],
  pinned boolean not null default false,
  created_at timestamptz not null default now(),
  check (length(title) > 0 or length(body) > 0)
);
alter table public.announcements enable row level security;
revoke all on public.announcements from anon, authenticated, public;
grant select, insert, update, delete on public.announcements to authenticated;
drop policy if exists announcements_select on public.announcements;
drop policy if exists announcements_insert on public.announcements;
drop policy if exists announcements_update on public.announcements;
drop policy if exists announcements_delete on public.announcements;
create policy announcements_select on public.announcements for select to authenticated
  using ((select private.is_owner(team_id)) or ((select private.is_writer(team_id)) and (audience is null or (select auth.uid()) = any(audience))));
create policy announcements_insert on public.announcements for insert to authenticated with check ((select private.is_owner(team_id)));
create policy announcements_update on public.announcements for update to authenticated using ((select private.is_owner(team_id))) with check ((select private.is_owner(team_id)));
create policy announcements_delete on public.announcements for delete to authenticated using ((select private.is_owner(team_id)));

create or replace function private.on_announcement() returns trigger
language plpgsql security definer set search_path = '' as $$
declare m record;
begin
  if tg_op = 'INSERT' then
    new.author := (select auth.uid()); new.author_name := coalesce(private.my_name(new.team_id), ''); new.created_at := now();
  else
    new.author := old.author; new.author_name := old.author_name; new.created_at := old.created_at; new.team_id := old.team_id;
  end if;
  return new;
end $$;
drop trigger if exists announcements_stamp on public.announcements;
create trigger announcements_stamp before insert or update on public.announcements for each row execute function private.on_announcement();
create or replace function private.on_announcement_notify() returns trigger
language plpgsql security definer set search_path = '' as $$
declare m record;
begin
  for m in select mm.user_id from public.members mm where mm.team_id = new.team_id and mm.role in ('owner', 'member') and (new.audience is null or mm.user_id = any(new.audience)) loop
    perform private.notify(new.team_id, m.user_id, 'announcement', null, null, coalesce(nullif(new.title, ''), left(new.body, 160)));
  end loop;
  return null;
end $$;
drop trigger if exists announcements_notify on public.announcements;
create trigger announcements_notify after insert on public.announcements for each row execute function private.on_announcement_notify();

alter publication supabase_realtime add table public.chat, public.announcements;

-- ============================================================================ Chat files
-- The 0024 policy, plus: a chat file can be downloaded by whoever can see its message. The team lead can download
-- everything else, but not the files of direct messages between two other people.
drop policy if exists tasky_files_read on storage.objects;
create policy tasky_files_read on storage.objects for select to authenticated using (
  bucket_id = 'tasky-files' and (
    ((select private.is_owner(private.path_team(objects.name))) and split_part(objects.name, '/', 2) <> 'chat')
    or exists (select 1 from public.files f join public.tasks t on t.team_id = f.team_id and t.project_id = f.project_id and t.id = f.task_id
               where f.team_id = private.path_team(objects.name) and f.path = objects.name and t.assignee = (select auth.uid()))
    or (split_part(objects.name, '/', 2) = 'suggestions' and exists (select 1 from public.suggestions s
               where s.team_id = private.path_team(objects.name) and s.author = (select auth.uid()) and objects.name = any(s.files)))
    or (split_part(objects.name, '/', 2) = 'chat' and exists (select 1 from public.chat c
               where c.team_id = private.path_team(objects.name) and objects.name = any(c.files) and not c.deleted
                 and (select private.is_writer(c.team_id)) and (c.to_user is null or c.to_user = (select auth.uid()) or c.author = (select auth.uid()))))
  ));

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
  return jsonb_build_object('version', 25, 'missing', to_jsonb(v_missing));
end $$;
revoke all on function public.tasky_schema() from anon, public;
grant execute on function public.tasky_schema() to authenticated, service_role;
