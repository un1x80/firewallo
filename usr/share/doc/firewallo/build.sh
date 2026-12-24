#!/bin/bash
#
# Copyright (C) 2024 Matteo Fioriti
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, see <http://www.gnu.org/licenses/>.
#Questo script fa la build da locale o dal git 
#uso ./build git -> per il git ./build local per locale
#./build.sh batch <dir> -> build locale senza domande, senza root e senza installare: il .deb finisce in <dir>
TYPE=$1
umask 022
DATE=$(date +"%y-%m-%d-%H_%M")
UNINST="" #Yes se vuoi che la vecchia versione venga disistallata e non aggiornata
# Abilita modalità "exit on error"
set -e
#
# Verifica che lo script sia eseguito con permessi di root
if [ "$TYPE" != "batch" ] && [ "$EUID" -ne 0 ]; then
  echo "Please execute as root"
  exit 1
fi
#Controllo se c'è almeno un parametro
if [ "$1" = "" ] ; then
  echo "usage with git: $0 <git> <main|test>
  usage with local: $0 <local>
  usage without prompts: $0 <batch> <output-dir>"
  exit 1
fi

#Controllo se c'è almeno un altro parametro
if [ "$1" = "git" ] ; then
 if [[ "$2" != "main" && "$2" != "test" ]] ; then
  echo "usage with git: $0 <git> <main|test>"
  exit 1
 fi
elif [ "$1" = "local" ] ; then
  echo "ok Build local....."
elif [ "$1" = "batch" ] ; then
  if [ ! -d "$2" ] ; then
   echo "usage without prompts: $0 <batch> <output-dir>"
   exit 1
  fi
else
  echo "Unknown build type: $1"
  exit 1
fi

#Directory di lavoro: in batch sono temporanee, così non si toccano le build in /opt
if [ "$TYPE" = "batch" ] ; then
  OUT_DIR=$(cd "$2" && pwd)
  WORK_DIR=$(mktemp -d)
  trap 'rm -rf "$WORK_DIR"' EXIT
else
  OUT_DIR=/opt
  WORK_DIR=/opt
fi
SRC_DIR=$WORK_DIR/firewallo
PKG_DIR=$WORK_DIR/firewallo_pkg

#Rimuovo le vecchie build se ci sono
if [ "$TYPE" != "batch" ] && [ -e /opt/firewallo ] && [ -e /opt/firewallo_pkg ] ; then 
  echo "Can i remove old builds in /opt/firewallo and /opt/firewallo_pkg? y/n" ; read yesno
  if [ "$yesno" = "y" ] ; then
  rm -rf /opt/firewallo ; 
  rm -rf /opt/firewallo_pkg ;
  fi 
fi

# Funzione per installare un pacchetto se non è già installato
install_if_not_present() {
  if ! dpkg -s "$1" >/dev/null 2>&1; then
   echo "Instal $1..."
    apt update
    apt install -y "$1"
  fi
}

# Installazione dei pacchetti necessari
if [ "$TYPE" != "batch" ] ; then
install_if_not_present git
install_if_not_present nftables
install_if_not_present dpkg-dev
install_if_not_present tar
install_if_not_present gzip
fi

# Creazione della directory di destinazione
mkdir -p "$SRC_DIR"
if [ "$TYPE" != "batch" ] ; then
chown root:root "$SRC_DIR"
fi
chmod 0755 "$SRC_DIR"

#Verifica se fare install locale o dal git clone
if [ "$TYPE" = "batch" ]; then
  REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)
  cp -r "$REPO_DIR/etc" "$REPO_DIR/usr" "$SRC_DIR/"

elif [ "$TYPE" =  "git"  ]; then
  # Clonazione del repository di firewallo
  echo "Clone firewallo repo..."
  git clone https://github.com/un1x80/firewallo.git /opt/firewallo --branch $2 --single-branch

