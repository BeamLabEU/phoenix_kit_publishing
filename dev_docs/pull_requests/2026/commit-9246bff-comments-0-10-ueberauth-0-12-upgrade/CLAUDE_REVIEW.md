# Commit `9246bff`: Lib upgrades (phoenix_kit_comments 0.9.0 to 0.10.0, ueberauth 0.11.0 to 0.12.0)

**Reviewer**: Claude
**Status**: Committed directly to `main` (no pull request), reviewed as one
**Commit**: `9246bff`
**Date**: 2026-12-19

## Scope

The commit changes `mix.lock` only. Packages this module calls: `phoenix_kit_comments` 0.9.0 to 0.10.0 (a test-only dependency here, behind the optional comments seam in production), `hammer` 7.6.0 to 7.6.1 (through core's rate limiter, which counts the password attempts on protected posts) and `lazy_html` 0.1.16 to 0.1.17 (tests only). The rest come through core: `hackney` 4.14.1 to 4.15.0, `ueberauth` 0.11.0 to 0.12.0, `ueberauth_google` 0.13.0 to 0.14.0, `ueberauth_github` 0.8.3 to 0.9.0 and `ueberauth_facebook` 0.10.0 to 0.11.0.

The review ran the suite on the commit, read each package's release notes, compared `phoenix_kit_comments` 0.9.0 with 0.10.0 in source against every call the seam makes, and read how core 3.12.0 drives Ueberauth. Nothing was tried in a browser, and no OAuth sign-in was run.

## Fixed

| # | Severity | Finding | Resolution |
|---|---|---|---|
| 1 | IMPROVEMENT - MEDIUM | **A comment posted on a public post from an organization's session did not say which person wrote it.** In a session where a person acts for an organization, the scope's user is the organization's account, and `phoenix_kit_comments` 0.10.0 records the person beside it (`acting_user_uuid`, with the name frozen in `acting_display_name`) when the caller passes `:acting_user`. Its own component does. This module's seam passed the author alone, so the public comment form was the one path where the row, the comments module's activity entry and this module's `publishing.comment.created` / `.replied` entry named the organization and nobody else. An impersonator ("sign in as this user") was missing from both entries in the same way. | `Controller.create_comment/2` reads the person and the impersonator from the scope (`Actor.acting_user_uuid/1`, `Actor.impersonated_by_uuid/1`) and hands them to `Comments.create/4` as `:acting_user_uuid` and `:impersonated_by_uuid`. The seam passes them to the comments module under its own keys and writes them into this module's entries, failed ones included, under the metadata keys core uses. A person who is the author is nobody extra, and a value that is not a uuid is dropped, so it cannot fail the comment. Neither is ever read from the form. Tests in `comments_activity_test.exs` and `web/controller/comments_test.exs` cover the row, both entries, the failed entry and a form that tries to name somebody; three of them fail without the change. |

The thread still shows the organization as the author, which is the comments component's default too (`acting_person: :organization`). Showing the person ("Organization · via Person") on a public page is a decision for the author and was not made here.

A comments module before 0.10 gets the same keys. Its `create_comment/4` keeps atom keys and hands them to `cast/3`, which leaves out what it does not permit (read in 0.9.0's source, not run).

## For the author

- **`mix test` showed 2 failures on the commit, both timing.** `editor_collab_test.exs:191` (an away face after an 80 ms sleep) and `api/common_test.exs:626` (a 400-line diff in under 150 ms, measured 163 ms) failed in the full run and passed 5 times out of 5 when the two files ran alone. Neither touches an upgraded package. The second is a wall-clock bound inside a suite that runs every scheduler flat out, so it will fail again on a busy machine.
- **Ueberauth 0.12.0 is a breaking release for core, not for this module.** Core asks for `ueberauth ~> 0.10`, so every host that updates gets it. Three things change in core's OAuth sign-in:
  - `X-Forwarded-Host` is no longer read. The callback host now comes from the `Host` header, then from the connection. Core's `EnsureOAuthScheme` still sets the scheme and port itself, so `https` survives, but its moduledoc says the host is taken from `X-Forwarded-Host` or `Host`, and a proxy that rewrites `Host` and sends the public name only in `X-Forwarded-Host` now produces a callback URL with the internal host. Core can pass `trust_forwarded_headers: true` in the provider options it builds for `run_request/4` and `run_callback/4` (deprecated upstream), or the host adds `Plug.RewriteOn`.
  - The state cookie is named per provider, so a sign-in started before the deploy has to be started again.
  - A `?scope=` request parameter is ignored unless the provider lists `allowed_scopes`. Core sets `default_scope` only for GitHub and builds no request with `?scope=` that this review found.
- **The comments upgrade needs its migration in every host.** 0.10.0 adds two columns (its chain's V2). Until `mix phoenix_kit.update` has run, every read of the thread selects columns that are not there; the seam rescues that to an empty thread, so a public post shows no comments and no error. This suite builds the comments tables from the package's own chain at every run, so it never sees that state.
- **IMPROVEMENT - MEDIUM, predates the commit: the admin side records the actor only.** The 27 call sites that thread an actor use `Shared.actor_uuid_from_socket/1` (core's `Actor.uuid/1`). Core 3.12, the floor, has `Actor.opts/1`, which adds `acting_user_uuid` and `impersonated_by_uuid`, and `Activity.log/1` moves both into the entry's metadata. So an admin action taken while impersonating somebody, or from an organization's session that holds the `publishing` permission, is logged as the account's own. Closing it means passing the two through `ActivityLog.log_manual/6` at each call site (a `:log_metadata` map would do it without a new option). Not done here: it is the module's whole admin surface, not this commit.
- **NITPICK:** the subject "Lib upgrades" does not start with one of the verbs the commit rule lists (`Update …`), as noted for `0b77216` and `a599a01`.

## Checked and sound

- **`phoenix_kit_comments` 0.10.0 against the seam.** The changes are in `create_comment/4`, `precheck_create/5` and one preload. `enabled?/0`, `list_comments/3`, `count_comments/3`, `get_comment/1` and `Web.Markdown` are unchanged, and `create_comment/4` still answers `{:ok, comment}` or `{:error, atom}`. Its new reason `:invalid_acting_user` (a person who does not exist) reaches the reader as the generic "Couldn't post your comment". The package now requires core 3.12.0, this module's floor.
- **Gravatar.** 0.10.0 shows a Gravatar only to a viewer with `users` access, because the URL carries a hash of the email. This module's public thread draws no avatar at all, only a name.
- **`hammer` 7.6.1** corrects a typespec and changes nothing at run time. `PostAccess.RateLimit` reads `{:allow, _}` and `{:deny, _}` from core's backend and nothing else.
- **`lazy_html` 0.1.17** moves to Lexbor 3.0.1. No test that parses HTML changed its result.
- **`hackney` 4.15.0** (and 4.14.2, which the lock skipped over) fix the `Host` header on HTTP/2 and HTTP/3 and the TLS options of websocket connections. This module makes no outbound request.
- **Gate.** On the commit as it stood: 3,715 tests, 2 failures, both timing (above). With the fix the suite passes (3,721 tests, 0 failures) and `mix precommit` is clean, the Hex audit included.
