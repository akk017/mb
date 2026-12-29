# MiniBrain

A local-first "second brain" for macOS 26. Drop or paste links, text, images and
PDFs into a floating box, then find them again with full-text, filter, semantic and
natural-language search. Everything works offline, from a library on your own device. Three optional features use the
internet: link previews (fetch the saved page), Auto Tags (send item text to OpenRouter, only with a key) and sync
(your own Firebase database and Google Cloud Storage bucket, only with a key).

- **⌘⇧Space** — toggle the drop box (floats over every Space and full-screen apps)
- **⌘⇧B** — open the library
- Menu bar icon only; no Dock icon
- ⌘V (or the paste button) in the drop box saves the clipboard
- Drop (or ⌘V) several files at once: each becomes its own item
- Every item's Note is Markdown: write it in a full editor window (line numbers, toolbar, live preview); it shows rendered in the item panel
- Library: ⌘-click / ⇧-click / ⌘A to select several items for bulk tag, kind or move to Trash; sidebar › Trash to put back, delete permanently or Empty Trash
- Dragging anything from any app pops the drop box up; it hides again after you drop or let go (except while an app under Settings › General › Excluded Apps is in front, or open)
- **Custom kinds** (Settings › Kinds): e.g. “Products” with your own fields — Text, Large Text,
  Web Link (clickable). A Web Link field named Link / URL / Website *is* the item's URL (one value).
  Drop onto a kind's zone under “Save as” in the drop box (or hold ⇧ while dropping) and fill its
  fields right there. Custom kinds sit in the sidebar with Text/Links/Images/PDFs (which list only
  items without a custom kind); search `kind:products`; field values are searchable.
- **Settings… (⌘,)** from the menu bar: drop-box position (9 spots: top-left … bottom-right),
  pop-up-on-drag toggle, change both shortcuts, and see/change where the library is stored

## Features

| Area | What it does |
|---|---|
| Capture | Links, plain text, HTML snippets (keeps the source URL), images, PDFs, Markdown (.md → kind MD: rendered preview + editor in the item panel), and any other file (kind Files: copied into the library, File Path shows where it came from). Drag & drop or paste; both use the same pipeline. Binary files are stored once, content-addressed (SHA-256). |
| Storage | SQLite (GRDB, WAL) in `~/Library/Application Support/MiniBrain/` — `brain.db` plus `blobs/`. Deleted items go to Trash (sidebar) for 30 days; Empty Trash / Delete Permanently also removes their image/PDF/cover files. |
| Search | FTS5 with bm25 ranking, prefix matching and highlighted snippets. |
| Link previews | Page preview image and title via LinkPresentation (the only feature that uses the internet; can be turned off). |
| Local enrichment | Background queue: PDF text (PDFKit), OCR (Vision), dominant colors (Core Image). |
| AI tagging | Apple Intelligence (Foundation Models) suggests tags, category, price and a summary. Falls back to keyword extraction when Apple Intelligence is off. Images get tags from Vision's classifier, or Qwen2.5-VL 3B via MLX when built in. Tags you add always win; AI tags you remove never come back. |
| Semantic search | `NLContextualEmbedding` vectors in sqlite-vec, fused with full-text results using Reciprocal Rank Fusion (k = 60). |
| Custom kinds | Your own kinds (e.g. Products) with Text / Large Text / Web Link fields; drop onto a kind zone or ⇧-drop to choose. |
| CSV | Import a CSV into a kind (one row per item, columns → title/url/tags/image/fields, previewed and validated) from Settings › Kinds, by dropping a `.csv` on the drop box, or via the API; export any type to CSV (re-importable). |
| Natural language | Sentence-like queries ("red chairs I saved under 500") are turned into the same structured query via Foundation Models, with a plain full-text fallback. |

### Search syntax (sidebar › Search, ⌘F)

Plain words and quotes do full-text search. Add field conditions and logic:

