#!/bin/bash
# Prova il traffico reale attraverso Firewallo, da un PC della LAN che lo usa come gateway.
# Non servono root né modifiche: fa solo richieste verso Internet.
# I valori attesi sono quelli della configurazione predefinita (DNS1=8.8.8.8, porte di lan2wan).
# uso: tests/gateway.sh <ip di Firewallo>     es. tests/gateway.sh 10.81.81.99
export LC_ALL=C
GW=$1
[ -n "$GW" ] || { echo "uso: $0 <ip di Firewallo>"; exit 2; }
for c in ip curl ping python3 timeout; do
    command -v $c >/dev/null || { echo "ERRORE: manca il comando $c"; exit 2; }
done

# Senza questo controllo si rischia di provare un altro gateway
for d in 8.8.8.8 9.9.9.9 198.41.0.4 1.1.1.1; do
    ip route get $d 2>/dev/null | grep -q "via $GW " || { echo "ERRORE: $d non passa da $GW, la prova non sarebbe valida"; exit 2; }
done

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
N=0
# Ogni controllo gira per conto suo; i risultati si stampano in ordine alla fine
check() {
    local f d=$1; shift; N=$((N+1)); f=$W/$(printf %02d $N)
    { if "$@" >/dev/null 2>&1; then echo "  OK      $d"; else echo "  ERRORE  $d"; fi > "$f"; } &
}
tcp()    { timeout 6 bash -c "exec 3<>/dev/tcp/$1/$2"; }
no_tcp() { ! tcp "$1" "$2"; }
site()   { curl -sf -o /dev/null -m 15 "$1"; }
dns() { # server richieste risposte_minime risposte_massime
    python3 -I - "$@" <<'P'
import os,socket,struct,sys,time
srv,n,lo,hi=sys.argv[1],*map(int,sys.argv[2:])
S=[];ok=0
for _ in range(n):
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.settimeout(3)
    q=os.urandom(2)+struct.pack('>HHHHH',0x100,1,0,0,0)+b'\x06debian\x03org\x00'+struct.pack('>HH',1,1)
    s.sendto(q,(srv,53)); S.append((s,q[:2])); time.sleep(.05)
end=time.time()+3
for s,i in S:
    s.settimeout(max(.01,end-time.time()))
    try: ok+=s.recv(512)[:2]==i
    except OSError: pass
sys.exit(not lo<=ok<=hi)
P
}

echo "== Traffico attraverso $GW"
check "DNS configurato: 40 richieste ravvicinate, nessun blocco" dns 8.8.8.8 40 38 40
check "DNS root server: risponde"                dns 198.41.0.4 5 4 5
check "DNS non configurato (9.9.9.9): bloccato"  dns 9.9.9.9 5 0 0
check "sito https"                               site https://www.debian.org
check "sito http"                                site http://deb.debian.org
check "porta 22 verso Internet: aperta"          tcp github.com 22
check "porta 853 verso Internet: bloccata"       no_tcp 1.1.1.1 853
check "porta 8080 verso Internet: bloccata"      no_tcp portquiz.net 8080
check "ping"                                     ping -c3 -i0.3 -W2 8.8.8.8
wait
cat "$W"/*
echo
if grep -q ERRORE "$W"/*; then echo "RISULTATO: ERRORE"; exit 1; fi
echo "RISULTATO: OK"
