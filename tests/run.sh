#!/bin/bash
# Test locali di Firewallo: non servono root né server e il firewall del PC non viene toccato.
# Le regole si caricano in reti isolate (unshare), gli aggiornamenti .deb in directory temporanee.
# uso: tests/run.sh    (KEEP=1 conserva i file temporanei)
export PATH="$PATH:/usr/sbin:/sbin" LC_ALL=C
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
W=$(mktemp -d)
if [ "$KEEP" = "1" ]; then echo "File temporanei: $W"; else trap 'rm -rf "$W"' EXIT; fi
FAILED=0

ok()   { echo "  OK      $1"; }
ko()   { echo "  ERRORE  $1"; FAILED=1; }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else ko "$d"; fi; }
hasnt() { [ -f "$2" ] && ! grep -q -- "$1" "$2"; }

for c in unshare nft dpkg dpkg-deb md5sum; do
    command -v $c >/dev/null || { echo "ERRORE: manca il comando $c"; exit 1; }
done
unshare -rn true || { echo "ERRORE: qui non si possono creare reti isolate (unshare -rn)"; exit 1; }

echo "== Sintassi"
for f in "$REPO"/etc/init.d/* "$REPO"/usr/sbin/firewallo "$REPO"/usr/share/doc/firewallo/build.sh \
         "$REPO"/usr/local/firewallo/lib/* "$REPO"/usr/local/firewallo/bin/*/* "$REPO"/usr/local/firewallo/ansible/*.sh; do
    [ -f "$f" ] && { bash -n "$f" 2>"$W/syntax" || { ko "${f#"$REPO"/}"; cat "$W/syntax"; }; }
done
[ $FAILED = 0 ] && ok "script bash"

# ---------- Caricamento regole ----------
# Copia i file e ne riscrive i percorsi, così non si usano /etc/firewallo e /usr/local/firewallo del PC
prepare() {
    local d=$W/$1
    mkdir -p "$d"; cp -r "$REPO/etc" "$REPO/usr" "$d/"
    grep -rlIE '/etc/firewallo|/usr/local/firewallo|/tmp/\.check_error' "$d" | xargs sed -i \
        -e "s|/usr/local/firewallo|$d/usr/local/firewallo|g" -e "s|/etc/firewallo|$d/etc/firewallo|g" -e "s|/tmp/\.check_error|$d/check_error|g"
}
set_conf() { sed -i "s|^$2=.*|$2=\"$3\"|" "$W/$1/etc/firewallo/firewallo.conf"; }
load() { # caso backend
    local d=$W/$1 dump="nft list ruleset"
    timeout 120 unshare -rn bash -c "cd '$d'; bash etc/init.d/firewallo.$2 start > out 2>&1; $dump > rules 2> dump_err; [ ! -f after.sh ] || bash after.sh; $dump > rules_after 2>/dev/null"
}

prepare default; prepare debug; set_conf debug DEBUG yes
prepare baddns; set_conf baddns DNS2 bad.dns
P='usr/local/firewallo/ansible/filter_parser.sh'
cat > "$W/default/after.sh" <<A
bash $P lan2fw 10.0.0.0/8 tcp any 10.1.1.1/32 8000:8010 ACCEPT "regola di prova" > p_ok 2>&1; echo \$? > p_ok.rc
bash $P lan2fw 999.0.0.1 tcp any 10.1.1.1/32 80 ACCEPT x > p_ip 2>&1; echo \$? > p_ip.rc
bash $P lan2fw 10.0.0.1 tcp any 10.1.1.1/32 80 ACCEPT 'x;touch INIETTATO' > p_inj 2>&1; echo \$? > p_inj.rc
bash $P lan2fw 10.0.0.1 tcp any > p_args 2>&1; echo \$? > p_args.rc
A
# vars: regole scritte a mano con le variabili di firewallo.conf, poi salvataggio per il boot
prepare vars
printf '\n$NFT "add rule ip filter lan2fw ip saddr 10.9.9.9 tcp dport 443 counter accept comment \\"ESPLICITA\\""\n' >> "$W/vars/etc/firewallo/filter/lan2fw"
cat >> "$W/vars/etc/firewallo/nat/firewallo.nat" <<'N'
$NFT add rule ip nat POSTROUTING oifname "$WANIF_1" ip saddr 10.1.1.0/24 counter masquerade comment \"CON_NFT\"
nft add rule ip nat POSTROUTING oifname "$VPNIF_1" ip saddr 10.2.2.0/24 counter masquerade comment \"CON_VPNIF\"
for r in $LANRANGE; do nft add rule ip nat POSTROUTING oifname "$WANIF_1" ip saddr $r counter masquerade comment \"CON_LANRANGE\"; done
N
# regola DPI come la scrive magic_dpi.sh
printf '\nnft "insert rule ip filter FORWARD ip saddr 10.0.0.0/8 ip daddr 10.1.1.1/32 tcp sport 1-65535 tcp dport 80 counter jump dpi comment \\"DPI_WEB\\""\n' >> "$W/vars/etc/firewallo/filter/dpi"
# regola DPI come la scrive oggi magic_dpi.sh (dpi_rule), con blocco QUIC
bash -c '. "$1/usr/local/firewallo/lib/firewallo.lib" >/dev/null 2>&1; dpi_rule 10.0.0.0/8 0.0.0.0/0 both any 443 DPI_NUOVA quic' x "$REPO" > "$W/dpi_nuova"
printf '\n' >> "$W/vars/etc/firewallo/filter/dpi"; cat "$W/dpi_nuova" >> "$W/vars/etc/firewallo/filter/dpi"
# atomico: le regole sbagliate si saltano, le altre si caricano tutte e il firewall parte sempre
prepare atomico
cat > "$W/atomico/after.sh" <<'A'
R=etc/firewallo/filter/lan2fw
cp $R lan2fw.orig
printf '\nnft add rule ip filter lan2fw ip saddr 10.9.9.1 counter accept\nnft add rule ip filter lan2fw ip saddr 10.9.9.2 counter accept\n' >> $R
bash etc/init.d/firewallo.nft restart; nft list ruleset > rules_giuste
cp lan2fw.orig $R
# tre errori: parola mancante, graffa non chiusa (nft darebbe la colpa alla riga dopo), catena che non esiste
printf '\nnft add rule ip filter lan2fw sbagliata\nnft add rule ip filter lan2fw ip saddr 10.9.9.1 counter accept\nnft "add rule ip filter lan2fw tcp dport { 80, 443"\nnft add rule ip filter lan2fw ip saddr 10.9.9.2 counter accept\nnft add rule ip filter non_esiste counter accept\n' >> $R
bash etc/init.d/firewallo.nft stop > /dev/null 2>&1
bash etc/init.d/firewallo.nft start > out_ko 2>&1; nft list ruleset > rules_ko
bash etc/init.d/firewallo.nft restart > out_restart 2>&1; nft list ruleset > rules_restart_ko
# durante il restart il firewall non deve mai passare da aperto
nft monitor > monitor & M=$!; sleep 0.5
bash etc/init.d/firewallo.nft restart; sleep 0.5; kill $M
# nft che non funziona: errore, e il firewall acceso resta com'è
sed 's#command /usr/sbin/nft -c#false#' etc/init.d/firewallo.nft > rotto.nft
bash rotto.nft start > out_rotto 2>&1; nft list ruleset > rules_rotto
sed -i 's|^NFT=.*|IPT="/sbin/iptables"|' etc/firewallo/firewallo.conf
bash etc/init.d/firewallo.nft start > out_ipt 2>&1; echo $? > ipt.rc; nft list ruleset > rules_ipt
A
save_after() { # caso backend: salva, poi ferma il firewall e prova a salvare di nuovo
    cat > "$W/$1/after.sh" <<A
systemctl() { :; }
. usr/local/firewallo/lib/firewallo.lib
NFT_SAVED=\$PWD/saved
save_rules > save_ok 2>&1; echo \$? > save_ok.rc
cp saved saved_running
save_status > /dev/null 2>&1; echo \$? > status_uguali.rc
#Le stesse regole scritte da un nft più vecchio, poi un file a cui manca davvero una regola
sed 's/ burst 5 packets//' saved_running > saved; cmp -s saved saved_running; echo \$? > status_diverso.rc
save_status > /dev/null 2>&1; echo \$? > status_vecchio.rc
grep -v ESPLICITA saved_running > saved; save_status > /dev/null 2>&1; echo \$? > status_manca.rc
cp saved_running saved
bash etc/init.d/firewallo.$2 stop > /dev/null 2>&1
save_rules > save_stop 2>&1; echo \$? > save_stop.rc
A
}
save_after vars nft
load default nft & load debug nft & load baddns nft & load vars nft & load atomico nft &
wait

loaded() { # caso: policy DROP e SSH dalla LAN presenti
    local r=$W/$1/rules
    grep -q 'hook input .*policy drop' "$r" && grep -q 'ACCEPTED tcp 22 lan2fw' "$r"
}
echo "== Regole nftables"
check "configurazione predefinita caricata" loaded default
check "nessun errore all'avvio" hasnt 'configuration errors' "$W/default/out"
check "niente log di stato con DEBUG=no" hasnt 'ACCEPT state' "$W/default/rules"
check "log di stato con DEBUG=yes" grep -q 'ACCEPT state' "$W/debug/rules"
check "DNS non valido: avviso" grep -q 'Invalid DNS address bad.dns' "$W/baddns/out"
check "DNS non valido: SSH dalla LAN resta aperto" loaded baddns
check "il limite DNS vale per i log, non per le richieste" bash -c "grep -qE 'ip daddr 8.8.8.8 udp dport 53 counter.*accept' '$W/default/rules' && ! grep 'limit rate' '$W/default/rules' | grep -q accept"
check "nessuna regola accetta dalla porta 53 dei DNS" bash -c "! grep -v 127.0.0.1 '$W/default/rules' | grep -E 'sport (53|domain) '"
echo "== Caricamento atomico"
check "3 regole sbagliate: il firewall parte da fermo" grep -q 'hook input .*policy drop' "$W/atomico/rules_ko"
check "3 regole sbagliate: tutte le altre caricate, comprese quelle vicine" cmp "$W/atomico/rules_giuste" "$W/atomico/rules_ko"
check "3 regole sbagliate: scritte tutte e tre" bash -c "[ \$(grep -c 'WRONG RULE SKIPPED' '$W/atomico/out_ko') = 3 ] && grep -q 'SKIPPED: add rule ip filter lan2fw tcp dport { 80, 443' '$W/atomico/out_ko'"
check "restart: stesse regole di start" cmp "$W/atomico/rules_ko" "$W/atomico/rules_restart_ko"
check "restart: regole saltate scritte a schermo" bash -c "[ \$(grep -c 'WRONG RULE SKIPPED' '$W/atomico/out_restart') = 3 ]"
check "restart dal menù: non passa da stop" bash -c "! sed -n '/^restart () {/,/^}/p' '$REPO/usr/sbin/firewallo' | grep -qw stop"
check "restart: il firewall non si apre mai" bash -c "grep -q 'policy drop' '$W/atomico/monitor' && ! grep -E 'chain ip filter (INPUT|FORWARD|OUTPUT).*policy accept' '$W/atomico/monitor'"
check "nft che non funziona: errore e regole di prima" bash -c "grep -q 'nft does not work' '$W/atomico/out_rotto' && cmp '$W/atomico/rules_ko' '$W/atomico/rules_rotto'"
echo "== Regole scritte a mano"
check "filter: regola con \$NFT caricata" grep -q 'comment "ESPLICITA"' "$W/vars/rules"
check "nat: regola con \$NFT caricata" grep -q 'comment "CON_NFT"' "$W/vars/rules"
check "nat: \$VPNIF_1 valorizzata" grep -q 'oifname "tun0" .*CON_VPNIF' "$W/vars/rules"
check "nat: \$LANRANGE valorizzata" bash -c "[ \$(grep -c 'CON_LANRANGE' '$W/vars/rules') = 2 ]"
check "nessun errore all'avvio" hasnt 'configuration errors' "$W/vars/out"
echo "== DPI (Suricata)"
check "la regola del wizard porta a dpi" bash -c "grep -q 'jump dpi comment \"DPI_WEB\"' '$W/vars/rules'"
check "dpi segna la connessione e torna alle regole di zona, senza coda" bash -c "c=\$(awk '/chain dpi \{/{f=1} f{print} f&&/^\t}/{exit}' '$W/vars/rules'); echo \"\$c\" | grep -q 'ct mark set .* return' && ! echo \"\$c\" | grep -q queue"
check "la coda è dopo FORWARD (priority 10) e solo per i segnati" bash -c "c=\$(awk '/chain dpi_queue \{/{f=1} f{print} f&&/^\t}/{exit}' '$W/vars/rules'); echo \"\$c\" | grep -q 'hook forward priority filter + 10' && echo \"\$c\" | grep -q 'ct mark & 0x40000000 == 0x40000000 .*queue'"
check "regola nuova del wizard: TCP e UDP, solo connessioni nuove" grep -qE 'meta l4proto \{ tcp, udp \} th dport 443 ct state new counter .*jump dpi comment "DPI_NUOVA"' "$W/vars/rules"
check "regola nuova del wizard: QUIC rifiutato" grep -qE 'udp dport 443 counter .*reject comment "DPI_NUOVA_QUIC"' "$W/vars/rules"

echo "== Regole DPI e di Suricata (wizard)"
L="$REPO/usr/local/firewallo/lib/firewallo.lib"
S=$W/suricata; mkdir -p "$S"
# ogni prova in una shell nuova con la libreria del repository e file temporanei
lib() { bash -c '. "$1" >/dev/null 2>&1; DPI_RULES=$2/block.rules DPI_FILE=$2/dpi DPI_SERVICES=$3; shift 3; eval "$*"' x "$L" "$S" "$REPO/usr/local/firewallo/data/dpi_services" "$@"; }
printf '#regole\n' > "$S/dpi"
lib 'dpi_rule 10.0.0.0/8 0.0.0.0/0 tcp any 443 PRIMA quic >> $DPI_FILE; echo >> $DPI_FILE; dpi_rule 10.0.0.0/8 0.0.0.0/0 udp 1000:2000 53 SECONDA >> $DPI_FILE'
check "regola DPI: intervallo di porte" grep -q 'meta l4proto udp th sport 1000-2000 th dport 53 ct state new' "$S/dpi"
lib 'dpi_rule_remove PRIMA'; echo $? > "$S/rm_ok.rc"
lib 'dpi_rule_remove NON_CE'; echo $? > "$S/rm_ko.rc"
lib dpi_rule_list > "$S/list"
check "regola DPI tolta con la sua regola QUIC" bash -c "[ \$(cat '$S/rm_ok.rc') = 0 ] && ! grep -q PRIMA '$S/dpi' && grep -q 'comment .*SECONDA' '$S/dpi'"
check "elenco delle regole DPI" bash -c "[ \"\$(cat '$S/list')\" = SECONDA ]"
check "regola DPI inesistente: errore" bash -c "[ \$(cat '$S/rm_ko.rc') = 1 ]"
# dpi_rule_add: scrive in filter/dpi e applica subito, se il firewall è acceso
printf '#regole' > "$S/dpi_live"
timeout 30 unshare -rn bash -c '. "$1" >/dev/null 2>&1; NFT=nft DPI_FILE=$2
    nft add table ip filter; nft "add chain ip filter FORWARD { type filter hook forward priority 0; policy drop; }"; nft add chain ip filter dpi
    dpi_rule_add "$(dpi_rule 10.0.0.0/8 0.0.0.0/0 both any any DPI_LAN_1 quic)"; echo $? > $2.rc; nft list chain ip filter FORWARD > $2.nft' x "$L" "$S/dpi_live"
bash -c '. "$1" >/dev/null 2>&1; NFT=nft DPI_FILE=$2; dpi_rule_add "$(dpi_rule 10.0.0.0/8 0.0.0.0/0 tcp any 443 SPENTO)"; echo $? > $2.off.rc' x "$L" "$S/dpi_live"
check "regola DPI applicata subito al firewall acceso" bash -c "[ \$(cat '$S/dpi_live.rc') = 0 ] && grep -q 'jump dpi comment \"DPI_LAN_1\"' '$S/dpi_live.nft' && grep -q 'reject comment \"DPI_LAN_1_QUIC\"' '$S/dpi_live.nft'"
check "firewall spento: regola solo nel file" bash -c "[ \$(cat '$S/dpi_live.off.rc') = 1 ] && grep -q '^#regole\$' '$S/dpi_live' && [ \"\$(grep -c '^#COMMENT:' '$S/dpi_live')\" = 2 ]"
lib 'suricata_block Facebook; suricata_block Facebook; suricata_block DNS'
check "Facebook: dominio intero e sottodomini, non notfacebook.com" grep -qF 'tls.sni; dotprefix; content:".facebook.com"; nocase; endswith; sid:1000001;' "$S/block.rules"
check "anche gli altri domini del servizio (fbcdn.net)" grep -qF 'content:".fbcdn.net"' "$S/block.rules"
check "servizio già bloccato: nessun doppione" bash -c "[ \$(grep -c 'content:\".facebook.com\"' '$S/block.rules') = 2 ]"
check "protocollo nell'intestazione (DNS anche su UDP)" grep -qE '^drop dns any any -> any any \(msg:"firewallo: DNS"; sid:1000011;' "$S/block.rules"
lib 'suricata_unblock Facebook'
check "sblocco: tolto solo quel servizio" bash -c "! grep -q Facebook '$S/block.rules' && grep -q 'firewallo: DNS' '$S/block.rules'"
check "sid nuovi dopo l'ultimo usato" bash -c "[ \"\$(bash -c '. \"$L\" >/dev/null 2>&1; DPI_RULES=$S/block.rules suricata_next_sid')\" = 1000012 ]"
if command -v suricata >/dev/null; then
    mkdir -p "$S/all/rules" "$S/all/log"
    sed -e "s|/etc/suricata/rules|$S/all/rules|" -e "s|/var/log/suricata/|$S/all/log/|" -e "/^unix-command:/,/enabled:/ s/enabled: yes/enabled: no/" \
        "$REPO/usr/local/firewallo/ansible/postinst/suricata.yaml" > "$S/all/s.yaml"
    bash -c '. "$1" >/dev/null 2>&1; DPI_RULES=$2 DPI_SERVICES=$3; while read -r n; do suricata_block "$n"; done < <(dpi_service_names)' x "$L" "$S/all/rules/block.rules" "$REPO/usr/local/firewallo/data/dpi_services"
    check "suricata -T: suricata.yaml e i blocchi di tutti i servizi validi" bash -c "timeout 120 suricata -T -c '$S/all/s.yaml' -l '$S/all/log' && grep -q ' 0 rules failed' '$S/all/log/suricata.log'"
else
    echo "  (suricata non installato: salto la prova delle regole con suricata -T)"
fi
saved_ok() { # caso testo_atteso
    [ "$(cat "$W/$1/save_ok.rc")" = 0 ] && grep -q -- "$2" "$W/$1/saved" &&
    [ "$(cat "$W/$1/save_stop.rc")" = 1 ] && cmp -s "$W/$1/saved" "$W/$1/saved_running"
}
echo "== Salvataggio per il boot (save_rules)"
check "nftables: il file inizia con flush ruleset" bash -c "[ \"\$(sed -n 2p '$W/vars/saved')\" = 'flush ruleset' ]"
check "nftables: regole attive salvate, file intatto dopo lo stop" saved_ok vars 'comment "ESPLICITA"'
status() { [ "$(cat "$W/vars/status_$1.rc")" = "$2" ]; }
check "avviso modifiche non salvate: no, se le regole sono uguali" status uguali 1
check "avviso modifiche non salvate: no, se cambia solo la notazione di nft" bash -c "[ \$(cat '$W/vars/status_diverso.rc') = 1 ] && [ \$(cat '$W/vars/status_vecchio.rc') = 1 ]"
check "avviso modifiche non salvate: sì, se manca una regola" status manca 0
echo "== Solo nftables"
check "configurazione per iptables: start rifiuta e lascia le regole attive" bash -c "[ \$(cat '$W/atomico/ipt.rc') = 1 ] && grep -q 'no longer supported' '$W/atomico/out_ipt' && cmp '$W/atomico/rules_ko' '$W/atomico/rules_ipt'"
senza_iptables() { ! grep -rnE '(^|[^a-z-])ip6?tables(-save|-restore)? +-|\$\{?IPT\b' "$REPO/etc/init.d" "$REPO/usr/sbin" "$REPO/usr/local/firewallo/bin" "$REPO/usr/local/firewallo/lib" "$REPO/usr/local/firewallo/ansible"; }
check "nessun comando iptables rimasto nel programma" senza_iptables

echo "== Aggiunta regole (filter_parser.sh)"
is() { [ "$(cat "$W/default/$1.rc" 2>/dev/null)" = "$2" ]; }
check "regola valida applicata" bash -c "grep -q 'dport 8000-8010.*regola_di_prova' '$W/default/rules_after'"
check "regola valida salvata, uscita 0" bash -c "[ \$(cat '$W/default/p_ok.rc') = 0 ] && grep -q regola_di_prova '$W/default/etc/firewallo/filter/lan2fw'"
check "IP non valido: errore" is p_ip 1
check "commento pericoloso: errore" bash -c "[ \$(cat '$W/default/p_inj.rc') = 1 ] && [ ! -e '$W/default/INIETTATO' ]"
check "argomenti mancanti: errore" is p_args 1

# ---------- Controllo di firewallo.conf ----------
echo "== Controllo di firewallo.conf"
cc() { # caso: crea la configurazione, lancia check_conf con interfacce finte
    local d=$W/cc_$1; mkdir -p "$d/net" "$d/conf"; [ -f "$d/conf/firewallo.conf" ] || cp "$REPO/etc/firewallo/firewallo.conf" "$d/conf/"
    for i in $2; do touch "$d/net/$i"; done
    bash -c 'DIRCONF=$1; . "$1/firewallo.conf"; shift; for a in "$@"; do eval "$a"; done
        eval "$(sed -n "/^color_text *()/,/^}/p;/^check_conf *()/,/^}/p" "'"$REPO"'/usr/local/firewallo/lib/firewallo.lib")"
        NET_DIR=$(dirname "$DIRCONF")/net NFT=/bin/true check_conf; echo "rc=$?"' cc "$d/conf" "${@:3}" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' > "$d/out"
}
cc ok "ens18 ens19 ens20 eth0 eth1 eth2 tun0 wg0" 'LANIF="ens18 eth0"' 'WANIF="ens19 eth1"' 'DMZIF="ens20 eth2"' 'VPNIF="tun0 wg0"'
mkdir -p "$W/cc_bad/conf"; sed '1a VERS="0.1"' "$REPO/etc/firewallo/firewallo.conf" > "$W/cc_bad/conf/firewallo.conf"; touch "$W/cc_bad/conf/firewallo.conf.dpkg-dist"
cc bad "ens18 ens19" 'LANIF="ens18 eth9"' 'WANIF="ens19 ens18 ppp0"' 'DMZIF=""' 'VPNIF="g0 wg0"' 'LANRANGE="10.1.1.0/24 10.81.81.0/33"' 'DMZRANGE="300.1.1.1"'
B=$W/cc_bad/out
check "configurazione corretta: nessun avviso" bash -c "[ \"\$(cat '$W/cc_ok/out')\" = rc=0 ]"
check "interfacce che non esistono" grep -qE 'non esistono.* eth9 g0$' "$B"
check "ppp/wg: solo avviso di interfaccia non presente ora" grep -qE 'non presenti ora.* ppp0 wg0' "$B"
check "interfaccia in due zone" grep -qE 'più di una zona: ens18' "$B"
check "reti scritte male" grep -qE 'LANRANGE/DMZRANGE: 10.81.81.0/33 300.1.1.1' "$B"
check "riga VERS= vecchia" grep -q 'VERS= non serve' "$B"
check "file .dpkg-dist" grep -q 'firewallo.conf.dpkg-dist' "$B"
check "con avvisi ritorna 1" grep -q '^rc=1' "$B"
check "avvio: avvisi stampati, nessun errore" bash -c "grep -q 'non esistono' '$W/default/out' && ! grep -q 'configuration errors' '$W/default/out'"

# ---------- Aggiornamento .deb ----------
echo "== Aggiornamento .deb"
VERS=$(. "$REPO/usr/local/firewallo/lib/version"; echo "$VERS")
build() { # sorgente nome
    mkdir -p "$W/deb_$2"; timeout 60 bash "$1/usr/share/doc/firewallo/build.sh" batch "$W/deb_$2" > "$W/deb_$2/log" 2>&1 </dev/null && mv "$W/deb_$2"/*.deb "$W/$2.deb"
}
tree() { mkdir -p "$W/src_$1"; cp -r "$REPO/etc" "$REPO/usr" "$W/src_$1/"; }
# vecchia: VERS ancora in firewallo.conf e valori predefiniti diversi; prev: cambia solo il programma
tree vecchia; tree prev
for t in vecchia prev; do echo 'VERS="0.1"' > "$W/src_$t/usr/local/firewallo/lib/version"; done
sed -i '1a VERS="0.1"' "$W/src_vecchia/etc/firewallo/firewallo.conf"
echo "# vecchia versione" >> "$W/src_vecchia/usr/local/firewallo/ansible/postinst/suricata.yaml"
build "$REPO" nuova & build "$W/src_vecchia" vecchia & build "$W/src_prev" prev & wait
if [ ! -f "$W/nuova.deb" ] || [ ! -f "$W/vecchia.deb" ] || [ ! -f "$W/prev.deb" ]; then
    ko "creazione pacchetti"; cat "$W"/deb_*/log
