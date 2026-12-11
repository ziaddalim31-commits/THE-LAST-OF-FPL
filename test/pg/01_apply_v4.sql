-- DEPRECATED V4 TEST DRAFT — DO NOT USE FOR V4.1 REVIEW OR EXECUTION.
-- Use test/pg/01_apply_v4_1.sql only with the isolated local fpl_test setup.
-- This legacy copy is retained as a historical artifact.
-- =============================================================================
-- THE LAST OF FPL — AUTONOMOUS MODE V2 — Migration v4 (DRAFT — NOT EXECUTED)
-- File: player_gameweek_history.migration.v4.draft.sql
-- -----------------------------------------------------------------------------
-- STATUS: DESIGN / DRAFT ONLY. Do NOT execute. Do NOT apply to any database.
-- Provenance:
--   Builds on player_gameweek_history.sql (535 lines, audited) and
--   player_gameweek_history.migration.v3.sql (783 lines, reviewed).
--   Adds: 24h post-gameweek hold, atomic apply_gameweek, legacy RPC hold guards,
--   full tie-break + before-state validation, shared fixture validation,
--   preview_token trust boundary.
--
-- ASSUMPTIONS (confirm before execution; NOT invented silently):
--   A1. gameweeks: id, gw_number, chapter, status. No finalized_at (added here).
--   A2. matches: winner_method, tiebreak present (v3 / user report).
--   A3. player_gameweek_history exists with before/after snapshot columns.
--   A4. Roles anon / authenticated / service_role exist (roles.sql).
--   A5. The trusted SERVER fetches FPL and computes results. The DB cannot
--       verify FPL data; it validates shape, referential integrity, before-state.
--   A6. FPL entry->player mapping lives in data/fpl-links.json (server-side).
--
-- GOALS:
--   G1. Hold starts ONLY when final && data_checked && !stale; stamped once.
--   G2. finalized_at survives restarts (WHERE finalized_at IS NULL).
--   G3. apply_gameweek = single atomic entrypoint (confirm + next GW + fixtures).
--   G4. Legacy RPCs guarded so direct service_role calls cannot bypass the hold.
--   G5. GW14 never creates GW15 (v_gw_number < 14).
-- =============================================================================


-- =============================================================================
-- SECTION 0 — PREFLIGHT (read-only)
-- =============================================================================
do $$
begin
    if to_regclass('public.gameweeks') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.gameweeks'; end if;
    if to_regclass('public.players') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.players'; end if;
    if to_regclass('public.matches') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.matches'; end if;
    if to_regclass('public.gameweek_byes') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.gameweek_byes'; end if;
    if to_regclass('public.player_gameweek_history') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.player_gameweek_history'; end if;
    if exists (select 1 from information_schema.columns
               where table_schema='public' and table_name='gameweeks' and column_name='finalized_at') then
        raise notice 'PREFLIGHT_FINALIZED_AT_EXISTS: column already present; add-column is a no-op';
    end if;

    -- PGDCRYPTO PREFLIGHT (point 4): apply_gameweek uses digest() for the preview
    -- token. This is a READ-ONLY check; it does NOT create the extension.
    -- If pgcrypto is absent, apply_gameweek will fail at runtime with
    -- 'function digest(...) does not exist'. The operator must install pgcrypto
    -- (CREATE EXTENSION IF NOT EXISTS pgcrypto) in the target DB before applying v4.
    if not exists (select 1 from pg_extension where extname='pgcrypto') then
        raise notice 'PREFLIGHT_PGDCRYPTO_MISSING: pgcrypto extension not installed; apply_gameweek digest() will fail until installed';
    end if;
end
$$;


-- =============================================================================
-- SECTION 1 — gameweeks.finalized_at (idempotent)
-- =============================================================================
alter table public.gameweeks add column if not exists finalized_at timestamptz;


-- =============================================================================
-- SECTION 2 — Shared hold guard helper
-- Raises HOLD_ACTIVE / HOLD_NOT_STARTED; returns hold_until when passed.
-- =============================================================================
create or replace function public.assert_gameweek_hold_passed(p_gameweek_id bigint)
returns timestamptz
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
    v_finalized_at timestamptz;
    v_status text;
begin
    select finalized_at, upper(status) into v_finalized_at, v_status
      from public.gameweeks where id = p_gameweek_id;
    if not found then raise exception 'GAMEWEEK_NOT_FOUND'; end if;
    if v_status = 'COMPLETED' then return null; end if;
    if v_finalized_at is null then
        raise exception 'HOLD_NOT_STARTED: finalized_at is null (no final snapshot stamped yet)';
    end if;
    if now() < v_finalized_at + interval '24 hours' then
        raise exception 'HOLD_ACTIVE: 24h post-gameweek hold in effect until %',
            (v_finalized_at + interval '24 hours');
    end if;
    return v_finalized_at + interval '24 hours';
end;
$$;

revoke all on function public.assert_gameweek_hold_passed(bigint) from public;
revoke all on function public.assert_gameweek_hold_passed(bigint) from anon;
revoke all on function public.assert_gameweek_hold_passed(bigint) from authenticated;
grant execute on function public.assert_gameweek_hold_passed(bigint) to service_role;


