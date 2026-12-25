# BW Autofill

A native macOS Bitwarden autofill tool.
Brings the 1Password `Cmd+\` Quick Access experience to Bitwarden.

*한국어: [README.ko.md](README.ko.md)*

## Requirements

- macOS 13 (Ventura) or later
- Bitwarden CLI (`bw`)

```bash
brew install bitwarden-cli
```

## Installation

### Build script (recommended)

```bash
git clone https://github.com/turtlesoup0/bitwarden_autofill.git
cd bitwarden_autofill
./scripts/build.sh
```

The bundle is produced at `dist/BW Autofill.app`.

```bash
# Install to ~/Applications (no admin password required)
mkdir -p ~/Applications
cp -r "dist/BW Autofill.app" ~/Applications/
```

Installing to `~/Applications` is recommended so the in-app **Run Update…** menu can replace the bundle without sudo. `/Applications` still works but requires admin rights for updates.

### Manual build

```bash
swift build -c release
# Binary: .build/release/BWAutofill
```

### Tests

```bash
./scripts/test.sh
```

Uses Swift Testing, so Xcode is not required. On a Command Line Tools-only setup, plain `swift test` can fail with `plugin for module 'TestingMacros' not found`; the script passes the plugin explicitly in that case. Tests run against a fake backend and never touch the real Keychain or `bw`.

## Usage

### First-time setup

1. **Log in from the terminal** (login runs in the CLI to avoid 2FA/interactive-prompt issues)
   ```bash
   bw login
   ```
2. Launch the app — a key icon appears in the menu bar.
3. Menu → **Unlock Vault** (`⌘U`) → enter the master password.
   - The session token is then stored encrypted in the Keychain and **auto-restored on the next `Cmd+\`**.

### Day-to-day

1. In any app or browser that needs a login, press `Cmd+\`.
2. Pick an entry and press `⌥Enter` → the ID is copied and the panel closes → paste.
3. Press `Cmd+\` again → the entry you just used is selected → `Enter` → password copied → paste.

The last entry is preselected only when you reopen the panel from the same app within 2 minutes. You can also expand an entry and copy with the mouse; the panel then stays open.

### Search panel shortcuts

| Key | Action |
|-----|--------|
| ↑ ↓ | Move selection |
| Enter | Copy password and close |
| ⌥Enter | Copy ID and close |
| → / ← | Expand / collapse entry (→ when the cursor is at the end of the query) |
| Cmd+R | Refresh (Bitwarden sync) |
| ESC | Close panel |

### App-context auto-detect

Pressing `Cmd+\` while Slack is focused auto-fills the search with "slack".
Supported apps include Slack, Spotify, Figma, Linear, Notion, GitHub, Teams, Discord, Zoom, and more.

### Result ranking

Results are sorted by match quality score:

| Match type | Score |
|---|---|
| Exact name match | 1000 |
| Name prefix match | 500 |
| Name substring match | 300 |
| Username or URL only | 100 |

Ties preserve the original order (Swift stable sort).

### Error feedback

The search panel distinguishes connection and parsing failures:

- **Vault not connected — unlock required**: `bw serve` is not running
- **bw serve no response**: server is up but the HTTP call failed
- **Failed to parse response**: JSON parsing error

All errors can be retried with `⌘R`.

When unlocking fails, the app distinguishes a wrong password, an unreachable server and a timeout (30 seconds).

### Offline use

The panel shows the entries it already has and syncs in the background. If the sync fails, the footer says so and the list stays usable.

For some accounts `bw unlock` needs a server sync after checking the password. In that case unlocking fails offline even with the correct password.

### Launch at login

Toggle it from the menu bar → **로그인 시 자동 시작**. A `-` mark means it still has to be allowed under System Settings → General → Login Items.

### Hotkey registration failure

If another app has already claimed `⌘\`, the menu-bar icon switches to `key.slash` and a warning item appears in the menu.

### In-app update

Menu bar → **Run Update…** triggers a Terminal session that:

1. `git pull --ff-only` in the chosen source repo
2. `./scripts/build.sh`
3. Quits the running app and waits for it to exit
4. Replaces the `.app` bundle **at its current location** (wherever it was running from)
5. Relaunches

On first use you'll be asked to pick your local `bitwarden_autofill` clone; the path is remembered in UserDefaults. Since the app bundle is locally built there is no code-signing/notarization workflow — Gatekeeper does not apply.

## Permissions

No system permissions are required. The global hotkey uses Carbon `RegisterEventHotKey` and the app only copies to the clipboard, so **Accessibility** is not needed.

If you granted Accessibility to an older build, you can remove it under **System Settings → Privacy & Security → Accessibility**.

## Security

- Passwords are never exposed as process arguments (they go through the `BW_PASSWORD` environment variable, invisible to `ps`).
- `bw serve` binds only to `127.0.0.1` (no external access).
- Session tokens are stored encrypted in the macOS Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`).
- Password copies are flagged with `org.nspasteboard.ConcealedType` so clipboard managers skip them.
- The clipboard is auto-cleared 10 seconds after a copy.
- **When the app quits, anything we copied that's still on the clipboard is cleared immediately** (matched by `changeCount`).
- Only a minimal environment is passed to subprocesses (`PATH`, `HOME`, `BW_SESSION`, and `BW_PASSWORD` when needed).