else
    ok "creazione pacchetti"
    # pacchetto come lo creava il vecchio firew-install.yml: senza conffiles
    dpkg-deb -R "$W/vecchia.deb" "$W/raw" && rm "$W/raw/DEBIAN/conffiles" && dpkg-deb --root-owner-group --build "$W/raw" "$W/senza.deb" >/dev/null

    inst() { # root pacchetto [opzioni dpkg]
        local r=$1 p=$2; shift 2
        unshare -r dpkg --root="$r" --log=/dev/null --force-depends --force-script-chrootless "$@" -i "$p" </dev/null >> "$r.log" 2>&1
    }
    upgrade() { # caso vecchio_pacchetto [opzioni dpkg]
        local r=$W/root_$1 c=$W/root_$1/etc/firewallo p=$2; shift 2
        mkdir -p "$r/var/lib/dpkg/updates" "$r/var/lib/dpkg/info"; touch "$r/var/lib/dpkg/status"
        inst "$r" "$W/$p.deb" || return
        sed -i 's/^LANIF=.*/LANIF="MIA_LAN"/' "$c/firewallo.conf"
        echo '#MIA_REGOLA' >> "$c/filter/lan2wan"; echo '#MIO_NAT' >> "$c/nat/firewallo.nat"
        [ -f "$r.mod_yaml" ] && echo '# MIO_YAML' >> "$r/etc/suricata/suricata.yaml"
        (cd "$c" && md5sum firewallo.conf filter/lan2wan nat/firewallo.nat) > "$r.md5"
        inst "$r" "$W/nuova.deb" "$@"; echo $? > "$r.rc"
    }
    KEEP_CONF="--force-confdef --force-confold"
    touch "$W/root_vecchia.mod_yaml"
    # configurazione per iptables: l'aggiornamento si deve rifiutare senza toccare niente
    rifiuto() {
        local r=$W/root_ipt; mkdir -p "$r/var/lib/dpkg/updates" "$r/var/lib/dpkg/info"; touch "$r/var/lib/dpkg/status"
        inst "$r" "$W/prev.deb" || return
        sed -i 's|^NFT=.*|IPT="/sbin/iptables"|' "$r/etc/firewallo/firewallo.conf"
        (cd "$r" && find etc usr -type f -exec md5sum {} +) > "$r.md5"
        inst "$r" "$W/nuova.deb" $KEEP_CONF; echo $? > "$r.rc"
    }
    rifiuto & upgrade vecchia vecchia $KEEP_CONF & upgrade senza senza $KEEP_CONF & upgrade prev prev & wait
    kept() { [ "$(cat "$W/root_$1.rc")" = 0 ] && (cd "$W/root_$1/etc/firewallo" && md5sum -c "$W/root_$1.md5"); }
    check "da versione vecchia: configurazioni intatte" kept vecchia
    check "da pacchetto del vecchio Ansible: configurazioni intatte" kept senza
    check "cambia solo il programma: nessuna domanda" kept prev
    check "il programma è quello nuovo ($VERS)" grep -q "\"$VERS\"" "$W/root_vecchia/usr/local/firewallo/lib/version"
    check "configurazione per iptables: aggiornamento rifiutato, niente cambiato" bash -c "[ \$(cat '$W/root_ipt.rc') != 0 ] && grep -q 'nothing was changed' '$W/root_ipt.log' && cd '$W/root_ipt' && md5sum --quiet -c '$W/root_ipt.md5'"
    check "suricata.yaml modificato: conservato" grep -q MIO_YAML "$W/root_vecchia/etc/suricata/suricata.yaml"
    check "suricata raccomandato, non obbligatorio" bash -c "dpkg-deb -f '$W/nuova.deb' Recommends | grep -qw suricata && ! dpkg-deb -f '$W/nuova.deb' Depends | grep -qw suricata"
    check "block.rules creato all'installazione" test -s "$W/root_senza/etc/suricata/rules/block.rules"
    check "suricata.yaml non modificato: aggiornato" cmp "$W/root_senza/etc/suricata/suricata.yaml" "$REPO/usr/local/firewallo/ansible/postinst/suricata.yaml"
    [ $FAILED = 0 ] || tail -n 15 "$W"/root_*.log
fi

echo
if [ $FAILED = 0 ]; then echo "RISULTATO: OK"; else echo "RISULTATO: ERRORE"; exit 1; fi