-- =============================================================================
-- SECTION 3 — apply_gameweek (atomic: hold + confirm + next GW + fixtures)
-- Signature:
--   p_gameweek_id bigint, p_results jsonb, p_player_updates jsonb,
--   p_fpl_final boolean, p_fpl_data_checked boolean, p_fpl_stale boolean,
--   p_preview_token text,            -- NEW: server-signed token binding
--   p_fixtures jsonb default null, p_bye_player_id bigint default null
-- Returns jsonb decision:
--   NOT_FINAL | HOLD_STARTED | IN_HOLD | DATA_NOT_READY | PREVIEW_TOKEN_INVALID
--   | APPLIED | ALREADY_APPLIED
-- Locking: FOR UPDATE on gameweeks row. Idempotency: COMPLETED -> ALREADY_APPLIED.
-- Transaction: one function = one transaction; any RAISE rolls back all.
-- =============================================================================
create or replace function public.apply_gameweek(
    p_gameweek_id bigint,
    p_results jsonb,
    p_player_updates jsonb,
    p_fpl_final boolean,
    p_fpl_data_checked boolean,
    p_fpl_stale boolean,
    p_preview_token text,
    p_fpl_mapping jsonb default '{}'::jsonb,
    p_snapshot_meta jsonb default '{}'::jsonb,
    p_fixtures jsonb default null,
    p_bye_player_id bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
    v_gw_number integer;
    v_gw_chapter text;
    v_status text;
    v_finalized_at timestamptz;
    v_hold_until timestamptz;
    v_match_count integer;
    v_result_count integer;
    v_player_count integer;
    v_expected_player_count integer;
    v_history_count integer;
    v_active_count integer;
    v_fixture_count integer;
    v_expected_fixtures integer;
    v_bye_count integer;
    v_inserted_count integer;
    v_next_gw_id bigint;
    v_token_hash text;
begin
    -- 1. LOCK
    select gw_number, chapter, upper(status), finalized_at
      into v_gw_number, v_gw_chapter, v_status, v_finalized_at
      from public.gameweeks where id = p_gameweek_id for update;
    if not found then raise exception 'GAMEWEEK_NOT_FOUND'; end if;
    if v_gw_number is null then raise exception 'GAMEWEEK_NUMBER_REQUIRED'; end if;

    -- 2. IDEMPOTENCY
    if v_status = 'COMPLETED' then
        return jsonb_build_object('decision','ALREADY_APPLIED','gameweek_id',p_gameweek_id);
    end if;
    if v_status is distinct from 'PENDING' then
        raise exception 'INVALID_STATE: gameweek status is %', v_status;
    end if;

    -- 3. HOLD START / CHECK
    -- BOOTSTRAP (point 2): the FIRST gameweek ever (no previous gw_number) has no
    -- prior round to hold. It is stamped finalized_at on the same final-data rule,
    -- but the 24h hold STILL applies before any official result is written. The
    -- bootstrap exception ONLY skips the "previous gameweek" requirement; it does
    -- NOT skip the hold. This prevents using bootstrap to bypass the hold.
    if v_finalized_at is null then
        if p_fpl_final is true and p_fpl_data_checked is true and p_fpl_stale is false then
            update public.gameweeks set finalized_at = now()
             where id = p_gameweek_id and finalized_at is null;
            if not found then
                select finalized_at into v_finalized_at from public.gameweeks where id = p_gameweek_id;
            else
                v_finalized_at := now();
            end if;
            return jsonb_build_object('decision','HOLD_STARTED','gameweek_id',p_gameweek_id,
                'hold_until', v_finalized_at + interval '24 hours');
        else
            return jsonb_build_object('decision','NOT_FINAL','gameweek_id',p_gameweek_id);
        end if;
    end if;

    v_hold_until := v_finalized_at + interval '24 hours';
    if now() < v_hold_until then
        return jsonb_build_object('decision','IN_HOLD','gameweek_id',p_gameweek_id,'hold_until',v_hold_until);
    end if;

    -- 4. RE-VERIFY FPL STABILITY
    if p_fpl_final is not true or p_fpl_data_checked is not true or p_fpl_stale is not false then
        return jsonb_build_object('decision','DATA_NOT_READY','gameweek_id',p_gameweek_id);
    end if;

    -- 5. PREVIEW TOKEN BINDING (point 1) — EXACT canonical match
    -- The server and the DB MUST hash the IDENTICAL canonical byte string.
    -- Contract (normative):
    --   canonical = jsonb_build_object(
    --       'gameweek_id', p_gameweek_id,
    --       'results', p_results,
    --       'player_updates', p_player_updates,
    --       'fpl_mapping', p_fpl_mapping,        -- NEW: mapping is a real input
    --       'snapshot_meta', p_snapshot_meta     -- NEW: {final,data_checked,stale,updated_at}
    --   )
    --   token = encode(digest(canonical::text,'sha256'),'hex')
    -- The server computes the SAME canonical jsonb (same key order, same values)
    -- and passes token + fpl_mapping + snapshot_meta. The DB recomputes and
    -- compares. fpl_mapping and snapshot_meta are ACTUAL function inputs, so the
    -- token truly binds them (not a design claim).
    -- TRUST BOUNDARY: the DB proves the payloads+mapping+meta match the token; the
    -- server proves the mapping is semantically correct (A5/A6, point 3). A
    -- compromised server can forge a token — that is the accepted trust boundary.
    v_token_hash := encode(
        digest(
            jsonb_build_object(
                'gameweek_id', p_gameweek_id,
                'results', p_results,
                'player_updates', p_player_updates,
                'fpl_mapping', p_fpl_mapping,
                'snapshot_meta', p_snapshot_meta
            )::text,
            'sha256'
        ), 'hex');
    if p_preview_token is null or p_preview_token <> v_token_hash then
        return jsonb_build_object('decision','PREVIEW_TOKEN_INVALID','gameweek_id',p_gameweek_id);
    end if;

    -- 6. PAYLOAD VALIDATION (inherited from confirm_gameweek_results)
    if jsonb_typeof(p_results) is distinct from 'array'
       or jsonb_typeof(p_player_updates) is distinct from 'array' then
        raise exception 'INVALID_CONFIRMATION_PAYLOAD';
    end if;

    if exists (
        select 1 from jsonb_array_elements(p_results) with ordinality as e(elem, ord)
        where case when jsonb_typeof(e.elem) is distinct from 'object' then true
                   when not (e.elem ? 'match_id' and e.elem ? 'points_a' and e.elem ? 'points_b' and e.elem ? 'winner_id' and e.elem ? 'winner_method') then true
                   when jsonb_typeof(e.elem->'match_id') is distinct from 'number' then true
                   when (e.elem->>'match_id')::numeric is distinct from trunc((e.elem->>'match_id')::numeric) then true
                   when (e.elem->>'match_id')::numeric <= 0 then true
                   when jsonb_typeof(e.elem->'points_a') is distinct from 'number' then true
                   when (e.elem->>'points_a')::numeric is distinct from trunc((e.elem->>'points_a')::numeric) then true
                   when (e.elem->>'points_a')::numeric < 0 then true
                   when jsonb_typeof(e.elem->'points_b') is distinct from 'number' then true
                   when (e.elem->>'points_b')::numeric is distinct from trunc((e.elem->>'points_b')::numeric) then true
                   when (e.elem->>'points_b')::numeric < 0 then true
                   when jsonb_typeof(e.elem->'winner_id') is distinct from 'number' then true
                   when (e.elem->>'winner_id')::numeric is distinct from trunc((e.elem->>'winner_id')::numeric) then true
                   when (e.elem->>'winner_id')::numeric <= 0 then true
                   when jsonb_typeof(e.elem->'winner_method') is distinct from 'string' then true
                   when e.elem->>'winner_method' is null then true
                   when e.elem ? 'tiebreak' and nullif(e.elem->'tiebreak','null'::jsonb) is not null
                        and jsonb_typeof(e.elem->'tiebreak') is distinct from 'object' then true
                   else false end
    ) then
        raise exception 'INVALID_MATCH_RESULT_PAYLOAD';
    end if;

    if exists (
        select 1 from jsonb_array_elements(p_player_updates) with ordinality as e(elem, ord)
        where case when jsonb_typeof(e.elem) is distinct from 'object' then true
                   when not (e.elem ? 'player_id' and e.elem ? 'status' and e.elem ? 'hearts' and e.elem ? 'is_infected' and e.elem ? 'is_active' and e.elem ? 'before') then true
                   when jsonb_typeof(e.elem->'player_id') is distinct from 'number' then true
                   when (e.elem->>'player_id')::numeric is distinct from trunc((e.elem->>'player_id')::numeric) then true
                   when (e.elem->>'player_id')::numeric <= 0 then true
                   when jsonb_typeof(e.elem->'status') is distinct from 'string' then true
                   when (e.elem->>'status') not in ('SAFE','NORMAL','DANGER') then true
                   when jsonb_typeof(e.elem->'hearts') is distinct from 'number' then true
                   when (e.elem->>'hearts')::numeric is distinct from trunc((e.elem->>'hearts')::numeric) then true
                   when (e.elem->>'hearts')::numeric < 0 then true
                   when (e.elem->>'hearts')::numeric > 3 then true
                   when jsonb_typeof(e.elem->'is_infected') is distinct from 'boolean' then true
                   when jsonb_typeof(e.elem->'is_active') is distinct from 'boolean' then true
                   when jsonb_typeof(e.elem->'before') is distinct from 'object' then true
                   when not (e.elem->'before' ? 'status' and e.elem->'before' ? 'hearts' and e.elem->'before' ? 'is_infected' and e.elem->'before' ? 'is_active') then true
                   else false end
    ) then
        raise exception 'INVALID_PLAYER_UPDATE_PAYLOAD';
    end if;

    -- 6b. BEFORE-STATE TYPE/VALUE VALIDATION (point 5)
    if exists (
        select 1 from jsonb_to_recordset(p_player_updates) as x(player_id bigint, "before" jsonb)
        where case when jsonb_typeof(x."before"->'status') is distinct from 'string' then true
                   when (x."before"->>'status') not in ('SAFE','NORMAL','DANGER','ELIMINATED') then true
                   when jsonb_typeof(x."before"->'hearts') is distinct from 'number' then true
                   when (x."before"->>'hearts')::numeric is distinct from trunc((x."before"->>'hearts')::numeric) then true
                   when (x."before"->>'hearts')::numeric < 0 or (x."before"->>'hearts')::numeric > 3 then true
                   when jsonb_typeof(x."before"->'is_infected') is distinct from 'boolean' then true
                   when jsonb_typeof(x."before"->'is_active') is distinct from 'boolean' then true
                   else false end
    ) then
        raise exception 'INVALID_BEFORE_STATE';
    end if;

    -- 7. REFERENTIAL + BEFORE-STATE INTEGRITY
    perform 1 from public.players
     where id in (select player_a_id from public.matches where gameweek_id = p_gameweek_id
                  union select player_b_id from public.matches where gameweek_id = p_gameweek_id
                  union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id)
     order by id for update;

    select count(*) into v_match_count from public.matches where gameweek_id = p_gameweek_id;
    select count(*) into v_result_count from jsonb_to_recordset(p_results) as x(match_id bigint);
    if v_match_count = 0 or v_result_count <> v_match_count then
        raise exception 'RESULT_MATCH_COUNT_MISMATCH';
    end if;

    -- 7b. TIE-BREAK VALIDATION (point 4) — full rules from tournament rules
    if exists (
        select 1
          from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb)
          left join public.matches m on m.id = x.match_id and m.gameweek_id = p_gameweek_id
         where m.id is null
            or upper(m.status) is distinct from 'PENDING'
            or x.points_a is null or x.points_a < 0
            or x.points_b is null or x.points_b < 0
            or x.winner_id is null
            or x.winner_id not in (m.player_a_id, m.player_b_id)
            or x.winner_method is null
            or (x.points_a > x.points_b and x.winner_id is distinct from m.player_a_id)
            or (x.points_a > x.points_b and x.winner_method is distinct from 'FPL_POINTS')
            or (x.points_a > x.points_b and x.tiebreak is not null)
            or (x.points_b > x.points_a and x.winner_id is distinct from m.player_b_id)
            or (x.points_b > x.points_a and x.winner_method is distinct from 'FPL_POINTS')
            or (x.points_b > x.points_a and x.tiebreak is not null)
            or (x.points_a = x.points_b and x.winner_method not in ('VICE_CAPTAIN_POINTS','BENCH_POINTS'))
            or (x.points_a = x.points_b and x.tiebreak is null)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true else not (x.tiebreak ? 'winner' and x.tiebreak ? 'method' and x.tiebreak ? 'values') end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'winner') is distinct from 'number' then true else (x.tiebreak->>'winner')::numeric is distinct from x.winner_id::numeric end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'method') is distinct from 'string' then true else (x.tiebreak->>'method') is distinct from x.winner_method end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true else not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true when not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) then true when jsonb_typeof((x.tiebreak->'values')->(m.player_a_id::text)) is distinct from 'number' then true when jsonb_typeof((x.tiebreak->'values')->(m.player_b_id::text)) is distinct from 'number' then true when (x.tiebreak->'values'->>m.player_a_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_a_id::text)::numeric) then true when (x.tiebreak->'values'->>m.player_b_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_b_id::text)::numeric) then true else case when x.winner_id = m.player_a_id then (x.tiebreak->'values'->>m.player_a_id::text)::numeric <= (x.tiebreak->'values'->>m.player_b_id::text)::numeric else (x.tiebreak->'values'->>m.player_b_id::text)::numeric <= (x.tiebreak->'values'->>m.player_a_id::text)::numeric end end end)
    ) then
        raise exception 'INVALID_MATCH_RESULT';
    end if;

    if (select count(distinct match_id) from jsonb_to_recordset(p_results) as x(match_id bigint)) <> v_result_count then
        raise exception 'DUPLICATE_MATCH_RESULT';
    end if;

    select count(distinct participant_id) into v_expected_player_count
      from (select player_a_id as participant_id from public.matches where gameweek_id = p_gameweek_id
            union select player_b_id from public.matches where gameweek_id = p_gameweek_id
            union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id) participants;

    select count(*) into v_player_count
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint);
    if v_player_count <> v_expected_player_count then
        raise exception 'PLAYER_UPDATE_COUNT_MISMATCH';
    end if;
    if (select count(distinct player_id) from jsonb_to_recordset(p_player_updates) as x(player_id bigint)) <> v_player_count then
        raise exception 'DUPLICATE_PLAYER_UPDATE';
    end if;

    if exists (
        select 1
          from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb)
          left join public.players p on p.id = x.player_id
         where p.id is null
            or x."before" is null
            or (x."before"->>'status') is distinct from p.status
            or (x."before"->>'hearts')::numeric is distinct from p.hearts::numeric
            or (x."before"->>'is_infected')::boolean is distinct from p.is_infected
            or (x."before"->>'is_active')::boolean is distinct from p.is_active
    ) then
        raise exception 'PLAYER_STATE_CHANGED_SINCE_PREVIEW';
    end if;

    if exists (
        select 1 from (select player_a_id as participant_id from public.matches where gameweek_id = p_gameweek_id
                      union select player_b_id from public.matches where gameweek_id = p_gameweek_id
                      union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id) participants
        left join jsonb_to_recordset(p_player_updates) as x(player_id bigint) on x.player_id = participants.participant_id
        where x.player_id is null
    ) then
        raise exception 'PLAYER_UPDATE_COVERAGE_INCOMPLETE';
    end if;

    -- 8. APPLY CONFIRM (history + matches + players + gameweek COMPLETED)
    insert into public.player_gameweek_history (gameweek_id, player_id, status_before, status_after, hearts_before, hearts_after, infected_before, infected_after, active_before, active_after)
    select p_gameweek_id, x.player_id,
           upper(x."before"->>'status'),
           case when x.is_active then upper(x.status) else 'ELIMINATED' end,
           (x."before"->>'hearts')::integer, x.hearts,
           (x."before"->>'is_infected')::boolean, x.is_infected,
           (x."before"->>'is_active')::boolean, x.is_active
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb);
    get diagnostics v_history_count = row_count;
    if v_history_count <> v_player_count then raise exception 'HISTORY_WRITE_INCOMPLETE'; end if;

    update public.matches m
       set points_a = x.points_a, points_b = x.points_b, winner_id = x.winner_id,
           winner_method = x.winner_method, tiebreak = x.tiebreak, status = 'COMPLETED'
      from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb)
     where m.id = x.match_id and m.gameweek_id = p_gameweek_id;

    update public.players p
       set status = case when x.is_active then upper(x.status) else 'ELIMINATED' end,
           hearts = x.hearts, is_infected = x.is_infected, is_active = x.is_active
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb)
     where p.id = x.player_id;

    update public.gameweeks set status = 'COMPLETED'
     where id = p_gameweek_id and upper(status) is not distinct from 'PENDING';
    if not found then raise exception 'GAMEWEEK_CONFIRMATION_RACE'; end if;

    -- 9. NEXT GAMEWEEK + FIXTURES (atomic; GW14 never creates GW15)
    if v_gw_number < 14 then
        insert into public.gameweeks (gw_number, chapter, status)
        select v_gw_number + 1, v_gw_chapter, 'PENDING'
        where not exists (select 1 from public.gameweeks where gw_number = v_gw_number + 1)
        on conflict (gw_number) do nothing;

        select id into v_next_gw_id from public.gameweeks where gw_number = v_gw_number + 1;
        if v_next_gw_id is null then raise exception 'NEXT_GAMEWEEK_INCONSISTENT'; end if;

        -- SHARED FIXTURE VALIDATION (point 2): applies to BOTH new and existing.
        -- If fixtures already exist, validate coverage instead of skipping.
        if exists (select 1 from public.matches where gameweek_id = v_next_gw_id)
           or exists (select 1 from public.gameweek_byes where gameweek_id = v_next_gw_id) then
            -- validate EXISTING fixtures coverage
            lock table public.players in share mode;
            perform 1 from public.players where is_active = true and hearts > 0 order by id for update;
            select count(*) into v_active_count from public.players where is_active = true and hearts > 0;

            if exists (
                select 1 from (
                    select player_a_id as pid from public.matches where gameweek_id = v_next_gw_id
                    union all select player_b_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id
                ) p group by pid having count(*) > 1
            ) then
                raise exception 'PLAYER_IN_MULTIPLE_FIXTURES';
            end if;

            if (select count(distinct player_id) from (
                select player_a_id as player_id from public.matches where gameweek_id = v_next_gw_id
                union all select player_b_id from public.matches where gameweek_id = v_next_gw_id
                union all select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id
            ) covered) <> v_active_count then
                raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
            end if;
        else
            -- fixtures REQUIRED for GW < 14
            if p_fixtures is null then
                raise exception 'FIXTURES_REQUIRED: next gameweek fixtures must be supplied for GW < 14';
            end if;
            if jsonb_typeof(p_fixtures) is distinct from 'array' then
                raise exception 'INVALID_FIXTURE_PAYLOAD';
            end if;

            lock table public.players in share mode;
            perform 1 from public.players where is_active = true and hearts > 0 order by id for update;
            select count(*) into v_active_count from public.players where is_active = true and hearts > 0;
            select count(*) into v_fixture_count from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint);

            v_expected_fixtures := floor(v_active_count / 2.0)::integer;
            v_bye_count := case when p_bye_player_id is null then 0 else 1 end;
            if v_active_count < 2 or v_fixture_count <> v_expected_fixtures or v_bye_count <> (v_active_count % 2) then
                raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
            end if;

            if exists (
                select 1 from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                left join public.players a on a.id = x.player_a_id
                left join public.players b on b.id = x.player_b_id
                where x.player_a_id is null or x.player_b_id is null
                   or x.player_a_id = x.player_b_id
                   or a.id is null or b.id is null
                   or a.hearts is null or a.hearts <= 0
                   or b.hearts is null or b.hearts <= 0
                   or a.is_active is distinct from true
                   or b.is_active is distinct from true
            ) then
                raise exception 'FIXTURE_PLAYER_INVALID';
            end if;

            if exists (
                select 1 from (
                    select least(player_a_id, player_b_id) as lo, greatest(player_a_id, player_b_id) as hi
                      from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                ) n group by lo, hi having count(*) > 1
            ) then
                raise exception 'DUPLICATE_FIXTURE';
            end if;

            if exists (
                select 1 from (
                    select player_a_id as pid from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                    union all
                    select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                ) p group by pid having count(*) > 1
            ) then
                raise exception 'PLAYER_IN_MULTIPLE_FIXTURES';
            end if;

            if (select count(distinct player_id) from (
                select player_a_id as player_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                union all
                select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                union all
                select p_bye_player_id where p_bye_player_id is not null
            ) covered) <> v_active_count then
                raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
            end if;

            if p_bye_player_id is not null and not exists (
                select 1 from public.players where id = p_bye_player_id and is_active = true and hearts > 0
            ) then
                raise exception 'BYE_PLAYER_NOT_ACTIVE';
            end if;

            insert into public.matches (gameweek_id, player_a_id, player_b_id, status)
            select v_next_gw_id, x.player_a_id, x.player_b_id, 'PENDING'
              from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint);
            get diagnostics v_inserted_count = row_count;
            if v_inserted_count <> v_fixture_count then raise exception 'FIXTURE_INSERT_INCOMPLETE'; end if;

            if p_bye_player_id is not null then
                insert into public.gameweek_byes (gameweek_id, player_id) values (v_next_gw_id, p_bye_player_id);
            end if;
        end if;
    end if;

    return jsonb_build_object(
        'decision','APPLIED','gameweek_id',p_gameweek_id,
        'matches_completed',v_match_count,'players_updated',v_player_count,
        'history_rows_created',v_history_count,
        'next_gameweek_created', (v_gw_number < 14));
