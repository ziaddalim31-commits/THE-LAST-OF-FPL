-- =============================================================================
-- T19: ACL v4.1.2 RESTORE — local proof that restore returns ACL to the
--     pre-migration state.
-- File: test/pg/T19_acl_restore.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test, in this order:
--   1) 00_setup.sql
--   2) 01_apply_v4_1_1.sql                 (defines apply_gameweek etc.)
--   3) T19_acl_restore.sql                 (this file)
-- It does NOT run the v4.1.2 migration file. Instead it:
--   a) grants a pre-migration write state to anon/authenticated/service_role,
--   b) captures a REAL normalized snapshot (temp tables),
--   c) simulates the v4.1.2 lockdown (same revoke statements),
--   d) asserts the lockdown took effect,
--   e) runs the restore logic,
--   f) asserts live ACL == snapshot exactly,
--   g) ROLLBACK (nothing persists; sequence values are not reclaimed).
--
-- This is a local, transactional, disposable test. It never touches production.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5433 then
        raise exception 'T19_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

-- ---- (a) Pre-migration write state ---------------------------------------
grant insert, update, delete on table
    public.players, public.gameweeks, public.matches,
    public.gameweek_byes, public.player_gameweek_history
to anon, authenticated, service_role;

grant update(name) on table public.players to anon;

do $$
declare v_seq text;
begin
    foreach v_seq in array array[
        'public.players_id_seq','public.gameweeks_id_seq','public.matches_id_seq',
        'public.gameweek_byes_id_seq','public.player_gameweek_history_id_seq'
    ] loop
        if to_regclass(v_seq) is not null then
            execute format('grant usage, select, update on sequence %s to anon, authenticated, service_role', v_seq);
        end if;
    end loop;
end $$;

do $$
declare v_sig text;
begin
    foreach v_sig in array array[
        'public.save_gameweek_fixtures(bigint,jsonb,bigint)',
        'public.confirm_gameweek_results(bigint,jsonb,jsonb)'
    ] loop
        if to_regprocedure(v_sig) is not null then
            execute format('grant execute on function %s to anon, authenticated, service_role', v_sig);
        end if;
    end loop;
end $$;

-- ---- (b) Capture REAL snapshot (temp) ------------------------------------
create temp table _snap(
    kind text, nsp text, relname text, colname text, procsig text,
    grantee text, grantor text, privilege text, is_grantable boolean);

do $$
declare
    v_tbl text; v_rel regclass; v_owner oid; v_col record; v_seq record; v_fn record;
