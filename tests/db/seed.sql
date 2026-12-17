-- One team: Lea (team lead), Ana and Bo (members), Vi (viewer). One project with one workflow and three tasks.
-- The ids are fixed so the tests can name them.
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'lea@example.test'),
  ('00000000-0000-0000-0000-00000000000b', 'ana@example.test'),
  ('00000000-0000-0000-0000-00000000000c', 'bo@example.test'),
  ('00000000-0000-0000-0000-00000000000d', 'vi@example.test');
insert into public.teams (id, name) values ('11111111-1111-1111-1111-111111111111', 'Team One');
insert into public.members (team_id, user_id, name, role) values
  ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000a', 'Lea', 'owner'),
  ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000b', 'Ana', 'member'),
  ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000c', 'Bo', 'member'),
  ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000d', 'Vi', 'viewer');
insert into public.member_contacts (team_id, user_id, email) values
  ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000a', 'lea@example.test'),
  ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000b', 'ana@example.test'),
  ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000c', 'bo@example.test'),
  ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000d', 'vi@example.test')
  on conflict do nothing;
insert into public.projects (team_id, id, name) values ('11111111-1111-1111-1111-111111111111', 'p1', 'Website');
insert into public.workflows (team_id, project_id, id, name) values ('11111111-1111-1111-1111-111111111111', 'p1', 'w1', 'Build');
insert into public.tasks (team_id, project_id, id, workflow, title, mission, status, assignee) values
  ('11111111-1111-1111-1111-111111111111', 'p1', 'T1', 'w1', 'Secret title one', 'Secret mission', 'todo', null),
  ('11111111-1111-1111-1111-111111111111', 'p1', 'T2', 'w1', 'Secret title two', '', 'doing', '00000000-0000-0000-0000-00000000000b'),
  ('11111111-1111-1111-1111-111111111111', 'p1', 'T3', 'w1', 'Secret title three', '', 'review', '00000000-0000-0000-0000-00000000000b');
insert into public.agents (team_id, id, owner, name) values
  ('11111111-1111-1111-1111-111111111111', 'ag1', '00000000-0000-0000-0000-00000000000b', 'Ana''s agent');
