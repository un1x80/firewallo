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
#Domande per un profilo o una regola dell'SD-WAN. Controlla e scrive firewallo-ctl
source /usr/share/firewallo/lib/wiz.lib
source /usr/share/firewallo/lib/firewallo.lib
load_translations

ask() { # domanda -> REPLY senza spazi doppi. Con exit, quit o fine dell'input esce
    read -r -e -p "$1 " || exit 1
    REPLY=$(tr -s ' ' <<< "$REPLY") ; REPLY=${REPLY# } ; REPLY=${REPLY% }
    case "${REPLY,,}" in exit|quit) exit 1 ;; esac
}
choose() { # domanda voci... -> CHOSEN, il numero scelto
    local t=$1 i=0 v ; shift
    echo ; echo "$t"
    for v in "$@"; do i=$((i+1)) ; echo "$i) $v" ; done
    while ask "1-$i:"; do [[ "$REPLY" =~ ^[0-9]+$ ]] && [ "$REPLY" -ge 1 ] && [ "$REPLY" -le $i ] && { CHOSEN=$REPLY ; return ; } ; done
}
sdwan_names
[ "$LINE_NAMES" != " " ] || { echo "${WIZ_SD_NOLINES:-Prima servono le linee: voce add.}" ; exit 1 ; }
ARGS=()
if [ "$1" = profile ]; then
    while ask "${WIZ_SD_NAME:-Nome del profilo (es. voce):}"; do [ "$REPLY" = "" ] || break ; done
    NAME=$REPLY
    choose "${WIZ_SD_HOW:-Come si sceglie la linea?}" "${WIZ_SD_FIRST:-la prima che funziona}" "${WIZ_SD_LAT:-quella con la latenza migliore}" \
        "${WIZ_SD_JIT:-quella con il jitter migliore (voce, video)}" "${WIZ_SD_LOSS:-quella che perde meno pacchetti}" "${WIZ_SD_BAL:-dividendo le connessioni tra tutte}"
    HOW=(first latency jitter loss balance) ; HOW=${HOW[$((CHOSEN-1))]}
    echo ; echo "${WIZ_SD_LINES:-Linee:}$LINE_NAMES"
    text="${WIZ_SD_WHICH:-Quali, in ordine (es. fibra,riserva), invio per tutte:}"
    [ $HOW != balance ] || text="${WIZ_SD_WEIGHTS:-Quali, con il peso (es. fibra:3,riserva:1), invio per tutte uguali:}"
    ask "$text" ; LINES_=${REPLY// /} ; [ "$LINES_" != "" ] || LINES_=$(echo $LINE_NAMES | tr ' ' ',')
    echo ; echo "${WIZ_SD_SLA:-Limiti oltre i quali una linea non va bene, invio per non metterli. Per la voce: 150, 30 e 1.}"
    ask "${WIZ_SD_MAXLAT:-Latenza massima (ms):}" ; [ "$REPLY" = "" ] || ARGS+=(max-latency "$REPLY")
    ask "${WIZ_SD_MAXJIT:-Jitter massimo (ms):}" ; [ "$REPLY" = "" ] || ARGS+=(max-jitter "$REPLY")
    ask "${WIZ_SD_MAXLOSS:-Pacchetti persi al massimo (%):}" ; [ "$REPLY" = "" ] || ARGS+=(max-loss "$REPLY")
    set -- profile add "$NAME" $HOW "$LINES_" "${ARGS[@]}"
else
    T=($PROFILE_NAMES $LINE_NAMES)
    choose "${WIZ_SD_TARGET:-Quale profilo o linea deve usare?}" "${T[@]}" ; T=${T[$((CHOSEN-1))]}
    choose "${WIZ_SD_IN:-Da dove parte il traffico?}" "${WIZ_SD_ANY:-ovunque}" LAN DMZ VPN
    case $CHOSEN in 2) ARGS+=(in lan) ;; 3) ARGS+=(in dmz) ;; 4) ARGS+=(in vpns) ;; esac
    ask "${WIZ_SD_FROM:-Indirizzi di chi si collega, separati da virgole, invio per tutti:}" ; [ "$REPLY" = "" ] || ARGS+=(from "${REPLY// /}")
    GEO_PICK=""
    if geo_on; then geo_ask "${GEO_ASK_TO:-Verso dove va il traffico?}" || exit 1 ; fi
    if [ "$GEO_PICK" != "" ]; then ARGS+=(to "geo:$GEO_PICK")
    else ask "${WIZ_SD_TO:-Indirizzi di destinazione, separati da virgole, invio per tutti:}" ; [ "$REPLY" = "" ] || ARGS+=(to "${REPLY// /}") ; fi
    choose "${WIZ_SD_SERVICE:-Quale servizio?}" "${WIZ_SD_ALLSERV:-tutti}" "web (tcp 80,443)" "${WIZ_SD_VOICE:-voce SIP e RTP (udp 5060,10000:20000)}" "TCP" "UDP" "ICMP (ping)"
    case $CHOSEN in 2) ARGS+=(tcp 80,443) ;; 3) ARGS+=(udp 5060,10000:20000) ;; 6) ARGS+=(icmp) ;;
        4|5) ARGS+=($([ $CHOSEN = 4 ] && echo tcp || echo udp)) ; ask "${WIZ_SD_PORTS:-Porte (es. 22,8000:8100), invio per tutte:}" ; [ "$REPLY" = "" ] || ARGS+=("${REPLY// /}") ;; esac
    choose "${WIZ_SD_ONLY:-Se quelle linee non funzionano?}" "${WIZ_SD_OTHER:-si usano le altre}" "${WIZ_SD_REFUSE:-il traffico si rifiuta}" ; [ $CHOSEN = 1 ] || ARGS+=(only)
    set -- rule add "$T" "${ARGS[@]}"
fi
ask "${WIZ_SD_COMMENT:-Commento, invio per non metterlo:}" ; [ "$REPLY" = "" ] || set -- "$@" comment "$REPLY"
firewallo-ctl sdwan "$@"
echo "PRESS ENTER TO CONTINUE..." ; read ENTER
