# Changelog

## [0.13.0]

### Fixed
- Restricted titles stay hidden after their extension is removed, and extensions installed from a file can be restricted.
- Marking chapters as read no longer fills History or Continue Reading.
- With several translation groups, next and previous move to another chapter, and each chapter counts once as unread and is downloaded once.
- Paperback series that restart numbering in each volume are listed in order.
- A failed chapter refresh says why instead of "Offline".
- The library says why a filtered view is empty.
- Moving a title to another source keeps its translation language.
- New-chapter notifications leave out titles hidden by the setting.
- Titles renamed in the library show that name in History, Downloads, the reader and the title page.
- Restoring a backup and adding a repository show that they are working.
- One Tags entry in the library's long-press menu.
- Deleting several downloads, cancelling all downloads and removing a tagged favorite ask first.
- In right-to-left reading the chapter buttons point the same way as the slider.

### Improved
- Long webtoon pages are no longer decoded twice, and downloads for pages you skipped are stopped.
- Smoother library scrolling, History and title pages; less stutter when leaving the app.
- Auto-scroll waits for pages that are still loading.

## [0.12.3]

### Fixed
- Downloads also leaves out restricted titles when the setting that hides them is on.

## [0.12.2]

### Fixed
- History also leaves out restricted titles when the setting that hides them is on.

## [0.12.1]

### Changed
- Continue Reading cards are smaller, so two fit side by side.

## [0.12.0]

### Added
- The reading mode you pick is remembered for each title.
- Continue Reading row at the top of the Library.
- Webtoons can be pinched to zoom (double tap in the middle too), and tapped at the top or bottom to scroll.
- Tap the title in the reader for the chapter list.
- Select several titles to tag, mark, download or remove them, or several chapters to mark and download them.
- Library layout: large covers, small covers or a list.
- Chapter filters on a title's page: unread only, downloaded only and translation groups.
- New chapters can be downloaded by themselves, for all titles or single ones, only on Wi-Fi if wanted. The download queue survives closing the app.
- Move a title to another source and keep your progress, tags, name and favorite chapters.
- Backups include your settings, reading statistics and each title's choices.
- Reader brightness, cropping of empty page borders, and auto-scroll with adjustable speed.
- Private Reading: nothing is added to history, progress or statistics while it is on.
- Reading statistics with a chart of the last 30 days, totals and streaks.
- Translation from Japanese and Chinese as well as Korean.

### Changed
- Settings are split into pages.
- The title page's main button says which chapter it opens.
- Removing a title from the library asks first.
- Double tap zooms only in the middle of a page, so the sides only turn pages.

## [0.11.4]

### Changed
- Clearing the history, or removing a title from it, asks first and says that the chapters become unread again. Uninstalling from the Extensions screen asks first too.
- Downloads are listed in the order they are fetched, and failed ones can be tried again one by one or all at once.
- After restoring a backup, the message counts favorites and says what didn't work and why.

### Fixed
- Going on to a chapter that was only partly read started it at page 1 and lost your place in it. It now opens where you left it.
- A source that lists a chapter twice could cause a "new chapters" notice at every check, and a wrong unread count.
- New chapters were missed when a source removed as many old ones at the same time.
- On a source's Home page, Reload and picking a list from the menu did nothing visible, and typing in its search field showed a loading spinner before anything was searched for.
- Restoring a backup could add a second tag with the same name, and left unread counts out of date.
- The search through all sources could show empty rows for sources whose results are all hidden.
- Reading no longer keeps the covers of all your favorites in memory.

## [0.11.3]

### Fixed
- Choosing a favorite's cover in a webtoon only showed the top of each long page. Long pages are now split, so every panel of the chapter is in the grid, and a tile opens at its own spot. The arrows go down a long page before moving to the next one.

## [0.11.2]

### Changed
- An empty Library screen no longer mentions hidden titles.

## [0.11.1]

### Changed
- An empty Favorites screen explains how to add a chapter and no longer mentions hidden favorites.

## [0.11.0]

### Added
- Settings › Covers › Cover Quality: Data Saver, Standard (as before) or High. High asks sites for a larger cover where the app knows how, and falls back to the normal one.
- Tap the cover on a title's page to see it on the whole screen, in the best size its site has, and zoom in.
- Arrows for the previous and next page while choosing a favorite's cover.

### Fixed
- Choosing a favorite's cover could stop showing pages after the first nine. The page tiles are now made small instead of loading every page at full size, and one that fails says so.

## [0.10.0]

