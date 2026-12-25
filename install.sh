#!/bin/sh
# Installs the daemon for the current user and starts it with the desktop.
set -eu
cd "$(dirname "$0")"

if [ ! -x clipsync ]; then
	command -v odin >/dev/null || { echo "Needs the Odin compiler: https://odin-lang.org/docs/install/" >&2; exit 1; }
	odin build linux -o:speed -out:clipsync
fi
command -v wl-copy >/dev/null || command -v xclip >/dev/null ||
	echo "Install wl-clipboard (Wayland) or xclip (X11 and GNOME), or nothing will sync."

install -Dm755 clipsync "$HOME/.local/bin/clipsync"
install -Dm644 packaging/clipsync.service "$HOME/.config/systemd/user/clipsync.service"
systemctl --user import-environment DISPLAY WAYLAND_DISPLAY XAUTHORITY 2>/dev/null || true
systemctl --user daemon-reload
systemctl --user enable clipsync
systemctl --user restart clipsync
echo "Running. Pair your phone with: ~/.local/bin/clipsync pair"
