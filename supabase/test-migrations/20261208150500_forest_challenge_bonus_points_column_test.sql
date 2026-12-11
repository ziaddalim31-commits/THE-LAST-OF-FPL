-- Chapter III Forest: add reward_bonus_points to the challenge catalog.
-- Discovered in P32: the TEST database has this column (added out-of-band),
-- but no repository migration created it. This standalone migration makes
-- the schema reproducible: the catalog seed (20261210230000) and the admin
-- challenges API both reference reward_bonus_points.
--
-- Idempotent (IF NOT EXISTS) and non-destructive: no data changes, no
-- constraint/table/RPC/trigger/policy changes. Apply immediately after
-- the foundation migration and before operations/seed migrations.

alter table public.forest_challenges
add column if not exists reward_bonus_points smallint not null default 0;
