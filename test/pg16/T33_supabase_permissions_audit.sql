-- =============================================================================
-- T33: Supabase permissions audit for local TEST only
-- File: test/pg16/T33_supabase_permissions_audit.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test on 127.0.0.1:5434.
-- This file performs:
--   * Catalog audit: tables/sequences/functions, RLS status, policies, grants.
--   * Safe behavior checks in rolled-back transactions where possible.
-- It does NOT create roles/users, does NOT alter policies/grants/schema,
-- and does NOT assume SET ROLE alone emulates Supabase JWT.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5434 then
        raise exception 'T33_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

\echo 'T33 SECTION 1: CATALOG AUDIT (read-only)'
\echo 'T33 1.1 Tables and RLS status'
select c.relname as table_name,
       c.relrowsecurity as rls_enabled,
       c.relforcerowsecurity as rls_forced
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
 where n.nspname = 'public'
   and c.relkind = 'r'
 order by c.relname;

\echo 'T33 1.2 Policies by table and role'
select tablename, policyname, cmd, roles, qual, with_check
  from pg_policies
 where schemaname = 'public'
 order by tablename, policyname;

\echo 'T33 1.3 Grants for anon and authenticated'
select table_schema, table_name, grantee, privilege_type
  from information_schema.role_table_grants
 where table_schema = 'public'
   and grantee in ('anon','authenticated')
 order by table_name, grantee, privilege_type;

\echo 'T33 1.4 Function execute grants for anon and authenticated'
select p.proname as function_name,
       pg_get_function_identity_arguments(p.oid) as args,
       has_function_privilege('anon', p.oid, 'EXECUTE') as anon_execute,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_execute
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
 order by p.proname;

\echo 'T33 1.5 is_site_admin definition and grants'
select p.proname,
       pg_get_functiondef(p.oid) as definition,
       has_function_privilege('anon', p.oid, 'EXECUTE') as anon_execute,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_execute
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.proname = 'is_site_admin';

\echo 'T33 SECTION 2: BEHAVIOR CHECKS (rolled back)'
\echo 'T33 2.1 Authenticated/anon cannot execute is_site_admin unless explicitly granted'
do $$
declare
    v_exists boolean;
    v_auth boolean;
    v_anon boolean;
begin
    select exists (
        select 1
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public' and p.proname = 'is_site_admin'
    ) into v_exists;

    if not v_exists then
        raise notice 'T33 SKIP: public.is_site_admin() absent; grants/behavior check skipped.';
    else
        v_auth := has_function_privilege('authenticated', 'public.is_site_admin()', 'EXECUTE');
        v_anon := has_function_privilege('anon', 'public.is_site_admin()', 'EXECUTE');
        if v_auth or v_anon then
            raise notice 'T33 WARN: is_site_admin EXECUTE granted to anon/authenticated (auth=%, anon=%)', v_auth, v_anon;
        else
            raise notice 'T33 VERIFY: is_site_admin EXECUTE denied to anon/authenticated.';
        end if;
    end if;
end $$;

\echo 'T33 2.2 Admin RPCs are not executable by anon/authenticated'
do $$
declare
    v_bad text[] := '{}';
    v_fn text;
    v_rec record;
    v_count integer;
begin
    foreach v_fn in array array['apply_gameweek','create_gameweek_preview_token','confirm_gameweek_results','save_gameweek_fixtures'] loop
        select count(*) into v_count
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public' and p.proname = v_fn;

        if v_count = 0 then
            raise notice 'T33 SKIP: public.%() absent; grants check skipped.', v_fn;
            continue;
        end if;

        for v_rec in
            select p.oid,
                   pg_get_function_identity_arguments(p.oid) as args
              from pg_proc p
              join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'public' and p.proname = v_fn
             order by p.oid
        loop
            if has_function_privilege('anon', v_rec.oid, 'EXECUTE')
               or has_function_privilege('authenticated', v_rec.oid, 'EXECUTE') then
                v_bad := array_append(v_bad, format('%s(%s)', v_fn, v_rec.args));
            end if;
        end loop;
    end loop;
    if array_length(v_bad,1) > 0 then
        raise exception 'T33_FAIL_ADMIN_RPC_EXECUTABLE: %', array_to_string(v_bad, ',');
    end if;
    raise notice 'T33 VERIFY: all present Admin RPC overloads deny EXECUTE to anon/authenticated.';
end $$;

\echo 'T33 2.3 Normal user cannot write core tables by grants'
do $$
declare
    v_bad text[] := '{}';
    v_tbl text;
    v_priv text;
begin
    foreach v_tbl in array array['players','gameweeks','matches','gameweek_byes','player_gameweek_history'] loop
        foreach v_priv in array array['INSERT','UPDATE','DELETE'] loop
            if has_table_privilege('authenticated', format('public.%I', v_tbl), v_priv) then
                v_bad := array_append(v_bad, format('authenticated:%s:%s', v_tbl, v_priv));
            end if;
            if has_table_privilege('anon', format('public.%I', v_tbl), v_priv) then
                v_bad := array_append(v_bad, format('anon:%s:%s', v_tbl, v_priv));
            end if;
        end loop;
    end loop;
    if array_length(v_bad,1) > 0 then
        raise exception 'T33_FAIL_CORE_TABLE_WRITES: %', array_to_string(v_bad, ',');
    end if;
    raise notice 'T33 VERIFY: anon/authenticated cannot INSERT/UPDATE/DELETE core tables by grants.';
end $$;

\echo 'T33 2.4 RLS-enabled tables must not grant writes to anon/authenticated'
do $$
declare
    v_bad text[] := '{}';
    v_row record;
begin
    for v_row in
        select c.relname
          from pg_class c
          join pg_namespace n on n.oid=c.relnamespace
         where n.nspname='public' and c.relkind='r' and c.relrowsecurity
    loop
        if has_table_privilege('anon', format('public.%I', v_row.relname), 'INSERT')
           or has_table_privilege('anon', format('public.%I', v_row.relname), 'UPDATE')
           or has_table_privilege('anon', format('public.%I', v_row.relname), 'DELETE')
           or has_table_privilege('authenticated', format('public.%I', v_row.relname), 'INSERT')
           or has_table_privilege('authenticated', format('public.%I', v_row.relname), 'UPDATE')
           or has_table_privilege('authenticated', format('public.%I', v_row.relname), 'DELETE') then
            v_bad := array_append(v_bad, v_row.relname);
        end if;
    end loop;
    if array_length(v_bad,1) > 0 then
        raise exception 'T33_FAIL_RLS_TABLE_WRITES: %', array_to_string(v_bad, ',');
    end if;
    raise notice 'T33 VERIFY: RLS-enabled public tables deny writes to anon/authenticated.';
end $$;

\echo 'T33 2.5 SET ROLE behavior is informational only and does not emulate Supabase JWT'
do $$
begin
    raise notice 'T33 INFO: SET ROLE tests are not used as JWT-equivalent proof. Catalog + grant checks are authoritative here.';
end $$;

rollback;
\echo 'T33 PASS: catalog audit and safe behavior checks completed; is_site_admin checks skipped if absent; transaction rolled back.'