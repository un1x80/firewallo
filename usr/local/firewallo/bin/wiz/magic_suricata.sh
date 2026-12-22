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
source /usr/local/firewallo/lib/wiz.lib
source /usr/local/firewallo/lib/firewallo.lib

# Wizard dei blocchi di Suricata: servizi (per nome del sito) e protocolli.
# Le regole sono in block.rules, una serie per servizio con msg "firewallo: <nome>".
# Elenco dei servizi e dei loro domini: /usr/local/firewallo/data/dpi_services
SURICATA_YAML=${SURICATA_YAML:-/etc/suricata/suricata.yaml}

if ! command -v suricata > /dev/null ; then
    color_text "red" "${DPI_NO_SURICATA:-Suricata non è installato: apt install suricata, poi reinstallare firewallo.}"
    read -p "${PRESS_ENTER:-Premi invio per continuare...}" ENTER ; exit 1
fi
mkdir -p "$(dirname "$DPI_RULES")" ; touch "$DPI_RULES"

# Applica block.rules: prima lo prova con suricata -T, se è sbagliato rimette la copia precedente
apply_rules () {
    local out
    echo "${DPI_TESTING:-Controllo delle regole con Suricata...}"
    if ! out=$(suricata -T -c "$SURICATA_YAML" 2>&1) ; then
        cp -p "$DPI_RULES.bck" "$DPI_RULES"
        color_text "red" "${DPI_TEST_FAILED:-Regole non valide, rimesse quelle di prima:}"
        echo "$out" | grep -iE 'error|err:' | tail -5
        return 1
    fi
    if systemctl is-active --quiet suricata ; then
        systemctl reload suricata
    else
        systemctl enable --now suricata
    fi && color_text "green" "${DPI_APPLIED:-Regole di Suricata applicate.}"
}

show_status () {
    banner_show
    echo ""
    echo "---------------------------------------------"
    color_text "yellow" "${DPI_SURICATA_TITLE:-Blocchi di Suricata (DPI)}"
    echo "---------------------------------------------"
    color_text "yellow" "${DPI_EXPERIMENTAL:-EXPERIMENTAL}"
    local blocked
    blocked=$(suricata_blocked)
    if [ "$blocked" != "" ] ; then
        echo "${DPI_BLOCKED_NOW:-Bloccati ora:}"
        echo "$blocked" | sed 's/^/  - /'
    else
        echo "${DPI_BLOCKED_NONE:-Nessun blocco attivo.}"
    fi
    # Senza regole in filter/dpi a Suricata non arriva niente
    if ! grep -q 'jump dpi' "$DPI_FILE" 2>/dev/null ; then
        color_text "red" "${DPI_NO_TRAFFIC:-Nessun traffico è mandato a Suricata: aggiungi una regola in Network dpi Filter.}"
    fi
    systemctl is-active --quiet suricata || color_text "red" "${DPI_SURICATA_STOPPED:-Suricata è fermo.}"
    echo ""
}

block_menu () {
    local names choice sel=()
    mapfile -t names < <(dpi_service_names)
    PS3="${DPI_BLOCK_PS3:-Numero da bloccare, 0 per finire: }"
    echo "${DPI_BLOCK_HELP:-Servizi (per nome del sito) e protocolli:}"
    select choice in "${names[@]}" ; do
        [ "$REPLY" = "0" ] && break
        [ -n "$choice" ] && { sel+=("$choice") ; echo "  + $choice" ; } || echo "${INVALID_SELECTION_MSG:-Scelta non valida}"
    done
    [ ${#sel[@]} -gt 0 ] || return 0
    cp -p "$DPI_RULES" "$DPI_RULES.bck"
    for choice in "${sel[@]}" ; do suricata_block "$choice" ; done
    apply_rules && offer_lan_rule
}

# Senza regole in filter/dpi a Suricata non arriva niente: propone la LAN verso internet, con QUIC bloccato
offer_lan_rule () {
    local r n=0 rule ok=yes
    grep -q 'jump dpi' "$DPI_FILE" 2>/dev/null && return 0
    [ "$NFT" != "" ] && [ "$LANRANGE" != "" ] || return 0
    color_text "yellow" "${DPI_NO_TRAFFIC:-Nessun traffico è mandato a Suricata: aggiungi una regola in Network dpi Filter.}"
    read -e -p "${DPI_OFFER_LAN:-Mandare a Suricata il traffico della LAN verso internet (e bloccare QUIC)?} ($LANRANGE) [S/n]: " ans
    case "$ans" in [nN]*) return 0 ;; esac
    for r in $LANRANGE ; do
        n=$((n + 1))
        rule=$(dpi_rule "$r" 0.0.0.0/0 both any any "DPI_LAN_$n" quic)
        echo "$rule"
        dpi_rule_add "$rule" || ok=no
    done
    if [ "$ok" = yes ] ; then
        color_text "green" "${DPI_APPLIED_NOW:-Regola applicata. Per tenerla al riavvio: saveconf.}"
    else
        color_text "yellow" "${DPI_APPLY:-Per applicare: restart, poi saveconf.}"
    fi
}

unblock_menu () {
    local names choice sel=()
    mapfile -t names < <(suricata_blocked)
    [ ${#names[@]} -gt 0 ] || { echo "${DPI_BLOCKED_NONE:-Nessun blocco attivo.}" ; return 0 ; }
    PS3="${DPI_UNBLOCK_PS3:-Numero da sbloccare, 0 per finire: }"
    select choice in "${names[@]}" ; do
        [ "$REPLY" = "0" ] && break
        [ -n "$choice" ] && { sel+=("$choice") ; echo "  - $choice" ; } || echo "${INVALID_SELECTION_MSG:-Scelta non valida}"
    done
    [ ${#sel[@]} -gt 0 ] || return 0
    cp -p "$DPI_RULES" "$DPI_RULES.bck"
    for choice in "${sel[@]}" ; do suricata_unblock "$choice" ; done
    apply_rules
}

while true ; do
    show_status
    echo "1) ${DPI_OPT_BLOCK:-Blocca servizi o protocolli}"
    echo "2) ${DPI_OPT_UNBLOCK:-Togli un blocco}"
    echo "q) ${DPI_OPT_BACK:-Indietro}"
    read -e -p "$CHOICE_PROMPT" opt
    case "$opt" in
        1) block_menu ; read -p "${PRESS_ENTER:-Premi invio per continuare...}" ENTER ;;
        2) unblock_menu ; read -p "${PRESS_ENTER:-Premi invio per continuare...}" ENTER ;;
        q|Q) exit 0 ;;
    esac
done
