-- Tasky · Team mode · 0020: images, video and links on tasks. Runs after 0019. Adds a column and changes who can read
-- files. Does not touch data.
--
-- - public.files.link: a link (YouTube, Loom, Drive…) stored as a "file" with no content: a card that opens in another
--   tab. http(s) only. It goes in as a Reference (kind 'starting', the team lead) or as a Delivery (kind 'delivery').
-- - Who sees files: before, any team member (including a Viewer with an account). Now only the team lead and members
--   (is_writer): a Viewer gets neither the list (public.files) nor the content (storage). A visitor with a viewer link
--   already had nothing (they have no account).
-- - Signed URLs (for downloads) expire: the app requests them for 2 minutes. Viewing an image or video inside the app
--   uses the viewer's own session, so this rule decides that too.

alter table public.files add column if not exists link text;
alter table public.files drop constraint if exists files_link_ok;
alter table public.files add constraint files_link_ok check (link is null or (link ~* '^https?://[^[:space:]]+$' and length(link) <= 2000));

drop policy if exists files_select on public.files;
create policy files_select on public.files for select to authenticated using ((select private.is_writer(team_id)));

drop policy if exists tasky_files_read on storage.objects;
create policy tasky_files_read on storage.objects for select to authenticated
  using (bucket_id = 'tasky-files' and (select private.is_writer(private.path_team(name))));
