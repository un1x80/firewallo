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

for c in unshare nft dpkg dpkg-deb dpkg-parsechangelog dh md5sum python3; do
    command -v $c >/dev/null || { echo "ERRORE: manca il comando $c"; exit 1; }
done
unshare -rn true || { echo "ERRORE: qui non si possono creare reti isolate (unshare -rn)"; exit 1; }

echo "== Sintassi"
for f in "$REPO"/usr/libexec/firewallo/* "$REPO"/usr/sbin/firewallo* "$REPO"/build.sh "$REPO"/debian/firewallo.p* \
         "$REPO"/usr/share/firewallo/lib/* "$REPO"/usr/share/firewallo/bin/*/*; do
    [ -f "$f" ] && { bash -n "$f" 2>"$W/syntax" || { ko "${f#"$REPO"/}"; cat "$W/syntax"; }; }
done
[ $FAILED = 0 ] && ok "script bash"

# ---------- Caricamento regole ----------
# Copia i file e ne riscrive i percorsi, così non si usano /etc/firewallo e /usr/share/firewallo del PC
prepare() {
    local d=$W/$1
    mkdir -p "$d"; cp -r "$REPO/etc" "$REPO/usr" "$d/"
    grep -rlIE '/etc/firewallo|/(usr/share|usr/libexec|var/log|var/lib|run)/firewallo' "$d" | xargs sed -i -E \
        -e "s#/(etc|usr/share|usr/libexec|var/log|var/lib|run)/firewallo#$d/\1/firewallo#g"
}
set_conf() { sed -i "s|^$2=.*|$2=\"$3\"|" "$W/$1/etc/firewallo/firewallo.conf"; }
load() { # caso backend
    local d=$W/$1 dump="nft list ruleset"
    timeout 120 unshare -rn bash -c "cd '$d'; bash usr/libexec/firewallo/firewallo.$2 start > out 2>&1; $dump > rules 2> dump_err; [ ! -f after.sh ] || bash after.sh; $dump > rules_after 2>/dev/null"
}

prepare default; prepare debug; set_conf debug DEBUG yes
prepare baddns; set_conf baddns DNS2 bad.dns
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
bash -c '. "$1/usr/share/firewallo/lib/firewallo.lib" >/dev/null 2>&1; dpi_rule 10.0.0.0/8 0.0.0.0/0 both any 443 DPI_NUOVA quic' x "$REPO" > "$W/dpi_nuova"
printf '\n' >> "$W/vars/etc/firewallo/filter/dpi"; cat "$W/dpi_nuova" >> "$W/vars/etc/firewallo/filter/dpi"
# atomico: le regole sbagliate si saltano, le altre si caricano tutte e il firewall parte sempre
prepare atomico
cat > "$W/atomico/after.sh" <<'A'
R=etc/firewallo/filter/lan2fw
cp $R lan2fw.orig
printf '\nnft add rule ip filter lan2fw ip saddr 10.9.9.1 counter accept\nnft add rule ip filter lan2fw ip saddr 10.9.9.2 counter accept\n' >> $R
bash usr/libexec/firewallo/firewallo.nft restart; nft list ruleset > rules_giuste
cp lan2fw.orig $R
# tre errori: parola mancante, graffa non chiusa (nft darebbe la colpa alla riga dopo), catena che non esiste
printf '\nnft add rule ip filter lan2fw sbagliata\nnft add rule ip filter lan2fw ip saddr 10.9.9.1 counter accept\nnft "add rule ip filter lan2fw tcp dport { 80, 443"\nnft add rule ip filter lan2fw ip saddr 10.9.9.2 counter accept\nnft add rule ip filter non_esiste counter accept\n' >> $R
bash usr/libexec/firewallo/firewallo.nft stop > /dev/null 2>&1
bash usr/libexec/firewallo/firewallo.nft start > out_ko 2>&1; nft list ruleset > rules_ko
bash usr/libexec/firewallo/firewallo.nft restart > out_restart 2>&1; nft list ruleset > rules_restart_ko
# durante il restart il firewall non deve mai passare da aperto
nft monitor > monitor & M=$!; sleep 0.5
bash usr/libexec/firewallo/firewallo.nft restart; sleep 0.5; kill $M
# nft che non funziona: errore, e il firewall acceso resta com'è
sed 's#command /usr/sbin/nft -c#false#' usr/libexec/firewallo/firewallo.nft > rotto.nft
bash rotto.nft start > out_rotto 2>&1; nft list ruleset > rules_rotto
sed -i 's|^NFT=.*|IPT="/sbin/iptables"|' etc/firewallo/firewallo.conf
bash usr/libexec/firewallo/firewallo.nft start > out_ipt 2>&1; echo $? > ipt.rc; nft list ruleset > rules_ipt
A
save_after() { # caso backend: salva, poi ferma il firewall e prova a salvare di nuovo
    cat > "$W/$1/after.sh" <<A
systemctl() { :; }
. usr/share/firewallo/lib/firewallo.lib
NFT_SAVED=\$PWD/saved
save_rules > save_ok 2>&1; echo \$? > save_ok.rc
cp saved saved_running
save_status > /dev/null 2>&1; echo \$? > status_uguali.rc
#Le stesse regole scritte da un nft più vecchio, poi un file a cui manca davvero una regola
sed 's/ burst 5 packets//' saved_running > saved; cmp -s saved saved_running; echo \$? > status_diverso.rc
save_status > /dev/null 2>&1; echo \$? > status_vecchio.rc
grep -v ESPLICITA saved_running > saved; save_status > /dev/null 2>&1; echo \$? > status_manca.rc
cp saved_running saved
bash usr/libexec/firewallo/firewallo.$2 stop > /dev/null 2>&1
save_rules > save_stop 2>&1; echo \$? > save_stop.rc
R=\$PWD/var/lib/firewallo/rules.nft; B="bash \$PWD/usr/libexec/firewallo/firewallo-boot"; mkdir -p var/lib/firewallo
b() { \$B > boot_\$1.out 2>&1; echo \$? > boot_\$1.rc; { sed -n 1,2p saved_running; nft list ruleset; } > boot_\$1; }
cp saved_running \$R; b buone
echo rovinato > \$R; nft flush ruleset; b rotte
nft flush ruleset; rm -rf var/log/firewallo; echo > var/log/firewallo; b nolog
A
}
save_after vars nft
# ipv6: traffico vero fra tre reti isolate (LAN eth0, WAN eth1, firewall in mezzo); ipv6no: IPV6="no"
for c in ipv6 ipv6no; do
    prepare $c; set_conf $c DNS2 2001:db8:53::1
    printf '\nnft "add rule ip filter lan2fw tcp dport 8081 counter accept comment \\"SOLO_PORTA 10.0.0.1\\""\nnft "add rule ip filter lan2fw ip saddr 10.9.9.9 tcp dport 8082 counter accept"\nnft add rule ip filter lan2fw sbagliata\n' >> "$W/$c/etc/firewallo/filter/lan2fw"
    cat > "$W/$c/after.sh" <<'A'
