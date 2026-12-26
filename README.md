# Hardback

A native iOS manga reader in SwiftUI. Its layout follows Paperback (Library, Browse, History), styled with iOS 26 Liquid Glass. It can run **Paperback** (JavaScript) and **Aidoku** (WebAssembly) extensions. The Xcode project and the code are still named *Reader*.

> Hardback ships **without any third-party sources**. You add repositories yourself. Use only sources you have the right to read.

## Features

- **Your own files:** CBZ, ZIP, PDF and image folders, imported or dropped into *Files › On My iPhone › Hardback*.
- **Paperback extensions** (JavaScriptCore): 0.6 `paperback-extensions-common`, 0.8 `@paperback/types` and 1.0 `Application.*`, with their settings.
- **Aidoku extensions** (WebAssembly via WasmKit): the original API and the 2025 `aidoku-rs` API, with home pages, filters and settings.
- **Reader:** right-to-left, left-to-right, vertical and webtoon modes, zoom, tap zones, brightness, border cropping, auto-scroll, a chapter list, and a private mode that records nothing.
- **Translation** from Korean, Japanese or Chinese to English on the page, done on the device with Apple's text recognition and translation.
- **Library:** tags, renaming, grid or list, Continue Reading, selecting several titles, moving a title to another source, refresh with notifications, history, reading progress and statistics.
- **Favorite chapters** with tags, grouped by manga or by tag. Pick a part of a page as the cover, and read them one after the other.
- **Cover quality** setting, and covers on the whole screen.
- **Scroll on to the next chapter** by pulling past the end, or use a Next button instead.
- **Downloads** for offline reading, also of new chapters by themselves, and backups that can be protected with a password.
- **App lock** with passcode and Face ID, and an encrypted library.
- **Cloudflare:** challenges are solved in a web view and requests retry by themselves.
- **Privacy:** sources that contact known tracking services are marked. A request log shows what was sent.

## Roadmap

- AniList and MyAnimeList progress sync.
- iCloud sync.
- An iPad layout.
- Two pages side by side on iPad.

## Install on your iPhone (Xcode)

1. Clone this repo on a Mac with **Xcode 26** or newer.
2. Open `Reader.xcodeproj`. Swift packages (WasmKit, SwiftSoup) resolve automatically.
3. Select the **Reader** target, then **Signing & Capabilities**:
   - pick your **Team** (a free Apple ID works);
   - change the **Bundle Identifier** to something unique, e.g. `com.yourname.reader`.
4. Plug in your iPhone, select it as the run destination and press **Run** (⌘R).
5. On the phone, trust the developer certificate under **Settings › General › VPN & Device Management**, and turn on **Developer Mode** if iOS asks.

With a free Apple ID the app has to be re-installed from Xcode every 7 days. A paid developer account extends that to a year.

## CI

`.github/workflows/build.yml` builds the app on a GitHub macOS runner on every push, without code signing. It uploads `Reader-unsigned.ipa` and the build log as artifacts. The CI build only checks that the app compiles. Install it on a device through Xcode as described above.

## Project layout

```
Reader.xcodeproj           Xcode project (folder-synchronised: new files under Reader/ are picked up automatically)
Config/Info.plist          extra Info.plist keys (ATS)
Reader/
  App/                     entry point, tabs
  Models/                  Manga/Chapter/Page values, SwiftData models
  Sources/
    MangaSource.swift      protocol every source implements
    SourceManager.swift    repositories, install/uninstall, loading
    Local/                 your own files
    Paperback/             JavaScriptCore host + Swift adapter
    Aidoku/                WebAssembly host (WasmKit) + Swift adapter
  Resources/
    cheerio.js             HTML parser Paperback extensions expect from the host
    paperback-shim.js      Paperback App / Application API implementation
  Support/                 HTTP, image loading, ZIP reader
  Views/                   SwiftUI screens
```

## How extensions run

**Paperback.** A repository is a static site with `versioning.json` and `<id>/index.js` bundles. Each bundle runs in its own `JSContext`. `paperback-shim.js` provides the globals that extensions call (`App.createRequestManager`, `App.createChapter`, `Application.scheduleRequest` and the rest). Network requests go through native `URLSession`, and the shim normalises the results of every API generation into one shape.

**Aidoku.** A repository is a static site with `index.min.json` and `.aix` packages, which are zips containing `main.wasm` and `source.json`. Hardback reads the module's import and export signatures, then supplies matching host functions for the `std`, `net`, `html` (SwiftSoup), `json`, `defaults`, `aidoku` and `env` modules, and calls `get_manga_list`, `get_manga_details`, `get_chapter_list` and `get_page_list`. iOS doesn't allow JIT, so WasmKit interprets the code.
