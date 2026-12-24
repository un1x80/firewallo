# Firewallo

**Firewallo** is a zone-based firewall manager for Debian GNU/Linux, built on nftables, for IPv4 and IPv6.
This project was born in 2003 for personal use. If you think this is interesting for you, write to me, and you'll make me happy.

## First steps

1. Run `firewallo` as root.
2. `conf`: put your network interfaces in the right zone. Check that the one you connect from is in `LANIF`.
3. `filter`: open the ports you need. By default SSH to the firewall is allowed from the LAN and the DMZ.
4. `start`: loads the rules. Wrong rules are skipped and shown on screen.
5. `saveconf`: loads the same rules at boot. Without it nothing is loaded at boot.

## Files

- `/etc/firewallo`: your configuration, kept by upgrades
- `/var/lib/firewallo/rules.nft`: rules loaded at boot by `firewallo.service`
- `/var/log/firewallo/status.log`: output of the last start or stop

A port opened without an address (`TCPPORT="22"`) is open for IPv4 and IPv6. `IPV6="no"` in `firewallo.conf` blocks all IPv6.

After an upgrade from 24.9.x run `start` and `saveconf`: until then IPv6 is not filtered.

Documentation and source code: https://github.com/un1x80/firewallo
