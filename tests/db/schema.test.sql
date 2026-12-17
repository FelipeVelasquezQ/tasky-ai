-- The schema check the app uses to tell the team lead which migrations are missing: with every migration applied it
-- reports nothing missing, and the version the app expects (SCHEMA_NEEDED in src/index.html).
\ir helpers.sql
set local role authenticated; select set_config('request.jwt.claim.sub', :'LEA', true);
select t.check(public.tasky_schema() -> 'missing' = '[]'::jsonb, 'no migration is reported missing: ' || (public.tasky_schema() ->> 'missing'));
select t.check((public.tasky_schema() ->> 'version')::int = 33, 'tasky_schema reports version 33');
reset role; select set_config('request.jwt.claim.sub', '', true);
select t.check(t.refused($$select public.tasky_schema()$$), 'without a signed-in user the schema check is refused');
rollback;
