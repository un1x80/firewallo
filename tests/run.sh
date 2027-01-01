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
    if head -n 1 "$f" 2>/dev/null | grep -q python; then
        python3 -I -c 'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$f" 2>"$W/syntax" || { ko "${f#"$REPO"/}"; cat "$W/syntax"; }
        continue
    fi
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
# regola DPI come la scriveva il menù (vecchia)
printf '\nnft "insert rule ip filter FORWARD ip saddr 10.0.0.0/8 ip daddr 10.1.1.1/32 tcp sport 1-65535 tcp dport 80 counter jump dpi comment \\"DPI_WEB\\""\n' >> "$W/vars/etc/firewallo/filter/dpi"
# regola DPI come la scrive dpi_rule, con blocco QUIC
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
# zone: pacchetti veri, anche falsificati, da WAN, LAN e DMZ. ascolta.py scrive "chi porta mittente" di quello che arriva
prepare zone; set_conf zone LANIF eth0; set_conf zone WANIF eth1; set_conf zone DMZIF eth2; set_conf zone DNS2 10.0.1.2
sed -i 's/^TCPPORT=.*/TCPPORT="22 80"/' "$W/zone/etc/firewallo/filter/wan2fw"
sed -i 's/^UDPPORT=.*/UDPPORT="700"/' "$W/zone/etc/firewallo/filter/"{wan2fw,dmz2fw,lan2fw}
printf '\nnft "add rule inet filter dmz2lan ip daddr 10.0.1.3 icmp type echo-request counter accept"\n' >> "$W/zone/etc/firewallo/filter/dmz2lan"
cat > "$W/zone/after.sh" <<'A'
command -v ip >/dev/null && command -v python3 >/dev/null || exit 0
for z in 1 2 3; do unshare -n sleep 60 & N[z]=$!; done; sleep 0.5
in_() { local z=$1; shift; nsenter --net=/proc/${N[z]}/ns/net "$@"; }
sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0 net.ipv6.conf.all.forwarding=1 net.ipv6.conf.default.accept_dad=0
ip link set lo up
for z in 1 2 3; do
    i=eth$((z-1)); ip link add $i type veth peer name c0 netns ${N[z]}
    ip addr add 10.0.$z.1/24 dev $i; ip addr add fd00:$z::1/64 dev $i nodad; ip link set $i up
    in_ $z ip link set lo up; in_ $z ip addr add 10.0.$z.2/24 dev c0; in_ $z ip addr add fd00:$z::2/64 dev c0 nodad
    in_ $z ip link set c0 up; in_ $z ip route add default via 10.0.$z.1; in_ $z ip -6 route add default via fd00:$z::1
done
ip route add default via 10.0.2.2
# in WAN: 8.8.8.8 e gli indirizzi falsi di una macchina della LAN e di una della DMZ
for a in 8.8.8.8/32 10.0.1.9/32 10.0.3.9/32; do in_ 2 ip addr add $a dev lo; done; in_ 2 ip addr add fd00:1::9/128 dev lo nodad
in_ 3 ip addr add 10.0.1.9/32 dev lo; in_ 1 ip addr add 10.0.1.3/24 dev c0
if command -v ping >/dev/null; then
    p() { in_ $1 ping -c1 -W1 -q $3 >/dev/null 2>&1 && echo "$2 si" || echo "$2 no"; }
    { p 3 dmz_lan 10.0.1.2 & p 3 dmz_lan6 fd00:1::2 & p 2 wan_lan 10.0.1.2 & p 2 wan_dmz 10.0.3.2 & p 2 wan_dmz6 fd00:3::2 & p 3 dmz_lan_aperto 10.0.1.3 &
      p 3 dmz_wan 10.0.2.2 & p 3 dmz_fw 10.0.3.1 & p 2 wan_fw 10.0.2.1 & p 1 lan_wan 10.0.2.2 & p 1 lan_dmz 10.0.3.2 & p 1 lan_dmz6 fd00:3::2 & p 1 lan_fw6 fd00:1::1 &
      in_ 1 true; ping -c1 -W1 -q 10.0.3.2 >/dev/null 2>&1 && echo fw_dmz si || echo fw_dmz no; sleep 2; } > ping
fi
cat > ascolta.py <<'P'
import select,socket,sys,time
S=[]
for p in (53,700):
    s=socket.socket(socket.AF_INET6,socket.SOCK_DGRAM); s.bind(("::",p)); S.append(s)
end=time.time()+6
while time.time()<end:
    for s in select.select(S,[],[],.2)[0]: print(sys.argv[1],s.getsockname()[1],s.recvfrom(99)[0].decode(),flush=True)
P
cat > manda.py <<'P'
import socket,sys
nome,src,dst,porta=sys.argv[1:]
s=socket.socket(socket.AF_INET6 if ":" in dst else socket.AF_INET,socket.SOCK_DGRAM); s.bind((src,0)); s.sendto(nome.encode(),(dst,int(porta)))
P
cat > ack.py <<'P'
import socket,struct # SYN/ACK mai chiesto: per conntrack non è di nessuna connessione
def ck(b): t=sum(struct.unpack(">%dH"%(len(b)//2),b)); t=(t>>16)+(t&65535); return ~(t+(t>>16))&65535
a,b=map(socket.inet_aton,("10.0.2.2","10.0.2.1"))
h=lambda c: struct.pack(">HHIIBBHHH",4444,80,1,1,80,18,1000,c,0)
s=socket.socket(socket.AF_INET,socket.SOCK_RAW,socket.IPPROTO_TCP)
s.sendto(h(ck(a+b+struct.pack(">BBH",0,6,20)+h(0))),("10.0.2.1",0))
P
python3 ascolta.py fw > a0 & A0=$!; in_ 1 python3 ascolta.py lan > a1 & A1=$!; in_ 2 python3 ascolta.py wan > a2 & A2=$!; sleep 1.5
m() { local z=$1; shift; in_ $z python3 manda.py "$@"; }
m 2 wan_dns_falso 8.8.8.8 10.0.2.1 53; m 2 wan_vera 10.0.2.2 10.0.2.1 700; m 2 wan_finta_lan 10.0.1.9 10.0.2.1 700
m 2 wan_finta_dmz 10.0.3.9 10.0.2.1 700; m 2 wan_vera6 fd00:2::2 fd00:2::1 700; m 2 wan_finta_lan6 fd00:1::9 fd00:2::1 700
m 2 wan_dns_lan 10.0.2.2 10.0.1.2 53
m 3 dmz_vera 10.0.3.2 10.0.3.1 700; m 3 dmz_finta_lan 10.0.1.9 10.0.3.1 700
m 3 dmz_dns_wan 10.0.3.2 8.8.8.8 53; m 3 dmz_dns_lan 10.0.3.2 10.0.1.2 53
m 1 lan_vera 10.0.1.2 10.0.1.1 700; m 1 lan_dns_wan 10.0.1.2 8.8.8.8 53
in_ 2 python3 ack.py
wait $A0 $A1 $A2; cat a0 a1 a2 > arrivati
nft list chain inet filter INPUT > input_dopo; kill ${N[*]} 2>/dev/null
A
load zone nft &
# vuote: le stesse regole con e senza togli_catene_vuote; dalle prime si tolgono a mano le catene vuote
prepare vuote
printf '\nnft add rule inet filter lan2lan sbagliata\n' >> "$W/vuote/etc/firewallo/filter/lan2lan"
printf '\nnft add rule inet filter lan2wan tcp dport 7777 jump wan2dmz\n' >> "$W/vuote/etc/firewallo/filter/lan2wan"
cat > "$W/vuote/after.sh" <<'A'
cp rules senza
sed 's/^togli_catene_vuote$/:/' usr/libexec/firewallo/firewallo.nft > tutte.nft; bash tutte.nft start > /dev/null 2>&1; nft list ruleset > tutte
python3 -I - <<'P'
import re
s=open("tutte").read()
v=[c for c in re.findall(r"\tchain (\w+) \{\n\t\}\n",s) if c!="wan2dmz"]
assert len(v)>5
for c in v:
    s=re.sub(r"\n?\tchain %s \{\n\t\}\n"%c,"",s); s=re.sub(r"\t\t[^\n]*jump %s\n"%c,"",s)
f=lambda t: "\n".join(r for r in t.splitlines() if r)
open("atteso","w").write(f(s)); r=open("senza").read(); open("senza","w").write(f(r))
nomi=set(re.findall(r"chain (\w+) \{",r))
open("orfane","w").write(" ".join(set(re.findall(r"jump (\w+)",r))-nomi))
P
A
load vuote nft &
# sbin: NFT=/sbin/nft è lo stesso programma, tutto deve arrivare a nft in una volta sola (una generation)
prepare sbin; sed -i 's|^NFT=.*|NFT=/sbin/nft|' "$W/sbin/etc/firewallo/firewallo.conf"
printf '\n/sbin/nft "add rule inet filter lan2fw tcp dport 7070 counter accept"\n' >> "$W/sbin/etc/firewallo/filter/lan2fw"
cat > "$W/sbin/after.sh" <<'A'
nft monitor > monitor & M=$!; sleep 0.5
bash usr/libexec/firewallo/firewallo.nft start > /dev/null 2>&1; sleep 0.5; kill $M
usr/sbin/firewallo-ctl list lan2fw > elenco
A
load sbin nft &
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
check "NFT=/sbin/nft: stesse regole, caricate in un colpo solo" bash -c "diff <(grep -v 'dport 7070' '$W/sbin/rules') '$W/default/rules' && grep -q 'dport 7070' '$W/sbin/rules' && [ \$(grep -c 'new generation' '$W/sbin/monitor') = 1 ]"
check "regola scritta con /sbin/nft: riconosciuta da list" grep -qE '^ +1  tcp dport 7070' "$W/sbin/elenco"
echo "== Catene vuote"
VUOTE=$W/vuote
check "catene senza regole: né create né saltate" bash -c "! grep -qE 'lan2lan|wan2lan|dmz2lan|wan2wan' '$W/default/rules' && [ ! -s '$VUOTE/orfane' ]"
check "catene con regole: create e raggiunte" bash -c "grep -q 'chain lan2wan' '$W/default/rules' && grep -q 'jump lan2wan' '$W/default/rules' && grep -q 'chain dpi ' '$W/default/rules'"
check "catena vuota nominata in una regola scritta a mano: resta" bash -c "grep -q 'chain wan2dmz' '$VUOTE/rules' && grep -q 'tcp dport 7777 .*jump wan2dmz' '$VUOTE/rules'"
check "catena con solo una regola sbagliata: vuota, tolta" bash -c "grep -q 'WRONG RULE SKIPPED' '$VUOTE/out' && ! grep -q lan2lan '$VUOTE/rules'"
check "tolte solo le catene vuote e i loro salti" cmp "$VUOTE/atteso" "$VUOTE/senza"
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
check "le regole di zona valgono anche per IPv6" bash -c "grep -q 'hook input .*policy drop' '$R6' && grep -q 'tcp dport 22 .*lan2fw' '$R6' && grep -q 'jump lan2wan' '$R6'"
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
echo "== Zone, DNS e indirizzi falsi"
Z=$W/zone
if [ -f "$Z/input_dopo" ]; then
    arrivano() { check "$1" bash -c "[ \$(grep -cE ' $2\$' '$Z/arrivati') = $3 ]"; }
    arrivano "traffico permesso da WAN (IPv4 e IPv6), LAN e DMZ: passa" "700 (wan_vera|wan_vera6|lan_vera|dmz_vera)" 4
    arrivano "WAN con l'indirizzo di un DNS: bloccata" wan_dns_falso 0
    arrivano "WAN verso un DNS in LAN: bloccata" wan_dns_lan 0
    arrivano "WAN che finge un indirizzo di LAN o DMZ (IPv4 e IPv6): bloccata" "wan_finta_.*" 0
    arrivano "DMZ che finge un indirizzo della LAN: bloccata" dmz_finta_lan 0
    arrivano "DNS configurato: LAN e DMZ lo raggiungono in WAN" "53 (lan|dmz)_dns_wan" 2
    arrivano "DMZ verso un DNS in LAN: solo se si apre dmz2lan" dmz_dns_lan 0
    check "pacchetto di nessuna connessione: scartato" grep -qE 'ct state invalid counter packets [1-9].* drop' "$Z/input_dopo"
else
    echo "  (mancano ip o python3: salto le prove con pacchetti veri)"
fi
if [ -f "$Z/ping" ]; then
    check "ping da DMZ a LAN e da WAN a LAN e DMZ (IPv4 e IPv6): chiusi" bash -c "[ \$(grep -cxE '(dmz_lan|dmz_lan6|wan_lan|wan_dmz|wan_dmz6) no' '$Z/ping') = 5 ]"
    check "ping da DMZ a LAN con una regola in dmz2lan: passa" grep -qx 'dmz_lan_aperto si' "$Z/ping"
    check "tutti gli altri ping passano" bash -c "[ \$(grep -cE '(dmz_wan|dmz_fw|wan_fw|lan_wan|lan_dmz|lan_dmz6|lan_fw6|fw_dmz) si' '$Z/ping') = 8 ]"
fi
# voce status con il LOGF di una configurazione vecchia: apre il log dell'ultimo avvio, non /etc/firewallo/status.log
prepare logf; echo "LOGF=\"$W/logf/etc/firewallo/status.log\"" >> "$W/logf/etc/firewallo/firewallo.conf"
sed -i '$d' "$W/logf/usr/sbin/firewallo"; printf 'less() { echo "APRE $1"; }\nstatus\n' >> "$W/logf/usr/sbin/firewallo"
( cd "$W/logf" && timeout 20 bash usr/sbin/firewallo < /dev/null > out 2>&1 )
check "status dal menù con LOGF di prima della 27.1: apre il file giusto" grep -qx "APRE $W/logf/var/log/firewallo/status.log" "$W/logf/out"
# log_live con un journalctl finto: 30 righe vecchie di lan2fw, poi due nuove di cui una di un'altra catena
mkdir -p "$W/live"; cat > "$W/live/journalctl" <<'J'
#!/bin/bash
case " $* " in
    *" --show-cursor "*) echo ultima; echo "-- cursor: s=1" ;;
    *" -r --cursor=s=1 "*) for i in {30..1}; do echo "lan2fw $i"; echo "wan2fw $i"; done ;;
    *" -f --no-tail --after-cursor=s=1 "*) echo "wan2fw 31"; echo "lan2fw 31"; exec sleep 20 ;;
esac
J
chmod +x "$W/live/journalctl"
bash -c '. "$1" >/dev/null 2>&1; PATH=$2:$PATH; log_live lan2fw > $2/out & P=$!; sleep 1.5; cat /proc/$P/comm > $2/comm; kill $P; wait $P 2>/dev/null' x "$REPO/usr/share/firewallo/lib/firewallo.lib" "$W/live"
check "log live: ultime 20 righe in ordine, poi quelle nuove" bash -c "cmp '$W/live/out' <(for i in {11..31}; do echo \"lan2fw \$i\"; done)"
check "log live: fermandolo non resta acceso niente" grep -qx sleep "$W/live/comm"
check "configurazione predefinita: nessuna regola saltata" hasnt 'WRONG RULE SKIPPED' "$W/default/out"
check "SSH dalla DMZ al firewall: chiuso di fabbrica" bash -c "! grep -q dmz2fw '$W/default/rules'"
check "log dei blocchi e dei ping sempre con un limite" bash -c "grep -q 'limit rate 10/second.*INPUT_DROP' '$W/default/rules' && ! grep -E '_DROP|DROP PortScan|icmp_good :' '$W/default/rules' | grep -v 'limit rate'"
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

# ---------- Mai senza regole ----------
echo "== Mai senza regole: avvio e disco pieno"
prepare chiuso; C=$W/chiuso; set_conf chiuso LANIF 'lan0'
cat > "$C/prova.sh" <<'A'
systemctl() { :; }; export -f systemctl
mkdir -p var/lib/firewallo run var/log/firewallo; R=var/lib/firewallo/rules.nft; G=etc/firewallo/firewallo.conf
. usr/share/firewallo/lib/firewallo.lib
b() { nft flush ruleset; bash usr/libexec/firewallo/firewallo-boot > b_$1.out 2>&1; echo $? > b_$1.rc; nft list ruleset > b_$1; }
bash usr/libexec/firewallo/firewallo.nft start > /dev/null 2>&1; save_rules > salva 2>&1; cp $R buono; cp $G conf
: > $R; b vuoto; echo "flush ruleset" > $R; b flush; rm $R; b sparito
head -c 900 buono > $R; : > $G; b niente; grep '^LANIF' conf > $G; b lan; echo 'LANIF=("lan0;drop" "x y")' > $G; b strana
fw_emergency; echo $? > emergenza.rc; save_rules > emergenza 2>&1; echo $? >> emergenza.rc; save_status > emergenza_stato 2>&1
cp conf $G; . $G; bash usr/libexec/firewallo/firewallo.nft start > /dev/null 2>&1; fw_emergency; echo $? >> emergenza.rc
mount -t tmpfs -o size=48k tmpfs var/lib/firewallo; cp buono $R; head -c 100000 /dev/zero > var/lib/firewallo/pieno 2>/dev/null
save_rules > pieno 2>&1; echo $? > pieno.rc; cmp buono $R > /dev/null; echo $? >> pieno.rc; ls var/lib/firewallo > pieno_file; umount var/lib/firewallo
mount -t tmpfs -o size=4k tmpfs run/firewallo; usr/sbin/firewallo-ctl apply 30 > apply_pieno 2>&1; echo $? >> pieno.rc; nft list chain inet filter INPUT | grep -c 'policy drop' >> pieno.rc; umount run/firewallo
# nftables.service acceso: lo stato lo dice, save lo spegne senza il suo ExecStop
cat > sc <<'B'
echo "$*" >> chiamate
case "$*" in "show -p ActiveState"*) [ -e spento ] || printf 'ActiveState=active\nUnitFileState=enabled\n' ;; "stop nftables"*) touch spento ;; *is-active*) ! [ -e spento ] ;; esac
B
systemctl() { bash sc "$@"; }
mkdir() { case "$*" in *nftables.service.d*) command mkdir -p dropin ;; *) command mkdir "$@" ;; esac; }
save_status > nft_prima 2>&1; echo $? > nft.rc; sed -i 's#^local d=/run/systemd.*#local d=dropin#' usr/share/firewallo/lib/firewallo.lib; . usr/share/firewallo/lib/firewallo.lib
save_rules > nft_salva 2>&1; save_status > nft_dopo 2>&1; ls dropin > nft_resta 2>&1
A
( cd "$C" && unshare -rnm bash prova.sh ) > "$C/out" 2>&1
chiuso() { grep -q 'hook input .*policy drop' "$C/b_$1" && grep -q 'hook forward .*policy drop' "$C/b_$1"; }
parte() { chiuso "$1" && [ "$(cat "$C/b_$1.rc")" = 0 ] && grep -q 'jump lan2fw' "$C/b_$1"; }
check "file delle regole vuoto: parte dalla configurazione" parte vuoto
check "file con il solo flush: parte dalla configurazione" parte flush
check "file sparito: parte dalla configurazione" parte sparito
check "neanche la configurazione: tutto chiuso, SSH solo da indirizzi privati" bash -c "grep -q 'hook input .*policy drop' '$C/b_niente' && grep -q 'ip saddr { 10.0.0.0/8.*tcp dport 22' '$C/b_niente' && grep -qx 1 '$C/b_niente.rc'"
check "si legge solo la LAN: SSH da lì" bash -c "grep -q 'hook input .*policy drop' '$C/b_lan' && grep -q 'iifname \"lan0\" tcp dport 22' '$C/b_lan' && ! grep -q 'saddr' '$C/b_lan'"
check "interfacce scritte male: non finiscono nelle regole" bash -c "grep -q 'hook input .*policy drop' '$C/b_strana' && ! grep -q 'lan0' '$C/b_strana'"
check "regole di emergenza: dette nello stato, mai salvate, start le toglie" bash -c "[ \"\$(tr -d '\n' < '$C/emergenza.rc')\" = 011 ] && grep -qE 'emergenza|mergency' '$C/emergenza_stato'"
check "disco pieno: save dà errore e restano le regole di prima" bash -c "[ \"\$(sed -n 1,2p '$C/pieno.rc' | tr -d '\n')\" = 10 ] && [ \"\$(paste -sd' ' '$C/pieno_file')\" = 'pieno rules.nft' ] || { cat '$C/pieno' '$C/pieno.rc' '$C/pieno_file'; false; }"
check "disco pieno: apply non parte, regole intatte" bash -c "[ \"\$(sed -n 3,4p '$C/pieno.rc' | tr -d '\n')\" = 11 ] || { cat '$C/apply_pieno' '$C/pieno.rc'; false; }"
check "nftables.service acceso: detto nello stato, spento da save senza svuotare" bash -c "grep -qx 0 '$C/nft.rc' && grep -q nftables.service '$C/nft_prima' && ! grep -q 'nftables.service' '$C/nft_dopo' && grep -qx 'disable nftables.service' '$C/chiamate' && grep -qx 'stop nftables.service' '$C/chiamate' && [ \$(grep -c daemon-reload '$C/chiamate') = 2 ] || { cat '$C/chiamate' '$C/nft_prima' '$C/nft_dopo'; false; }"
check "servizio di Suricata: non root, un solo permesso" bash -c "U='$REPO/usr/lib/systemd/system/firewallo-suricata.service'; grep -qx 'User=firewallo-suricata' \$U && grep -qx 'CapabilityBoundingSet=CAP_NET_ADMIN' \$U && grep -q '^u firewallo-suricata ' '$REPO/debian/firewallo.sysusers'"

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

