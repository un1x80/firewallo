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

# Load the translations
load_translations

#Only questions here: firewallo-ctl checks and writes the rule, the same command Firewebbo uses
echo "$POSTROUTING_CONFIG_PROMPT"
echo ""
ask_ip "$SRCIP_MASK_PROMPT" si; SRC=$REPLY
ask_if "$OIF_PROMPT"; OIF=$REPLY

# Menu to choose the kind of masquerading
while true; do
    echo ""
    echo "$MASQUERADE_PROMPT"
    echo "$MASQUERADE_OPTION"
    echo "$SNAT_OPTION"
    ask "$CHOICE_PROMPT"
    case $REPLY in
        1) set -- masquerade "$OIF" "$SRC"; break ;;
        2) ask_ip "$SNAT_SOURCE_IP_PROMPT" no; set -- snat "$REPLY" "$OIF" "$SRC"; break ;;
        *) handle_error "$ERROR_HANDLER_MASQ" ;;
    esac
done

# Without a port it applies to all the traffic; with a port the protocol is needed
ask_port "$PORT_PROMPT" si; DPORT=$REPLY
if [ "$DPORT" != "" ]; then
    ask_protocol
    set -- "$@" "$PROTOCOL" "$DPORT"
fi
ask_comment

# Before the others, as it always did: the first rule that matches wins
firewallo-ctl nat "$@" log comment "$comment" first

echo "PRESS ENTER TO CONTINUE..." ; read ENTER