command -v ip >/dev/null && command -v python3 >/dev/null || exit 0
unshare -n sleep 60 & L=$!; unshare -n sleep 60 & X=$!; sleep 0.5
lan() { nsenter --net=/proc/$L/ns/net "$@"; }; wan() { nsenter --net=/proc/$X/ns/net "$@"; }
sysctl -qw net.ipv6.conf.all.forwarding=1 net.ipv6.conf.default.accept_dad=0
ip link set lo up
ip link add eth0 type veth peer name c0 netns $L; ip link add eth1 type veth peer name c0 netns $X
for i in eth0:1 eth1:2; do ip addr add fd00:${i#*:}::1/64 dev ${i%:*} nodad; ip link set ${i%:*} up; done
lan ip addr add fd00:1::2/64 dev c0 nodad; lan ip link set c0 up; lan ip -6 route add default via fd00:1::1
wan ip addr add fd00:2::2/64 dev c0 nodad; wan ip link set c0 up; wan ip -6 route add default via fd00:2::1
cat > srv.py <<'P'
import socket,sys,threading,time
def f(p):
    s=socket.socket(socket.AF_INET6); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("::",p)); s.listen()
    while True: s.accept()[0].close()
for p in map(int,sys.argv[1:]): threading.Thread(target=f,args=(p,),daemon=True).start()
time.sleep(50)
P
python3 srv.py 22 8081 8082 & P1=$!; wan python3 srv.py 443 8443 & P2=$!; lan python3 srv.py 443 & P3=$!
sleep 1.5
t() { "$1" python3 -c 'import socket,sys; socket.create_connection((sys.argv[1],int(sys.argv[2])),1.5)' $2 $3 2>/dev/null && echo "$4 si" || echo "$4 no"; }
{ t lan fd00:1::1 22 lan_ssh; t lan fd00:1::1 8081 lan_porta; t lan fd00:1::1 8082 lan_ipv4
  t wan fd00:2::1 22 wan_ssh; t lan fd00:2::2 443 lan2wan_443; t lan fd00:2::2 8443 lan2wan_8443; t wan fd00:1::2 443 wan2lan_443; } > traffico
kill $P1 $P2 $P3 $L $X 2>/dev/null
A
done
set_conf ipv6no IPV6 no
load ipv6 nft & load ipv6no nft &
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
check "3 regole sbagliate: scritte tutte e tre" bash -c "[ \$(grep -c 'WRONG RULE SKIPPED' '$W/atomico/out_ko') = 3 ] && grep -q 'SKIPPED: add rule inet filter lan2fw tcp dport { 80, 443' '$W/atomico/out_ko'"
check "restart: stesse regole di start" cmp "$W/atomico/rules_ko" "$W/atomico/rules_restart_ko"
check "restart: regole saltate scritte a schermo" bash -c "[ \$(grep -c 'WRONG RULE SKIPPED' '$W/atomico/out_restart') = 3 ]"
check "restart dal menù: non passa da stop" bash -c "! sed -n '/^restart () {/,/^}/p' '$REPO/usr/sbin/firewallo' | grep -qw stop"
check "restart: il firewall non si apre mai" bash -c "grep -q 'policy drop' '$W/atomico/monitor' && ! grep -E 'chain inet filter (INPUT|FORWARD|OUTPUT).*policy accept' '$W/atomico/monitor'"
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
check "regola nuova del wizard: QUIC rifiutato" grep -qE 'udp dport 443 counter .*reject with icmp port-unreachable comment "DPI_NUOVA_QUIC"' "$W/vars/rules"

