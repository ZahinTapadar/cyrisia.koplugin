# Cyrisia KOReader Plugin (`cyrisia.koplugin`)

Browse, search, download, and read web novels and light novels from [cyrisia.com](https://cyrisia.com/) directly inside KOReader.

## Features

- **Cover View & List View**: Toggle between a cover-art view (with cached `.webp` covers and initial-letter placeholders) and a compact list view. Cover downloads run in a non-blocking background subprocess (`ffi/util.runInSubProcess`) so page turns and taps remain instant.
- **Search & Trending**:
  - **Search All Titles** via `cyrisia.com/api/titles` (cached locally for 24 hours).
  - **Trending This Month** via `cyrisia.com/api/trending-month`.
- **Favorites & Previously Downloaded**:
  - Save or remove any series to **Favorites** (`★`).
  - Automatically tracks **Previously Downloaded** series (sorted by most recent) and remembers your last opened series and chapter (**Resume Last Series** / **Continue Reading**).
- **Full-Series EPUB Compiler (`epub_builder.lua`)**:
  - Downloads all chapters of a web novel and compiles them into a single `.epub` at `/mnt/us/documents/Cyrisia/<Series>.epub` with an embedded cover image and `toc.ncx` table of contents—so the book appears with a real cover in KOReader, Bookshelf, and Simple UI.
- **Batch & Single Chapter Downloads**:
  - Read individual chapters immediately or use **Download Next 20 Missing Chapters (Offline)**.
- **KOReader Collections Integration**:
  - Automatically creates and adds compiled EPUBs/chapters to a KOReader Collection (`ReadCollection`) named after the series.
- **Account Login (for EPUBs)**:
  - Supports signing in via `/api/account/csrf` and `/api/account/login` to download `.epub` light-novel volumes from `/bibi-bookshelf/`.

## Usage

1. Open KOReader's **Search** menu → **Cyrisia** (or bind the `Cyrisia` Dispatcher action to a gesture).
2. Use **Search All Titles**, **Trending This Month**, **Favorites**, or **Previously Downloaded**.
3. Open a series to read chapters, download the next 20, or build a full-series `.epub` with cover.
