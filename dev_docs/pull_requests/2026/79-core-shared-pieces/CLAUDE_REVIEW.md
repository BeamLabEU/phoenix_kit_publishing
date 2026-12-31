# PR #79 review: core's migration version reader and components

- **Author:** mdon
- **State when reviewed:** open, 4 commits (carries the closed #78); conflicts with
  `main` in `mix.lock` only
- **Reviewer:** Claude, 2026-12-31, against the released core 3.15.0
- **Verdict:** merged, with the changes below

The PR was waiting for the core release that carries `ModuleChain`, the localized
`Utils.Date.strftime/3` and the `plain` `stat_card`. 3.15.0 has all three.

## Checked and found right

- **Migration version reader.** `ModuleChain` answers what the old reader did for an
  absent table, a missing, foreign or malformed comment and every version number,
  with this module's `pkpub_schema:` marker unchanged. A failed catalog read now
  raises, where the runtime reader used to answer `0` ("not installed"). `up/1` and
  `down/1` still read through the migration's own repo. The marker is still written by
  this module, in the same format.
- **Long dates.** The old and the new code were compared for all twelve months in all
  ten locales: the text is identical, the inflected forms (ru, uk, pl) and the lower
  case (es, et) included. Core and this module ship the same ten locales.
- **Month names now follow core's Gettext backend**, the order still this module's.
  Both places that set a page's language set both: `Web.Controller.set_gettext_locale/1`
  directly, `ProjectDocsLive` through core's backend and the global locale.
- **Editor faces.** The attributes the runtime call filled in by hand are core's
  declared defaults. The group is spans only, so it stays valid inside buttons.
- **Render-cache counters.** `hit_rate` is a fraction in core's cache, `0.0` included.

## Findings

### IMPROVEMENT - HIGH: the core floor still admitted 3.14.1 (fixed)

The code calls three things that 3.14.1 lacks, with no check, so a host on it would
fail to compile. The floor is now `>= 3.15.0 and < 4.0.0`, in `mix.exs`, the pin test,
README and AGENTS.md.

### IMPROVEMENT - MEDIUM: the new version tests never ran (fixed)

They were tagged `:needs_unreleased_core`, which `test_helper.exs` excluded. The tag
and the exclusion are gone.

### IMPROVEMENT - MEDIUM: the change of behaviour had no test (fixed)

Raising on an unreadable catalog is the reason for the switch, and only the unchanged
answers were tested. Added: a repo that returns an error, one that raises and one that
exits all give `ModuleChain.UnreadableError`.

### IMPROVEMENT - MEDIUM: the test of translated dates could not fail (fixed)

It checked German "April", the same word as in English, and set only this module's
backend, which no longer decides the month. It now checks whole dates in seven
languages, with both backends set as a page sets them.

### NITPICK: the twelve month names stayed in the catalogues (fixed)

`mix gettext.extract --merge` removed exactly those twelve entries from each language.
No other text changed; the rest of that diff is source line references.

### NITPICK: AGENTS.md still described the avatar fallback (fixed)

### BUG - MEDIUM: `mix precommit` failed on `main` (fixed)

Not from this PR: the "Lib upgrades" commit (96faaa1) moved to bcrypt_elixir 4.0, which
no longer needs `comeonin`, and left it in the lock, so `deps.unlock --check-unused`
stopped the gate. The entry is removed.

### Lock file

Apart from that, `main` already had the PR's dependency updates, some of them newer (core 3.15.0, mdex
0.16.2, bcrypt_elixir 4.0), so `main`'s lock was kept.

### Not changed

- **The `leaf` requirement stays `~> 0.15`.** Core 3.15 asks for `>= 0.18.3` itself, so
  every host resolves that or later.
- **The other checks for features the floor now carries** (`language_slot?/0`,
  `status_menus?/0`, `two_step_button?/0` and the rest) stay in the AGENTS.md TODO.
  Three of them have a config switch, and whether a host keeps it is a decision.

## The merged PRs #75, #76 and #77 against core 3.15.0

Core 3.14.1 and 3.15.0 were compared for every core module this one names. Nothing
needed a change:

- **#75, pictures in the body.** `store_file_in_buckets/7` keeps its answers. Its new
  failures (`:storage_unchecked`, a file deleted or edited during its upload) are
  `{:error, _}`, which `BodyImages` reports as a failed store.
- **#75, media picker.** The upload rules were rewritten inside the picker; what it
  sends its caller is unchanged.
- **#76, reserved group slugs.** Core has one new page, `/notifications/open/<id>`, and
  `notifications` is already on the list.
- **#77.** It uses nothing that changed.
- **Oban.** Core 3.15 names the `states:` of its unique jobs, without `:suspended`, for
  hosts on an older Oban schema. This module's two unique jobs already do.
- **Dates in the admin.** Core's `format_date/2` now writes "F j, Y" month names in the
  page's language. This module only shows that text and never reads it back.

## Gate

`mix precommit` passes. The full suite ran in three parts on the released core 3.15.0:
2 doctests and 3859 tests, one failure, `excerpt_spoilers_test.exs` "is read in bounded
time" (4.5 s against its 3 s limit, on a machine loaded far past its cores). The PR does
not touch that code, and the file passed three times out of three when run alone.