begin
    foreach v_tbl in array array['players','gameweeks','matches','gameweek_byes','player_gameweek_history'] loop
        v_rel := to_regclass('public.'||v_tbl);
        select relowner into v_owner from pg_class where oid=v_rel;
        insert into _snap
        select 'TABLE','public',v_tbl,null,null,
               case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
               (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
          from aclexplode(coalesce((select relacl from pg_class where oid=v_rel), acldefault('r',v_owner))) a
         where a.grantee <> v_owner;

        for v_col in select attname, attacl from pg_attribute
                     where attrelid=v_rel and attnum>0 and not attisdropped loop
            if v_col.attacl is not null then
                insert into _snap
                select 'COLUMN','public',v_tbl,v_col.attname,null,
                       case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                       (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
                  from aclexplode(v_col.attacl) a
                 where a.grantee <> v_owner;
            end if;
        end loop;
    end loop;

    for v_seq in
        select distinct s.oid, s.relname, n.nspname, s.relowner, s.relacl
          from pg_class s join pg_namespace n on n.oid=s.relnamespace
          join pg_depend d on d.objid=s.oid and d.classid='pg_class'::regclass and d.refclassid='pg_class'::regclass
         where s.relkind='S' and d.refobjid in ('public.players'::regclass,'public.gameweeks'::regclass,'public.matches'::regclass,'public.gameweek_byes'::regclass,'public.player_gameweek_history'::regclass)
    loop
        insert into _snap
        select 'SEQUENCE',v_seq.nspname,v_seq.relname,null,null,
               case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
               (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
          from aclexplode(coalesce(v_seq.relacl, acldefault('S',v_seq.relowner))) a
         where a.grantee <> v_seq.relowner;
    end loop;

    for v_fn in
        select p.oid, p.proname, p.oid::regprocedure::text as sig, p.proowner, p.proacl
          from pg_proc p join pg_namespace n on n.oid=p.pronamespace
         where n.nspname='public' and p.prokind='f'
           and p.proname in ('apply_gameweek','create_gameweek_preview_token','save_gameweek_fixtures','confirm_gameweek_results')
    loop
        insert into _snap
        select 'FUNCTION','public',v_fn.proname,null,v_fn.sig,
               case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
               (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
          from aclexplode(coalesce(v_fn.proacl, acldefault('f',v_fn.proowner))) a
         where a.grantee <> v_fn.proowner;
    end loop;
end $$;

-- ---- (c) Simulate the v4.1.2 lockdown ------------------------------------
do $$
declare v_rel regclass; v_role text; v_col record; v_seq record; v_sig text;
begin
    foreach v_rel in array array['public.players'::regclass,'public.gameweeks'::regclass,'public.matches'::regclass,'public.gameweek_byes'::regclass,'public.player_gameweek_history'::regclass] loop
        execute format('revoke insert, update, delete, truncate, references, trigger on %s from public', v_rel);
        foreach v_role in array array['anon','authenticated','service_role'] loop
            execute format('revoke insert, update, delete, truncate, references, trigger on %s from %I', v_rel, v_role);
        end loop;
        for v_col in select attname from pg_attribute where attrelid=v_rel and attnum>0 and not attisdropped loop
            execute format('revoke insert (%I), update (%I), references (%I) on table %s from public', v_col.attname, v_col.attname, v_col.attname, v_rel);
            foreach v_role in array array['anon','authenticated','service_role'] loop
                execute format('revoke insert (%I), update (%I), references (%I) on table %s from %I', v_col.attname, v_col.attname, v_col.attname, v_rel, v_role);
            end loop;
        end loop;
    end loop;

    grant select on table public.players, public.gameweeks, public.matches, public.gameweek_byes, public.player_gameweek_history
      to anon, authenticated, service_role;

    for v_seq in
        select distinct s.oid, s.relname, n.nspname
          from pg_class s join pg_namespace n on n.oid=s.relnamespace
          join pg_depend d on d.objid=s.oid and d.classid='pg_class'::regclass and d.refclassid='pg_class'::regclass
         where s.relkind='S' and d.refobjid in ('public.players'::regclass,'public.gameweeks'::regclass,'public.matches'::regclass,'public.gameweek_byes'::regclass,'public.player_gameweek_history'::regclass)
    loop
        execute format('revoke usage, select, update on sequence %I.%I from public', v_seq.nspname, v_seq.relname);
        foreach v_role in array array['anon','authenticated','service_role'] loop
            execute format('revoke usage, select, update on sequence %I.%I from %I', v_seq.nspname, v_seq.relname, v_role);
        end loop;
    end loop;

    for v_sig in select p.oid::regprocedure::text
                   from pg_proc p join pg_namespace n on n.oid=p.pronamespace
                  where n.nspname='public' and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results') and p.prokind='f'
    loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role', v_sig);
    end loop;
end $$;

-- ---- (d) Assert lockdown took effect -------------------------------------
do $$
declare v_rel regclass; v_role text; v_priv text; v_seq record; v_sig text;
begin
    foreach v_rel in array array['public.players'::regclass,'public.gameweeks'::regclass,'public.matches'::regclass,'public.gameweek_byes'::regclass,'public.player_gameweek_history'::regclass] loop
        foreach v_role in array array['anon','authenticated','service_role'] loop
            foreach v_priv in array array['INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER'] loop
                if has_table_privilege(v_role,v_rel,v_priv) then raise exception 'T19_FAIL_LOCKDOWN_TABLE: % % %',v_role,v_rel,v_priv; end if;
            end loop;
            if exists(select 1 from pg_attribute c where c.attrelid=v_rel and c.attnum>0 and not c.attisdropped
                      and (has_column_privilege(v_role,v_rel,c.attname,'INSERT') or has_column_privilege(v_role,v_rel,c.attname,'UPDATE') or has_column_privilege(v_role,v_rel,c.attname,'REFERENCES'))) then
                raise exception 'T19_FAIL_LOCKDOWN_COLUMN: % %',v_role,v_rel;
            end if;
        end loop;
    end loop;
    for v_seq in select distinct s.oid from pg_class s join pg_depend d on d.objid=s.oid and d.classid='pg_class'::regclass and d.refclassid='pg_class'::regclass
                 where s.relkind='S' and d.refobjid in ('public.players'::regclass,'public.gameweeks'::regclass,'public.matches'::regclass,'public.gameweek_byes'::regclass,'public.player_gameweek_history'::regclass) loop
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if has_sequence_privilege(v_role,v_seq.oid,'USAGE') or has_sequence_privilege(v_role,v_seq.oid,'SELECT') or has_sequence_privilege(v_role,v_seq.oid,'UPDATE') then
                raise exception 'T19_FAIL_LOCKDOWN_SEQUENCE: % %',v_role,v_seq.oid;
            end if;
        end loop;
    end loop;
    for v_sig in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid=p.pronamespace
                 where n.nspname='public' and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results') and p.prokind='f' loop
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if has_function_privilege(v_role,v_sig,'EXECUTE') then raise exception 'T19_FAIL_LOCKDOWN_LEGACY: % %',v_role,v_sig; end if;
        end loop;
    end loop;
end $$;

-- ---- (e) Restore from snapshot -------------------------------------------
create temp table _cur(
    kind text, nsp text, relname text, colname text, procsig text,
    grantee text, grantor text, privilege text, is_grantable boolean);

do $$
declare o record; r record; v_grantee text; v_sql text; v_diff integer := 0;
begin
    -- live
    for o in
        select distinct kind,nsp,relname,colname,procsig from _snap
    loop
        if o.kind='TABLE' then
            insert into _cur
            select 'TABLE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor),a.privilege_type,a.is_grantable
              from aclexplode(coalesce((select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p')),
                       acldefault('r',(select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'))))) a
             where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'));
        elsif o.kind='COLUMN' then
            insert into _cur
            select 'COLUMN',o.nsp,o.relname,o.colname,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor),a.privilege_type,a.is_grantable
              from aclexplode((select c.attacl from pg_attribute c join pg_class cl on cl.oid=c.attrelid join pg_namespace n on n.oid=cl.relnamespace
                               where n.nspname=o.nsp and cl.relname=o.relname and c.attname=o.colname)) a
             where a.grantee <> (select cl.relowner from pg_class cl join pg_namespace n on n.oid=cl.relnamespace where n.nspname=o.nsp and cl.relname=o.relname);
        elsif o.kind='SEQUENCE' then
            insert into _cur
            select 'SEQUENCE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor),a.privilege_type,a.is_grantable
              from aclexplode(coalesce((select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S'),
                       acldefault('S',(select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S')))) a
             where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S');
        elsif o.kind='FUNCTION' then
            insert into _cur
            select 'FUNCTION',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor),a.privilege_type,a.is_grantable
              from aclexplode(coalesce((select p.proacl from pg_proc p where p.oid=o.procsig::regprocedure),
                       acldefault('f',(select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure)))) a
             where a.grantee <> (select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure);
        end if;
    end loop;

    -- revoke live-not-snapshot
    for r in select c.* from _cur c where not exists (
                 select 1 from _snap s where s.kind=c.kind and s.nsp=c.nsp and s.relname=c.relname
                   and coalesce(s.colname,'')=coalesce(c.colname,'') and coalesce(s.procsig,'')=coalesce(c.procsig,'')
                   and s.grantee=c.grantee and s.grantor=c.grantor and s.privilege=c.privilege and s.is_grantable=c.is_grantable) loop
        v_grantee := case when r.grantee='PUBLIC' then 'public' else quote_ident(r.grantee) end;
        v_sql := case r.kind
            when 'TABLE' then format('revoke %s on table %I.%I from %s',r.privilege,r.nsp,r.relname,v_grantee)
            when 'COLUMN' then format('revoke %s (%I) on table %I.%I from %s',r.privilege,r.colname,r.nsp,r.relname,v_grantee)
            when 'SEQUENCE' then format('revoke %s on sequence %I.%I from %s',r.privilege,r.nsp,r.relname,v_grantee)
            when 'FUNCTION' then format('revoke %s on function %s from %s',r.privilege,r.procsig,v_grantee) end;
        execute v_sql; v_diff := v_diff+1;
    end loop;

    -- grant snapshot-not-live
    for r in select s.* from _snap s where not exists (
                 select 1 from _cur c where c.kind=s.kind and c.nsp=s.nsp and c.relname=s.relname
                   and coalesce(c.colname,'')=coalesce(s.colname,'') and coalesce(c.procsig,'')=coalesce(s.procsig,'')
                   and c.grantee=s.grantee and c.grantor=s.grantor and c.privilege=s.privilege and c.is_grantable=s.is_grantable) loop
        v_grantee := case when r.grantee='PUBLIC' then 'public' else quote_ident(r.grantee) end;
        v_sql := case r.kind
            when 'TABLE' then format('grant %s on table %I.%I to %s',r.privilege,r.nsp,r.relname,v_grantee)
            when 'COLUMN' then format('grant %s (%I) on table %I.%I to %s',r.privilege,r.colname,r.nsp,r.relname,v_grantee)
            when 'SEQUENCE' then format('grant %s on sequence %I.%I to %s',r.privilege,r.nsp,r.relname,v_grantee)
            when 'FUNCTION' then format('grant %s on function %s to %s',r.privilege,r.procsig,v_grantee) end;
        if r.is_grantable then v_sql := v_sql || ' with grant option'; end if;
        if r.grantor is not null and r.grantor <> current_user then v_sql := v_sql || format(' granted by %I',r.grantor); end if;
        execute v_sql; v_diff := v_diff+1;
    end loop;
    raise notice 'T19 RESTORE: % statement(s) applied.', v_diff;
end $$;

-- ---- (f) Verify live == snapshot exactly ---------------------------------
do $$
declare v_bad integer; o record;
begin
    create temp table if not exists _cur2(
        kind text, nsp text, relname text, colname text, procsig text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    delete from _cur2;

    -- recompute live from catalogs (independent of _cur)
    for o in select distinct kind,nsp,relname,colname,procsig from _snap loop
            if o.kind='TABLE' then
                insert into _cur2
                select 'TABLE',o.nsp,o.relname,null,o.procsig,
                       case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                       (select rolname from pg_roles where oid=a.grantor),a.privilege_type,a.is_grantable
                  from aclexplode(coalesce((select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p')),
                           acldefault('r',(select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'))))) a
                 where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'));
            elsif o.kind='COLUMN' then
                insert into _cur2
                select 'COLUMN',o.nsp,o.relname,o.colname,o.procsig,
                       case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                       (select rolname from pg_roles where oid=a.grantor),a.privilege_type,a.is_grantable
                  from aclexplode((select c.attacl from pg_attribute c join pg_class cl on cl.oid=c.attrelid join pg_namespace n on n.oid=cl.relnamespace
                                   where n.nspname=o.nsp and cl.relname=o.relname and c.attname=o.colname)) a
                 where a.grantee <> (select cl.relowner from pg_class cl join pg_namespace n on n.oid=cl.relnamespace where n.nspname=o.nsp and cl.relname=o.relname);
            elsif o.kind='SEQUENCE' then
                insert into _cur2
                select 'SEQUENCE',o.nsp,o.relname,null,o.procsig,
                       case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                       (select rolname from pg_roles where oid=a.grantor),a.privilege_type,a.is_grantable
                  from aclexplode(coalesce((select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S'),
                           acldefault('S',(select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S')))) a
                 where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S');
            elsif o.kind='FUNCTION' then
                insert into _cur2
                select 'FUNCTION',o.nsp,o.relname,null,o.procsig,
                       case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                       (select rolname from pg_roles where oid=a.grantor),a.privilege_type,a.is_grantable
                  from aclexplode(coalesce((select p.proacl from pg_proc p where p.oid=o.procsig::regprocedure),
                           acldefault('f',(select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure)))) a
                 where a.grantee <> (select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure);
            end if;
        end loop;

    select
      (select count(*) from _cur2 c where not exists (
            select 1 from _snap s where s.kind=c.kind and s.nsp=c.nsp and s.relname=c.relname
              and coalesce(s.colname,'')=coalesce(c.colname,'') and coalesce(s.procsig,'')=coalesce(c.procsig,'')
              and s.grantee=c.grantee and s.grantor=c.grantor and s.privilege=c.privilege and s.is_grantable=c.is_grantable))
      + (select count(*) from _snap s where not exists (
            select 1 from _cur2 c where c.kind=s.kind and c.nsp=s.nsp and c.relname=s.relname
              and coalesce(c.colname,'')=coalesce(s.colname,'') and coalesce(c.procsig,'')=coalesce(s.procsig,'')
              and c.grantee=s.grantee and c.grantor=s.grantor and c.privilege=s.privilege and c.is_grantable=s.is_grantable))
      into v_bad;

    if v_bad <> 0 then
        raise exception 'T19_FAIL_RESTORE_MISMATCH: % ACL difference(s) after restore.', v_bad;
    end if;
    raise notice 'T19 VERIFY: live ACL equals snapshot exactly.';
end $$;

rollback;
\echo 'T19 PASS: ACL restore returned live ACL to the pre-migration snapshot; transaction rolled back.'