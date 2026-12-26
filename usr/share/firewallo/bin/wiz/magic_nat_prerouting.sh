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

#Qui si fanno solo le domande: controlla e scrive la regola firewallo-ctl, lo stesso comando che usa Firewebbo
ARGS=()
ask() { # domanda -> REPLY. Con exit, quit o fine dell'input esce
    read -r -e -p "$1 " || exit 1
    case "${REPLY,,}" in exit|quit) exit 1 ;; esac
}
ask_port() { # domanda, invio ammesso si|no
    while ask "$1"; do
        if [ "$REPLY" = "" ]; then [ "$2" = si ] && return
        elif [ "$REPLY" != any ] && validate_port "$REPLY"; then return; fi
        handle_error "$INVALID_DPORT"
    done
}

echo "$PREROUTING_CONFIG_PROMPT"
echo ""
while ask "$IIF_PROMPT"; do
    IIF=$REPLY
    [[ "$IIF" =~ ^[a-zA-Z0-9._-]{1,15}$ ]] && break
    handle_error "$INVALID_SELECTION_MSG"
done

# Il paese si chiede solo per quello che entra da internet
GEO_PICK=""
if geo_on && [[ " ${WANIF[*]} " == *" $IIF "* ]]; then
    geo_ask "${GEO_ASK_FROM:-Da dove arriva il traffico?}" || exit 1
fi
if [ "$GEO_PICK" != "" ]; then
    ARGS+=(from "geo:$GEO_PICK")
else
    while ask "$SRCIP_MASK_PREROUTING_PROMPT ${WIZ_EMPTY_ALL:-[invio = tutti]}"; do
        [ "$REPLY" != "" ] || break
        if addr_ok "$REPLY" && [ "$FAM" = ip ]; then ARGS+=(from "$REPLY"); break; fi
        handle_error "$INVALID_SADDR"
    done
fi

# Mostra il menu per la scelta del protocollo (tcp o udp)
while true; do
    echo ""
    echo "$PROTOCOL_PROMPT"
    echo "$TCP_OPTION"
    echo "$UDP_OPTION"
    ask "$CHOICE_PROMPT"
    case $REPLY in
        1) PROTOCOL="tcp"; break ;;
        2) PROTOCOL="udp"; break ;;
        *) handle_error "$INVALID_TCP_UDP_CHOICE" ;;
    esac
done

ask_port "$PORT_DEST_PROMPT" no; DPORT=$REPLY
while ask "$DEST_IP_PROMPT"; do
    validate_ip "$REPLY" && break
done
TO=$REPLY
ask_port "$DEST_PORT_PROMPT ${WIZ_SAME_PORT:-[invio = la stessa]}" si
[ "$REPLY" = "" ] || ARGS+=(toport "$REPLY")
while ask "$COMMENT_PROMPT"; do
    comment=$(tr -s " " "_" <<< "$REPLY")
    [[ "$comment" =~ ^[a-zA-Z0-9_]{1,60}$ ]] && break
    handle_error "$INVALID_COMMENT_FORMAT"
done

# Davanti alle altre, come ha sempre fatto: vale la prima regola che corrisponde
firewallo-ctl nat dnat "$IIF" "$PROTOCOL" "$DPORT" "$TO" "${ARGS[@]}" log comment "$comment" first &&
    echo "${WIZ_NAT_FILTER:-Il NAT cambia solo la destinazione: il traffico deve passare anche in una regola filter (wan2dmz o wan2lan), con indirizzo e porta del server.}"

echo "PRESS ENTER TO CONTINUE..." ; read ENTER
