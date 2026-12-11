-- Assert service_role cannot use either legacy RPC to bypass apply_gameweek.
\set ON_ERROR_STOP on
set role service_role;
do $$
begin
    begin
        perform public.confirm_gameweek_results(11::bigint, '[]'::jsonb, '[]'::jsonb);
        raise exception 'TEST_FAILED: legacy confirmation remained executable';
    exception when insufficient_privilege then null;
    end;
    begin
        perform public.save_gameweek_fixtures(11::bigint, '[]'::jsonb, null::bigint);
        raise exception 'TEST_FAILED: legacy fixture save remained executable';
    exception when insufficient_privilege then null;
    end;
end $$;
reset role;
do $$
begin
    if exists (
        select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
        where n.nspname='public' and p.proname in ('confirm_gameweek_results','save_gameweek_fixtures')
          and has_function_privilege('service_role', p.oid, 'EXECUTE')
    ) then raise exception 'TEST_FAILED: a legacy RPC overload remains executable by service_role'; end if;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' then
        raise exception 'TEST_FAILED: legacy path changed gameweek status';
    end if;
    if (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 0 then
        raise exception 'TEST_FAILED: legacy path wrote history';
    end if;
end $$;
\echo 'T7 PASS: service_role is denied both legacy RPCs; no writes occurred.'
