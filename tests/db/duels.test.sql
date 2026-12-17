-- Duels (0032): a scripted tap right after the star counts as early, a tap from a past round is ignored, the old
-- two-argument call still works, and the weekly prize is off unless the team lead turns it on.
\ir helpers.sql
create temp table duel (id uuid);
grant all on duel to authenticated;

select t.check(not coalesce((select duel_prize_on from public.team_settings where team_id = :'TEAM'), false), 'the weekly prize is off by default');

set local role authenticated; select set_config('request.jwt.claim.sub', :'ANA', true);
insert into duel select (public.duel_invite(:'TEAM', :'BO') ->> 'id')::uuid;
select set_config('request.jwt.claim.sub', :'BO', true);
select t.check(public.duel_answer(:'TEAM', (select id from duel), true) ->> 'status' = 'playing', 'Bo accepts the duel');
reset role;

-- Round 1: a tap 50 ms after the star is too fast for a person, so it counts as early and Bo gets the round.
update public.duels set go_at = now() - interval '50 milliseconds' where id = (select id from duel);
set local role authenticated; select set_config('request.jwt.claim.sub', :'ANA', true);
select t.check((select r ->> 'early' = 'true' and r ->> 'winner' = :'BO' from (select public.duel_tap(:'TEAM', (select id from duel), 1) -> 'rounds' -> -1 r) z),
  'a tap 50 ms after the star counts as early');
-- Round 2: a late tap from Bo that still names round 1 is ignored instead of counting as early in round 2.
select set_config('request.jwt.claim.sub', :'BO', true);
select t.check((select (x ->> 'round')::int = 2 and x ->> 'b_at' is null from (select public.duel_tap(:'TEAM', (select id from duel), 1) x) z),
  'a tap for a past round is ignored');
reset role;
-- Round 2: a human tap, 250 ms after the star, wins the round.
update public.duels set go_at = now() - interval '250 milliseconds' where id = (select id from duel);
set local role authenticated; select set_config('request.jwt.claim.sub', :'BO', true);
select t.check((select r ->> 'early' = 'false' and r ->> 'winner' = :'BO' from (select public.duel_tap(:'TEAM', (select id from duel), 2) -> 'rounds' -> -1 r) z),
  'a tap 250 ms after the star is a real tap');
reset role;
-- Round 3: an app from before 0032 (no round number) still plays.
update public.duels set go_at = now() - interval '300 milliseconds' where id = (select id from duel);
set local role authenticated; select set_config('request.jwt.claim.sub', :'ANA', true);
select t.check(public.duel_tap(:'TEAM', (select id from duel)) ? 'status', 'the old two-argument call still works');
-- Someone who is not playing cannot tap.
select set_config('request.jwt.claim.sub', :'LEA', true);
select t.check(t.fails($$select public.duel_tap('11111111-1111-1111-1111-111111111111', (select id from duel), 3)$$),
  'a person outside the duel cannot tap');
reset role;

-- Only the team lead turns the prize on.
set local role authenticated; select set_config('request.jwt.claim.sub', :'ANA', true);
select t.check(t.refused($$update public.team_settings set duel_prize_on = true where team_id = '11111111-1111-1111-1111-111111111111'$$)
  or not (select duel_prize_on from public.team_settings where team_id = '11111111-1111-1111-1111-111111111111'), 'a member cannot turn the prize on');
reset role;

rollback;