```
walnut "mid century" kind:image tag:"living room" meta.price<500     # classic, still works
title contains "walnut"            url startswith "https://github"
note endswith todo                 title not contains draft
tag == design                      kind == "Images"     kind in (pdfs, markdown)
after >= 2-Nov-2026                before <= 2 Nov 2026
created == last week               updated >= "3 days ago"
Price > 300                        "Buy Link" contains amazon          # fields of your kinds
(title contains desk and kind == pdf) or tag == lighting
```

- **Fields:** title, note, content, text (all text fields), url, tag, kind, color, created, updated, after, before, `meta.<key>`, or any field of your kinds.
- **Operators:** contains, not contains, startswith / starts with, endswith, ==, !=, <, <=, >, >=, `in (a, b)`, `not in (…)`.
- **Logic:** `and` / `&&` (or just a space), `or` / `||`, `not` / `!`, parentheses.
- **Dates:** 2026-11-02, 2-Nov-2026, 2 Nov 2026, Nov 2 2026, November 2, 2026, 02/11/2026 (day/month by locale), Nov 2026 (whole month), 2026, today, yesterday, 3 days ago, this/last week|month|year.
- `kind:` accepts text, link, image, pdf, md, files or a custom kind's name; built-in kinds match only items without a custom kind. `type:` still works.
- A misspelled field is reported (`unknown field 'titel' — did you mean title?`).

## Live sync (Macs and iPhone)

Import two Google service account keys on every device (Settings › Sync). Changes then reach the other
devices in a second or two; the iPhone is live while the app is open and catches up when it's opened.

- **Firebase key**, for items: needs **Firebase Realtime Database Admin** on the Firebase project. On a Mac,
  `~/.config/minibrain/fb-akk017-minibrain.json` is used when none was imported.
- **Bucket key**, for images and PDFs (the same one as Sync Now): needs **Storage Object Admin** on the bucket.
  Without it, text still syncs.

Keep the database in locked mode. How it works: [STORAGE.md](STORAGE.md) §11.

## Local API (Python & scripts)

Full guide: **[PYTHON-API.md](PYTHON-API.md)**.

Settings › **API** turns on a small HTTP API so scripts on this Mac can add and
search items — including custom kinds and their fields. It is **off by
default**, listens on **127.0.0.1 only** (default port 7777), and every request
except `/health` needs the token (`Authorization: Bearer <token>`). Browser
requests (an `Origin` header) and non-local `Host` headers are refused.

| Method | Path | What |
|---|---|---|
| GET | `/health` | `{"ok": true, "version": …}` (no token needed) |
| GET | `/kinds` | custom kinds and their fields (`/types` still works) |
| POST | `/items` | add an item (JSON below) → `201` with the item |
| GET | `/items?q=…&limit=50` | search (same syntax as the search box) |
| GET | `/items/{id}` | one item |
| POST | `/import/csv` | import a CSV (one row per item; validated first) |
| GET | `/export/csv?kind=…` | export as CSV (one column per field) |

`POST /items` body — content is `pdf_base64`, `url`, `text` or `title`;
`image_base64` alone makes an Image item, and sent together with a url/text it
becomes that item's picture (cover). Everything is validated before anything
is saved:

```json
{"kind": "Products", "title": "Sony WH-1000XM5", "url": "amazon.com/dp/B09XS7JWHH",
 "image_base64": "<base64 jpeg/png>", "fields": {"Price": 349},
 "tags": ["audio"], "note": "gift idea"}
```

Errors are `{"error": "…"}` with 400 (bad input, e.g. `"url": "hello world"`,
unknown field), 401 (token), 403 (browser / host), 404 (unknown kind or item).

Python client (standard library only): [`clients/python/minibrain.py`](clients/python/minibrain.py)
— also inside the app (Settings › API › Show Python Client). It reads the token
from `~/Library/Application Support/MiniBrain/api-token`.

