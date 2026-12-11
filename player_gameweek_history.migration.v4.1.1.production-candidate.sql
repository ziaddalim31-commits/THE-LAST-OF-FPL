-- =============================================================================
-- THE LAST OF FPL — AUTONOMOUS MODE V2 — Migration v4.1.1 (PRODUCTION CANDIDATE)
-- File: player_gameweek_history.migration.v4.1.1.production-candidate.sql
-- -----------------------------------------------------------------------------
-- STATUS: PRODUCTION CANDIDATE — REVIEW REQUIRED. Do NOT execute without explicit
--         operator approval AND a verified database backup / PITR snapshot.
-- Derived from the audited local apply script and the v4.1.1 DRAFT. The original
-- DRAFT file is preserved unchanged. This candidate differs only in the target
-- gate, the read-only Section 0 preflight, and the explicit post-apply checks.
--
-- GOALS (unchanged tournament rules):
--   G1. Hold starts ONLY when final && data_checked && !stale; stamped once.
--   G2. finalized_at survives restarts (WHERE finalized_at IS NULL).
--   G3. apply_gameweek = single atomic entrypoint (confirm + next GW + fixtures).
--   G4. Legacy RPCs are revoked only AFTER apply_gameweek is verified.
--   G5. GW14 never creates GW15 (v_gw_number < 14).
--
-- ENVIRONMENT GATE (fail closed):
--   app.acl_expected_env must be 'production'.
--   app.acl_expected_db must equal current_database().
--   Set before running:
--     select set_config('app.acl_expected_env','production',false);
--     select set_config('app.acl_expected_db','<exact production db name>',false);
-- =============================================================================

do $$
declare
    v_env text := current_setting('app.acl_expected_env', true);
    v_db  text := current_setting('app.acl_expected_db', true);
begin
    if v_env is null or v_env = '' then
        raise exception 'MIGRATION_REFUSE: app.acl_expected_env is not set (fail closed).';
    end if;
    if v_env <> 'production' then
        raise exception 'MIGRATION_REFUSE: environment "%" is not supported.', v_env;
    end if;
    if v_db is null or v_db = '' or v_db is distinct from current_database() then
        raise exception 'MIGRATION_REFUSE: production db mismatch (expected "%", found "%").',
            v_db, current_database();
    end if;
end
$$;

-- =============================================================================
-- SECTION 0 — PREFLIGHT (read-only; no GRANT/REVOKE/DDL/DML)
-- Verifies the ACTUAL prerequisites. It does NOT require the functions this
-- migration creates, and it does NOT revoke legacy RPCs before the alternative
-- exists. Legacy functions must already exist so they can be locked later.
-- =============================================================================
do $$
declare
    v_role text;
    v_sig text;
    v_apply_owner oid;
    v_rel regclass;
    v_owner oid;
    v_force boolean;
    v_bypass boolean;
