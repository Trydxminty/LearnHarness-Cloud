#!/usr/bin/env bash
# Copy your existing LearnHarness desktop data from this Linux machine to the
# Windows server over SSH. Run on the Arch machine, after windows/setup.ps1.
#
#   ./linux/migrate-desktop-data.sh user@laptop
#
# `user` must be an administrator on the laptop (needed to stop/start the
# service and fix folder permissions). Quit the desktop app here first.
#
# Copies data/ and auth.json (API keys). This REPLACES whatever is in
# C:\LearnHarness\data on the laptop. Subscription sign-ins (ChatGPT,
# Copilot, Grok) don't carry over; sign in again on the server.
set -euo pipefail

target="${1:?usage: $0 user@windows-host}"
src="${XDG_CONFIG_HOME:-$HOME/.config}/LearnHarness"

[[ -d "$src/data" ]] || { echo "No desktop data at $src/data" >&2; exit 1; }
if pgrep -x -i learnharness >/dev/null; then
	echo "The LearnHarness desktop app is still running; quit it first." >&2
	exit 1
fi

# Works whether the laptop's OpenSSH default shell is cmd or PowerShell.
remote() { ssh "$target" "powershell -NoProfile -NonInteractive -Command \"$1\""; }

echo "Stopping the server and clearing the laptop's data folder"
remote "nssm stop LearnHarness; Remove-Item -Recurse -Force C:\\LearnHarness\\data -ErrorAction SilentlyContinue"

echo "Copying $src/data"
scp -r "$src/data" "$target:C:/LearnHarness/data"
if [[ -f "$src/auth.json" ]]; then
	echo "Copying auth.json (API keys)"
	scp "$src/auth.json" "$target:C:/LearnHarness/auth/auth.json"
fi

echo "Restoring permissions and starting the server"
remote "icacls C:\\LearnHarness\\data /grant 'learnharness:(OI)(CI)M' /T /Q; icacls C:\\LearnHarness\\auth /grant 'learnharness:(OI)(CI)M' /T /Q; nssm start LearnHarness"

cat <<EOF

Done. Keep $src as a backup, but don't use the desktop app against it any
more, or the two copies will drift apart.
EOF
