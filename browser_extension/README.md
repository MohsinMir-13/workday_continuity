# Workday Continuity Capture (browser extension)

Saves the current page, selected text or a link to the Workday Continuity desktop app. It talks only to `127.0.0.1` on your computer. Nothing is sent over the internet.

## Build and test

```sh
npm install
npm test           # type-check and run 35 tests
npm run build      # dist/chrome (Chrome, Edge) and dist/firefox
```

## Install for development

- **Chrome / Edge**: `chrome://extensions` → Developer mode → *Load unpacked* → `dist/chrome`.
- **Firefox**: `about:debugging` → *This Firefox* → *Load Temporary Add-on* → `dist/firefox/manifest.json`. Firefox may ask you to grant access to `127.0.0.1` in the extension's permissions.
- **Safari**: not built here. On a Mac run `xcrun safari-web-extension-converter dist/chrome`, open the generated Xcode project, sign it and enable the extension in Safari settings. Test the bridge: Safari origins use `safari-web-extension://`, which the app accepts.

## Pair with the app

1. In the app: **Settings → Browser extension**, switch the bridge on (desktop only).
2. Press **Generate code**. The 8-digit code works once and expires after two minutes.
3. In the extension options page, enter the code.

Revoke a browser at any time in the same Settings section.

## Use

- Toolbar button: choose *Bookmark*, *Research*, *Task* or *Note*, edit the title, add a description, folder, project and tags, and save. Selected text is quoted and attached with the source link.
- Right-click menu: *Save page*, *Save selection* or *Save link*.
- Folders are category paths such as `Knowledge/Bookmarks/Suppliers`; the list is read from the app.
- If the app is closed, captures wait in the extension and are sent every minute and on browser start. Each has a fixed id, so a retry never creates a duplicate.

## Limits

- No voice input in the extension (browser popups cannot reliably ask for the microphone). Dictate inside the app instead.
- The pairing token is kept in `chrome.storage.local`, which the browser does not encrypt.
- Tracking parameters (`utm_*`, `fbclid`, `gclid`, …) and URL credentials are removed before saving. Only `http(s)` pages can be saved as links.
- Not tested in real browsers yet, only against a model of the app's HTTP interface.

## Voice dictation (0.3)

The popup's **Dictate** button opens `voice.html` in a tab (a popup closes the moment the browser shows the
microphone prompt, so dictation needs a real page). Speech is recognised **on the device**
(`processLocally`). A browser that cannot do that is refused unless you tick *Allow my browser's online
speech service*, which sends audio to the browser vendor. Firefox has no speech recognition API; the page
still works for typing. The recogniser never restarts itself: when the browser ends a session it stops until
you press the button again.

The text goes to the app as `kind: "auto"`; the app's own parser (the same one as the quick-capture box)
decides whether it is a task, note, grocery list or reminder and sets the date, project and tags. Dictated
text is kept verbatim in the item body.

## Tests

* `npm test`: 45 unit tests (protocol, queue, service, dictation).
* `npm run e2e`: builds the extension, loads it into a real Chromium with `--load-extension`, and drives the
  real popup, options and voice pages against `e2e/sim_bridge.mjs`, a Node stand-in that applies the same
  rules as `lib/bridge/extension_bridge.dart`. Real browser speech recognition is **not** exercised (a
  scripted fake recogniser is injected); try dictation by hand once in Chrome.
