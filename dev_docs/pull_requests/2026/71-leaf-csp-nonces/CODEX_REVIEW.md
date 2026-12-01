# Review of PR #71

The post editor now forwards the page's script and style nonces to Leaf. I checked the initial HTTP render, the admin LiveView mount hook, and the attributes Leaf uses for its inline tags. The direct LiveComponent call preserves the editor's ID and lets older Leaf releases receive the script nonce without a compile-time warning about the newer style attribute.

| Severity | Finding | Resolution |
| --- | --- | --- |
| IMPROVEMENT - MEDIUM | The integration tests skipped both render paths on older Leaf versions. That left the supported fallback untested even on a CSP-capable core. | Exercise both renders with distinct nonces. Expect the script nonce on both tags on older Leaf, and a separate style nonce on newer Leaf. |
| IMPROVEMENT - MEDIUM | The static check could accept a nonce expression in the next attribute on the same line. It could also treat an unrelated LiveComponent with an ID containing `leaf_editor` as Leaf. | Match the helper at the start of the nonce value and the editor function in the tag name. Added regression cases for both. |
| NITPICK | The Leaf example in the CSP helper omitted the required component ID. | Included the editor ID in the example. |

## Verification

The full PostgreSQL-backed suite passed all 3,161 tests on the merged dependency set, including Leaf 0.13.7. The 18 focused CSP and editor-preview tests also passed. In an isolated checkout with Leaf pinned to 0.10.1, all three editor CSP tests ran and passed.

Headless Chromium loaded the initial editor HTML under a policy with distinct script and style nonces. Leaf's bundle-check script executed, and the browser exposed the editor's loading stylesheet with its CSS rules applied.

The repository’s `mix precommit` gate passed, including the dependency audit, format check, strict Credo and Dialyzer.