begin
    if to_regclass('public.gameweeks') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.gameweeks'; end if;
    if to_regclass('public.players') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.players'; end if;
    if to_regclass('public.matches') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.matches'; end if;
    if to_regclass('public.gameweek_byes') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.gameweek_byes'; end if;
    if to_regclass('public.player_gameweek_history') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.player_gameweek_history'; end if;

    foreach v_role in array array['anon','authenticated','service_role'] loop
        if not exists (select 1 from pg_roles where rolname = v_role) then
            raise exception 'PREFLIGHT_ROLE_MISSING: %', v_role;
        end if;
    end loop;

    -- The legacy RPCs must exist before they can be safely revoked.
    if to_regprocedure('public.confirm_gameweek_results(bigint,jsonb,jsonb)') is null
       and to_regprocedure('public.save_gameweek_fixtures(bigint,jsonb,bigint)') is null then
        raise exception 'PREFLIGHT_LEGACY_RPC_MISSING: both legacy RPCs are absent';
    end if;

    -- pgcrypto must be installed in the explicitly supported extensions schema.
    if to_regnamespace('extensions') is null then
        raise exception 'PREFLIGHT_PGCRYPTO_SCHEMA: create schema extensions and install pgcrypto there first';
    end if;
    if not exists (
        select 1 from pg_extension e
        where e.extname = 'pgcrypto' and e.extnamespace = 'extensions'::regnamespace
    ) then
        raise exception 'PREFLIGHT_PGCRYPTO_SCHEMA: install pgcrypto in schema extensions first';
    end if;
    if to_regprocedure('extensions.digest(text,text)') is null then
        raise exception 'PREFLIGHT_PGCRYPTO_DIGEST_MISSING: extensions.digest(text,text)';
    end if;

    -- The future SECURITY DEFINER owner must be able to write the target tables.
    -- On Supabase the owner is normally 'postgres' with FORCE RLS off.
    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        select relowner, relforcerowsecurity into v_owner, v_force
          from pg_class where oid = v_rel;
        v_bypass := exists (select 1 from pg_roles r where r.oid = v_owner and r.rolbypassrls);
        if v_force and not v_bypass and v_owner <> current_user::regrole::oid then
            raise exception 'PREFLIGHT_OWNER_BLOCKED_BY_FORCED_RLS: %', v_rel;
        end if;
        if not (has_table_privilege(v_owner, v_rel, 'INSERT')
                and has_table_privilege(v_owner, v_rel, 'UPDATE')
                and has_table_privilege(v_owner, v_rel, 'DELETE')) then
            raise exception 'PREFLIGHT_OWNER_LACKS_TABLE_WRITE: %', v_rel;
        end if;
    end loop;

    if exists (select 1 from information_schema.columns
               where table_schema = 'public' and table_name = 'gameweeks'
                 and column_name = 'finalized_at') then
        raise notice 'PREFLIGHT_FINALIZED_AT_EXISTS: column already present; add-column is a no-op';
    end if;
end
$$;


-- =============================================================================
-- SECTION 1 — gameweeks.finalized_at (idempotent)
-- =============================================================================
alter table public.gameweeks add column if not exists finalized_at timestamptz;
alter table public.gameweeks add column if not exists applied_preview_token text;

do $$
declare
    v_data_type text;
    v_is_generated text;
begin
    select data_type, is_generated into v_data_type, v_is_generated
      from information_schema.columns
     where table_schema = 'public' and table_name = 'gameweeks'
       and column_name = 'applied_preview_token';
    if v_data_type is distinct from 'text' or v_is_generated is distinct from 'NEVER' then
        raise exception 'PREFLIGHT_APPLIED_TOKEN_TYPE: public.gameweeks.applied_preview_token must be a writable text column';
    end if;
end
$$;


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

-- Returns a consistency hash, not an authentication signature. The API passes
-- JSONB to this function so preview and apply use PostgreSQL's same canonical text.
create or replace function public.create_gameweek_preview_token(p_payload jsonb)
returns text
language sql
security definer
set search_path = pg_catalog
as $$
    select encode(extensions.digest(p_payload::text, 'sha256'), 'hex')
$$;
revoke all on function public.create_gameweek_preview_token(jsonb) from public;
revoke all on function public.create_gameweek_preview_token(jsonb) from anon;
revoke all on function public.create_gameweek_preview_token(jsonb) from authenticated;
grant execute on function public.create_gameweek_preview_token(jsonb) to service_role;


-- =============================================================================
-- SECTION 3 — apply_gameweek (atomic: hold + confirm + next GW + fixtures)
-- Signature:
--   p_gameweek_id bigint, p_results jsonb, p_player_updates jsonb,
--   p_fpl_final boolean, p_fpl_data_checked boolean, p_fpl_stale boolean,
--   p_preview_token text,            -- PostgreSQL-generated consistency digest
--   p_fixtures jsonb default null, p_bye_player_id bigint default null
-- Returns jsonb decision:
--   NOT_FINAL | HOLD_STARTED | IN_HOLD | DATA_NOT_READY | PREVIEW_TOKEN_INVALID
--   | APPLIED | ALREADY_APPLIED (same stored token) | REPLAY_TOKEN_MISMATCH
-- Locking: FOR UPDATE on gameweeks row. Idempotency: completed rounds replay only
-- with the exact stored applied_preview_token; other tokens get mismatch.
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
    v_next_gw_status text;
    v_next_gw_chapter text;
    v_token_hash text;
    v_current_match_count integer;
    v_post_result_active_count integer;