echo "== Regole DPI e di Suricata (wizard)"
L="$REPO/usr/share/firewallo/lib/firewallo.lib"
S=$W/suricata; mkdir -p "$S"
# ogni prova in una shell nuova con la libreria del repository e file temporanei
lib() { bash -c '. "$1" >/dev/null 2>&1; DPI_RULES=$2/block.rules DPI_FILE=$2/dpi DPI_SERVICES=$3; shift 3; eval "$*"' x "$L" "$S" "$REPO/usr/share/firewallo/data/dpi_services" "$@"; }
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
    nft add table inet filter; nft "add chain inet filter FORWARD { type filter hook forward priority 0; policy drop; }"; nft add chain inet filter dpi
    dpi_rule_add "$(dpi_rule 10.0.0.0/8 0.0.0.0/0 both any any DPI_LAN_1 quic)"; echo $? > $2.rc; nft list chain inet filter FORWARD > $2.nft' x "$L" "$S/dpi_live"
bash -c '. "$1" >/dev/null 2>&1; NFT=nft DPI_FILE=$2; dpi_rule_add "$(dpi_rule 10.0.0.0/8 0.0.0.0/0 tcp any 443 SPENTO)"; echo $? > $2.off.rc' x "$L" "$S/dpi_live"
check "regola DPI applicata subito al firewall acceso" bash -c "[ \$(cat '$S/dpi_live.rc') = 0 ] && grep -q 'jump dpi comment \"DPI_LAN_1\"' '$S/dpi_live.nft' && grep -q 'reject with icmp port-unreachable comment \"DPI_LAN_1_QUIC\"' '$S/dpi_live.nft'"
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
    sed -e "s|/etc/firewallo/suricata|$S/all/rules|" -e "s|/var/log/firewallo/suricata/|$S/all/log/|" -e "/^unix-command:/,/enabled:/ s/enabled: yes/enabled: no/" \
        "$REPO/etc/firewallo/suricata/suricata.yaml" > "$S/all/s.yaml"
    bash -c '. "$1" >/dev/null 2>&1; DPI_RULES=$2 DPI_SERVICES=$3; while read -r n; do suricata_block "$n"; done < <(dpi_service_names)' x "$L" "$S/all/rules/block.rules" "$REPO/usr/share/firewallo/data/dpi_services"
    check "suricata -T: suricata.yaml e i blocchi di tutti i servizi validi" bash -c "timeout 120 suricata -T -c '$S/all/s.yaml' -l '$S/all/log' && grep -q ' 0 rules failed' '$S/all/log/suricata.log'"
else
    echo "  (suricata non installato: salto la prova delle regole con suricata -T)"
fi
saved_ok() { # caso testo_atteso
    [ "$(cat "$W/$1/save_ok.rc")" = 0 ] && grep -q -- "$2" "$W/$1/saved" &&
    [ "$(cat "$W/$1/save_stop.rc")" = 1 ] && cmp -s "$W/$1/saved" "$W/$1/saved_running"
}
echo "== Avvio della macchina (firewallo-boot)"
boot_ok() { [ "$(cat "$W/$1/boot_$2.rc")" = 0 ] && cmp -s "$W/$1/saved_running" "$W/$1/boot_$2"; }
check "regole salvate caricate" boot_ok vars buone
check "file salvato rovinato: parte dalla configurazione, chiuso" bash -c "[ \$(cat '$W/vars/boot_rotte.rc') = 0 ] && grep -q 'hook input .*policy drop' '$W/vars/boot_rotte'"
check "log non scrivibile: il firewall parte lo stesso" bash -c "[ \$(cat '$W/vars/boot_nolog.rc') = 0 ] && grep -q 'hook input .*policy drop' '$W/vars/boot_nolog'"
check "firewallo.service valido" bash -c "command -v systemd-analyze >/dev/null || exit 0; sed 's|/usr/libexec/firewallo/firewallo-boot|/bin/true|' '$REPO/usr/lib/systemd/system/firewallo.service' > '$W/firewallo.service' && ! systemd-analyze verify --man=no '$W/firewallo.service' 2>&1 | grep firewallo.service"