end;
$$;

revoke all on function public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint) from public;
revoke all on function public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint) from anon;
revoke all on function public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint) from authenticated;
grant execute on function public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint) to service_role;


-- =============================================================================
-- SECTION 4 — LEGACY confirm_gameweek_results (FULL updated definition, G4)
-- Inherited body from player_gameweek_history.sql L123-363, with the hold guard
-- inserted after the PENDING check. Tournament rules unchanged.
-- =============================================================================
create or replace function public.confirm_gameweek_results(
    p_gameweek_id bigint, p_results jsonb, p_player_updates jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
    v_gw_number integer;
    v_gw_chapter text;
    v_gameweek_status text;
    v_match_count integer;
    v_result_count integer;
    v_player_count integer;
    v_expected_player_count integer;
    v_history_count integer;
begin
    if jsonb_typeof(p_results) is distinct from 'array'
       or jsonb_typeof(p_player_updates) is distinct from 'array' then
        raise exception 'INVALID_CONFIRMATION_PAYLOAD';
    end if;

    select gw_number, chapter, upper(status) into v_gw_number, v_gw_chapter, v_gameweek_status
      from public.gameweeks where id = p_gameweek_id for update;
    if not found then raise exception 'GAMEWEEK_NOT_FOUND'; end if;
    if v_gw_number is null then raise exception 'GAMEWEEK_NUMBER_REQUIRED'; end if;
    if v_gameweek_status is distinct from 'PENDING' then raise exception 'GAMEWEEK_NOT_PENDING'; end if;

    -- HOLD GUARD (G4): block direct service_role calls before 24h elapse.
    perform public.assert_gameweek_hold_passed(p_gameweek_id);

    perform 1 from public.players
     where id in (select player_a_id from public.matches where gameweek_id = p_gameweek_id
                  union select player_b_id from public.matches where gameweek_id = p_gameweek_id
                  union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id)
     order by id for update;

    select count(*) into v_match_count from public.matches where gameweek_id = p_gameweek_id;
    select count(*) into v_result_count from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb);
    if v_match_count = 0 or v_result_count <> v_match_count then
        raise exception 'RESULT_MATCH_COUNT_MISMATCH';
    end if;

    if exists (
        select 1
          from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb)
          left join public.matches m on m.id = x.match_id and m.gameweek_id = p_gameweek_id
         where m.id is null
            or upper(m.status) is distinct from 'PENDING'
            or x.points_a is null or x.points_a < 0
            or x.points_b is null or x.points_b < 0
            or x.winner_id is null
            or x.winner_id not in (m.player_a_id, m.player_b_id)
            or x.winner_method is null
            or (x.points_a > x.points_b and x.winner_id is distinct from m.player_a_id)
            or (x.points_a > x.points_b and x.winner_method is distinct from 'FPL_POINTS')
            or (x.points_a > x.points_b and x.tiebreak is not null)
            or (x.points_b > x.points_a and x.winner_id is distinct from m.player_b_id)
            or (x.points_b > x.points_a and x.winner_method is distinct from 'FPL_POINTS')
            or (x.points_b > x.points_a and x.tiebreak is not null)
            or (x.points_a = x.points_b and x.winner_method not in ('VICE_CAPTAIN_POINTS','BENCH_POINTS'))
            or (x.points_a = x.points_b and x.tiebreak is null)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true else not (x.tiebreak ? 'winner' and x.tiebreak ? 'method' and x.tiebreak ? 'values') end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'winner') is distinct from 'number' then true else (x.tiebreak->>'winner')::numeric is distinct from x.winner_id::numeric end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'method') is distinct from 'string' then true else (x.tiebreak->>'method') is distinct from x.winner_method end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true else not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true when not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) then true when jsonb_typeof((x.tiebreak->'values')->(m.player_a_id::text)) is distinct from 'number' then true when jsonb_typeof((x.tiebreak->'values')->(m.player_b_id::text)) is distinct from 'number' then true when (x.tiebreak->'values'->>m.player_a_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_a_id::text)::numeric) then true when (x.tiebreak->'values'->>m.player_b_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_b_id::text)::numeric) then true else case when x.winner_id = m.player_a_id then (x.tiebreak->'values'->>m.player_a_id::text)::numeric <= (x.tiebreak->'values'->>m.player_b_id::text)::numeric else (x.tiebreak->'values'->>m.player_b_id::text)::numeric <= (x.tiebreak->'values'->>m.player_a_id::text)::numeric end end end)
    ) then
        raise exception 'INVALID_MATCH_RESULT';
    end if;

    if (select count(distinct match_id) from jsonb_to_recordset(p_results) as x(match_id bigint)) <> v_result_count then
        raise exception 'DUPLICATE_MATCH_RESULT';
    end if;

    select count(distinct participant_id) into v_expected_player_count
      from (select player_a_id as participant_id from public.matches where gameweek_id = p_gameweek_id
            union select player_b_id from public.matches where gameweek_id = p_gameweek_id
            union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id) participants;
    select count(*) into v_player_count
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb);
    if v_player_count <> v_expected_player_count then
        raise exception 'PLAYER_UPDATE_COUNT_MISMATCH';
    end if;
    if (select count(distinct player_id) from jsonb_to_recordset(p_player_updates) as x(player_id bigint)) <> v_player_count then
        raise exception 'DUPLICATE_PLAYER_UPDATE';
    end if;

    if exists (
        select 1
          from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb)
          left join public.players p on p.id = x.player_id
         where p.id is null
            or x.status is null or x.status not in ('SAFE','NORMAL','DANGER')
            or x.hearts is null or x.hearts < 0 or x.hearts > 3
            or x.is_infected is null or x.is_active is null
            or x."before" is null
            or jsonb_typeof(x."before") is distinct from 'object'
            or not (x."before" ? 'status' and x."before" ? 'hearts' and x."before" ? 'is_infected' and x."before" ? 'is_active')
            or case when jsonb_typeof(x."before"->'status') is distinct from 'string' then true
                   when (x."before"->>'status') not in ('SAFE','NORMAL','DANGER','ELIMINATED') then true
                   when (x."before"->>'status') is distinct from p.status then true
                   else false end
            or case when jsonb_typeof(x."before"->'hearts') is distinct from 'number' then true
                   when (x."before"->>'hearts')::numeric is distinct from trunc((x."before"->>'hearts')::numeric) then true
                   when (x."before"->>'hearts')::numeric < 0 or (x."before"->>'hearts')::numeric > 3 then true
                   when (x."before"->>'hearts')::numeric is distinct from p.hearts::numeric then true
                   else false end
            or case when jsonb_typeof(x."before"->'is_infected') is distinct from 'boolean' then true
                   when (x."before"->>'is_infected')::boolean is distinct from p.is_infected then true
                   else false end
            or case when jsonb_typeof(x."before"->'is_active') is distinct from 'boolean' then true
                   when (x."before"->>'is_active')::boolean is distinct from p.is_active then true
                   else false end
    ) then
        raise exception 'PLAYER_STATE_CHANGED_SINCE_PREVIEW';
    end if;

    if exists (
        select 1 from (select player_a_id as participant_id from public.matches where gameweek_id = p_gameweek_id
                      union select player_b_id from public.matches where gameweek_id = p_gameweek_id
                      union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id) participants
        left join jsonb_to_recordset(p_player_updates) as x(player_id bigint) on x.player_id = participants.participant_id
        where x.player_id is null
    ) then
        raise exception 'PLAYER_UPDATE_COVERAGE_INCOMPLETE';
    end if;

    insert into public.player_gameweek_history (gameweek_id, player_id, status_before, status_after, hearts_before, hearts_after, infected_before, infected_after, active_before, active_after)
    select p_gameweek_id, x.player_id,
           upper(x."before"->>'status'),
           case when x.is_active then upper(x.status) else 'ELIMINATED' end,
           (x."before"->>'hearts')::integer, x.hearts,
           (x."before"->>'is_infected')::boolean, x.is_infected,
           (x."before"->>'is_active')::boolean, x.is_active
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb);
    get diagnostics v_history_count = row_count;
    if v_history_count <> v_player_count then raise exception 'HISTORY_WRITE_INCOMPLETE'; end if;

    update public.matches m
       set points_a = x.points_a, points_b = x.points_b, winner_id = x.winner_id,
           winner_method = x.winner_method, tiebreak = x.tiebreak, status = 'COMPLETED'
      from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb)
     where m.id = x.match_id and m.gameweek_id = p_gameweek_id;

    update public.players p
       set status = case when x.is_active then upper(x.status) else 'ELIMINATED' end,
           hearts = x.hearts, is_infected = x.is_infected, is_active = x.is_active
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb)
     where p.id = x.player_id;

    update public.gameweeks set status = 'COMPLETED' where id = p_gameweek_id and upper(status) is not distinct from 'PENDING';
    if not found then raise exception 'GAMEWEEK_CONFIRMATION_RACE'; end if;

    if v_gw_number < 14 then
        insert into public.gameweeks (gw_number, chapter, status)
        select v_gw_number + 1, v_gw_chapter, 'PENDING'
        where not exists (select 1 from public.gameweeks where gw_number = v_gw_number + 1)
        on conflict (gw_number) do nothing;
        if exists (select 1 from public.gameweeks where gw_number = v_gw_number + 1
                   and (upper(status) is distinct from 'PENDING' or chapter is distinct from v_gw_chapter)) then
            raise exception 'NEXT_GAMEWEEK_INCONSISTENT';
        end if;
    end if;

    return jsonb_build_object('success', true, 'gameweek_id', p_gameweek_id, 'matches_completed', v_match_count, 'players_updated', v_player_count, 'history_rows_created', v_history_count);
