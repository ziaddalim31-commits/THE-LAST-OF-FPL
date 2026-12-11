# Production Migration History Sync Notes

Created in P34 (owner-approved local-only synchronization). These files are
byte-identical copies of the historical TEST files in `supabase/test-migrations/`,
renamed to the exact version+name recorded in the Production project
(`xpaouenjkfdynjkhbsrb`) `supabase_migrations.schema_migrations` history.
The originals in `supabase/test-migrations/` are untouched and remain the
historical TEST record. No `migration repair` and no `db push` were run.

| Production file (this folder) | Original TEST file | SHA-256 |
|---|---|---|
| `20261210234619_chapter_iii_forest_foundation_v3.sql` | `20261208150146_chapter_iii_forest_foundation_v3_test.sql` | `E3F4386D7958CA193ED373A5FE9AEC23ECB32B95B49C37E7C70BC25755B14953` |
| `20261210234625_chapter_iii_forest_operations_v4.sql` | `20261208151911_chapter_iii_forest_operations_v4_test.sql` | `D941291ADAB9E3BEFA7DA214EBE4FA78F26ED7253166F18D1D0E29D7E4CD5E99` |
| `20261210234627_chapter_iii_forest_ranking_matchmaking_v1.sql` | `20261208152839_chapter_iii_forest_ranking_matchmaking_v1_test.sql` | `B1064239E111F8F2E590FAC9DA0370905D49F4261D78ABBF5974BDD4674DA5EB` |
| `20261210234629_revoke_forest_truncate_from_service_role.sql` | `20261208183927_revoke_forest_truncate_from_service_role.sql` | `CE6FBFEB839F666C864084D9D522B4AFDF36D370842A10F05A57353A629C7DB8` |
| `20261210234631_harden_forest_award_resource_idempotency.sql` | `20261208185503_harden_forest_award_resource_idempotency.sql` | `F11D1EBAEFBE80F24E39BA95A2A6485432DB27930D4F847B6D93D0AC013FC182` |
| `20261210234634_harden_h2h_idempotency.sql` | `20261209124534_harden_h2h_idempotency_test.sql` | `DDB419B633C778D3405D33F420DC2FFE9936369B8A8CBA4AE9EF9E4925090915` |
| `20261210234637_harden_forest_initialize_concurrency.sql` | `20261209130149_harden_forest_initialize_concurrency_test.sql` | `DADBCE045B2EF8662EA025CE8EFFD5D0EF3F8DB901A61AF001E024526E45BFF2` |
| `20261210234640_forest_multiple_challenges_per_gw.sql` | `20261209172000_forest_multiple_challenges_per_gw_test.sql` | `A158FCC60D439A7AF567FAC477EC2EF5C2B9976279F3B4236C03937AD08A5361` |
| `20261210234642_forest_challenge_bonus_rewards_and_catalog.sql` | `20261209182622_forest_challenge_bonus_rewards_and_catalog_test.sql` | `869C310F4E4581F5C14B02E86467890EC30F6D6DF719ED68F9282D54AE3AABA1` |

## Files intentionally NOT copied (excluded)

- `20261208151153_chapter_iii_forest_operations_v1_test.sql`,
  `20261208151628_chapter_iii_forest_operations_v2_test.sql`,
  `20261208151748_chapter_iii_forest_operations_v3_test.sql` —
  superseded drafts; Operations v4 replaced them and is the only
  operations migration in Production history.
- `20261208150500_forest_challenge_bonus_points_column_test.sql` —
  duplicates the `reward_bonus_points` column added by the recovered
  `…234642` migration (Production history). Do not apply alongside it.
- `20261210230000_forest_challenge_catalog_seed_test.sql` —
  its 12 INSERT rows are identical to those inside `…234642`;
  redundant after it, and applying it before would break `…234642`
  (unique violation on `challenge_code`).

## Usage warnings

- `supabase/.temp/linked-project.json` currently points to TEST
  (`ruzkvvrjvjakueskscak`). Never run `db push` while linked to TEST.
- Verify sync read-only only after explicitly linking Production:
  `supabase migration list` should show all 9 versions on both sides,
  with nothing pending. Do not use `migration repair` for this sync.