elif [ "$TYPE" = "local" ]; then
  # Copia di firewallo su /opt/firewallo
  wd=$(pwd)
 echo $wd
  if [[ "$wd" =~ usr/share/doc/firewallo$ ]] && [ "$wd" != "/opt/firewallo/usr/share/doc/firewallo" ]; then
	  cp -rf ../../../../* /opt/firewallo
  else
echo "$0 is not in the correct position to be executed!!! 
right position : '<firewallo-dir>/usr/share/doc/firewallo/' AND <firewallo-dir> != /opt/firewallo"
      exit 1
  fi
fi

# Creazione della struttura del pacchetto .deb
mkdir -p $PKG_DIR/DEBIAN
chmod 0755 $PKG_DIR/DEBIAN
VERSION_FILE=$SRC_DIR/usr/share/firewallo/lib/version
#I rami più vecchi hanno ancora VERS in firewallo.conf
if [ ! -f "$VERSION_FILE" ] ; then
  VERSION_FILE=$SRC_DIR/etc/firewallo/firewallo.conf
fi
VERSION=$(grep '^VERS=' "$VERSION_FILE" | tr -d "\"" | cut -d '=' -f 2)
if [ "$VERSION" = "" ] ; then
  echo "Error : version not found in $VERSION_FILE"
  exit 1
fi
DEB_FILE="$OUT_DIR/firewallo_pkg_${VERSION}_${DATE}.deb"
conffiles=$(find $SRC_DIR/etc -type f | sed "s|$SRC_DIR||")

# Creazione del file control per il pacchetto .deb
cat <<EOF > $PKG_DIR/DEBIAN/control
Package: firewallo
Version: $VERSION
Section: utils
Priority: optional
Architecture: all
Depends: bash (>= 4.0), coreutils, nftables, nano
Recommends: suricata
Maintainer: Matteo Fioriti <fioritim@gmail.com>
Description: Firewallo is a firewall manager for Debian GNU/Linux based on nftables.
 Questo pacchetto include un sistema di gestione del firewall basato su nftables.
EOF

# Aggiungi i percorsi dei file di configurazione al file conffiles
# E' questo elenco che dice a dpkg di non sovrascrivere le configurazioni dell'utente
: > $PKG_DIR/DEBIAN/conffiles
for file in $conffiles; do
    echo "$file" >> $PKG_DIR/DEBIAN/conffiles
done


# Copia delle directory etc e usr dal repository clonato
cp -r $SRC_DIR/etc $PKG_DIR/
cp -r $SRC_DIR/usr $PKG_DIR/

# preinst: con una configurazione per iptables ci si ferma prima di cambiare qualsiasi file
cat <<'EOF' > $PKG_DIR/DEBIAN/preinst
#!/bin/bash
CONF="${DPKG_ROOT:-}/etc/firewallo/firewallo.conf"
if [ -f "$CONF" ] && bash -c '. "$1" ; [ "$NFT" = "" ] && [ "$IPT" != "" ]' preinst "$CONF" >/dev/null 2>&1 ; then
  echo "firewallo: this version supports nftables only, but $CONF is set to iptables."
  echo "firewallo: nothing was changed. Stay on version 24.9.2, or first switch to nftables:"
  echo "firewallo: menu nft-iptables -> nftables, convert your own iptables rules, start, saveconf. Then upgrade."
  exit 1
fi
# File che stavano in /etc/firewallo fino alla 27.1~test1
for f in /etc/firewallo/lang/firewallo.lang.it /etc/firewallo/lang/firewallo.lang.en /etc/firewallo/mangle/.tmp ; do
  dpkg-maintscript-helper rm_conffile "$f" 27.1~test1 firewallo -- "$@"
done
exit 0
EOF
chmod 0755 $PKG_DIR/DEBIAN/preinst
{ echo '#!/bin/bash' ; sed -n '/^# File che stavano/,/^done/p' $PKG_DIR/DEBIAN/preinst
cat <<'EOF2'
if [ "$1" = "purge" ]; then
  rm -rf "${DPKG_ROOT:-}/var/lib/firewallo" "${DPKG_ROOT:-}/var/log/firewallo" "${DPKG_ROOT:-}/etc/firewallo/suricata"
fi
exit 0
EOF2
} > $PKG_DIR/DEBIAN/postrm
chmod 0755 $PKG_DIR/DEBIAN/postrm

# prerm: alla rimozione le regole attive restano, ma al prossimo avvio non si caricano più
cat <<'EOF' > $PKG_DIR/DEBIAN/prerm
#!/bin/bash
if [ "$1" = "remove" ] && [ "${DPKG_ROOT:-}" = "" ]; then
  systemctl disable firewallo.service 2>/dev/null
  systemctl disable --now firewallo-suricata.service 2>/dev/null
fi
exit 0
EOF
chmod 0755 $PKG_DIR/DEBIAN/prerm
mkdir -p $PKG_DIR/var/log/firewallo/suricata $PKG_DIR/var/lib/firewallo

# Creazione dello script postinst per la configurazione post-installazione
cat <<'EOF' > $PKG_DIR/DEBIAN/postinst
#!/bin/bash
# DPKG_ROOT è valorizzato da dpkg solo quando si installa in una directory diversa da /
R="${DPKG_ROOT:-}"

# File che stavano in /etc/firewallo fino alla 27.1~test1
for f in /etc/firewallo/lang/firewallo.lang.it /etc/firewallo/lang/firewallo.lang.en /etc/firewallo/mangle/.tmp ; do
  dpkg-maintscript-helper rm_conffile "$f" 27.1~test1 firewallo -- "$@"
done
rm -f "$R/etc/firewallo/status.log" #ora in /var/log/firewallo
# Directory vuote dei percorsi vecchi: rmdir non tocca quelle con dentro file dell'utente
rmdir "$R/etc/firewallo/lang" 2>/dev/null
find "$R/usr/local/firewallo" -depth -type d -empty -delete 2>/dev/null

# Fino alla 24.9.2 saveconf scriveva in /etc/nftables.conf: quelle regole passano a firewallo.service.
# /etc/nftables.conf è del pacchetto nftables e non si tocca.
if [ ! -e "$R/var/lib/firewallo/rules.nft" ] && grep -q 'chain lan2fw' "$R/etc/nftables.conf" 2>/dev/null; then
  install -m 600 "$R/etc/nftables.conf" "$R/var/lib/firewallo/rules.nft"
  if [ "$R" = "" ] && systemctl is-enabled --quiet nftables.service 2>/dev/null; then
    systemctl daemon-reload; systemctl enable firewallo.service
  fi
  echo "firewallo: the rules saved in /etc/nftables.conf are now in /var/lib/firewallo/rules.nft."
  echo "firewallo: run start and then saveconf from the menu: until then IPv6 is not filtered."
fi

# Regole di blocco del wizard: Suricata non parte se il file manca
SUR="$R/etc/firewallo/suricata"
mkdir -p "$SUR"
if [ ! -e "$SUR/block.rules" ]; then
  echo "# Regole di firewallo (menu networkdpi-experimental -> Protocol block)" > "$SUR/block.rules"
  # Fino alla 27.1~test2 erano in /etc/suricata/rules: si copiano tutte, anche quelle scritte a mano
  grep -vE '^[[:space:]]*(#|$)' "$R/etc/suricata/rules/block.rules" >> "$SUR/block.rules" 2>/dev/null
fi

# Fino alla 27.1~test2 firewallo sostituiva suricata.service e suricata.yaml: si rimettono quelli del pacchetto suricata.
OLD_UNIT="$R/etc/systemd/system/suricata.service"
if grep -q 'Installato da firewallo' "$OLD_UNIT" 2>/dev/null || [ -e "$R/var/lib/firewallo/suricata.yaml.md5" ]; then
  # Quel Suricata lavorava per il DPI di firewallo: adesso lo fa firewallo-suricata.service
  if [ "$R" = "" ]; then systemctl disable --now suricata.service 2>/dev/null; fi
  if grep -q 'Installato da firewallo' "$OLD_UNIT" 2>/dev/null; then rm -f "$OLD_UNIT"; fi
  YAML="$R/etc/suricata/suricata.yaml"
  # md5 dei suricata.yaml distribuiti da firewallo; uno modificato dall'utente resta com'è
  OURS="0f50e1a86a399f2cbd855532d6d07885 7f8bd4f3eeb51a84a7b12d49520eda7c 95826cf292e1b352543c0e7186393dc2 dda1874ee818e653e71bfc1474ea6dba ea19cb31fbe04c1c0d45ecfaac81bffd caf37fbc1c01e6e3e774fe7450737246 $(cat "$R/var/lib/firewallo/suricata.yaml.md5" 2>/dev/null)"
  ours() { [ -e "$1" ] && [[ " $OURS " == *" $(md5sum < "$1" | cut -d ' ' -f 1) "* ]]; }
  if ours "$YAML"; then
    if [ -e "$YAML.dpkg-dist" ]; then
      mv "$YAML.dpkg-dist" "$YAML"
    elif [ -e "$YAML.bck" ] && ! ours "$YAML.bck"; then
      mv "$YAML.bck" "$YAML"
    else
      echo "firewallo: $YAML was written by firewallo and is no longer used; to get the original back:"
      echo "firewallo:   rm $YAML && apt install --reinstall -o Dpkg::Options::=--force-confmiss suricata"
    fi
  elif [ -e "$YAML" ]; then
    echo "firewallo: $YAML is customized and was kept, but firewallo now uses /etc/firewallo/suricata/suricata.yaml"
  fi
  rm -f "$R/var/lib/firewallo/suricata.yaml.md5"
  echo "firewallo: DPI now runs in firewallo-suricata.service; suricata.service is disabled, enable it if you use it for something else"
fi

if [ "$R" != "" ]; then exit 0; fi

systemctl daemon-reload
# Suricata acceso solo dove si usa il DPI (regole "jump dpi" in /etc/firewallo/filter/dpi)
if command -v suricata >/dev/null 2>&1 && grep -q 'jump dpi' /etc/firewallo/filter/dpi 2>/dev/null; then
  systemctl enable firewallo-suricata.service
  systemctl restart firewallo-suricata.service
fi

exit 0
EOF

# Imposta i permessi di esecuzione sullo script postinst
chmod 0755 $PKG_DIR/DEBIAN/postinst

# Costruzione del pacchetto .deb
echo "building .deb..."
dpkg-deb --root-owner-group --build $PKG_DIR "$DEB_FILE"

# Verifica se il pacchetto è stato creato
if [ -f "$DEB_FILE" ]; then
  echo ".deb successfully build : $DEB_FILE"
else
  echo "Error : error on build .deb !"
  exit 1
fi


if [ "$TYPE" = "batch" ] ; then
  exit 0
fi

echo "Do you want to install firewallo? y/n"
read Risp

if [[ "$Risp" == "Y" || "$Risp" == "y" || "$Risp" == "Yes" || "$Risp" == "yes" ]]; then
    # Disinstallazione di una eventuale vecchia versione di firewallo
    if [ "$UNINST" = "yes" ]; then
    apt remove -y firewallo || true
    fi

    # Installazione del nuovo pacchetto .deb
    echo "Intall package $DEB_FILE..."
    #confold: le configurazioni modificate dall'utente restano sempre le sue
    apt install -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$DEB_FILE"

    echo "Install ok!"
else
    exit 0
fi
