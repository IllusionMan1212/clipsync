#!/bin/sh
# End-to-end check: the phone's Kotlin code and Odin core against a real daemon
# on a virtual X display. Needs odin, a JDK, gradle, Xvfb and xclip. Port 47823
# must be free, so stop your own daemon first.
set -eu
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'kill $(cat "$work"/*.pid) 2>/dev/null; rm -rf "$work"' EXIT

odin build ../linux -out:"$work/clipsync"
odin build ../jni -build-mode:shared -out:"$work/libclipsync.so"
gradle -q --console=plain installDist

Xvfb :87 >/dev/null 2>&1 & echo $! >"$work/xvfb.pid"
sleep 1
unset WAYLAND_DISPLAY
export LC_ALL=C.UTF-8 DISPLAY=:87 XDG_CONFIG_HOME="$work/config" XDG_CACHE_HOME="$work/cache"
"$work/clipsync" run >"$work/daemon.log" 2>&1 & echo $! >"$work/daemon.pid"
sleep 1
"$work/clipsync" pair >"$work/pair.log" & echo $! >"$work/pair.pid"
sleep 1
JAVA_OPTS="-Djava.library.path=$work" build/install/e2e/bin/e2e "$work/pair.log" :87 "$work" || {
	cat "$work/daemon.log"; exit 1
}
