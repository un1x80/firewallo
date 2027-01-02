# firewallo-ctl, guida pratica

`firewallo-ctl` fa da riga di comando tutto quello che fa il menu `firewallo`, senza domande. Questa guida parte dalle cose da fare.
L'elenco completo delle opzioni è in `man firewallo-ctl` (in inglese) e in `firewallo-ctl --help`.

I comandi vanno dati da root. Negli esempi:

| | Interfaccia | Rete |
|---|---|---|
| LAN | `ens18` | 192.168.1.0/24 |
| DMZ | `ens20` | 192.168.2.0/24 |
| Internet (WAN) | `ppp0`, di riserva `ens22` | |

Cambia nomi e indirizzi con i tuoi: `firewallo-ctl conf` mostra quelli configurati.

- [Da sapere prima](#da-sapere-prima)
- [Attivare una modifica senza chiudersi fuori](#attivare-una-modifica-senza-chiudersi-fuori)
- [Guardare come è messo il firewall](#guardare-come-è-messo-il-firewall)
- [Aprire una porta](#aprire-una-porta)
- [Scrivere regole](#scrivere-regole)
- [Ping e ICMP](#ping-e-icmp)
- [Pubblicare un server su internet](#pubblicare-un-server-su-internet)
- [Regole per paese](#regole-per-paese)
- [Bloccare siti e app](#bloccare-siti-e-app)
- [IPS](#ips)
- [Due linee internet (SD-WAN)](#due-linee-internet-sd-wan)
- [Rotte statiche](#rotte-statiche)
- [Limiti contro i flood](#limiti-contro-i-flood)
- [Tornare indietro e fare copie](#tornare-indietro-e-fare-copie)
- [Strumenti di rete](#strumenti-di-rete)
- [Usarlo negli script](#usarlo-negli-script)
- [Se qualcosa non funziona](#se-qualcosa-non-funziona)

## Da sapere prima

**Le zone.** Ogni regola sta in una zona, che dice da dove parte il traffico e dove va:

| Zona | Traffico |
|---|---|
| `lan2wan` | dalla LAN verso internet |
| `lan2fw` | dalla LAN al firewall stesso, per esempio SSH |
| `wan2fw` | da internet al firewall |
| `wan2dmz` | da internet alla DMZ |
| `fw2wan` | dal firewall verso internet |

Le altre si leggono allo stesso modo, con `lan`, `wan`, `dmz`, `vpns` e `fw`.

**Quello che non è permesso è chiuso.** Le risposte a una connessione permessa passano da sole: non serve una regola per il ritorno.

**La prima regola che corrisponde vince.** Per questo conta l'ordine.

**Scrivere una regola non la attiva.** I comandi cambiano i file in `/etc/firewallo`. Le regole in funzione cambiano con `apply`.

## Attivare una modifica senza chiudersi fuori

```bash
firewallo-ctl apply       # carica le regole, in prova per 60 secondi
firewallo-ctl confirm     # va tutto bene: tienile
firewallo-ctl save        # caricale anche al riavvio
```

Se non dai `confirm` entro 60 secondi tornano le regole di prima, anche se la connessione è caduta.
Quindi, se lavori da lontano, dopo `apply` **apri una seconda connessione SSH**: se entri, conferma.

```bash
firewallo-ctl apply 300   # più tempo per provare: 5 minuti
firewallo-ctl rollback    # non va: torna subito a prima
```

Negli esempi che seguono `apply`, `confirm` e `save` non sono ripetuti: servono quasi sempre, e dove non servono è scritto.

> **Attenzione:** `firewallo-ctl stop` e `firewallo-ctl reset` non chiudono il firewall, lo **aprono**: passa tutto.

## Guardare come è messo il firewall

```bash
firewallo-ctl status              # acceso o fermo, salvato o no, problemi trovati
firewallo-ctl list                # porte e regole di tutte le zone
firewallo-ctl list lan2wan        # solo una zona, con il numero di ogni regola
firewallo-ctl logs 1h             # le ultime righe di log, dell'ultima ora
firewallo-ctl logs 1d 192.168.1.50   # quelle di un giorno che parlano di quel PC
firewallo-ctl last-start          # cosa ha detto l'ultimo avvio
firewallo-ctl ruleset             # le regole nftables in funzione
```

I log tengono al massimo le ultime 500 righe che corrispondono.

## Aprire una porta

Per tutti quelli della zona:

```bash
firewallo-ctl port add lan2wan tcp 8443     # la LAN può andare su internet alla porta 8443
firewallo-ctl port add lan2fw tcp 9090      # un servizio del firewall, raggiungibile dalla LAN
firewallo-ctl port del lan2wan tcp 8443     # richiudila
```

Solo per qualcuno, serve una regola:

```bash
firewallo-ctl add wan2fw tcp 22 from 203.0.113.5 comment "ssh dal mio ufficio"
```

## Scrivere regole

La forma è: zona, protocollo, porta, poi quello che serve. Se non scrivi l'azione, il traffico è permesso.

```bash
# un PC non va su internet
firewallo-ctl add lan2wan rule "ip saddr 192.168.1.50 counter drop"

# un solo PC raggiunge il database in DMZ
firewallo-ctl add lan2dmz tcp 5432 from 192.168.1.10 to 192.168.2.20 comment "database"

# più porte di fila
firewallo-ctl add lan2wan udp 10000-20000 comment "telefonia"

# scrivi nei log chi prova, e rifiuta
firewallo-ctl add lan2wan tcp 25 log reject comment "posta diretta"

# una regola nftables scritta a mano
firewallo-ctl add lan2wan rule "udp length 100 drop"
```

`drop` butta via il pacchetto in silenzio, `reject` avvisa chi l'ha mandato. Dentro la rete `reject` è più comodo: il programma
dà subito errore invece di aspettare.

Le regole si guardano prima delle porte aperte con `port add`: il PC dell'esempio resta fermo anche sulle porte aperte a tutti.
Fa eccezione il DNS, che verso i server scritti in `firewallo.conf` passa sempre.

Senza indirizzi la regola vale per IPv4 e IPv6. Con un indirizzo IPv4 vale solo per IPv4: se usi anche IPv6, quel PC va fermato pure lì.

**Cambiare, spostare, cancellare.** I numeri sono quelli di `firewallo-ctl list <zona>`:

```bash
firewallo-ctl edit lan2wan 1 tcp 443 from 192.168.1.50   # riscrive la regola 1, che resta al suo posto
firewallo-ctl move lan2wan 3 1                           # la regola 3 diventa la prima
firewallo-ctl del lan2wan 2                              # cancella la regola 2
```

Dopo un `del` i numeri delle regole seguenti cambiano: se ne cancelli più di una, rifai `list` ogni volta.

## Ping e ICMP

Di serie i ping sono aperti, tranne da internet verso LAN, DMZ e VPN, e dalla DMZ verso LAN e VPN. Una regola della zona vale di più.

```bash
# il firewall non risponde ai ping da internet, tranne che a un indirizzo
firewallo-ctl add wan2fw icmp ping from 203.0.113.5
firewallo-ctl add wan2fw icmp ping drop

# la DMZ può pingare la LAN
firewallo-ctl add dmz2lan icmp ping

# niente ICMP da un PC verso internet
firewallo-ctl add lan2wan icmp any from 192.168.1.50 drop
```

L'ordine conta: prima chi può, poi il blocco.

I tipi sono:

| Tipo | Cos'è |
|---|---|
| `ping` | la richiesta di ping |
| `unreachable` | destinazione non raggiungibile |
| `time-exceeded` | tempo scaduto, lo usa traceroute |
| `parameter-problem` | pacchetto sbagliato |
| `redirect` | cambio di strada |
| `timestamp` | richiesta dell'ora, solo IPv4 |
| `other` | tutti gli altri; serve un indirizzo |
| `any` | tutto l'ICMP |

Passano sempre, qualunque regola tu scriva: quello che serve a IPv6 nella rete locale, i messaggi sulla dimensione dei pacchetti,
gli errori delle connessioni già aperte e i ping mandati dal firewall.

Anche una regola senza protocollo vale per i ping: "blocca tutto da 192.168.1.50" ferma pure quelli.

## Pubblicare un server su internet

Servono **due cose**: l'inoltro della porta e una regola che permetta il traffico.

```bash
# 1. quello che arriva sulla 443 va al server web in DMZ
firewallo-ctl nat dnat ppp0 tcp 443 192.168.2.10 comment "web"
# 2. e il firewall lo lascia passare
firewallo-ctl add wan2dmz tcp 443 to 192.168.2.10 comment "web"
```

Se la porta dentro è diversa, nella regola va quella **interna**:

```bash
firewallo-ctl nat dnat ppp0 tcp 8022 192.168.2.10 toport 22 from 203.0.113.5 comment "ssh server"
firewallo-ctl add wan2dmz tcp 22 from 203.0.113.5 to 192.168.2.10 comment "ssh server"
```

Se il server è nella LAN la zona è `wan2lan`. Con due linee internet serve un inoltro per ogni interfaccia.

Per vederli e cancellarli:

```bash
firewallo-ctl nat
firewallo-ctl nat del 1
```

**Uscire su internet.** Per le reti scritte in `LANRANGE` il NAT è automatico. Per un'altra rete:

```bash
firewallo-ctl nat masquerade ppp0 192.168.30.0/24 comment "rete ospiti"
```

## Regole per paese

Sono spente finché non le accendi. `geo on` scarica gli elenchi degli indirizzi, che poi si aggiornano da soli una volta al mese.

```bash
firewallo-ctl geo on
firewallo-ctl geo accept wan2fw from IT udp dport 51820 comment "vpn"   # la VPN solo dall'Italia
firewallo-ctl geo block wan2dmz from RU,CN                              # blocca due paesi
firewallo-ctl geo block wan2dmz from '!IT'                              # blocca tutti tranne l'Italia
firewallo-ctl geo                                                       # regole e data degli elenchi
```

Un blocco va davanti alle altre regole della zona. Scrivi `'!IT'` tra apici, altrimenti la shell può interpretare il punto esclamativo.

Vale anche per le porte inoltrate:

```bash
firewallo-ctl nat dnat ppp0 tcp 8443 192.168.2.10 from geo:IT
```

Anche qui serve la regola che permette il traffico, per esempio `firewallo-ctl add wan2dmz tcp 8443 to 192.168.2.10`.

Il paese di un indirizzo è una stima e si aggira facilmente: serve a ridurre il rumore, non come unica protezione.

> Con `geo off` le regole restano scritte ma non valgono: le porte aperte a un paese si chiudono, **i paesi bloccati tornano a passare**.

## Bloccare siti e app

Funzione sperimentale, solo IPv4. Serve Suricata installato.

```bash
firewallo-ctl sites services                                     # le app che conosce
firewallo-ctl sites add "niente social" block Facebook,example.com from 192.168.1.0/24,!192.168.1.5
firewallo-ctl sites add "controllo" alert example.org from 192.168.1.0/24   # segnala e basta
firewallo-ctl sites                                              # le regole, e se sono attive
firewallo-ctl sites hits 1d                                      # cosa hanno fermato in un giorno
firewallo-ctl sites off 1                                        # spegne la regola 1
```

Un dominio comprende i suoi sottodomini. `!192.168.1.5` è un'eccezione: quel PC non viene bloccato.

Chi usa una VPN, un nome cifrato (ECH) o IPv6 aggira il blocco. Se Suricata è fermo, il traffico passa.

## IPS

Funzione sperimentale: Suricata controlla le connessioni e riconosce gli attacchi noti. Servono `suricata`, `suricata-update` e circa
500 MB di memoria, 800 quando aggiorna.

```bash
firewallo-ctl ips update                     # scarica le firme degli attacchi
firewallo-ctl ips zone wan2dmz wan2fw on     # quali connessioni controllare
firewallo-ctl ips alert                      # segnala, senza bloccare
```

Resta in `alert` per qualche giorno e guarda cosa segnala:

```bash
firewallo-ctl ips alerts 1d
firewallo-ctl ips ignore 2027865 "falso allarme"   # il numero della firma è nell'elenco
```

Se non ci sono falsi allarmi:

```bash
firewallo-ctl ips block
```

Per accenderlo, spegnerlo o cambiare zone serve `apply`. Il resto vale subito.

Per una sola regola si può scegliere diversamente dalla zona:

```bash
firewallo-ctl add lan2wan tcp 443 from 192.168.1.60 ips off
```

## Due linee internet (SD-WAN)

Solo IPv4. Servono `conntrack` e `iputils-ping`, e le interfacce devono essere in `WANIF`.

**La riserva che parte quando cade la principale:**

```bash
firewallo-ctl sdwan add fibra ppp0
firewallo-ctl sdwan add riserva ens22 via 192.168.0.254
firewallo-ctl sdwan failover
```

La prima linea è la principale. Una linea è considerata caduta dopo circa 20 secondi senza risposte.

```bash
firewallo-ctl sdwan       # quale funziona e quale è in uso
```

**La telefonia sulla linea migliore.** Un profilo dice come scegliere la linea, una regola dice quale traffico lo usa:

```bash
firewallo-ctl sdwan profile add voce jitter fibra,riserva max-latency 150 max-jitter 30 max-loss 1
firewallo-ctl sdwan rule add voce in lan udp 5060,10000:20000 comment "telefoni"
```

**Dividere il traffico**, tre parti sulla fibra e una sulla riserva:

```bash
firewallo-ctl sdwan profile add divisa balance fibra:3,riserva:1
firewallo-ctl sdwan rule add divisa in lan tcp 80,443
```

**Un PC sempre sulla riserva**, e fermo se quella non funziona:

```bash
firewallo-ctl sdwan rule add riserva from 192.168.1.70 only
```

Per tornare alla rotta normale del sistema: `firewallo-ctl sdwan off`.

## Rotte statiche

```bash
firewallo-ctl route add 10.20.0.0/16 via 192.168.1.254 comment "sede due"
firewallo-ctl route          # le tue rotte e tutte quelle del sistema
firewallo-ctl route del 1
```

Anche le rotte seguono `apply`: senza `confirm` tornano quelle di prima.

## Limiti contro i flood

Valgono per il traffico da internet e sono spenti finché non li imposti. I numeri sono pacchetti al secondo.

```bash
firewallo-ctl dos set syn-src=50/100 icmp-src=20   # per ogni indirizzo che manda
firewallo-ctl dos                                  # limiti e pacchetti scartati
firewallo-ctl dos hits 1d                          # chi ha superato un limite
firewallo-ctl dos set syn-src=off                  # toglie un limite
```

`50/100` vuol dire 50 al secondo, con una punta di 100. `src` conta per chi manda, `dst` per chi riceve. Usa `dst` con prudenza: durante un
flood scarta anche il traffico buono verso quell'indirizzo.

Se è piena la linea non c'è limite che tenga: può intervenire solo il provider.

## Tornare indietro e fare copie

Ogni `confirm` con file cambiati crea una versione della configurazione. Restano le ultime 100.

```bash
firewallo-ctl version save "prima di toccare la DMZ"   # creane una adesso
firewallo-ctl version              # l'elenco, con i file cambiati
firewallo-ctl version diff 1       # cosa è cambiato dalla versione 1 a oggi
firewallo-ctl version show 1 filter/lan2wan   # un file com'era allora
firewallo-ctl version restore 1    # rimetti i file di quella versione, poi apply
```

Per portare la configurazione su un'altra macchina:

```bash
firewallo-ctl export /root/firewallo-copia.tar.gz
firewallo-ctl import /root/firewallo-copia.tar.gz
```

La copia contiene file che girano da root: importa solo quelle fatte da te.

## Strumenti di rete

Partono dal firewall e girano in sottofondo: `start` stampa un numero, `read` mostra il risultato.

```bash
firewallo-ctl tool                                  # quali ci sono, e come installare gli altri
firewallo-ctl tool start ping 1.1.1.1 from ens22    # prova la linea di riserva, anche se non è in uso
firewallo-ctl tool start dns www.debian.org
firewallo-ctl tool start port 192.168.2.10 443      # quella porta risponde?
firewallo-ctl tool start connections host 192.168.1.50
```

Poi, con il numero stampato: `firewallo-ctl tool read <numero>`, e per fermarlo `firewallo-ctl tool stop <numero>`.

## Usarlo negli script

Con `--json` la risposta è in JSON. Il codice di uscita è 0 se è andata bene, 1 per un errore, 2 per un comando scritto male.

```bash
firewallo-ctl --json status
firewallo-ctl --json list lan2wan
```

Uno script che apre una porta e la tiene solo se il firewall riesce ancora a uscire su internet:

```sh
#!/bin/sh
set -e
firewallo-ctl port add lan2wan tcp 8443
firewallo-ctl apply 60
if ping -c 3 -W 2 1.1.1.1 > /dev/null; then
    firewallo-ctl confirm
    firewallo-ctl save
else
    firewallo-ctl rollback
    firewallo-ctl port del lan2wan tcp 8443
fi
```

## Se qualcosa non funziona

**Ho scritto la regola ma non fa niente.** Hai dato `apply`? Poi guarda con `list` se una regola più in alto prende lo stesso traffico.
`firewallo-ctl last-start` dice se una regola sbagliata è stata saltata.

**Dopo un minuto è tornato tutto come prima.** Mancava `confirm`.

**Dopo il riavvio è tornato tutto come prima.** Mancava `save`. `firewallo-ctl status` lo segnala.

**Un programma non si collega.** Provalo, poi cerca il suo indirizzo nei log:

```bash
firewallo-ctl logs 1m 192.168.1.50
```

La riga dice da dove a dove andava e con quale porta: sono i dati che servono per la regola.

**Ho inoltrato la porta ma da fuori non si entra.** Manca quasi sempre la regola in `wan2dmz` o `wan2lan`, oppure c'è la porta esterna
al posto di quella interna.
