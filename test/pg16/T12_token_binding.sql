-- Token canonicalization binds all mutation and FPL snapshot inputs.
\set ON_ERROR_STOP on
do $$
declare base jsonb; token_base text;
begin
    base := jsonb_build_object(
        'gameweek_id', 11,
        'results', '[]'::jsonb,
        'player_updates', '[]'::jsonb,
        'fpl_final', true,
        'fpl_data_checked', true,
        'fpl_stale', false,
        'fpl_mapping', '{"1":24049}'::jsonb,
        'snapshot_meta', '{"final":true,"data_checked":true,"stale":false,"updated_at":"snapshot-a"}'::jsonb,
        'fixtures', '[{"player_a_id":1,"player_b_id":2}]'::jsonb,
        'bye_player_id', null
    );
    token_base := public.create_gameweek_preview_token(base);
    if token_base = public.create_gameweek_preview_token(base || '{"fpl_mapping":{"1":999}}'::jsonb) then
        raise exception 'TEST_FAILED: mapping not bound into token';
    end if;
    if token_base = public.create_gameweek_preview_token(base || '{"snapshot_meta":{"updated_at":"snapshot-b"}}'::jsonb) then
        raise exception 'TEST_FAILED: snapshot metadata not bound into token';
    end if;
    if token_base = public.create_gameweek_preview_token(base || '{"fixtures":[{"player_a_id":1,"player_b_id":3}]}'::jsonb) then
        raise exception 'TEST_FAILED: fixtures not bound into token';
    end if;
    if token_base = public.create_gameweek_preview_token(base || '{"bye_player_id":2}'::jsonb) then
        raise exception 'TEST_FAILED: bye not bound into token';
    end if;
end $$;
\echo 'T12 PASS: mapping, snapshot metadata, fixtures, and bye produce different tokens.'