end;
$$;

revoke all on function public.confirm_gameweek_results(bigint, jsonb, jsonb) from public;
revoke all on function public.confirm_gameweek_results(bigint, jsonb, jsonb) from anon;
revoke all on function public.confirm_gameweek_results(bigint, jsonb, jsonb) from authenticated;
grant execute on function public.confirm_gameweek_results(bigint, jsonb, jsonb) to service_role;


-- =============================================================================
-- SECTION 5 — LEGACY save_gameweek_fixtures (FULL updated definition, G4)
-- Inherited body from player_gameweek_history.sql L370-529, with the hold guard
-- checking the PREVIOUS gameweek's finalized_at (NOT merely status).
-- =============================================================================
create or replace function public.save_gameweek_fixtures(
    p_gameweek_id bigint, p_fixtures jsonb, p_bye_player_id bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
    v_gw_number integer;
    v_gw_chapter text;
    v_gw_status text;
    v_active_count integer;
    v_fixture_count integer;
    v_expected_fixtures integer;
    v_bye_count integer;
    v_inserted_count integer;
begin
    if jsonb_typeof(p_fixtures) is distinct from 'array' then
        raise exception 'INVALID_FIXTURE_PAYLOAD';
    end if;

    select gw_number, chapter, upper(status) into v_gw_number, v_gw_chapter, v_gw_status
      from public.gameweeks where id = p_gameweek_id for update;
    if not found then raise exception 'GAMEWEEK_NOT_FOUND'; end if;
    if v_gw_number is null then raise exception 'GAMEWEEK_NUMBER_REQUIRED'; end if;
    if v_gw_status is distinct from 'PENDING' then raise exception 'GAMEWEEK_NOT_PENDING'; end if;

    -- HOLD GUARD (G4, point 1): require previous gameweek's finalized_at + 24h.
    if not exists (
        select 1 from public.gameweeks prev
         where prev.gw_number = v_gw_number - 1
           and prev.finalized_at is not null
           and now() >= prev.finalized_at + interval '24 hours'
    ) then
        raise exception 'HOLD_ACTIVE: previous gameweek 24h hold not elapsed';
    end if;

    if exists (select 1 from public.matches where gameweek_id = p_gameweek_id)
       or exists (select 1 from public.gameweek_byes where gameweek_id = p_gameweek_id) then
        raise exception 'FIXTURES_ALREADY_EXIST';
    end if;

    lock table public.players in share mode;
    perform 1 from public.players where is_active = true and hearts > 0 order by id for update;
    select count(*) into v_active_count from public.players where is_active = true and hearts > 0;
    select count(*) into v_fixture_count from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint);

    v_expected_fixtures := floor(v_active_count / 2.0)::integer;
    v_bye_count := case when p_bye_player_id is null then 0 else 1 end;
    if v_active_count < 2 or v_fixture_count <> v_expected_fixtures or v_bye_count <> (v_active_count % 2) then
        raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
    end if;

    if exists (
        select 1 from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        left join public.players a on a.id = x.player_a_id
        left join public.players b on b.id = x.player_b_id
        where x.player_a_id is null or x.player_b_id is null
           or x.player_a_id = x.player_b_id
           or a.id is null or b.id is null
           or a.hearts is null or a.hearts <= 0
           or b.hearts is null or b.hearts <= 0
           or a.is_active is distinct from true
           or b.is_active is distinct from true
    ) then
        raise exception 'FIXTURE_PLAYER_INVALID';
    end if;

    if exists (
        select 1 from (
            select least(player_a_id, player_b_id) as lo, greatest(player_a_id, player_b_id) as hi
              from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        ) n group by lo, hi having count(*) > 1
    ) then
        raise exception 'DUPLICATE_FIXTURE';
    end if;

    if exists (
        select 1 from (
            select player_a_id as pid from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
            union all
            select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        ) p group by pid having count(*) > 1
    ) then
        raise exception 'PLAYER_IN_MULTIPLE_FIXTURES';
    end if;

    if (select count(distinct player_id) from (
        select player_a_id as player_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        union all
        select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        union all
        select p_bye_player_id where p_bye_player_id is not null
    ) covered) <> v_active_count then
        raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
    end if;

    if exists (
        select 1 from (
            select player_a_id as player_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
            union all
            select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
            union all
            select p_bye_player_id where p_bye_player_id is not null
        ) covered
        where covered.player_id not in (select id from public.players where is_active is true and hearts > 0)
    ) then
        raise exception 'INELIGIBLE_PLAYER_IN_FIXTURES';
    end if;

    if p_bye_player_id is not null and not exists (
        select 1 from public.players where id = p_bye_player_id and is_active is true and hearts > 0
    ) then
        raise exception 'BYE_PLAYER_NOT_ACTIVE';
    end if;

    if exists (
        select 1
          from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
          join public.matches old_match on old_match.gameweek_id <> p_gameweek_id
            and ((old_match.player_a_id = x.player_a_id and old_match.player_b_id = x.player_b_id)
              or (old_match.player_a_id = x.player_b_id and old_match.player_b_id = x.player_a_id))
          join public.gameweeks old_gw on old_gw.id = old_match.gameweek_id
         where old_gw.gw_number < v_gw_number
           and upper(trim(coalesce(old_gw.chapter,''))) = upper(trim(coalesce(v_gw_chapter,'')))
    ) then
        raise exception 'REMATCH_NOT_ALLOWED';
    end if;

    insert into public.matches (gameweek_id, player_a_id, player_b_id, status)
    select p_gameweek_id, x.player_a_id, x.player_b_id, 'PENDING'
      from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint);
    get diagnostics v_inserted_count = row_count;
    if v_inserted_count <> v_fixture_count then raise exception 'FIXTURE_INSERT_INCOMPLETE'; end if;

    if p_bye_player_id is not null then
        insert into public.gameweek_byes (gameweek_id, player_id) values (p_gameweek_id, p_bye_player_id);
    end if;

    return jsonb_build_object('success', true, 'gameweek_id', p_gameweek_id, 'matches_created', v_inserted_count, 'bye_player_id', p_bye_player_id);
