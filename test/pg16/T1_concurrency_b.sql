-- SESSION B. Run while T1_concurrency.sql session A is sleeping.
\set ON_ERROR_STOP on
do $$
declare r jsonb;
begin
    r := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'ALREADY_APPLIED' then
        raise exception 'TEST_FAILED: concurrent waiter expected ALREADY_APPLIED, got %', r;
    end if;
end $$;
do $$
begin
    if (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 4 then
        raise exception 'TEST_FAILED: concurrent duplicate history rows';
    end if;
    if (select hearts from public.players where id=2) <> 2 then
        raise exception 'TEST_FAILED: concurrent call repeated heart change';
    end if;
end $$;
\echo 'T1 SESSION B PASS: waiter observed ALREADY_APPLIED; no duplicate writes.'
