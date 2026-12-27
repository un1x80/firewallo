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

#Load library
source /usr/share/firewallo/lib/wiz.lib
source /usr/share/firewallo/lib/firewallo.lib

# Carica le traduzioni
load_translations

# Seleziona la catena se non ti viene passata
if [ "$1" = "" ] ; then
    select_chain
else
    CHAIN_SELECTED=$1
fi

#Qui si fanno solo le domande: controlla e scrive la regola firewallo-ctl, lo stesso comando che usa Firewebbo
ARGS=()

# Indirizzo, vuoto per tutti
ask_addr() { # domanda from|to
    local a FAM
    while read -r -e -p "$1 ${WIZ_EMPTY_ALL:-[invio = tutti]} " a || exit 1; do
        case "${a,,}" in exit|quit) exit 1 ;; "") return ;; esac
        if addr_ok "$a"; then ARGS+=("$2" "$a"); return; fi
        handle_error "$INVALID_SADDR"
    done
}
# Il paese si chiede solo dalla parte di internet: gli indirizzi di LAN, DMZ e VPN non ne hanno uno
if geo_on && [[ "$CHAIN_SELECTED" == wan2* ]]; then
    geo_ask "${GEO_ASK_FROM:-Da dove arriva il traffico?}" || exit 1
fi
if [ "$GEO_PICK" != "" ]; then ARGS+=(from "geo:$GEO_PICK"); else ask_addr "$SOURCE_ADDR_PROMPT" from; fi

# Mostra il menu per la scelta del protocollo (tcp o udp)
while true; do
    echo ""
    echo "$PROTOCOL_PROMPT"
    echo "$TCP_OPTION"
    echo "$UDP_OPTION"
    read -r -e -p "$CHOICE_PROMPT" protocol_choice || exit 1
    case $protocol_choice in
        1) PROTOCOL="tcp"; break ;;
        2) PROTOCOL="udp"; break ;;
        *) handle_error "$INVALID_PROTOCOL" ;;
    esac
done

ask_port() { # domanda errore
    while read -r -e -p "$1" PORT || exit 1; do
        PORT=${PORT:-any}
        [ "$PORT" = any ] || port_ok "$PORT" && return
        echo "$2"
    done
}
ask_port "$SRC_PORT_PROMPT" "$INVALID_SPORT"
[ "$PORT" = any ] || ARGS+=(sport "$PORT")

GEO_PICK=""
if geo_on && [[ "$CHAIN_SELECTED" == *2wan ]]; then
    geo_ask "${GEO_ASK_TO:-Verso dove va il traffico?}" || exit 1
fi
if [ "$GEO_PICK" != "" ]; then ARGS+=(to "geo:$GEO_PICK"); else ask_addr "$DST_ADDR_PROMPT" to; fi
ask_port "$DST_PORT_PROMPT" "$INVALID_DPORT"; DST_PORT=$PORT

while true; do
    read -r -e -p "$ACTION_PROMPT" ACTION || exit 1
    [[ "${ACTION^^}" =~ ^(ACCEPT|DROP|REJECT)$ ]] && break
    echo "$ERROR_INVALID_ACTION"
done
while true; do
    read -r -e -p "$COMMENT_PROMPT" comment || exit 1
    comment=$(tr -s " " "_" <<< "$comment")
    [[ "$comment" =~ ^[a-zA-Z0-9_]{1,60}$ ]] && break
    handle_error "$INVALID_COMMENT_FORMAT"
done

firewallo-ctl add "$CHAIN_SELECTED" "$PROTOCOL" "$DST_PORT" "${ARGS[@]}" log comment "$comment" "${ACTION,,}"

echo "PRESS ENTER TO CONTINUE..." ; read ENTER