### Added
- Choose a part of any page as a favorite chapter's cover: touch and hold the favorite, or use the menu in the reader, then drag and pinch the page behind the frame.
- Keep scrolling into the next chapter: pull past the end, feel the resistance, and let go. Settings › Reading › "Scroll On to Next Chapter" brings the page with the Next button back.
- Chapters opened from Favorites go on to the next favorite, in the order shown on screen, instead of the title's next chapter. It can be turned off in Settings, in Favorites and in the reader.

### Changed
- Favorites looks like the library: a grid of covers with tag chips to filter by. The button at the top groups them by manga or by tag.

## [0.9.0]

### Added
- Favorite chapters, with their own tab. Touch and hold a chapter, or use the menu in the reader, to add it, and give it tags on the spot. The Favorites tab groups them by manga or by tag and can be searched. Tap one to read it.
- Favorites are part of backups and are sealed with an encrypted library.

### Changed
- Search is part of Browse now: its search field looks through all sources at once. The tabs are Library, Browse, Favorites, History and Settings.
- The setting that hides restricted titles from the library covers Favorites too.
- Tags used only by favorite chapters don't take up space in the library's tag row.

## [0.8.0]

### Added
- Translate Korean to English in the reader with the translate button at the top. Text is read and translated on the device with Apple's text recognition and translation, without Apple Intelligence or an outside service. iOS asks once to download the two languages.
- Tap a translated bubble to see the original, and again for the translation. The next pages are translated while you read, and translated pages are kept (sealed when the library is encrypted).

## [0.7.1]

### Changed
- Webtoons always scroll from top to bottom, whatever the default reading mode is and even when "Let Sources Choose the Mode" is off. Titles tagged webtoon, long strip, manhwa or manhua count too, unless their source sets a left or right direction. The mode can still be changed in the reader.

## [0.7.0]

A second review of the whole app for bugs and slow spots.

### Faster and smoother
- Library: kept covers are read and decoded once instead of on every redraw, filters and tag counts are worked out once per redraw, and cover shadows and badges are cheaper to draw.
- A title's chapters show as soon as they arrive instead of waiting for its description. Newer Aidoku sources load both from one visit to the site.
- Reader: the next pages of downloads, archives and PDFs are prepared ahead. PDFs stay open while reading.
- An encrypted library is only written again when something changed.
- Checking covers for changes no longer downloads unchanged ones again when the site supports it.
- Browsing a source doesn't wait for its filters. Downloads are read side by side at launch.
- Aidoku sources: less copying of text and data, and quicker page processing.

### Fixed
- Importing a folder of CBZ or PDF files, or of image folders, now adds it as a series. Before, it never appeared.
- Paperback extensions: repeating timers never ran; web addresses and MD5 of non-English text could come out wrong; an extension that failed to start while offline is started again when used.
- Browse: a list opened from a source's home page could show something else. Scrolling no longer stops at a page of titles already listed.
- Filters that start with something selected can be cleared.
- Text typed into an extension's settings is kept when saving or going back right away.
- The passcode keypad comes back by itself when the wait after wrong codes is over.
- Renaming a title and restoring a protected backup could do nothing after tapping the button.
- Covers of your own files could go missing after an app update, or stay old after files were replaced.
- Chapters a source lists twice show once. Marking chapters as read keeps the time they were really read.
- Notifications no longer name hidden titles.

## [0.6.2]

### Added
- Settings › Reading › "Let Sources Choose the Mode": turn it off to open every title in your default reading mode, even when its source marks it as vertical or webtoon.

## [0.6.1]

### Added
- Rename a title in the library: touch and hold it and choose "Rename…". The source's own name can be restored from the same place.

## [0.6.0]

### Added
- Library covers are kept on the device and show as soon as the library opens. Each one is compared with the site once per launch, in the background, and replaced if it changed.
- Settings › Content: a setting that hides restricted titles from the library screen even when the app is fully unlocked.

## [0.5.1]

### Fixed
- Passcode keypad: taps sometimes didn't register even though the button lit up. Only the digit itself was tappable; now the whole circle is. A tap made just after a wrong code is no longer thrown away.

## [0.5.0]

A review of the whole app for bugs and slow spots.

### Faster and smoother
- Extensions start side by side at launch and appear as they are ready, instead of all at once after the last one.
- Pages of newer Aidoku sources download several at a time. They used to load strictly one after another.
- Paperback extensions receive pages as raw bytes and decode text natively, instead of converting everything to base64 and back in JavaScript. Their saved values are kept in memory.
- Lists no longer decode every title again on each redraw, and turning a page no longer rebuilds the library screen behind the reader.
- With library encryption on, saving while you read happens in the background.
- A title shows its saved chapter list immediately while a fresh one loads, and isn't loaded again every time you come back to it.
- Library updates check five titles at a time without waiting for the slowest of each group.
- Long webtoon strips are decoded by their width, so they stay sharp, and pages keep their height while scrolling back.
- Dragging the page slider jumps when you let go, instead of loading every page in between.
- Launch no longer opens a web view to read the browser name each time.

