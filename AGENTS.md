# AGENTS.md

This file provides guidance to AI agents when working with code in this repository.

## Project Overview

PhoenixKitStats — a PhoenixKit plugin module for collecting and charting
time-series stats from external data sources. An admin creates a **stats
group** (e.g. `"server1"`); each group gets its own
[Barograph](https://hex.pm/packages/barograph) database (a single SQLite file)
and a dedicated Graphite plaintext TCP port. Whatever collector process runs
on that source writes `metric value timestamp` lines to the port; the admin
picks a metric on the group's page and gets a live SVG chart.

## Common Commands

```bash
mix deps.get                # Install dependencies
mix test.setup              # createdb (schema applied by test_helper.exs)
mix test                    # Run all tests
mix test test/groups_test.exs
mix format                  # Format code
mix credo --strict          # Lint / code quality
mix dialyzer                # Static type checking
mix precommit               # compile + format + credo --strict + dialyzer
```

## Dependencies

This is a **library** (not a standalone Phoenix app) — no `config/` endpoint
or router of its own.

- `phoenix_kit` (`>= 3.13.0 and < 4.0.0`) — Module behaviour, Settings, RepoHelper, Activity, Dashboard tabs
- `phoenix_live_view` — admin LiveViews
- `barograph` (`~> 0.2`) — time-series storage/query/SVG chart engine
- `thousand_island` (`~> 1.5`) — Graphite TCP listener transport (required here, not optional — the Graphite ingest path is core to v1)

## Local cross-repo development

`phoenix_kit` and `barograph` resolve from Hex by default. Export
`<APP>_PATH` to swap either for a local `path:` + `override: true` dep at
resolve time:

```bash
PHOENIX_KIT_PATH=../phoenix_kit BAROGRAPH_PATH=../beamlab_barograph mix test
```

Unset = the published pin, so `mix hex.publish` and CI are unaffected.
Implemented via `pk_dep/3` in `mix.exs` — never hand-edit a path dep in.

## Architecture

### Data model

`phoenix_kit_stats_groups` (Postgres, host app's DB) stores group *metadata*
only: `name`, `key` (slug — also the `.bg` filename), `status`
(`"active"`/`"paused"`), `port` (the group's Graphite TCP port), `template`
(optional dot-path label-extraction template), `description`, `settings`.
Created via `PhoenixKitStats.Migrations.Schema`, a self-contained versioned
migration coordinator (`migration_module/0` on `PhoenixKitStats`) picked up by
`mix phoenix_kit.update` — **not** part of core `phoenix_kit`'s own migration
chain, no core PR needed. Reference: `PhoenixKit.Modules.Legal.Migrations.ConsentLogs`
in `phoenix_kit_legal`.

Actual metric *data* lives entirely in each group's own Barograph SQLite file
(`<data_dir>/<key>.bg`) — never in Postgres.

### Process layer

`PhoenixKitStats.DatabaseManager` is a `GenServer` supervised via
`children/0` (picked up by `PhoenixKit.ModuleRegistry.static_children/0` —
no host-app supervision tree changes needed). It owns every active group's
open Barograph database + Graphite listener:

- boots by opening every `status: "active"` group (`handle_continue/2` defers
  the Repo-dependent scan until after supervisor init; a single group's
  port-bind failure is logged and skipped, never crashes app boot)
- `open_group/1` / `close_group/1` are called at runtime by
  `PhoenixKitStats.Groups` on create/update/pause/resume/delete — no app
  restart is ever required
- `get_db/1` hands the open Barograph handle to `PhoenixKitStats.Metrics` for
  querying/charting

### Contexts

- `PhoenixKitStats.Groups` — group metadata CRUD + activity logging (mirrors
  `phoenix_kit_locations`'s `Locations` context shape: private `repo/0`,
  `opts \\ []` threaded to `PhoenixKit.Activity.log/1`, rescue-wrapped
  logging that never crashes the primary operation)
- `PhoenixKitStats.Metrics` — thin wrapper around `Barograph.query/3`,
  `Barograph.sql/3` (metric-name discovery — Barograph has no dedicated API
  for this, it's the intended use of its "raw SQL, never second-class"
  guarantee against `bg_series`), and `Barograph.Barogram.svg/2`
- `PhoenixKitStats.Errors` — atom→gettext dispatcher, same shape as
  `phoenix_kit_locations/lib/phoenix_kit_locations/errors.ex`

### Known trade-off: no ingest authentication

Graphite's plaintext protocol has no built-in auth. Each group's collector
port is a bare TCP listener — access control is the host's responsibility
(firewall/VPN/bind address), not something this module enforces. This is
inherent to the chosen protocol, not an oversight — see the "Security note"
in README.md.

## Critical Conventions

- **Module key**: `"stats"`, consistent across all callbacks
- **Tab IDs**: prefixed `:admin_stats`
- **URL paths**: `stats/groups`, `stats/groups/new`, `stats/groups/:uuid/edit`,
  `stats/groups/:uuid` — static `/new` listed before the `:uuid` wildcard
  tabs in `admin_tabs/0` since PhoenixKit generates routes in list order
- **Navigation**: always via `PhoenixKitStats.Paths`, never relative paths
- **`enabled?/0`**: must rescue errors and return `false` as fallback
- **LiveViews**: use `use PhoenixKitWeb, :live_view` (imports `<.input>`,
  `<.select>`, `<.textarea>`, `<.simple_form>`, `<.icon>`, etc.) — but it does
  **not** auto-import the bare `gettext/1` macro; call
  `Gettext.gettext(PhoenixKitWeb.Gettext, "...")` explicitly (matches
  `phoenix_kit_hello_world`'s demonstrated convention — verified by grepping
  its LiveViews, which never use a bare `gettext(...)` call despite using the
  same `use PhoenixKitWeb, :live_view` macro)
- **Ecto schemas**: UUIDv7 PK named `uuid`, `use PhoenixKit.SchemaPrefix`
  right after `use Ecto.Schema`, `timestamps(type: :utc_datetime)`, table
  prefixed `phoenix_kit_stats_`

## Testing

Module owns its own test database (`phoenix_kit_stats_test`). Core tables
come from `PhoenixKit.Migration.ensure_current/2`; this module's own
`phoenix_kit_stats_groups` table is applied via
`Ecto.Migrator.run(Repo, [{1, PhoenixKitStats.Test.SchemaMigration}], :up, all: true)`
in `test/test_helper.exs` — `PhoenixKitStats.Migrations.Schema.up/1` uses
`Ecto.Migration`'s `execute/1`, which only works inside an active
`Ecto.Migration.Runner`, so it can't be called as a bare function; the
`SchemaMigration` wrapper (`test/support/schema_migration.ex`) is exactly what
`mix phoenix_kit.update` would generate as a real migration file in a host app.

`PhoenixKitStats.DatabaseManager` is started unconditionally in
`test_helper.exs` (even when the test DB is unavailable) since
`PhoenixKitStats.Groups.create_group/2` calls into it unconditionally; its
boot-time group scan gracefully rescues DB/sandbox errors rather than
crashing.

Tests that create groups should draw ports from a wide, test-file-local range
(`base + System.unique_integer([:positive, :monotonic])`) — `create_group/2`
opens a real Barograph database + TCP listener as a side effect, so reusing a
literal port across tests in the same file causes (harmless but noisy)
port-bind failures once the first test's listener stays open past its DB
transaction rollback.

```bash
mix test                                   # All tests (excludes :integration if no DB)
mix test test/groups_test.exs
mix test test/phoenix_kit_stats/web        # LiveView smoke tests only
```

## Versioning & Releases

Released versions 0.2.0–0.4.0 are published on Hex and tagged on origin.

### Tagging

Module repos in this umbrella tag **bare version numbers** (`0.3.0`) — this
repo's tags on origin (`0.2.0`–`0.4.0`) and the sibling module repos
(`phoenix_kit_locations`, `phoenix_kit_legal`, …) are all bare; only
`phoenix_kit` core itself uses a `v` prefix (`v3.10.0`). New tags here must
be bare too:

```bash
git tag -a 0.4.0 -m "Release 0.4.0"
git push origin 0.4.0
```

This must stay in step with `docs.source_ref` in `mix.exs`, which is
`"#{@version}"`. ExDoc bakes that ref into every "Source" link in the
generated HTML, so a ref that doesn't match the tag (`v0.4.0` vs `0.4.0`)
points at a tag that does not exist and 404s every source link on HexDocs —
for that release, permanently, since fixing `mix.exs` afterwards only affects
subsequent releases. Verify with:

```bash
curl -s -o /dev/null -w "%{http_code}\n" \
  "https://github.com/BeamLabEU/phoenix_kit_stats/blob/$(mix run --eval 'IO.puts Mix.Project.config[:version]' 2>/dev/null)/mix.exs"
```

### Release order

Publish to Hex **before** tagging — never tag a release that failed to publish.

1. Update `@version` in `mix.exs`
2. Add a `CHANGELOG.md` entry
3. Run the project's gate; ensure it is clean
4. Commit and push, and verify the push succeeded
5. `mix hex.publish --yes`
6. `git tag -a <x.y.z> -m "Release <x.y.z>" && git push origin <x.y.z>`

## Review files

- **Review files** (same rule as `phoenix_kit` core). Where a review goes depends on what was reviewed:

  | What was reviewed | Where the review goes |
  |---|---|
  | One pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
  | A release (everything since the last release, before the next) | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
  | Anything else (direct commits, a batch of merges, a topic, a week) | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

- ⚠️ **`dev_docs/pull_requests/` holds pull requests only.** Every folder in it starts with a real PR number. A review of anything that is not one PR goes to `release_reviews/` or `reviews/`. A review of several PRs at once writes one file per PR there and its summary in `reviews/`.
- **Only `pull_requests/` has a `{year}/` level.** `release_reviews/` is by version (`1.2.0`, no `v`), `reviews/` by the day of the review and a topic (`2026-11-05-direct-commits`).
- **A release review is filed under the version it is for**, not under a date. The folder is made when the first review is written, and is used by every agent reviewing that release.
- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`, `GEMINI_REVIEW.md`, …) and never edits another agent's. A second review of the same thing by the same agent is a new section in its own file, or a file with the date in its name (`CODEX_REVIEW_2026-11-21.md`). `FOLLOW_UP.md` beside the reviews records how each finding was resolved.
- **A review is written to its file, not only said in the chat.** A review that fixed things names the commits.
- **Severities:** `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`, `NITPICK`.