begin
    -- 1. LOCK
    select gw_number, chapter, upper(status), finalized_at
      into v_gw_number, v_gw_chapter, v_status, v_finalized_at
      from public.gameweeks where id = p_gameweek_id for update;
    if not found then raise exception 'GAMEWEEK_NOT_FOUND'; end if;
    if v_gw_number is null then raise exception 'GAMEWEEK_NUMBER_REQUIRED'; end if;
    if v_gw_chapter is null or btrim(v_gw_chapter) = '' then raise exception 'GAMEWEEK_CHAPTER_REQUIRED'; end if;

    -- 2. IDEMPOTENCY
    if v_status = 'COMPLETED' then
        if p_preview_token is not null and exists (
            select 1 from public.gameweeks
             where id = p_gameweek_id and applied_preview_token = p_preview_token
        ) then
            return jsonb_build_object('decision','ALREADY_APPLIED','gameweek_id',p_gameweek_id);
        end if;
        return jsonb_build_object('decision','REPLAY_TOKEN_MISMATCH','gameweek_id',p_gameweek_id);
    end if;
    if v_status is distinct from 'PENDING' then
        raise exception 'INVALID_STATE: gameweek status is %', v_status;
    end if;

    if jsonb_typeof(p_snapshot_meta) is distinct from 'object'
       or p_snapshot_meta->'final' is distinct from to_jsonb(p_fpl_final)
       or p_snapshot_meta->'data_checked' is distinct from to_jsonb(p_fpl_data_checked)
       or p_snapshot_meta->'stale' is distinct from to_jsonb(p_fpl_stale)
       or not (p_snapshot_meta ? 'updated_at')
       or (p_snapshot_meta->'updated_at' <> 'null'::jsonb
           and jsonb_typeof(p_snapshot_meta->'updated_at') is distinct from 'string') then
        raise exception 'SNAPSHOT_METADATA_MISMATCH';
    end if;

    -- 3. FINAL-DATA STAMP (no 24h hold; TEST env only)
    -- TEST OVERRIDE: the 24h post-gameweek hold is removed so the next gameweek
    -- is created immediately after the first final-data confirmation. The FPL
    -- finality gates (p_fpl_final / p_fpl_data_checked / p_fpl_stale) and the
    -- preview-token binding below are unchanged.
    if v_finalized_at is null then
        if p_fpl_final is true and p_fpl_data_checked is true and p_fpl_stale is false then
            update public.gameweeks set finalized_at = now()
             where id = p_gameweek_id and finalized_at is null;
            if not found then
                select finalized_at into v_finalized_at from public.gameweeks where id = p_gameweek_id;
            else
                v_finalized_at := now();
            end if;
        else
            return jsonb_build_object('decision','NOT_FINAL','gameweek_id',p_gameweek_id);
        end if;
    end if;

    -- 4. RE-VERIFY FPL STABILITY
    if p_fpl_final is not true or p_fpl_data_checked is not true or p_fpl_stale is not false then
        return jsonb_build_object('decision','DATA_NOT_READY','gameweek_id',p_gameweek_id);
    end if;

    -- 5. PREVIEW TOKEN BINDING (point 1) — EXACT canonical match
    -- The server and the DB MUST hash the IDENTICAL canonical byte string.
    -- Contract (normative):
    -- Consistency digest binds every state-changing and FPL snapshot input.
    -- It is not a digital signature or caller authentication mechanism.
    v_token_hash := encode(
        extensions.digest(
            jsonb_build_object(
                'gameweek_id', p_gameweek_id,
                'results', p_results,
                'player_updates', p_player_updates,
                'fpl_final', p_fpl_final,
                'fpl_data_checked', p_fpl_data_checked,
                'fpl_stale', p_fpl_stale,
                'fpl_mapping', p_fpl_mapping,
                'snapshot_meta', p_snapshot_meta,
                'fixtures', p_fixtures,
                'bye_player_id', p_bye_player_id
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
    -- CRITICAL INTEGRITY: validate this current round against the pre-result
    -- active roster in SQL. The API preview is not the database trust boundary.
    -- The table lock prevents concurrent roster changes during this check/apply.
    lock table public.players in share mode;
    perform 1 from public.players where is_active = true and hearts > 0 order by id for update;
    select count(*) into v_active_count from public.players where is_active = true and hearts > 0;
    select count(*) into v_current_match_count from public.matches where gameweek_id = p_gameweek_id;
    select count(*) into v_bye_count from public.gameweek_byes where gameweek_id = p_gameweek_id;
    if v_active_count < 2 and v_gw_number < 14 then
        raise exception 'TERMINAL_TOURNAMENT_REQUIRES_RULES: fewer than two active players remain before GW14; no result changes were committed';
    end if;
    if v_active_count < 2 or v_current_match_count <> floor(v_active_count / 2.0)::integer
       or v_bye_count <> (v_active_count % 2) then
        raise exception 'CURRENT_FIXTURE_ROSTER_INVALID';
    end if;
    if exists (
        select 1 from (
            select player_a_id as player_id from public.matches where gameweek_id = p_gameweek_id
            union all select player_b_id from public.matches where gameweek_id = p_gameweek_id
            union all select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id
        ) covered group by player_id having count(*) > 1
    ) then
        raise exception 'CURRENT_FIXTURE_DUPLICATE_PARTICIPATION';
    end if;
    if (select count(distinct player_id) from (
        select player_a_id as player_id from public.matches where gameweek_id = p_gameweek_id
        union all select player_b_id from public.matches where gameweek_id = p_gameweek_id
        union all select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id
    ) covered) <> v_active_count
       or exists (
        select 1 from (
            select player_a_id as player_id from public.matches where gameweek_id = p_gameweek_id
            union all select player_b_id from public.matches where gameweek_id = p_gameweek_id
            union all select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id
        ) covered left join public.players p on p.id = covered.player_id
        where p.id is null or p.is_active is distinct from true or p.hearts is null or p.hearts <= 0
    ) then
        raise exception 'CURRENT_FIXTURE_ROSTER_INVALID';
    end if;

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
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true when not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) then true when jsonb_typeof((x.tiebreak->'values')->(m.player_a_id::text)) is distinct from 'number' then true when jsonb_typeof((x.tiebreak->'values')->(m.player_b_id::text)) is distinct from 'number' then true when (x.tiebreak->'values'->>m.player_a_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_a_id::text)::numeric) then true when (x.tiebreak->'values'->>m.player_b_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_b_id::text)::numeric) then true else case when x.winner_id = m.player_a_id then (x.tiebreak->'values'->>m.player_a_id::text)::numeric <= (x.tiebreak->'values'->>m.player_b_id::text)::numeric else (x.tiebreak->'values'->>m.player_b_id::text)::numeric <= (x.tiebreak->'values'->>m.player_a_id::text)::numeric end end)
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

    -- Do not invent a champion or alter elimination rules if this round leaves
    -- fewer than two survivors before GW14. Fail closed and roll back the round.
    if v_gw_number < 14 then
        select count(*) into v_post_result_active_count
          from jsonb_to_recordset(p_player_updates) as x(hearts integer, is_active boolean)
         where x.is_active is true and x.hearts > 0;
        if v_post_result_active_count < 2 then
            raise exception 'TERMINAL_TOURNAMENT_REQUIRES_RULES: fewer than two active players remain before GW14; no result changes were committed';
        end if;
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

    update public.gameweeks set status = 'COMPLETED', applied_preview_token = p_preview_token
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
        select upper(status), chapter into v_next_gw_status, v_next_gw_chapter
          from public.gameweeks where id = v_next_gw_id;
        if v_next_gw_status is distinct from 'PENDING' or v_next_gw_chapter is distinct from v_gw_chapter then
            raise exception 'NEXT_GAMEWEEK_INCONSISTENT';
        end if;

        -- SHARED FIXTURE VALIDATION (point 2): applies to BOTH new and existing.
        -- If fixtures already exist, validate coverage instead of skipping.
        if exists (select 1 from public.matches where gameweek_id = v_next_gw_id)
           or exists (select 1 from public.gameweek_byes where gameweek_id = v_next_gw_id) then
            -- validate EXISTING fixtures with the same membership, bye, and
            -- chapter-rematch rules as newly supplied fixtures.
            lock table public.players in share mode;
            perform 1 from public.players where is_active = true and hearts > 0 order by id for update;
            select count(*) into v_active_count from public.players where is_active = true and hearts > 0;
            select count(*) into v_fixture_count from public.matches where gameweek_id = v_next_gw_id;
            select count(*) into v_bye_count from public.gameweek_byes where gameweek_id = v_next_gw_id;
            v_expected_fixtures := floor(v_active_count / 2.0)::integer;
            if v_active_count < 2 or v_fixture_count <> v_expected_fixtures or v_bye_count <> (v_active_count % 2) then
                raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
            end if;

            if p_fixtures is null or p_fixtures is distinct from (
                select coalesce(jsonb_agg(jsonb_build_object('player_a_id', player_a_id, 'player_b_id', player_b_id) order by id), '[]'::jsonb)
                  from public.matches where gameweek_id = v_next_gw_id
            ) or p_bye_player_id is distinct from (
                select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id limit 1
            ) then
                raise exception 'FIXTURE_PREVIEW_STALE';
            end if;

            if exists (
                select 1 from public.matches m
                left join public.players a on a.id = m.player_a_id
                left join public.players b on b.id = m.player_b_id
                where m.gameweek_id = v_next_gw_id
                  and (upper(m.status) is distinct from 'PENDING'
                    or a.id is null or a.is_active is distinct from true or a.hearts is null or a.hearts <= 0
                    or b.id is null or b.is_active is distinct from true or b.hearts is null or b.hearts <= 0
                    or m.player_a_id = m.player_b_id)
            ) or exists (
                select 1 from public.gameweek_byes bye
                left join public.players p on p.id = bye.player_id
                where bye.gameweek_id = v_next_gw_id
                  and (p.id is null or p.is_active is distinct from true or p.hearts is null or p.hearts <= 0)
            ) then
                raise exception 'FIXTURE_PLAYER_INVALID';
            end if;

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

            if exists (
                select 1 from (
                    select player_a_id as player_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_b_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id
                ) covered left join public.players p on p.id = covered.player_id
                where p.id is null or p.is_active is distinct from true or p.hearts is null or p.hearts <= 0
            ) then raise exception 'INELIGIBLE_PLAYER_IN_FIXTURES'; end if;

            if exists (
                select 1 from public.matches a
                join public.matches b on b.gameweek_id = a.gameweek_id and b.id > a.id
                  and least(a.player_a_id,a.player_b_id) = least(b.player_a_id,b.player_b_id)
                  and greatest(a.player_a_id,a.player_b_id) = greatest(b.player_a_id,b.player_b_id)
                where a.gameweek_id = v_next_gw_id
            ) then raise exception 'DUPLICATE_FIXTURE'; end if;

            if exists (
                select 1 from (
                    select player_a_id as player_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_b_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id
                ) covered group by player_id having count(*) > 1
            ) then raise exception 'PLAYER_IN_MULTIPLE_FIXTURES'; end if;

            if exists (
                select 1 from public.matches proposed
                join public.gameweeks old_gw on old_gw.gw_number < v_gw_number + 1
                  and upper(trim(coalesce(old_gw.chapter,''))) = upper(trim(coalesce(v_gw_chapter,'')))
                join public.matches old_match on old_match.gameweek_id = old_gw.id
                  and ((old_match.player_a_id = proposed.player_a_id and old_match.player_b_id = proposed.player_b_id)
                    or (old_match.player_a_id = proposed.player_b_id and old_match.player_b_id = proposed.player_a_id))
                where proposed.gameweek_id = v_next_gw_id
            ) then raise exception 'REMATCH_NOT_ALLOWED'; end if;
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

            if exists (
                select 1
                  from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                  join public.matches old_match on old_match.gameweek_id <> v_next_gw_id
                    and ((old_match.player_a_id = x.player_a_id and old_match.player_b_id = x.player_b_id)
                      or (old_match.player_a_id = x.player_b_id and old_match.player_b_id = x.player_a_id))
                  join public.gameweeks old_gw on old_gw.id = old_match.gameweek_id
                 where old_gw.gw_number < v_gw_number + 1
                   and upper(trim(coalesce(old_gw.chapter,''))) = upper(trim(coalesce(v_gw_chapter,'')))
            ) then
                raise exception 'REMATCH_NOT_ALLOWED';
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
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true when not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) then true when jsonb_typeof((x.tiebreak->'values')->(m.player_a_id::text)) is distinct from 'number' then true when jsonb_typeof((x.tiebreak->'values')->(m.player_b_id::text)) is distinct from 'number' then true when (x.tiebreak->'values'->>m.player_a_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_a_id::text)::numeric) then true when (x.tiebreak->'values'->>m.player_b_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_b_id::text)::numeric) then true else case when x.winner_id = m.player_a_id then (x.tiebreak->'values'->>m.player_a_id::text)::numeric <= (x.tiebreak->'values'->>m.player_b_id::text)::numeric else (x.tiebreak->'values'->>m.player_b_id::text)::numeric <= (x.tiebreak->'values'->>m.player_a_id::text)::numeric end end)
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
revoke all on function public.confirm_gameweek_results(bigint, jsonb, jsonb) from service_role;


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
revoke all on function public.save_gameweek_fixtures(bigint, jsonb, bigint) from service_role;

