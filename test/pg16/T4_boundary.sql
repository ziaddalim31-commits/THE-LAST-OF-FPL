-- T4 (TEST override): the 24h hold is removed; the first final-data call applies
-- immediately (no IN_HOLD, no HOLD_STARTED) and stamps finalized_at.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = null, applied_preview_token = null, status = 'PENDING' where gw_number = 11;
do $$
declare r jsonb; f timestamptz;
begin
    r := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'APPLIED' then
        raise exception 'TEST_FAILED: expected immediate APPLIED, got %', r;
    end if;
    select finalized_at into f from public.gameweeks where gw_number = 11;
    if f is null then raise exception 'TEST_FAILED: finalized_at not stamped'; end if;
    if (select upper(status) from public.gameweeks where gw_number = 11) <> 'COMPLETED' then
        raise exception 'TEST_FAILED: status not COMPLETED';
    end if;
end $$;
\echo 'T4 PASS: first final data applied immediately (no 24h hold).'