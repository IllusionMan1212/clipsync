#!/bin/sh
# Builds clipsync_<version>_amd64.deb in the repository's root. Needs odin and dpkg-deb.
set -eu
cd "$(dirname "$0")/.."
version=$(cat VERSION)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
chmod 755 "$root"

mkdir -p "$root/usr/bin"
odin build linux -o:speed -out:"$root/usr/bin/clipsync"
strip "$root/usr/bin/clipsync"
install -Dm644 packaging/clipsync.service "$root/usr/lib/systemd/user/clipsync.service"
sed -i 's|%h/.local/bin/|/usr/bin/|' "$root/usr/lib/systemd/user/clipsync.service"
install -Dm644 packaging/deb/clipsync.desktop "$root/etc/xdg/autostart/clipsync.desktop"
install -Dm644 README.md "$root/usr/share/doc/clipsync/README.md"

mkdir "$root/DEBIAN"
sed "s/@VERSION@/$version/" packaging/deb/control >"$root/DEBIAN/control"
echo /etc/xdg/autostart/clipsync.desktop >"$root/DEBIAN/conffiles"
install -m755 packaging/deb/postinst packaging/deb/prerm "$root/DEBIAN/"
dpkg-deb --root-owner-group --build "$root" "clipsync_${version}_amd64.deb"
