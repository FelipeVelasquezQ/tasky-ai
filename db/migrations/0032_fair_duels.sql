-- 0032 · Fairer duels, and the weekly duel prize off by default. Safe to run on the real project: no data is deleted.
--
-- From the 2026-12 audit:
-- D1 · go_at (when the star appears) can be read before it happens, so a script could tap 1 ms later and always win.
--      A tap that reaches the server less than 100 ms after the star now counts as early (no person reacts that fast:
--      200 ms or more is normal, plus the network). This does not make cheating impossible: a reflex game is always
--      won by a program that waits a little longer. That is why:
-- D2 · The weekly prize (a spin of the bonus wheel, real money) is OFF for every team and for new teams. The team lead
--      can turn it back on in Settings, knowing that a script can win it.
-- D3 · duel_tap takes the round the player saw (p_round). A near-tie tap that arrives after the round changed is
--      ignored, instead of counting as early in the next round. Without p_round (an old cached app) it works as before.

-- D2: off for every existing team, and by default for new ones.
alter table public.team_settings alter column duel_prize_on set default false;
insert into public.team_settings (team_id, duel_prize_on) select t.id, false from public.teams t
  on conflict (team_id) do update set duel_prize_on = false;

-- D2: a team without a settings row gets no prize either (it was coalesce(..., true)). Otherwise the same as in 0029.
create or replace function public.duel_week_close(p_team uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_week date := (date_trunc('week', now()) - interval '7 days')::date; v_top uuid; v_n int; v_second int; v_project text;
begin
  if not private.is_writer(p_team) then raise exception 'not allowed' using errcode = '42501'; end if;
  if exists (select 1 from public.duel_awards a where a.team_id = p_team and a.week = v_week) then return jsonb_build_object('done', true); end if;
  select d.winner, count(*) into v_top, v_n from public.duels d where d.team_id = p_team and d.status = 'done' and d.winner is not null and d.day >= v_week and d.day < v_week + 7 group by d.winner order by count(*) desc limit 1;
  select count(*) into v_second from (select d.winner from public.duels d where d.team_id = p_team and d.status = 'done' and d.winner is not null and d.day >= v_week and d.day < v_week + 7 group by d.winner having count(*) = v_n) z;
  insert into public.duel_awards (team_id, week, user_id) values (p_team, v_week, case when v_second = 1 then v_top else null end);
  if v_top is null or v_second <> 1 or not coalesce((select s.duel_prize_on from public.team_settings s where s.team_id = p_team), false) then return jsonb_build_object('done', true, 'winner', null); end if;
  select p.id into v_project from public.projects p where p.team_id = p_team and not coalesce(p.archived, false) order by p.created_at limit 1;
  insert into public.bonus_spins (team_id, project_id, user_id, source, material, amount)
    select p_team, coalesce(v_project, ''), v_top, 'duel', m, v from (select case when r < 0.6 then 'iron' when r < 0.9 then 'crystal' else 'gold' end m, case when r < 0.6 then 1 when r < 0.9 then 2 else 5 end v from (select random() r) q) z;
  insert into public.notifications (team_id, user_id, kind, actor, actor_name, body) values (p_team, v_top, 'bonus', null, '', 'You won the duels of the week: open your gift and spin the wheel');
  return jsonb_build_object('done', true, 'winner', v_top);
end $$;
revoke all on function public.duel_week_close(uuid) from anon, public;
grant execute on function public.duel_week_close(uuid) to authenticated;

-- D1 and D3: the tap. It replaces the two-argument version (with both in place, PostgREST could not pick one).
drop function if exists public.duel_tap(uuid, uuid);
create or replace function public.duel_tap(p_team uuid, p_id uuid, p_round integer default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_me uuid := (select auth.uid()); v public.duels; v_win uuid; v_early boolean;
begin
  select * into v from public.duels d where d.team_id = p_team and d.id = p_id for update;
  if v.id is null or (v_me is distinct from v.a and v_me is distinct from v.b) then raise exception 'no such duel' using errcode = 'P0002'; end if;
  if v.status <> 'playing' or v.go_at is null then return to_jsonb(v); end if;
  if p_round is not null and p_round <> v.round then return to_jsonb(v) || jsonb_build_object('now', now()); end if; -- D3: stale round
  if (v_me = v.a and v.a_at is not null) or (v_me = v.b and v.b_at is not null) then return to_jsonb(v); end if;
  v_early := now() < v.go_at + interval '100 milliseconds'; -- D1: faster than a person = early
  v_win := case when v_early then (case when v_me = v.a then v.b else v.a end) else v_me end;
  if v_me = v.a then update public.duels d set a_at = now() where d.id = v.id; else update public.duels d set b_at = now() where d.id = v.id; end if;
  update public.duels d set
    a_score = d.a_score + case when v_win = d.a then 1 else 0 end,
    b_score = d.b_score + case when v_win = d.b then 1 else 0 end,
    rounds = d.rounds || jsonb_build_array(jsonb_build_object('round', d.round, 'winner', v_win, 'early', v_early, 'by', v_me))
    where d.id = v.id returning * into v;
  if v.a_score >= 2 or v.b_score >= 2 or v.round >= 3 then
    update public.duels d set status = 'done', go_at = null, winner = case when d.a_score > d.b_score then d.a when d.b_score > d.a_score then d.b else null end where d.id = v.id returning * into v;
  else
    perform private.duel_next_round(v.id, interval '1.5 seconds');
    select * into v from public.duels d where d.id = p_id;
  end if;
  return to_jsonb(v) || jsonb_build_object('now', now());
end $$;
revoke all on function public.duel_tap(uuid, uuid, integer) from anon, public;
grant execute on function public.duel_tap(uuid, uuid, integer) to authenticated;
