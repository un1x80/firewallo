# Changelog

Changes that matter to people who install and use Firewallo, newest first.
The release notes on GitHub are taken from here.

## 27.1 (in development)

- **iptables is no longer supported: nftables only.** If `firewallo.conf` is set to iptables the package refuses to
  install before changing anything: stay on 24.9.2, or switch to nftables first (menu `nft-iptables`).
  Your own rules written with `iptables` or `$IPT` must be converted by hand.
- nftables rules are now checked first and then loaded all together, in one step. A wrong rule no longer passes
  unnoticed: it is skipped and shown with its error (`WRONG RULE SKIPPED`), and all the others are loaded.
- **IPv6 is now filtered.** Versions 24.x were IPv4 only by design: they did not filter IPv6, and the README recommended disabling it
  on the system. With IPv6 disabled, or without a public IPv6 address, nothing was open to the internet. Where IPv6 was left on and the machine could
  be reached from the internet with it, the services listening on IPv6, such as SSH, were not protected by Firewallo.
  The filter table is now `inet filter` instead of `ip filter`: the same chains and `TCPPORT`/`UDPPORT` apply to
  both. Rules with an IPv4 address match IPv4 only; for IPv6 use `ip6 saddr`/`ip6 daddr` in the same chain. Your files
  that say `ip filter` keep working. **Your own scripts that run `nft ... ip filter` must use `inet filter`.**
  This also happens on upgrade; `IPV6="no"` in `firewallo.conf` blocks all IPv6. Firewallo does not turn on IPv6 forwarding.
- **Files moved to follow the Debian rules.** Your configuration stays in `/etc/firewallo`; the upgrade moves the rest:
  - program: from `/usr/local/firewallo` and `/etc/init.d/firewallo.nft` to `/usr/share/firewallo` and `/usr/libexec/firewallo`;
  - translations: from `/etc/firewallo/lang` to `/usr/share/firewallo/lang`;
  - log of the last start: from `/etc/firewallo/status.log` to `/var/log/firewallo/status.log`;
  - Ansible playbooks: only in the repository (`ansible/`), no longer in the package.
- Boot: `saveconf` writes `/var/lib/firewallo/rules.nft`, loaded by the new `firewallo.service`. `/etc/nftables.conf` belongs
  to the nftables package and is no longer changed. If the saved rules cannot be loaded, the firewall starts from
  `/etc/firewallo` instead of staying open. **After the upgrade run `start` and `saveconf`** to filter IPv6 at boot too.
- DPI: Suricata now runs as `firewallo-suricata.service` with its own files in `/etc/firewallo/suricata` and logs in
  `/var/log/firewallo/suricata`. Firewallo no longer replaces `/etc/suricata/suricata.yaml` and `suricata.service`: the upgrade
  copies `block.rules`, puts Debian's files back and disables `suricata.service`. If you use Suricata for something
  else, enable it again: the two can run together. A customized `/etc/suricata/suricata.yaml` is kept but no longer used.
- Default configuration: the DMZ can no longer reach the LAN on ports 80 and 443. On upgrade this also applies to you if you
  never changed `/etc/firewallo/filter/dmz2lan`: if you need those ports, put them back in `TCPPORT`.
- Default configuration: SSH to the firewall is no longer open from the DMZ. On upgrade this also applies to you if you never
  changed `/etc/firewallo/filter/dmz2fw`, from the next `start`: **if you manage the firewall from the DMZ, put 22 back in `TCPPORT`.**
- The rules that allow the DNS servers in `firewallo.conf` and the root servers no longer apply to traffic from the WAN, nor from
  interfaces that are in no zone. **If the DMZ uses a DNS server in the LAN, open port 53 in `dmz2lan`** (`TCPPORT` and `UDPPORT`).
- Pings through the firewall follow the zones: from the LAN and the VPN they go everywhere, from the DMZ only to the WAN and the DMZ.
  **From the DMZ to the LAN or the VPN, and from the WAN inwards, they are closed unless a rule opens them**, for example
  `firewallo-ctl add dmz2lan rule "icmp type echo-request accept"`. Pings to the firewall itself and ICMP errors work as before.