echo "== IPv6"
R6=$W/ipv6/rules
check "le regole di zona valgono anche per IPv6" bash -c "grep -q 'hook input .*policy drop' '$R6' && grep -q 'tcp dport 22 .*lan2fw' '$R6' && grep -q 'jump wan2lan' '$R6'"
check "regola scritta a mano senza indirizzi: anche IPv6" grep -q SOLO_PORTA "$R6"
check "una tabella sola: niente più ip filter" bash -c "grep -q '^table inet filter' '$R6' && ! grep -qE '^table ip6? filter' '$R6'"
check "DNS IPv6 in firewallo.conf accettato" grep -q 'ip6 daddr 2001:db8:53::1 udp dport 53' "$R6"
check "regola sbagliata detta una volta sola" bash -c "[ \$(grep -c 'WRONG RULE SKIPPED' '$W/ipv6/out') = 1 ]"
check "IPV6=no: tutto bloccato" bash -c "[ \$(grep -c 'meta nfproto ipv6 counter.*drop' '$W/ipv6no/rules') = 3 ]"
if [ -f "$W/ipv6/traffico" ]; then
    traf() { check "traffico IPv6: $4" grep -qx "$2 $3" "$W/$1/traffico"; }
    traf ipv6 lan_ssh si "SSH dalla LAN passa"
    traf ipv6 lan_porta si "porta aperta a mano passa"
    traf ipv6 lan_ipv4 no "regola solo IPv4 non apre in IPv6"
    traf ipv6 wan_ssh no "SSH dalla WAN bloccato"
    traf ipv6 lan2wan_443 si "LAN verso WAN 443 passa"
    traf ipv6 lan2wan_8443 no "LAN verso WAN, porta non permessa bloccata"
    traf ipv6 wan2lan_443 no "WAN verso LAN bloccato"
    check "traffico IPv6 con IPV6=no: non passa niente" bash -c "[ \$(grep -c ' no$' '$W/ipv6no/traffico') = 7 ]"
else
    echo "  (mancano ip o python3: salto le prove con traffico IPv6)"
fi
echo "== Salvataggio per il boot (save_rules)"
check "nftables: il file inizia con flush ruleset" bash -c "[ \"\$(sed -n 2p '$W/vars/saved')\" = 'flush ruleset' ]"
check "nftables: regole attive salvate, file intatto dopo lo stop" saved_ok vars 'comment "ESPLICITA"'
status() { [ "$(cat "$W/vars/status_$1.rc")" = "$2" ]; }
check "avviso modifiche non salvate: no, se le regole sono uguali" status uguali 1
check "avviso modifiche non salvate: no, se cambia solo la notazione di nft" bash -c "[ \$(cat '$W/vars/status_diverso.rc') = 1 ] && [ \$(cat '$W/vars/status_vecchio.rc') = 1 ]"
check "avviso modifiche non salvate: sì, se manca una regola" status manca 0
echo "== Solo nftables"
check "configurazione per iptables: start rifiuta e lascia le regole attive" bash -c "[ \$(cat '$W/atomico/ipt.rc') = 1 ] && grep -q 'no longer supported' '$W/atomico/out_ipt' && cmp '$W/atomico/rules_ko' '$W/atomico/rules_ipt'"
senza_iptables() { ! grep -rnE '(^|[^a-z-])ip6?tables(-save|-restore)? +-|\$\{?IPT\b' "$REPO/usr/libexec" "$REPO/usr/sbin" "$REPO/usr/share/firewallo/bin" "$REPO/usr/share/firewallo/lib" "$REPO/ansible"; }
check "nessun comando iptables rimasto nel programma" senza_iptables

