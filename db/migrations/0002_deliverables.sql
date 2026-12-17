-- Tasky · Team mode · 0002: deliverables (each task's files, with versions) and their private storage.
-- Run after 0001.
-- Each upload is a new row (version 1, 2, 3…): a previous version is never overwritten or deleted. Only the team lead
-- can mark one as deleted. Files live in the private "tasky-files" bucket, at <team_id>/<project>/<task>/<file>.

create table public.files (
  id uuid primary key default gen_random_uuid(),
  team_id uuid not null references public.teams(id) on delete cascade,
  project_id text not null,
  task_id text not null,
  name text not null check (length(name) between 1 and 200),
  version integer not null check (version >= 1),
  kind text not null default 'delivery' check (kind in ('delivery', 'starting')),
  path text not null,
  size bigint not null default 0 check (size >= 0),
  mime text not null default '',
  note text not null default '' check (length(note) <= 500),
  uploaded_by uuid default auth.uid(),
  uploaded_by_name text not null default '',
  uploaded_at timestamptz not null default now(),
  deleted boolean not null default false,
  deleted_by uuid,
  unique (team_id, project_id, task_id, kind, name, version),
  check (position(team_id::text || '/' in path) = 1)
);
create index files_task on public.files (team_id, project_id, task_id);

alter table public.files enable row level security;
revoke all on public.files from anon, public;
grant select, insert, update on public.files to authenticated;

-- Every member sees the files; the team lead and Members upload deliveries; only the team lead uploads
-- "Starting files" and deletes.
create policy files_select on public.files for select to authenticated using ((select private.is_member(team_id)));
create policy files_insert on public.files for insert to authenticated
  with check ((select private.is_writer(team_id)) and (kind = 'delivery' or (select private.is_owner(team_id))));
create policy files_update on public.files for update to authenticated using ((select private.is_owner(team_id))) with check ((select private.is_owner(team_id)));

-- The server records who uploaded and who deleted.
create or replace function private.stamp_file() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_deleted boolean := new.deleted;
begin
  if tg_op = 'INSERT' then
    new.uploaded_by := (select auth.uid());
    new.uploaded_by_name := private.my_name(new.team_id);
    new.uploaded_at := now();
    new.deleted := false;
    new.deleted_by := null;
  else
    -- A version never changes: it can only be marked as deleted (or restored).
    new := old;
    new.deleted := v_deleted;
    new.deleted_by := case when v_deleted then (select auth.uid()) else null end;
  end if;
  return new;
end $$;
create trigger files_stamp before insert or update on public.files for each row execute function private.stamp_file();

alter publication supabase_realtime add table public.files;

-- ============================================================================
-- Storage: private bucket and its rules
-- ============================================================================
-- Per-file limit: 25 MB (26214400 bytes). If you change it here, also change maxFileMB in tasky-config.json.
insert into storage.buckets (id, name, public, file_size_limit) values ('tasky-files', 'tasky-files', false, 26214400)
  on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

-- A file's team is the first folder of its path. If that is not a uuid, the file belongs to no team.
create or replace function private.path_team(p_name text) returns uuid
language plpgsql immutable security definer set search_path = '' as $$
begin
  return split_part(p_name, '/', 1)::uuid;
exception when others then
  return null;
end $$;
grant execute on function private.path_team(text) to authenticated;

-- Download (and request a temporary link): members of that team only. Upload: team lead and Member.
-- Delete: team lead only.
create policy tasky_files_read on storage.objects for select to authenticated
  using (bucket_id = 'tasky-files' and (select private.is_member(private.path_team(name))));
create policy tasky_files_upload on storage.objects for insert to authenticated
  with check (bucket_id = 'tasky-files' and (select private.is_writer(private.path_team(name))));
create policy tasky_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'tasky-files' and (select private.is_owner(private.path_team(name))));
