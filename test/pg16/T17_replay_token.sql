-- A completed gameweek only recognizes the exact token it applied.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = now() - interval '25 hours', applied_preview_token = null where gw_number=11;
do $$
declare
    r jsonb;
    replay jsonb;
begin
    r := public.test_apply_gameweek(11,
        '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'APPLIED' then raise exception 'TEST_FAILED: initial apply did not succeed: %', r; end if;
    replay := public.apply_gameweek(11,
        '[{"match_id":101,"points_a":50,"points_b":40,"winner_id":1,"winner_method":"FPL_POINTS","tiebreak":null},{"match_id":102,"points_a":30,"points_b":35,"winner_id":4,"winner_method":"FPL_POINTS","tiebreak":null}]'::jsonb,
        '[]'::jsonb, true, true, false, 'unrelated-preview-token', '{}'::jsonb,
        '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        null, null);
    if replay->>'decision' <> 'REPLAY_TOKEN_MISMATCH' then
        raise exception 'TEST_FAILED: unrelated replay token was accepted: %', replay;
    end if;
    if (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 4 then
        raise exception 'TEST_FAILED: replay attempt changed history';
    end if;
end $$;
\echo 'T17 PASS: unrelated token does not receive a successful replay result.'