# ---------- firewallo-ctl ----------
echo "== firewallo-ctl"
prepare ctl; C=$W/ctl; echo 'VERS="9.9"' > "$C/usr/share/firewallo/lib/version"
cat > "$C/etc/firewallo/filter/lan2wan" <<'A'
#OPEN PORTS
TCPPORT="22  443" # commento
UDPPORT=""
# nft "add rule inet filter lan2wan tcp dport 1 accept"
nft "add rule ip filter lan2wan ip saddr 10.0.0.1 tcp dport 80 \
log prefix \"web : \" counter accept"
$NFT "insert rule inet filter FORWARD udp dport 443 reject"
touch ESEGUITO
A
cat > "$C/prova.sh" <<A
ctl() { bash usr/sbin/firewallo-ctl "\$@"; }
ctl --json status > fermo.json
ctl --json list lan2wan > zona.json; ctl list lan2wan > zona.txt; ctl --json list > tutte.json
ctl list ../firewallo.conf > /dev/null 2>&1; echo \$? > zona.rc
ctl --json pippo > err.json; echo \$? > cmd.rc
bash usr/libexec/firewallo/firewallo.nft start > /dev/null 2>&1; rm -f ESEGUITO
ctl --json status > attivo.json; ctl status > attivo.txt
ctl --json list > /dev/null; [ ! -e ESEGUITO ]; echo \$? > esegue.rc
mkdir -p var/lib/firewallo; { echo flush ruleset; nft list ruleset; } > var/lib/firewallo/rules.nft
ctl --json status > salvato.json
A
( cd "$C" && timeout 60 unshare -rn bash prova.sh ) > "$C/out" 2>&1
json() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not ($2))" "$C/$1"; }
check "status: fermo" json fermo.json 'd["ok"] and d["running"] is False and d["saved"] is None'
check "status: attivo ma mai salvato" json attivo.json 'd["running"] and d["saved"] is False and any(m["level"]=="error" for m in d["messages"])'
check "status: versione, messaggi senza colori" json attivo.json 'd["version"]=="9.9" and not any("\x1b" in m["text"] for m in d["messages"])'
check "status: regole salvate riconosciute" json salvato.json 'any(m["level"]=="ok" for m in d["messages"])'
check "status: testo per chi legge" grep -q 'Firewall attivo' "$C/attivo.txt"
check "list: porte" json zona.json 'd["zones"][0]["tcp"]==["22","443"] and d["zones"][0]["udp"]==[]'
check "list: regola su due righe, commenti saltati" json zona.json 'd["zones"][0]["rules"][0]=={"n":1,"line":5,"type":"rule","chain":"lan2wan","text":"ip saddr 10.0.0.1 tcp dport 80 log prefix \"web : \" counter accept"}'
check "list: catena diversa e righe che non sono regole" json zona.json '[(r["n"],r["type"],r["chain"]) for r in d["zones"][0]["rules"]][1:]==[(2,"rule","FORWARD"),(3,"other","")]'
check "list: tutte le zone" json tutte.json 'len(d["zones"])==26'
check "list: i file non vengono eseguiti" grep -qx 0 "$C/esegue.rc"
check "errori: uscita 2 e JSON valido" bash -c "grep -qx 2 '$C/zona.rc' && grep -qx 2 '$C/cmd.rc' && python3 -I -m json.tool '$C/err.json'"

echo "== firewallo-ctl add, del"
prepare add; C=$W/add
cat > "$C/prova.sh" <<'A'
F=etc/firewallo/filter/lan2wan
ctl() { usr/sbin/firewallo-ctl "$@"; }
n=0; no() { n=$((n+1)); ctl "$@" > no$n.out 2>&1; echo "$? $*" >> no.rc; }
printf 'TCPPORT="22"\nUDPPORT=""\n#MIO COMMENTO' > $F; chmod 640 $F
ctl --json add lan2wan tcp 8000:8010 from 10.0.0.0/8 to 10.1.1.1 sport any comment "regola di prova" log ACCEPT > uno.json
ctl add lan2wan udp 53 > /dev/null; ctl add lan2wan tcp 25 from fd00::/8 drop > /dev/null
stat -c %a $F > modo; cp $F prima_no
no add lan2wan tcp 80 from 999.0.0.1; no add lan2wan tcp 80 from host.example; no add lan2wan tcp 70000; no add lan2wan tcp 90-80
no add lan2wan tcp 80 comment 'x";touch INIETTATO;"'; no add lan2wan tcp 80 comment '$(touch INIETTATO)'; no add lan2wan icmp 80
no add lan2wan tcp 80 from 10.0.0.1 to fd00::1; no add lan2wan tcp 80 pippo; no add lan2wan tcp; no add ../nat/x tcp 80; no add dpi tcp 80
no add lan2wan tcp 80 from fd00::/200; no del lan2wan 9; no del lan2wan; no del lan2wan x
cmp $F prima_no > /dev/null; echo $? > intatto.rc
bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; nft list chain inet filter lan2wan > attive
printf '#COMMENT:vecchia\nnft "add rule ip filter lan2wan ip saddr 10.7.7.7 \\\ncounter accept"\nif true ; then\nnft "add rule inet filter lan2wan tcp dport 99 accept"\nfi\n' >> $F
ctl --json list lan2wan > lista.json
no del lan2wan 5; no del lan2wan 6
ctl --json del lan2wan 4 > del4.json; ctl del lan2wan 1 > /dev/null; ctl --json list lan2wan > dopo.json; cp $F file_dopo
A
( cd "$C" && timeout 60 unshare -rn bash prova.sh ) > "$C/out" 2>&1
check "add: regola scritta e numerata" json uno.json 'd["zone"]=="lan2wan" and d["n"]==1 and "dport 8000-8010" in d["text"]'
check "add: start la carica, IPv4, IPv6 e senza indirizzo" bash -c "grep -q '10.1.1.1.*dport 8000-8010.*regola di prova' '$C/attive' && grep -q 'fd00::/8.*dport 25.*drop' '$C/attive' && grep -q 'udp dport 53.*accept' '$C/attive' && ! grep -q WRONG '$C/start.out'"
check "add: il resto del file e i permessi restano" bash -c "grep -qx 640 '$C/modo' && grep -qx '#MIO COMMENTO' '$C/prima_no'"
check "add e del sbagliati: tutti rifiutati, file intatto" bash -c "[ \$(wc -l < '$C/no.rc') = 18 ] && ! grep -q '^0' '$C/no.rc' && grep -qx 0 '$C/intatto.rc'"
check "add: commento pericoloso non eseguito" test ! -e "$C/INIETTATO"
check "del: toglie la regola giusta, anche su due righe" json del4.json '"10.7.7.7" in d["text"]'
check "del: le altre restano, con i numeri nuovi" json dopo.json '[r["text"].split(" counter")[0] for r in d["zones"][0]["rules"] if r["type"]=="rule"]==["udp dport 53","ip6 saddr fd00::/8 tcp dport 25","tcp dport 99 accept"]'
check "del: il commento del vecchio Add Rule va via, quello dell'utente no" bash -c "! grep -q vecchia '$C/file_dopo' && grep -qx '#MIO COMMENTO' '$C/file_dopo'"
check "del: copia del file di prima" bash -c "ls '$C/var/lib/firewallo/backup/lan2wan'"

