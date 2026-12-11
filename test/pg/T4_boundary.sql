-- Assert the strict hold boundary: one second early blocks; exactly 24h passes.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = now() - interval '24 hours' + interval '1 second' where gw_number = 11;
do $$
declare r jsonb;
begin
    r := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'IN_HOLD' then raise exception 'TEST_FAILED: expected IN_HOLD, got %', r; end if;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' then
        raise exception 'TEST_FAILED: early call wrote results';
    end if;
end $$;
update public.gameweeks set finalized_at = now() - interval '24 hours' where gw_number = 11;
do $$
declare r jsonb;
begin
    r := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'APPLIED' then raise exception 'TEST_FAILED: exact boundary expected APPLIED, got %', r; end if;
end $$;
\echo 'T4 PASS: one second before blocked; exactly 24h applied.'
