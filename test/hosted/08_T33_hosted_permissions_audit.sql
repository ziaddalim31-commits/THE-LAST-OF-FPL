\set ON_ERROR_STOP on

select public.hosted_test_assert();

begin;

do $$
declare
    v_admin uuid := current_setting('app.hosted_admin_user_id', true)::uuid;
    v_nonadmin uuid := current_setting('app.hosted_nonadmin_user_id', true)::uuid;
    v_owner text;
    v_secdef boolean;
    v_config text;
    v_returns text;
    v_rls boolean;
    v_policy_count integer;
    v_bad text[] := '{}';
    v_sig text;
    v_result boolean;
begin
    if v_admin is null or v_nonadmin is null then
        raise exception 'T33_CONFIG_REQUIRED: app.hosted_admin_user_id and app.hosted_nonadmin_user_id are required';
    end if;
    if v_admin = v_nonadmin then
        raise exception 'T33_CONFIG_INVALID: admin and non-admin UUIDs must differ';
    end if;
    if not exists (select 1 from auth.users where id = v_admin) then
        raise exception 'T33_CONFIG_INVALID: admin UUID is not in auth.users';
    end if;
    if not exists (select 1 from auth.users where id = v_nonadmin) then
        raise exception 'T33_CONFIG_INVALID: non-admin UUID is not in auth.users';
    end if;
    if not exists (select 1 from public.test_site_admins where user_id = v_admin) then
        raise exception 'T33_CONFIG_INVALID: admin UUID is not in test_site_admins';
    end if;
    if exists (select 1 from public.test_site_admins where user_id = v_nonadmin) then
        raise exception 'T33_CONFIG_INVALID: non-admin UUID must not be in test_site_admins';
    end if;

    select r.rolname, p.prosecdef, p.proconfig::text, p.prorettype::regtype::text
      into v_owner, v_secdef, v_config, v_returns
      from pg_proc p
      join pg_roles r on r.oid = p.proowner
     where p.oid = 'public.is_site_admin()'::regprocedure;

    if v_owner is distinct from 'postgres' then
        v_bad := array_append(v_bad, 'is_site_admin_owner');
    end if;
    if v_secdef is not true then
        v_bad := array_append(v_bad, 'is_site_admin_security_definer');
    end if;
    if v_config is null or position('search_path=pg_catalog, public' in v_config) = 0 then
        v_bad := array_append(v_bad, 'is_site_admin_search_path');
    end if;
    if v_returns is distinct from 'boolean' then
        v_bad := array_append(v_bad, 'is_site_admin_return_type');
    end if;
    if not has_function_privilege('authenticated', 'public.is_site_admin()', 'EXECUTE') then
        v_bad := array_append(v_bad, 'authenticated_execute');
    end if;
    if has_function_privilege('anon', 'public.is_site_admin()', 'EXECUTE') then
        v_bad := array_append(v_bad, 'anon_execute');
    end if;
    if exists (
        select 1 from pg_proc p
        cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
         where p.oid = 'public.is_site_admin()'::regprocedure and x.grantee = 0 and x.privilege_type = 'EXECUTE'
    ) then
        v_bad := array_append(v_bad, 'public_execute');
    end if;
    if has_function_privilege('service_role', 'public.is_site_admin()', 'EXECUTE') then
        v_bad := array_append(v_bad, 'service_role_execute');
    end if;
    if has_function_privilege('anon', 'public.hosted_test_assert()', 'EXECUTE')
       or has_function_privilege('authenticated', 'public.hosted_test_assert()', 'EXECUTE') then
        v_bad := array_append(v_bad, 'hosted_assert_execute');
    end if;

    select relrowsecurity into v_rls
      from pg_class
     where oid = 'public.test_site_admins'::regclass;
    if v_rls is not true then
        v_bad := array_append(v_bad, 'test_site_admins_rls');
    end if;

    select count(*) into v_policy_count
      from pg_policies
     where schemaname = 'public'
       and tablename = 'test_site_admins';
    if v_policy_count <> 0 then
        v_bad := array_append(v_bad, 'test_site_admins_policies');
    end if;

    foreach v_sig in array array[
        'public.players'::regclass::text,
        'public.gameweeks'::regclass::text,
        'public.matches'::regclass::text,
        'public.gameweek_byes'::regclass::text,
        'public.player_gameweek_history'::regclass::text
    ] loop
        if has_table_privilege('anon', v_sig, 'INSERT')
           or has_table_privilege('anon', v_sig, 'UPDATE')
           or has_table_privilege('anon', v_sig, 'DELETE')
           or has_table_privilege('authenticated', v_sig, 'INSERT')
           or has_table_privilege('authenticated', v_sig, 'UPDATE')
           or has_table_privilege('authenticated', v_sig, 'DELETE') then
            v_bad := array_append(v_bad, 'write_grant:' || v_sig);
        end if;
        if exists (
            select 1 from aclexplode(coalesce((select relacl from pg_class where oid = v_sig::regclass), acldefault('r', (select relowner from pg_class where oid = v_sig::regclass)))) x
             where x.grantee = 0 and x.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
        ) then
            v_bad := array_append(v_bad, 'public_write_acl:' || v_sig);
        end if;
    end loop;

    if has_table_privilege('anon', 'public.test_site_admins', 'SELECT')
       or has_table_privilege('authenticated', 'public.test_site_admins', 'SELECT') then
        v_bad := array_append(v_bad, 'test_site_admins_direct_select');
    end if;
    if exists (
        select 1 from aclexplode(coalesce((select relacl from pg_class where oid = 'public.test_site_admins'::regclass), acldefault('r', (select relowner from pg_class where oid = 'public.test_site_admins'::regclass)))) x
         where x.grantee = 0 and x.privilege_type = 'SELECT'
    ) then
        v_bad := array_append(v_bad, 'test_site_admins_public_select');
    end if;

    -- player_gameweek_history: service_role SELECT allowed; anon/authenticated/public denied.
    if not has_table_privilege('service_role', 'public.player_gameweek_history', 'SELECT') then
        v_bad := array_append(v_bad, 'service_role_history_select_missing');
    end if;
    if has_table_privilege('anon', 'public.player_gameweek_history', 'SELECT')
       or has_table_privilege('authenticated', 'public.player_gameweek_history', 'SELECT') then
        v_bad := array_append(v_bad, 'anon_or_authenticated_history_select');
    end if;
    if exists (
        select 1 from aclexplode(coalesce((select relacl from pg_class where oid = 'public.player_gameweek_history'::regclass), acldefault('r', (select relowner from pg_class where oid = 'public.player_gameweek_history'::regclass)))) x
         where x.grantee = 0 and x.privilege_type = 'SELECT'
    ) then
        v_bad := array_append(v_bad, 'public_history_select_acl');
    end if;

    if not has_function_privilege('service_role', 'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)', 'EXECUTE')
       or not has_function_privilege('service_role', 'public.create_gameweek_preview_token(jsonb)', 'EXECUTE')
       or not has_function_privilege('service_role', 'public.assert_gameweek_hold_passed(bigint)', 'EXECUTE') then
        v_bad := array_append(v_bad, 'service_role_required_rpc');
    end if;

    foreach v_sig in array array[
        'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)',
        'public.create_gameweek_preview_token(jsonb)',
        'public.assert_gameweek_hold_passed(bigint)'
    ] loop
        if has_function_privilege('anon', v_sig, 'EXECUTE')
           or has_function_privilege('authenticated', v_sig, 'EXECUTE') then
            v_bad := array_append(v_bad, 'required_rpc_role_execute:' || v_sig);
        end if;
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
             where p.oid = v_sig::regprocedure and x.grantee = 0 and x.privilege_type = 'EXECUTE'
        ) then
            v_bad := array_append(v_bad, 'required_rpc_public_execute:' || v_sig);
        end if;
    end loop;

    for v_sig in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('confirm_gameweek_results','save_gameweek_fixtures')
           and p.prokind = 'f'
    loop
        if has_function_privilege('anon', v_sig, 'EXECUTE')
           or has_function_privilege('authenticated', v_sig, 'EXECUTE')
           or has_function_privilege('service_role', v_sig, 'EXECUTE') then
            v_bad := array_append(v_bad, 'legacy_rpc_execute:' || v_sig);
        end if;
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
             where p.oid = v_sig::regprocedure and x.grantee = 0 and x.privilege_type = 'EXECUTE'
        ) then
            v_bad := array_append(v_bad, 'legacy_rpc_public_execute:' || v_sig);
        end if;
    end loop;

    if array_length(v_bad, 1) > 0 then
        raise exception 'T33_FAIL: %', array_to_string(v_bad, ',');
    end if;

    perform set_config('request.jwt.claims', json_build_object('sub', v_admin)::text, true);
    execute 'set local role authenticated';
    v_result := public.is_site_admin();
    execute 'reset role';
    if v_result is not true then
        raise exception 'T33_FAIL: admin is_site_admin() did not return true';
    end if;

    perform set_config('request.jwt.claims', json_build_object('sub', v_nonadmin)::text, true);
    execute 'set local role authenticated';
    v_result := public.is_site_admin();
    execute 'reset role';
    if v_result is not false then
        raise exception 'T33_FAIL: non-admin is_site_admin() did not return false';
    end if;

    execute 'set local role anon';
    begin
        perform public.is_site_admin();
        raise exception 'T33_FAIL: anon was able to execute is_site_admin()';
    exception
        when insufficient_privilege then
            null;
    end;
    execute 'reset role';

    -- player_gameweek_history must be readable by service_role only.
    execute 'set local role service_role';
    execute 'select 1 from public.player_gameweek_history limit 1';
    execute 'reset role';

    execute 'set local role anon';
    begin
        execute 'select 1 from public.player_gameweek_history limit 1';
        raise exception 'T33_FAIL: anon was able to read player_gameweek_history';
    exception
        when insufficient_privilege then
            null;
    end;
    execute 'reset role';

    execute 'set local role authenticated';
    begin
        execute 'select 1 from public.player_gameweek_history limit 1';
        raise exception 'T33_FAIL: authenticated was able to read player_gameweek_history';
    exception
        when insufficient_privilege then
            null;
    end;
    execute 'reset role';

    raise notice 'T33 PASS: hosted permissions and is_site_admin behavior verified';
end $$;

rollback;