# Firewallo

**Firewallo** is a firewall manager for Debian GNU/Linux that uses iptables or nftables. This project was born in 2003 for personal use. If you think this is interesting for you, write to me, and you'll make me happy.

---

## 📌 Supported OS

- Debian 12

---

## 🎇 Install

Download the latest version from [Releases · un1x80/firewallo · GitHub](https://github.com/un1x80/firewallo/releases).

```bash
wget https://github.com/un1x80/firewallo/releases/download/current/firewallo-24.9.1.10-amd64.deb
apt install ./firewallo-24.9.1.10-amd64.deb -y
```

---

## 🔐 Basic Usage

Execute **Firewallo** from a root shell and select an option from the configuration menu. Here is how the interface looks:

### Main Menu

![Firewallo Main Menu](./usr/share/doc/firewallo/firewallo_main_menu.png)

### Starting Firewall

![Firewallo Start](./usr/share/doc/firewallo/firewallo_starting.png)

---

## 🛠️ Build

### Local Build
```bash
git clone -b <main|test> https://github.com/un1x80/firewallo.git
cd firewallo/usr/share/doc/firewallo/ ; ./build.sh local 
```

### GIT Build (Test or Main)
```bash
wget https://raw.githubusercontent.com/un1x80/firewallo/main/usr/share/doc/firewallo/build.sh
chmod +x build.sh ; ./build.sh git <main|test>
```

---

## 🧪 Test and upgrade

```bash
tests/run.sh                                  # local tests: no root, the PC firewall is not touched
usr/share/doc/firewallo/build.sh batch /tmp   # only build the .deb, no prompts
```

Upgrade keeping your configuration:

```bash
apt install -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" ./package.deb
```

Install on the test firewall with Semaphore: push to the `test` branch, then run the deploy template
(`usr/local/firewallo/ansible/firew-install.yml`). Customized files in `/etc/firewallo` are kept.

---

## 💣 Uninstall

```bash
apt autoremove firewallo -y
```