echo "== firewallo-ctl: conf, port, nat, dpi, file, backup"
prepare tutto; C=$W/tutto; mkdir -p "$C/var/log/firewallo/suricata" "$C/bin" "$C/sys/network" "$C/sys/sysctl.d"
printf '#!/bin/bash\n[ "$1" != is-active ]\n' > "$C/bin/systemctl"
cat > "$C/bin/journalctl" <<'A'
#!/bin/bash
echo "2026-12-24T10:00:00 fw kernel: ACCEPTED tcp 80 lan2wan : IN=ens18 OUT=ens19 SRC=10.0.0.5 DST=1.2.3.4 PROTO=TCP SPT=5000 DPT=80"
echo "2026-12-24T10:00:01 fw kernel: usb 1-1: new device"
echo "2026-12-24T10:00:02 fw kernel: INPUT_DROP : IN=ens19 OUT= SRC=5.6.7.8 DST=1.1.1.1 PROTO=TCP SPT=1 DPT=22"
A
chmod +x "$C"/bin/*; printf 'auto lo\niface lo inet loopback\n' > "$C/sys/network/interfaces"
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH" FIREWALLO_ETC="$PWD/sys"
E=etc/firewallo
ctl() { usr/sbin/firewallo-ctl "$@"; }
no() { ctl "$@" > no.out 2>&1; echo "$? $*" >> no.rc; }
si() { ctl "$@" > si.out 2>&1 || { echo "$*: $(cat si.out)" >> si.ko; }; }
md() { md5sum < "$1" | cut -d ' ' -f 1; }
somma() { find $E sys -type f -exec md5sum {} + | sort; }
si port add lan2fw tcp 8443; si port add lan2fw udp 5000:5010; si port del lan2fw tcp 22
si conf set WANIF "ens19  ppp0"; si conf set DNS4 ""; si conf set LANRANGE "10.1.0.0/16"; ctl --json conf > conf.json
si add lan2wan rule 'meta l4proto icmp counter accept comment "ping"'
si nat dnat ens19 tcp 443 10.40.40.10 toport 8443 from 1.2.3.0/24 comment "sito web" log
si nat masquerade ens19 10.40.40.0/24; si nat snat 5.5.5.5 ens19 10.50.0.0/16 tcp 25 comment posta
# come li scrivono i wizard del menù
echo '$NFT "add rule ip nat POSTROUTING ip saddr "10.9.0.0/24" oifname "ens19" log prefix \" POSTROUTING vecchia : \" counter masquerade"' >> $E/nat/firewallo.nat
ctl --json nat > nat.json; si nat del 2; ctl --json nat > nat2.json
si dpi add UFFICIO 10.0.0.0/8 0.0.0.0/0; si dpi add DNS_SOLO 10.0.0.0/8 0.0.0.0/0 udp port 53 noquic; si dpi del UFFICIO
if command -v suricata > /dev/null; then si dpi block YouTube; si dpi block DNS; si dpi unblock DNS; fi
ctl --json dpi > dpi.json
ctl --json read route > read.json; si write route $(md $E/route/firewallo.route) $(printf '# nuova\nexport ROTTA=1\n' | base64 -w0)
si write sysctl new $(printf 'net.ipv4.ip_forward=1\n' | base64 -w0); si write interfaces $(md sys/network/interfaces) $(printf 'auto lo\niface lo inet loopback\n# mio\n' | base64 -w0)
ctl --json logs 1h > logs.json; ctl --json logs 1d INPUT_DROP > logs2.json
Z=$E/filter/dmz2dmz; printf '# mio\n$NFT "add rule inet filter dmz2dmz tcp dport 1 counter accept"\n#COMMENT: due\n$NFT "insert rule inet filter dmz2dmz \\\n  tcp dport 2 counter accept"\n# fine\n$NFT "add rule inet filter dmz2dmz tcp dport 3 counter accept"\nfor i in 1; do :; done\n' > $Z
si edit dmz2dmz 1 udp 11 from 10.0.0.1 comment primo; si edit dmz2dmz 2 rule 'tcp dport 22 counter drop comment "due"'; si edit dmz2dmz 3 tcp 33 log drop; cat $Z > edit.txt
Z=$E/filter/dmz2fw; printf '# mio\n$NFT "add rule inet filter dmz2fw tcp dport 1 counter accept"\n#COMMENT: due\n$NFT "add rule inet filter dmz2fw \\\n  tcp dport 2 counter accept"\n# sopra la tre\n$NFT "add rule inet filter dmz2fw tcp dport 3 counter accept"\nif true ; then\n$NFT "add rule inet filter dmz2fw tcp dport 4 counter accept"\nfi\n$NFT "insert rule inet filter dmz2fw tcp dport 5 counter accept"\n$NFT "add rule inet filter dmz2fw tcp dport 6 counter accept"\n$NFT "add rule inet filter dmz2fw tcp dport 7 counter accept"' > $Z
si move dmz2fw 2 1; cat $Z > move1.txt; si move dmz2fw 1 3; cat $Z > move2.txt; si move dmz2fw 9 8; cat $Z > move3.txt
si nat masquerade ens19 10.11.0.0/24 comment ultima; si nat move 4 2; ctl --json nat > nat4.json; si nat move 2 4; si nat del 4
si nat edit 3 masquerade ens19 10.8.0.0/24 comment vecchia; ctl --json nat > nat3.json
si --json export; cp si.out export.json; si export copia.tar.gz
somma > prima_no
no conf set WANIF 'ens19;reboot'; no conf set LANRANGE 10.0.0.1; no conf set NFT /bin/sh; no conf set DNS1 dns.example; no conf set IPV6 forse
no port add lan2fw tcp any; no port add lan2fw tcp 8443; no port del lan2fw tcp 9; no port add lan2fw icmp 1
no add lan2wan rule 'accept"; touch PRESO; "'; no add lan2wan rule '$(touch PRESO) accept'; no add lan2wan rule '`touch PRESO`'; no add lan2wan rule 'accept; flush ruleset'
no add lan2wan rule 'boh'; no add lan2wan rule $'accept\nflush ruleset'
no nat dnat 'ens19"' tcp 80 10.0.0.1; no nat dnat ens19 tcp 80 10.0.0.0/24; no nat dnat ens19 icmp 80 10.0.0.1; no nat masquerade ens19 fd00::/8; no nat del 99; no edit dmz2dmz 9 tcp 1; no move dmz2fw 1 1; no move dmz2fw 1 99; no move dmz2fw 3 5; no move dmz2fw 8 7; no move dmz2fw 1 x; no move dmz2fw 1; no nat move 1 2; no nat move 1 0; no edit dmz2dmz 4 tcp 1; no edit dmz2dmz 1 rule 'boh'; no edit dmz2dmz x tcp 1; no edit dmz2dmz 1; no nat edit 9 masquerade ens19 10.0.0.0/8; no nat edit 1 masquerade ens19 10.0.0.0/8; no nat edit 1 del; no nat pippo
no dpi add 'x y' 10.0.0.0/8 0.0.0.0/0; no dpi add DNS_SOLO 10.0.0.0/8 0.0.0.0/0; no dpi del BOH; no dpi block BOH
no read ../passwd; no read /etc/passwd; no write route sbagliato aGE=; no write route $(md $E/route/firewallo.route) $(echo 'if then' | base64 -w0)
no write conf $(md $E/firewallo.conf) $(echo 'LANIF="x"' | base64 -w0); no logs 5m; no import base64:aGVsbG8=
mkdir -p male/etc/firewallo; cp $E/firewallo.conf male/etc/firewallo; ln -s /etc/passwd male/etc/firewallo/link; tar -C male -czf male.tar.gz etc; no import male.tar.gz
rm male/etc/firewallo/link; tar -C male -czf male2.tar.gz --transform 's|etc/firewallo/firewallo.conf|etc/firewallo/../../x|' -P etc; no import male2.tar.gz
export FIREWALLO_CTL_EDIT=no; no write route $(md $E/route/firewallo.route) aGE=; no import copia.tar.gz; echo mio > mio; ctl export mio > mio.out 2>&1; echo $? > mio.rc; ctl --json export > mio.json; echo $? >> mio.rc; unset FIREWALLO_CTL_EDIT
printf 'WANIF=(ens19 \\\nppp0)\n' > conf_array; cp $E/firewallo.conf conf.buona; sed -i '/^WANIF=/d' $E/firewallo.conf; cat conf_array >> $E/firewallo.conf; md $E/firewallo.conf > array1; no conf set WANIF ens19; md $E/firewallo.conf > array2; cp conf.buona $E/firewallo.conf
somma > dopo_no
bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; nft list ruleset > attive; ctl --json ruleset > ruleset.json; ctl --json last-start > last.json
somma > prima_import; echo '# rovinato' >> $E/filter/lan2wan
si --json import "base64:$(python3 -I -c 'import json; print(json.load(open("export.json"))["data"])')"; somma > dopo_import
si stop; ctl --json status > fermo.json; nft list table ip nat > nat_stop 2>&1; ctl apply > /dev/null 2>&1; si reset; ctl --json status > fermo2.json
A
( cd "$C" && timeout 100 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
check "tutti i comandi giusti riescono" test ! -e "$C/si.ko"
[ ! -e "$C/si.ko" ] || cat "$C/si.ko"
check "conf: valori scritti, commenti della riga conservati" bash -c "grep -q '^WANIF=\"ens19 ppp0\" .*# WAN' '$C/etc/firewallo/firewallo.conf' && python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (d[\"conf\"][\"DNS4\"]==\"\" and d[\"interfaces\"][0][\"name\"]==\"lo\"))' '$C/conf.json'"
check "port: aperte e chiuse nelle regole attive" bash -c "grep -q 'dport 8443' '$C/attive' && grep -q 'udp dport 5000-5010' '$C/attive' && ! sed -n '/chain lan2fw/,/}/p' '$C/attive' | grep -q 'dport 22 '"
check "add rule: regola qualsiasi caricata" bash -c "sed -n '/chain lan2wan/,/}/p' '$C/attive' | grep -q 'l4proto icmp.*ping'"
check "nat: elenco, comprese le regole dei wizard" json nat.json '[r["chain"] for r in d["rules"]]==["PREROUTING","POSTROUTING","POSTROUTING","POSTROUTING"] and d["rules"][3]["text"].startswith("ip saddr 10.9.0.0/24 oifname ens19")'
check "nat: dnat e snat caricati, quella tolta no" bash -c "grep -q 'iifname \"ens19\" ip saddr 1.2.3.0/24 tcp dport 443 .*dnat to 10.40.40.10:8443' '$C/attive' && grep -q 'tcp dport 25.*snat to 5.5.5.5' '$C/attive' && ! grep -q '10.40.40.0/24' '$C/attive' && ! grep -q WRONG '$C/start.out'"
printf '# mio\n$NFT "add rule inet filter dmz2dmz ip saddr 10.0.0.1 udp dport 11 counter accept comment \\"primo\\""\n#COMMENT: due\n$NFT "insert rule inet filter dmz2dmz tcp dport 22 counter drop comment \\"due\\""\n# fine\n$NFT "add rule inet filter dmz2dmz tcp dport 33 log prefix \\"dmz2dmz : \\" counter drop"\nfor i in 1; do :; done\n' > "$C/edit.atteso"
check "edit: regole cambiate senza spostarle, il resto del file intatto" cmp "$C/edit.atteso" "$C/edit.txt"
check "move: in su, con il suo commento" bash -c "[ \"\$(grep -oE 'dport [0-9]|#.*' '$C/move1.txt' | tr '\n' ' ')\" = '# mio #COMMENT: due dport 2 dport 1 # sopra la tre dport 3 dport 4 dport 5 dport 6 dport 7 ' ]"
check "move: in giù e in fondo al file" bash -c "[ \"\$(grep -oE 'dport [0-9]' '$C/move2.txt' | tr -d 'dport \n')\" = 1324567 ] && [ \"\$(grep -oE 'dport [0-9]' '$C/move3.txt' | tr -d 'dport \n')\" = 1324576 ] && [ \$(wc -l < '$C/move3.txt') = 13 ]"
check "nat move" json nat4.json '["10.11.0" in r["text"] for r in d["rules"]]==[False,True,False,False]'
check "nat edit: cambiata solo quella" json nat3.json '"ip saddr 10.8.0.0/24 counter masquerade" in d["rules"][2]["text"] and len(d["rules"])==3 and "8443" in d["rules"][0]["text"]'
check "dpi: regole di traffico" json dpi.json 'd["names"]==["DNS_SOLO"] and "YouTube" in d["services"]'
! command -v suricata >/dev/null || check "dpi: servizi bloccati e sbloccati" json dpi.json 'd["blocked"]==["YouTube"]'
check "chiave che non può cambiare i file: export solo dei dati, mai su un file" bash -c "[ \"\$(tr -d '\n' < '$C/mio.rc')\" = 10 ] && grep -qx mio '$C/mio' && grep -q '\"data\"' '$C/mio.json'"
check "read e write: file cambiati" bash -c "grep -q ROTTA '$C/etc/firewallo/route/firewallo.route' && grep -q ip_forward '$C/sys/sysctl.d/firewallo.conf' && grep -q '# mio' '$C/sys/network/interfaces'"
check "logs: solo righe del firewall, filtro" bash -c "python3 -I -c 'import json,sys; a=json.load(open(sys.argv[1]))[\"text\"]; b=json.load(open(sys.argv[2]))[\"text\"]; sys.exit(not (len(a.splitlines())==2 and len(b.splitlines())==1 and \"DROP\" in b))' '$C/logs.json' '$C/logs2.json'"
check "comandi sbagliati: tutti rifiutati ($(wc -l < "$C/no.rc"))" bash -c "[ \$(wc -l < '$C/no.rc') = 54 ] && ! grep -q '^0' '$C/no.rc'"
grep '^0' "$C/no.rc"
check "comandi sbagliati: nessun file cambiato, niente eseguito" bash -c "cmp '$C/prima_no' '$C/dopo_no' && cmp '$C/array1' '$C/array2' && [ ! -e '$C/PRESO' ]"
check "ruleset e last-start" bash -c "python3 -I -m json.tool '$C/ruleset.json' | grep -q 'chain lan2wan' && python3 -I -m json.tool '$C/last.json' | grep -q 'Start Firewall'"
check "export e import: torna la configurazione di prima" cmp "$C/prima_import" "$C/dopo_import"
check "stop: firewall aperto" json fermo.json 'd["running"] is False and d["pending"] is None'
check "reset dopo apply: firewall aperto, niente in prova" json fermo2.json 'd["running"] is False and d["pending"] is None'

echo "== Menù: porte e NAT postrouting, scritti con firewallo-ctl"
prepare menu; C=$W/menu; mkdir "$C/bin"; printf '#!/bin/bash\nexec %s/usr/sbin/firewallo-ctl "$@"\n' "$C" > "$C/bin/firewallo-ctl"
printf '#!/bin/bash\nsed -i "s/^TCPPORT=.*/TCPPORT=\\"22 90\\"/" "$1"\n' > "$C/bin/editor"
printf '#!/bin/bash\nprintf "%%s\\n" "DNAT : a" "SNAT : b" "MASQUERADE : c" "NAT POSTROUTING d" "NAT PREROUTING e" "ACCEPTED tcp 80 lan2wan : f"\n' > "$C/bin/journalctl"; chmod +x "$C"/bin/*
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH"; F=etc/firewallo/filter; Q=etc/firewallo/nat/firewallo.nat
. usr/share/firewallo/lib/wiz.lib; . usr/share/firewallo/lib/filter.lib; . usr/share/firewallo/lib/firewallo.lib
banner_show() { :; }; filter() { exit; }; EDITOR=editor
porte() { ( CATENA=$1; manage_ports ) > "porte_$1" 2>&1; grep -E '^(TCP|UDP)PORT=' $F/$1 | tr '\n' ' ' >> scritte; echo >> scritte; }
sed -i 's/^TCPPORT=.*/TCPPORT="22 80:81"/; s/^UDPPORT=.*/UDPPORT="53"/' $F/lan2fw; sed -i 's/^TCPPORT=.*/TCPPORT="22"/; s/^UDPPORT=.*/UDPPORT=""/' $F/dmz2fw
# aggiunte, intervallo, già aperta, tolte, tolta com'è scritta nel file
porte lan2fw <<< $'2\n443\n\n2\n8000:8010\n\n2\n443\n\n3\n22\n\n3\n80:81\n\n4\n5000\n\n5\n53\n\nq'
# valori sbagliati, invio a vuoto e fine dell'input: file uguale
cp $F/dmz2fw prima; porte dmz2fw <<< $'2\n70000\n\n2\nany\n\n2\n80;id\n\n2\n90:80\n\n2\n1"$(touch PRESO)\n\n3\n99\n\n4\n\n9'; cmp prima $F/dmz2fw && echo si > uguale
# il file cambiato dall'editor non si perde aprendo un'altra porta
porte dmz2fw <<< $'1\n2\n443\n\nq'
P="bash usr/share/firewallo/bin/wiz/magic_nat_postrouting.sh"
$P <<< $'10.5.0.0/24\nens19\n1\n\ntutta la lan\n\n' > post1 2>&1
$P <<< $'fd00::/8\n10.5.0.300/24\n10.5.0.7\nens 19\nens19.20\n3\n2\n5.5.5.0/24\n5.5.5.5\n99999\n2000:2010\n3\n2\n!!\nposta\n\n' > post2 2>&1
$P <<< $'10.6.0.0/16\nppp0\n1\nany\nqualsiasi\n\n' > post3 2>&1
cp $Q nat1; $P <<< $'10.5.0.0/24\nexit' > post4 2>&1; $P <<< $'10.5.0.0/24' > post5 2>&1; cmp nat1 $Q && echo si > nat_uguale; ls temp > temp_resta 2>&1
usr/sbin/firewallo-ctl --json nat > nat.json; bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; nft list chain ip nat POSTROUTING > attive
sed '/^log_filter ()/,/^}/!d' usr/sbin/firewallo > log.sh; . ./log.sh; less() { cat; }
for n in 31 32 8; do echo "$n: $(log_filter '1 day ago' <<< $n 2>/dev/null | grep -oE '(: |ROUTING )[a-f]$' | grep -o '.$' | tr -d '\n')"; done > log.txt
# lo stesso con firewallo-ctl, che vuole IN= e OUT= nella riga
printf '#!/bin/bash\nprintf "%%s\\n" "DNAT : IN=x OUT= a" "SNAT : IN= OUT=x b" "MASQUERADE : IN= OUT=x c" "NAT POSTROUTING IN= OUT=x d" "NAT PREROUTING IN=x OUT= e" "lan2wan : IN=x OUT=y f"\n' > bin/journalctl
for n in PREROUTING POSTROUTING lan2wan ""; do echo "$n: $(usr/sbin/firewallo-ctl logs 1d $n | grep -o '.$' | tr -d '\n')"; done > log2.txt
A
( cd "$C" && timeout 60 unshare -rn bash prova.sh ) > "$C/out" 2>&1
check "porte: aperte, tolte, doppie rifiutate, tolte anche se scritte a mano" bash -c "[ \"\$(sed -n 1p '$C/scritte')\" = 'TCPPORT=\"443 8000-8010\" UDPPORT=\"5000\" ' ] && [ \$(grep -c 'already open' '$C/porte_lan2fw') = 1 ]"
check "porte: valori sbagliati rifiutati, file uguale, niente eseguito" bash -c "[ -s '$C/uguale' ] && [ ! -e '$C/PRESO' ]"
check "porte: la modifica fatta nell'editor non si perde" bash -c "[ \"\$(sed -n 3p '$C/scritte')\" = 'TCPPORT=\"22 90 443\" UDPPORT=\"\" ' ]"
check "nat postrouting: tre regole, l'ultima davanti" json nat.json '[r["chain"] for r in d["rules"]]==["POSTROUTING"]*3 and ["ppp0" in d["rules"][0]["text"],"snat to 5.5.5.5" in d["rules"][1]["text"],"tutta_la_lan" in d["rules"][2]["text"]]==[True]*3'
check "nat postrouting: caricate, con porte e protocollo; any vale tutte" bash -c "grep -q 'oifname \"ens19.20\" ip saddr 10.5.0.7 udp dport 2000-2010 .*snat to 5.5.5.5' '$C/attive' && grep -q 'oifname \"ens19\" ip saddr 10.5.0.0/24 log .*masquerade' '$C/attive' && grep -q 'oifname \"ppp0\" ip saddr 10.6.0.0/16 log' '$C/attive' && ! grep -q WRONG '$C/start.out'"
check "nat postrouting: exit o fine dell'input, file uguale e niente resti" bash -c "[ -s '$C/nat_uguale' ] && ! grep -qx temp '$C/temp_resta'"
check "logs PREROUTING e POSTROUTING: anche le regole NAT di firewallo-ctl" bash -c "[ \"\$(tr '\n' ' ' < '$C/log2.txt')\" = 'PREROUTING: ae POSTROUTING: bcd lan2wan: f : abcdef ' ] || { cat '$C/log2.txt'; false; }"
check "log: PREROUTING e POSTROUTING trovano anche le regole di firewallo-ctl" bash -c "[ \"\$(tr '\n' ' ' < '$C/log.txt')\" = '31: bcd 32: ae 8: f ' ] || { cat '$C/log.txt'; false; }"

echo "== Limiti contro i flood"
prepare dos; C=$W/dos; set_conf dos WANIF "v0 v0"; set_conf dos LANIF lan0; set_conf dos DMZIF dmz0
mkdir "$C/bin"; printf '#!/bin/bash\nexit 0\n' | tee "$C/bin/systemd-run" > "$C/bin/systemctl"; chmod +x "$C"/bin/*
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH"
F=etc/firewallo/firewallo.conf
ctl() { usr/sbin/firewallo-ctl "$@"; }
no() { ctl "$@" > no.out 2>&1; echo "$?" >> no.rc; }
start() { bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; }
fuori() { nsenter -t $P -n "$@"; }
ricevuti() { sed -nE 's/.* ([0-9]+) received.*/\1/p'; }
unshare -n sleep 60 & P=$!; sleep 0.3
ip link set lo up; ip link add v0 type veth peer name v1 netns $P
ip addr add 10.9.0.1/24 dev v0; ip addr add fd00::1/64 dev v0 nodad; ip link set v0 up
fuori sh -c 'ip addr add 10.9.0.2/24 dev v1; ip addr add fd00::2/64 dev v1 nodad; ip link set v1 up; ip link set lo up'; sleep 0.3
sed -i 's/^UDPPORT=.*/UDPPORT="5000"/; s/^TCPPORT=.*/TCPPORT="80"/' etc/firewallo/filter/wan2fw
printf '\n$NFT "add rule inet filter fw2wan meta l4proto { icmp, ipv6-icmp } accept"\n' >> etc/firewallo/filter/fw2wan
start; nft list ruleset > spento; ctl --json dos > spento.json
fuori ping -q -c 60 -i 0.002 -W1 10.9.0.1 | ricevuti > ping_spento
cp $F conf1; no dos set syn-src=0; no dos set syn-src=5 'udp-dst=5;x'; no dos set boh=5; no dos set; cmp $F conf1 && echo si > intatto
cp $F conf1; echo '  DOS_IP_DST=(1 2)' >> $F; cp $F conf2; no --json dos set ip-dst=5; no --json dos set syn-src=5 ip-dst=5; cmp $F conf2 && echo si > intatto2; cp conf1 $F
ctl --json dos set syn-src=20/30 udp-src=20/40 icmp-src=5/10 icmp-dst=500 tcp-dst=100000 ip-src=100000 > messo.json; grep ^DOS_ $F > scritto
ctl --json dos > attesa.json
start; ctl --json dos > acceso.json; nft list ruleset > acceso
fuori ping -q -c 60 -i 0.002 -W1 10.9.0.1 | ricevuti > ping4; fuori ping -q -c 60 -i 0.002 -W1 fd00::1 | ricevuti > ping6
sleep 1; ping -q -c 60 -i 0.002 -W1 10.9.0.2 | ricevuti > ping_da_dentro
fuori python3 -I -c '
import socket
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
for i in range(400): u.sendto(b"x", ("10.9.0.1", 5000))
for i in range(200):
    s = socket.socket(); s.setblocking(False); s.connect_ex(("10.9.0.1", 80)); s.close()'
ctl --json dos > dopo.json; ctl dos > elenco; nft list ruleset > contati
# dos hits: qui il kernel non scrive nei log, le righe si fanno con i prefissi presi dalle regole caricate
pre() { nft list chain inet filter "dos_$1" | sed -nE 's/.*log prefix "([^"]*)".*/\1/p'; }
riga() { echo "2026-12-27T23:4$1:00+0100 fw kernel: $(pre "$2")IN=v0 OUT= MAC=aa:bb SRC=$3 DST=$4 LEN=60 TOS=0x00 PREC=0x00 TTL=64 ID=1 PROTO=TCP SPT=1 DPT=80 "; }
printf '#!/bin/bash\necho "$*" >> journal.args; cat journal\n' > bin/journalctl; chmod +x bin/journalctl; : > journal
ctl --json dos hits 1h > hits0.json; ctl dos hits 1h > hits0
{ riga 1 syn_src 203.0.113.7 10.9.0.1; riga 2 udp_src 198.51.100.9 10.9.0.1; riga 3 syn_src 203.0.113.7 10.9.0.1
  riga 4 icmp_dst 198.51.100.9 10.9.0.1; riga 5 icmp_src 2001:0db8:0000:0001:0000:0000:0000:0005 fd00:0000:0000:0000:0000:0000:0000:0001
  riga 6 icmp_src 2001:0db8:0000:0001:0000:0000:0000:0006 fd00:0000:0000:0000:0000:0000:0000:0001; riga 7 syn_src '1.1.1.1"x' 10.9.0.1
  echo '2026-12-27T23:48:00+0100 fw kernel: INPUT_DROP : IN=v0 OUT= SRC=192.0.2.1 DST=10.9.0.1 PROTO=TCP '; } > journal