### Fixed
- Reader: switching chapters quickly could show pages of the wrong chapter or save the reading position for the wrong one; a webtoon with a short last page was never marked as read; "Delete After Reading" could remove a chapter that was still open.
- A failed extension update deleted the version that worked. Updates are now prepared separately and swapped in only when they start.
- Refreshing repositories while one is unreachable emptied its extension list.
- Uninstalling an extension now removes its settings, as the message says.
- Importing a file that is already in the library folder deleted it. If the folder can't be read, local titles are no longer removed from the library.
- Turning library encryption off could lose the last unsaved change, and a background refresh could overwrite newer reading progress. Locking now also empties the stored web images, and choosing "Both required" removes the Face ID copy of the hidden-content key.
- Downloads: running out of background time emptied the queue; it now continues when you return. Pages are tried three times.
- Library updates: chapters read during an update came back as unread, a refresh without a connection counted as done, and an empty answer from a source reset the counts.
- "Continue" goes to the next unread chapter instead of simply the next one. Removing history updates the unread counts.
- Leaving a screen before it had loaded showed "offline", "cancelled" or a broken cover when you came back.
- Browse: loading more results mixed in text or filters changed since the search; a later page that failed threw away the earlier ones; "No Results" flashed before the first load.
- Search says when nothing was found.
- Number filters turned "1" into "1.0" while typing; switching a simple filter off excluded instead of clearing it.
- Covers missing right after launch for sources that need special headers.
- Paperback "Madara" sources whose site answers 404 at the title address the extension builds: with "Use Post IDs" on, the chapter list and the chapters are found through the title's number instead. The request log shows where a redirect led.
- Damaged archives, broken extension packages and impossible numbers from a source give an error instead of closing the app.
- Several requests that hit the same site check share one check, and no check opens during a background refresh.

## [0.4.6]

### Fixed
- Sites that only give real answers to clients that run JavaScript (they set a cookie from a script in their pages, and until then answer with odd 404, 410 and 403 pages). When a page carries such a script and the cookie is missing, Reader opens the page once in a hidden web view so the script runs, keeps the cookie it sets, and sends the request again.
- Covers and pages that answered 403 because the image server wanted to know which site asked: Reader now retries with a Referer for the site. A plain "Forbidden" for an image no longer opens the Cloudflare check window.
- Titles whose address 404s without a closing slash: Reader retries with the slash.

## [0.4.5]

### Fixed
- WordPress "Madara" sources whose first listing page only works without `/page/1/` (it answers 404, so the list came up empty): Reader now retries the plain address.
- Madara sources that closed the old `?s=…&post_type=wp-manga` search (HTTP 410 "Content removed") and search at `/search/<code>/<text>/` instead: Reader reads the code from the site's home page (or its own scripts) and searches there.

## [0.4.4]

### Fixed
- Cloudflare sites that accept the check in the web view but still refuse the app afterwards. When a request is still blocked right after the check was passed, Reader now makes that site's requests from inside a web page of the site itself, the same way a browser does, instead of through the plain network layer. If that doesn't help either, it goes back to the old way.

## [0.4.3]

### Changed
- The app is now called Hardback: on the Home Screen, in TestFlight, in the Face ID prompt, in the Files folder and in every message you see in the app. The bundle identifier, project and code names stay as they were.
- A more realistic app icon (light and dark): paper pages with depth and shadows, frosted-glass pages behind, and recessed panels, with the panels now centred on the page.

## [0.4.2]

### Added
- Browse: swipe left on an installed source to uninstall it (after a confirmation).
- Request Log: copy a single request. Swipe an entry left, or press and hold it, to copy that request (or just its address).

### Fixed
- Sites behind a Cloudflare check that kept answering 403 even after the check was passed. Reader now takes its User-Agent from Safari's web engine itself instead of building one by hand, so the check, the cookie it grants and the later requests all match what Cloudflare expects. Requests also send a language header, and page requests to checked sites send an Accept header like a browser. If a site still blocks you after this update, clear its cookies (Settings › Network) and open it once more.

## [0.4.1]

### Changed
- Search is a regular tab in the bar again, not a separate pill.
- Opening the Search tab no longer pops up the keyboard. Settings has "Open Keyboard in Search" to bring the old behaviour back.
- Smoother reading with library encryption on: the sealed library is saved a few seconds after the last change instead of after every page turn.

## [0.4.0]

