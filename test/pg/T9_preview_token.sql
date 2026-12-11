-- A changed payload/token must be rejected before any tournament write.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 11;
do $$
declare r jsonb;
begin
    r := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb,
        null, true, true, false, 'WRONG-TOKEN');
    if r->>'decision' <> 'PREVIEW_TOKEN_INVALID' then
        raise exception 'TEST_FAILED: expected PREVIEW_TOKEN_INVALID, got %', r;
    end if;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' or
       (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 0 then
        raise exception 'TEST_FAILED: invalid token caused writes';
    end if;
end $$;
\echo 'T9 PASS: mismatched token rejected before writes.'