```python
import minibrain
mb = minibrain.MiniBrain()
mb.kinds()
mb.add(kind="Products", title="Kindle", url="amazon.com/dp/B0CFPJYX7P",
       image="kindle.jpg", fields={"Price": 99}, tags=["reading"])  # link + picture
mb.add(url="www.imdb.com/title/tt2187153/")
mb.add(image="poster.png", title="Poster")                # image alone = Image item
mb.add(image="https://example.com/a.jpg", text="Moodboard") # URL downloaded by client
mb.search("kind:Products tag:reading")
```

## Building

Requirements: macOS 26 on Apple Silicon, Swift 6.2.

```sh
make test          # full test suite (Debug)
make test-release  # full test suite (Release)
make app           # dist/MiniBrain.app (ad-hoc signed)
make dmg           # dist/MiniBrain.dmg
make fixtures      # regenerate Tests/Fixtures
```

With Xcode installed, `make test` runs `xcodebuild test` on the package and you can
open `Package.swift` in Xcode. With only the Command Line Tools, it runs `swift test`
plus a sudo-free workaround for stale files some CLT installs ship
(`scripts/clt-workaround.sh`, output in `.build-tools/`). In that mode:

- KeyboardShortcuts is left out (its `#Preview` macros need Xcode); hotkeys use Carbon
  `RegisterEventHotKey` with MiniBrain's own shortcut recorder in Settings.
- The Foundation Models `Generable` types are hand-written conformances (the
  `@Generable` macro plugin ships only with Xcode); the schema is identical.

Optional MLX image tagging (needs Xcode for the Metal toolchain):

```sh
MB_WITH_MLX=1 xcodebuild -scheme MiniBrain build
```

Library location: `MINIBRAIN_DATA_DIR` env var > Settings › Storage > `~/Library/Application Support/MiniBrain`.
Changing it in Settings copies the library (or adopts an existing one at the new folder) and restarts;
the old copy is never deleted. `MINIBRAIN_OPEN_SETTINGS=1` opens Settings at launch (dev aid).

## Project layout

```
Sources/
  CSQLiteVec/      sqlite-vec v0.1.6 amalgamation, compiled in (SQLITE_CORE)
  MiniBrainCore/   storage, capture, search, enrichment, AI, semantic, NL (no UI)
  MiniBrainUI/     AppState, hotkeys, drop box, library, item actions (SwiftUI/AppKit)
  MiniBrainApp/    @main MenuBarExtra app
  mbtool/          sync between Macs (STORAGE.md §10), fixture generation
Tests/
  MiniBrainTests/  Swift Testing suites, one folder per roadmap phase
  Fixtures/        sample PDFs, PNGs, HTML snippets, schema-v1 database
```

Tests use an in-memory database, temp directories, a fake clock and fakes for
workspace, pasteboard, hotkeys and models. Tests that need Apple Intelligence or a
downloaded model are tagged `.integration` and skip themselves when it's unavailable.

## Manual QA checklist (drop box)

- [ ] Drag selected text from Safari → saved as text with the page URL
- [ ] Drag selected text from Chrome → saved as text with the page URL
- [ ] Drag a link from the address bar → saved as link
- [ ] Drag a PNG from Finder and from a web page → saved as image
- [ ] Drag a PDF from Finder → saved as PDF; text searchable after enrichment
- [ ] ⌘V in the drop box saves the clipboard
- [ ] Drop box appears and accepts drops over a full-screen app
- [ ] Works with Wi-Fi off; quitting and relaunching keeps everything

## Credits

- Icons: [Lucide](https://lucide.dev) (ISC license, `Sources/MiniBrainUI/Resources/Icons/LICENSE-lucide.txt`)
- Colors: Firefox Developer Edition design tokens (`colors-firefox-dev.json`)
- Vector search: [sqlite-vec](https://github.com/asg017/sqlite-vec) v0.1.6
