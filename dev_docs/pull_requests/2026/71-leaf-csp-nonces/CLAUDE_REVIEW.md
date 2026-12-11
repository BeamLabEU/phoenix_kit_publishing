# PR #71: Fix the Leaf editor rendering without the page's CSP nonces

**Reviewer**: Claude
**Status**: Merged (`a4d6810`, 2026-12-01)
**Date**: 2026-12-11

## Findings

None.

## Checked

- Both nonces reach Leaf. The script nonce falls back to `""` and the style nonce to `nil` when the page has none.
- The `<.live_component module={Leaf}>` call was a workaround for Leaf below 0.13.5. `1823000` raised the floor to 0.14.0 and went back to `<.leaf_editor>`, with both nonces, so nothing of the workaround is left.
- PR #72 keeps both nonces on the editor's one Leaf render.