echo "== firewallo-ctl apply, confirm, rollback, save"
# systemd qui non c'è: systemd-run finto aspetta 3 secondi (o fallisce, se esiste il file "rotto") e systemctl stop lo ferma
prepare apply; C=$W/apply; mkdir "$C/bin"
cat > "$C/bin/systemd-run" <<A
#!/bin/bash
echo "\$*" >> "$C/systemd-run.args"; [ ! -e "$C/rotto" ] || exit 1
setsid bash -c 'sleep 3; exec "\$@" > "$C/timer.out" 2>&1' _ "\${@: -2}" > /dev/null 2>&1 &
echo \$! > "$C/timer.pid"
A
cat > "$C/bin/systemctl" <<A
#!/bin/bash
#Dal timer stesso non deve uccidere nulla: systemd ferma il timer, non il servizio già partito
[ "\$1" != stop ] || [ ! -e "$C/timer.pid" ] || pkill -P "\$(cat "$C/timer.pid")" sleep
exit 0
A
chmod +x "$C"/bin/*
cat > "$C/prova.sh" <<A
export PATH="$C/bin:\$PATH"
ctl() { usr/sbin/firewallo-ctl "\$@"; }
regole() { nft list ruleset | sed -E 's/packets [0-9]+ bytes [0-9]+//'; }
porta() { sed -i "s/^TCPPORT=.*/TCPPORT=\"\$1\"/" etc/firewallo/filter/lan2fw; }
con() { regole | grep -c "dport.*\$1"; }
prova() { local n=\$1; shift; "\$@" > \$n.out 2>&1; echo \$? > \$n.rc; }
bash usr/libexec/firewallo/firewallo.nft start > /dev/null 2>&1; regole > prima
porta "22 7001"; printf '\nnft "add rule inet filter lan2fw sbagliata"\n' >> etc/firewallo/filter/lan2fw
prova apply ctl --json apply; con 7001 > apply.con; ctl --json status > pend.json
prova salva_no ctl save; prova secondi ctl apply 5
porta "22 7002"; prova apply2 ctl --json apply 90
sleep 5; regole > tornate; cat etc/firewallo/filter/lan2fw > file_dopo; prova niente ctl confirm
porta "22 7003"; ctl apply > /dev/null; prova conferma ctl --json confirm; sleep 4; con 7003 > conferma.con
prova salva ctl --json save; grep -c 7003 var/lib/firewallo/rules.nft > salva.con
porta "22 7004"; ctl apply > /dev/null; prova subito ctl rollback; con 7004 > subito.con; con 7003 >> subito.con
touch rotto; prova rotto ctl apply; con 7004 > rotto.con; rm rotto
ctl apply > /dev/null; bash usr/libexec/firewallo/firewallo.nft start > /dev/null 2>&1; sleep 4; con 7004 > menu.con
nft flush ruleset; ctl apply > /dev/null; ctl rollback > /dev/null; nft list ruleset > vuoto
A
( cd "$C" && timeout 80 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
rc() { grep -qx "$2" "$C/$1"; }
check "apply: regole nuove caricate, quella sbagliata saltata e detta" json apply.out 'd["ok"] and 50<d["confirm_within"]<=60 and len(d["skipped"])==1 and "sbagliata" in d["skipped"][0] and open(sys.argv[1].replace("out","con")).read().strip()!="0"'
check "apply: status dice quanti secondi restano" json pend.json 'd["running"] and 0<d["pending"]<=60'
check "apply: il timer è preparato con i secondi chiesti" bash -c "grep -q -- '--on-active=60 ' '$C/systemd-run.args' && grep -q -- '--on-active=90 ' '$C/systemd-run.args'"
check "apply: secondi fuori misura, uscita 2" rc secondi.rc 2
check "save: rifiutato prima della conferma" bash -c "grep -qx 1 '$C/salva_no.rc' && grep -q confirm '$C/salva_no.out'"
check "senza conferma: tornano da sole le regole di prima, anche dopo due apply" cmp "$C/prima" "$C/tornate"
check "senza conferma: i file restano come li ha scritti l'utente" grep -q 7002 "$C/file_dopo"
check "confirm senza apply: errore" rc niente.rc 1
check "confirm: le regole nuove restano" bash -c "grep -qx 0 '$C/conferma.rc' && ! grep -qx 0 '$C/conferma.con'"
check "save: dopo la conferma salva" bash -c "grep -qx 0 '$C/salva.rc' && ! grep -qx 0 '$C/salva.con' && python3 -I -m json.tool '$C/salva.out'"
check "rollback: torna subito indietro" bash -c "grep -qx 0 '$C/subito.rc' && [ \$(sed -n 1p '$C/subito.con') = 0 ] && [ \$(sed -n 2p '$C/subito.con') != 0 ]"
check "timer che non parte: errore, regole nuove non caricate" bash -c "grep -qx 1 '$C/rotto.rc' && grep -qx 0 '$C/rotto.con'"
check "start dal menù dopo apply: resta quello" bash -c "! grep -qx 0 '$C/menu.con'"
check "apply a firewall fermo: rollback torna a fermo" test ! -s "$C/vuoto"

# ---------- Controllo di firewallo.conf ----------
echo "== Controllo di firewallo.conf"
cc() { # caso: crea la configurazione, lancia check_conf con interfacce finte
    local d=$W/cc_$1; mkdir -p "$d/net" "$d/conf"; [ -f "$d/conf/firewallo.conf" ] || cp "$REPO/etc/firewallo/firewallo.conf" "$d/conf/"
    for i in $2; do touch "$d/net/$i"; done
    bash -c 'DIRCONF=$1; . "$1/firewallo.conf"; shift; for a in "$@"; do eval "$a"; done
        eval "$(sed -n "/^color_text *()/,/^}/p;/^check_conf *()/,/^}/p" "'"$REPO"'/usr/share/firewallo/lib/firewallo.lib")"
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
VERS=$(dpkg-parsechangelog -l "$REPO/debian/changelog" -S Version)
build() { # sorgente nome
    mkdir -p "$W/deb_$2"; timeout 60 bash $(ls "$1/build.sh" 2>/dev/null || echo "$1/usr/share/doc/firewallo/build.sh batch") "$W/deb_$2" > "$W/deb_$2/log" 2>&1 </dev/null && mv "$W/deb_$2"/*.deb "$W/$2.deb"
}
tree() { mkdir -p "$W/src_$1"; cp -r "$REPO/etc" "$REPO/usr" "$REPO/debian" "$REPO/build.sh" "$REPO/CHANGELOG.md" "$W/src_$1/"; }
# vecchia: VERS ancora in firewallo.conf e valori predefiniti diversi; prev: cambia solo il programma
tree vecchia; tree prev
# reale: la 24.9.1.11 vera, con i percorsi di prima (/usr/local, /etc/init.d) e le regole salvate in /etc/nftables.conf
REALE=no; mkdir "$W/src_reale"
git -C "$REPO" archive e054d46 etc usr 2>/dev/null | tar -x -C "$W/src_reale" 2>/dev/null && [ -d "$W/src_reale/usr/local/firewallo" ] && REALE=yes
for t in vecchia prev; do sed -i '1s/(.*)/(0.1)/' "$W/src_$t/debian/changelog"; done
sed -i '1a VERS="0.1"' "$W/src_vecchia/etc/firewallo/firewallo.conf"
build "$REPO" nuova & build "$W/src_vecchia" vecchia & build "$W/src_prev" prev & { [ $REALE = no ] || build "$W/src_reale" reale; } & wait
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
        [ ! -f "$r.nftconf" ] || cp "$r.nftconf" "$r/etc/nftables.conf"
        if [ "$r" = "$W/root_reale" ]; then
            echo '# DEBIAN' > "$r/etc/suricata/suricata.yaml.dpkg-dist"
            printf 'drop tls any any -> any any (msg:"firewallo: Prova"; sid:1000001;)\nalert ip any any -> any any (msg:"MIA"; sid:1;)\n' >> "$r/etc/suricata/rules/block.rules"
        fi
        (cd "$c" && md5sum firewallo.conf filter/lan2wan nat/firewallo.nat) > "$r.md5"
        inst "$r" "$W/nuova.deb" "$@"; echo $? > "$r.rc"
    }
    KEEP_CONF="--force-confdef --force-confold"
    touch "$W/root_reale2.mod_yaml"
    printf '#!/usr/sbin/nft -f\nflush ruleset\ntable ip filter {\n\tchain lan2fw {\n\t}\n}\n' > "$W/root_reale.nftconf"
    # configurazione per iptables: l'aggiornamento si deve rifiutare senza toccare niente
    rifiuto() {
        local r=$W/root_ipt; mkdir -p "$r/var/lib/dpkg/updates" "$r/var/lib/dpkg/info"; touch "$r/var/lib/dpkg/status"
        inst "$r" "$W/prev.deb" || return
        sed -i 's|^NFT=.*|IPT="/sbin/iptables"|' "$r/etc/firewallo/firewallo.conf"
        (cd "$r" && find etc usr -type f -exec md5sum {} +) > "$r.md5"
        inst "$r" "$W/nuova.deb" $KEEP_CONF; echo $? > "$r.rc"
    }
    rifiuto & upgrade vecchia vecchia $KEEP_CONF & upgrade senza senza $KEEP_CONF & upgrade prev prev & { [ $REALE = no ] || upgrade reale reale $KEEP_CONF; } & { [ $REALE = no ] || upgrade reale2 reale $KEEP_CONF; } & wait
    kept() { [ "$(cat "$W/root_$1.rc")" = 0 ] && (cd "$W/root_$1/etc/firewallo" && md5sum -c "$W/root_$1.md5"); }
    check "da versione vecchia: configurazioni intatte" kept vecchia
    check "da pacchetto del vecchio Ansible: configurazioni intatte" kept senza
    check "cambia solo il programma: nessuna domanda" kept prev
    check "il programma è quello nuovo ($VERS)" grep -q "\"$VERS\"" "$W/root_vecchia/usr/share/firewallo/lib/version"
    check "configurazione per iptables: aggiornamento rifiutato, niente cambiato" bash -c "[ \$(cat '$W/root_ipt.rc') != 0 ] && grep -q 'nothing was changed' '$W/root_ipt.log' && cd '$W/root_ipt' && md5sum --quiet -c '$W/root_ipt.md5'"
    if [ $REALE = yes ]; then
        O=$W/root_reale
        check "dalla 24.9.1.11 vera: configurazioni intatte" kept reale
        check "dalla 24.9.1.11 vera: niente resta nei percorsi vecchi" bash -c "[ ! -e '$O/usr/local/firewallo' ] && [ ! -e '$O/etc/init.d/firewallo.nft' ] && [ ! -e '$O/etc/firewallo/lang' ] && [ ! -e '$O/etc/firewallo/status.log' ]"
        check "dalla 24.9.1.11 vera: regole di avvio spostate, /etc/nftables.conf intatto" bash -c "cmp '$O.nftconf' '$O/var/lib/firewallo/rules.nft' && cmp '$O.nftconf' '$O/etc/nftables.conf'"
    else
        echo "  (24.9.1.11 non presente nella storia di git: salto l'aggiornamento dalla versione vera)"
    fi
    check "suricata raccomandato, non obbligatorio" bash -c "dpkg-deb -f '$W/nuova.deb' Recommends | grep -qw suricata && ! dpkg-deb -f '$W/nuova.deb' Depends | grep -qw suricata"
    check "installazione nuova: block.rules creato, /etc/suricata non toccato" bash -c "[ -s '$W/root_senza/etc/firewallo/suricata/block.rules' ] && [ ! -e '$W/root_senza/etc/suricata' ]"
    if [ $REALE = yes ]; then
        check "dalla 24.9.1.11 vera: blocchi copiati tutti, anche quelli scritti a mano" bash -c "grep -q 'firewallo: Prova' '$O/etc/firewallo/suricata/block.rules' && grep -q MIA '$O/etc/firewallo/suricata/block.rules' && grep -q MIA '$O/etc/suricata/rules/block.rules'"
        check "dalla 24.9.1.11 vera: suricata.yaml di Debian rimesso" grep -qx '# DEBIAN' "$O/etc/suricata/suricata.yaml"
        check "suricata.yaml modificato dall'utente: conservato" bash -c "grep -q MIO_YAML '$W/root_reale2/etc/suricata/suricata.yaml' && [ \$(cat '$W/root_reale2.rc') = 0 ]"
    fi
    # Rimozione: configurazione e regole salvate restano; purge: non resta niente
    P=$W/root_prev; echo regole > "$P/var/lib/firewallo/rules.nft"
    unshare -r dpkg --root="$P" --log=/dev/null --force-depends --force-script-chrootless -r firewallo >> "$P.log" 2>&1; echo $? > "$W/rm.rc"
    check "rimozione: configurazione e regole salvate restano" bash -c "[ \$(cat '$W/rm.rc') = 0 ] && [ -s '$P/etc/firewallo/firewallo.conf' ] && [ -s '$P/var/lib/firewallo/rules.nft' ] && [ ! -e '$P/usr/sbin/firewallo' ]"
    unshare -r dpkg --root="$P" --log=/dev/null --force-depends --force-script-chrootless -P firewallo >> "$P.log" 2>&1; echo $? > "$W/purge.rc"
    check "purge: non resta niente" bash -c "[ \$(cat '$W/purge.rc') = 0 ] && [ ! -e '$P/etc/firewallo' ] && [ ! -e '$P/var/lib/firewallo' ] && [ ! -e '$P/var/log/firewallo' ]"
    if command -v lintian >/dev/null; then check "lintian: nessun errore" bash -c "! lintian '$W/nuova.deb' 2>&1 | grep '^E:'"; fi
    [ $FAILED = 0 ] || tail -n 15 "$W"/root_*.log
fi

echo
if [ $FAILED = 0 ]; then echo "RISULTATO: OK"; else echo "RISULTATO: ERRORE"; exit 1; fi
