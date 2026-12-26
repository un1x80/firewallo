#!/bin/bash
#
# Copyright (C) 2026 Matteo Fioriti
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

# Regola su siti e app: solo domande, la regola la controlla e la scrive firewallo-ctl sites
source /usr/share/firewallo/lib/wiz.lib
source /usr/share/firewallo/lib/firewallo.lib

chiedi () { read -r -e -p "$1 " REPLY || exit 1 ; }
firewallo-ctl sites services | pr -t -2 -w "${COLUMNS:-100}" -l 60
echo ; echo "${SITES_ASK_HELP:-Un sito vale anche per i suoi sottodomini. Invio lascia il valore fra parentesi.}"
chiedi "${SITES_ASK_NAME:-Nome della regola:}" ; name=$REPLY
chiedi "${SITES_ASK_SITES:-Siti, o servizi con il nome scritto qui sopra, separati da virgole (es. YouTube,example.com):}" ; sites=$REPLY
chiedi "${SITES_ASK_FROM:-Origine, anche più indirizzi o reti, con ! per le eccezioni (es. 10.0.0.0/24,!10.0.0.5)} [${LANRANGE:-any}]:"
from=$REPLY ; [ "$from" != "" ] || from=$(echo ${LANRANGE:-any} | tr ' ' ',')
chiedi "${SITES_ASK_TO:-Destinazione} [any]:" ; to=${REPLY:-any}
chiedi "${SITES_ASK_PROTO:-Protocollo, tcp, udp o entrambi} [any]:" ; proto=${REPLY,,}
chiedi "${SITES_ASK_PORT:-Porta, o intervallo come 8000-8010} [any]:" ; port=${REPLY:-any}
chiedi "${SITES_ASK_ACTION:-block blocca, alert segnala soltanto} [block]:" ; action=${REPLY:-block}
chiedi "${SITES_ASK_QUIC:-Rifiutare QUIC (UDP 443) per questo traffico? Serve per vedere il nome dei siti nei browser [S/n]:}" ; quic=$REPLY
args=("$name" "$action" "$sites" from "$from" to "$to" port "$port")
case "$proto" in ""|any) ;; *) args+=("$proto") ;; esac
case "$quic" in [nN]*) args+=(noquic) ;; esac
firewallo-ctl sites add "${args[@]}"
