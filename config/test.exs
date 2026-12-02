import Config

# Test database configuration
# Integration tests need a real PostgreSQL database. Create it with:
#   createdb phoenix_kit_publishing_test
config :phoenix_kit_publishing, ecto_repos: [PhoenixKitPublishing.Test.Repo]

config :phoenix_kit_publishing, PhoenixKitPublishing.Test.Repo,
  username: System.get_env("PGUSER", "postgres"),
  password: System.get_env("PGPASSWORD", "postgres"),
  hostname: System.get_env("PGHOST", "localhost"),
  # PGDATABASE points the suite at a database that already exists (a shared
  # CI or dev box); unset, the name follows MIX_TEST_PARTITION as before.
  # PGDATABASE overrides the partition suffix, so a partitioned run sets it per
  # partition or leaves it unset.
  database:
    System.get_env(
      "PGDATABASE",
      "phoenix_kit_publishing_test#{System.get_env("MIX_TEST_PARTITION")}"
    ),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# Wire repo for PhoenixKit.RepoHelper — without this, all DB calls crash.
config :phoenix_kit, repo: PhoenixKitPublishing.Test.Repo

# Point LayoutWrapper at our test layouts so controller tests render
# through `Test.Layouts.app/1` instead of `PhoenixKitWeb.Layouts.root`
# (which requires the PhoenixKitWeb.Endpoint persistent term).
config :phoenix_kit, layout: {PhoenixKitPublishing.Test.Layouts, :app}

# Test Endpoint for controller integration tests. `phoenix_kit_publishing`
# has no endpoint of its own in production — the host app provides one —
# so this tiny endpoint only exists for `Phoenix.ConnTest`.
config :phoenix_kit_publishing, PhoenixKitPublishing.Test.Endpoint,
  secret_key_base: String.duplicate("t", 64),
  server: false,
  url: [host: "localhost"],
  render_errors: [formats: [html: PhoenixKitPublishing.Test.Layouts]],
  live_view: [signing_salt: "publishing-test-live-view-salt-1234567890ab"]

# Endpoint for the real-macro dispatch harness (Test.DispatchRouter —
# phoenix_kit_routes() end-to-end; see dispatch_e2e_test.exs).
config :phoenix_kit_publishing, PhoenixKitPublishing.Test.DispatchEndpoint,
  secret_key_base: String.duplicate("d", 64),
  server: false,
  url: [host: "localhost"],
  render_errors: [formats: [html: PhoenixKitPublishing.Test.Layouts]],
  live_view: [signing_salt: "publishing-dispatch-live-view-salt-123456"]

# Live-editing rooms write only when a test asks (`Collab.flush/1`, Save, a
# room stopping): a timer write racing a test's own steps made the conflict
# tests flaky. Rooms nobody is in stop quickly.
config :phoenix_kit_publishing, :live_editing,
  flush_after: 60_000,
  flush_at_most_every: 60_000,
  idle_after: 300

config :phoenix, :json_library, Jason

config :logger, level: :warning
