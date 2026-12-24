#!/bin/bash
# Prova del DPI (Suricata) su un firewall vero, in reti isolate: client -> router -> server.
# Il router ha le catene DPI di firewallo.lib e un Suricata suo, con suricata.yaml del repository.
# Il firewall dell'host, il suo Suricata e la sua configurazione non vengono toccati.
# Serve: root via SSH, suricata, openssl, python3 sull'host.
# uso: tests/dpi.sh 10.81.81.99     (KEEP=1 lascia sull'host i file della prova)
H=${1:?uso: tests/dpi.sh host}
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
D=/root/firewallo-dpitest
ssh -o BatchMode=yes "root@$H" "rm -rf $D; mkdir -p $D" || exit 1
scp -q "$REPO/usr/share/firewallo/lib/firewallo.lib" "$REPO/usr/share/firewallo/data/dpi_services" \
    "$REPO/etc/firewallo/suricata/suricata.yaml" "root@$H:$D/" || exit 1
ssh -o BatchMode=yes "root@$H" "KEEP=$KEEP bash -s" <<'REMOTE'
D=/root/firewallo-dpitest; P=fwdpi; cd $D || exit 1
export PATH=$PATH:/usr/sbin:/sbin
FAILED=0
ok() { echo "  OK      $1"; }
ko() { echo "  ERRORE  $1"; FAILED=1; }
cleanup() {
    [ -f $D/s.pid ] && kill "$(cat $D/s.pid)" 2>/dev/null
    pkill -f "$D/" 2>/dev/null; sleep 1
    for n in cl rt sv; do ip netns del $P$n 2>/dev/null; done
    if [ "$KEEP" = 1 ]; then echo "File della prova lasciati in $D"; else rm -rf $D; fi
}
trap cleanup EXIT
for c in suricata openssl python3 nft; do command -v $c >/dev/null || { echo "ERRORE: manca $c"; exit 1; }; done
echo "Suricata: $(suricata -V | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"

# Reti: client 10.9.1.2 -> router 10.9.1.1/10.9.2.1 -> server 10.9.2.2 e 10.9.2.3
for n in cl rt sv; do ip netns add $P$n; ip -n $P$n link set lo up; done
ip link add ${P}a netns ${P}cl type veth peer name ${P}b netns ${P}rt
ip link add ${P}c netns ${P}rt type veth peer name ${P}d netns ${P}sv
ip -n ${P}cl addr add 10.9.1.2/24 dev ${P}a; ip -n ${P}cl link set ${P}a up; ip -n ${P}cl route add default via 10.9.1.1
ip -n ${P}rt addr add 10.9.1.1/24 dev ${P}b; ip -n ${P}rt link set ${P}b up
ip -n ${P}rt addr add 10.9.2.1/24 dev ${P}c; ip -n ${P}rt link set ${P}c up
ip -n ${P}sv addr add 10.9.2.2/24 dev ${P}d; ip -n ${P}sv addr add 10.9.2.3/24 dev ${P}d; ip -n ${P}sv link set ${P}d up
ip -n ${P}sv route add default via 10.9.2.1
ip netns exec ${P}rt sysctl -qw net.ipv4.ip_forward=1

# Router: come firewallo, FORWARD con policy drop, stato, poi la catena di zona; la zona non permette TCP 8443
DPI_RULES=$D/rules/block.rules DPI_SERVICES=$D/dpi_services DPI_FILE=$D/dpi
. $D/firewallo.lib > /dev/null 2>&1
NFT="ip netns exec ${P}rt nft"   #dopo la libreria: carica firewallo.conf dell'host, che ha il suo NFT
$NFT add table inet filter
$NFT "add chain inet filter FORWARD { type filter hook forward priority 0; policy drop; }"
$NFT add chain inet filter lan2wan
$NFT add chain inet filter dpi
$NFT add rule inet filter FORWARD ct state established,related counter accept
$NFT add rule inet filter FORWARD iifname ${P}b oifname ${P}c counter jump lan2wan
$NFT add rule inet filter lan2wan tcp dport '{ 80, 443 }' counter accept
$NFT add rule inet filter lan2wan udp dport '{ 53, 443 }' counter accept
# Regola del wizard di oggi (TCP e UDP, blocco QUIC) verso 10.9.2.2 e regola delle versioni vecchie verso 10.9.2.3
dpi_rule 10.9.1.0/24 10.9.2.2/32 both any any NUOVA quic > $D/dpi
dpi_rule 10.9.1.0/24 10.9.2.2/32 tcp any 8443 ZONA_NEGA >> $D/dpi
echo 'nft "insert rule inet filter FORWARD ip saddr 10.9.1.0/24 ip daddr 10.9.2.3 tcp sport 1-65535 tcp dport 443 counter jump dpi comment \"VECCHIA\""' >> $D/dpi
( nft() { $NFT "$@"; }; . $D/dpi ) || ko "caricamento delle regole DPI"
dpi_chains
#Solo per la prova: conta i pacchetti verso 8443 che arriverebbero alla coda
$NFT insert rule inet filter dpi_queue tcp dport 8443 counter comment '"VERSO_8443"'
queued8443() { $NFT list chain inet filter dpi_queue | grep VERSO_8443 | grep -oE 'packets [0-9]+' | grep -oE '[0-9]+'; }

