# Zotero found again after a long uptime

Date: 2026-12-31. Bridge 0.2.8 (needs the owner's go to release) and Mac app 0.4.47.

## The problem

On the Mac mini, Zotero had run since 2026-12-03. On 2026-12-31 the iPad companion said "Zotero isn't running"
although Zotero was up; restarting Zotero fixed it.

Every client finds Zotero by the handshake file the bridge writes when it starts:
`$XDG_RUNTIME_DIR/oma-zotero/bridge.json`, else Zotero's temporary directory, which on macOS is the per-user
`$TMPDIR` (`/var/folders/…/T/`). macOS's `dirhelper` deletes a file in that directory whose access time is more than
three days old (directories stay; at boot it empties them all). Sources:
[dirhelper.c](https://git.saurik.com/apple/system_cmds.git/blob/a8daac8f698fa38f1ca3aaa2a3ed6ac20e5128e2:/dirhelper.tproj/dirhelper.c)
(`days = 3`, `st_atime < when`) and Apple DTS on
[developer.apple.com/forums/thread/71382](https://developer.apple.com/forums/thread/71382). The XDG Base Directory
spec allows the same for `$XDG_RUNTIME_DIR` after six hours unless the file's access time is updated.

The bridge wrote the file once. Three days without a reader and it was gone:

- the runner and the companion read the file on every call: "Zotero isn't running";
- the Mac launcher kept the handshake in memory, but re-read the file each time it opened, found nothing and forgot it:
  the same message, and `desktop.launchZotero()` brought Zotero forward instead of searching.

## The fix

1. **The bridge writes the file again every ten minutes** (`OmaBridge.HANDSHAKE_EVERY_MS`), the same content each
   time (token, port, pid and start time fixed at start), put in place by rename (`tmpPath`), folder 0700, file 0600.
   A deleted file or folder comes back within ten minutes, and the access time never gets old. `stop()` clears the
   timer and waits for a write under way before it removes the file, so a turned-off plugin leaves no file behind.
   This is the fix at the source; it covers the Omarchy launcher too.
2. **The Mac app keeps what it read and puts the file back** (works with bridge 0.2.7, so it ships first).
   `BridgeClient.reload()` no longer forgets the handshake when the file is missing (it still does when Zotero refuses
   the token, and at start). When the file is missing and Zotero answers an authorized `GET /oma-zotero/ping` with the
   token it holds, the app writes the bytes it read back (folder 0700, file 0600, by rename): when the launcher opens
   and every ten minutes. The runner and the companion, which read the file, work again.
   Not written back when: Zotero doesn't answer (quit), answers 404 (the plugin was turned off), answers 401 (a new
   token), answers with other versions than the file names (Zotero or the plugin was updated), or a file appeared
   meanwhile (the rename is `RENAME_EXCL`, so a file Zotero writes while it starts always wins). In each of those
   cases, and when a call finds nobody on the port while the file is gone, the app forgets the handshake, so the token
   is not sent to that port again until a file names it (code review, 2026-12-31). A timeout keeps it for the next try.
   Nothing reads `pid` or `startedAt`, so a same-version restart racing a restore can't mislead a client.

## Not done, and why

- **Moving the file out of `$TMPDIR`** (e.g. Application Support): every client (Swift, runner, companion, QML, scripts)
  would look in two places for a release cycle, and a file outside a temp dir outlives a crash. With the rewrite, the
  temp dir is fine.
- **Probing Zotero's port when the file is gone**: without the token no route works, so it could only change the
  message. With both fixes the file is back within ten minutes.

## Tests

- `tests/bridge-handshake.test.js`: modes and content, the ten-minute rewrite brings a deleted file back with the same
  bytes, a failed write is logged and the timer goes on, stop clears the timer and removes the file, a stop during a
  write leaves no file, a stopped bridge schedules nothing.
- `macos/ZoteroLauncherTests/HandshakeTests.swift` (`HandshakeKeeperTests`): a missing file keeps the handshake, a
  refused token or a fresh start forgets it, a new file wins, the file comes back byte for byte (0600, folder 0700)
  after an authorized ping with the same versions, it stays gone and the token is forgotten on zoteroDown,
  bridgeMissing, unauthorized or other versions, a timeout keeps it for the next try, no ping while the file is there or
  nothing was read, a file Zotero wrote meanwhile (or one already there) is never written over.