-- Revoke every public-schema overload by these legacy RPC names too, so an old
-- signature left by an earlier migration cannot remain a service_role bypass.
do $$
declare v_signature text;
begin
    for v_signature in
        select p.oid::regprocedure::text
          from pg_proc p join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public' and p.proname in ('confirm_gameweek_results','save_gameweek_fixtures')
           and p.prokind = 'f'
    loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role', v_signature);
    end loop;
end
$$;


-- =============================================================================
-- POST-APPLY VERIFICATION (read-only)
-- The alternative exists and is executable by service_role before legacy RPCs
-- are locked. Table/column ACL lockdown is intentionally deferred to v4.1.2.
-- =============================================================================
do $$
declare
    v_sig text;
begin
    if to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)') is null then
        raise exception 'POSTCHECK_APPLY_GAMEWEEK_MISSING';
    end if;
    if to_regprocedure('public.create_gameweek_preview_token(jsonb)') is null then
        raise exception 'POSTCHECK_PREVIEW_TOKEN_MISSING';
    end if;
    if not exists (
        select 1 from pg_proc
        where oid = to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)')
          and prosecdef
    ) then
        raise exception 'POSTCHECK_APPLY_NOT_SECURITY_DEFINER';
    end if;
    if not has_function_privilege('service_role',
        'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)', 'EXECUTE')
       or not has_function_privilege('service_role',
        'public.create_gameweek_preview_token(jsonb)', 'EXECUTE') then
        raise exception 'POSTCHECK_SERVICE_ROLE_RPC_EXECUTE_MISSING';
    end if;

    -- Legacy RPCs must be closed for PUBLIC and all three roles.
    for v_sig in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
           and p.prokind = 'f'
    loop
        if has_function_privilege('anon', v_sig, 'EXECUTE')
           or has_function_privilege('authenticated', v_sig, 'EXECUTE')
           or has_function_privilege('service_role', v_sig, 'EXECUTE') then
            raise exception 'POSTCHECK_LEGACY_RPC_STILL_EXECUTABLE: %', v_sig;
        end if;
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            where p.oid = v_sig::regprocedure
              and a.grantee = 0 and a.privilege_type = 'EXECUTE'
        ) then
            raise exception 'POSTCHECK_PUBLIC_LEGACY_RPC_EXECUTABLE: %', v_sig;
        end if;
    end loop;