### Added
- Library encryption (Settings, App Lock, Library Encryption). Turning it on moves your library, reading progress and shelves out of the database into sealed files that are opened in memory only while the app is unlocked. Downloaded pages and saved chapter lists are sealed as well. Everyday titles use a key that background refresh can still read, so new-chapter checks keep working while locked. Hidden titles use a second key that only your main passcode (or Face ID) releases, so the restricted passcode can never open them. The old database is removed the next time the app starts, after the sealed copy has been checked. Cover and search caches are cleared every time the app locks.
- Password-protected backups. Back Up Library asks for an optional password and encrypts the file with it; restoring asks for the password. With library encryption on, a backup needs a password.
- Downloads and covers now use stronger iOS file protection ("complete unless open").
- Export-compliance flag and a privacy manifest, ready for TestFlight.

## [0.3.0]

### Added
- Telemetry flags for sources. Reader watches where each extension sends requests while you use it, and the web addresses in its code, and tags sources that send data to servers other than their own site: "Telemetry" (an analytics or telemetry address), "Sends data" (POST or similar to another site) or "Possible telemetry" (an address in the code, not seen used). The tag shows in Browse and Extensions, and each source's settings have a Privacy section listing the hosts. Only host names and request paths are kept, on your device.
- A second, restricted passcode (Settings, App Lock). It opens Reader with restricted content hidden: restricted extensions and titles are removed from Browse, search, the library, tags, history, downloads and the extension list, and the settings that could undo this (App Lock, backup, the content switch) are hidden. The main passcode and Face ID open everything, unless "Both required" is on, where the passcode you type decides. The restricted passcode must differ from the main one and have the same length.

## [0.2.0]

### Added
- Paperback extensions now have their settings screen. Source Settings shows an "Extension Settings" page for extensions that provide one (0.9 settings forms and 0.8 source menus): toggles, pickers, text fields, steppers, buttons, links and nested pages. Changes are handed straight to the extension, which keeps the values itself.

## [0.1.12]

### Fixed
- WordPress "Madara" sources whose site has closed the old `admin-ajax.php` chapter list (it answers HTTP 400 with `0`) now load chapters: the app looks up the manga's page and reads its `ajax/chapters/` list instead, or the chapters in the page itself.

## [0.1.11]

### Fixed
- Paperback extensions that send a `URLSearchParams` request body (common in WordPress "Madara" sources fetching chapters via `admin-ajax.php`) now send it as a proper form body instead of scrambled data, which sites answered with HTTP 400.

## [0.1.10]

### Added
- Source Settings has a Request Log: the latest requests a source made, what it sent and what the site answered (kept in memory only, no headers or cookies), with a Copy All button for bug reports.

### Removed
- The built-in MangaDex source and its settings. Reader now ships with only the Local source; add others through extensions. Titles already in your library from MangaDex stay listed but can't load until a matching source is installed.

### Fixed
- "Open Website" and "Clear Cookies for This Site" now work for sources that don't list a website: Reader remembers the first site each source contacts. (The button appears after the source has made a request once.)

## [0.1.9]

### Changed
- The Search tab opens with the search field active and the keyboard up.

## [0.1.8]

### Added
- Bot checks are now passed quietly: when a site (or a Paperback extension, with a "WAF", "captcha" or "challenge" error) hits a check, Reader first tries to clear it in a hidden web view and retries. Only if that fails does the visible page open.
- Recognises more firewalls than Cloudflare (small HTML check pages on 403, 429 and 503 responses).

## [0.1.7]

### Changed
- Reader loads pages ahead of you: the next 10 pages download in the background (three at a time, at low priority), and the next 3 are decoded, so pages are ready before you scroll to them. Pages already loaded appear on the first frame, with no spinner.
- The next chapter's page list and first pages are fetched near the end of the current chapter, so it opens instantly.
- Off-screen pages release their memory and come back from the cache, so long webtoons stay light. Background loading shrinks in Low Power Mode and stops when you close the reader.

## [0.1.6]

### Changed
- Faster search and browsing for every source: the first page of recent searches and listings now appears instantly from the last visit while a fresh copy loads.
- Cover thumbnails and reader pages no longer wait in the request queue with API calls, so covers appear much sooner. Covers already seen show on the first frame.
- MangaDex search asks for less data (no author lookup, 24 results per page).
- "Clear Image Cache" in Settings now also clears saved search results.

## [0.1.5]

### Added
- App lock: Face ID, a separate passcode, or both (either one, or both required), with a "lock after" delay and a blank app-switcher screen.
- Library tags: coloured chips with counts, a tag editor, and tagging from the title page or the library.
- Title pages show five genres and hide the rest behind "Show more".
- Paperback repositories that name bundles `source.js` now install correctly.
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
