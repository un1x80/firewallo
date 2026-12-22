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

# Carica la libreria
source /usr/local/firewallo/lib/wiz.lib
source /usr/local/firewallo/lib/firewallo.lib

# Carica le traduzioni
load_translations

# Imposta la catena fissa
CHAIN_SELECTED="dpi"

# Chiedi i dettagli uno per uno all'utente con controlli
while true; do

  
    
    banner_show #Visualizza il banner 
    echo ""
    echo "--------------------------------------------------"
    echo "---Network Dpi Rules-Send Traffic on DPI Engine---"
    echo "--------------------------------------------------"
    color_text "yellow" "${DPI_EXPERIMENTAL:-EXPERIMENTAL}"

    read -e -p "$SOURCE_ADDR_PROMPT" SRC_ADDR
    if validate_ip_mask "$SRC_ADDR"; then
        break
    else
        echo "$INVALID_ADDR" ; sleep 1
    fi
done

# Protocollo: tcp, udp o entrambi (DNS, NTP, SIP... sono UDP)
while true; do
    echo ""
    echo "$PROTOCOL_PROMPT"
    echo "$TCP_OPTION"
    echo "$UDP_OPTION"
    echo "${DPI_BOTH_OPTION:-3) TCP e UDP (predefinito)}"
    read -e -p "$CHOICE_PROMPT" protocol_choice

    case ${protocol_choice:-3} in
        1) PROTOCOL="tcp" ; break ;;
        2) PROTOCOL="udp" ; break ;;
        3) PROTOCOL="both" ; break ;;
        *) handle_error "$INVALID_PROTOCOL" ; sleep 1 ;;
    esac
done

# Chiede la porta sorgente, opzionale (default "any")
while true; do
    read -e -p "$SRC_PORT_PROMPT" SRC_PORT
    SRC_PORT=${SRC_PORT:-any}
    if validate_port "$SRC_PORT"; then
        break
    else
        echo "$INVALID_SPORT" ; sleep 1
    fi
done

# Chiede l'indirizzo di destinazione
while true; do
    read -e -p "$DST_ADDR_PROMPT" DST_ADDR
    if validate_ip_mask "$DST_ADDR"; then
        break
    else
        echo "$INVALID_ADDR" ; sleep 1
    fi
done

# Chiede la porta di destinazione, opzionale (default "any")
while true; do
    read -e -p "$DST_PORT_PROMPT" DST_PORT
    DST_PORT=${DST_PORT:-any}
    if validate_port "$DST_PORT"; then
        break
    else
        echo "$INVALID_DPORT" ; sleep 1
    fi
done

# Chiede il commento per la regola
while true; do
    read -e -p "$COMMENT_PROMPT" comment
    comment=$(echo $comment | tr -s " " "_")
    if [[ "$comment" =~ ^[a-zA-Z0-9_]+$ ]]; then
        break
    else
        handle_error "$INVALID_COMMENT_FORMAT" ; sleep 1
    fi
done

# QUIC (HTTP/3 su UDP 443): il nome del sito è cifrato, Suricata non lo legge. Rifiutandolo il browser passa a TLS su TCP.
read -e -p "${DPI_QUIC_PROMPT:-Bloccare QUIC (UDP 443) per questo traffico? Serve per bloccare siti e app come YouTube o Facebook [S/n]: }" quic_choice
case "$quic_choice" in [nN]*) QUIC="" ;; *) QUIC="quic" ;; esac

# Regola nftables: il traffico scelto va alla catena dpi, che segna la connessione; se il firewall la accetta,
# dpi_queue manda a Suricata andata e risposte (vedi dpi_chains in firewallo.lib)
if [ "$NFT" != "" ]; then
    if dpi_rule_list | grep -qxF "$comment"; then
        color_text "red" "${DPI_RULE_EXISTS:-Esiste già una regola DPI con questo commento:} $comment" ; sleep 2 ; exit 1
    fi
    RULE=$(dpi_rule "$SRC_ADDR" "$DST_ADDR" "$PROTOCOL" "$SRC_PORT" "$DST_PORT" "$comment" "$QUIC")
    echo "$NFT_RULE_MSG"; echo "$RULE"

    # In fondo a filter/dpi e subito sul firewall acceso
    DPI_FILE="$DIRCONF/filter/$CHAIN_SELECTED"
    if dpi_rule_add "$RULE" ; then APPLIED=yes ; else APPLIED=no ; fi

    # Suricata serve solo dove si usa il DPI: si accende alla prima regola
    if ! command -v suricata > /dev/null ; then
        color_text "red" "${DPI_NO_SURICATA:-Suricata non è installato: apt install suricata, poi reinstallare firewallo.}"
    elif ! systemctl is-active --quiet suricata ; then
        systemctl enable --now suricata && color_text "green" "${DPI_SURICATA_ON:-Suricata acceso e attivato al boot.}"
    fi
    if [ "$APPLIED" = yes ] ; then
        color_text "green" "${DPI_APPLIED_NOW:-Regola applicata. Per tenerla al riavvio: saveconf.}"
    else
        color_text "yellow" "${DPI_APPLY:-Per applicare: restart, poi saveconf.}"
    fi
    read -p "${PRESS_ENTER:-Premi invio per continuare...}" ENTER
else
    echo "$INT_ERROR_MSG"
    read -p "${PRESS_ENTER:-Premi invio per continuare...}" ENTER
fi
