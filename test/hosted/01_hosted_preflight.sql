SELECT set_config('app.hosted_env', 'supabase_test', false);
SELECT set_config('app.hosted_expected_db', 'postgres', false);
SELECT set_config('app.hosted_expected_project_ref', 'ruzkvvrjvjakueskscak', false);
SELECT set_config('app.hosted_expected_marker', 'TLF_TEST_2026_11_30_ZIAD_7F3A91', false);

BEGIN;
begin;

create or replace function public.hosted_test_assert()
returns void
language plpgsql
stable
security definer
set search_path = pg_catalog, public
as $$
declare
    v_env text := current_setting('app.hosted_env', true);
    v_db text := current_setting('app.hosted_expected_db', true);
    v_project text := current_setting('app.hosted_expected_project_ref', true);
    v_marker text := current_setting('app.hosted_expected_marker', true);
    v_marker_count integer;
    v_pg_major integer;
begin
    if v_env is distinct from 'supabase_test' then
        raise exception 'HOSTED_ASSERT_REFUSE: app.hosted_env must be supabase_test';
    end if;
    if v_db is null or btrim(v_db) = '' or current_database() is distinct from v_db then
        raise exception 'HOSTED_ASSERT_REFUSE: database mismatch (expected %, found %)', v_db, current_database();
    end if;
    if v_project is null or btrim(v_project) = '' then
        raise exception 'HOSTED_ASSERT_REFUSE: app.hosted_expected_project_ref is required';
    end if;
    if v_marker is null or btrim(v_marker) = '' then
        raise exception 'HOSTED_ASSERT_REFUSE: app.hosted_expected_marker is required';
    end if;

    v_pg_major := current_setting('server_version_num')::integer / 10000;
    if v_pg_major < 16 then
        raise exception 'HOSTED_ASSERT_REFUSE: PostgreSQL 16+ is required (found major %)', v_pg_major;
    end if;

    if not exists (select 1 from pg_roles where rolname = 'anon')
       or not exists (select 1 from pg_roles where rolname = 'authenticated')
       or not exists (select 1 from pg_roles where rolname = 'service_role') then
        raise exception 'HOSTED_ASSERT_REFUSE: Supabase roles are missing';
    end if;
    if to_regnamespace('auth') is null
       or to_regclass('auth.users') is null
       or to_regprocedure('auth.uid()') is null then
        raise exception 'HOSTED_ASSERT_REFUSE: Supabase auth schema is missing';
    end if;
    if to_regnamespace('extensions') is null
       or to_regprocedure('extensions.digest(text,text)') is null
       or not exists (
           select 1 from pg_extension e
           where e.extname = 'pgcrypto'
             and e.extnamespace = 'extensions'::regnamespace
       ) then
        raise exception 'HOSTED_ASSERT_REFUSE: pgcrypto in extensions schema is required';
    end if;

    if to_regclass('public._hosted_test_marker') is null then
        raise exception 'HOSTED_ASSERT_REFUSE: hosted marker table is missing';
    end if;

    select count(*) into v_marker_count
      from public._hosted_test_marker
     where project_ref = v_project
       and marker = v_marker;

    if v_marker_count <> 1 then
        raise exception 'HOSTED_ASSERT_REFUSE: hosted project marker does not match';
    end if;
end $$;

revoke all on function public.hosted_test_assert() from public, anon, authenticated, service_role;

select public.hosted_test_assert();

commit;