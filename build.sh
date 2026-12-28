#!/bin/bash
# Builds the .deb package without root, without questions and without leaving files in the repository.
# usage: ./build.sh <directory>     (needs debhelper: apt install --no-install-recommends debhelper)
# Everything else is in debian/. The version is changed only in debian/changelog.
set -e
[ -d "$1" ] || { echo "usage: $0 <output-dir>"; exit 1; }
if ! dpkg-query -W -f='${Status}' debhelper 2>/dev/null | grep -q 'ok installed'; then
  echo "ERROR: debhelper is missing: apt install --no-install-recommends debhelper"
  exit 1
fi
OUT=$(cd "$1" && pwd)
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/firewallo"
cd "$REPO"
cp -r debian etc usr CHANGELOG.md "$WORK/firewallo/"
cd "$WORK/firewallo"
# The debhelper of Debian 12 looks for the services only in /lib: a link lets it find /usr/lib, and is removed right after.
# Added only to the temporary copy: debian/ does not need it
if dpkg --compare-versions "$(dpkg-query -W -f='${Version}' debhelper)" lt 13.12; then
  printf '\nexecute_before_dh_installsystemd:\n\tln -s usr/lib debian/firewallo/lib\n\nexecute_after_dh_installsystemd:\n\trm debian/firewallo/lib\n' >> debian/rules
fi
# -d: no check for build-essential, nothing is compiled here (debhelper is checked above)
dpkg-buildpackage -d -b -us -uc
mv "$WORK"/*.deb "$OUT/"
ls "$OUT"/firewallo_*.deb
