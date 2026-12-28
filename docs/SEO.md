# Search notes

What people look for around this library, and what the site does about it.

## What people type

Measured on 28.12.2026 in Google Trends: average interest over 12 months, worldwide. Numbers compare only inside one group, they are not counts of searches. 0.0 means less than Google shows, not that nobody searches.

| Group | Phrase | Interest | Related searches |
|---|---|---|---|
| 1 | expo file system | 36.2 |  |
| 1 | react native download file | 12.6 |  |
| 1 | react native background fetch | 0.5 |  |
| 2 | react native background download | 0.5 | Measured next to "react native chat" at 40.4 |

Far more people look for a way to download a file than for a background download. The guide meets them there and says honestly when `expo-file-system` is enough.

## Where each phrase is answered

| Phrase | Page |
|---|---|
| react native download file, expo download file | Guide: download a file (`docs/guides/download-files.md`) |
| react native background download | Introduction, Usage |
| expo-file-system and other libraries compared | Comparison (a section of `README.md`) |

## Rules the build checks

`website/plugins/seo.js` stops the build when a page has no title or description of its own, a title over 65 characters, a description outside 110 to 160, no line in `website/static/llms.txt`, or when that file links to a page that does not exist. `npm run typecheck:docs` checks the code samples of the guides against `src/`.

A new guide: a file in `docs/guides`, an entry in `PAGES` of `website/scripts/sync-docs.mjs`, a line in `website/static/llms.txt` and a link in the footer (`website/docusaurus.config.*`). It starts with the answer, has an "Updated" line with the date, and may end with a "Questions" section, which becomes structured data.

Facts about other libraries change. When the guide or the comparison is edited, check the table again at their docs and move the date.
