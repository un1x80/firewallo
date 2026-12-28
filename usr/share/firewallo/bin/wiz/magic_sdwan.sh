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
#Questions for a profile or a rule of the SD-WAN. firewallo-ctl checks and writes
source /usr/share/firewallo/lib/wiz.lib
source /usr/share/firewallo/lib/firewallo.lib
load_translations

ask() { # question -> REPLY without double spaces. Leaves with exit, quit or the end of the input
    read -r -e -p "$1 " || exit 1
    REPLY=$(tr -s ' ' <<< "$REPLY") ; REPLY=${REPLY# } ; REPLY=${REPLY% }
    case "${REPLY,,}" in exit|quit) exit 1 ;; esac
}
choose() { # question items... -> CHOSEN, the chosen number
    local t=$1 i=0 v ; shift
    echo ; echo "$t"
    for v in "$@"; do i=$((i+1)) ; echo "$i) $v" ; done
    while ask "1-$i:"; do [[ "$REPLY" =~ ^[0-9]+$ ]] && [ "$REPLY" -ge 1 ] && [ "$REPLY" -le $i ] && { CHOSEN=$REPLY ; return ; } ; done
}
sdwan_names
[ "$LINE_NAMES" != " " ] || { echo "${WIZ_SD_NOLINES:-Prima servono le linee: menù sdwan, voce 1.}" ; exit 1 ; }
ARGS=()
if [ "$1" = profile ]; then
    while ask "${WIZ_SD_NAME:-Nome del profilo, a tua scelta (es. telefoni):}"; do [ "$REPLY" = "" ] || break ; done
    NAME=$REPLY
    choose "${WIZ_SD_HOW:-Come si sceglie la linea?}" "${WIZ_SD_FIRST:-la prima che funziona, in ordine}" "${WIZ_SD_LAT:-la più veloce a rispondere}" \
        "${WIZ_SD_JIT:-la più regolare (telefoni, video)}" "${WIZ_SD_LOSS:-quella che perde meno pacchetti}" "${WIZ_SD_BAL:-tutte insieme, dividendo le connessioni}"
    HOW=(first latency jitter loss balance) ; HOW=${HOW[$((CHOSEN-1))]}
    echo ; echo "${WIZ_SD_LINES:-Linee:}$LINE_NAMES"
    text="${WIZ_SD_WHICH:-Quali, in ordine (es. fibra,riserva), invio per tutte:}"
    [ $HOW != balance ] || text="${WIZ_SD_WEIGHTS:-Quali, con il peso (es. fibra:3,riserva:1), invio per tutte uguali:}"
    ask "$text" ; LINES_=${REPLY// /} ; [ "$LINES_" != "" ] || LINES_=$(echo $LINE_NAMES | tr ' ' ',')
    echo ; echo "${WIZ_SD_SLA:-Oltre quali limiti una linea non va più bene? Invio per non metterli. Per i telefoni: 150, 30 e 1.}"
    ask "${WIZ_SD_MAXLAT:-Ritardo massimo, in millesimi di secondo:}" ; [ "$REPLY" = "" ] || ARGS+=(max-latency "$REPLY")
    ask "${WIZ_SD_MAXJIT:-Variazione massima del ritardo (jitter), in millesimi di secondo:}" ; [ "$REPLY" = "" ] || ARGS+=(max-jitter "$REPLY")
    ask "${WIZ_SD_MAXLOSS:-Pacchetti persi al massimo (%):}" ; [ "$REPLY" = "" ] || ARGS+=(max-loss "$REPLY")
    set -- profile add "$NAME" $HOW "$LINES_" "${ARGS[@]}"
else
    T=($PROFILE_NAMES $LINE_NAMES)
    choose "${WIZ_SD_TARGET:-Quale linea o profilo deve usare questo traffico?}" "${T[@]}" ; T=${T[$((CHOSEN-1))]}
    choose "${WIZ_SD_IN:-Da dove parte il traffico?}" "${WIZ_SD_ANY:-ovunque}" LAN DMZ VPN
    case $CHOSEN in 2) ARGS+=(in lan) ;; 3) ARGS+=(in dmz) ;; 4) ARGS+=(in vpns) ;; esac
    ask "${WIZ_SD_FROM:-Solo da certi indirizzi? (es. 10.0.0.5,10.0.1.0/24, invio per tutti):}" ; [ "$REPLY" = "" ] || ARGS+=(from "${REPLY// /}")
    GEO_PICK=""
    if geo_on; then geo_ask "${GEO_ASK_TO:-Verso dove va il traffico?}" || exit 1 ; fi
    if [ "$GEO_PICK" != "" ]; then ARGS+=(to "geo:$GEO_PICK")
    else ask "${WIZ_SD_TO:-Solo verso certi indirizzi? (invio per tutti):}" ; [ "$REPLY" = "" ] || ARGS+=(to "${REPLY// /}") ; fi
    choose "${WIZ_SD_SERVICE:-Quale servizio?}" "${WIZ_SD_ALLSERV:-tutti}" "web (tcp 80,443)" "${WIZ_SD_VOICE:-voce SIP e RTP (udp 5060,10000:20000)}" "TCP" "UDP" "ICMP (ping)"
    case $CHOSEN in 2) ARGS+=(tcp 80,443) ;; 3) ARGS+=(udp 5060,10000:20000) ;; 6) ARGS+=(icmp) ;;
        4|5) ARGS+=($([ $CHOSEN = 4 ] && echo tcp || echo udp)) ; ask "${WIZ_SD_PORTS:-Porte (es. 22,8000:8100), invio per tutte:}" ; [ "$REPLY" = "" ] || ARGS+=("${REPLY// /}") ;; esac
    choose "${WIZ_SD_ONLY:-Se quella linea non funziona?}" "${WIZ_SD_OTHER:-passa sulle altre linee}" "${WIZ_SD_REFUSE:-si ferma: non deve passare da altre linee}" ; [ $CHOSEN = 1 ] || ARGS+=(only)
    set -- rule add "$T" "${ARGS[@]}"
fi
ask "${WIZ_SD_COMMENT:-Una nota per ricordarti a cosa serve (invio per non metterla):}" ; [ "$REPLY" = "" ] || set -- "$@" comment "$REPLY"
#The exit status tells the menu if there is something to activate
firewallo-ctl sdwan "$@" | sed 's/[^.]*firewallo-ctl apply$//'
exit "${PIPESTATUS[0]}"
