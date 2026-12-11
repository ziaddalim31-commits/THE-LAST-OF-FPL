SELECT set_config('app.hosted_env', 'supabase_test', false);
SELECT set_config('app.hosted_expected_db', 'postgres', false);
SELECT set_config('app.hosted_expected_project_ref', 'ruzkvvrjvjakueskscak', false);
SELECT set_config('app.hosted_expected_marker', 'TLF_TEST_2026_11_30_ZIAD_7F3A91', false);
begin;

do $$
declare
    v_env text := current_setting('app.hosted_env', true);
    v_db text := current_setting('app.hosted_expected_db', true);
    v_project text := current_setting('app.hosted_expected_project_ref', true);
    v_marker text := current_setting('app.hosted_expected_marker', true);
begin
    if v_env is distinct from 'supabase_test' then
        raise exception 'HOSTED_MARKER_REFUSE: app.hosted_env must be supabase_test';
    end if;
    if v_db is null or btrim(v_db) = '' then
        raise exception 'HOSTED_MARKER_REFUSE: app.hosted_expected_db is required';
    end if;
    if current_database() is distinct from v_db then
        raise exception 'HOSTED_MARKER_REFUSE: database mismatch (expected %, found %)', v_db, current_database();
    end if;
    if v_project is null or btrim(v_project) = '' then
        raise exception 'HOSTED_MARKER_REFUSE: app.hosted_expected_project_ref is required';
    end if;
    if v_marker is null or btrim(v_marker) = '' then
        raise exception 'HOSTED_MARKER_REFUSE: app.hosted_expected_marker is required';
    end if;
    if not exists (select 1 from pg_roles where rolname = 'anon')
       or not exists (select 1 from pg_roles where rolname = 'authenticated')
       or not exists (select 1 from pg_roles where rolname = 'service_role') then
        raise exception 'HOSTED_MARKER_REFUSE: Supabase roles are missing';
    end if;
    if to_regnamespace('auth') is null or to_regclass('auth.users') is null then
        raise exception 'HOSTED_MARKER_REFUSE: Supabase auth schema is missing';
    end if;
    if to_regnamespace('extensions') is null
       or not exists (
           select 1 from pg_extension e
           where e.extname = 'pgcrypto'
             and e.extnamespace = 'extensions'::regnamespace
       ) then
        raise exception 'HOSTED_MARKER_REFUSE: pgcrypto in extensions schema is required';
    end if;
end $$;

create table if not exists public._hosted_test_marker (
    project_ref text primary key,
    marker text not null,
    created_at timestamptz not null default now()
);

alter table public._hosted_test_marker enable row level security;
revoke all on table public._hosted_test_marker from public, anon, authenticated, service_role;

insert into public._hosted_test_marker(project_ref, marker)
values (
    current_setting('app.hosted_expected_project_ref'),
    current_setting('app.hosted_expected_marker')
)
on conflict (project_ref) do update
set marker = excluded.marker,
    created_at = now();

commit;