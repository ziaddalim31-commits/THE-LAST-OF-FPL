-- SESSION A. Start this file, then run T1_concurrency_b.sql in a second psql
-- session while A is in pg_sleep. A holds the gameweek row lock until COMMIT.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number=11;
begin;
do $$
declare r jsonb;
begin
    r := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'APPLIED' then raise exception 'TEST_FAILED: session A expected APPLIED, got %', r; end if;
end $$;
select pg_sleep(8);
commit;
do $$
begin
    if (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 4 then
        raise exception 'TEST_FAILED: wrong history count after concurrency case';
    end if;
    if (select hearts from public.players where id=2) <> 2 then
        raise exception 'TEST_FAILED: heart transition applied more than once';
    end if;
end $$;
\echo 'T1 SESSION A PASS: first transaction applied exactly once.'
