#!/bin/bash
# Crea il pacchetto .deb senza root, senza domande e senza sporcare il repository.
# uso: ./build.sh <directory>     (serve debhelper: apt install --no-install-recommends debhelper)
# Tutto il resto è in debian/. La versione si cambia solo in debian/changelog.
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
# Il debhelper di Debian 12 cerca i servizi solo in /lib: gli si fa trovare /usr/lib con un link, tolto subito dopo.
# Si aggiunge solo alla copia temporanea: in debian/ non serve
if dpkg --compare-versions "$(dpkg-query -W -f='${Version}' debhelper)" lt 13.12; then
  printf '\nexecute_before_dh_installsystemd:\n\tln -s usr/lib debian/firewallo/lib\n\nexecute_after_dh_installsystemd:\n\trm debian/firewallo/lib\n' >> debian/rules
fi
# -d: niente controllo di build-essential, qui non si compila niente (debhelper è controllato sopra)
dpkg-buildpackage -d -b -us -uc
mv "$WORK"/*.deb "$OUT/"
ls "$OUT"/firewallo_*.deb