end;
$$;

revoke all on function public.save_gameweek_fixtures(bigint, jsonb, bigint) from public;
revoke all on function public.save_gameweek_fixtures(bigint, jsonb, bigint) from anon;
revoke all on function public.save_gameweek_fixtures(bigint, jsonb, bigint) from authenticated;
grant execute on function public.save_gameweek_fixtures(bigint, jsonb, bigint) to service_role;


-- =============================================================================
-- SECTION 6 — SERVER-SIDE FPL MAPPING + PREVIEW TOKEN CONTRACT (points 1/3)
-- DESIGN ONLY (not SQL). Runs in the trusted server BEFORE apply_gameweek.
--
-- TRUST BOUNDARY (normative):
--   DB proves:  token == sha256(canonical jsonb of {gameweek_id, results,
--               player_updates, fpl_mapping, snapshot_meta}) — i.e. the payloads,
--               mapping, and snapshot metadata are EXACTLY what the server signed.
--   Server proves: fpl_mapping is SEMANTICALLY correct (not just unchanged).
--
-- FPL MAPPING VALIDATION (point 3) — not "file unchanged", but semantic proof:
--   validateFplMapping({ players, matches, byes, live, fplLinks }):
--   1. participants = active players in this GW's persisted fixtures/byes.
--   2. per participant player_id:
--        fplLinks[player_id] exists                  -> else FPL_MAPPING_MISSING
--        entry id is unique across participants       -> else FPL_MAPPING_DUPLICATE
--        live.players[entryId] exists, no error       -> else FPL_PLAYER_DATA_MISSING
--        entry id's points are finite numbers         -> else FPL_PLAYER_POINTS_INVALID
--   3. no unknown ids: every key in live.players maps back to a participant
--                                                     -> else FPL_PLAYER_UNKNOWN
--   4. coverage: distinct mapped participants == active roster size
--                                                     -> else FPL_COVERAGE_INCOMPLETE
--   This proves the mapping is correct for THIS gameweek's roster, not merely
--   that the file hash is stable. A stale-but-unchanged file with a wrong mapping
--   is caught by steps 2-4.
--
-- snapshot_meta (point 1): { final, data_checked, stale, updated_at } from live.
--   It is a real input to the token, so a preview built from different FPL
--   snapshot metadata cannot be applied.
--
-- preview_token = encode(digest(canonical_jsonb::text,'sha256'),'hex') where
--   canonical_jsonb = jsonb_build_object(
--       'gameweek_id', p_gameweek_id,
--       'results', p_results,
--       'player_updates', p_player_updates,
--       'fpl_mapping', p_fpl_mapping,
--       'snapshot_meta', p_snapshot_meta)
--   The server MUST use the SAME key order and values. The DB recomputes and
--   compares; mismatch -> PREVIEW_TOKEN_INVALID.
-- =============================================================================


