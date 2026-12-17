-- Time counters (0033): app time and agent time cannot grow faster than the clock, and the history line of an agent
-- session reads only a sane number of minutes.
\ir helpers.sql

-- App time: the first call of the day is taken as is (up to 120 s); a quick second call adds only the elapsed time.
set local role authenticated; select set_config('request.jwt.claim.sub', :'ANA', true);
select t.check(public.add_app_time(:'TEAM', 60) = 60, 'first app time call of the day is accepted');
select t.check(public.add_app_time(:'TEAM', 60) = 0, 'an immediate second call adds nothing (no grace per call)');
reset role;
update public.app_time set last_at = now() - interval '61 seconds' where user_id = :'ANA';
set local role authenticated; select set_config('request.jwt.claim.sub', :'ANA', true);
select t.check(public.add_app_time(:'TEAM', 60) = 60, 'a call a minute later adds the minute');
-- A viewer cannot log app time.
select set_config('request.jwt.claim.sub', :'VI', true);
select t.check(t.refused($$select public.add_app_time('11111111-1111-1111-1111-111111111111', 60)$$), 'a viewer cannot log app time');
reset role;

-- Agent time: one agent gets the wall clock since its first log today plus five minutes, however it splits the calls.
set local role authenticated; select set_config('request.jwt.claim.sub', :'ANA', true);
select public.add_agent_time(:'TEAM', 'ag1', 's1', 'p1', 'T2', 300);
select public.add_agent_time(:'TEAM', 'ag1', 's1', 'p1', 'T2', 300);
select public.add_agent_time(:'TEAM', 'ag1', 's2', 'p1', 'T3', 300);
reset role;
select t.check((select sum(seconds) from public.agent_time where agent_id = 'ag1') between 300 and 301,
  'repeated agent time calls stop at five minutes when no time has passed');
update public.agent_time set started_at = now() - interval '10 minutes' where agent_id = 'ag1';
set local role authenticated; select set_config('request.jwt.claim.sub', :'ANA', true);
select public.add_agent_time(:'TEAM', 'ag1', 's1', 'p1', 'T2', 300);
select public.add_agent_time(:'TEAM', 'ag1', 's1', 'p1', 'T2', 300);
select public.add_agent_time(:'TEAM', 'ag1', 's1', 'p1', 'T2', 300);
reset role;
select t.check((select sum(seconds) from public.agent_time where agent_id = 'ag1') between 900 and 901,
  'after ten minutes the agent has fifteen minutes at most (ten of clock plus five)');
-- Only the agent's owner logs its time.
set local role authenticated; select set_config('request.jwt.claim.sub', :'BO', true);
select t.check(t.refused($$select public.add_agent_time('11111111-1111-1111-1111-111111111111', 'ag1', 's9', 'p1', 'T2', 60)$$),
  'someone else cannot log time for Ana''s agent');
reset role;

-- The agent-session line in the team lead's history: numbers capped at a day, anything else counts as 0.
insert into public.events (id, team_id, kind, task_id, data) values
  ('e1', :'TEAM', 'agentSession', 'T2', '{"agentName": "ag", "minutes": 99999999}'),
  ('e2', :'TEAM', 'agentSession', 'T2', '{"agentName": "ag", "minutes": "a lot"}');
select t.check((select max((data ->> 'minutes')::int) from public.owner_log where kind = 'agent') = 1440, 'agent minutes are capped at one day');
select t.check((select min((data ->> 'minutes')::int) from public.owner_log where kind = 'agent') = 0, 'a non-number counts as 0 instead of failing');

rollback;
