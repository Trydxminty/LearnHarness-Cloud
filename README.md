# LearnHarness-Cloud

Run [LearnHarness](https://github.com/amosblomqvist/learnharness) on an always-on Windows laptop and use the same chats and knowledge graph from any device (Arch desktop, iPhone, anything with a browser), privately over Tailscale.

```
iPhone (Safari) ─┐                     Windows laptop
Arch (browser)  ─┼── Tailscale ──► https://laptop.<tailnet>.ts.net
other devices   ─┘   (private,          │  tailscale serve (HTTPS)
                      encrypted)        ▼
                                  127.0.0.1:3000  LearnHarness (next start)
                                        │  runs as local user "learnharness"
                                        ▼
                                  C:\LearnHarness\data   ← the one copy of your graph
```

There is **one server and one copy of the data**. Every device is just a browser pointed at it. Nothing is exposed to the public internet.

## Why this design

- **No iOS app needed.** All of LearnHarness's agents, graph pipeline and files run in its Next.js server. An app would just be another front end for that server, and Safari already does that job.
- **Tailscale, not port forwarding.** LearnHarness has no login: anyone who reaches it can read everything and spend your API keys. Tailscale limits access to your own devices.
- **Tailscale Serve works with LearnHarness's same-origin check.** I checked both codebases. Tailscale Serve keeps the original `Host` header and adds `X-Forwarded-Proto: https`. Next.js uses that header to build the request URL as `https://…`, which matches the `Origin` Safari sends. `LH_ALLOWED_HOSTS` allows the `*.ts.net` name. Without that header, every chat message would be refused as "cross-site".
- **Separate service account.** The agent's read-only file tools look in the *server user's* home folder. Running as a dedicated `learnharness` account means they see only the study folders you copy there (see step 4), not the rest of the laptop.
- **Locked-down folders.** Folders made in `C:\` let every local account modify them by default. Setup limits `C:\LearnHarness` to admins, SYSTEM and the service account (which can write only `data`, `logs` and Next's cache), so other accounts on the laptop can't read your chats or tamper with what the service and the update task run.
- **Bound to `127.0.0.1`.** Only Tailscale Serve can reach it, not other devices on your Wi-Fi. (`localhost` can mean only `::1` on Windows, which Tailscale would miss.)

## Setup

### 1. Tailscale everywhere
- **Laptop:** `winget install --id Tailscale.Tailscale -e`, then sign in. In the tray menu, turn on **Preferences → Run unattended** so it stays connected when no one is logged in.
- **Arch:** `sudo pacman -S tailscale && sudo systemctl enable --now tailscaled && sudo tailscale up`
- **iPhone:** install Tailscale from the App Store and sign in to the same account.
- **Admin console → DNS:** enable **MagicDNS** and **HTTPS Certificates**.

### 2. Prerequisites on the laptop
SSH in from Arch (as an admin account) and install:
```powershell
winget install --id Git.Git -e
winget install --id OpenJS.NodeJS -e      # upstream builds with Node 26
winget install --id NSSM.NSSM -e
```
Close the session and reconnect so the new PATH applies.

### 3. Install
```powershell
git clone https://github.com/trydxminty/LearnHarness-Cloud C:\LearnHarness-Cloud
cd C:\LearnHarness-Cloud
powershell -ExecutionPolicy Bypass -File .\windows\setup.ps1 -ConfigurePower -AutoUpdate
```
The script runs without prompts, so plain `ssh` works. It creates the `learnharness` account with a long random password (nobody signs in as it; the password goes straight to the service and isn't stored), builds LearnHarness `v0.7.0`, registers the service and runs `tailscale serve`. `-ConfigurePower` stops the laptop sleeping on AC power or when the lid is closed. If the laptop's firmware or vendor app has a battery charge limit (often 80%), turn it on too.

### 4. Bring over your existing data (optional)
From Arch, with the desktop app closed:
```bash
./linux/migrate-desktop-data.sh you@laptop
```
This copies `~/.config/LearnHarness/data` and `auth.json` (API keys). **Afterwards, use the browser on Arch too, not the desktop app.** Two servers on separate copies will drift apart, and two servers on one copy can corrupt it.

**Your study files need copying too.** The graph only records file names (`Homework/HW_2.pdf`); the tutor opens the files themselves from its home folder, `C:\Users\learnharness`. Importing a file in the graph view doesn't keep it either: only its text goes into the graph. So keep your course folders synced from Arch:
```bash
./linux/sync-files.sh --install server
```
This adds a systemd user timer that every 5 minutes copies new and changed files from the folders listed in `~/.config/learnharness-sync/folders` (paths under your home) to the same path under `C:\Users\learnharness`, e.g. `~/Documents/Academics/…` → `C:\Users\learnharness\Documents\Academics\…`. It only adds and updates: deleting or renaming a file on Arch leaves the old copy on the laptop. Dot files, `node_modules` and `__pycache__` are skipped. If the laptop already has the files, run `sync-files.sh --seed` before installing so it doesn't send everything again.

### 5. Use it
- Open `https://laptop.<tailnet>.ts.net` (the script prints the exact address).
- **iPhone:** Safari → Share → **Add to Home Screen**.
- **Models:** API keys and custom endpoints work the same as on desktop. Copilot and Grok sign-in use device codes, so they work from any device. ChatGPT sign-in sends the browser back to `http://127.0.0.1:<port>`, which only exists on the laptop, so from another device the tab fails and the option stays grayed out for 3 minutes. From Arch, run `./linux/chatgpt-signin.sh server` first, then click Connect: it forwards that port over SSH. Sign-in is needed once; the token refreshes on the server after that. **Claude Code:** install the CLI on the laptop (`winget install --id Anthropic.ClaudeCode -e`) and re-run `setup.ps1`; it copies `claude.exe` to the `learnharness` account's `~\.local\bin`, where LearnHarness looks. To sign it in, run `claude setup-token` on any computer where you use Claude Code, then on the laptop run `.\windows\set-claude-token.ps1` (over `ssh -t`) and paste the token. It's stored in the service's registry settings, readable only by admins and the service account. Turn on Claude Code under Settings in LearnHarness.

## Day to day

| Task | Command (on the laptop) |
| --- | --- |
| Status | `nssm status LearnHarness` |
| Restart | `nssm restart LearnHarness` |
| Logs | `Get-Content C:\LearnHarness\logs\server.log -Tail 50 -Wait` |
| Auto-update | Weekly (Sundays 04:00, as SYSTEM) with `-AutoUpdate`: newest release, data backup, health check, rollback. Log: `C:\LearnHarness\logs\auto-update.log` |
| Update now / pick a release | `.\windows\update.ps1` or `.\windows\update.ps1 -Ref v0.8.0` |
| Check without changing anything | `.\windows\auto-update.ps1 -CheckOnly` |
| Turn auto-update off / on | `.\windows\auto-update.ps1 -Uninstall` / `-Install` |
| Back up | copy `C:\LearnHarness\data` and `C:\LearnHarness\auth` |
| File sync (on Arch) | add folders to `~/.config/learnharness-sync/folders`; sync now: `learnharness-sync`; log: `journalctl --user -u learnharness-sync`; off: `learnharness-sync --uninstall` |

## Known limitations

- **File attachments don't work from the phone.** LearnHarness attachments send a *path on the server*, not an upload. Notes import (in the graph view) does accept uploads.
- **The interface is desktop-first.** Expect cramped layouts on an iPhone.
- **No login of its own.** Access control comes only from your tailnet. Don't share the machine to other tailnets, and don't use Tailscale Funnel.
- **License.** LearnHarness is AGPL-3.0. Self-hosting for yourself is fine; if you serve a modified version to other people, you must offer them its source.

## Files

- `windows/setup.ps1`: install/repair; safe to re-run
- `windows/auto-update.ps1`: update to the newest release (or `-Ref`) with backup, health check and rollback; `-Install` adds the weekly task
- `windows/update.ps1`: same as `auto-update.ps1 -Ref`
- `windows/set-claude-token.ps1`: sign the service's Claude Code CLI in with a `claude setup-token` token
- `linux/chatgpt-signin.sh`: finish a ChatGPT sign-in from Arch
- `linux/migrate-desktop-data.sh`: copy desktop data from Arch to the laptop
- `linux/sync-files.sh`: keep your study folders copied to the laptop so the tutor can open them
