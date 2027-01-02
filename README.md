# 🔥🛡️ Firewallo

**Firewallo** is a zone-based firewall manager for Debian GNU/Linux, built on nftables, for IPv4 and IPv6.
This project was created in 2003 for personal use and is developed in spare time; it comes without any warranty.
You assign each network interface to a zone (LAN, WAN, DMZ, VPN) and write the rules for each direction, such as `lan2wan` or `wan2fw`,
from a menu or by editing plain text files.

> This branch is version **27.1, in development**. The latest release is on the `main` branch.
> Version 24.9.2 is the last one that supports iptables. See [CHANGELOG.md](CHANGELOG.md) before upgrading.

**Use it on a machine dedicated to being the firewall.** Firewallo replaces all the nftables rules of the machine, not only its own, on `start`, `stop`, `reset`
and at boot: on a computer that also runs Docker, fail2ban or virtual machines, their rules disappear until those services are restarted.
`start` does it in one step, so the firewall is never open while the rules change.

---

## ✅ Supported OS

- Debian 13
- Debian 12

---

## 🛠️ Presets and architecture decisions
📌 One table for both protocols: the filter chains are in `table inet filter`, so the same rules apply to IPv4 and IPv6.

| Rule | Applies to |
|---|---|
| `TCPPORT="22"`, or a rule without addresses | IPv4 and IPv6 |
| with `ip saddr` / `ip daddr` | IPv4 only |
| with `ip6 saddr` / `ip6 daddr` | IPv6 only |

Remember this when you open a port without an address: it is open on both.
Set `IPV6="no"` in `firewallo.conf` to block all IPv6.
Files written for older versions, with `ip filter`, still work. Your own scripts that run `nft ... ip filter` must use `inet filter`.

📌 **IPv4 only for now:** blocking sites and apps (Suricata does not see that traffic in IPv6), NAT, internet lines (SD-WAN), and the addresses in their wizards.
Rules, ports, countries, pings and ICMP, flood limits and the IPS work for IPv6 too.
Firewallo does not turn on IPv6 forwarding: set it yourself if the firewall has to route IPv6.

📌All DNS traffic (tcp/udp port 53) is allowed only to the root servers and to the DNS servers explicitly defined in the configuration file.
Any other DNS requests to unspecified servers are blocked by default.
Pings from the DMZ to the LAN and the VPN, and from the WAN to the inside, are closed unless a rule of the zone opens them. The others are open, also from the internet to the firewall.
For ICMP the rules of the zone come before these defaults: `firewallo-ctl add wan2fw icmp ping drop` stops the answers to pings from the internet.
This includes the rules without a protocol: "drop everything from 10.0.0.5" stops its pings too.
DNS is never accepted from the WAN. A DNS server in the LAN is reachable from the DMZ only if you open port 53 in `dmz2lan`.

📌The following ports are allowed from LAN to WAN:

    TCP: 20, 21, 22, 23, 25, 80, 110, 143, 443, 995

    UDP: 123

From the LAN to the firewall only SSH (TCP 22) is open. The firewall itself can reach the internet on TCP 21, 25, 53, 80, 443 and UDP 53.
All other traffic is blocked by default.

📌All subnets listed in LANRANGE are automatically subject to NAT masquerading via the interfaces defined in WAN.
In contrast, subnets defined in DMZRANGE are excluded from masquerading by default.

📌start and restart check all the rules first, then load them in one step: the firewall is never open in between.
A wrong rule is skipped and shown on screen, all the others are loaded.
**stop and reset open the firewall: everything is accepted.** stop keeps the masquerading of LANRANGE, reset removes that too.

📌Zone chains without rules (such as `lan2lan` if its file is empty) are not created: that traffic is dropped by the default policy as before.

📌saveconf saves the running rules and loads them at boot, before the network is up (`firewallo.service`).
If the saved rules cannot be loaded, the firewall starts from `/etc/firewallo`. If that fails too, it loads emergency rules: everything is closed but SSH from the LAN.
saveconf also turns off `nftables.service`, which would empty the rules when it stops or is updated.
**Without saveconf nothing is loaded at boot.**

---

## 📁 Where things are

| Path | Content |
|---|---|
| `/etc/firewallo/firewallo.conf` | interfaces, zones, DNS servers, networks |
| `/etc/firewallo/filter/` | one file for each direction (`lan2wan`, `wan2fw`...) |
| `/etc/firewallo/nat/`, `mangle/`, `route/` | NAT, mangle and routes |
| `/etc/firewallo/suricata/` | Suricata, used by `firewallo-suricata.service`: configuration, sites and apps to block |
| `/var/lib/firewallo/rules.nft` | rules saved by `saveconf`, loaded at boot |
| `/var/lib/firewallo/versions/` | the last 100 versions of `/etc/firewallo` |
| `/var/log/firewallo/status.log` | output of the last start or stop |
| `/usr/share/firewallo`, `/usr/libexec/firewallo` | the program: do not edit, upgrades replace it |

You can also start the firewall without the menu:

```bash
/usr/libexec/firewallo/firewallo.nft start
```

---

## 🎇 Install

