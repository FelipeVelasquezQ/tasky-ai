-- Roles: who may change roles, what happens to the work of someone who becomes a Viewer, and what a Viewer reads.
\ir helpers.sql

-- Only the team lead changes roles.
set local role authenticated; select set_config('request.jwt.claim.sub', :'ANA', true);
select t.check(t.refused($$select public.set_member_role('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000c', 'owner')$$),
  'a member cannot change roles');
select set_config('request.jwt.claim.sub', :'LEA', true);
select t.check(t.refused($$select public.set_member_role('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-00000000000a', 'member')$$),
  'the team lead cannot change their own role');

-- Ana becomes a Viewer: her task in progress goes back to Open, the one in review keeps her for the lead to decide.
select public.set_member_role(:'TEAM', :'ANA', 'viewer');
reset role;
select t.check((select assignee is null and status = 'todo' from public.tasks where id = 'T2'), 'the task in progress goes back to Open');
select t.check((select assignee = :'ANA' and status = 'review' from public.tasks where id = 'T3'), 'the task in review keeps its person');

-- A Viewer reads no team tables: no task text, no names, no one else's contact.
set local role authenticated; select set_config('request.jwt.claim.sub', :'VI', true);
select t.check((select count(*) from public.tasks) = 0, 'a viewer reads no tasks');
select t.check((select count(*) from public.projects) = 0, 'a viewer reads no projects');
select t.check((select count(*) from public.members) <= 1, 'a viewer reads only their own member row');
select t.check((select count(*) from public.member_contacts where user_id <> '00000000-0000-0000-0000-00000000000d') = 0,
  'a viewer reads no one else''s email address');
-- What a Viewer does get has no titles or missions.
select t.check(public.viewer_view(:'TEAM')::text !~ 'Secret', 'the viewer universe carries no task text');
reset role;

-- A member reads the team's tasks but no one else's email address (the team lead and the email function do).
set local role authenticated; select set_config('request.jwt.claim.sub', :'BO', true);
select t.check((select count(*) from public.tasks) = 3, 'a member reads the team''s tasks');
select t.check((select count(*) from public.member_contacts where user_id <> '00000000-0000-0000-0000-00000000000c') = 0,
  'a member does not read other people''s email addresses');
reset role;

rollback;
