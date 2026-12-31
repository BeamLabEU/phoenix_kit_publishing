# Test helper for PhoenixKitPublishing test suite
#
# Level 1: Unit tests (schemas, changesets, pure functions) always run.
# Level 2: Integration tests require PostgreSQL — automatically excluded
#          when the database is unavailable.
#
# To enable integration tests:
#   createdb phoenix_kit_publishing_test
# A test database left behind by an older core is rebuilt with:
#   mix test.reset

alias PhoenixKitPublishing.Test.Repo, as: TestRepo

# Check if the test database exists before trying to connect
db_config = Application.get_env(:phoenix_kit_publishing, TestRepo, [])
db_name = db_config[:database] || "phoenix_kit_publishing_test"

# One classified connection attempt, with the repo's OWN credentials and
# transport, before anything starts the pool (core's preflight, in every core
# this module's floor allows).
#
# This replaces a `psql -lqt` listing. That check asked the wrong question: it
# ran as the shell's user over a unix socket, so it reported "the database is
# there" and said nothing about whether the CONFIGURED role could reach it over
# TCP. When it could not, the answer arrived minutes later as a pool checkout
# timeout that reads like a flaky test.
db_check =
  case PhoenixKit.TestSupport.PostgresPreflight.check(db_config) do
    :ok ->
      :exists

    {:error, _reason, message} ->
      IO.puts(:stderr, "\n" <> message)
      :not_found
  end

repo_available =
  if db_check == :not_found do
    IO.puts("""
    \n  Cannot reach test database "#{db_name}" — integration tests excluded.
       The reason is printed above.
    """)

    false
  else
    try do
      {:ok, _} = TestRepo.start_link()

      # Build the schema directly from core's versioned migrations — same
      # call the host app makes in production. Every publishing table
      # (groups/posts/versions/contents) lives in core's V59; the support
      # tables this suite touches (settings V03, activities V90, buckets
      # / files / file_instances V20+, media_folder_links V95, oban_jobs
      # via V27's `Oban.Migration.up/1`) are also owned by core. No
      # module-side DDL anywhere — schema drift between test and prod
      # is impossible by construction.
      #
      # `ensure_current/2` (core 1.7.105+ / phoenix_kit#515) re-applies
      # any newly-shipped Vxxx migrations on every boot by passing a
      # fresh wall-clock version to Ecto.Migrator. Replaces the
      # `Ecto.Migrator.run([{0, PhoenixKit.Migration}], :up, all: true)`
      # pattern, which silently stopped re-applying once `0` was
      # recorded in `schema_migrations` — see
      # `dev_docs/migration_cleanup.md` for the staleness story.
      PhoenixKit.Migration.ensure_current(TestRepo, log: false)

      # The tables other modules own (core 3.0 no longer creates them): their real
      # chains, in dependency order.
      for chain <- [PhoenixKitAI.Migrations, PhoenixKitComments.Migrations],
          stmt <- chain.up_statements("public") do
        TestRepo.query!(stmt)
      end

      # This module's own chain (PhoenixKitPublishing.Migrations) stamps
      # phoenix_kit_publishing_groups with pkpub_schema:1 on top of what
      # core's chain above already created — every test run starts from a
      # database at this chain's current version, not just core's.
      PhoenixKitPublishing.Migrations.up_statements()
      |> Enum.each(&Ecto.Adapters.SQL.query!(TestRepo, &1, []))

      Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual)
      true
    rescue
      # The database answered the preflight, so a failure here is a broken
      # schema, not a missing database: a stale test database below core's
      # migration floor, or a SQL error in this module's own chain. Skipping
      # the integration tier then turned the run green with most of the suite
      # excluded (and the migration tests that would catch it among them).
      e ->
        reraise RuntimeError,
                [
                  message: """
                  The test database "#{db_name}" is reachable, but building its schema failed:

                      #{Exception.message(e)}

                  A stale test database is rebuilt with `mix test.reset`.
                  """
                ],
                __STACKTRACE__
    end
  end

Application.put_env(:phoenix_kit_publishing, :test_repo_available, repo_available)

# Start minimal PhoenixKit services needed for tests
{:ok, _pid} = PhoenixKit.PubSub.Manager.start_link([])
{:ok, _pid} = PhoenixKit.ModuleRegistry.start_link([])

# Registered so `Scope.can?/2` resolves `publishing.*` sub-keys (it asks the
# registry whether the module behind a key is on) and `grant_permission/3`
# accepts them.
unless PhoenixKit.Modules.Publishing in PhoenixKit.ModuleRegistry.all_modules() do
  :ok = PhoenixKit.ModuleRegistry.register(PhoenixKit.Modules.Publishing)