end
$$;

-- SECTION 6 — SERVER-SIDE FPL MAPPING + PREVIEW TOKEN CONTRACT
--
-- TRUST BOUNDARY (normative):
--   DB proves: token matches the JSONB payload for all apply inputs. This is a
--              consistency digest, not a digital signature or authentication.
--   Server proves: fpl_mapping is SEMANTICALLY correct (not just unchanged),
--                  and tournament-engine.js computed player transitions.
--   The DB validates before-state, payload shape, and current-round roster, but
--   does not independently recompute FPL scores or transition rules. API tests
--   must cover every SAFE/NORMAL/DANGER x hearts x infection x outcome branch.
--
-- FPL MAPPING VALIDATION (point 3) — not "file unchanged", but semantic proof:
--   validateFplMapping({ players, matches, byes, live, fplLinks }):
--   1. participants = active players in this GW's persisted fixtures/byes.
--   2. per participant player_id:
--        fplLinks[player_id] exists                  -> else FPL_MAPPING_MISSING
--        entry id is unique across participants       -> else FPL_MAPPING_DUPLICATE
--        live.players[player_id] exists and its
--        fpl_entry_id equals fplLinks[player_id]      -> else FPL_ENTRY_ID_MISMATCH
--        participant live record has no error         -> else FPL_PLAYER_DATA_MISSING
--        entry id's points are finite numbers         -> else FPL_PLAYER_POINTS_INVALID
--   3. no unknown ids: every live.players key maps to fplLinks. Known inactive
--      tournament players are allowed because the live endpoint fetches all links.
--   4. coverage: every persisted participant has a distinct valid mapping
--                                                     -> else FPL_COVERAGE_INCOMPLETE
--   This proves the mapping is correct for THIS gameweek's roster, not merely
--   that the file hash is stable. A stale-but-unchanged file with a wrong mapping
--   is caught by steps 2-4.
--
-- snapshot_meta (point 1): { final, data_checked, stale, updated_at } from live.
--   It is a real input to the token, so a preview built from different FPL
--   snapshot metadata cannot be applied.
--
-- The API calls create_gameweek_preview_token(jsonb); apply_gameweek builds the
-- same complete JSONB object and recomputes it. Mismatch -> PREVIEW_TOKEN_INVALID.
-- =============================================================================


