-- T18: ACL lockdown, legacy RPC denial, service RPC success and atomic rollback.
-- Run ONLY against disposable local fpl_test, in this exact order:
--   1) 00_setup.sql
--   2) 01_apply_v4_1_1.sql            (defines apply_gameweek + test_apply_gameweek)
--   3) player_gameweek_history.migration.v4.1.2-acl.draft.sql   (ACL lockdown)
--   4) T18_acl_lockdown.sql           (this file)
-- Step 3 is a MIGRATION: do NOT run it without explicit user approval.
--
-- app.acl_expected_env (required by v4.1.2 Section 0) is SESSION-scoped. It must
-- be set in the SAME PostgreSQL session/connection that runs v4.1.2, e.g. make
-- the first statement of that run:
--     SET app.acl_expected_env = 'local_test';
-- If files are executed over separate connections (one psql call per file), the
-- SET must be inside the v4.1.2 invocation itself; it does NOT carry across
-- connections. T18 does not read this GUC (it has its own target guard).
--
-- ROLLBACK scope: temp roles, grants, and DML are transactional and fully undone
-- by ROLLBACK (CREATE ROLE is transactional). EXCEPTION: sequence values already
-- consumed via nextval are NOT reclaimed by ROLLBACK (PostgreSQL sequences are
-- non-transactional); this test does not rely on reclaiming them.
--
-- Requires PostgreSQL 16+ : the role-membership options
--   GRANT ... WITH INHERIT TRUE/FALSE, SET TRUE/FALSE
-- and pg_has_role(..., 'USAGE'/'SET') were introduced in PG 16. The local test
-- instance (PostgreSQL 17.12) satisfies this.
\set ON_ERROR_STOP on
begin;
do $$
declare v_rel regclass; v_role text; v_priv text; v_sig regprocedure; v_seq record;
begin
    if current_database() IS DISTINCT FROM 'fpl_test' or inet_server_addr() IS DISTINCT FROM inet '127.0.0.1' or inet_server_port() IS DISTINCT FROM 5433 then raise exception 'T18_REFUSING_UNEXPECTED_DATABASE_TARGET'; end if;
    foreach v_rel in array array['public.players'::regclass,'public.gameweeks'::regclass,'public.matches'::regclass,'public.gameweek_byes'::regclass,'public.player_gameweek_history'::regclass] loop
        if exists(select 1 from aclexplode(coalesce((select relacl from pg_class where oid=v_rel),acldefault('r',(select relowner from pg_class where oid=v_rel)))) a where a.grantee=0 and a.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')) then raise exception 'T18_FAIL_PUBLIC_TABLE_ACL: %',v_rel; end if;
        if exists(select 1 from pg_attribute c where c.attrelid=v_rel and c.attnum>0 and not c.attisdropped and c.attacl is not null and (select count(*) from aclexplode(c.attacl) a where a.grantee=0 and a.privilege_type in ('INSERT','UPDATE','REFERENCES'))>0) then raise exception 'T18_FAIL_PUBLIC_COLUMN_ACL: %',v_rel; end if;
        foreach v_role in array array['anon','authenticated','service_role'] loop
            foreach v_priv in array array['INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER'] loop if has_table_privilege(v_role,v_rel,v_priv) then raise exception 'T18_FAIL_TABLE_PRIVILEGE: % % %',v_role,v_rel,v_priv; end if; end loop;
            if exists(select 1 from pg_attribute c cross join unnest(array['INSERT','UPDATE','REFERENCES']) p(priv) where c.attrelid=v_rel and c.attnum>0 and not c.attisdropped and has_column_privilege(v_role,v_rel,c.attname,p.priv)) then raise exception 'T18_FAIL_COLUMN_PRIVILEGE: % %',v_role,v_rel; end if;
        end loop;
        if exists(select 1 from aclexplode(coalesce((select relacl from pg_class where oid=v_rel),acldefault('r',(select relowner from pg_class where oid=v_rel)))) a cross join (select oid from pg_roles where rolname in ('anon','authenticated','service_role')) t where a.grantee<>0 and a.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER') and (pg_has_role(t.oid,a.grantee,'USAGE') or pg_has_role(t.oid,a.grantee,'SET'))) then raise exception 'T18_FAIL_INHERITED_OR_SET_TABLE_PRIVILEGE: %',v_rel; end if;
        if exists(select 1 from pg_attribute c where c.attrelid=v_rel and c.attnum>0 and not c.attisdropped and c.attacl is not null and (select count(*) from aclexplode(c.attacl) a join (select oid from pg_roles where rolname in ('anon','authenticated','service_role')) t on true where a.privilege_type in ('INSERT','UPDATE','REFERENCES') and a.grantee<>0 and (pg_has_role(t.oid,a.grantee,'USAGE') or pg_has_role(t.oid,a.grantee,'SET')))>0) then raise exception 'T18_FAIL_INHERITED_OR_SET_COLUMN_PRIVILEGE: %',v_rel; end if;
    end loop;
    for v_seq in select distinct s.oid,s.relname,n.nspname,s.relowner from pg_class s join pg_namespace n on n.oid=s.relnamespace join pg_depend d on d.objid=s.oid and d.classid='pg_class'::regclass and d.refclassid='pg_class'::regclass where s.relkind='S' and d.refobjid in ('public.players'::regclass,'public.gameweeks'::regclass,'public.matches'::regclass,'public.gameweek_byes'::regclass,'public.player_gameweek_history'::regclass) loop
        if exists(select 1 from aclexplode(coalesce((select relacl from pg_class where oid=v_seq.oid),acldefault('S',v_seq.relowner))) a where a.grantee=0 and a.privilege_type in ('USAGE','SELECT','UPDATE')) then raise exception 'T18_FAIL_PUBLIC_SEQUENCE_ACL: %.%',v_seq.nspname,v_seq.relname; end if;
        foreach v_role in array array['anon','authenticated','service_role'] loop if has_sequence_privilege(v_role,v_seq.oid,'USAGE') or has_sequence_privilege(v_role,v_seq.oid,'SELECT') or has_sequence_privilege(v_role,v_seq.oid,'UPDATE') then raise exception 'T18_FAIL_SEQUENCE_PRIVILEGE: % %.%',v_role,v_seq.nspname,v_seq.relname; end if; end loop;
        if exists(select 1 from aclexplode(coalesce((select relacl from pg_class where oid=v_seq.oid),acldefault('S',v_seq.relowner))) a cross join (select oid from pg_roles where rolname in ('anon','authenticated','service_role')) t where a.grantee<>0 and a.privilege_type in ('USAGE','SELECT','UPDATE') and (pg_has_role(t.oid,a.grantee,'USAGE') or pg_has_role(t.oid,a.grantee,'SET'))) then raise exception 'T18_FAIL_INHERITED_OR_SET_SEQUENCE_PRIVILEGE: %.%',v_seq.nspname,v_seq.relname; end if;
    end loop;
    for v_sig in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results') and p.prokind='f' loop
        if exists(select 1 from pg_proc p cross join lateral aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a where p.oid=v_sig and a.grantee=0 and a.privilege_type='EXECUTE') then raise exception 'T18_FAIL_PUBLIC_LEGACY_EXECUTE: %',v_sig; end if;
        foreach v_role in array array['anon','authenticated','service_role'] loop if has_function_privilege(v_role,v_sig,'EXECUTE') then raise exception 'T18_FAIL_LEGACY_EXECUTE: % %',v_role,v_sig; end if; end loop;
        if exists(select 1 from pg_proc p cross join lateral aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a cross join (select oid from pg_roles where rolname in ('anon','authenticated','service_role')) t where p.oid=v_sig and a.privilege_type='EXECUTE' and a.grantee<>0 and (pg_has_role(t.oid,a.grantee,'USAGE') or pg_has_role(t.oid,a.grantee,'SET'))) then raise exception 'T18_FAIL_INHERITED_OR_SET_LEGACY_EXECUTE: %',v_sig; end if;
    end loop;
    if not has_function_privilege('service_role','public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)','EXECUTE') or not has_function_privilege('service_role','public.create_gameweek_preview_token(jsonb)','EXECUTE') then raise exception 'T18_FAIL_REQUIRED_SERVICE_RPC_EXECUTE'; end if;
    -- test_apply_gameweek is an SQL invoker wrapper; service_role reaches it via
    -- PUBLIC EXECUTE (default). This dependency is asserted explicitly so the test
    -- fails loudly if that PUBLIC grant is ever removed.
    if not has_function_privilege('service_role','public.test_apply_gameweek(integer,jsonb,jsonb,bigint,boolean,boolean,boolean,text)','EXECUTE') then raise exception 'T18_FAIL_TEST_WRAPPER_EXECUTE'; end if;
end $$;

-- Only insufficient_privilege (SQLSTATE 42501) counts as a direct-write denial.
set local role anon;
do $$ begin begin update public.players set name=name where false; raise exception 'T18_FAIL_ANON_UPDATE_ALLOWED'; exception when insufficient_privilege then null; end; begin delete from public.matches where false; raise exception 'T18_FAIL_ANON_DELETE_ALLOWED'; exception when insufficient_privilege then null; end; begin insert into public.players(name) values ('T18'); raise exception 'T18_FAIL_ANON_INSERT_ALLOWED'; exception when insufficient_privilege then null; end; end $$;
set local role authenticated;
do $$ begin begin update public.players set name=name where false; raise exception 'T18_FAIL_AUTH_UPDATE_ALLOWED'; exception when insufficient_privilege then null; end; begin delete from public.matches where false; raise exception 'T18_FAIL_AUTH_DELETE_ALLOWED'; exception when insufficient_privilege then null; end; begin insert into public.players(name) values ('T18'); raise exception 'T18_FAIL_AUTH_INSERT_ALLOWED'; exception when insufficient_privilege then null; end; end $$;
set local role service_role;
do $$ begin begin update public.players set name=name where false; raise exception 'T18_FAIL_SERVICE_UPDATE_ALLOWED'; exception when insufficient_privilege then null; end; begin delete from public.matches where false; raise exception 'T18_FAIL_SERVICE_DELETE_ALLOWED'; exception when insufficient_privilege then null; end; begin insert into public.players(name) values ('T18'); raise exception 'T18_FAIL_SERVICE_INSERT_ALLOWED'; exception when insufficient_privilege then null; end; end $$;
reset role;

-- INHERIT / SET detection via has_table_privilege / has_sequence_privilege /
-- has_function_privilege (not only pg_has_role). Groups + grants are created here
-- and fully cleaned up below; all transactional. Signature-safe: players_id_seq
-- and the legacy overload are resolved dynamically and skipped when absent.
do $$
declare
    v_players_seq regclass := to_regclass('public.players_id_seq');
    v_legacy regprocedure := to_regprocedure('public.save_gameweek_fixtures(bigint,jsonb,bigint)');
begin
    execute 'create role t18_inherit_group'; execute 'create role t18_set_group';

    execute 'grant update(name) on public.players to t18_inherit_group';
    if v_players_seq is not null then execute format('grant usage on sequence %s to t18_inherit_group', v_players_seq); end if;
    if v_legacy is not null then execute format('grant execute on function %s to t18_inherit_group', v_legacy); end if;
    execute 'grant t18_inherit_group to anon with inherit true, set true';

    execute 'grant update(name) on public.players to t18_set_group';
    if v_players_seq is not null then execute format('grant usage on sequence %s to t18_set_group', v_players_seq); end if;
    if v_legacy is not null then execute format('grant execute on function %s to t18_set_group', v_legacy); end if;
    execute 'grant t18_set_group to authenticated with inherit false, set true';

    -- membership flags
    if not pg_has_role('anon','t18_inherit_group','USAGE') or not pg_has_role('anon','t18_inherit_group','SET') then raise exception 'T18_FAIL_INHERIT_TRUE_MEMBERSHIP'; end if;
    if pg_has_role('authenticated','t18_set_group','USAGE') or not pg_has_role('authenticated','t18_set_group','SET') then raise exception 'T18_FAIL_INHERIT_FALSE_SET_TRUE_MEMBERSHIP'; end if;

    -- INHERIT detection: anon inherits t18_inherit_group (inherit true) => visible.
    if not has_column_privilege('anon','public.players','name','UPDATE') then raise exception 'T18_FAIL_INHERIT_TABLE_DETECTION'; end if;
    if v_players_seq is not null and not has_sequence_privilege('anon', v_players_seq, 'USAGE') then raise exception 'T18_FAIL_INHERIT_SEQUENCE_DETECTION'; end if;
    if v_legacy is not null and not has_function_privilege('anon', v_legacy, 'EXECUTE') then raise exception 'T18_FAIL_INHERIT_FUNCTION_DETECTION'; end if;

    -- SET-only group: inherit false => NOT visible directly.
    if has_table_privilege('authenticated','public.players','UPDATE') then raise exception 'T18_FAIL_SET_GROUP_INHERIT_FALSE'; end if;
end $$;

-- SET ROLE elevation: authenticated can SET ROLE t18_set_group => visible.
-- Resolve names as authenticated (has USAGE on public); t18_set_group lacks it.
select set_config('app.t18_players', to_regclass('public.players')::oid::text, true);
select set_config('app.t18_players_seq', to_regclass('public.players_id_seq')::oid::text, true);
select set_config('app.t18_legacy', to_regprocedure('public.save_gameweek_fixtures(bigint,jsonb,bigint)')::oid::text, true);
set local role authenticated;
set local role t18_set_group;
do $$
declare
    v_players oid := nullif(current_setting('app.t18_players', true), '')::oid;
    v_players_seq oid := nullif(current_setting('app.t18_players_seq', true), '')::oid;
    v_legacy oid := nullif(current_setting('app.t18_legacy', true), '')::oid;
begin
    if not has_column_privilege(current_user, v_players, 'name', 'UPDATE') then raise exception 'T18_FAIL_SET_TABLE_DETECTION'; end if;
    if v_players_seq is not null and not has_sequence_privilege(current_user, v_players_seq, 'USAGE') then raise exception 'T18_FAIL_SET_SEQUENCE_DETECTION'; end if;
    if v_legacy is not null and not has_function_privilege(current_user, v_legacy, 'EXECUTE') then raise exception 'T18_FAIL_SET_FUNCTION_DETECTION'; end if;
end $$;
reset role;

-- Clean every temporary grant and drop the groups (transactional).
do $$
declare
    v_players_seq regclass := to_regclass('public.players_id_seq');
    v_legacy regprocedure := to_regprocedure('public.save_gameweek_fixtures(bigint,jsonb,bigint)');
begin
    execute 'revoke t18_inherit_group from anon'; execute 'revoke t18_set_group from authenticated';
    execute 'revoke all on public.players from t18_inherit_group,t18_set_group';
    if v_players_seq is not null then execute format('revoke all on sequence %s from t18_inherit_group,t18_set_group', v_players_seq); end if;
    if v_legacy is not null then execute format('revoke all on function %s from t18_inherit_group,t18_set_group', v_legacy); end if;
    execute 'drop role t18_inherit_group'; execute 'drop role t18_set_group';
end $$;

-- Uses public.test_apply_gameweek (an SQL *invoker* wrapper with defaulted args
-- that internally calls the real SECURITY DEFINER public.apply_gameweek). This
-- exercises the production definer write path without enumerating all 11 args.
-- service_role EXECUTE on the real apply_gameweek is asserted separately above;
-- service_role reaches the wrapper via PUBLIC EXECUTE (asserted above too).
-- This deliberately matches T2's FIXTURES_REQUIRED failure and error capture.
do $$
declare v_rows integer;
begin
    if not exists (select 1 from public.gameweeks where gw_number = 11) then
        raise exception 'T18_FAIL_GW11_MISSING';
    end if;
    update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 11;
    get diagnostics v_rows = row_count;
    if v_rows <> 1 then
        raise exception 'T18_FAIL_GW11_UPDATE_ROWS: expected exactly 1, got %', v_rows;
    end if;
end $$;
set local role service_role;
do $$ declare v_error text; v_hold timestamptz; begin
    select finalized_at into v_hold from public.gameweeks where gw_number=11;
    begin
        perform public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb, null::jsonb);
        raise exception 'TEST_FAILED: expected FIXTURES_REQUIRED';
    exception when others then get stacked diagnostics v_error = message_text; if v_error not like 'FIXTURES_REQUIRED:%' then raise; end if; end;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' then raise exception 'T18_FAIL_ROLLBACK_STATUS'; end if;
    if (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 0 then raise exception 'T18_FAIL_ROLLBACK_HISTORY'; end if;
    if (select count(*) from public.matches where gameweek_id=11 and upper(status)='COMPLETED') <> 0 then raise exception 'T18_FAIL_ROLLBACK_MATCHES'; end if;
    if (select hearts from public.players where id=2) <> 3 then raise exception 'T18_FAIL_ROLLBACK_PLAYER'; end if;
    if (select finalized_at from public.gameweeks where gw_number=11) is distinct from v_hold then raise exception 'T18_FAIL_ROLLBACK_HOLD'; end if;
    if exists (select 1 from public.gameweeks where gw_number=12) then raise exception 'T18_FAIL_ROLLBACK_NEXT_GW'; end if;
end $$;

-- T3's three-argument invocation is copied exactly; remaining parameters default.
do $$ declare first_result jsonb; begin
    first_result := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if first_result->>'decision' <> 'APPLIED' then raise exception 'T18_FAIL_APPLY_GAMEWEEK: %',first_result; end if;
    if (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 4 then raise exception 'T18_FAIL_APPLY_HISTORY'; end if;
end $$;
reset role;
rollback;
\echo 'T18 PASS: ACL, membership (inherit+set), legacy overload, service RPC and rollback checks passed; transaction rolled back.'