Download the latest version from [Releases · un1x80/firewallo · GitHub](https://github.com/un1x80/firewallo/releases).

```bash
wget https://github.com/un1x80/firewallo/releases/download/current/firewallo-24.9.1.10-amd64.deb
apt install ./firewallo-24.9.1.10-amd64.deb -y
```

That is the latest stable version, and this page describes 27.1: the test packages of 27.1 are on the same page, marked as pre-release.

---

## 🔐 Basic Usage

Execute **Firewallo** from a root shell and select an option from the configuration menu. Here is how the interface looks:

### Main Menu

![Firewallo Main Menu](./docs/firewallo_main_menu.png)

### Starting Firewall

![Firewallo Start](./docs/firewallo_starting.png)

---

## ⌨️ Commands for scripts

`firewallo-ctl` does everything the menu does, without questions; with `--json` the answer is JSON.

```bash
firewallo-ctl status
firewallo-ctl list lan2wan
firewallo-ctl add lan2wan tcp 8090 from 10.0.0.0/24 comment "web app"
firewallo-ctl edit lan2wan 3 tcp 8091 comment "new port"     # keeps its place
firewallo-ctl move lan2wan 3 1                              # the first rule that matches wins
firewallo-ctl del lan2wan 3
firewallo-ctl add lan2wan rule "udp length 100 drop"            # any nftables rule
firewallo-ctl add lan2wan tcp 443 from 10.0.0.5 ips on sdwan backup   # checked by the IPS, on that internet line
firewallo-ctl port add lan2fw tcp 8443
firewallo-ctl add wan2fw icmp ping from 203.0.113.5      # this address can ping the firewall...
firewallo-ctl add wan2fw icmp ping drop                  # ...and nobody else from the internet
firewallo-ctl nat dnat ppp0 tcp 443 10.40.40.10 comment "web"
firewallo-ctl dos set syn-src=50/100 icmp-src=20         # flood limits from the WAN, off by default
firewallo-ctl dos                                        # limits and dropped packets; before using "dst" limits read man firewallo-ctl
firewallo-ctl ips update                                 # IPS with Suricata: download the signatures
firewallo-ctl ips zone wan2dmz lan2wan on                # zones to check, off by default
firewallo-ctl ips alert                                  # report only; "ips block" also blocks
firewallo-ctl geo on
firewallo-ctl geo accept wan2fw from IT tcp dport 22     # rules by country (IP Geolocation by DB-IP, https://db-ip.com)
firewallo-ctl geo block wan2fw from RU,CN
firewallo-ctl route add 10.20.0.0/16 via 192.168.1.254   # static route, then apply
firewallo-ctl sdwan add fiber ppp0                       # internet lines: the first is the main one
firewallo-ctl sdwan add backup ens22 via 192.168.0.254
firewallo-ctl sdwan failover                             # move the traffic when a line fails, then apply
firewallo-ctl sdwan profile add voice jitter fiber,backup max-latency 150 max-jitter 30 max-loss 1
firewallo-ctl sdwan rule add voice in lan udp 5060,10000:20000   # this traffic uses that profile
firewallo-ctl conf set LANRANGE "10.0.0.0/24 10.1.0.0/24"
firewallo-ctl apply      # load the rules: without a confirm within 60 seconds the previous ones come back
firewallo-ctl confirm
firewallo-ctl save       # load them at boot too
firewallo-ctl tool start ping 1.1.1.1 from ens22   # network tools from the firewall: prints an id, then "tool read <id>"
firewallo-ctl version             # every confirm or start with changed files makes a version
firewallo-ctl version show 7 filter/lan2wan   # a file as it was in version 7
firewallo-ctl version diff 7      # what changed since version 7
firewallo-ctl version restore 7   # put its files back, then apply
```

All the options are in `man firewallo-ctl`. A practical guide in Italian: [docs/firewallo-ctl.it.md](docs/firewallo-ctl.it.md).

### Network tools

`firewallo-ctl tool` runs ping, traceroute, mtr, iperf3, DNS and other checks from the firewall. The programs it uses are not
installed with Firewallo. To have them all, as root on the firewall:

```bash
apt install --no-install-recommends mtr-tiny traceroute iperf3 bind9-dnsutils conntrack iputils-ping
firewallo-ctl tool      # "ok" next to each tool, or the command that installs the missing one
```

If `iperf3` asks whether to start as a daemon, answer no: it is only used to connect to a server elsewhere, and towards the internet it needs its port
(5201) open in `fw2wan`. The rules do not have to be loaded again.

## 🛠️ Build and test

The package is built with debhelper: `apt install --no-install-recommends debhelper`.

```bash
git clone -b next https://github.com/un1x80/firewallo.git
cd firewallo
tests/run.sh                                  # local tests: no root, the PC firewall is not touched. Without conntrack the SD-WAN ones are skipped
./build.sh /tmp                               # build the .deb in /tmp, no root, no prompts
```

---

## ⬆️ Upgrade

Upgrade keeping your configuration:

```bash
apt install -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" ./package.deb
```

Then run `start` and `saveconf` from the menu. Coming from 24.9.x this is required: until then the old rules stay active
and **IPv6 is not filtered**.

With Ansible or Semaphore use `ansible/firew-install.yml`: it installs the package, starts the firewall and saves the rules.
If the new rules lock Ansible out, the previous ones come back by themselves. Customized files in `/etc/firewallo` are kept.

---

## 💣 Uninstall

```bash
apt remove firewallo   # keeps your configuration and the saved rules
apt purge firewallo    # deletes them too
```

The rules already loaded stay active until the next reboot.