# Suricata del router con suricata.yaml del repository e i blocchi del wizard
mkdir -p $D/rules $D/log; : > $DPI_RULES
suricata_block Facebook; suricata_block DNS
sed -e "s|/etc/firewallo/suricata|$D/rules|" -e "s|/var/log/firewallo/suricata/|$D/log/|" -e "/^unix-command:/,/enabled:/ s/enabled: yes/enabled: no/" $D/suricata.yaml > $D/s.yaml
start_suricata() {
    rm -f $D/log/suricata.log
    ip netns exec ${P}rt suricata -q 0 -c $D/s.yaml --pidfile $D/s.pid -D > $D/s.out 2>&1
    for i in $(seq 1 60); do grep -qi 'engine started' $D/log/suricata.log 2>/dev/null && return 0; sleep 1; done
    cat $D/s.out $D/log/suricata.log 2>/dev/null | tail -5; return 1
}
start_suricata && ok "Suricata parte con suricata.yaml di firewallo" || ko "Suricata parte con suricata.yaml di firewallo"
grep -q '0 rules failed' $D/log/suricata.log && ok "regole del wizard valide ($(grep -c . $DPI_RULES))" || ko "regole del wizard valide"

# Server: TLS su 443 e 8443 (uno nuovo per ogni prova), DNS ed echo UDP 443 in python
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=t -keyout $D/k -out $D/c -days 1 2>/dev/null
cat > $D/udp.py <<'PY'
import socket, sys, threading
def serve(port, dns):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(('0.0.0.0', port))
    while True:
        d, a = s.recvfrom(1500)
        if dns:
            d = d[:2] + b'\x81\x80' + d[4:6] + b'\x00\x01\x00\x00\x00\x00' + d[12:] + b'\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\x01\x02\x03\x04'
        s.sendto(d, a)
threading.Thread(target=serve, args=(53, True), daemon=True).start()
serve(443, False)
PY
cat > $D/ask.py <<'PY'
import socket, sys, struct
host, port, kind = sys.argv[1], int(sys.argv[2]), sys.argv[3]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3); s.connect((host, port))
if kind == 'dns':
    q = struct.pack('>HHHHHH', 0x1234, 0x0100, 1, 0, 0, 0) + b''.join(bytes([len(p)]) + p.encode() for p in 'example.org'.split('.')) + b'\x00\x00\x01\x00\x01'
else:
    q = b'\xc0' + b'\x00' * 1199   # sembra un Initial QUIC
try:
    s.send(q); s.recv(1500); print('PASSA')
except ConnectionRefusedError:
    print('RIFIUTATO')
except socket.timeout:
    print('BLOCCATO')
PY
ip netns exec ${P}sv python3 $D/udp.py > /dev/null 2>&1 &
sleep 1
tls() { # ip porta sni
    pkill -f "s_server -accept $2 .*$D/" 2>/dev/null; sleep 0.3
    ip netns exec ${P}sv openssl s_server -accept $2 -cert $D/c -key $D/k -www -quiet > /dev/null 2>&1 &
    sleep 0.7
    if ip netns exec ${P}cl timeout 6 bash -c "printf 'GET / HTTP/1.0\r\n\r\n' | openssl s_client -connect $1:$2 -servername $3 -quiet 2>/dev/null" | grep -q 'HTTP/1.0 200'; then echo PASSA; else echo BLOCCATO; fi
}
is() { [ "$2" = "$3" ] && ok "$1" || ko "$1 (atteso $3, ottenuto $2)"; }