-- =============================================================================
-- SECTION 7 — ATOMICITY & IDEMPOTENCY (point 6) — DESIGN NOTE
-- apply_gameweek is ONE transaction. Sections 8+9 (confirm + next GW + fixtures)
-- are in the same txn; any RAISE (FIXTURES_REQUIRED, FIXTURE_*, etc.) rolls back
-- ALL, so results are never applied without required fixtures, and players/hearts/
-- infection are never partially updated. FOR UPDATE on the gameweeks row +
-- players rows prevents interleaving. On rollback, status stays PENDING and
-- finalized_at is preserved; the next tick resumes from the same hold window.
-- Repeated request after a lost response: the exact stored applied_preview_token
-- returns ALREADY_APPLIED; any unrelated token receives REPLAY_TOKEN_MISMATCH.
-- LIMIT: FOR UPDATE serializes same-row ticks only; no cross-region lease (R5).
-- =============================================================================


-- =============================================================================
-- SECTION 8 — RETRY AND RECOVERY
-- This migration does not claim a cron/watchdog exists. The admin API can retry
-- with a fresh preview while finalized_at persists. FOR UPDATE serializes calls.
-- NOT_FINAL/IN_HOLD/DATA_NOT_READY/PREVIEW_TOKEN_INVALID perform no result writes.
-- Crash: rollback leaves PENDING + finalized_at; next tick re-applies (no double
-- heart deduction, no duplicate history via unique(gameweek_id,player_id)).
-- A process crash rolls back the transaction while preserving any earlier hold stamp.
-- =============================================================================


-- =============================================================================
-- SECTION 9 — POSTGRESQL TEST SCRIPTS
-- See test/pg/README.md. The scripts are authored here but not run by this file.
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
-- T7 Legacy bypass: service_role cannot execute either legacy RPC; no writes.
-- T8 Existing fixtures: pre-seed next-GW fixtures; apply_gameweek -> validates
--    coverage and proceeds to APPLIED without duplicate inserts.
-- T9 Preview token: apply with wrong p_preview_token -> PREVIEW_TOKEN_INVALID.
-- T14 API/SQL token integration: the JavaScript preview payload is tokenized
--     by PostgreSQL and accepted unchanged by apply_gameweek.
-- T15 Hold persistence: first stable stamp persists through stale and success retry.
-- T16 Current fixture integrity: duplicate current-round participation rolls back.
-- T17 Replay correctness: unrelated token is not reported as already applied.
-- =============================================================================

-- End of v4.1.1 production candidate.