-- =============================================================================
-- SECTION 7 — ATOMICITY & IDEMPOTENCY (point 6) — DESIGN NOTE
-- apply_gameweek is ONE transaction. Sections 8+9 (confirm + next GW + fixtures)
-- are in the same txn; any RAISE (FIXTURES_REQUIRED, FIXTURE_*, etc.) rolls back
-- ALL, so results are never applied without required fixtures, and players/hearts/
-- infection are never partially updated. FOR UPDATE on the gameweeks row +
-- players rows prevents interleaving. On rollback, status stays PENDING and
-- finalized_at is preserved; the next tick resumes from the same hold window.
-- Repeated tick after a lost response: if fixtures already exist, the SHARED
-- validation path (Section 9) verifies coverage and proceeds to APPLIED without
-- duplicate inserts (no partial/mismatched data).
-- LIMIT: FOR UPDATE serializes same-row ticks only; no cross-region lease (R5).
-- =============================================================================


-- =============================================================================
-- SECTION 8 — AUTOMATION RECOVERY (point 5) — DESIGN ONLY
-- Vercel Hobby daily cron + GitHub Actions hourly watchdog, both call apply_gameweek.
-- DB-side FOR UPDATE + status guard = fencing; loser gets ALREADY_APPLIED/IN_HOLD.
-- Retry: NOT_FINAL/IN_HOLD/DATA_NOT_READY/PREVIEW_TOKEN_INVALID are no-ops.
-- Crash: rollback leaves PENDING + finalized_at; next tick re-applies (no double
-- heart deduction, no duplicate history via unique(gameweek_id,player_id)).
-- LIMIT: FOR UPDATE does not survive a process crash mid-statement (txn rolled
-- back by Postgres = desired). No distributed lease; watchdog is the safety net.
-- =============================================================================


