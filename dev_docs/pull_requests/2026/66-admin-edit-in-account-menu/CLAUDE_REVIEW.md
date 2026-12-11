# PR #66: Hand the admin Edit target to the host layout; in-page button behind a setting

**Reviewer**: Claude
**Status**: Merged (`d3eb51b`, 2026-11-24)
**Date**: 2026-12-11

## Findings

None.

## Checked

- The Edit target is gated on the `publishing` permission, and the in-page button renders only when the target is set, so a scope without the permission gets neither.
- The target reaches the layout through `app_layout`'s declared attributes, not `module_assigns`, which would skip core's permission gate.
- The post page's toolbar row is gated on the same value as the button, so the setting leaves no empty row when it is off.
- Off by default changes existing hosts: one whose layout does not render `admin_edit_url` loses its Edit link on upgrade. The CHANGELOG says so.
