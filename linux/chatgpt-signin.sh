#!/usr/bin/env bash
# Finish a ChatGPT sign-in for the LearnHarness server from this computer.
#
# ChatGPT sends the browser back to http://127.0.0.1:<random port>/auth/callback,
# a listener that exists only on the server. This waits for that listener to
# appear on the server, then forwards the same port here over SSH, so the
# redirect in this computer's browser reaches it.
#
# Usage: ./linux/chatgpt-signin.sh [ssh-host]   (default host: server)
#   1. Run this.  2. In LearnHarness, click Connect next to ChatGPT.
#   3. Sign in within 3 minutes. The tab ends on a "signed in" page.
set -euo pipefail
host="${1:-server}"

ps_encode() { printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | base64 -w0; }
# Listening 127.0.0.1 ports of the LearnHarness server process, except its own.
ps_port=$(ps_encode '
$ErrorActionPreference = "SilentlyContinue"; $ProgressPreference = "SilentlyContinue"
$p = (Get-NetTCPConnection -LocalPort 3000 -State Listen).OwningProcess | Select-Object -First 1
if ($p) { Get-NetTCPConnection -State Listen -OwningProcess $p | Where-Object { $_.LocalPort -ne 3000 -and $_.LocalAddress -eq "127.0.0.1" } | Select-Object -ExpandProperty LocalPort -First 1 }
')
# Prints the port, or nothing. Keep only a bare number line (PowerShell may add CLIXML noise).
find_port() { ssh -S "$ctl" "$host" "powershell -NoProfile -NonInteractive -EncodedCommand $ps_port" 2>/dev/null | tr -d '\r' | grep -m1 -xE '[0-9]+' || true; }

# One SSH connection for all the polling.
ctl="$(mktemp -u "${XDG_RUNTIME_DIR:-/tmp}/lh-signin.XXXXXX")"
ssh -fNM -S "$ctl" -o ControlPersist=300 "$host"
trap 'ssh -S "$ctl" -O exit "$host" 2>/dev/null || true' EXIT

echo "Click Connect next to ChatGPT in LearnHarness now. Waiting for the sign-in to start on $host..."
port=""
for _ in $(seq 1 120); do
	port=$(find_port)
	[ -n "$port" ] && break
	sleep 1
done
[ -n "$port" ] || { echo "No sign-in started within 2 minutes. Run this again, then click Connect." >&2; exit 1; }

ssh -S "$ctl" -O forward -L "127.0.0.1:$port:127.0.0.1:$port" "$host"
echo "Forwarding port $port to $host. Finish signing in to ChatGPT in the browser tab."
# The server closes its listener when sign-in finishes, fails or times out (3 min).
for _ in $(seq 1 190); do
	sleep 1
	now=$(find_port)
	[ "$now" = "$port" ] || { echo "Sign-in finished on $host. Check Settings → Providers in LearnHarness."; exit 0; }
done
echo "Timed out waiting for the sign-in." >&2
exit 1