-- =============================================================================
-- SECTION 9 — REAL POSTGRESQL INTEGRATION TESTS (point 6) — DESIGN ONLY
-- Local fpl_test (127.0.0.1:5433) only. baseline.sql + roles.sql + this v4 draft.
--
-- T1 Concurrency: two psql sessions apply_gameweek(GW11) concurrently.
--    Expect: one APPLIED, one ALREADY_APPLIED; one history set; hearts once.
-- T2 Rollback: apply_gameweek(GW<14, fixtures=null) -> FIXTURES_REQUIRED.
--    Expect: ERROR, status PENDING, finalized_at unchanged, no writes.
-- T3 Duplicate: apply_gameweek twice -> APPLIED then ALREADY_APPLIED.
-- T4 24h boundary: finalized_at=now()-24h+1s -> IN_HOLD; =now()-24h -> APPLIED.
-- T5 Unstable FPL: final=false/data_checked=false/stale=true -> NOT_FINAL or
--    DATA_NOT_READY.
-- T6 GW14: seed GW14 PENDING; apply with valid results+fixtures -> APPLIED,
--    next_gameweek_created=false, NO GW15.
-- T7 Legacy bypass: confirm_gameweek_results / save_gameweek_fixtures before 24h
--    -> HOLD_ACTIVE / HOLD_NOT_STARTED; no writes.
-- T8 Existing fixtures: pre-seed next-GW fixtures; apply_gameweek -> validates
--    coverage and proceeds to APPLIED without duplicate inserts.
-- T9 Preview token: apply with wrong p_preview_token -> PREVIEW_TOKEN_INVALID.
-- =============================================================================