echo "== DPI con Suricata acceso"
is "example.org passa" "$(tls 10.9.2.2 443 example.org)" PASSA
is "www.facebook.com bloccato" "$(tls 10.9.2.2 443 www.facebook.com)" BLOCCATO
is "facebook.com bloccato" "$(tls 10.9.2.2 443 facebook.com)" BLOCCATO
is "static.xx.fbcdn.net bloccato" "$(tls 10.9.2.2 443 static.xx.fbcdn.net)" BLOCCATO
is "notfacebook.com passa" "$(tls 10.9.2.2 443 notfacebook.com)" PASSA
is "facebook.com.example.org passa" "$(tls 10.9.2.2 443 facebook.com.example.org)" PASSA
is "regola DPI delle versioni vecchie: facebook bloccato" "$(tls 10.9.2.3 443 www.facebook.com)" BLOCCATO
is "DNS (UDP) bloccato dal blocco DNS" "$(ip netns exec ${P}cl python3 $D/ask.py 10.9.2.2 53 dns)" BLOCCATO
is "QUIC (UDP 443) rifiutato" "$(ip netns exec ${P}cl python3 $D/ask.py 10.9.2.2 443 quic)" RIFIUTATO
is "TCP 8443, negato dalla zona: non passa" "$(tls 10.9.2.2 8443 example.org)" BLOCCATO
is "TCP 8443, negato dalla zona: non arriva a Suricata" "$(queued8443)" 0
grep -q '"signature":"firewallo: Facebook"' $D/log/eve.json 2>/dev/null && ok "blocchi registrati in eve.json" || ko "blocchi registrati in eve.json"

echo "== Ricarica delle regole (SIGUSR2)"
suricata_unblock Facebook
kill -USR2 "$(cat $D/s.pid)"
for i in $(seq 1 30); do [ "$(grep -c 'rule reload complete\|Reloading rules: done\|reload complete' $D/log/suricata.log)" -gt 0 ] && break; sleep 1; done
sleep 1
is "dopo lo sblocco www.facebook.com passa" "$(tls 10.9.2.2 443 www.facebook.com)" PASSA

echo "== Suricata riavviato con una connessione aperta"
pkill -f "s_server -accept 443 .*$D/" 2>/dev/null; sleep 0.3
ip netns exec ${P}sv openssl s_server -accept 443 -cert $D/c -key $D/k -www -quiet > /dev/null 2>&1 &
sleep 0.7; rm -f $D/vai
#Si collega subito, la richiesta parte solo dopo il riavvio di Suricata
( for i in $(seq 1 90); do [ -f $D/vai ] && break; sleep 0.5; done; printf 'GET / HTTP/1.0\r\n\r\n'; sleep 5 ) |
    ip netns exec ${P}cl timeout 60 openssl s_client -connect 10.9.2.2:443 -servername example.org -quiet > $D/aperta 2>/dev/null &
APERTA=$!; sleep 2
SPID=$(cat $D/s.pid); kill "$SPID"; for i in $(seq 1 20); do kill -0 "$SPID" 2>/dev/null || break; sleep 1; done
start_suricata || ko "Suricata riparte"
touch $D/vai; wait $APERTA
is "la connessione già aperta continua" "$(grep -q 'HTTP/1.0 200' $D/aperta && echo PASSA || echo BLOCCATO)" PASSA
is "quelle nuove passano" "$(tls 10.9.2.2 443 example.org)" PASSA
is "quelle nuove sono ancora controllate (DNS)" "$(ip netns exec ${P}cl python3 $D/ask.py 10.9.2.2 53 dns)" BLOCCATO

echo "== Suricata fermo"
SPID=$(cat $D/s.pid); kill "$SPID"; for i in $(seq 1 20); do kill -0 "$SPID" 2>/dev/null || break; sleep 1; done
is "il traffico passa (bypass)" "$(tls 10.9.2.2 443 example.org)" PASSA

echo
if [ $FAILED = 0 ]; then echo "RISULTATO: OK"; else echo "RISULTATO: ERRORE"; grep -iE 'error|warn' $D/log/suricata.log | tail -5; exit 1; fi
REMOTE
