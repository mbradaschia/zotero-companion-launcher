Zotero is found again after a long uptime, without restarting Zotero.

**Install or update** (macOS 14 or newer; Zotero 10 with the bridge plugin). From 0.3.1 on, the menu bar offers it
(*Update to 0.4.47…*); otherwise:

```bash
curl -fsSL https://github.com/mbradaschia/zotero-companion-launcher/releases/download/macos-v0.4.47/install.sh | bash
```

Updates keep your configuration: they replace the app and the runner's own folder, never your settings, prompts,
taxonomies, saved searches, API keys or hotkey. The bridge (0.2.7) and the prompt runner (0.3.5) are unchanged.

**Zotero is found after a long uptime.** The Zotero plugin tells the app where Zotero listens, and with which token,
in a small file it writes when Zotero starts, in the temporary folder. macOS deletes a file there that nobody has read
for three days, even while Zotero runs. After a long uptime the launcher, the AI runner and the iPad companion said
"Zotero isn't running" until Zotero restarted. The app now keeps what it read when the file goes missing and, once
Zotero still takes its token, writes the file back as it was: when the launcher opens and every ten minutes. The
runner and the companion find Zotero again too. The next bridge release (0.2.8) fixes it at the source: the plugin
writes the file again every ten minutes.
