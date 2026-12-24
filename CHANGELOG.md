# Changelog

Changes that matter to people who install and use Firewallo, newest first.
The release notes on GitHub are taken from here.

## 27.1 (in development)

- **iptables is no longer supported: nftables only.** If `firewallo.conf` is set to iptables the package refuses to
  install before changing anything: stay on 24.9.2, or switch to nftables first (menu `nft-iptables`).
  Your own rules written with `iptables` or `$IPT` must be converted by hand.
- nftables rules are now checked first and then loaded all together, in one step. A wrong rule no longer passes
  unnoticed: it is skipped and shown with its error (`WRONG RULE SKIPPED`), and all the others are loaded.
- `restart` and `saveconf` no longer open the firewall while they reload the rules, and `restart` shows the errors.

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
