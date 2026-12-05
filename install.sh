#!/bin/bash
# CZ.commander installer: downloads the latest release from GitHub and installs it.
#
#   curl -fsSL https://raw.githubusercontent.com/ranczandras/CZ.commander/main/install.sh | bash
#
# The app is signed with a self-made certificate, so a copy downloaded with a browser is
# blocked by Gatekeeper ("damaged" / "cannot be opened"). Downloading with curl and clearing
# the quarantine flag avoids that. Later updates install from inside the app.
set -euo pipefail

REPO="ranczandras/CZ.commander"
URL="https://github.com/$REPO/releases/latest/download/CZ.commander.zip"
APP="CZ.commander.app"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "CZ.commander runs on macOS only." >&2
    exit 1
fi
version="$(sw_vers -productVersion)"
if (( ${version%%.*} < 14 )); then
    echo "CZ.commander needs macOS 14 Sonoma or newer (this Mac has $version)." >&2
    exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "Downloading CZ.commander..."
curl -fL --progress-bar -o "$tmp/CZ.commander.zip" "$URL"
ditto -x -k "$tmp/CZ.commander.zip" "$tmp/unpacked"
if [[ ! -d "$tmp/unpacked/$APP" ]]; then
    echo "The download does not contain $APP." >&2
    exit 1
fi

dest="${CZ_INSTALL_DIR:-/Applications}"
if [[ ! -w "$dest" ]]; then
    dest="$HOME/Applications"
    mkdir -p "$dest"
fi

if [[ -z "${CZ_INSTALL_DIR:-}" ]] && pgrep -x CZCommander >/dev/null 2>&1; then
    echo "Quitting the running CZ.commander..."
    osascript -e 'quit app "CZ.commander"' >/dev/null 2>&1 || true
    # Wait until it is really gone (it may ask about a running copy first).
    for _ in $(seq 1 60); do
        pgrep -x CZCommander >/dev/null 2>&1 || break
        sleep 0.5
    done
    if pgrep -x CZCommander >/dev/null 2>&1; then
        echo "CZ.commander is still running. Quit it, then run the installer again." >&2
        exit 1
    fi
fi

# Copy the new app next to the old one first; the old one is replaced only when the copy is
# complete, and comes back if the swap fails.
new="$dest/.$APP.new.$$"
old="$dest/.$APP.old.$$"
rm -rf "$new"
ditto "$tmp/unpacked/$APP" "$new"
xattr -dr com.apple.quarantine "$new" 2>/dev/null || true
if [[ -e "$dest/$APP" ]]; then
    mv "$dest/$APP" "$old"
fi
if ! mv "$new" "$dest/$APP"; then
    [[ -e "$old" ]] && mv "$old" "$dest/$APP"
    rm -rf "$new"
    echo "Could not install into $dest." >&2
    exit 1
fi
rm -rf "$old"

echo "Installed: $dest/$APP"
if [[ -z "${CZ_NO_OPEN:-}" ]]; then
    open "$dest/$APP"
fi