ctl --json dos hits 1d > hits.json; ctl dos hits 1w > hits; rm bin/journalctl
for a in "" 2h "1h x"; do ctl dos hits $a > /dev/null 2>&1; echo $?; done > hits.rc
ctl save > /dev/null 2>&1; ctl --json status > status.json
fuori ping -q -c 5 -i 0.01 -W1 10.9.0.1 > /dev/null; ctl --json status > status2.json; ctl --json apply > apply.json; ctl --json rollback > rollback.json
nft list ruleset > tornate
ctl dos set syn-src=off udp-src=off icmp-src=off icmp-dst=off tcp-dst=off ip-src=off > /dev/null; start; nft list ruleset > rispento
# un nft che non scrive il burst quando è 5
ctl dos set syn-src=20/5 udp-src=20/6 > /dev/null; start; cp $F conf3
printf '#!/bin/bash\n/usr/sbin/nft "$@" | sed "s/ burst 5 packets//"\n' > bin/nft_vecchio; chmod +x bin/nft_vecchio
sed -i "s|^NFT=.*|NFT=\"$PWD/bin/nft_vecchio\"|" $F; ctl --json dos > vecchio.json; bin/nft_vecchio list chain inet filter dos > vecchio.nft; cp conf3 $F
ctl dos set syn-src=off udp-src=off > /dev/null
echo 'DOS_UDP_SRC="tanti"' >> $F; start; cp start.out sbagliato; ctl --json dos > sbagliato.json; ctl --json status > sbagliato_status.json
kill $P
A
( cd "$C" && timeout 60 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
djson() { json "$1" "(lambda L:$2)({x['type']+'-'+x['by']:x for x in d['limits']})"; }
tra() { [ "$(cat "$C/$1")" -ge "$2" ] && [ "$(cat "$C/$1")" -le "$3" ]; }
check "flood: spenti di serie, nessuna catena in più" bash -c "! grep -q dos '$C/spento' && [ \$(cat '$C/ping_spento') = 60 ]"
check "dos: elenco di tutti e 10 i limiti, spenti" djson spento.json 'len(L)==10 and all(x["rate"] is None and x["loaded"] and x["packets"] is None for x in L.values())'
check "dos set: valori sbagliati, uscita 2 e file intatto" bash -c "[ \"\$(head -4 '$C/no.rc' | tr -d '\n')\" = 2222 ] && [ -s '$C/intatto' ]"
check "dos set: riga scritta a mano che non conosce, uscita 1 e file intatto" bash -c "[ \"\$(tail -n +5 '$C/no.rc' | tr -d '\n')\" = 11 ] && [ -s '$C/intatto2' ]"
check "dos set: scrive firewallo.conf, senza burst è il doppio" bash -c "grep -qx 'DOS_SYN_SRC=\"20 30\"' '$C/scritto' && grep -qx 'DOS_ICMP_DST=\"500 1000\"' '$C/scritto' && [ \$(wc -l < '$C/scritto') = 6 ]"
check "dos: prima di apply dice che non è caricato" djson attesa.json 'L["syn-src"]["rate"]==20 and not L["syn-src"]["loaded"]'
check "dos: dopo il caricamento tutti attivi, a zero" djson acceso.json 'all(x["loaded"] for x in L.values()) and L["syn-src"]["packets"]==0 and L["syn-dst"]["packets"] is None'
check "ping flood IPv4: passa il burst, il resto no" tra ping4 10 20
check "ping flood IPv6: passa il burst, il resto no" tra ping6 10 20
check "risposte ai ping partiti da dentro: non contano" tra ping_da_dentro 60 60
check "flood SYN, UDP e ICMP: scartati e contati" djson dopo.json 'L["syn-src"]["packets"]>=100 and L["udp-src"]["packets"]>=300 and L["icmp-src"]["packets"]>=80 and L["ip-src"]["packets"]==0'
check "dos senza --json: limite e pacchetti scartati" grep -qE '^syn-src +20/30 .* [0-9]+$' "$C/elenco"
check "dos hits: nessuno" bash -c "[ \"\$(cat '$C/hits0.json')\" = '{\"ok\":true,\"hits\":[]}' ] && [ \$(wc -l < '$C/hits0') = 1 ]"
check "dos hits: chi, quale limite, quante righe, ultima volta" json hits.json '[(x["address"],x["type"]+"-"+x["by"],x["lines"],x["last"][14:16]) for x in d["hits"]]==[("2001:db8:0:1::/64","icmp-src",2,"46"),("203.0.113.7","syn-src",2,"43"),("10.9.0.1","icmp-dst",1,"44"),("198.51.100.9","udp-src",1,"42")]'
check "dos hits senza --json, periodi e argomenti sbagliati" bash -c "grep -qE '^203.0.113.7 +syn-src .* 2  .* 2026-12-27 23:43:00$' '$C/hits' && [ \"\$(grep -oE '1 (hour|day|week) ago' '$C/journal.args' | tr '\n' ,)\" = '1 hour ago,1 hour ago,1 day ago,1 week ago,' ] && [ \"\$(tr -d '\n' < '$C/hits.rc')\" = 222 ]"
check "save: gli indirizzi contati non finiscono nelle regole salvate" bash -c "grep -q 'elements' '$C/contati' && grep -q dos_syn_src4 '$C/var/lib/firewallo/rules.nft' && ! grep -q elements '$C/var/lib/firewallo/rules.nft'"
check "status: salvate, anche se gli indirizzi contati cambiano" json status2.json 'd["saved"] is True'
check "apply e rollback con i limiti accesi" bash -c "grep -q '\"ok\":true' '$C/apply.json' && grep -q '\"ok\":true' '$C/rollback.json' && grep -q '@dos_syn_src4' '$C/tornate'"
check "dos set off: niente resta" bash -c "! grep -q dos '$C/rispento'"
check "dos con un nft che non scrive il burst 5: attivo lo stesso" bash -c "grep -q 'over 20/second }' '$C/vecchio.nft' && python3 -I -c 'import json,sys; L=json.load(open(sys.argv[1]))[\"limits\"]; sys.exit(not (all(x[\"loaded\"] for x in L) and L[0][\"burst\"]==5 and L[0][\"packets\"]==0))' '$C/vecchio.json'"
check "limite scritto male a mano: saltato e detto, il firewall parte" bash -c "grep -q 'WRONG RULE SKIPPED: DOS_UDP_SRC' '$C/sbagliato' && grep -q '\"running\":true' '$C/sbagliato_status.json'"

echo "== firewallo-ctl apply, confirm, rollback, save"
# systemd qui non c'è: systemd-run finto aspetta 6 secondi (o fallisce, se esiste il file "rotto") e systemctl stop lo ferma
prepare apply; C=$W/apply; mkdir "$C/bin"
cat > "$C/bin/systemd-run" <<A
#!/bin/bash
echo "\$* accesa=\$(cut -d. -f1 /proc/uptime)" >> "$C/systemd-run.args"; [ ! -e "$C/rotto" ] || exit 1
setsid bash -c 'sleep 6; exec "\$@" > "$C/timer.out" 2>&1' _ "\${@: -2}" > /dev/null 2>&1 &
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
sleep 8; regole > tornate; cat etc/firewallo/filter/lan2fw > file_dopo; prova niente ctl confirm
porta "22 7003"; ctl apply > /dev/null; prova conferma ctl --json confirm; sleep 7; con 7003 > conferma.con
prova salva ctl --json save; grep -c 7003 var/lib/firewallo/rules.nft > salva.con
porta "22 7004"; ctl apply > /dev/null; prova subito ctl rollback; con 7004 > subito.con; con 7003 >> subito.con
touch rotto; prova rotto ctl apply; con 7004 > rotto.con; rm rotto
ctl apply > /dev/null; bash usr/libexec/firewallo/firewallo.nft start > /dev/null 2>&1; sleep 7; con 7004 > menu.con
nft flush ruleset; ctl apply > /dev/null; ctl rollback > /dev/null; nft list ruleset > vuoto
A
( cd "$C" && timeout 80 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
rc() { grep -qx "$2" "$C/$1"; }
check "apply: regole nuove caricate, quella sbagliata saltata e detta" json apply.out 'd["ok"] and 50<d["confirm_within"]<=60 and len(d["skipped"])==1 and "sbagliata" in d["skipped"][0] and open(sys.argv[1].replace("out","con")).read().strip()!="0"'
check "apply: status dice quanti secondi restano" json pend.json 'd["running"] and 0<d["pending"]<=60'
check "apply: il timer è preparato con i secondi chiesti" python3 -I -c 'import re,sys; d=[int(a)-int(b) for a,b in re.findall(r"--on-boot=(\d+) .*accesa=(\d+)",open(sys.argv[1]).read())]; sys.exit(not all(any(abs(x-n)<=1 for x in d) for n in (60,90)))' "$C/systemd-run.args"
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

echo "== Versioni della configurazione"
prepare versioni; C=$W/versioni; mkdir "$C/bin"
printf '#!/bin/bash\nexit 0\n' | tee "$C/bin/systemd-run" > "$C/bin/systemctl"; chmod +x "$C"/bin/*
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH"
E=etc/firewallo; F=$E/filter/lan2fw; V=var/lib/firewallo/versions
ctl() { usr/sbin/firewallo-ctl "$@"; }
no() { ctl "$@" > no.out 2>&1; echo "$? $*" >> no.rc; }
start() { bash usr/libexec/firewallo/firewallo.nft start > /dev/null 2>&1; }
somma() { find $E -type f ! -name '*.bck' -exec md5sum {} + | sort; }
ctl --json version > zero.json
start; start; ctl --json version > uno.json; somma > somma1; stat -c %a $V $V/1.tar.gz > modi
ctl port add lan2fw tcp 7001 > /dev/null; ctl --json version > cambiato.json
ctl apply > /dev/null; ctl port add lan2fw tcp 7002 > /dev/null; ctl --json confirm > conferma.json #7002 arriva dopo l'apply
ctl --json version > due.json; ctl --json version diff 2 > diff2.json; ctl version diff 1 2 > diff12
ctl --json version show 1 > mostra.json; ctl version show 2 filter/lan2fw > mostra2; no version show 1 ../../etc/passwd; no version show 1 filter; no version show 1 filter/; no version show 9
ctl apply > /dev/null; ctl rollback > /dev/null; ctl --json version > annullato.json
echo '# mai caricato' >> $E/nat/firewallo.nat; echo nuovo > $E/filter/mio; chmod 640 $F
mv $E/filter/dmz2lan fuori; ln -s "$PWD/fuori" $E/filter/dmz2lan; echo '# via link' >> fuori; rm $E/filter/wan2wan
ctl --json version restore 1 > torna.json; [ -L $E/filter/dmz2lan ]; echo $? > link.rc
rm $E/filter/mio; mv fuori $E/filter/dmz2lan; somma > somma_torna; ctl --json version > dopo.json
ctl version restore 3 > /dev/null; grep -c 'mai caricato' $E/nat/firewallo.nat > tre
start; ctl version save 'con "virgolette" ~ e $(touch PRESO)' > /dev/null; ctl --json version > testo.json; ctl version > elenco
(
	#Le funzioni del menù, con less finto
	eval "$(sed -n '/^versions () {/,/^}/p;/^versions_less () {/,/^}/p' usr/sbin/firewallo)"; . usr/share/firewallo/lib/firewallo.lib; . usr/share/firewallo/lang/firewallo.lang.it
	firewallo-ctl() { ctl "$@"; }; less() { sed 's/^/LESS /'; }
	quale=$(ctl version show 2 | grep -nx filter/lan2fw | cut -d: -f1); ultima=$(version_list | tail -n 1)
	versions <<< $'2\n1\n3\n'$quale$'\n0\n0' > menu2 2>&1; versions <<< $ultima$'\n2\n0' > menu_uguale 2>&1
	versions <<< $'1\n1\n0' > menu_prima 2>&1; versions <<< $'99\n' > menu99 2>&1
)
somma > prima_no; no version diff 99; no version restore 99; no version restore ../1; no version diff 1 x; no version pippo; no version restore; somma > dopo_no
sed -i 's/^VERSIONS_MAX=.*/VERSIONS_MAX=3/' usr/share/firewallo/lib/firewallo.lib
echo '# ancora' >> $F; ctl version save > /dev/null; ctl --json version > ultime.json; ls $V > file
rm -rf $V; echo > $V; start; nft list chain inet filter INPUT > senza_versioni
A
( cd "$C" && timeout 80 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
N='[v["n"] for v in d["versions"]]'
check "nessuna versione: elenco vuoto" json zero.json "$N==[] and d['changed']==[]"
check "start fa una versione, due start uguali una sola" json uno.json "$N==[1] and d['changed']==[]"
check "leggibili solo da root" bash -c "[ \"\$(tr '\n' ' ' < '$C/modi')\" = '700 600 ' ]"
check "file cambiati e non ancora caricati" json cambiato.json "$N==[1] and d['changed']==['filter/lan2fw']"
check "confirm: versione con i file dell'apply, non quelli toccati dopo" bash -c "grep -q ' 2\.' '$C/conferma.json' && grep -q '^+TCPPORT=.*7001\"' '$C/diff12' && ! grep -q 7002 '$C/diff12'"
check "elenco: file cambiati in ogni versione" json due.json "$N==[1,2] and d['versions'][1]['files']==['filter/lan2fw'] and d['changed']==['filter/lan2fw']"
check "diff con i file di adesso" json diff2.json '"7002" in d["text"] and "now/filter/lan2fw" in d["text"]'
check "show: elenco dei file e contenuto" bash -c "python3 -I -c 'import json,sys; f=json.load(open(sys.argv[1]))[\"files\"]; sys.exit(not (\"firewallo.conf\" in f and \"filter/lan2wan\" in f and \"filter/\" not in f))' '$C/mostra.json' && grep -q 7001 '$C/mostra2'"
check "menù: cosa è cambiato e contenuto di un file" bash -c "grep -q '^LESS +TCPPORT=.*7001' '$C/menu2' && grep -q '^LESS TCPPORT=.*7001' '$C/menu2'"
check "menù: nessuna differenza detto a parole, mai less vuoto" bash -c "grep -q 'Nessuna differenza' '$C/menu_uguale' && ! grep -q LESS '$C/menu_uguale' && grep -q 'prima versione' '$C/menu_prima' && grep -q 'no version 99' '$C/menu99'"
check "rollback: nessuna versione" json annullato.json "$N==[1,2]"
check "restore: tutti i file come nella versione 1, anche quello cancellato" cmp "$C/somma1" "$C/somma_torna"
check "restore: i link restano link" rc link.rc 0
check "restore: quelli di prima diventano una versione" json dopo.json "$N==[1,2,3] and 'nat/firewallo.nat' in d['versions'][2]['files'] and d['versions'][2]['text']!=''"
check "restore: si torna anche ai file mai caricati" rc tre 1
check "save con un testo: niente doppione, niente eseguito" bash -c "python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(\"virgolette\" not in d[\"versions\"][-1][\"text\"])' '$C/testo.json' && [ \$(wc -l < '$C/elenco') = \$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))[\"versions\"]))' '$C/testo.json') ] && [ ! -e '$C/PRESO' ]"
check "comandi sbagliati: rifiutati, file intatti" bash -c "[ \$(wc -l < '$C/no.rc') = 10 ] && ! grep -q '^0' '$C/no.rc' && cmp '$C/prima_no' '$C/dopo_no'"
check "si tengono solo le ultime" bash -c "[ \$(grep -c 'tar.gz' '$C/file') = 3 ] && [ \$(grep -c info '$C/file') = 3 ]"
check "versioni non scrivibili: il firewall parte lo stesso" grep -q 'policy drop' "$C/senza_versioni"

# ---------- Rotte statiche ----------
echo "== Rotte statiche"
prepare rotte; C=$W/rotte; mkdir -p "$C/bin" "$C/run/firewallo" "$C/var/lib/firewallo"
printf '#!/bin/bash\nexit 0\n' > "$C/bin/systemd-run"
printf '#!/bin/bash\necho "$*" >> %s/chiamate\nexit 0\n' "$C" > "$C/bin/systemctl"; : > "$C/chiamate"; chmod +x "$C"/bin/*
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH"
F=etc/firewallo/route/static
ctl() { usr/sbin/firewallo-ctl "$@"; }
no() { ctl "$@" >> no.out 2>&1; echo "$?" >> no.rc; }
start() { bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; }
r() { { ip -4 route show; ip -6 route show | grep -v '^fe80'; } | sed 's/ *$//' > "$1"; }
nostre() { { ip -4 route show proto 71; ip -6 route show proto 71; } | sed 's/ *$//' > "$1"; }
ip link set lo up; for i in l0 w0; do ip link add $i type veth peer name ${i}p; ip link set $i up; ip link set ${i}p up; done
ip addr add 10.1.0.1/24 dev l0; ip addr add fd00:1::1/64 dev l0 nodad; ip addr add 10.2.0.1/24 dev w0; sleep .3
ip route add default via 10.2.0.254 proto dhcp; ip route add 10.77.0.0/16 via 10.1.0.9
start; r prima; grep -c route chiamate > chiamate_senza; ctl --json route > vuoto.json
no route add 10.20.0.0/16; no route add 10.20.0.1/16 via 10.1.0.2; no route add fd00:9::/64 via 10.1.0.2; no route add x via 10.1.0.2; no route add 10.20.0.0/16 via 10.1.0.2/24
no route add 10.20.0.0/16 via '10.1.0.2;id'; no route add 10.20.0.0/16 dev 'a b'; no route add 10.20.0.0/16 via 10.1.0.2 metric x; no route add fd00:9::/64 via fe80::1; no route del 1; no route del x; no route pippo
cmp $F "$OLDF" && echo intatto > intatto
ctl --json route add 10.20.0.0/16 via 10.1.0.2 comment "sede 2" > add.json; ctl route add FD00:0020:0::/48 via fd00:1:0::2 > /dev/null; ctl route add 10.30.0.0/16 dev l0 metric 1024 > /dev/null; ctl route add 10.40.1.1 via 10.1.0.3 > /dev/null
no route add 10.20.0.0/16 via 10.1.0.3; ctl --json route > attesa.json; nostre attesa
ctl --json apply > apply.json; nostre caricate; ctl --json route > caricate.json; ctl --json rollback > /dev/null; r tornate
ctl apply > /dev/null; ctl confirm > /dev/null; ctl --json status > nonsalvate.json; ctl save > /dev/null 2>&1; ctl --json status > salvate.json; cp chiamate chiamate_save; cp var/lib/firewallo/routes salvate
# gateway cambiato, una tolta: apply, poi il ritorno rimette quelle di prima
sed -i 's/via 10.1.0.2/via 10.1.0.5/' $F; ctl route del 3 > del.out; ctl apply > /dev/null; nostre cambiate; ctl rollback > /dev/null; nostre cambiate_no
# rotte uguali a una del sistema, gateway che non c'è, riga sbagliata a mano
printf '10.77.0.0/16 via 10.1.0.2\n10.88.0.0/16 via 172.31.0.1\nquesta non va\n10.20.0.0/16 via 10.1.0.9\n' >> $F
ctl --json apply > strane.json; r strane; ctl --json status > strane_status.json; ctl --json route > strane_elenco.json; ctl rollback > /dev/null
ctl route del 6 > /dev/null; grep -c 'questa non va' $F > tolta_sbagliata; cp "$OLDF" $F
# il servizio: dopo un riavvio parte da quelle salvate, e le rimette se l'interfaccia cade
ip route flush proto 71; ip -6 route flush proto 71; rm -rf run/firewallo; mkdir -p run
# come con PPPoE: rotta di default senza gateway, da cui il kernel crede raggiungibile qualunque gateway
ip route replace default dev w0 proto dhcp; ip route del default via 10.2.0.254 2>/dev/null
bash usr/libexec/firewallo/firewallo-route > servizio.out 2>&1 & P=$!; sleep .7; nostre avvio
ip link set l0 down; sleep .8; nostre giu; ip link set l0 up; ip addr add fd00:1::1/64 dev l0 nodad 2>/dev/null; sleep 1.6; nostre su; kill $P; ip route replace default via 10.2.0.254 proto dhcp
# tutte tolte: spariscono solo le nostre
ip route add 10.77.0.0/16 via 10.1.0.9; start; nostre finite; r fine; ctl save > /dev/null 2>&1; [ -e var/lib/firewallo/routes ]; echo $? > salvate_via
echo '10.50.0.0/16 via 10.1.0.2' > n; ctl --json write routes $(md5sum < $F | cut -d' ' -f1) $(base64 -w0 n) > write.json; no write routes $(md5sum < $F | cut -d' ' -f1) $(echo 'sbagliata' | base64 -w0)
# le regole non si caricano: le rotte non cambiano
sed 's#command /usr/sbin/nft -c#false#' usr/libexec/firewallo/firewallo.nft > rotto.nft; bash rotto.nft start > /dev/null 2>&1; nostre rotto
A
( cd "$C" && OLDF=$REPO/etc/firewallo/route/static timeout 80 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
json() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not ($2))" "$C/$1"; }
check "senza rotte: niente da fare, nessun servizio" bash -c "grep -qx 0 '$C/chiamate_senza' && python3 -I -c 'import json; d=json.load(open(\"$C/vuoto.json\")); assert d[\"routes\"]==[] and any(\"default\" in x for x in d[\"system\"])'"
check "rotte sbagliate: rifiutate, file intatto" bash -c "[ \"\$(head -12 '$C/no.rc' | tr -d '\n')\" = 222222222122 ] && [ -s '$C/intatto' ]"
check "stessa rete e stessa metrica: rifiutata" bash -c "[ \"\$(sed -n 13p '$C/no.rc')\" = 1 ]"
check "prima di apply: scritte ma non caricate" json attesa.json 'len(d["routes"])==4 and not any(r["loaded"] or r["active"] for r in d["routes"]) and d["routes"][0]["comment"]=="sede 2"'
check "prima di apply: il kernel non cambia" test ! -s "$C/attesa"
check "apply: attive IPv4, IPv6, su interfaccia e verso un solo indirizzo" json caricate.json '[(r["to"],r["via"],r["metric"]) for r in d["routes"]]==[("10.20.0.0/16","10.1.0.2",0),("fd00:20::/48","fd00:1::2",1024),("10.30.0.0/16","",1024),("10.40.1.1","10.1.0.3",0)] and all(r["loaded"] and r["active"] for r in d["routes"])'
check "rollback: tornano esattamente le rotte di prima" cmp "$C/prima" "$C/tornate"
check "status: dice che non sono salvate, dopo save no" bash -c "grep -q 'Rotte statiche non salvate\|Static routes not saved' '$C/nonsalvate.json' && ! grep -q 'Rotte statiche non salvate\|Static routes not saved' '$C/salvate.json'"
check "save: il servizio parte anche al boot" grep -q 'enable firewallo-route.service' "$C/chiamate_save"
check "gateway cambiato e una tolta: apply le cambia" bash -c "grep -q '^10.20.0.0/16 via 10.1.0.5' '$C/cambiate' && ! grep -q '10.30.0.0' '$C/cambiate'"
check "gateway cambiato: rollback rimette quello di prima" cmp "$C/caricate" "$C/cambiate_no"
check "apply: dice le righe sbagliate e le rotte non attive" json strane.json 'd["ok"] and len(d["skipped"])==4 and sum("questa non va" in x for x in d["skipped"])==1 and sum("10.88" in x for x in d["skipped"])==1'
check "rotta uguale a una del sistema: resta quella del sistema" bash -c "grep -q '^10.77.0.0/16 via 10.1.0.9' '$C/strane' && ! grep -q '^10.77.0.0/16 via 10.1.0.2' '$C/strane'"
check "status: elenca le rotte non attive" bash -c "grep -q '10.88.0.0/16' '$C/strane_status.json'"
check "elenco: riga sbagliata con il motivo, e si può togliere" bash -c "grep -q '\"error\":' '$C/strane_elenco.json' && grep -qx 0 '$C/tolta_sbagliata'"
check "avvio: il servizio mette le rotte salvate" cmp "$C/caricate" "$C/avvio"
check "interfaccia giù: le rotte non passano sulla linea internet, e poi tornano da sole" bash -c "[ ! -s '$C/giu' ] && cmp '$C/caricate' '$C/su'"
check "tutte tolte: quelle del sistema restano" bash -c "[ ! -s '$C/finite' ] && grep -q '^default via 10.2.0.254' '$C/fine' && grep -q '^10.77.0.0' '$C/fine' && grep -qx 1 '$C/salvate_via'"
check "write routes: scrive, e rifiuta una riga sbagliata" bash -c "grep -q '\"ok\":true' '$C/write.json' && [ \"\$(tail -1 '$C/no.rc')\" = 1 ]"
check "regole non caricate: le rotte non cambiano" test ! -s "$C/rotto"

# ---------- SD-WAN ----------
echo "== SD-WAN"
if ! PATH=$PATH:/usr/sbin command -v conntrack > /dev/null; then echo "  SALTATO: manca conntrack (apt install conntrack)"; else
# Due provider: ognuno ha gli stessi indirizzi "di internet" e un server che risponde con il suo nome e l'indirizzo da cui arriva la connessione
prepare sdwan; C=$W/sdwan; mkdir -p "$C/bin" "$C/run/firewallo" "$C/var/lib/firewallo"
set_conf sdwan WANIF "w0 w1"; set_conf sdwan LANIF l0; set_conf sdwan DMZIF d0; set_conf sdwan VPNIF ""; set_conf sdwan LANRANGE 10.3.0.0/24
printf '#!/bin/bash\nexit 0\n' > "$C/bin/systemd-run"
cat > "$C/bin/systemctl" <<A
#!/bin/bash
echo "\$*" >> $C/chiamate
case "\$*" in
    "start --no-block firewallo-sdwan.service") kill -0 "\$(cat $C/pid 2>/dev/null)" 2>/dev/null || { SDWAN_EVERY=.3 SDWAN_WAIT=.5 setsid bash $C/usr/libexec/firewallo/firewallo-sdwan >> $C/servizio.out 2>&1 7>&- 8>&- 9>&- 62>&- 63>&- & echo \$! > $C/pid; } ;;
    "stop firewallo-sdwan.service") kill "\$(cat $C/pid)" ;;
    *is-active*sdwan*) kill -0 "\$(cat $C/pid 2>/dev/null)" 2>/dev/null ;;
esac
A
chmod +x "$C"/bin/*; : > "$C/chiamate"
cat > "$C/server.py" <<'P'
import socket, sys, threading
def uno(c, a):
    try:
        while c.recv(100): c.sendall(("%s %s\n" % (sys.argv[1], a[0])).encode())
    except OSError: pass
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("0.0.0.0", int(sys.argv[2]))); s.listen(50)
while True: c, a = s.accept(); threading.Thread(target=uno, args=(c, a), daemon=True).start()
P
cat > "$C/chiedi.py" <<'P'
# chiedi.py indirizzo porta [sorgente]: una domanda. Con "lunga" al posto della porta: una connessione sola, una domanda per ogni riga in ingresso
import socket, sys
def apri(p):
    s = socket.socket(); s.settimeout(1.5)
    if len(sys.argv) > 3: s.bind((sys.argv[3], 0))
    s.connect((sys.argv[1], p)); return s
def domanda(s):
    s.sendall(b"x"); return s.recv(100).decode().strip()
if sys.argv[2] != "lunga":
    try: print(domanda(apri(int(sys.argv[2]))))
    except OSError as e: print("niente")
else:
    s = apri(80)
    for r in sys.stdin:
        try: print(r.strip(), domanda(s), flush=True)
        except OSError: print(r.strip(), "chiusa", flush=True)
P
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH:/usr/sbin:/sbin"
F=etc/firewallo/route/lines
ctl() { usr/sbin/firewallo-ctl "$@"; }
no() { ctl "$@" >> no.out 2>&1; echo "$?" >> no.rc; }
start() { bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; }
dentro() { local p=$1; shift; nsenter -t $p -n "$@"; }
lan() { dentro $L python3 -I chiedi.py 9.9.9.9 80; }
fw() { python3 -I chiedi.py 9.9.9.9 80; }
aspetta() { local i; for i in {1..40}; do [ "$(ctl --json sdwan | python3 -I -c 'import json,sys; print(" ".join(l["name"]+"="+l["state"]+("*" if l["active"] else "") for l in json.load(sys.stdin)["lines"]))')" = "$1" ] && return; sleep .2; done; echo "mai: $1, ma: $(ctl sdwan | tail -2 | paste -sd/)" >> attese; [ $(wc -l < attese) -lt 3 ] || { kill $(jobs -p) $(cat pid); exit 1; }; }
muto() { dentro $1 nft 'add table ip x; add chain ip x c { type filter hook input priority 0; policy drop; }'; }
parla() { dentro $1 nft delete table ip x; }
stato() { { ip -4 rule show; ip -4 route show table all | grep -v 'table local'; nft list ruleset | grep -i sdwan; } > "$1"; }
unshare -n sleep 100 & AA=$!; unshare -n sleep 100 & BB=$!; unshare -n sleep 100 & L=$!; sleep .3; ip link set lo up
echo 1 > /proc/sys/net/ipv4/ip_forward; echo 1 > /proc/sys/net/ipv4/conf/all/rp_filter; echo 1 > /proc/sys/net/ipv4/conf/default/rp_filter
ip link add w0 type veth peer name e netns $AA; ip link add w1 type veth peer name e netns $BB; ip link add l0 type veth peer name e netns $L
ip addr add 10.1.0.2/24 dev w0; ip addr add 10.2.0.2/24 dev w1; ip addr add 10.3.0.1/24 dev l0; for i in w0 w1 l0; do ip link set $i up; done
for k in "$AA 10.1.0.1" "$BB 10.2.0.1"; do set -- $k; dentro $1 sh -c "ip link set lo up; ip addr add $2/24 dev e; ip link set e up; ip link add net0 type dummy; ip link set net0 up; for i in 1.1.1.1 8.8.8.8 9.9.9.9 4.4.4.4; do ip addr add \$i/32 dev net0; done; ip route add default via ${2%1}2"; done
dentro $L sh -c 'ip link set lo up; ip addr add 10.3.0.2/24 dev e; ip link set e up; ip route add default via 10.3.0.1'
dentro $AA python3 -I server.py A 80 & dentro $BB python3 -I server.py B 80 & dentro $L python3 -I server.py LAN 8080 & python3 -I server.py FW 22 &
ip route add default via 10.1.0.1 proto dhcp
sed -i 's/^TCPPORT=.*/TCPPORT="22"/' etc/firewallo/filter/wan2fw; ctl add wan2lan tcp 8080 > /dev/null; for i in w0 w1; do ctl nat dnat $i tcp 8080 10.3.0.2 > /dev/null; done; sed -i 's/^TCPPORT=.*/TCPPORT="80"/' etc/firewallo/filter/lan2wan etc/firewallo/filter/fw2wan
start; sleep .3; stato spento; grep -c sdwan chiamate > spento.n; lan > spento.lan; ctl --json sdwan > spento.json
no sdwan failover; no sdwan add 1a w0; no sdwan add a l0; no sdwan add a w0 via fd00::1; no sdwan add a w0 via 10.1.0.1/24; no sdwan add a w0 check 1.1.1.1,x; no sdwan add 'a;id' w0; no sdwan add a; no sdwan del a; no sdwan pippo; cmp $F "$OLDF" && echo intatto > intatto
ctl --json sdwan add fibra w0 comment "la principale" > add.json; no sdwan failover; no sdwan add fibra w1; no sdwan add altra w0; ctl sdwan add riserva w1 via 10.2.0.1 check 4.4.4.4 > /dev/null; ctl --json sdwan failover > acceso.json; ctl --json sdwan > attesa.json
ctl --json apply > apply.json; aspetta "fibra=up* riserva=up"; ctl rollback > /dev/null; sleep .6; stato tornato; cat chiamate > chiamate_tornato
ctl apply > /dev/null; ctl confirm > /dev/null; ctl --json status > nonsalvate.json; ctl save > /dev/null 2>&1; aspetta "fibra=up* riserva=up"; ctl --json sdwan > su.json; ctl --json status > su_status.json; cp chiamate chiamate_save
lan > su.lan; fw > su.fw
# chi arriva dalla riserva riceve la risposta dalla riserva, anche se internet passa dalla fibra: servizio del firewall e porta girata in LAN
dentro $BB python3 -I chiedi.py 10.2.0.2 22 4.4.4.4 > entra.fw; dentro $BB python3 -I chiedi.py 10.2.0.2 8080 4.4.4.4 > entra.lan; dentro $AA python3 -I chiedi.py 10.1.0.2 8080 4.4.4.4 > entra.a
mkfifo righe; dentro $L python3 -I chiedi.py 9.9.9.9 lunga < righe > lunga & exec 5> righe; echo prima >&5; sleep .3
# la fibra non risponde più, ma il cavo è su
s=$(date +%s%N); muto $AA; aspetta "fibra=down riserva=up*"; echo "$(( ($(date +%s%N)-s)/1000000 ))" > ms; lan > giu.lan; fw > giu.fw; ctl --json status > giu_status.json; conntrack -L -m 16777216/251658240 2>/dev/null | grep -c 9.9.9.9 > giu.ct
echo dopo >&5; sleep .3; exec 5>&-; ip -4 route show default > giu.default
exec 6> >(dentro $L python3 -I chiedi.py 9.9.9.9 lunga > lunga2); echo prima >&6; sleep .3
parla $AA; sleep .5; ctl --json sdwan > subito.json; aspetta "fibra=up* riserva=up"; lan > ripresa.lan; echo dopo >&6; sleep .3; exec 6>&-
# cavo staccato: subito
ip link set w0 down; aspetta "fibra=down riserva=up*"; lan > cavo.lan; muto $BB; aspetta "fibra=down riserva=down*"; lan > tutte.lan; ctl --json status > tutte_status.json
parla $BB; ip link set w0 up; ip route add default via 10.1.0.1 proto dhcp; aspetta "fibra=up* riserva=up"; lan > cavo_su.lan
# riavvio della macchina: regole salvate e servizio
kill $(cat pid); sleep .3; for i in $(ip -4 rule show | sed -nE 's/^(71..):.*/\1/p'); do ip -4 rule del pref $i; done; ip -4 route flush proto 71; for i in 7100 7101 7102; do ip -4 route flush table $i 2>/dev/null; done
nft flush ruleset; rm -rf run/firewallo; mkdir -p run; bash usr/libexec/firewallo/firewallo-boot; systemctl start --no-block firewallo-sdwan.service; aspetta "fibra=up* riserva=up"; lan > avvio.lan; dentro $BB python3 -I chiedi.py 10.2.0.2 8080 4.4.4.4 >> avvio.lan
# la riserva diventa la principale, poi una riga sbagliata, poi una linea sola, poi spento
no sdwan move riserva 3; no sdwan move boh 1; ctl sdwan move riserva 1 > /dev/null; ctl apply > /dev/null; ctl confirm > /dev/null; aspetta "riserva=up* fibra=up"; lan > scambio.lan; cp run/firewallo/sdwan scambio.run; cat $F > scambio.file
ctl sdwan edit fibra w0 via 10.1.0.1 check 9.9.9.9 comment nuova > /dev/null; echo 'storta l0' >> $F; ctl --json apply > storta.json; ctl --json sdwan > storta_elenco.json; ctl sdwan del storta > /dev/null; ctl rollback > /dev/null
echo 'x w0' > n; no write lines $(md5sum < $F | cut -d' ' -f1) $(echo 'x l0' | base64 -w0); ctl --json write lines $(md5sum < $F | cut -d' ' -f1) $(base64 -w0 $F) > write.json
ctl sdwan off > /dev/null; ctl apply > /dev/null; ctl confirm > /dev/null; sleep .8; stato fine; lan > fine.lan; ctl save > /dev/null 2>&1; [ -e var/lib/firewallo/sdwan ]; echo $? > fine.rc; kill -0 $(cat pid) 2>/dev/null; echo $? >> fine.rc
kill $(jobs -p) $(cat pid) 2> /dev/null
A
( cd "$C" && OLDF=$REPO/etc/firewallo/route/lines timeout -k 3 100 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
json() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not ($2))" "$C/$1"; }
e() { check "$1" grep -qx "$3" "$C/$2"; }
check "spento di fabbrica: nessuna regola, nessun servizio" bash -c "grep -qx 0 '$C/spento.n' && ! grep -qi 'sdwan\|^71' '$C/spento' && grep -q '\"mode\":\"off\"' '$C/spento.json'"
check "comandi sbagliati: rifiutati, file intatto" bash -c "[ \"\$(head -10 '$C/no.rc' | tr -d '\n')\" = 1222222212 ] && [ -s '$C/intatto' ]"
check "una linea sola, nome o interfaccia già usati: rifiutati" bash -c "[ \"\$(sed -n 11,13p '$C/no.rc' | tr -d '\n')\" = 111 ]"
check "prima di apply: scritte ma non caricate" json attesa.json 'd["mode"]=="failover" and not d["loaded"] and [(l["name"],l["via"],l["check"],l["loaded"]) for l in d["lines"]]==[("fibra","",["1.1.1.1","8.8.8.8"],False),("riserva","10.2.0.1",["4.4.4.4"],False)] and d["lines"][0]["comment"]=="la principale"'
check "ogni attesa è arrivata allo stato giusto" test ! -e "$C/attese"
[ ! -e "$C/attese" ] || cat "$C/attese"
check "apply: niente saltato" json apply.json 'd["ok"] and d["skipped"]==[]'
check "rollback: tutto come prima, servizio fermo" bash -c "cmp '$C/spento' '$C/tornato' && grep -q '^stop firewallo-sdwan' '$C/chiamate_tornato'"
check "status: dice che non sono salvate, dopo save no" bash -c "grep -q 'SD-WAN' '$C/nonsalvate.json' && ! grep -q 'SD-WAN\|firewallo-sdwan' '$C/su_status.json' && grep -q 'enable firewallo-sdwan.service' '$C/chiamate_save'"
check "stato delle linee: tempo di risposta, quale è in uso" json su.json 'd["running"] and [(l["state"],l["active"],l["ms"]>=0,l["since"]>1e9) for l in d["lines"]]==[("up",True,True,True),("up",False,True,True)]'
e "tutte e due su: la LAN esce dalla prima, con il suo indirizzo" su.lan 'A 10.1.0.2'
e "tutte e due su: anche il firewall" su.fw 'A 10.1.0.2'
e "entra dalla riserva verso il firewall: la risposta torna dalla riserva" entra.fw 'FW 4.4.4.4'
e "entra dalla riserva verso un server interno" entra.lan 'LAN 4.4.4.4'
e "entra dalla principale verso un server interno" entra.a 'LAN 4.4.4.4'
e "la prima non risponde: la LAN passa alla riserva" giu.lan 'B 10.2.0.2'
e "la prima non risponde: anche il firewall" giu.fw 'B 10.2.0.2'
check "connessioni della linea caduta chiuse" bash -c "grep -qx 0 '$C/giu.ct' && grep -qx 'prima A 10.1.0.2' '$C/lunga' && grep -qx 'dopo chiusa' '$C/lunga'"
e "la rotta di default del sistema non cambia" giu.default 'default via 10.1.0.1 dev w0 proto dhcp *'
check "status: linea giù e internet dalla riserva" json giu_status.json 'any(m["level"]=="error" and "fibra" in m["text"] for m in d["messages"]) and any(m["level"]=="warning" and "riserva" in m["text"] for m in d["messages"])'
check "la prima torna: non subito" json subito.json 'd["lines"][1]["active"]'
e "la prima torna: le connessioni nuove la usano" ripresa.lan 'A 10.1.0.2'
check "la prima torna: chi era sulla riserva ci resta" bash -c "grep -qx 'prima B 10.2.0.2' '$C/lunga2' && grep -qx 'dopo B 10.2.0.2' '$C/lunga2'"
e "cavo staccato: riserva" cavo.lan 'B 10.2.0.2'
e "tutte giù: si resta sull'unica con una rotta" tutte.lan 'niente'
check "tutte giù: status le elenca" json tutte_status.json 'any(m["level"]=="error" and "fibra, riserva" in m["text"] for m in d["messages"])'
e "cavo riattaccato: di nuovo la prima" cavo_su.lan 'A 10.1.0.2'
check "avvio della macchina: linee e risposte dalla linea giusta" bash -c "[ \"\$(paste -sd' ' '$C/avvio.lan')\" = 'A 10.1.0.2 LAN 4.4.4.4' ]"
check "move: la riserva diventa la prima, i numeri interni restano" bash -c "grep -qx 'B 10.2.0.2' '$C/scambio.lan' && [ \"\$(cut -d'|' -f1,2 '$C/scambio.run' | paste -sd' ')\" = '2|riserva 1|fibra' ] && [ \$(grep -c '^#' '$C/scambio.file') = \$(grep -c '^#' '$REPO/etc/firewallo/route/lines') ]"
check "riga sbagliata a mano: saltata e detta, le altre vanno" bash -c "grep -q 'WRONG LINE SKIPPED: storta l0' '$C/storta.json' && grep -q '\"error\":\"l0 is not in WANIF\"' '$C/storta_elenco.json'"
check "write lines: scrive, e rifiuta una riga sbagliata" bash -c "[ \"\$(tail -3 '$C/no.rc' | tr -d '\n')\" = 211 ] && grep -q '\"ok\":true' '$C/write.json'"
check "off: tutto come prima, servizio fermo, niente al boot" bash -c "cmp '$C/spento' '$C/fine' && [ \"\$(tr -d '\n' < '$C/fine.rc')\" = 11 ] && grep -qx 'A 10.1.0.2' '$C/fine.lan'"
echo "== SD-WAN: profili e regole"
prepare sdwan2; D=$W/sdwan2; mkdir -p "$D/run/firewallo" "$D/var/lib/firewallo/geo/4" "$D/var/lib/firewallo/geo/6"; cp -r "$C/bin" "$C/server.py" "$C/chiedi.py" "$D/"; sed -i "s|$C|$D|g" "$D"/bin/*
for i in WANIF:"w0 w1" LANIF:l0 DMZIF:d0 VPNIF: LANRANGE:10.3.0.0/16; do set_conf sdwan2 ${i%%:*} "${i#*:}"; done; echo 'GEOIP="yes"' >> "$D/etc/firewallo/firewallo.conf"
echo 9.9.9.0-9.9.9.255 > "$D/var/lib/firewallo/geo/4/US"; date +%Y-%m > "$D/var/lib/firewallo/geo/month"
# ping finto: i tempi delle 5 risposte li dice il file m1 (fibra) o m2 (riserva), - è un pacchetto perso
cat > "$D/bin/ping" <<A
#!/bin/bash
[ "\$1" != -h ] || { echo "  -m <mark>"; exit; }
while [ \$# -gt 0 ]; do [ "\$1" != -m ] || m=\$(( \$2 >> 24 )); shift; done
for t in \$(cat $D/m\$m); do [ \$t = - ] || echo "64 bytes from x: icmp_seq=1 ttl=60 time=\$t ms"; done
A
chmod +x "$D/bin/ping"
cat > "$D/tanti.py" <<'P'
# 60 indirizzi della LAN, una connessione ciascuno: quante escono da A e quante da B
import socket, collections, concurrent.futures as f
def uno(i):
    try:
        s = socket.socket(); s.settimeout(2); s.bind(("10.3.1.%d" % i, 0)); s.connect(("4.4.4.4", 80)); s.sendall(b"x"); return s.recv(50).decode()[0]
    except OSError: return "-"
c = collections.Counter(f.ThreadPoolExecutor(10).map(uno, range(1, 61))); print(c["A"], c["B"], c["-"])
P
{ sed '/^start; sleep .3; stato spento/,$d' "$C/prova.sh"; cat <<'A'; } > "$D/prova.sh"
dentro $AA python3 -I server.py A 81 & dentro $BB python3 -I server.py B 81 &
sed -i 's/^TCPPORT=.*/TCPPORT="80 81"/' etc/firewallo/filter/lan2wan; R=etc/firewallo/route/rules; P=etc/firewallo/route/profiles
dentro $L sh -c 'ip addr add 10.3.0.3/32 dev e; ip addr add 10.3.0.4/32 dev e; for i in $(seq 60); do ip addr add 10.3.1.$i/32 dev e; done'; ip route add 10.3.1.0/24 dev l0
da() { dentro $L python3 -I chiedi.py 9.9.9.9 $1 10.3.0.$2 | cut -c1; } # porta ultimo-numero: A, B o n
usa() { local i u; for i in {1..40}; do u=$(ctl --json sdwan profile | python3 -I -c 'import json,sys; print(" ".join(p["name"]+"="+"+".join(p["using"]) for p in json.load(sys.stdin)["profiles"]))'); [ "$u" = "$1" ] && return; sleep .2; done; echo "mai: $1, ma: $u" >> attese; }
misura() { local i u; for i in {1..60}; do u=$(ctl --json sdwan | python3 -I -c 'import json,sys; print(" ".join("%g/%g" % (l["jitter"], l["loss"]) for l in json.load(sys.stdin)["lines"]))'); [ "$u" = "$1" ] && return; sleep .2; done; echo "mai misura $1, ma: $u" >> attese; }
m() { echo "$1" > m1; echo "$2" > m2; }
m "10 10 10 10 10" "20 40 20 40 20"
no sdwan rule add fibra; ctl sdwan add fibra w0 > /dev/null; ctl sdwan add riserva w1 via 10.2.0.1 > /dev/null; ctl sdwan failover > /dev/null; ctl apply > /dev/null; ctl confirm > /dev/null; stato senza; cp $P p0; cp $R r0
no sdwan profile add voce boh fibra; no sdwan profile add voce jitter fibra,altra; no sdwan profile add fibra jitter fibra; no sdwan profile add voce jitter fibra:2; no sdwan profile add voce balance fibra:0; no sdwan profile add voce jitter fibra max-jitter; no sdwan profile add voce loss fibra max-loss 101; no sdwan profile add 'v;id' loss fibra; no sdwan profile del voce
no sdwan rule add boh; no sdwan rule add fibra in wan; no sdwan rule add fibra in w1; no sdwan rule add fibra from fd00::1; no sdwan rule add fibra tcp 70000; no sdwan rule add fibra tcp 80 udp 80; no sdwan rule add fibra dscp 64; no sdwan rule add fibra pippo; no sdwan rule del 1; no sdwan rule add fibra from 10.0.0.0/8 to geo:ZZ; no sdwan rule add fibra to '1.1.1.1;id'
cmp $P p0 && cmp $R r0 && echo si > intatti
ctl --json sdwan profile add voce jitter fibra,riserva max-latency 150 max-jitter 60 comment "telefoni" > padd.json; ctl sdwan profile add prima first fibra,riserva max-loss 10 > /dev/null; ctl sdwan profile add web balance fibra:3,riserva:1 > /dev/null
ctl --json sdwan rule add voce in lan tcp 81 comment "chiamate" > radd.json; ctl sdwan rule add riserva from 10.3.0.3 only > /dev/null; ctl sdwan rule add prima from 10.3.0.4,10.3.0.5 > /dev/null; ctl sdwan rule add web in l0 to 4.4.4.4 > /dev/null; ctl sdwan rule add riserva to geo:US tcp 443 dscp 46 > /dev/null
no sdwan profile add web first fibra; no sdwan del fibra; no sdwan profile del voce; no sdwan rule del 9; no sdwan rule move 1 9
ctl --json apply > apply.json; usa "voce=fibra prima=fibra web=fibra+riserva"; echo "$(da 81 2)$(da 80 2)$(da 80 3)$(da 80 4)" > t1
dentro $L python3 -I tanti.py > bilancio; ctl --json sdwan > linee.json; ctl --json sdwan rule > regole.json; ctl --json sdwan profile > profili.json; ctl sdwan rule > regole.txt; ctl rollback > /dev/null; sleep .5; stato tornato
ctl apply > /dev/null; ctl confirm > /dev/null; ctl save > /dev/null 2>&1; ctl --json status > salvata.json
# la fibra ha più jitter della riserva: cambia solo chi usa il profilo voce
m "10 60 10 60 10" "20 40 20 40 20"; usa "voce=riserva prima=fibra web=fibra+riserva"; echo "$(da 81 2)$(da 80 2)$(da 80 3)$(da 80 4)" > t2
# quasi uguali: non si cambia per così poco; poi la fibra è molto meglio
m "10 29 10 29 10" "20 40 20 40 20"; misura "19/0 20/0"; ctl --json sdwan > quasi.json; usa "voce=riserva prima=fibra web=fibra+riserva"; m "10 10 10 10 10" "20 40 20 40 20"; usa "voce=fibra prima=fibra web=fibra+riserva"
# latenza oltre il limite sulla fibra: va bene il jitter ma non la latenza
m "200 200 200 200 200" "20 40 20 40 20"; usa "voce=riserva prima=fibra web=fibra+riserva"
# fuori dai limiti tutte e due: si usa la migliore, e status lo dice
m "10 90 10 90 10" "20 90 20 90 20"; usa "voce=riserva prima=fibra web=fibra+riserva"; misura "80/0 70/0"; ctl --json status > fuori.json
# pacchetti persi: chi ha il limite sulle perdite cambia, la linea è ancora su e gli altri restano
m "10 - 10 - 10" "20 20 20 20 20"; misura "0/40 0/0"; usa "voce=riserva prima=riserva web=fibra+riserva"; echo "$(da 80 2)$(da 80 4)" > t3; ctl --json sdwan > perde.json
# riserva giù: con "only" si rifiuta, gli altri vanno sulla fibra
m "10 10 10 10 10" "- - - - -"; usa "voce=fibra prima=fibra web=fibra"; echo "$(da 81 2)$(da 80 2)$(da 80 3)$(da 80 4)" > t4; ip -4 route show table all | grep '^unreachable default' > rifiuta; dentro $L python3 -I tanti.py > bilancio2
m "10 10 10 10 10" "20 20 20 20 20"; usa "voce=fibra prima=fibra web=fibra+riserva"; da 80 3 > t5
# un paese, davanti a tutte le altre; poi tolta
ctl sdwan rule edit 5 riserva to geo:US > /dev/null; ctl --json sdwan rule move 5 1 > sposta.json; cat $R > spostate; ctl apply > /dev/null; ctl confirm > /dev/null; sleep .6; echo "$(da 81 2)$(da 80 2)" > t6; nft -t list table ip mangle > paese; ctl geo off > /dev/null; start; ctl geo on > /dev/null; da 80 2 > t7; ctl sdwan rule del 1 > /dev/null; ctl --json sdwan rule > tolta.json
# riavvio della macchina
kill $(cat pid); sleep .3; for i in $(ip -4 rule show | sed -nE 's/^(71..):.*/\1/p'); do ip -4 rule del pref $i; ip -4 route flush table $i 2>/dev/null; done
nft flush ruleset; rm -rf run/firewallo; mkdir -p run; bash usr/libexec/firewallo/firewallo-boot; systemctl start --no-block firewallo-sdwan.service; aspetta "fibra=up* riserva=up"; sleep .5; echo "$(da 81 2)$(da 80 2)$(da 80 3)$(da 80 4)" > t8
# riga sbagliata a mano, write, wizard
echo 'fantasma in lan' >> $R; ctl --json apply > storta.json; ctl --json sdwan rule > storta_elenco.json; ctl rollback > /dev/null; ctl sdwan rule del 5 > /dev/null
no write rules $(md5sum < $R | cut -d' ' -f1) $(echo 'boh in lan' | base64 -w0); no write lines $(md5sum < $F | cut -d' ' -f1) $(echo 'fibra w0' | base64 -w0); ctl --json write rules $(md5sum < $R | cut -d' ' -f1) $(echo 'voce udp 5060' | base64 -w0) > write.json
printf '#!/bin/bash\nexec %s/usr/sbin/firewallo-ctl "$@"\n' "$PWD" > bin/firewallo-ctl; chmod +x bin/firewallo-ctl; G="bash usr/share/firewallo/bin/wiz/magic_sdwan.sh"
$G profile <<< $'video\n3\n\n150\n30\n\nriunioni\n' > wiz.out 2>&1; $G rule <<< $'4\n2\n10.3.0.0/24\n2\nUS\n3\n2\n\n' >> wiz.out 2>&1; cat $P $R | grep -v '^#' > wiz
# il menù sdwan: linee, regola tolta e ordine, spegne; senza conferma non si attiva niente
sdmenu() { ( . usr/share/firewallo/lib/wiz.lib; . usr/share/firewallo/lib/firewallo.lib; . usr/share/firewallo/lib/menu.lib; DIRBIN=usr/share/firewallo/bin; sdwan ) 2>&1; }
cp etc/firewallo/firewallo.conf conf_m; sed -i 's/^WANIF=.*/WANIF="w0 w1 ens77 ppp7"/' etc/firewallo/firewallo.conf
cp $F lines_m; cp $R rules_m; cp $P prof_m
echo 'riserva in lan from 10.3.0.7 to geo:!IT tcp 80,443 only # cassa' >> $R; grep -c '^[^#]' $R > righe_m
sdmenu <<< $'1\n1\nterza\n1\n10.7.0.1\nn\n3\n3\n1\nn\n5\n2\n4\n\n\n' > menu_sd; grep -v '^#' $F > menu_linee
sdmenu <<< $'2\n2\n1\nn\n4\n3\n1\nprova\n1\n\n\n\n\n\nn\n\n\n' > menu_sd2; grep -c '^[^#]' $R >> righe_m; grep -c '^prova first' $P >> righe_m
cp lines_m $F; cp rules_m $R; cp prof_m $P; cp conf_m etc/firewallo/firewallo.conf
ctl sdwan off > /dev/null; start; sleep .8; { ip -4 rule show; ip -4 route show table all | grep '^default\|^unreach'; nft list ruleset | grep -i sdwan; } > fine
kill $(jobs -p) $(cat pid) 2> /dev/null
A
( cd "$D" && OLDF=$REPO/etc/firewallo/route/lines timeout -k 3 100 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$D/out" 2>&1
C=$D
check "menù sdwan: aggiunge una linea e la mette prima" bash -c "[ \"\$(head -1 '$C/menu_linee' | cut -d' ' -f1-4)\" = 'terza ens77 via 10.7.0.1' ] || { cat '$C/menu_linee' '$C/menu_sd'; false; }"
check "menù sdwan: stato e regole a parole" bash -c "grep -qE 'fibra +w0 +(funziona|works)' '$C/menu_sd' && grep -qE 'riserva: (da|from) LAN, .* 10.3.0.7, .* (tutti tranne Italia|everybody but Italy), tcp 80,443, .*\(cassa\)' '$C/menu_sd' || { cat '$C/menu_sd'; false; }"
check "menù sdwan: toglie una regola, aggiunge un profilo" bash -c "[ \"\$(paste -sd' ' '$C/righe_m')\" = '3 2 1' ] || { cat '$C/righe_m' '$C/menu_sd2'; false; }"
check "profili: ogni attesa è arrivata allo stato giusto" test ! -e "$C/attese"
[ ! -e "$C/attese" ] || cat "$C/attese"
check "profili e regole sbagliati: rifiutati, file intatti" bash -c "[ \"\$(head -21 '$C/no.rc' | tr -d '\n')\" = 222222222122222222112 ] && [ -s '$C/intatti' ]"
check "nome già usato, linea o profilo che servono ancora: rifiutati" bash -c "[ \"\$(sed -n 22,26p '$C/no.rc' | tr -d '\n')\" = 11112 ]"
check "apply: niente saltato" json apply.json 'd["ok"] and d["skipped"]==[]'
e "voce sulla fibra, chi ha la sua linea sulla riserva, il resto sulla principale" t1 AABA
check "bilanciamento 3 a 1: tutte rispondono, di più sulla fibra" python3 -I -c 'import sys; a,b,n=map(int,open(sys.argv[1]).read().split()); sys.exit(not (n==0 and b>=5 and a>b+10))' "$C/bilancio"
check "misure: latenza, jitter e perdite di ogni linea" json linee.json '[(l["ms"],l["jitter"],l["loss"]) for l in d["lines"]]==[(10,0,0),(28,20,0)]'
check "regole: campi, linea in uso e connessioni contate" json regole.json '[(r["target"],r["using"],r["only"],r["loaded"]) for r in d["rules"]]==[("voce",["fibra"],False,True),("riserva",["riserva"],True,True),("prima",["fibra"],False,True),("web",["fibra","riserva"],False,True),("riserva",["riserva"],False,True)] and [r["connections"] for r in d["rules"]]==[1,1,1,60,0] and d["rules"][4]["to"]=="geo:US" and d["rules"][4]["dscp"]==46 and d["rules"][0]["comment"]=="chiamate"'
check "profili: limiti, pesi e linee in uso" json profili.json '[(p["how"],p["max_latency"],p["max_jitter"],p["max_loss"]) for p in d["profiles"]]==[("jitter",150,60,None),("first",None,None,10),("balance",None,None,None)] and [l["weight"] for l in d["profiles"][2]["lines"]]==[3,1] and all(p["loaded"] for p in d["profiles"])'
check "rollback: tolti profili e regole" cmp "$C/senza" "$C/tornato"
check "salvate: status non vede differenze" bash -c "grep -q '\"saved\":true' '$C/salvata.json'"
e "jitter peggiore sulla fibra: cambia solo la voce" t2 BABA
check "jitter quasi uguale, anche un po' migliore: non si cambia" json quasi.json '19<=d["lines"][0]["jitter"]<=20'
check "tutte fuori dai limiti: status lo dice" json fuori.json 'any(m["level"]=="warning" and "voce" in m["text"] and "prima" not in m["text"] for m in d["messages"])'
e "pacchetti persi oltre il limite: cambia solo chi ha quel limite" t3 AB
check "pacchetti persi: la linea resta su" json perde.json 'd["lines"][0]["state"]=="up" and d["lines"][0]["active"] and d["lines"][0]["loss"]==40'
e "riserva giù: con only si rifiuta, gli altri sulla fibra" t4 AAnA
check "riserva giù: rotta di rifiuto, bilanciamento tutto sulla fibra" bash -c "[ \$(wc -l < '$C/rifiuta') = 1 ] && grep -qx '60 0 0' '$C/bilancio2'"
e "riserva tornata: anche only funziona di nuovo" t5 B
e "un paese come destinazione, davanti alle altre" t6 BB
check "move: la regola è la prima, i commenti del file restano" bash -c "[ \"\$(grep -v '^#' '$C/spostate' | head -1)\" = 'riserva to geo:US' ] && [ \$(grep -c '^#' '$C/spostate') = \$(grep -c '^#' '$REPO/etc/firewallo/route/rules') ] && grep -q 'set geo4_US' '$C/paese'"
e "GeoIP spento: quella regola non vale" t7 A
check "del: restano le altre, da caricare quelle con un altro numero" json tolta.json '[r["target"] for r in d["rules"]]==["voce","riserva","prima","web"]'
e "avvio della macchina: profili e regole salvati" t8 AABA
check "riga sbagliata a mano: saltata e detta" bash -c "grep -q 'fantasma in lan: there is no profile' '$C/storta.json' && grep -q '\"error\":\"there is no profile or line called' '$C/storta_elenco.json'"
check "write: rifiuta una regola sbagliata e una linea tolta ma usata" bash -c "[ \"\$(tail -2 '$C/no.rc' | tr -d '\n')\" = 11 ] && grep -q '\"ok\":true' '$C/write.json'"
check "wizard: profilo con i limiti e regola con il paese" bash -c "grep -qx 'video jitter fibra,riserva max-latency 150 max-jitter 30 # riunioni' '$C/wiz' && grep -qx 'video in lan from 10.3.0.0/24 to geo:US udp 5060,10000:20000 only' '$C/wiz'"
check "off: niente resta" bash -c "! grep -qE '^71|unreachable|sdwan|SDWAN' '$C/fine'"

echo "== SD-WAN: linea scelta nelle regole del firewall"
prepare sdwan3; D=$W/sdwan3; mkdir -p "$D/run/firewallo" "$D/var/lib/firewallo/geo/4" "$D/var/lib/firewallo/geo/6"; cp -r "$W/sdwan2/bin" "$W/sdwan/server.py" "$W/sdwan/chiedi.py" "$D/"; sed -i "s|$W/sdwan2|$D|g; s|$W/sdwan/|$D/|g" "$D"/bin/*
for i in WANIF:"w0 w1" LANIF:l0 DMZIF:d0 VPNIF: LANRANGE:10.3.0.0/16; do set_conf sdwan3 ${i%%:*} "${i#*:}"; done; echo 'GEOIP="yes"' >> "$D/etc/firewallo/firewallo.conf"
echo 9.9.9.0-9.9.9.255 > "$D/var/lib/firewallo/geo/4/US"; date +%Y-%m > "$D/var/lib/firewallo/geo/month"
{ sed '/^start; sleep .3; stato spento/,$d' "$W/sdwan/prova.sh"; cat <<'A'; } > "$D/prova.sh"
dentro $AA python3 -I server.py A 81 & dentro $BB python3 -I server.py B 81 &
# una DMZ: chi ci va non deve cambiare strada
unshare -n sleep 100 & DD=$!; sleep .2; ip link add d0 type veth peer name e netns $DD; ip addr add 10.4.0.1/24 dev d0; ip link set d0 up
dentro $DD sh -c 'ip link set lo up; ip addr add 10.4.0.2/24 dev e; ip link set e up; ip route add default via 10.4.0.1'; dentro $DD python3 -I server.py D 81 &
sed -i 's/^TCPPORT=.*/TCPPORT="81"/' etc/firewallo/filter/lan2dmz
dentro $L sh -c 'ip addr add 10.3.0.3/32 dev e; ip addr add 10.3.0.4/32 dev e'
da() { dentro $L python3 -I chiedi.py ${3:-9.9.9.9} $1 10.3.0.$2 | cut -c1; } # porta ultimo-numero [indirizzo]: A, B, D o n
giro() { echo "$(da 81 2)$(da 81 3)$(da 80 2)$(da 80 4)$(da 81 2 10.4.0.2)" > "$1"; }
vai() { ctl --json apply > apply.json; ctl confirm > /dev/null; sleep .6; }
Z=etc/firewallo/filter/lan2wan; echo "10 10 10 10 10" > m1; cp m1 m2
no add lan2wan tcp 81 sdwan riserva
ctl sdwan add fibra w0 > /dev/null; ctl sdwan add riserva w1 via 10.2.0.1 > /dev/null; ctl sdwan failover > /dev/null; ctl sdwan rule add riserva from 10.3.0.4 > /dev/null
vai; aspetta "fibra=up* riserva=up"; giro t0; nft list table ip mangle > senza; cp $Z z0
no add lan2wan tcp 81 sdwan boh; no add lan2wan tcp 81 sdwan riserva drop; no add wan2lan tcp 81 sdwan riserva; no add lan2wan tcp 81 from fd00::1 sdwan riserva; no add lan2wan tcp 81 sdwan; no add lan2wan tcp 81 ips forse
no add lan2wan rule 'oifname "w0" tcp dport 81 sdwan riserva accept'; no add lan2wan rule 'tcp dport 81 sdwan riserva jump stato'; no add lan2wan rule 'tcp dport 81 sdwan ris;erva accept'; no add lan2wan rule 'tcp dport 81 ips on drop'; no add lan2wan rule 'tcp dport 81 ips on ips off accept'
cmp $Z z0 && echo si > intatto
# la prima che corrisponde vince: .3 si ferma alla prima, senza linea; .4 ha una regola SD-WAN, ma sulla 80 conta quella del firewall
ctl add lan2wan tcp 81 from 10.3.0.3 comment "ips on sdwan riserva" > /dev/null; ctl --json add lan2wan tcp 81 sdwan riserva log comment "voce" > add.json; ctl add lan2wan tcp 80 from 10.3.0.4 sdwan fibra > /dev/null
ctl add lan2wan rule 'ip6 saddr fd00::1 tcp dport 82 accept' > /dev/null; ctl add lan2wan rule 'limit rate 5/second udp dport 99 log prefix "x " flags all counter accept' > /dev/null; ctl move lan2wan 5 1 > /dev/null; ctl move lan2wan 5 1 > /dev/null
vai; cp apply.json apply1.json; giro t1; nft list table ip mangle > mangle; nft list chain inet filter lan2wan > filtro; ctl --json sdwan > sdwan.json
ctl save > /dev/null 2>&1; ctl --json status > salvata.json
# un'altra linea non si può togliere finché una regola la usa
ctl sdwan rule del 1 > /dev/null; ctl sdwan add terza w9 > /dev/null 2>&1; no sdwan del riserva
# un paese, un profilo e only
ctl sdwan profile add voce first riserva,fibra > /dev/null; ctl edit lan2wan 4 tcp 81 to geo:US sdwan voce only > /dev/null; no sdwan profile del voce; ctl edit lan2wan 5 tcp 80 from 10.3.0.4 sdwan riserva only > /dev/null
vai; cp apply.json apply2.json; giro t2; nft -t list table ip mangle > paese
# riserva giù: only rifiuta, il profilo passa alla fibra
echo "- - - - -" > m2; aspetta "fibra=up* riserva=down"; sleep .5; giro t3; echo "10 10 10 10 10" > m2; aspetta "fibra=up* riserva=up"
# avvio della macchina con quelle salvate all'inizio
kill $(cat pid); sleep .3; for i in $(ip -4 rule show | sed -nE 's/^(71..):.*/\1/p'); do ip -4 rule del pref $i; ip -4 route flush table $i 2>/dev/null; done
nft flush ruleset; rm -rf run/firewallo; mkdir -p run; bash usr/libexec/firewallo/firewallo-boot; systemctl start --no-block firewallo-sdwan.service; aspetta "fibra=up* riserva=up"; sleep .5; giro t4
# nome sbagliato a mano: la regola vale senza linea, con only non vale
sed -i 's/sdwan voce only/sdwan fantasma/; s/sdwan riserva only/sdwan fantasma only/; s/TCPPORT=.*/TCPPORT=""/' $Z; vai; cp apply.json storta.json; giro t5
ctl sdwan off > /dev/null; sed -i 's/sdwan fantasma/sdwan riserva/' $Z; start; sleep .8; giro t6; nft list ruleset | grep -v 'comment "ips on' | grep -i 'sdwan' > fine
kill $(jobs -p) $(cat pid) 2> /dev/null
A
( cd "$D" && OLDF=$REPO/etc/firewallo/route/lines timeout -k 3 100 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$D/out" 2>&1
C=$D
check "ogni attesa è arrivata allo stato giusto" test ! -e "$C/attese"
[ ! -e "$C/attese" ] || cat "$C/attese"
check "scelte sbagliate: rifiutate, file intatto" bash -c "[ \"\$(tr -d '\n' < '$C/no.rc')\" = 11221221122111 ] && [ -s '$C/intatto' ] || { tr '\n' ' ' < '$C/no.rc'; cat '$C/no.out'; false; } >&2"
e "senza scelte: la principale, e le regole SD-WAN (la 81 è chiusa)" t0 nnABD
check "senza scelte: niente in più" bash -c "! grep -q 'sdwan_lan2wan' '$C/senza'"
e "la linea della regola, la prima che corrisponde vince, la DMZ non cambia strada" t1 BAAAD
check "apply: niente saltato" json apply1.json 'd["ok"] and d["skipped"]==[]'
check "scritta nel file come si legge" json add.json 'd["text"]=="tcp dport 81 sdwan riserva log prefix \"lan2wan : voce \" counter accept comment \"voce\""'
check "nel filtro la parola non resta, il commento sì" bash -c "! grep -q 'sdwan riserva l' '$C/filtro' && grep -q 'comment \"ips on sdwan riserva\"' '$C/filtro'"
check "in mangle: IPv6 e limiti saltati, la fine senza linea non serve" bash -c "[ \$(sed -n '/chain sdwan_lan2wan/,/}/p' '$C/mangle' | grep -c dport) = 3 ]"
check "sdwan: conta le regole che scelgono" json sdwan.json 'd["rules"]==2'
check "salvata: status non vede differenze" bash -c "grep -q '\"saved\":true' '$C/salvata.json'"
e "paese, profilo e only" t2 BAABD
check "paese: il suo elenco anche in mangle, niente saltato" bash -c "grep -q 'set geo4_US' '$C/paese' && grep -q '\"skipped\":\[\]' '$C/apply2.json'"
e "linea giù: only rifiuta, il profilo passa all'altra" t3 AAAnD
e "avvio della macchina: le scelte salvate" t4 BAAAD
check "nome sbagliato a mano: detto" bash -c "[ \$(grep -o 'fantasma' '$C/storta.json' | wc -l) -ge 2 ]"
e "nome sbagliato a mano: vale senza linea, con only non vale" t5 AAnnD
e "SD-WAN spento: le regole valgono, la linea è quella di sempre" t6 AAnAD
check "SD-WAN spento: niente resta" bash -c "[ ! -s '$C/fine' ] || { cat '$C/fine'; false; } >&2"
fi

# ---------- Paesi ----------
echo "== Regole per paese"
# La rete WAN w1 ha un indirizzo "italiano", uno "russo" e uno "francese"; il file scaricato è finto
prepare geo; C=$W/geo; mkdir -p "$C/bin" "$C/var/lib/firewallo" "$C/run"; set_conf geo WANIF w0; set_conf geo LANIF l0; set_conf geo DMZIF d0; set_conf geo VPNIF ""
printf '#!/bin/bash\nexit 0\n' > "$C/bin/systemd-run"
printf '#!/bin/bash\necho "$*" >> %s/chiamate\n[ "$1" != is-enabled ] || [ -e %s/acceso ]\n' "$C" "$C" > "$C/bin/systemctl"
cat > "$C/bin/curl" <<A
#!/bin/bash
[ ! -e $C/rete_giu ] || { echo "curl: network down"; exit 6; }
while [ \$# -gt 0 ]; do [ "\$1" != -o ] || o=\$2; u=\$1; shift; done; echo "\$u" >> $C/scaricati; gzip -c $C/elenco.csv > "\$o"
A
printf '#!/bin/bash\nexec %s/usr/sbin/firewallo-ctl "$@"\n' "$C" > "$C/bin/firewallo-ctl"
chmod +x "$C"/bin/*; : > "$C/chiamate"
printf '%s\n' '10.9.1.0,10.9.1.99,IT' '10.9.1.100,10.9.1.100,RU' '10.9.1.101,10.9.1.120,FR' '20.0.0.0,20.0.0.255,US' '0.0.0.0,0.0.0.255,ZZ' 'fd00:9:1::,fd00:9:1::ff,IT' 'fd00:9:1::100,fd00:9:1::1ff,RU' '1.2.3.4;id,1.2.3.5,CN' > "$C/elenco.csv"
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH" GEO_MIN=6
Z=etc/firewallo/filter/wan2fw
ctl() { usr/sbin/firewallo-ctl "$@"; }
no() { ctl "$@" >> no.out 2>&1; echo "$?" >> no.rc; }
start() { bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; }
unshare -n sleep 100 & P=$!; sleep .3; ip link set lo up
ip link add w0 type veth peer name w1 netns $P; ip addr add 10.9.1.200/24 dev w0; ip addr add fd00:9:1::fff/64 dev w0 nodad; ip link set w0 up
nsenter -t $P -n sh -c 'ip link set w1 up; for i in 1 100 101; do ip addr add 10.9.1.$i/24 dev w1; done; for i in 1 100; do ip addr add fd00:9:1::$i/64 dev w1 nodad; done'
cat > porte.py <<'P'
import socket, time
aperti = []
for f, h in ((socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")):
    for p in (22, 80, 443):
        s = socket.socket(f); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if f == socket.AF_INET6: s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        s.bind((h, p)); s.listen(50); aperti.append(s)
time.sleep(100)
P
cat > chiama.py <<'P'
import socket, concurrent.futures as c
S = {"IT": "10.9.1.1", "RU": "10.9.1.100", "FR": "10.9.1.101", "IT6": "fd00:9:1::1", "RU6": "fd00:9:1::100"}
def f(k):
    n, p = k; six = ":" in S[n]; s = socket.socket(socket.AF_INET6 if six else socket.AF_INET); s.settimeout(.7)
    try: s.bind((S[n], 0)); s.connect(("fd00:9:1::fff" if six else "10.9.1.200", p)); return "1"
    except OSError: return "0"
K = [(n, p) for p in (22, 80, 443) for n in S]
with c.ThreadPoolExecutor(20) as e: r = list(e.map(f, K))
print(" ".join("%d:%s" % (p, "".join(r[i*5:i*5+5])) for i, p in enumerate((22, 80, 443))))
P
python3 -I porte.py & sleep .5
chi() { nsenter -t $P -n python3 -I chiama.py > "$1"; } # porta:IT RU FR IT6 RU6
sed -i 's/^TCPPORT=.*/TCPPORT="80"/' $Z; cp $Z zona0
start; nft list ruleset > spento; grep -c geo chiamate > chiamate_spento; chi prima
cp etc/firewallo/firewallo.conf conf0; ctl geo accept wan2fw from IT tcp dport 22 > /dev/null 2>&1; echo $? > spento.rc; touch rete_giu; ctl geo on > /dev/null 2>&1; echo $? >> spento.rc; rm rete_giu; cmp conf0 etc/firewallo/firewallo.conf; echo $? >> spento.rc
ctl --json geo > spento.json; ctl --json geo on > on.json; ctl --json geo countries > paesi.json
no geo pippo; no geo block wan2fw; no geo block wan2boh from RU; no geo block wan2fw from RUS; no geo accept wan2fw from IT; no geo block wan2fw from 'IT;id'; no geo block wan2fw source 10.0.0.1; no geo block wan2fw from RU source 10.0.0.1 dest fd00::1
no geo block wan2fw from CN; cmp $Z zona0 && echo intatto > intatto
ctl --json geo accept wan2fw from it tcp dport 22 comment "ssh Italia" > accept.json
no geo block wan2fw from CN; no geo block wan2fw from XX
ctl --json geo block wan2fw from RU log > block.json; ctl geo accept wan2fw from '!RU,IT' dport 443 > /dev/null; ctl --json geo block wan2fw from FR source 10.9.1.101 dest 10.9.1.200 tcp dport 80 > block2.json
cat $Z > scritto; ctl --json list wan2fw > lista.json; ctl geo > elenco.out; ctl --json geo > geo.json
ctl --json apply > apply.json; chi dopo; nft list ruleset > acceso; cat chiamate > chiamate_acceso; wc -l < scaricati > quante
ctl confirm > /dev/null; ctl save > /dev/null 2>&1; ctl --json status > status.json; cp var/lib/firewallo/rules.nft salvate; ctl ruleset > ruleset.out
nft flush ruleset; bash usr/libexec/firewallo/firewallo-boot; chi avvio
# rollback: i set tornano pieni
ctl geo block wan2fw from IT > /dev/null; ctl apply > /dev/null; chi tutti_bloccati; ctl rollback > /dev/null; chi tornate; cp scritto $Z
# elenchi nuovi: l'indirizzo francese diventa russo, subito e senza apply; poi elenchi rovinati
echo 2000-01 > var/lib/firewallo/geo/month; sed -i 's/,FR$/,RU/' elenco.csv; cp elenco.csv buono; touch rete_giu; no geo update; rm rete_giu; echo 'x' > elenco.csv; no geo update; cp buono elenco.csv; chi vecchi
ctl geo auto; chi nuovi; cat var/lib/firewallo/geo/month > mese; date +%Y-%m >> mese; ls var/lib/firewallo/geo > resti; wc -l < scaricati > quante1; ctl geo auto; wc -l < scaricati > quante2
# spenta: le regole restano nel file ma non si caricano
ctl --json geo off > off.json; cp $Z zona_off; start; chi spenta; cp start.out spenta.out; ctl --json status > spenta_status.json; touch acceso; : > chiamate; start; cp chiamate chiamate_off; rm acceso; ctl geo on > /dev/null; start; chi riaccesa; cmp $Z zona_off; echo $? > spenta.rc
# i menù: paese cercato per nome, poi una porta aperta a un paese; da spenta la domanda non c'è
cp zona0 $Z; cp etc/firewallo/filter/lan2wan lan0; W="bash usr/share/firewallo/bin/wiz/magic_filter.sh"
$W wan2fw <<< $'2\nital\nIT\n1\n\n\n22\nACCEPT\nssh dal wizard\n' > wiz1 2>&1; $W lan2wan <<< $'10.9.3.0/24\n2\n\n3\nru\n53\ndrop\nfuori\n' > wiz2 2>&1
( . usr/share/firewallo/lib/wiz.lib; . usr/share/firewallo/lib/filter.lib; . usr/share/firewallo/lib/firewallo.lib; CATENA=wan2fw; geo_port udp <<< $'3\nRU\n51820\n\n'; echo "rc $?"; geo_port udp <<< '1'; echo "rc $?"; CATENA=lan2fw; geo_port udp <<< '2'; echo "rc $?" ) > porta 2>&1
ctl geo off > /dev/null; $W wan2fw <<< $'fd00::/64\n1\n1024:2000\n\n80\nreject\nsei\n' > wiz3 2>&1; ctl list wan2fw > wiz_lista; ctl list lan2wan >> wiz_lista; cp lan0 etc/firewallo/filter/lan2wan; ctl geo on > /dev/null
# NAT: la 443 va alla 80 solo dall'Italia, davanti a una regola per tutti verso la 22 (chiusa); poi avvio, elenchi nuovi, spento
Q=etc/firewallo/nat/firewallo.nat; cp $Q nat0; cp zona0 $Z; D="bash usr/share/firewallo/bin/wiz/magic_nat_prerouting.sh"
ctl nat dnat w0 tcp 443 10.9.1.200 toport 22 > /dev/null; $D <<< $'w0\n2\nital\nIT\n1\n443\n10.9.1.200\n80\nsito web\n' > dnat1 2>&1
ctl --json nat > nat.json; ctl --json geo > geo_nat.json; ctl --json apply > apply_nat.json; chi nat_it; ctl confirm > /dev/null; ctl save > /dev/null 2>&1; touch acceso; ctl --json status > nat_status.json; rm acceso
cp var/lib/firewallo/rules.nft nat_salvate; nft flush ruleset; bash usr/libexec/firewallo/firewallo-boot; chi nat_avvio
cp -a var/lib/firewallo/geo geo_buoni; cp elenco.csv elenco_nat; sed -i 's/,RU$/,IT/' elenco.csv; echo 2000-01 > var/lib/firewallo/geo/month; ctl geo auto; chi nat_nuovi
rm -r var/lib/firewallo/geo; mv geo_buoni var/lib/firewallo/geo; cp elenco_nat elenco.csv
for a in 'from geo:XX' 'from fd00::1' 'pippo'; do ctl nat dnat w0 tcp 1 10.0.0.1 $a > /dev/null 2>&1; echo $? >> nat.rc; done; ctl nat edit 1 dnat w0 tcp 443 10.9.1.200 first > /dev/null 2>&1; echo $? >> nat.rc
ctl nat edit 1 dnat w0 tcp 443 10.9.1.200 toport 80 from 'geo:!IT' > /dev/null; start; chi nat_tranne
$D <<< $'l0\n10.9.3.0/24\n2\n53\n10.9.1.9\n\ndalla_lan\n' > dnat2 2>&1
ctl geo off > /dev/null; start; chi nat_off; cp start.out nat_off.out; ctl nat dnat w0 tcp 1 10.0.0.1 from geo:IT > /dev/null 2>&1; echo $? >> nat.rc; $D <<< $'w0\n\n1\n81\n10.9.1.9\n8081\ntutti\n' > dnat3 2>&1
cp $Q nat_scritto; cp nat0 $Q; ctl geo on > /dev/null
# il menù geoip: domande, frase finale, attivazione con conferma o ritorno
menu() { ( . usr/share/firewallo/lib/wiz.lib; . usr/share/firewallo/lib/firewallo.lib; . usr/share/firewallo/lib/menu.lib; DIRBIN=usr/share/firewallo/bin; "$@" ) 2>&1; }
cp $Z zona_menu; cp zona0 $Z; start; ctl geo off > /dev/null
{ menu geo <<< $'1\n\n'; menu geo < /dev/null; } > menu_acceso
menu geo <<< $'1\n1\n1\nrus\nRU\n\n\ns\ns\n\n' > menu_blocca; grep ' geo ' $Z > menu_zona1; touch acceso; ctl --json status > menu_stato.json; rm acceso
menu geo <<< $'2\n1\nIT\n99999\n80\n1\ns\ns\ns\nn\n\n' > menu_apre; grep -E ' geo |^TCPPORT' $Z > menu_zona2; nft list ruleset | grep -c geo4_IT > menu_tornata
menu geo <<< $'1\n4\n2\nIT\n443\n2\nn\n3\n4\n2\nn\n\n' > menu_toglie; grep ' geo ' $Z etc/firewallo/filter/lan2wan > menu_zona3
cp zona_menu $Z; start; ctl geo on > /dev/null
# elenco sparito: "tutti tranne" non deve diventare tutti
cp zona0 $Z; ctl geo block wan2fw from '!IT' dport 80 > /dev/null; ctl add wan2fw tcp 443 from geo:IT > /dev/null; ctl edit wan2fw 2 tcp 443 from 'geo:!IT' to 10.9.1.200 > edit.out; start; chi tranne; cat $Z > scritto2
rm var/lib/firewallo/geo/[46]/IT; ctl --json status > manca.json; start; cp start.out senza_elenco; chi senza
cp zona0 $Z; start; nft list ruleset > rispento
kill $(jobs -p) 2> /dev/null
A
( cd "$C" && timeout 110 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
json() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not ($2))" "$C/$1"; }
e() { check "$1" grep -qx "$3" "$C/$2"; }
check "senza paesi: nessuna regola e nessun servizio in più" bash -c "! grep -q geo '$C/spento' && grep -qx 0 '$C/chiamate_spento'"
check "di fabbrica spenta: regole rifiutate, e senza rete geo on non cambia niente" bash -c "[ \"\$(tr -d '\n' < '$C/spento.rc')\" = 110 ] && grep -q '\"enabled\":false' '$C/spento.json' && grep -q '\"ok\":true' '$C/on.json'"
check "paesi con il nome" json paesi.json '{x["code"]:x["name"] for x in d["countries"]}["IT"] in ("Italia","Italy") and len(d["countries"])>240'
e "prima: aperta solo la porta 80, a tutti" prima '22:00000 80:11111 443:00000'
check "comandi sbagliati: rifiutati, file intatto" bash -c "[ \"\$(head -9 '$C/no.rc' | tr -d '\n')\" = 222222221 ] && [ -s '$C/intatto' ]"
check "paese senza indirizzi (o riga strana nel file scaricato): rifiutato" bash -c "[ \"\$(sed -n 10,11p '$C/no.rc' | tr -d '\n')\" = 11 ]"
check "nel file: una riga sola per IPv4 e IPv6" bash -c "grep -q 'wan2fw geo saddr IT tcp dport 22 counter accept' '$C/scritto' && [ \$(grep -c 'geo saddr' '$C/scritto') = 4 ]"
check "block: va davanti alle altre regole, accept in fondo" json lista.json '[("drop" in r["text"], r["text"].split()[2]) for r in d["zones"][0]["rules"]]==[(True,"RU"),(True,"FR"),(False,"IT"),(False,"!=")]'
check "block: dice il numero giusto" bash -c "grep -q '\"n\":1,' '$C/block.json' && grep -q '\"n\":2,' '$C/block2.json'"
check "elenco: regole, mese e fonte" json geo.json 'len(d["rules"])==4 and d["rules"][0]["zone"]=="wan2fw" and d["loaded"]==[] and "DB-IP" in d["source"]'
check "apply senza regole saltate" json apply.json 'd["ok"] and d["skipped"]==[]'
e "traffico: ogni paese dove deve, IPv4 e IPv6" dopo '22:10010 80:10010 443:00100'
check "scaricato una volta sola, timer acceso" bash -c "grep -qx 1 '$C/quante' && grep -q 'enable --now --no-block firewallo-geo.timer' '$C/chiamate_acceso'"
check "save: nelle regole salvate niente elenchi, status non vede differenze" bash -c "grep -q 'set geo4_RU' '$C/salvate' && ! grep -q '10.9.1.100' '$C/salvate' && grep -q '\"saved\":true' '$C/status.json' && ! grep -q '10.9.1.0' '$C/ruleset.out'"
check "avvio della macchina: stesso traffico" cmp "$C/dopo" "$C/avvio"
e "block IT: chiusa anche l'Italia" tutti_bloccati '22:00000 80:00000 443:00100'
check "rollback: i paesi tornano come prima" cmp "$C/dopo" "$C/tornate"
check "aggiornamento fallito o elenco rovinato: errore, restano quelli di prima" bash -c "[ \"\$(tail -2 '$C/no.rc' | tr -d '\n')\" = 11 ] && cmp '$C/dopo' '$C/vecchi'"
e "elenchi nuovi: valgono subito, senza apply" nuovi '22:10010 80:10010 443:00000'
check "auto: scarica una volta al mese, niente resti" bash -c "[ \$(sort -u '$C/mese' | wc -l) = 1 ] && [ \$(cat '$C/quante1') = \$(cat '$C/quante2') ] && [ \"\$(tr '\n' ' ' < '$C/resti')\" = '4 6 month ' ]"
e "tutti tranne IT, e add/edit con geo:" tranne '22:00000 80:10010 443:01100'
check "edit: con un indirizzo la regola è solo IPv4" grep -q 'geo saddr != IT ip daddr 10.9.1.200 tcp dport 443' "$C/scritto2"
e "geo off: le regole per paese non valgono più" spenta '22:00000 80:11111 443:00000'
check "geo off: regole ancora nel file, detto in status, nessun errore, timer spento" bash -c "grep -qx 0 '$C/spenta.rc' && ! grep -q WRONG '$C/spenta.out' && grep -q 'geo on' '$C/spenta_status.json' && grep -q 'disable --now firewallo-geo.timer' '$C/chiamate_off'"
check "geo on di nuovo: tutto come prima" cmp "$C/nuovi" "$C/riaccesa"
check "wizard: cerca il paese per nome e scrive la regola" bash -c "grep -qE '^IT  Ital' '$C/wiz1' && grep -q 'geo saddr IT tcp dport 22 log .*accept comment \"ssh_dal_wizard\"' '$C/wiz_lista'"
check "wizard: verso internet chiede il paese di destinazione" grep -q 'ip saddr 10.9.3.0/24 geo daddr != RU udp dport 53 .*drop' "$C/wiz_lista"
check "wizard: porta aperta a un paese, solo dalla WAN" bash -c "[ \"\$(grep '^rc\|.*rc [01]\$' '$C/porta' | grep -o 'rc [01]' | tr -d '\n')\" = 'rc 0rc 1rc 1' ] && grep -q 'geo saddr != RU udp dport 51820 counter accept' '$C/wiz_lista'"
check "wizard da spenta: nessuna domanda sui paesi, e accetta IPv6" bash -c "! grep -qi 'paes\|countr' '$C/wiz3' && grep -q 'ip6 saddr fd00::/64 tcp sport 1024-2000 tcp dport 80 .*reject' '$C/wiz_lista'"
check "nat, wizard: la regola con il paese va davanti alle altre" json nat.json '[("geo saddr IT tcp dport 443" in r["text"], r["n"]) for r in d["rules"]][:2]==[(True,1),(False,2)] and "sito_web" in d["rules"][0]["text"]'
check "nat: la regola è nell'elenco dei paesi, apply non salta niente" bash -c "grep -q '\"zone\":\"nat\",\"n\":1' '$C/geo_nat.json' && grep -q '\"skipped\":\[\]' '$C/apply_nat.json'"
e "nat: la porta girata funziona solo dall'Italia" nat_it '22:00000 80:11111 443:10000'
check "nat: salvate senza elenchi, status non vede differenze" bash -c "grep -q 'set geo4_IT' '$C/nat_salvate' && ! grep -q '10.9.1.99' '$C/nat_salvate' && grep -q '\"saved\":true' '$C/nat_status.json'"
check "nat: uguale all'avvio della macchina" cmp "$C/nat_it" "$C/nat_avvio"
e "nat: elenchi nuovi, valgono subito" nat_nuovi '22:00000 80:11111 443:11100'
e "nat edit: tutti tranne l'Italia" nat_tranne '22:00000 80:11111 443:01100'
check "nat: comandi sbagliati, o da spento, rifiutati" bash -c "[ \"\$(tr -d '\n' < '$C/nat.rc')\" = 12221 ]"
e "geo off: la porta girata per paese si chiude" nat_off '22:00000 80:11111 443:00000'
check "nat, wizard: niente domanda sul paese dalla LAN o da spento" bash -c "! grep -qi '[0-9]) .*\(paes\|countr\)' '$C/dnat2' '$C/dnat3' && grep -q 'iifname .*l0.* ip saddr 10.9.3.0/24 udp dport 53 .*dnat to 10.9.1.9 ' '$C/nat_scritto' && grep -q 'w0.* tcp dport 81 .*dnat to 10.9.1.9:8081' '$C/nat_scritto'"
check "menù geoip: dice se è acceso, la prima voce lo accende" bash -c "[ \"\$(grep -oE 'GeoIP\)[^:]*: (ACCESO|SPENTO|ON|OFF)' '$C/menu_acceso' | sed 's/.*: //; s/ACCESO/ON/; s/SPENTO/OFF/' | paste -sd' ')\" = 'OFF ON ON' ] || { cat '$C/menu_acceso'; false; }"
check "menù geoip: blocca un paese cercato per nome, attivo e salvato" bash -c "grep -q 'geo saddr RU counter drop' '$C/menu_zona1' && grep -qE 'Internet -> firewall: (blocca|block) (Russia|Russian Federation)' '$C/menu_blocca' && grep -q '\"saved\":true,.*\"pending\":null' '$C/menu_stato.json' || { cat '$C/menu_blocca' '$C/menu_stato.json'; false; }"
check "menù geoip: apre a un paese, chiude agli altri, senza conferma torna indietro" bash -c "grep -q 'geo saddr IT tcp dport 80 counter accept' '$C/menu_zona2' && ! grep -q '^TCPPORT=.*80' '$C/menu_zona2' && grep -qx 0 '$C/menu_tornata' || { cat '$C/menu_apre' '$C/menu_zona2'; false; }"
check "menù geoip: con n non scrive, toglie la regola scelta" bash -c "[ \$(wc -l < '$C/menu_zona3') = 1 ] && grep -q 'geo saddr RU' '$C/menu_zona3' || { cat '$C/menu_toglie' '$C/menu_zona3'; false; }"
check "elenco sparito: regola saltata e detta, non diventa per tutti" bash -c "[ \$(grep -c 'no addresses for country IT' '$C/senza_elenco') = 2 ] && grep -qx '22:00000 80:11111 443:00000' '$C/senza' && grep -q 'geo update' '$C/manca.json'"
check "tolte le regole: niente resta" bash -c "! grep -q geo '$C/rispento'"

# ---------- ICMP ----------
echo "== ICMP per zona"
prepare icmp; C=$W/icmp; set_conf icmp LANIF eth0; set_conf icmp WANIF eth1; set_conf icmp DMZIF eth2; set_conf icmp LANG it
cat > "$C/manda.py" <<'P'
# manda.py <da> <a> <tipo>: un messaggio ICMP di quel tipo; con il tipo "udp" spedisce alla porta 9 e dice se torna l'errore
import socket,struct,sys
da,a,t=sys.argv[1:]; v6=":" in a; fam=socket.AF_INET6 if v6 else socket.AF_INET
if t=="udp":
    s=socket.socket(fam,socket.SOCK_DGRAM); s.settimeout(.6); s.bind((da,0)); s.connect((a,9)); s.send(b"x")
    try: s.recv(9); print("no")
    except ConnectionRefusedError: print("si")
    except OSError: print("no")
    sys.exit()
s=socket.socket(fam,socket.SOCK_RAW,58 if v6 else 1); s.bind((da,0)); p=struct.pack("!BBHHH",int(t),0,0,77,1)+b"\0"*12
c=sum(struct.unpack("!10H",p)); c=(c>>16)+(c&65535); c=~(c+(c>>16))&65535
s.sendto(p if v6 else p[:2]+struct.pack("!H",c)+p[4:],(a,0))
P
cat > "$C/sente.py" <<'P'
# scrive "chi tipo" di ogni messaggio ICMP che arriva davvero
import select,socket,sys,time
S=[socket.socket(socket.AF_INET,socket.SOCK_RAW,1),socket.socket(socket.AF_INET6,socket.SOCK_RAW,58)]
while True:
    for s in select.select(S,[],[])[0]:
        d=s.recv(999); print(sys.argv[1],"4" if s is S[0] else "6",d[20] if s is S[0] else d[0],flush=True)
P
cat > "$C/prova.sh" <<'A'
command -v ip >/dev/null && command -v ping >/dev/null || exit 0
ctl() { usr/sbin/firewallo-ctl "$@"; }
for z in 1 2 3; do unshare -n sleep 90 & N[z]=$!; done; sleep .5
in_() { local z=$1; shift; nsenter --net=/proc/${N[z]}/ns/net "$@"; }
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 net.ipv6.conf.default.accept_dad=0 net.ipv4.icmp_ratelimit=0 net.ipv6.icmp.ratelimit=0
ip link set lo up
for z in 1 2 3; do i=eth$((z-1)); ip link add $i type veth peer name c0 netns ${N[z]}; ip addr add 10.0.$z.1/24 dev $i; ip addr add fd00:$z::1/64 dev $i nodad; ip link set $i up
  in_ $z sysctl -qw net.ipv4.icmp_ratelimit=0 net.ipv6.icmp.ratelimit=0
  in_ $z ip addr add 10.0.$z.2/24 dev c0; in_ $z ip addr add 10.0.$z.3/24 dev c0; in_ $z ip addr add fd00:$z::2/64 dev c0 nodad; in_ $z ip link set c0 up; in_ $z ip link set lo up
  in_ $z ip route add default via 10.0.$z.1; in_ $z ip -6 route add default via fd00:$z::1; done
p() { in_ $2 ping -c2 -i .3 -W1 -q ${4:+-I $4} $3 > /dev/null 2>&1 && echo "$1 si" || echo "$1 no"; }
giro() { { p wan_fw 2 10.0.2.1 & p wan_fw3 2 10.0.2.1 10.0.2.3 & p wan_fw6 2 fd00:2::1 & p lan_fw 1 10.0.1.1 & p lan_wan 1 10.0.2.2 & p lan_wan6 1 fd00:2::2 & p lan_dmz 1 10.0.3.2 & p wan_dmz 2 10.0.3.2 & p dmz_lan 3 10.0.1.2 &
  p lan_grande 1 10.0.2.2 & { ping -c2 -i .3 -W1 -q 10.0.2.2 > /dev/null && echo fw_wan si || echo fw_wan no; } & wait $(jobs -p | tail -11); } | sort > $1; }
start() { bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; grep -A1 WRONG start.out >> saltate; }
no() { ctl "$@" > no.out 2>&1; echo "$? $*" >> no.rc; }
start; nft list ruleset > serie; giro g_serie; ctl --json icmp > serie.json
sed -i 's/^UDPPORT=.*/UDPPORT="9"/' etc/firewallo/filter/lan2wan; start
in_ 1 python3 manda.py 10.0.1.2 10.0.2.2 udp > errore_si; in_ 1 python3 manda.py fd00:1::2 fd00:2::2 udp >> errore_si
# tutto spento dalla WAN; il ping aperto resta scartato anche a connessione aperta
in_ 2 ping -i .2 -W1 10.0.2.1 > lungo & L=$!; sleep .7
ctl icmp set wan2fw,lan2dmz ping off > set1; ctl --json icmp > prima.json; start; sleep .3; grep -c 'bytes from' lungo > lungo_n; ctl --json icmp > dopo.json; giro g_off; sleep .5; grep -c 'bytes from' lungo >> lungo_n; kill $L; nft list ruleset > r_off
# regole: solo chi ha la sua; wan2dmz sempre aperto
ctl icmp set wan2fw ping rules > /dev/null; ctl icmp set wan2dmz,dmz2lan ping on > /dev/null; ctl --json add wan2fw icmp ping from 10.0.2.3 > add1.json; ctl --json add lan2fw icmp ping > add2.json
start; giro g_rules; nft list ruleset > r_rules; { echo flush ruleset; cat r_rules; } | nft -c -f - && echo bene > riletto
# gli altri tipi: on e off
ctl icmp set wan2fw timestamp,other on > /dev/null; ctl icmp set lan2wan unreachable off > /dev/null; ctl icmp set wan2lan unreachable off > set2; ctl icmp set fw2wan all off > /dev/null; grep ^ICMP_RULES etc/firewallo/firewallo.conf > scritto
start; python3 sente.py fw > arrivati & S=$!; sleep .5
for t in 13 9 5 17; do in_ 2 python3 manda.py 10.0.2.2 10.0.2.1 $t; in_ 1 python3 manda.py 10.0.1.2 10.0.1.1 $t; done; in_ 2 python3 manda.py fd00:2::2 fd00:2::1 139
in_ 1 python3 manda.py 10.0.1.2 10.0.2.2 udp > errore_no; in_ 1 python3 manda.py fd00:1::2 fd00:2::2 udp >> errore_no
giro g_fine; kill $S
# MTU piccola verso la WAN: i messaggi sulla dimensione passano anche con unreachable spento
ip link set eth1 mtu 1300; in_ 1 ping -c1 -W1 -M do -s 1350 10.0.2.2 > mtu4 2>&1; in_ 1 ping -c1 -W1 -M do -s 1350 fd00:2::2 > mtu6 2>&1
cp etc/firewallo/firewallo.conf conf_no
no icmp set wan2fw pong off; no icmp set wan2mars ping off; no icmp set wan2fw ping; no icmp set wan2fw ping forse; no icmp set fw2fw ping off; no icmp boh; no icmp set 'wan2fw;id' ping off; no icmp set , ping off
no add wan2fw icmp 8; no add wan2fw icmp ping sport 3; no add wan2fw icmp other; no add wan2fw icmp timestamp from fd00::1; no icmp set fw2wan ping off
cmp conf_no etc/firewallo/firewallo.conf && echo uguale > intatto
ctl add lan2wan icmp any from fd00:1::2 drop comment prova > any.out; ctl add lan2wan icmp time-exceeded > te.out; ctl edit lan2wan 2 icmp unreachable from 10.0.1.2 > ed.out; ctl add dmz2lan icmp other from 10.0.3.2 > alt.out; ctl --json list lan2wan > lista.json; start
ctl icmp set wan2fw,lan2dmz,wan2dmz,dmz2lan,lan2wan,wan2lan all default > /dev/null; ctl icmp set fw2wan all default > /dev/null; grep ^ICMP_RULES etc/firewallo/firewallo.conf > pulito
: > saltate; sed -i 's/^ICMP_RULES=.*/ICMP_RULES="wan2fw:ping:boh lan2fw:ping:off"/' etc/firewallo/firewallo.conf; start; cp saltate sbagliata; ctl icmp > tabella; ctl --json icmp > sbagliata.json; giro g_sbagliata
menu() { ( PATH=$PWD/usr/sbin:$PATH; . usr/share/firewallo/lang/firewallo.lang.it; . usr/share/firewallo/lib/wiz.lib; . usr/share/firewallo/lib/firewallo.lib; . usr/share/firewallo/lib/menu.lib; "$@" ) 2>&1; }
menu icmp <<< $'1\n2\nn\n\n' > menu1; grep ^ICMP_RULES etc/firewallo/firewallo.conf > menu_c1
n=$(grep -oE '[0-9]+\) Altri' menu1 | head -1 | cut -d')' -f1); menu icmp <<< "$n"$'\n1\n6\n1\nn\n\n\n\n' > menu2; grep ^ICMP_RULES etc/firewallo/firewallo.conf > menu_c2
wiz() { PATH=$PWD/usr/sbin:$PATH bash usr/share/firewallo/bin/wiz/magic_filter.sh "$1" 2>&1; }
ctl icmp set wan2fw ping rules > /dev/null; wiz wan2fw <<< $'10.0.2.3\n3\n1\n\nACCEPT\nping_mio\n\n' > wiz1; wiz wan2dmz <<< $'\n3\n7\n\nDROP\ntutto\n\n' > wiz2; wiz wan2lan <<< $'10.0.2.9\n3\n7\n10.0.1.2\nACCEPT\naltri\n\n' > wiz3; wiz lan2dmz <<< $'fd00:1::2\n1\n\n\n443\nACCEPT\nweb\n\n' > wiz4
tail -qn1 etc/firewallo/filter/{wan2fw,wan2dmz,wan2lan,lan2dmz} > wiz_regole; start; giro g_wiz
kill $(jobs -p) 2> /dev/null
A
( cd "$C" && sed -i 's/^LANRANGE=.*/LANRANGE=""/' etc/firewallo/firewallo.conf; timeout 100 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
if [ -f "$C/g_serie" ]; then
json() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); z={x['zone']:x.get('types') for x in d.get('zones',[])}; sys.exit(not ($2))" "$C/$1"; }
g() { check "$1" bash -c "[ \"\$(grep -E '^($3) ' '$C/$2' | cut -d' ' -f2 | sort | uniq -c | xargs)\" = '$4' ] || { cat '$C/$2'; false; }"; }
check "di serie: nessuna regola in più" hasnt ICMP_ "$C/serie"
g "di serie: pinga chi pingava prima" g_serie "wan_fw|wan_fw3|wan_fw6|lan_fw|lan_wan|lan_wan6|lan_dmz|fw_wan|lan_grande" "9 si"
g "di serie: chiusi da WAN a DMZ e da DMZ a LAN" g_serie "wan_dmz|dmz_lan" "2 no"
check "icmp: 24 zone, valori di serie, ping del firewall fissi" json serie.json 'len(z)==24 and d["loaded"] and z["wan2fw"]["ping"]=={"value":"on","default":"on","fixed":False} and z["dmz2lan"]["ping"]["value"]=="rules" and z["fw2wan"]["ping"]["fixed"]'
g "off: il firewall non risponde a internet, IPv4 e IPv6, né la LAN pinga la DMZ" g_off "wan_fw|wan_fw3|wan_fw6|lan_dmz" "4 no"
g "off: gli altri ping continuano" g_off "lan_fw|lan_wan|lan_wan6|fw_wan" "4 si"
check "off: si ferma anche un ping già partito" bash -c "{ read -r a; read -r b; } < '$C/lungo_n'; [ \$a -ge 1 ] && [ \$a = \$b ] || { cat '$C/lungo_n'; false; }"
check "icmp: dice se la modifica è attiva" bash -c "grep -q '\"loaded\":false' '$C/prima.json' && grep -q '\"loaded\":true' '$C/dopo.json'"
check "off: scarti nei log con un limite" grep -q 'limit rate 10/second.*ICMP_DROP' "$C/r_off"
g "rules: risponde solo a chi ha la regola" g_rules "wan_fw|wan_fw6" "2 no"; g "rules: chi ha la regola passa, on apre la zona" g_rules "wan_fw3|wan_dmz|dmz_lan" "3 si"
check "add icmp: avviso solo se la regola non conta" bash -c "! grep -q note '$C/add1.json' && grep -q '\"note\":.*lan2fw ping rules' '$C/add2.json'"
check "regole salvate: nft le rilegge" test -s "$C/riletto"
check "errori delle connessioni: di serie arrivano (IPv4 e IPv6)" bash -c "[ \"\$(xargs < '$C/errore_si')\" = 'si si' ]"
check "unreachable off: non arrivano più" bash -c "[ \"\$(xargs < '$C/errore_no')\" = 'no no' ] && grep -q traceroute '$C/set2'"
check "on: passano timestamp e i tipi rari dalla WAN, non dalla LAN né i redirect" bash -c "[ \"\$(grep -vE ' (0|3|8|128|129|13[3-6]|143)\$' '$C/arrivati' | sort | xargs)\" = 'fw 4 13 fw 4 17 fw 4 9 fw 6 139' ] || { cat '$C/arrivati'; false; }"
g "fw2wan tutto off: il firewall pinga ancora e risponde" g_fine "fw_wan|wan_fw3" "2 si"
check "messaggi sulla dimensione dei pacchetti: passano sempre" bash -c "grep -qiE 'frag needed|mtu ?= ?1300' '$C/mtu4' && grep -qiE 'too big|mtu ?= ?1300' '$C/mtu6'"
check "comandi sbagliati: rifiutati, file intatto" bash -c "[ \"\$(cut -d' ' -f1 '$C/no.rc' | xargs)\" = '2 2 2 2 2 2 2 2 2 2 2 2 1' ] && [ -s '$C/intatto' ] || { cat '$C/no.rc'; false; }"
check "add, edit: tipo, indirizzo, commento" json lista.json '[r["text"] for r in d["zones"][0]["rules"]][-2:]==["ip6 saddr fd00:1::2 meta l4proto 58 counter drop comment \"prova\"","ip saddr 10.0.1.2 icmp type 3 counter accept comment \"icmp unreachable\""]'
check "default: non resta niente in firewallo.conf" grep -qx 'ICMP_RULES=""' "$C/pulito"
check "voce sbagliata: saltata e mostrata, le altre valgono" bash -c "grep -q 'wan2fw:ping:boh' '$C/sbagliata' && grep -q 'wan2fw:ping:boh' '$C/tabella' && grep -qx 'lan_fw no' '$C/g_sbagliata' && grep -qx 'wan_fw si' '$C/g_sbagliata'"
check "voce sbagliata: anche in JSON" bash -c "grep -q '\"wrong\":\[\"wan2fw:ping:boh\"\]' '$C/sbagliata.json' && grep -q '\"wrong\":\[\]' '$C/serie.json' && python3 -I -m json.tool '$C/sbagliata.json'"
check "menù icmp: spegne il ping da internet" bash -c "grep -q 'Internet -> firewall: passa' '$C/menu1' && grep -q 'wan2fw:ping:off' '$C/menu_c1' || { cat '$C/menu1'; false; }"
check "menù icmp: altri tipi" bash -c "grep -q 'wan2fw:timestamp:on' '$C/menu_c2' || { cat '$C/menu2'; false; }"
check "wizard: ICMP con il tipo, tutti, altri con indirizzo; TCP come prima" bash -c "[ \"\$(sed -E 's/.*filter ([a-z0-9]+) (.*) log prefix.*counter ([a-z]+).*/\1 \2 \3/' '$C/wiz_regole')\" = 'wan2fw ip saddr 10.0.2.3 icmp type 8 accept
wan2dmz meta l4proto { 1, 58 } drop
wan2lan ip saddr 10.0.2.9 ip daddr 10.0.1.2 icmp type != { 0, 3, 5, 8, 11-14 } accept
lan2dmz ip6 saddr fd00:1::2 tcp dport 443 accept' ] || { cat '$C/wiz_regole' '$C'/wiz[1-4]; false; }"
g "wizard: la regola sul ping vale davvero" g_wiz "wan_fw3" "1 si"; g "wizard: gli altri restano chiusi" g_wiz "wan_fw|wan_fw6" "2 no"
check "nessuna regola saltata" bash -c "! grep -q WRONG '$C/start.out' || grep -q boh '$C/start.out'"
else echo "  (mancano ip o ping: salto le prove ICMP)"; fi

# ---------- IPS ----------
echo "== IPS (Suricata)"
# Traffico vero in reti isolate: WAN v1, DMZ d1, LAN l1. Suricata è quello vero, le firme sono sei di prova
prepare ips; C=$W/ips; set_conf ips WANIF v0; set_conf ips DMZIF d0; set_conf ips LANIF l0; set_conf ips VPNIF ""; set_conf ips LANRANGE 10.9.3.0/24; set_conf ips DMZRANGE 10.9.2.0/24
sed -i '/^unix-command:/,/enabled:/ s/enabled: yes/enabled: no/' "$C/etc/firewallo/suricata/suricata.yaml"
for z in wan2dmz wan2fw lan2wan dmz2wan; do sed -i 's/^TCPPORT=.*/TCPPORT="80"/' "$C/etc/firewallo/filter/$z"; done
mkdir -p "$C/bin" "$C/run" "$C/var/lib/firewallo" "$C/var/log/firewallo/suricata"; : > "$C/etc/firewallo/suricata/block.rules"
# systemctl finto: per Suricata lancia davvero lo script del servizio
cat > "$C/bin/systemctl" <<A
#!/bin/bash
echo "\$*" >> $C/chiamate
P=$C/run/firewallo-suricata/suricata.pid
su() { [ -s \$P ] && kill -0 \$(cat \$P) 2>/dev/null; }
giu() { su || return 0; p=\$(cat \$P); kill \$p; for i in {1..100}; do kill -0 \$p 2>/dev/null || break; sleep .1; done; rm -f \$P; }
case "\$*" in *firewallo-suricata*) ;; *) exit 0 ;; esac
case "\$1" in
    is-active) if su; then [ "\$2" = --quiet ] || echo active; else [ "\$2" = --quiet ] || echo inactive; exit 3; fi ;;
    start|restart) giu; bash $C/usr/libexec/firewallo/firewallo-suricata > $C/suricata.out 2>&1 ;;
    enable) [ "\$2" != --now ] || su || bash $C/usr/libexec/firewallo/firewallo-suricata > $C/suricata.out 2>&1 ;;
    disable) giu ;;
    reload) n=\$(grep -c 'rule reload complete' $C/var/log/firewallo/suricata/suricata.log); kill -USR2 \$(cat \$P)
        for i in {1..100}; do [ \$(grep -c 'rule reload complete' $C/var/log/firewallo/suricata/suricata.log) -gt \$n ] && break; sleep .1; done ;;
