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
source /usr/share/firewallo/lib/menu.lib

# Load the translations
load_translations

# Choose the chain if it was not given
if [ "$1" = "" ] ; then
    select_chain
else
    CHAIN_SELECTED=$1
fi

#Only questions here: firewallo-ctl checks and writes the rule, the same command Firewebbo uses
ARGS=()

# Address, empty for all
ask_addr() { # question from|to
    local a FAM
    while read -r -e -p "$1 ${WIZ_EMPTY_ALL:-[invio = tutti]} " a || exit 1; do
        case "${a,,}" in exit|quit) exit 1 ;; "") return ;; esac
        if addr_ok "$a"; then ARGS+=("$2" "$a"); return; fi
        handle_error "$INVALID_SADDR"
    done
}
# The country is asked only on the internet side: the addresses of LAN, DMZ and VPN have none
if geo_on && [[ "$CHAIN_SELECTED" == wan2* ]]; then
    geo_ask "${GEO_ASK_FROM:-Da dove arriva il traffico?}" || exit 1
fi
if [ "$GEO_PICK" != "" ]; then ARGS+=(from "geo:$GEO_PICK"); else ask_addr "$SOURCE_ADDR_PROMPT" from; fi

# Menu to choose the protocol, and for ICMP the message: the same types of "firewallo-ctl icmp"
while true; do
    echo ""
    echo "${WIZ_PROTOCOL:-Scegli il protocollo:}"
    echo "$TCP_OPTION"
    echo "$UDP_OPTION"
    echo "3) ${WIZ_ICMP:-ICMP (ping e altri messaggi)}"
    read -r -e -p "${WIZ_PROTOCOL_NUMBER:-Numero (1, 2 o 3):} " protocol_choice || exit 1
    case $protocol_choice in
        1) PROTOCOL="tcp"; break ;;
        2) PROTOCOL="udp"; break ;;
        3) PROTOCOL="icmp"; break ;;
        *) handle_error "$INVALID_PROTOCOL" ;;
    esac
done
if [ "$PROTOCOL" = icmp ]; then
    TYPES=() ; NAMES=()
    for t in $ICMP_TYPES; do
        # "other" needs an address, "timestamp" does not exist in IPv6
        [ $t != other ] || [[ "${ARGS[1]}" =~ [.:] && "${ARGS[1]}" != geo:* ]] || continue
        [ $t != timestamp ] || [[ "${ARGS[1]}" != *:* || "${ARGS[1]}" == geo:* ]] || continue
        TYPES+=($t) ; NAMES+=("$(icmp_type_name $t)")
    done
    menu_ask "${WIZ_ICMP_WHICH:-Quale messaggio?}" "${NAMES[@]}" "${WIZ_ICMP_ALL:-Tutti i messaggi ICMP}" || exit 1
    TYPES+=(any) ; DST_PORT=${TYPES[$((CHOSEN-1))]}
fi

ask_port() { # question error
    while read -r -e -p "$1" PORT || exit 1; do
        PORT=${PORT:-any}
        [ "$PORT" = any ] || port_ok "$PORT" && return
        echo "$2"
    done
}
[ "$PROTOCOL" = icmp ] || ask_port "$SRC_PORT_PROMPT" "$INVALID_SPORT"
[ "${PORT:-any}" = any ] || ARGS+=(sport "$PORT")

GEO_PICK=""
if geo_on && [[ "$CHAIN_SELECTED" == *2wan ]]; then
    geo_ask "${GEO_ASK_TO:-Verso dove va il traffico?}" || exit 1
fi
if [ "$GEO_PICK" != "" ]; then ARGS+=(to "geo:$GEO_PICK"); else ask_addr "$DST_ADDR_PROMPT" to; fi
[ "$PROTOCOL" = icmp ] || { ask_port "$DST_PORT_PROMPT" "$INVALID_DPORT"; DST_PORT=$PORT; }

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