## How it works

```
            Cmd+\
              │
      HotkeyManager (Carbon)
              │
         AppDelegate
              │
   ┌──────────┼──────────┐
   ▼          ▼          ▼
BitwardenAPI SearchPanel AppContext
(bw serve    (NSPanel    Detector
 REST API)   + SwiftUI)
              │
              ▼ (on selection)
          Clipboard copy
  (Concealed + 10s auto-clear
   + cleared on app exit)
```

### Concurrency model

- `BitwardenAPI` is a Swift `actor` — internal state (`serveProcess`, `cachedItems`, `sessionToken`) is serialized.
- All HTTP calls use the async `URLSession.data(for:)` API (no actor-thread blocking).
- Subprocess waits use `DispatchGroup` + `withCheckedContinuation`, and a process is killed after 30 seconds.
- App quit uses `applicationShouldTerminate` + `.terminateLater` to avoid UI freezes.

## Project layout

```
bitwarden_autofill/
├── Package.swift
├── Info.plist
├── scripts/build.sh          # .app bundle build script
├── scripts/test.sh           # Test runner (works without Xcode)
├── Tests/BWAutofillTests/    # Swift Testing unit tests
└── Sources/BWAutofill/
    ├── App.swift              # SwiftUI app entry point
    ├── AppDelegate.swift      # Menu bar + event orchestration
    ├── HotkeyManager.swift    # Global Cmd+\ hotkey (Carbon)
    ├── BitwardenAPI.swift     # bw serve REST client (actor)
    ├── BitwardenBackend.swift # bw processes and HTTP (replaced in tests)
    ├── BitwardenModels.swift  # Entry model, status, errors
    ├── AppContextDetector.swift # Frontmost-app detection
    ├── SearchPanel.swift      # Floating panel + controller (NSPanel)
    ├── SearchViewModel.swift  # Search, selection, copy and sync logic
    ├── SearchView.swift       # Search UI (SwiftUI)
    ├── UpdateRunner.swift     # In-app update (runs scripts/update.sh in Terminal)
    └── SecurityManager.swift  # Keychain + clipboard security
```

## Design notes

### Why does login happen in the terminal?

`bw login` prompts for 2FA via an `inquirer.js` interactive prompt that is hard to drive reliably from a macOS app (you hit `ERR_USE_AFTER_CLOSE` and similar issues). `bw unlock` supports the non-interactive `--passwordenv` flag, so the app handles unlock itself.

### Why `--passwordenv` instead of stdin?

stdin injection is flaky across some `bw` versions (broken pipe on early close). The officially supported `BW_PASSWORD` environment variable is more reliable.