esac
A
# suricata-update finto: scrive firme.rules
cat > "$C/bin/suricata-update" <<A
#!/bin/bash
[ ! -e $C/rete_giu ] || { echo "Error: network down"; exit 1; }
while [ \$# -gt 0 ]; do [ "\$1" != -o ] || o=\$2; shift; done
cp $C/firme.rules "\$o/suricata.rules"; echo 'config classification: trojan-activity,A Network Trojan was detected,1' > "\$o/classification.config"
A
chmod +x "$C"/bin/*
f() { echo "alert http $1 any -> $2 any (msg:\"$3\"; flow:established,to_server; http.uri; content:\"$4\"; $6classtype:trojan-activity; sid:$5; rev:1; metadata:$7;)"; }
{ f '$EXTERNAL_NET' '$HOME_NET' "ET EXPLOIT Grave" /grave 2900001 "" "confidence High, signature_severity Major"
  f '$EXTERNAL_NET' '$HOME_NET' "ET SCAN Dubbia" /dubbia 2900002 "" "confidence Medium, signature_severity Major"
  f '$HOME_NET' '$EXTERNAL_NET' "ET MALWARE Uscita" /uscita 2900003 "" "confidence High, signature_severity Critical"
  f '$EXTERNAL_NET' '$HOME_NET' "ET INFO Notizia" /notizia 2900004 "" "confidence High, signature_severity Informational"
  f any any "ET INFO Segna" /segna 2900005 "flowbits:set,a.b; " "confidence High, signature_severity Informational"
  echo "# $(f any any 'ET SPENTA' /grave 2900006 '' 'confidence High, signature_severity Major')"; } > "$C/firme.rules"
cat > "$C/web.py" <<'P'
import http.server,sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s): s.send_response(200); s.send_header("Content-Length","2"); s.end_headers(); s.wfile.write(b"si")
    def log_message(s,*a): pass
http.server.ThreadingHTTPServer(("",80),H).serve_forever()
P
cat > "$C/chiedi.py" <<'P'
import http.client,sys
c=http.client.HTTPConnection(sys.argv[1],80,timeout=1.5)
try: c.request("GET",sys.argv[2],headers={"Host":sys.argv[3] if len(sys.argv)>3 else "x"}); print(c.getresponse().read().decode())
except OSError: print("no")
P
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH"
ctl() { usr/sbin/firewallo-ctl "$@"; }
no() { ctl "$@" >> no.out 2>&1; echo "$?" >> no.rc; }
start() { bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; }
for z in v d l; do unshare -n sleep 100 & eval "N$z=$!"; done; sleep .4
sysctl -qw net.ipv4.ip_forward=1; ip link set lo up; n=1
for z in v d l; do
    eval "p=\$N$z"; ip link add ${z}0 type veth peer name ${z}1 netns $p; ip addr add 10.9.$n.1/24 dev ${z}0; ip link set ${z}0 up
    nsenter -t $p -n sh -c "ip link set lo up; ip addr add 10.9.$n.2/24 dev ${z}1; ip link set ${z}1 up; ip route add default via 10.9.$n.1"
    (cd /; exec nsenter -t $p -n python3 -I "$OLDPWD/web.py") & n=$((n+1))
done; python3 -I web.py & sleep .7
da() { local p; eval "p=\$N$1"; nsenter -t $p -n python3 -I chiedi.py "${@:2}"; }
giro() { # nome: una riga con le risposte, poi il tempo di scrivere eve.json
    echo "wan2dmz:$(da v 10.9.2.2 /grave$1) wan2fw:$(da v 10.9.1.1 /grave$1) lan2wan:$(da l 10.9.1.2 /uscita$1) dmz2wan:$(da d 10.9.1.2 /uscita$1) dubbia:$(da v 10.9.2.2 /dubbia$1) buona:$(da v 10.9.2.2 /pagina$1)" > "giro_$1"; sleep 1.2
}
start; nft list ruleset > spento; ctl --json ips > spento.json
# il servizio risulta acceso ma Suricata non legge ancora la coda
# (da utente normale il file del kernel non si legge: se ne usa uno finto)
mkdir -p run/firewallo-suricata; sleep 100 & echo $! > run/firewallo-suricata/suricata.pid; NFQUEUE_LIST=/dev/null ctl --json ips > carica.json
echo "    0  12345     0 2 65531     0     0        1  1" > coda; NFQUEUE_LIST=coda ctl --json ips > pronto.json; rm run/firewallo-suricata/suricata.pid
no ips alert; no ips zone lan2boh on; no ips zone fw2fw on; no ips zone wan2dmz forse; no ips ignore 1; no ips unignore 5; no ips pippo; no ips alerts 1y
touch rete_giu; no ips update; rm rete_giu
ctl --json ips update > update.json; ctl --json ips alert > alert.json; ctl --json ips zone wan2dmz wan2fw lan2wan on > zone.json
grep ^IPS_ etc/firewallo/firewallo.conf > scritto; ctl --json ips > attesa.json
start; nft list ruleset > acceso; ctl --json ips > acceso.json; ctl --json status > status.json; cp -r var/lib/firewallo/ips/active attive
giro alert; ctl --json ips alerts 1h > alerts.json; ctl ips alerts > alerts.txt
ctl --json ips block > block.json; giro block; ctl --json ips alerts 1h > alerts2.json
ctl --json ips ignore 2900001 "prova" > ignore.json; giro ignore; ctl --json ips > ignore2.json; ctl --json ips unignore 2900001 > /dev/null
ctl ips zone lan2wan off > /dev/null; start; giro zona
# i siti bloccati dal DPI valgono solo per le reti del DPI, anche se Suricata vede tutto
ctl ips zone dmz2wan on > /dev/null; ctl dpi add LANSOLA 10.9.3.0/24 0.0.0.0/0 noquic > /dev/null; ctl dpi block Facebook > dpi.out 2>&1; start
echo "lan:$(da l 10.9.1.2 / www.facebook.com) dmz:$(da d 10.9.1.2 / www.facebook.com) lan_altro:$(da l 10.9.1.2 / example.org)" > siti
# firme rovinate: restano quelle di prima
cp firme.rules buone; echo 'alert http any any -> any any (msg:"ROTTA"; parola_sbagliata; sid:2900009;)' >> firme.rules; no ips update; cp buone firme.rules
grep -c ROTTA var/lib/firewallo/ips/signatures.rules var/lib/firewallo/ips/active/ips.rules > rotta; giro dopo_rotta
touch -d '2 days ago' var/lib/firewallo/ips/signatures.rules; ctl ips auto; find var/lib/firewallo/ips/signatures.rules -mmin -5 > auto
cp var/lib/firewallo/ips/active/home home1; ip addr add 10.99.99.99/32 dev v0; ctl ips auto; cp var/lib/firewallo/ips/active/home home2
# tornare a una versione rimette anche il modo
v=$(ctl --json version save uno | grep -oE '[0-9]+'); ctl ips off > /dev/null; ctl version restore $v > /dev/null; ctl --json ips > tornata.json
ctl --json ips off > off.json; start; nft list ruleset > rispento; giro off; echo "lan:$(da l 10.9.1.2 / www.facebook.com) dmz:$(da d 10.9.1.2 / www.facebook.com)" > siti_off
sed -i 's/^IPS_ZONES=.*/IPS_ZONES="wan2dmz boh"/; s/^IPS_MODE=.*/IPS_MODE="alert"/' etc/firewallo/firewallo.conf; start; cp start.out sbagliato
systemctl disable --now firewallo-suricata; giro fermo; ctl --json status > fermo.json
kill $(jobs -p) 2>/dev/null
A
if command -v suricata >/dev/null && command -v ip >/dev/null; then
( cd "$C" && timeout 110 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1
json() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not ($2))" "$C/$1"; }
g() { check "$1" grep -qx "$3" "$C/giro_$2"; }
check "spento di fabbrica: nessuna regola in più" bash -c "! grep -q 'IPS\|ips_\|0x20000000' '$C/spento'"
check "spento, poi off: stesse regole" bash -c "diff <(sed -E 's/packets [0-9]+ bytes [0-9]+//' '$C/spento') <(sed -E 's/packets [0-9]+ bytes [0-9]+//' '$C/rispento' | grep -v LANSOLA)"
check "comandi sbagliati: errore, e senza rete le firme non si perdono" bash -c "[ \"\$(tr -d '\n' < '$C/no.rc')\" = 1222112211 ]"
check "update: tolte le firme spente" json update.json 'd["ok"] and d["message"].endswith(" 5")'
check "firme attive: senza quelle informative, contate le affidabili" json attesa.json 'd["signatures"]==3 and d["reliable"]==2'
check "zone: prima di apply non caricate, dopo sì" bash -c "grep -q '\"loaded\":\[\]' '$C/attesa.json' && grep -q '\"loaded\":\[\"lan2wan\",\"wan2dmz\",\"wan2fw\"\]' '$C/acceso.json'"
check "firma informativa con flowbits: resta, ma zitta" bash -c "grep -q 'noalert; sid:2900005' '$C/attive/ips.rules' && ! grep -q 2900004 '$C/attive/ips.rules'"
check "HOME_NET: LAN, DMZ e indirizzi del firewall" grep -qx '10.9.1.1,10.9.2.0/24,10.9.2.1,10.9.3.0/24,10.9.3.1' "$C/home1"
check "Suricata che carica le firme: activating, non active" json carica.json 'd["state"]=="activating"'
check "Suricata pronto: active" json pronto.json 'd["state"]=="active"'
g "alert: passa tutto" alert 'wan2dmz:si wan2fw:si lan2wan:si dmz2wan:si dubbia:si buona:si'
check "alert: visti gli attacchi nelle zone accese, non in dmz2wan" json alerts.json '{x["sid"]:x["count"] for x in d["alerts"]}=={2900001:2,2900002:1,2900003:1} and all(x["blocked"]==0 for x in d["alerts"])'
check "alert: segnate quelle che block bloccherebbe" json alerts.json '{x["sid"] for x in d["alerts"] if x["reliable"]}=={2900001,2900003}'
g "block: ferma solo le firme affidabili, nelle zone accese" block 'wan2dmz:no wan2fw:no lan2wan:no dmz2wan:si dubbia:si buona:si'
check "block: segnate come bloccate" json alerts2.json 'all((x["blocked"]>0)==x["reliable"] for x in d["alerts"])'
g "ignore: quella firma non blocca più, le altre sì" ignore 'wan2dmz:si wan2fw:si lan2wan:no dmz2wan:si dubbia:si buona:si'
g "zona spenta: non più controllata" zona 'wan2dmz:no wan2fw:no lan2wan:si dmz2wan:si dubbia:si buona:si'
check "siti bloccati dal DPI: solo per le sue reti, non per la DMZ" grep -qx 'lan:no dmz:si lan_altro:si' "$C/siti"
check "siti bloccati dal DPI: restano con IPS spento" grep -qx 'lan:no dmz:si' "$C/siti_off"
check "firme rovinate: restano quelle di prima" bash -c "! grep -qv ':0' '$C/rotta'"
g "firme rovinate: Suricata continua a bloccare" dopo_rotta 'wan2dmz:no wan2fw:no lan2wan:no dmz2wan:no dubbia:si buona:si'
check "auto: firme vecchie riscaricate" test -s "$C/auto"
check "auto: indirizzo nuovo del firewall protetto" grep -q '10.99.99.99' "$C/home2"
check "tornare a una versione rimette il modo" json tornata.json 'd["mode"]=="block"'
g "off: passa tutto" off 'wan2dmz:si wan2fw:si lan2wan:si dmz2wan:si dubbia:si buona:si'
check "zona scritta male a mano: saltata e detta" grep -q 'unknown zone boh' "$C/sbagliato"
g "Suricata fermo: il traffico passa" fermo 'wan2dmz:si wan2fw:si lan2wan:si dmz2wan:si dubbia:si buona:si'
check "Suricata fermo: detto in status" json fermo.json 'any(m["level"]=="error" and m["text"].startswith("IPS") for m in d["messages"])'
else
    echo "  (mancano suricata o ip: salto le prove IPS)"
fi

# ---------- IPS nelle regole ----------
echo "== IPS scelto nelle regole del firewall"
if command -v suricata >/dev/null && command -v ip >/dev/null; then
D=$W/ips3; prepare ips3; for i in WANIF:v0 DMZIF:d0 LANIF:l0 VPNIF: LANRANGE:10.9.3.0/24 DMZRANGE:10.9.2.0/24; do set_conf ips3 ${i%%:*} "${i#*:}"; done
sed -i '/^unix-command:/,/enabled:/ s/enabled: yes/enabled: no/' "$D/etc/firewallo/suricata/suricata.yaml"; : > "$D/etc/firewallo/suricata/block.rules"
mkdir -p "$D/run" "$D/var/lib/firewallo" "$D/var/log/firewallo/suricata"; cp -r "$C/bin" "$C/firme.rules" "$C/web.py" "$C/chiedi.py" "$D/"; sed -i "s|$C/|$D/|g" "$D"/bin/*
{ sed '/^start; nft list ruleset > spento/,$d' "$C/prova.sh"; cat <<'A'; } > "$D/prova.sh"
giro() { echo "wan2dmz:$(da v 10.9.2.2 /grave$1) wan2fw:$(da v 10.9.1.1 /grave$1) lan2wan:$(da l 10.9.1.2 /uscita$1) dmz2wan:$(da d 10.9.1.2 /uscita$1)" > "giro_$1"; }
for z in wan2dmz wan2fw lan2wan dmz2wan; do sed -i 's/^TCPPORT=.*/TCPPORT=""/' etc/firewallo/filter/$z; done
ctl ips update > /dev/null; ctl add wan2dmz tcp 80 ips off > /dev/null; ctl add wan2fw tcp 80 ips on > /dev/null; ctl add lan2wan tcp 80 > /dev/null; ctl add dmz2wan tcp 80 ips on > /dev/null
start; giro spento; nft list ruleset > spento
# solo le regole, nessuna zona accesa; poi anche le zone, e la regola vince
ctl --json ips block > block.json; start; nft list ruleset > regole; giro regole; ctl --json ips > ips.json; ctl ips > ips.txt
ctl ips zone wan2dmz lan2wan on > /dev/null; start; giro zone
ctl edit wan2dmz 1 tcp 80 > /dev/null; ctl edit wan2fw 1 tcp 80 > /dev/null; ctl edit dmz2wan 1 tcp 80 > /dev/null; start; giro tolte; nft list ruleset > tolte
kill $(cat run/firewallo-suricata/suricata.pid) $(jobs -p) 2>/dev/null
A
( cd "$D" && timeout 110 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$D/out" 2>&1; C=$D
g "IPS spento: le regole valgono e basta" spento 'wan2dmz:si wan2fw:si lan2wan:si dmz2wan:si'
check "IPS spento: niente segni" bash -c "! grep -q '0x[12]0000000\|ips_input' '$C/spento'"
g "solo le regole che lo chiedono, anche verso il firewall" regole 'wan2dmz:si wan2fw:no lan2wan:si dmz2wan:no'
check "zone spente: nessuna segnata, e non viene detto che manca una zona" bash -c "! grep -q 'comment \"IPS ' '$C/regole' && ! grep -q 'zone wan2dmz' '$C/block.json'"
check "ips: le regole che scelgono" bash -c "grep -q '\"rules\":3' '$C/ips.json' && grep -q '  off  wan2dmz: tcp dport 80 ips off' '$C/ips.txt'"
g "zone accese: la regola vince sulla zona" zone 'wan2dmz:si wan2fw:no lan2wan:no dmz2wan:no'
g "tolte le scelte: come dice la zona" tolte 'wan2dmz:no wan2fw:si lan2wan:no dmz2wan:si'
check "tolte le scelte: niente resta" bash -c "! grep -q '0x10000000\|ips_input' '$C/tolte'"
fi

# ---------- Regole su siti e app ----------
echo "== Regole su siti e app (firewallo-ctl sites)"
# Stesse reti e stessi programmi finti dell'IPS. Il server risponde "si" a tutto: conta solo se la richiesta passa
I=$C; prepare siti; C=$W/siti; for v in "WANIF v0" "DMZIF d0" "LANIF l0" "VPNIF " "LANRANGE 10.9.3.0/24" "DMZRANGE 10.9.2.0/24"; do set_conf siti ${v%% *} "${v#* }"; done
sed -i '/^unix-command:/,/enabled:/ s/enabled: yes/enabled: no/' "$C/etc/firewallo/suricata/suricata.yaml"
for z in lan2wan dmz2wan; do sed -i 's/^TCPPORT=.*/TCPPORT="80 443 8080"/; s/^UDPPORT=.*/UDPPORT="443 5000"/' "$C/etc/firewallo/filter/$z"; done
mkdir -p "$C/bin" "$C/run" "$C/var/lib/firewallo" "$C/var/log/firewallo/suricata"; : > "$C/etc/firewallo/suricata/block.rules"
for f in bin/systemctl bin/suricata-update; do sed "s#$I/#$C/#g" "$I/$f" > "$C/$f"; done
# come systemd: Suricata non eredita i canali aperti di chi lo avvia, o "$(...)" lo aspetterebbe
sed -i '2i for f in /proc/$$/fd/*; do f=${f##*/}; [ $f -le 2 ] || [ $f = 255 ] || eval "exec $f>\&-"; done' "$C/bin/systemctl"; cp "$I/firme.rules" "$C"
printf '#!/bin/bash\nexit 0\n' > "$C/bin/systemd-run"; chmod +x "$C"/bin/*
cat > "$C/server.py" <<'P'
import socket,threading
def tcp(c):
    try: c.recv(4096); c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nsi"); c.close()
    except OSError: pass
def ascolta(p):
    s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(("",p)); s.listen(50)
    while True: threading.Thread(target=tcp,args=(s.accept()[0],),daemon=True).start()
def udp(p,a):
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind((a,p))
    while True: s.sendto(b"si",s.recvfrom(4096)[1])
for f,*p in ((ascolta,80),(ascolta,443),(ascolta,8080),*((udp,p,"10.9.1.%d"%a) for p in (443,5000) for a in (2,3))): threading.Thread(target=f,args=p).start()
P
# chiedi2.py origine destinazione porta tls|http|udp sito ... : più richieste insieme, una riga con le risposte
cat > "$C/chiedi2.py" <<'P'
import socket,ssl,sys,concurrent.futures as cf
def una(r):
    da,a,porta,come,sito=r.split(",")
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM if come=="udp" else socket.SOCK_STREAM); s.settimeout(1.5); s.bind((da,0))
    if come=="tls":
        i,o=ssl.MemoryBIO(),ssl.MemoryBIO(); t=ssl.create_default_context().wrap_bio(i,o,server_hostname=sito)
        try: t.do_handshake()
        except ssl.SSLWantReadError: pass
        dati=o.read()
    else: dati=("GET / HTTP/1.1\r\nHost: %s\r\n\r\n"%sito).encode() if come=="http" else b"x"
    try: s.connect((a,int(porta))); s.sendall(dati); return "1" if s.recv(999) else "0"
    except OSError: return "0"
print("".join(cf.ThreadPoolExecutor(20).map(una,sys.argv[1:])))
P
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH"
ctl() { usr/sbin/firewallo-ctl "$@"; }
no() { ctl "$@" >> no.out 2>&1; echo "$?" >> no.rc; }
start() { bash usr/libexec/firewallo/firewallo.nft start > start.out 2>&1; }
for z in v d l; do unshare -n sleep 100 & eval "N$z=$!"; done; sleep .4
sysctl -qw net.ipv4.ip_forward=1; ip link set lo up; n=1
for z in v d l; do
    eval "p=\$N$z"; ip link add ${z}0 type veth peer name ${z}1 netns $p; ip addr add 10.9.$n.1/24 dev ${z}0; ip link set ${z}0 up
    nsenter -t $p -n sh -c "ip link set lo up; ip addr add 10.9.$n.2/24 dev ${z}1; ip addr add 10.9.$n.3/24 dev ${z}1; ip link set ${z}1 up; ip route add default via 10.9.$n.1"; n=$((n+1))
done; (cd /; exec nsenter -t $Nv -n python3 -I "$OLDPWD/server.py") & sleep .6
L=10.9.3.2; M=10.9.3.3; D=10.9.2.2; X=10.9.1.2; Y=10.9.1.3
lan() { nsenter -t $Nl -n python3 -I chiedi2.py "$@"; }
dmz() { nsenter -t $Nd -n python3 -I chiedi2.py "$@"; }
# le stesse 12 richieste a ogni giro. LAN: 1 example.com 2 sottodominio 3 notexample.com 4 altro indirizzo della LAN 5 http 6 http 8080 7 facebook 8 facebook verso Y
# 9 QUIC 10 altro udp, poi DMZ: 11 example.com 12 facebook
giro() { echo "$(lan $L,$X,443,tls,example.com $L,$X,443,tls,a.b.Example.com $L,$X,443,tls,notexample.com $M,$X,443,tls,example.com $L,$X,80,http,example.com $L,$X,8080,http,example.com \
    $L,$X,443,tls,www.facebook.com $L,$Y,443,tls,www.facebook.com $L,$X,443,udp,- $L,$X,5000,udp,-)$(dmz $D,$X,443,tls,example.com $D,$X,443,tls,www.facebook.com)" > "giro_$1"; }
A
cp "$C/prova.sh" "$C/reti.sh"; cat > "$C/prova.sh" <<'A'
. ./reti.sh
start; nft list ruleset > spento; ctl --json sites > spento.json; giro spento
no sites add; no sites add x block; no sites add x boh a.it; no sites add x block a; no sites add x block a.it from 10.0.0.1/24; no sites add x block a.it from '10.0.0.0/24,!10.1.0.1'
no sites add x block a.it port 99999; no sites add x block a.it udp; no sites add 'x|y' block a.it; no sites add 'x"y' block a.it; no sites add x block $'a.it\non|block'; no sites add x block a.it from fd00::1; no sites del 1; no sites on x; no sites convert; no sites hits 5m; no sites pippo
ls etc/firewallo/suricata > file_no
ctl --json sites add "no social" block https://www.example.com/pagina from "10.9.3.0/24,!$M" port 443 > add.json; ctl --json sites > scritte.json; giro scritte
ctl --json apply > apply.json; giro prima; ctl --json sites > dopo.json; ctl --json status > nonsalvate.json; ctl confirm > /dev/null; ctl save > salva.out 2>&1; ctl --json status > salvate.json
# seconda regola, provata e non confermata: tornano le firme di prima
ctl sites add spia alert Facebook to $Y > /dev/null; ctl sites add web8080 block "HTTP - tutto il web in chiaro" from $L tcp port 8000-8080 noquic > /dev/null
ctl apply > /dev/null; giro tre; sleep 1.2; ctl --json sites hits 1h > hits.json; ctl sites hits 1h > hits.txt
ctl rollback > /dev/null; giro tornate; ctl apply > /dev/null; ctl confirm > /dev/null
no sites add NO\ SOCIAL block a.it; ctl sites edit 1 "no social" block example.com,Facebook from $L port 443 > edit.out; ctl sites off 3 > /dev/null; ctl --json apply > apply2.json; giro cambiate; ctl confirm > /dev/null
# avvio della macchina: regole e firme salvate, anche se dopo ne sono state provate altre
nft flush ruleset; systemctl disable --now firewallo-suricata; bash usr/libexec/firewallo/firewallo-boot; systemctl start firewallo-suricata; giro avvio
# insieme all'IPS
sed -i 's/^IPS_ZONES=.*/IPS_ZONES="lan2wan"/' etc/firewallo/firewallo.conf; ctl ips update > ips.out 2>&1; ctl ips block >> ips.out 2>&1; start; giro ips; ctl --json ips alerts 1h > ips_alerts.json
ctl ips off > /dev/null 2>&1
# riga sbagliata a mano: saltata e detta, le altre valgono
echo 'on|block|boh|any|any|any|quic|a.it|rotta' >> etc/firewallo/suricata/sites; ctl --json sites > rotta.json; ctl --json apply > rotta_apply.json; giro rotta; ctl confirm > /dev/null; ctl sites del 4 > /dev/null
ctl version save con_regole > /dev/null
# tolte tutte: Suricata si spegne e il traffico passa
ctl sites del 1 > /dev/null; ctl sites del 1 > /dev/null; ctl sites del 1 > /dev/null; start; giro tolte; nft list ruleset > rispento; systemctl is-active firewallo-suricata > stato_tolte
kill $(jobs -p) 2>/dev/null
A
# seconda parte, in una copia: le due vanno insieme
cat > "$C/vecchi.sh" <<'A'
. ./reti.sh
# blocchi della versione precedente: la LAN solo sulla 80 e senza QUIC, la DMZ tutta con QUIC, una rete a mano; convertiti, stesso traffico
ctl dpi add UFFICIO 10.9.3.0/24 0.0.0.0/0 tcp port 80 noquic > /dev/null; ctl dpi add DMZ_TUTTA 10.9.2.0/24 $X > /dev/null; ctl dpi block Facebook > dpi.out 2>&1
start; ctl version save vecchi > /dev/null; ctl save > /dev/null 2>&1
vecchi() { echo "$(lan $L,$X,80,http,www.facebook.com $L,$X,443,tls,www.facebook.com $L,$X,80,http,altro.it)$(dmz $D,$X,443,tls,www.facebook.com $D,$X,80,http,www.facebook.com $D,$Y,443,tls,www.facebook.com $D,$X,443,udp,- $D,$Y,443,udp,-)" > "$1"; }
vecchi v1; ctl --json sites > vecchi.json; ctl --json sites convert > convert.json; ctl --json sites > convertiti.json; systemctl reload firewallo-suricata; vecchi v2; ctl --json apply > apply3.json; vecchi v3; ctl rollback > /dev/null; vecchi v4; ctl apply > /dev/null; ctl confirm > /dev/null
no dpi add ALTRA 10.0.0.0/8 0.0.0.0/0; no dpi block YouTube; cat etc/firewallo/suricata/block.rules etc/firewallo/filter/dpi > resto_vecchi
# tornare a prima della conversione: solo i blocchi vecchi, non tutti e due
v=$(ctl --json version | python3 -I -c 'import json,sys; print([x["n"] for x in json.load(sys.stdin)["versions"] if x["text"]=="vecchi"][0])'); ctl version restore $v > restore.out 2>&1; start; vecchi v5; ctl --json sites > tornati.json
# il menù: solo domande
echo $'dal menu\nYouTube,x.it\n\n\ntcp\n443\nalert\nn' | bash -c 'PATH="$PWD/usr/sbin:$PATH" bash usr/share/firewallo/bin/wiz/magic_sites.sh' > wiz.out 2>&1; tail -1 etc/firewallo/suricata/sites > wiz_riga
systemctl disable --now firewallo-suricata; ctl --json status > fermo.json
kill $(jobs -p) 2>/dev/null
A
if command -v suricata >/dev/null && command -v ip >/dev/null; then
O=$W/siti_vecchi; cp -r "$C" "$O"; grep -rlIF "$C/" "$O" | xargs sed -i "s#$C/#$O/#g"
( cd "$O" && timeout 110 unshare -rnmp --fork --mount-proc bash vecchi.sh ) > "$O/out" 2>&1 &
( cd "$C" && timeout 110 unshare -rnmp --fork --mount-proc bash prova.sh ) > "$C/out" 2>&1; wait $!
g() { check "$1" grep -qx "$3" "$C/giro_$2"; }
s() { check "$1" grep -qx "$3" "$C/$2"; }
g "senza regole: passa tutto" spento 111111111111
check "senza regole: niente in più nel firewall, Suricata non serve" bash -c "! grep -q SITES '$C/spento' && grep -q '\"rules\": \[\]' '$C/spento.json'"
check "comandi sbagliati: rifiutati, nessun file creato" bash -c "[ \"\$(head -17 '$C/no.rc' | tr -d '\n')\" = 22111111212112122 ] || { tr -d '\n' < '$C/no.rc' >&2; false; } && ! grep -qx sites '$C/file_no'"
check "add: sito incollato dal browser" json add.json 'd["n"]==1' && check "add: scritta, non ancora attiva" json scritte.json 'd["rules"][0]["sites"]==["example.com"] and d["pending"] and not d["rules"][0]["loaded"]'
g "prima di apply non cambia niente" scritte 111111111111
g "origine, eccezione, sottodomini e porta: bloccato solo quello che deve" prima 001111110111
check "apply: niente saltato; attiva, e letta da Suricata" bash -c "grep -q '\"skipped\":\[\]' '$C/apply.json' && grep -q '\"loaded\": true' '$C/dopo.json' && grep -q '\"pending\": false' '$C/dopo.json' && grep -q '\"ready\":true' '$C/dopo.json'"
check "status: da salvare, poi salvate" bash -c "grep -q '\"saved\":false' '$C/nonsalvate.json' && grep -q '\"saved\":true' '$C/salvate.json'"
g "destinazione, app e porte: la regola che segnala non blocca" tre 001110110111
check "hits: chi, che sito, quale regola" json hits.json 'sorted((x["rule"],x["site"],x["from"],x["blocked"]>0) for x in d["hits"] if x["rule"]!="web8080")==[("no social","example.com","10.9.3.2",True),("spia","Facebook","10.9.3.2",False)] and any(x["rule"]=="web8080" for x in d["hits"])'
g "rollback: tornano le firme di prima" tornate 001111110111
g "edit e off: valgono dopo apply" cambiate 001111000111
g "avvio della macchina: quelle salvate" avvio 001111110111
g "insieme all'IPS: stesso effetto" ips 001111000111
check "gli avvisi dell'IPS non contano i siti" json ips_alerts.json 'not any("firewallo" in x["name"] for x in d["alerts"])'
check "riga sbagliata: saltata e detta" bash -c "grep -q 'wrong address' '$C/rotta.json' && grep -q 'sites: on|block|boh' '$C/rotta_apply.json'"
g "riga sbagliata: le altre valgono" rotta 001111000111
g "tolte tutte: passa tutto" tolte 111111111111
check "tolte tutte: niente resta, Suricata spento" bash -c "! grep -q SITES '$C/rispento' && grep -qx inactive '$C/stato_tolte'"
C=$O
s "blocchi vecchi: come sono sempre stati" v1 01100101
check "convert: due regole, con le loro porte" json convertiti.json '[(r["name"],r["from"],r["to"],r["proto"],r["port"],r["quic"],r["sites"]) for r in d["rules"]]==[("DMZ_TUTTA","10.9.2.0/24","10.9.1.2","any","any",True,["Facebook"]),("UFFICIO","10.9.3.0/24","any","tcp","80",False,["Facebook"])] or [r["name"] for r in d["rules"]]==["UFFICIO","DMZ_TUTTA"]'
check "convert: stesso traffico, prima e dopo apply e rollback" bash -c "for i in 2 3 4 5; do cmp '$C/v1' '$C/v'\$i || exit 1; done"
check "convert: dei vecchi blocchi non resta niente, e non se ne aggiungono" bash -c "! grep -q 'firewallo: \|jump dpi' '$C/resto_vecchi' && [ \"\$(tail -2 '$C/no.rc' | tr -d '\n')\" = 11 ]"
check "version restore: tornano i vecchi e le regole nuove si tolgono" json tornati.json 'd["rules"]==[] and d["old"]["blocked"]==["Facebook"] and sorted(d["old"]["networks"])==["DMZ_TUTTA","UFFICIO"]'
check "menù: regola scritta con le domande" grep -qx 'on|alert|10.9.3.0/24|any|tcp|443|noquic|YouTube,x.it|dal menu' "$C/wiz_riga"
check "Suricata fermo: detto in status" grep -q 'Suricata' "$C/fermo.json"
fi

echo "== Menù IPS"
prepare menu_ips; C=$W/menu_ips; mkdir -p "$C/bin"
cat > "$C/bin/firewallo-ctl" <<'A'
#!/bin/bash
echo "$*" >> chiamate; F=etc/firewallo/firewallo.conf
case "$1 $2" in
	"ips alert"|"ips block") sed -i '/^IPS_MODE=/d' $F; echo "IPS_MODE=\"$2\"" >> $F; echo "firewallo-ctl apply" ;;
	"ips off") sed -i '/^IPS_MODE=/d' $F; echo "firewallo-ctl apply" ;;
	"ips update") echo x > firme ;;
	"ips zone") . $F; [ "$4" = on ] && Z="$IPS_ZONES $3" || Z=${IPS_ZONES//$3/}; sed -i '/^IPS_ZONES=/d' $F; echo "IPS_ZONES=\"$(echo $Z)\"" >> $F; echo "firewallo-ctl apply" ;;
esac
A
chmod +x "$C/bin/firewallo-ctl"
( cd "$C" && PATH="$C/bin:$PATH" bash -c '. usr/share/firewallo/lib/wiz.lib; . usr/share/firewallo/lib/firewallo.lib; . usr/share/firewallo/lib/menu.lib; IPS_RULES=firme; fw_running() { true; }
ips <<< $'"'"'1\n1\n4\n4\n\ns\nboh\n2\nn\n2\ns\nn\n5\nn\n\n'"'"'' ) > "$C/menu" 2>&1
check "menù IPS: scarica le firme, accende, sceglie il traffico, blocca solo con conferma, spegne" bash -c "[ \"\$(paste -sd, '$C/chiamate')\" = 'ips update,ips alert,ips zone wan2fw on,ips zone lan2wan on,ips zone lan2wan off,apply 60,rollback,ips block,ips off' ] || { cat '$C/chiamate' '$C/menu'; false; }"

echo "== Strumenti di rete"
# setpriv finto: in una rete isolata senza root l'utente nobody non c'è. ping finto: si comanda con il nome del server
prepare tools; C=$W/tools; mkdir "$C/bin"
cat > "$C/bin/setpriv" <<'A'
#!/bin/bash
echo "$*" >> setpriv.log
while [[ "$1" == --* ]]; do shift; done
exec "$@"
A
cat > "$C/bin/ping" <<'A'
#!/bin/bash
echo "$*" >> ping.log
case "${@: -1}" in
    lento) trap 'echo riassunto; exit 0' INT; for i in {1..200}; do echo "giro $i"; sleep 0.1; done ;;
    sordo) trap '' INT TERM; for i in {1..200}; do sleep 0.1; done ;;
    tanto) yes 'riga "con" \\ virgolette' ;;
    *) echo uno; echo due >&2; exit 3 ;;