- **Pings and ICMP can be set zone by zone**, for IPv4 and IPv6, from the new menu `icmp` or with `firewallo-ctl icmp`. For each zone and each type
  (ping, unreachable, time-exceeded, parameter-problem, redirect, timestamp, other) choose `on`, `off` or `rules`, where the rules of the zone decide.
  `firewallo-ctl icmp set wan2fw ping off` stops the answers to pings from the internet, which a rule in `wan2fw` could not do. Nothing changes until you set something.
  `firewallo-ctl add wan2fw icmp ping from 203.0.113.5` writes a rule by type; the rule wizard offers ICMP too. What IPv6 and the packet size need always passes.
- Logs in the menu: `live` shows the last 20 lines of the chosen chain and then the new ones; `dnserv` is in the list.
- **Rules by country**, off until `firewallo-ctl geo on`: `firewallo-ctl geo accept wan2fw from IT tcp dport 22`, `geo block wan2fw from RU,CN`, `!IT` for everybody but
  Italy, also with source and dest addresses. For IPv4 and IPv6. The lists come from [DB-IP](https://db-ip.com) (CC BY 4.0), are downloaded by
  `geo on` and then once a month. The menu asks for the country when you add a rule, open a port or
  forward one: `firewallo-ctl nat dnat ens19 tcp 443 10.40.40.10 from geo:IT` works for NAT too.
  The menu wizard for filter rules now writes them with `firewallo-ctl add`: IPv6 too, checked by nft before being written. A country is an estimate and easy to get around: it is not a protection by itself.
- Menu: opening and closing ports and the NAT postrouting wizard now go through `firewallo-ctl` too, with its checks. Fixed: a port added from the
  menu undid what you had just changed in the editor; SNAT rules were not checked and loaded with the others; with a port the wizard now asks TCP or UDP;
  `PREROUTING` and `POSTROUTING` in the logs also show the NAT rules written by `firewallo-ctl`.
- **SD-WAN**, off until `firewallo-ctl sdwan failover`: two or more internet lines, each checked every 5 seconds with a ping sent out of that
  line. If the main one stops answering (about 20 seconds, at once if the interface goes down) the new connections use the next one, and go
  back when it has been working for about 25 seconds. A connection stays on its line, and the answers leave from the line the
  request came in. The default route of the system is never changed. IPv4 only. Part of apply, confirm, save and of the versions.
- **SD-WAN profiles and rules**: every line is measured (latency, jitter, packet loss, average of about 30 seconds). A profile says which
  lines to use and how to choose: the first that works, the best latency, jitter or loss, or balancing with weights, with limits (SLA)
  over which a line is not used. The rules send traffic to a profile or to a line, by zone, source, destination (also a country), port and
  DSCP: `firewallo-ctl sdwan profile add`, `sdwan rule add`, and a wizard in the `sdwan` menu.
- **IPS and internet line inside a rule.** `firewallo-ctl add lan2wan tcp 443 from 10.0.0.5 ips on sdwan backup`: `ips on` checks those connections even if
  their zone is not checked, `ips off` leaves them out even if it is; `sdwan` sends them to a line or a profile, and with `only` they are refused when it does
  not work. The first rule that matches decides, as always, and its line comes before the SD-WAN rules. `sdwan` is only for rules from LAN, DMZ or VPN to the WAN, and only for
  IPv4. The words are also valid in the rules written by hand; rules without them do not change. A line or profile used by a rule cannot be removed.
- **Static routes**: `firewallo-ctl route add 10.20.0.0/16 via 192.168.1.254`, then `apply`. They are part of apply, confirm, save and of
  the versions: without a confirm the previous routes come back. They return by themselves when an interface goes down and up.
  Routes of the system, DHCP and VPNs are never touched. Your script `route/firewallo.route` still runs at every start.
- **Rules on sites and apps (experimental), each with its source, destination and port.** `firewallo-ctl sites add "no social" block Facebook,example.com from 10.0.0.0/24,!10.0.0.5 port 443`,
  then `apply`: services of the list or domains of yours, `block` or `alert`, on or off, and `sites hits 1d` to see who was stopped. They are part of apply, confirm, save
  and of the versions. The old blocks, one list for all the networks sent to Suricata, keep working until `sites convert` or the first new rule turns them into rules with the same effect;
  from then on `dpi add` and `dpi block` are no longer accepted. In the menu, `networkdpi-experimental` now asks for these rules. IPv4 only.
- **IPS (experimental), by zone.** Suricata checks the connections of the zones you choose against the Emerging Threats Open signatures:
  `firewallo-ctl ips update`, `ips zone wan2dmz lan2wan on`, `ips alert`, then `apply`. It is off until you turn it on. `alert` only reports;
  `block` also blocks the serious and reliable signatures: **use `alert` first and look at `ips alerts`**. It uses the Suricata of the DPI,
  and about 500 MB of memory, 800 when the signatures change. With the IPS on, the sites blocked by the DPI are tied to the source networks of the DPI rules.
- Flood limits for traffic from the WAN: SYN, UDP, TCP, ICMP and all IP, for each source and each destination address. **They are off
  until you set them**, for example `firewallo-ctl dos set syn-src=50/100` (50 packets per second, burst of 100), then `apply`.
  They also cover pings and connections already open, but not the replies to connections opened from the inside. A VPN whose peer connects
  from the WAN counts as UDP: do not set `udp-src` too low. **`src` limits do not stop floods from forged addresses; `dst` limits do, but
  they also drop good traffic while the flood lasts: set them well above your normal traffic.** See `man firewallo-ctl`.
  `firewallo-ctl dos` shows what was dropped, `firewallo-ctl dos hits 1d` which addresses went over a limit; in the logs it is `DOS_SYN_SRC` and so on.
- Spoofed addresses are dropped: a packet from the WAN with an address that is routed to the LAN or the DMZ, or from the DMZ with one
  routed to the LAN (`SPOOF_DROP` in the logs). To turn it off, write `$NFT "flush chain inet filter antispoof"` in `filter/fw2fw`.
- Packets that belong to no connection (`ct state invalid`) are dropped before the zone rules (`INVALID_DROP` in the logs).
- Logs of dropped packets, port scans and pings are limited to 10 per second for each rule, so an attack cannot fill the disk.
- New command `firewallo-ctl` for scripts, without the menu: it does everything the menu
  does (rules, ports, NAT, DPI, configuration files, logs, backup), with `--json`. After `apply` the previous rules come back by themselves unless
  you `confirm` within 60 seconds. See `man firewallo-ctl`.
- **Versions of the configuration.** `start` and `firewallo-ctl confirm` keep a copy of `/etc/firewallo` when the files changed
  (the last 100, in `/var/lib/firewallo/versions`). `firewallo-ctl version`, or `versions` in the menu, lists them, shows what
  changed and puts one back.
- Zone chains without rules are no longer created, nor the jumps to them: the traffic is handled as before and the ruleset is
  shorter. A chain named in one of your own rules stays. **Your own scripts that add rules to a running empty chain must create it first.**
- Ansible playbooks use `firewallo-ctl`: `filter_parser.sh` is gone. Add Rule takes the same fields, and IPv6 addresses too.
- The package is built with debhelper (`debian/`) and has a manual page: `man firewallo`. `build.sh` now takes only the
  output directory. The version is set in `debian/changelog`.
- Removing the package keeps configuration and saved rules; purging it deletes them.
- The `sysctl` menu entry edits `/etc/sysctl.d/firewallo.conf`: Debian 13 no longer reads `/etc/sysctl.conf` at boot.
- The firewall starts even if its log cannot be written.
- `restart` and `saveconf` no longer open the firewall while they reload the rules, and `restart` shows the errors.
- The menu opens files with your editor: `VISUAL` or `EDITOR` if set, otherwise the one of the system (`update-alternatives --config editor`).
- `start` and `status` warn if ufw or firewalld is on too: Firewallo does not turn them off.
- Menus `geoip` (it was `geo`), `sdwan` and `ips` (new in the main menu) rewritten: the state on top, one choice for each line, plain questions
  instead of words of `firewallo-ctl`. At the end they offer to activate the change: with no answer in 50 seconds the previous rules come back.
- Written in the documentation: `start` deletes all the nftables rules of the machine, those of Docker and fail2ban too. Use a dedicated machine.
- The comments in the program and in its configuration files are in English. Nothing else changes in those files.
- `firewallo-ctl tool`: ping, traceroute, mtr, iperf3, DNS, a TCP port, route, neighbours and open connections, started from the firewall and read while they
  run. They have a longest time, at most 4 run together, and they do not run as full root. `mtr-tiny`, `traceroute`, `iperf3` and `bind9-dnsutils` are only suggested.
- **Security and robustness fixes: update from the previous 27.1 test versions.**
  - The firewall no longer stays open if the saved rules are missing, empty or damaged: at boot it starts from `/etc/firewallo`, and if that fails too it
    closes everything but SSH from the LAN. Saving with a full disk now gives an error and keeps the rules saved before.
  - `saveconf` turns off `nftables.service`, left on by 24.9.x, without touching the running rules: an update of the `nftables` package emptied them.
    **After upgrading run `saveconf` once.** `status` says if it is needed. If you keep rules of your own in `/etc/nftables.conf`, move them to the files of Firewallo.
  - Suricata no longer runs as root: it has its own user, `firewallo-suricata`, and only the permission it needs for the queue of the packets.
    Its socket is now `/run/firewallo-suricata/suricata.socket`.
  - With `FIREWALLO_CTL_EDIT=no`, `firewallo-ctl export` no longer writes to a file; `--json export` still works.
  - The Ansible backup playbooks use private temporary files.

## 24.9.2 (in testing)

The test versions are numbered 24.9.1.11~test1, ~test2 and so on. The final release is 24.9.2 because it changes
more than a small fix: there will be no 24.9.1.11 release. **This is the last version that supports iptables**: the next one is nftables only.

### 24.9.1.11~test3 (not released yet)

- DPI works with nftables only. With iptables, "Protocol block" and "Network dpi Filter" now stop and say so:
  before, a site could be added to the blocks but no traffic reached Suricata, so nothing was blocked.
- After upgrading Debian 12 to 13 the menu said "unsaved changes" although the saved rules were the same: the newer
  nftables writes some of them differently. The saved file is now compared as the installed nftables writes it.
- DPI with Suricata 7 (Debian 13): connections that were already open when Suricata started were dropped.
  They now continue unchecked; new connections are checked as before. A customized `suricata.yaml` is kept as it is:
  add `midstream-policy: ignore` under `stream:` yourself.

### 24.9.1.11~test2 (2026-12-22)

- Boot: a rule with `oif` or `iif` on an interface that does not exist yet at boot (PPPoE `ppp0`, VPN)
  made nftables discard the whole `/etc/nftables.conf`, leaving the firewall open after a reboot.
  The NAT wizards now write `oifname`/`iifname`. Check your own rules:
  `grep -rnwE 'oif|iif' /etc/firewallo /etc/nftables.conf`, change them to `oifname`/`iifname`, then save.
- Menu: shows whether the running rules are the ones loaded at boot, and asks before exiting with unsaved changes.
  It also warns about saved rules that use `oif`/`iif`.
- Save (`saveconf`): the boot file now starts with `flush ruleset` and is replaced only if it can be read back.
  It refuses to save a stopped (open) firewall.
- Ansible: Deploy, Restore Backup and Add Rule now also save the rules for boot.
- Configuration files: `$NFT`, `$IPT`, `$LANRANGE`, `$DMZRANGE` and `$VPNIF_1`, `$VPNIF_2`... now work in
  `filter/*`, `nat/firewallo.nat`, `mangle/firewallo.mangle` and `filter/dpi`. Before they were empty and those
  rules failed to load. **Rules that used them were skipped until now and will be loaded after the upgrade:
  check them first** with `grep -rn '\$NFT\|\$IPT\|VPNIF_\|RANGE' /etc/firewallo`.
- DPI (Suricata) reworked and marked **experimental** (menu `networkdpi-experimental`): until now it never blocked anything. Tested with Suricata 6.0 and 7.0 (`tests/dpi.sh`).
  - Suricata only saw the client-to-server half of each connection, so it could not read the site name.
    Now the whole connection is marked (`ct mark`) and both directions go to Suricata.
  - With Suricata in `accept` mode, traffic sent to DPI skipped the zone rules. Now Suricata only receives
    connections the firewall has already accepted: it can still block, but it can no longer let through what the
    firewall blocks.
  - UDP never reached Suricata (DNS, NTP, SIP... blocks did nothing). The DPI wizard now sends TCP and UDP by default.
  - The DPI wizard can also reject QUIC (UDP 443): browsers then fall back to TLS over TCP, where the site name is
    visible. Without this, YouTube, Facebook and Google bypassed the block.
  - Site blocks match the whole domain and its subdomains (`facebook.com` no longer blocks `notfacebook.com`), cover
    several domains per service (e.g. `fbcdn.net`), and also match plain HTTP. "Google Drive" no longer blocks all of
    Google. Bitcoin, Ethereum, BitTorrent and Tor were removed: they only blocked those projects' websites.
  - Protocol blocks now also work on UDP. Rule ids start at 1000001.
  - The Suricata wizard lists the active blocks and can remove them; rules are checked with `suricata -T` and
    reloaded without restarting Suricata. The networkdpi menu can list and remove DPI rules.
  - The menu warns when DPI rules are active but Suricata is stopped (that traffic passes unchecked).
  - Suricata is now recommended instead of required, and stopped and disabled where no DPI rule uses it
    (the DPI wizard starts it). `/etc/suricata/rules/block.rules` is created at install.
  - `suricata.service` is installed in `/etc/systemd/system` instead of overwriting Debian's file, which is restored
    by the next Suricata upgrade. `suricata.yaml` logs to `/var/log/suricata/suricata.log` (before, Suricata logged
    nothing), enables `suricatasc` and no longer needs `classification.config`.
  - Rules written by the old Suricata wizard (`msg:"Drop ..."`, sid below 1000000) stay active but are not listed by
    the new wizard: check `/etc/suricata/rules/block.rules` and remove them by hand.
  - Site blocking by name is a basic filter: encrypted DNS, ECH or a VPN can get around it.
- Configuration check: the menu and `start` now warn about problems in `firewallo.conf` without stopping the
  firewall: interfaces that do not exist (`ppp`/`tun`/`wg` ones only as "not present now"), an interface in more
  than one zone, malformed `LANRANGE`/`DMZRANGE`, a missing `nft`/`iptables` program, the obsolete `VERS=` line
  and `.dpkg-dist` files left by an upgrade. A typo in an interface name used to go unnoticed.
  **A fresh install with the example interfaces (`eth0`, `tun1`, `ipsec0`...) will show warnings until
  `firewallo.conf` is adapted.**

### 24.9.1.11~test1 (2026-12-19)

- DNS: the 10/minute limit now applies only to logs and no longer drops requests (thanks to @PietroMB, #29).
- DNS: removed the rules that accepted traffic coming from port 53.
- Logging of `established,related` connections is now off by default (nftables): set `DEBUG="yes"` in
  `/etc/firewallo/firewallo.conf` to enable it. If you keep an older configuration, add the line yourself
  (requested by @PietroMB, #29).
- An invalid DNS address no longer leaves the firewall locked.
- Fixed the nftables/iptables switch and the configuration restore.
- Upgrades keep your configuration and a customized `suricata.yaml`.
- Rules created by the Suricata wizard are now actually loaded: check `/etc/suricata/rules/block.rules` before upgrading.
- Removed the WireGuard scripts, which were not in the menu.
- Ansible: Deploy and Restore Backup restore the previous rules by themselves if the new ones lock Ansible out.

## 24.9.1.10 (2025-03-12)

Reconstructed from the published packages (see the note at the end).

- Stop and reset (nftables) created every chain on the input hook: they now use the right hooks.
- Firewall-to-WAN rules (`fw2wan`) did not work with more than one WAN interface (nftables and iptables).
- The mangle table now uses proper mangle chains (`PREROUTING`, `POSTROUTING`) instead of NAT chains;
  removed the NAT `INPUT` chain, which nftables does not support.
- Opening a chain in the filter menu no longer loads its explicit rules a second time.
- The menu refuses start, stop, restart and reset while another one is still running.
- `build.sh` asks before deleting old builds.

## 24.9.1 (2025-02-26)

First published release: zone firewall (LAN, WAN, DMZ, VPN) for nftables or iptables with a text menu,
wizards for filter, NAT and DPI rules, Suricata integration, translations (English, Italian) and Ansible playbooks.

---

Note on older versions: the packages published on GitHub were built from later commits than their tags.

| Release | Package built from | Tag on GitHub | Difference |
|---|---|---|---|
| 24.9.1 | `1c8f90b` (2025-02-26) | `24.9.1` → `5101e47` (2025-02-22) | license headers only |
| 24.9.1.10 | `02d39b8` (2025-03-12) | `current` → `a6173a9` (2025-03-06) | the tag lacks the last two fixes listed above |
