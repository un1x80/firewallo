# Changelog

Changes that matter to people who install and use Firewallo, newest first.
The release notes on GitHub are taken from here.

## 24.9.1.11 (in testing)

### 24.9.1.11~test2 (not released yet)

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
- DPI: with Suricata in `accept` mode, traffic sent to DPI was accepted without going through the zone rules.
  Now Suricata only receives traffic the firewall has already accepted, so it can still block but can no longer
  let through what the firewall blocks. Suricata no longer sees (or alerts on) blocked traffic.
  Existing DPI rules keep working unchanged.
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
