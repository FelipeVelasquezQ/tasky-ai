-- Shared by every *.test.sql. Each test runs inside one transaction that is rolled back, so tests do not see
-- each other's changes. `as_user(id)` acts as that signed-in person (role authenticated, auth.uid() = id), and
-- `as_admin()` goes back to the database owner, which is how the tests look behind row-level security.
\set ON_ERROR_STOP on
\set TEAM '11111111-1111-1111-1111-111111111111'
\set LEA '00000000-0000-0000-0000-00000000000a'
\set ANA '00000000-0000-0000-0000-00000000000b'
\set BO '00000000-0000-0000-0000-00000000000c'
\set VI '00000000-0000-0000-0000-00000000000d'
begin;
create schema t;
grant usage on schema t to authenticated;
create function t.check(ok boolean, what text) returns void language plpgsql as $$
begin
  if not coalesce(ok, false) then raise exception 'FAIL: %', what; end if;
end $$;
-- True when the statement is refused with "insufficient privilege" (42501), the code every rule here uses.
create function t.refused(stmt text) returns boolean language plpgsql as $$
begin
  execute stmt;
  return false;
exception when insufficient_privilege then return true;
end $$;
-- True when the statement fails with any error (for rules that answer "no such ..." instead of 42501).
create function t.fails(stmt text) returns boolean language plpgsql as $$
begin
  execute stmt;
  return false;
exception when others then return true;
end $$;
