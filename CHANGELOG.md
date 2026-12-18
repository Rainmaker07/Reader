# Changelog

## [0.2.0]

### Added
- Downloads and offline reading: download chapters per title, a queue and storage screen, delete-after-reading, and offline fallback on title pages.
- Per-source settings screen (Aidoku `settings.json`), plus website, cookie and uninstall tools for every source.
- Aidoku filters and home pages (2025 API) and filters for legacy sources.
- Library basics: shelves, unread counts, sort and unread-only filter, update checks (also in the background), new-chapter notifications, backup and restore.
- Aidoku web view and canvas APIs.
- Automatic request rate limiting with 429 backoff (Normal, Gentle or Off in Settings).
- Paperback Cloudflare bypass hooks.
- Privacy and legal notice (first launch and Settings), `PRIVACY.md`.
- Unit tests and a tag-triggered release workflow.

## [0.1.0]

- First build: SwiftUI reader with Liquid Glass styling, MangaDex and local files, Paperback (JavaScriptCore) and Aidoku (WebAssembly) extension runtimes, Cloudflare web view.
