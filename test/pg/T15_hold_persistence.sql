-- First stable data stamps once; stale and stable retries preserve the stamp.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = null, applied_preview_token = null where gw_number = 11;
do $$
declare
    r jsonb;
    stamped timestamptz;
begin
    r := public.test_apply_gameweek(11,
        '{"final":true,"data_checked":true,"stale":false,"updated_at":"first"}'::jsonb,
        null::jsonb);
    if r->>'decision' <> 'HOLD_STARTED' then
        raise exception 'TEST_FAILED: first stable snapshot expected HOLD_STARTED, got %', r;
    end if;
    select finalized_at into stamped from public.gameweeks where gw_number=11;
    if stamped is null then raise exception 'TEST_FAILED: HOLD_STARTED did not persist finalized_at'; end if;

    -- Test clock passage without waiting a day. The timestamp's value is then
    -- held constant across stale and successful retries below.
    update public.gameweeks set finalized_at = finalized_at - interval '25 hours' where gw_number=11;
    select finalized_at into stamped from public.gameweeks where gw_number=11;
    r := public.test_apply_gameweek(11,
        '{"final":true,"data_checked":true,"stale":true,"updated_at":"stale"}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb,
        null, true, true, true);
    if r->>'decision' <> 'DATA_NOT_READY' then
        raise exception 'TEST_FAILED: stale retry expected DATA_NOT_READY, got %', r;
    end if;
    if (select finalized_at from public.gameweeks where gw_number=11) is distinct from stamped then
        raise exception 'TEST_FAILED: stale retry reset finalized_at';
    end if;

    r := public.test_apply_gameweek(11,
        '{"final":true,"data_checked":true,"stale":false,"updated_at":"stable-retry"}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'APPLIED' then
        raise exception 'TEST_FAILED: stable retry expected APPLIED, got %', r;
    end if;
    if (select finalized_at from public.gameweeks where gw_number=11) is distinct from stamped then
        raise exception 'TEST_FAILED: stable retry changed finalized_at';
    end if;
end $$;
\echo 'T15 PASS: first stable stamp persisted; stale and successful retries preserved it.'
