#!/usr/bin/env bash
# Copies new and changed study files from this computer to the LearnHarness
# server, so its tutor can open them.
#
# LearnHarness's file tools read the service account's home folder on the
# server (C:\Users\learnharness). Importing a file in the graph view only
# extracts its text into the graph; the file itself is not kept. So the
# files have to be copied there, under the same path they have below your
# home here (~/Documents/X -> C:\Users\learnharness\Documents\X).
#
# One-way and additive: files deleted or renamed here are not deleted on the
# server. Dot files and folders, node_modules and __pycache__ are skipped.
#
# Usage:
#   sync-files.sh [host]              copy what changed since the last run
#   sync-files.sh --install [host]    install to ~/.local/bin, add a systemd
#                                     user timer (every 5 minutes) and a
#                                     default folder list
#   sync-files.sh --uninstall         remove the timer (keeps the folder list)
#   sync-files.sh --seed              record the current state without copying
#                                     (when the server already has the files)
#   sync-files.sh --all [host]        copy everything again
#
# Folders to sync, one per line relative to your home:
#   ~/.config/learnharness-sync/folders
# Logs: journalctl --user -u learnharness-sync
set -euo pipefail

CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/learnharness-sync"
CONF="$CONF_DIR/folders"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/learnharness-sync"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
REMOTE_HOME='C:\Users\learnharness'
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)

mode=sync
case "${1:-}" in
	--install|--uninstall|--seed|--all) mode="${1#--}"; shift ;;
	-h|--help) sed -n '2,29p' "$0"; exit 0 ;;
esac
HOST="${1:-${LH_SYNC_HOST:-server}}"

if [ "$mode" = install ]; then
	mkdir -p "$HOME/.local/bin" "$UNIT_DIR" "$CONF_DIR"
	install -m 755 "$0" "$HOME/.local/bin/learnharness-sync"
	if [ ! -f "$CONF" ]; then
		cat > "$CONF" <<-'EOF'
		# Folders to copy to the LearnHarness server, relative to your home.
		Documents/Academics/2026-Fall
		Documents/ChatGPT
		Documents/Codex/2026-11-16/first-read-this-repo-for-context/outputs
		EOF
		echo "Wrote $CONF; add more folders there."
	fi
	cat > "$UNIT_DIR/learnharness-sync.service" <<-EOF
	[Unit]
	Description=Copy study files to the LearnHarness server
	After=network-online.target

	[Service]
	Type=oneshot
	ExecStart=%h/.local/bin/learnharness-sync $HOST
	EOF
	cat > "$UNIT_DIR/learnharness-sync.timer" <<-'EOF'
	[Unit]
	Description=Copy study files to the LearnHarness server every 5 minutes

	[Timer]
	OnBootSec=2min
	OnUnitActiveSec=5min

	[Install]
	WantedBy=timers.target
	EOF
	systemctl --user daemon-reload
	systemctl --user enable --now learnharness-sync.timer
	echo "Installed. It runs every 5 minutes while you're logged in. Logs: journalctl --user -u learnharness-sync"
	exit 0
fi

if [ "$mode" = uninstall ]; then
	systemctl --user disable --now learnharness-sync.timer 2>/dev/null || true
	rm -f "$UNIT_DIR/learnharness-sync.service" "$UNIT_DIR/learnharness-sync.timer" "$HOME/.local/bin/learnharness-sync"
	systemctl --user daemon-reload
	echo "Removed the timer. Your folder list is still at $CONF."
	exit 0
fi

[ -f "$CONF" ] || { echo "No folder list at $CONF (run with --install)." >&2; exit 1; }
mkdir -p "$STATE"
exec 9>"$STATE/lock"
flock -n 9 || { echo "Another sync is running."; exit 0; }

mapfile -t folders < <(sed -e 's/[[:space:]]*$//' -e '/^[[:space:]]*#/d' -e '/^$/d' "$CONF")
cd "$HOME"

# path<TAB>size<TAB>mtime for every file, sorted. Names with a newline or tab
# can't be listed this way and are skipped.
for f in "${folders[@]}"; do
	if [ -d "$f" ]; then
		find "$f" -mindepth 1 \( -name '.*' -o -name node_modules -o -name __pycache__ \) -prune \
			-o -type f -printf '%p\t%s\t%T@\n'
	else
		echo "Skipping $f: not a folder." >&2
	fi
done | grep -v $'\t.*\t.*\t' | LC_ALL=C sort > "$STATE/now"

if [ "$mode" = seed ]; then
	mv "$STATE/now" "$STATE/manifest"
	echo "Recorded $(wc -l < "$STATE/manifest") files as already on the server."
	exit 0
fi
[ "$mode" = all ] && : > "$STATE/manifest"
touch "$STATE/manifest"

LC_ALL=C comm -13 "$STATE/manifest" "$STATE/now" | cut -f1 > "$STATE/changed"
count=$(wc -l < "$STATE/changed")
if [ "$count" -eq 0 ]; then
	rm -f "$STATE/now"
	exit 0
fi

batch="$STATE/batch.tar"
tar --format=pax -cf "$batch" --no-recursion --verbatim-files-from -T "$STATE/changed"
scp -q "${SSH_OPTS[@]}" "$batch" "$HOST:lh-sync-batch.tar"

# Windows forbids some characters (: ? * …) in names; its tar renames or skips
# those files and exits 1. Exit 2 or more means the copy failed.
out=$(ssh "${SSH_OPTS[@]}" "$HOST" 'powershell -NoProfile -NonInteractive -Command -' <<EOF
\$t = Join-Path \$HOME 'lh-sync-batch.tar'
\$out = & tar.exe -xf \$t -C '$REMOTE_HOME' 2>&1
\$code = \$LASTEXITCODE
Remove-Item \$t -ErrorAction SilentlyContinue
\$out | ForEach-Object { "\$_" }
"TAR-EXIT \$code"
EOF
)
rm -f "$batch"
code=$(printf '%s\n' "$out" | sed -n 's/^TAR-EXIT \([0-9]*\).*/\1/p' | tail -n1)
printf '%s\n' "$out" | grep -v '^TAR-EXIT' | grep -i 'tar' || true
if [ -z "$code" ] || [ "$code" -gt 1 ]; then
	echo "Copy failed on the server (tar exit ${code:-unknown}); will retry next run." >&2
	exit 1
fi

mv "$STATE/now" "$STATE/manifest"
echo "Copied $count new or changed file(s) to $HOST."
[ "$code" -eq 1 ] && echo "Some names aren't allowed on Windows; those files were renamed or skipped (see above)."
exit 0