esac
A
printf '#!/bin/bash\necho "$*"\n' > "$C/bin/traceroute"
chmod +x "$C"/bin/*
cat > "$C/prova.sh" <<'A'
export PATH="$PWD/bin:$PATH"; ctl() { usr/sbin/firewallo-ctl "$@"; }
no() { ctl --json tool "$@" > no.out 2>&1; echo "$? $*" >> no.rc; cat no.out >> no.json; }
finito() { for i in {1..60}; do ctl --json tool read $1 | grep -q '"running":false' && return; sleep 0.1; done; }
ip link set lo up; T=run/firewallo/tools
ctl --json tool > elenco.json
a=$(ctl tool start ping corto count 3 size 9); finito $a; ctl --json tool read $a > corto.json; ctl --json tool read $a 4 > salto.json; stat -c %a $T $T/$a $T/$a/out > modi
for x in 'ping' 'ping a;b' 'ping $(id)' 'ping corto count 101' 'ping corto from ..' 'ping corto from nonce' 'ping corto forte si' 'ping corto count' 'boh x' 'iperf h udp 0' 'port h' 'port h 70000' 'route nome' 'route 10.0.0.0/8' 'connections host a' 'dns' 'dns x A @y'; do no start $x; done
no start; no start ping -f; no start ping 'a b'; no read ../../etc; no read 0123456789ab; no read $a -1; no stop x; no boh
wc -l < ping.log > lanciati
l=$(ctl tool start ping lento); s=$(ctl tool start ping sordo); ctl tool start ping lento > id3; ctl tool start ping lento > id4; no start ping quinto
ctl --json tool > quattro.json; sleep 0.4; ctl --json tool read $l > gira.json
date +%s%N > t0; ctl --json tool stop $l > ferma.json; ctl --json tool read $l > fermo.json; date +%s%N > t1
ctl tool stop $s > sordo.out; ctl --json tool read $s > sordo.json; ctl tool stop $(cat id3) > /dev/null; ctl tool stop $(cat id4) > /dev/null
b=$(ctl tool start ping tanto); finito $b; date +%s%N > t2; ctl --json tool read $b > tanto.json; date +%s%N > t3
ip link add w1 type dummy; ip addr add 10.1.0.1/24 dev w1; ip link set w1 up; ip link add l1 type dummy; ip addr add 10.2.0.1/24 dev l1; ip link set l1 up
echo '3|riserva|w1||' > run/firewallo/sdwan; for x in w1 l1; do r=$(ctl tool start ping corto from $x); finito $r; done; tail -2 ping.log > segno
tail -2 setpriv.log | sed 's/ ping .*//' > utente
r=$(ctl tool start route 10.1.0.9 from 10.2.0.7); finito $r; ctl tool read $r > rotta
r=$(ctl tool start trace corto from w1); finito $r; ctl tool read $r > traccia
r=$(ctl tool start port 127.0.0.1 9); finito $r; ctl --json tool read $r > porta.json
for i in {10..32}; do cp -r $T/$a $T/aaaaaaaaaa$i; done; ctl tool start ping corto > /dev/null; ls $T | grep -v lock | wc -l > restano
r=$(ls -t $T | grep -v lock | sed -n 5p); touch -d '2 hours ago' $T/$r; r2=$(ctl tool start ping corto); [ -e $T/$r ]; echo $? > vecchio
A
json() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not ($2))" "$C/$1"; }
( cd "$C" && unshare -rn bash prova.sh ) > "$C/out" 2>&1
check "elenco: strumenti, presenti e pacchetti" json "elenco.json" 'len(d["tools"]) == 9 and d["running"] == [] and all(set(t) == {"name", "present", "package"} for t in d["tools"]) and [t["package"] for t in d["tools"] if t["name"] == "mtr"] == ["mtr-tiny"]'
check "uscita, errori compresi, e codice" json "corto.json" 'd["tool"] == "ping" and d["running"] is False and d["exit"] == 3 and d["text"] == "uno\ndue\n" and d["size"] == 8 and d["truncated"] is False'
check "lettura dal punto in cui si era" json "salto.json" 'd["text"] == "due\n" and d["size"] == 8'
check "file leggibili solo da root" bash -c "[ \"\$(paste -sd' ' '$C/modi')\" = '700 700 600' ]"
check "parole sbagliate: rifiutate, niente parte" bash -c "[ \$(wc -l < '$C/no.rc') = 26 ] && ! grep -q '^0' '$C/no.rc' && [ \$(grep -c '\"ok\":false' '$C/no.json') = 26 ] && grep -qx 1 '$C/lanciati' || { cat '$C/no.rc' '$C/no.json' '$C/lanciati'; false; }"
check "al massimo quattro insieme" bash -c "grep -q '^1 start ping quinto' '$C/no.rc' && [ \$(grep -o '\"id\"' '$C/quattro.json' | wc -l) = 4 ]"
check "si legge mentre gira" json "gira.json" 'd["running"] is True and d["exit"] is None and d["text"].startswith("giro 1\n")'
check "stop: subito, con il riassunto" bash -c "grep -q '\"ok\":true' '$C/ferma.json' && grep -q '\"running\":false.*riassunto' '$C/fermo.json' && [ \$(( (\$(cat '$C/t1') - \$(cat '$C/t0')) / 1000000 )) -lt 2500 ] || { cat '$C/ferma.json' '$C/fermo.json'; false; }"
check "stop: anche uno che non vuole" json "sordo.json" 'd["running"] is False'
check "uscita troppo lunga: tagliata, e si legge in fretta" bash -c "python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d[\"truncated\"] and d[\"size\"] == 262144 == len(d[\"text\"])' '$C/tanto.json' && [ \$(( (\$(cat '$C/t3') - \$(cat '$C/t2')) / 1000000 )) -lt 3000 ]"
check "da una linea SD-WAN: con il suo segno, le altre senza" bash -c "grep -q -- '-I w1 -m 50331648 corto' '$C/segno' && tail -1 '$C/segno' | grep -q -- '-I l1 corto' || { cat '$C/segno'; false; }"
check "utente senza privilegi; per il segno solo i permessi di rete" bash -c "tail -1 '$C/utente' | grep -q -- '--reuid=nobody.*--bounding-set=-all,+net_raw\$' && head -1 '$C/utente' | grep -q -- '--bounding-set=-all,+net_raw,+net_admin\$' || { cat '$C/utente'; false; }"
check "rotta di un'altra macchina: come se arrivasse dalla sua rete" grep -q '10.1.0.9 from 10.2.0.7 dev w1' "$C/rotta"
check "traceroute: con i ping, che il firewall lascia uscire" grep -qx -- "-I -n -w 2 -i w1 --fwmark=50331648 corto" "$C/traccia"
check "porta chiusa" json "porta.json" 'd["exit"] == 1 and "refused" in d["text"]'
check "ne restano venti, i vecchi vanno via" bash -c "[ \$(cat '$C/restano') -le 20 ] && [ \$(cat '$C/restano') -ge 19 ] && grep -qx 1 '$C/vecchio' || { cat '$C/restano' '$C/vecchio'; false; }"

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
mkdir "$W/cc_bin"; printf '#!/bin/bash\n[ "$*" = "-x firewalld" ]\n' > "$W/cc_bin/pgrep"; chmod +x "$W/cc_bin/pgrep"
printf 'ENABLED=no\n' > "$W/ufw_no"; printf 'ENABLED=yes\n' > "$W/ufw_si"; RETI=('LANIF="ens18"' 'WANIF="ens19"' 'DMZIF=""' 'VPNIF=""')
cc spento "ens18 ens19" "${RETI[@]}" "UFW_CONF=$W/ufw_no"; cc ufw "ens18 ens19" "${RETI[@]}" "UFW_CONF=$W/ufw_si"; cc due "ens18 ens19" "${RETI[@]}" "UFW_CONF=$W/ufw_si" "PATH=$W/cc_bin:$PATH"
check "altro firewall: avviso solo se ufw o firewalld sono accesi" bash -c "[ \"\$(cat '$W/cc_spento/out')\" = rc=0 ] && grep -q 'altro firewall.*: ufw$' '$W/cc_ufw/out' && grep -q ': ufw firewalld$' '$W/cc_due/out'"
ed() { env -u VISUAL -u EDITOR PATH="$W/ed:/usr/bin:/bin" "$@" bash -c "$(sed -n '/^choose_editor ()/,/^}/p' "$REPO/usr/sbin/firewallo"); choose_editor; echo \"\$EDITOR\""; }
mkdir "$W/ed"; printf '#!/bin/sh\n' | tee "$W/ed/mio" > "$W/ed/finto"; chmod +x "$W"/ed/*; ln -s finto "$W/ed/editor"
{ ed; ed EDITOR="mio -n"; ed EDITOR=mio VISUAL=finto; ed EDITOR=non_esiste; } > "$W/ed.txt"
check "editor: VISUAL, EDITOR con opzioni, poi quello del sistema" bash -c "[ \"\$(sed 's|.*/||' '$W/ed.txt' | tr '\n' ,)\" = 'finto,mio -n,finto,finto,' ] || { cat '$W/ed.txt'; false; }"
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
    # un aggiornamento che ferma il timer dell'IPS deve anche riavviarlo, il servizio non si tocca
    dpkg-deb -e "$W/nuova.deb" "$W/ctl"
    check "aggiornamento: il timer dell'IPS riparte" grep -qE "deb-systemd-invoke \\\$_dh_action .*'firewallo-ips.timer'" "$W/ctl/postinst"
    check "aggiornamento: firewallo.service e le unità senza riavvio non vengono fermate" bash -c "! grep -qE \"deb-systemd-invoke stop .*'(firewallo|firewallo-ips)\\.(service|timer)'\" '$W/ctl/preinst'"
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
