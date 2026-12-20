# MDEx and Leaf upgrade review

Reviewed `a599a01` and `5571387` on 2026-12-20 against Publishing 0.23.0.

## Findings and fixes

- **BUG - MEDIUM**. The toolbar test required translations on Leaf 0.15.0, which the project supports and which ships English controls. Running the catalogue tests against that version reproduced the failure on German. The test now checks the actual Bold button titles under each locale, including English. It expects English on 0.15 and a localized title on 0.16 and later. A missing button or empty title also fails.
- **IMPROVEMENT - MEDIUM**. Leaf batches caret updates, so the two editor tests that slept for 80 ms could check an earlier state or send the next change too soon. They now wait for the other editor to observe each focus transition, with a bounded timeout. The assertions on the rendered faces stay in place.

## Verification

The catalogue and Leaf conformance tests passed on both 0.15.0 and 0.16.0. The 0.15 run used a separate build with the cached Hex package. The renderer and MDEx conformance tests passed with MDEx 0.15.2, including both sanitizer profiles, component styles and rejection of unsafe declarations. The existing MDEx floor and runtime sanitizer behavior are unchanged.
