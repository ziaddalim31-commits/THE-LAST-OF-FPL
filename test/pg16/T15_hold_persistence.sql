-- T15 (TEST override): no 24h hold. A non-final first call is NOT_FINAL and must
-- not stamp finalized_at. The first stable call stamps + applies. Re-confirmation
-- is idempotent (ALREADY_APPLIED) and preserves finalized_at.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = null, applied_preview_token = null, status = 'PENDING' where gw_number = 11;
do $$
declare r jsonb; stamped timestamptz;
begin
    -- Non-final (stale) first: no stamp, no apply.
    r := public.test_apply_gameweek(11,
        '{"final":true,"data_checked":true,"stale":true,"updated_at":"stale"}'::jsonb,
        null::jsonb, null, true, true, true);
    if r->>'decision' <> 'NOT_FINAL' then
        raise exception 'TEST_FAILED: stale first expected NOT_FINAL, got %', r;
    end if;
    if (select finalized_at from public.gameweeks where gw_number = 11) is not null then
        raise exception 'TEST_FAILED: NOT_FINAL stamped finalized_at';
    end if;

    -- First stable: stamp + apply in one transaction.
    r := public.test_apply_gameweek(11,
        '{"final":true,"data_checked":true,"stale":false,"updated_at":"stable"}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'APPLIED' then
        raise exception 'TEST_FAILED: stable expected APPLIED, got %', r;
    end if;
    select finalized_at into stamped from public.gameweeks where gw_number = 11;
    if stamped is null then raise exception 'TEST_FAILED: stable did not stamp finalized_at'; end if;

    -- Re-confirm: idempotent, stamp unchanged.
    r := public.test_apply_gameweek(11,
        '{"final":true,"data_checked":true,"stale":false,"updated_at":"stable"}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'ALREADY_APPLIED' then
        raise exception 'TEST_FAILED: re-confirm expected ALREADY_APPLIED, got %', r;
    end if;
    if (select finalized_at from public.gameweeks where gw_number = 11) is distinct from stamped then
        raise exception 'TEST_FAILED: re-confirm changed finalized_at';
    end if;
end $$;
\echo 'T15 PASS: NOT_FINAL kept no stamp; stable stamped+applied; re-confirm idempotent.'