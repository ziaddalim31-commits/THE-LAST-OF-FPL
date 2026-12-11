-- Invalid new fixtures must be rejected and roll back all result writes.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number=11;
do $$
declare v_error text;
begin
    begin
        perform public.test_apply_gameweek(11,
            '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
            '[{"player_a_id":1,"player_b_id":3},{"player_a_id":1,"player_b_id":4}]'::jsonb);
        raise exception 'TEST_FAILED: duplicate participation was accepted';
    exception when others then
        get stacked diagnostics v_error = message_text;
        if v_error <> 'PLAYER_IN_MULTIPLE_FIXTURES' then raise; end if;
    end;
    begin
        perform public.test_apply_gameweek(11,
            '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
            '[{"player_a_id":1,"player_b_id":2},{"player_a_id":3,"player_b_id":4}]'::jsonb);
        raise exception 'TEST_FAILED: same-chapter rematch was accepted';
    exception when others then
        get stacked diagnostics v_error = message_text;
        if v_error <> 'REMATCH_NOT_ALLOWED' then raise; end if;
    end;
    begin
        perform public.test_apply_gameweek(11,
            '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
            '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb,
            4::bigint);
        raise exception 'TEST_FAILED: BYE was accepted for an even roster';
    exception when others then
        get stacked diagnostics v_error = message_text;
        if v_error <> 'FIXTURE_ROSTER_COVERAGE_INVALID' then raise; end if;
    end;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' or
       (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 0 then
        raise exception 'TEST_FAILED: invalid fixture attempt committed results';
    end if;
end $$;
\echo 'T10 PASS: duplicate participation and same-chapter rematches rejected atomically.'
