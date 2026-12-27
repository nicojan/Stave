# Web app shortcuts, and features borrowed from open-source browsers

Research and measurements, 2026-12-27. Asked for by Nico: Stave's shortcuts must not get in the way of Google Docs, as Zen's do, and good ideas from open-source browsers are welcome. "Measured" means seen on real WebKit on macOS 27.3; "read" means read in the source or documentation named.

## Who gets a key first

- **WebKit (read in `WebViewImpl.mm`, and measured).** While a page has the keyboard, `WKWebView.performKeyEquivalent` offers it every ⌘ and ⌃ key before the menus. A key the page doesn't use (`preventDefault`) comes back through `NSApplication.sendEvent` as the same event, and local event monitors see it a second time. Two keys never come back: ⌘. (WebKit turns it into Cancel) and ⌃Tab.
- **Chrome (read: `accelerator_table.cc`, `browser_command_controller.cc`).** It keeps new tab, window and private window, close tab and window, reopen, next and previous tab, and Quit. The page is offered everything else first, ⌘1–9 included. A page showing something full screen is offered nearly everything.
- **Firefox (read: `browser-sets.inc.xhtml`).** The same idea with `reserved="true"` on nearly the same keys.
- **DuckDuckGo for macOS (read: `MainViewController.swift`).** Keeps ⌘R and ⌘1–9 as well. Not followed: Google Sheets uses ⌘R (fill right) and ⌘2–5 (bold, italic, underline, strikethrough).
- **Zen.** The complaints are filed issues: ⌘S for the sidebar lost to Docs (9628), ⇧⌘C opened Docs' word count (9903), a "use both" default ran a Docs key twice as a browser command (17028).

**Stave's rule:** Chrome's list is Stave's, the page is offered everything else first, and nothing ever runs twice. `ShortcutCommand.precedence` holds the list, `ShortcutRouter` the rule, `ShortcutKeyMonitor` the events. `ShortcutRouterTests.googleKeys` lists every Mac shortcut in Google's own help pages for Docs, Sheets and Slides that shares a key with Stave's; a new Stave shortcut that takes one of them ahead of the page fails the test.

**The other half is focus.** The page can only be offered a key while it has the keyboard, so going to a tab on purpose (a click, a link, ⌘1–9, ⌃Tab, ⇧⌘T, the command bar, ⌘W's next tab) gives its page the keyboard. The arrow keys and ⌫ in the sidebar keep it there.

**What this costs:** in Sheets, ⌘2–5 and ⌃2–5 format cells instead of switching tab or workspace. ⌃Tab, ⇧⌘], and the other digits still switch.

## Borrowed features

Behaviour only; no code was copied from any project.

| Feature | Seen in | How Stave does it |
|---|---|---|
| Two-finger swipe back and forward, pinch zoom | every Mac browser | public `WKWebView` switches, off by default |
| Picture in Picture | Safari, DuckDuckGo | private preference `allowsPictureInPictureMediaPlayback`; measured: no video supports the mode without it |
| Sound waits for a click | Safari, Firefox, DuckDuckGo | public `mediaTypesRequiringUserActionForPlayback`; Settings ▸ General turns it off, for pages opened afterwards |
| `https` first, `http` when that fails | Safari, DuckDuckGo, Chrome | public `preferredHTTPSNavigationPolicy` (macOS 15.2+), only for public names on the standard port |
| Speaker on a tab, click to mute | every browser | private `_isPlayingAudio` and `_setPageMuted:`; no shortcut, since Firefox's ⌃M is New Slide in Google Slides |
| "Leave this page?" for unsaved work | every browser | private `_tryClose` and the `beforeunload` UI delegate call. Measured: WebKit doesn't ask when a page goes to another site, so Stave asks before allowing that navigation. WebKit also reports a page closed after 50 ms without an answer (`tryCloseTimeoutDelay`), so Stave waits for a script sent behind the question instead |
| Switching workspaces returns to the tab you were on | Arc, Zen | the window remembers each workspace's tab |
| A hidden tab with typed, unsent text stays loaded | Chrome | a script in its own world that answers yes or no |
| Copy an address without tracking | Firefox, Brave | Stave's own short list of parameters |

Every private piece is behind a check that it exists; without it the feature is absent and nothing else changes.

## Looked at and left

- **Save Page (⌘S).** Easy (`createWebArchiveData`), but a web archive opens only in Safari and Stave. Chrome saves HTML with its files, which WebKit has no public call for.
- **Stripping tracking from every link.** Safari does it in private windows. It can break sign-in redirects, so it needs a switch and real-site testing first.
- **"Do not ask" for a page that overrides shortcuts** (Firefox's per-site permission). Blocking it broke Backspace in Docs for Zen users (7150). Worth it only if a site turns out to misuse the page-first rule.
- **Reader mode, split view, Glance, extensions:** already placed in later releases by the design.

## Known limits

- A page that answers nothing for a second (three for a hidden tab, a window or a quit) is closed without a question.
- On a page stuck in a script, the first key press is lost; after about three seconds WebKit gives the page up and Stave's shortcuts work.
- Deleting a profile doesn't ask about unsaved work (its own question names what goes). Everything else that ends a page does: closing, removing or resetting a tab, its pop-ups, closing a window, quitting, deleting a workspace, reloading, a link and a typed address. One "Cancel" stops the whole thing.
- Back and Reload in the page's own context menu are WebKit's, and count as the page leaving: on a page told to stop asking they do nothing while it holds unsaved work. The menus and shortcuts always ask.
- Text typed inside a frame of a page (an embedded form) doesn't keep a hidden tab loaded; text typed in the page itself does.