end

# PhoenixKit.Cache.Registry — Renderer.render_post calls PhoenixKit.Cache.get
# which needs the registry. Without this the cache hit/miss paths bail out
# via rescue clauses without exercising the actual cache logic.
{:ok, _pid} = PhoenixKit.Cache.Registry.start_link()

# ListingCache installs and erases its `:persistent_term` snapshots through
# this owner (one writer at a time). Without it every regeneration would be
# refused as `:unavailable` and `exists?/1` would stay false after `regenerate/2`.
{:ok, _pid} = PhoenixKit.Modules.Publishing.ListingCache.LockTableOwner.start_link([])

# Views dedups cookieless visitors per day through this table's owner; without
# it `publishing_unique_views` silently degrades to counting every open.
{:ok, _pid} = PhoenixKit.Modules.Publishing.Views.VisitorTable.start_link([])
{:ok, _pid} = PhoenixKit.Modules.Publishing.PostAccess.LocalLimits.start_link([])

# Web.Listing's `handle_params/3` spawns a stale-fixer task via
# Task.Supervisor.start_child(PhoenixKit.TaskSupervisor, …) — start that
# supervisor under a tiny task supervisor so LV mount tests don't crash
# with `:noproc`. Same need for any LV that schedules background work.
{:ok, _pid} =
  Task.Supervisor.start_link(name: PhoenixKit.TaskSupervisor)

# Phoenix.Presence-via-`use` (PhoenixKit.Modules.Publishing.Presence)
# needs an actual Presence GenServer running, otherwise PresenceHelpers
# functions raise on `Presence.list/1`. The Editor tracks itself there.
# Phoenix.Presence-via-`use` exposes child_spec/1; start under a tiny
# supervisor so the Presence registry is up before any test runs.
# Reference: phoenix_kit_entities AGENTS.md notes the same trap for
# their EntityForm/DataForm LVs.
{:ok, _pid} =
  Supervisor.start_link(
    [PhoenixKit.Modules.Publishing.Presence],
    strategy: :one_for_one,
    name: PhoenixKitPublishing.Test.PresenceSupervisor
  )

# Live editing: the Registry and DynamicSupervisor `Publishing.Collab` starts
# the per-document rooms under (part of `Publishing.children/0` in a host).
{:ok, _pid} =
  Supervisor.start_link(
    PhoenixKit.Modules.Publishing.Collab.children(),
    strategy: :one_for_one,
    name: PhoenixKitPublishing.Test.CollabSupervisor
  )

# Pin PhoenixKit's URL prefix to "/" so public URLs built by the module
# (e.g. `Publishing.Web.HTML.group_listing_path/3`) don't prepend an
# unexpected prefix the test router wouldn't match.
:persistent_term.put({PhoenixKit.Config, :url_prefix}, "/")

# Start the test Endpoint only when the DB is available — controller
# tests both need a sandbox connection and the endpoint to drive
# requests. Support modules under `test/support/` are already compiled
# via `elixirc_paths(:test)` so we don't need to load them explicitly.
if repo_available do
  {:ok, _} = PhoenixKitPublishing.Test.Endpoint.start_link()
  {:ok, _} = PhoenixKitPublishing.Test.DispatchEndpoint.start_link()
end

# Core's API (keys, rate limits) and `Auth.register_user/2` count hits in the Hammer ETS table
# this backend owns; without it the table is absent and the executor tests die at
# `:ets.update_counter/4`.
case PhoenixKit.Users.RateLimiter.Backend.start_link([]) do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

# Integration tests are excluded only when the database cannot be reached. Every
# core API the suite probes for ships in the locked core, so nothing else is
# excluded.
# `:collab_bench` is a measurement, not a test (collab_perf_bench_test.exs):
# run it with `--only collab_bench`.
exclude = if(repo_available, do: [:collab_bench], else: [:integration, :collab_bench])

# Tests for behaviour that exists in local core but not in the released pin.
# They fail against Hex because the feature isn't there yet, so the default
# run skips them:
#
#     PHOENIX_KIT_PATH=../phoenix_kit mix test --include needs_unreleased_core
#
# Currently: PhoenixKit.Migrations.ModuleChain (the shared migration-version
# reader). Delete each from the tests and this line once the pin catches up.
exclude = exclude ++ [:needs_unreleased_core]

ExUnit.start(exclude: exclude)
