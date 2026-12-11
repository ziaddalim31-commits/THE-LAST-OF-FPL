-- Snapshot metadata must agree with the FPL readiness booleans.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at=now()-interval '25 hours' where gw_number=11;
do $$
declare v_error text;
begin
    begin
        perform public.test_apply_gameweek(11,
            '{"final":false,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
            '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
        raise exception 'TEST_FAILED: inconsistent snapshot metadata was accepted';
    exception when others then
        get stacked diagnostics v_error = message_text;
        if v_error <> 'SNAPSHOT_METADATA_MISMATCH' then raise; end if;
    end;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' then
        raise exception 'TEST_FAILED: metadata mismatch wrote results';
    end if;
end $$;
\echo 'T13 PASS: metadata mismatch rejected before tournament writes.'
