# XivMitmLatencyMitigator — PS5 + VirtualBox + Windows Hotspot Setup Guide

A personal setup guide for running [XivMitmLatencyMitigator](https://github.com/Soreepeong/XivMitmLatencyMitigator) on a **PS5** using a **VirtualBox VM** bridged through a **Windows Mobile Hotspot**.

> **This is not the original tool.** This repo documents a specific working setup as a reference for others attempting the same configuration. Your network interfaces, IPs, and gateway will differ — the guide explains what to adapt and where.

---

## How it works

The VM sits between your PS5 and the internet. The PS5 connects to your PC's hotspot and uses the VM as its gateway. The VM intercepts FFXIV traffic, applies the latency mitigation, and forwards everything else through a secondary NAT adapter.

```
PS5 → Windows Hotspot → VM (bridge adapter) → mitigate.py → VM (NAT adapter) → internet
```

---

## Prerequisites

- Windows PC with Wi-Fi (to host the hotspot the PS5 connects to)
- [Oracle VirtualBox](https://www.virtualbox.org/) installed
- A Linux VM — this guide uses **Debian 13**, but any Debian-based distro works
- FFXIV installed on Steam (you need `ffxiv_dx11.exe` from the game files)
- Python 3 installed in the VM (`apt install python3`)

---

## One-time Setup

### 1. VirtualBox VM

Create a new VM with these settings:

| Setting | Value |
|---|---|
| OS | Debian 64-bit (or any Linux) |
| RAM | 1024 MB or more |
| Disk | 8 GB minimum |
| **Adapter 1** | Bridged → your hotspot adapter (see note below) |
| **Adapter 2** | NAT |

**Finding your hotspot adapter:** In Windows, go to Settings → Network & Internet → Mobile Hotspot and turn it on. Then in VirtualBox, Adapter 1 should be set to Bridged and pointed at the adapter named something like `Microsoft Wi-Fi Direct Virtual Adapter`. There may be more than one — if the bridge doesn't get an IP, try the other one.

---

### 2. VM network configuration

Boot the VM and edit `/etc/network/interfaces` as root:

```
sudo su
nano /etc/network/interfaces
```

Replace the contents with:

```
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

auto enp0s3
iface enp0s3 inet static
    address <VM_IP>
    netmask 255.255.255.0
    gateway <HOTSPOT_GATEWAY>

auto enp0s8
iface enp0s8 inet dhcp
    post-up ip route replace default via
10.0.3.2 dev enp0s8 metric 200
```

**What to substitute:**

- `enp0s3` / `enp0s8` — run `ip addr` in the VM to see your actual interface names. The bridge adapter (Adapter 1) is usually `enp0s3`, the NAT adapter (Adapter 2) is usually `enp0s8`.
- `<HOTSPOT_GATEWAY>` — Windows Mobile Hotspot default is `192.168.137.1`. Confirm in Windows by running `ipconfig` and looking at the "Local Area Connection* X" adapter while the hotspot is on.
- `<VM_IP>` — pick any free IP in the hotspot subnet (e.g. `192.168.137.216` if the gateway is `192.168.137.1`). This must be static so the PS5 always finds it.

Reboot the VM (`reboot`) and verify both interfaces are up with `ip addr`.

---

### 3. Required files in the VM

Both files must be placed in **`/root/`** on the VM — the script calls them with absolute paths. Placing them anywhere else will cause a "No such file or directory" error even if `mitigate.py` runs fine from your current directory.

- `mitigate.py` — download from the [original repo](https://github.com/Soreepeong/XivMitmLatencyMitigator/blob/main/mitigate.py)
- `ffxiv_dx11.exe` — copy from your Windows game installation:
  ```
  C:\Program Files (x86)\Steam\steamapps\common\FINAL FANTASY XIV Online\game\
  ```

To transfer files from Windows to the VM, use `scp` (requires SSH running in the VM — see [Troubleshooting](#ssh-password-authentication-refused)):
```powershell
scp C:\path\to\mitigate.py xivalex@192.168.137.216:/home/xivalex/mitigate.py
scp "C:\Program Files (x86)\Steam\steamapps\common\FINAL FANTASY XIV Online\game\ffxiv_dx11.exe" xivalex@192.168.137.216:/home/xivalex/ffxiv_dx11.exe
```
Then in the VM move both to `/root/`:
```bash
sudo su
mv /home/xivalex/mitigate.py /root/mitigate.py
mv /home/xivalex/ffxiv_dx11.exe /root/ffxiv_dx11.exe
```

---

### 4. Create xiv-start.sh

In the VM as root, create the startup script. Type each line manually — **do not use Tab for indentation**:

> **Tip:** Instead of typing this manually, transfer `xiv-start.sh` from this repo using `scp` (see [Step 3](#3-required-files-in-the-vm)) and move it to `/root/`. Only use the block below if you prefer to create it by hand.

```bash
cat > /root/xiv-start.sh << 'EOF'
#!/bin/bash

if [ "$EUID" -ne 0 ]; then
  echo "[ERROR] Run as root: sudo su, then /root/xiv-start.sh"
  exit 1
fi

NAT_GW=$(ip route show default | awk '$3 ~ /^10\.0\./ {print $3}' | head -n1)
NAT_IFACE=$(ip route show default | awk -v gw="$NAT_GW" '$3 == gw {print $5}' | head -n1)

if [ -z "$NAT_GW" ] || [ -z "$NAT_IFACE" ]; then
  echo "[WARN] NAT default route not found. Attempting automatic recovery..."
  for iface in $(ip -o link show | awk -F': ' '{print $2}' | grep -v lo); do
    if ip addr show "$iface" | grep -q '192\.168\.'; then
      continue
    fi
    echo "[..] Trying $iface..."
    ip link set "$iface" up
    dhclient "$iface" 2>/dev/null
    sleep 2
    IFACE_IP=$(ip addr show "$iface" | awk '/inet 10\.0\.\/ {print $2}' | cut -d/ -f1 | head -n1)
    if [ -n "$IFACE_IP" ]; then
      GW=$(echo "$IFACE_IP" | awk -F. '{print $1"."$2"."$3".2"}')
      ip route add default via "$GW" dev "$iface" metric 200 2>/dev/null
      echo "[OK] Recovered: $iface ($IFACE_IP) gateway $GW"
      NAT_IFACE="$iface"
      NAT_GW="$GW"
      break
    fi
  done
fi

if [ -z "$NAT_IFACE" ] || [ -z "$NAT_GW" ]; then
  echo "[ERROR] Could not detect or bring up NAT interface."
  echo "        Run: ip route show default"
  echo "        Run: ip addr"
  exit 1
fi

echo "[OK] NAT interface : $NAT_IFACE"
echo "[OK] NAT gateway   : $NAT_GW"

echo 1 > /proc/sys/net/ipv4/ip_forward
echo "[OK] IP forwarding enabled"

if ! iptables -t nat -C POSTROUTING -o "$NAT_IFACE" -j MASQUERADE 2>/dev/null; then
  iptables -t nat -A POSTROUTING -o "$NAT_IFACE" -j MASQUERADE
  echo "[OK] iptables MASQUERADE rule added"
else
  echo "[OK] iptables MASQUERADE already present, skipping"
fi

for subnet in 204.2.29.0/24 119.252.36.0/24 119.252.37.0/24 153.254.80.0/24 80.239.145.0/24; do
  ip route replace "$subnet" via "$NAT_GW" dev "$NAT_IFACE"
  echo "[OK] Route: $subnet via $NAT_GW"
done

echo ""
echo "--- All routes configured. Starting mitigator... ---"
echo ""

python3 /root/mitigate.py
EOF
chmod +x /root/xiv-start.sh
```

The script auto-detects the NAT interface and gateway. If the default route is missing after reboot (common with dual-adapter VMs), it brings the NAT adapter up and recovers automatically.

---

### 5. PS5 network configuration

On the PS5, go to Settings → Network → Set Up Internet Connection → Use LAN Cable or Wi-Fi (whichever applies) → Custom.

| Field | Value |
|---|---|
| IP Address | Any free IP in the hotspot subnet (e.g. `192.168.137.200`) |
| Subnet Mask | `255.255.255.0` |
| Default Gateway | `<VM_IP>` (the static IP you set in step 2) |
| Primary DNS | `1.1.1.1` |
| Secondary DNS | `8.8.8.8` |

---

## Every Session

### Step 1 — Windows
Enable **Mobile Hotspot**: Settings → Network & Internet → Mobile Hotspot.

### Step 2 — VirtualBox
Start the VM, log in, then switch to root:
```bash
sudo su
```

### Step 3 — VM
Run the startup script:
```bash
/root/xiv-start.sh
```
Wait until you see `Listening on ('0.0.0.0', XXXXX)...` — the mitigator is now running.

### Step 4 — PS5
Open FFXIV and log in normally. **Stop at the character selection screen. Do not enter the game yet.**

### Step 5 — Windows PowerShell (as Administrator)
Add the routes **without `/p`** (temporary — prevents a login screen bug):
```powershell
route add 119.252.36.0 mask 255.255.255.0 <VM_IP>
route add 119.252.37.0 mask 255.255.255.0 <VM_IP>
route add 153.254.80.0 mask 255.255.255.0 <VM_IP>
route add 204.2.29.0 mask 255.255.255.0 <VM_IP>
route add 80.239.145.0 mask 255.255.255.0 <VM_IP>
```
Replace `<VM_IP>` with the static IP you assigned to the VM (e.g. `192.168.137.216`).

> **Why after character select?** Adding routes before login causes the FFXIV login screen to go blank or lose its buttons. Always add them after you reach the character selection screen.

### Step 6 — PS5
Select your character and enter the game. If you see output appearing in the VM terminal, the mitigator is working.

---

## Stopping

Press `Ctrl+C` in the VM to stop the script, then shut down the VM. The PowerShell routes are temporary and disappear on the next Windows reboot automatically.

---

## Troubleshooting

### FFXIV login screen is blank or missing buttons
Routes were added before login or saved permanently with `/p`. Delete them in PowerShell:
```powershell
route delete 119.252.36.0
route delete 119.252.37.0
route delete 153.254.80.0
route delete 204.2.29.0
route delete 80.239.145.0
```
Restart FFXIV and only add routes after reaching the character selection screen.

### TimeoutError when entering the game
Stop the script with `Ctrl+C` and run `/root/xiv-start.sh` again.

### NAT adapter has no IP after VM reboot
```bash
ip link set <nat_iface> up
dhclient <nat_iface>
```
Replace `<nat_iface>` with the name of your NAT adapter (e.g. `enp0s8`). You can find it with `ip addr`.

### xiv-start.sh auto-detection fails
This should be rare — the script attempts to recover the NAT adapter automatically. If it still fails, run:
```bash
ip route show default
ip addr
```
If `enp0s8` (or your NAT adapter) has a `10.0.x.x` address but no default route, add it manually and retry:
```bash
ip route add default via 10.0.3.2 dev enp0s8 metric 200
/root/xiv-start.sh
```
Replace `10.0.3.2` and `enp0s8` with whatever `ip addr` shows for your NAT adapter.

### SSH password authentication refused
By default, Debian disables password login via SSH. To enable it:
```bash
sudo su
nano /etc/ssh/sshd_config
```
Find the line `#PermitRootLogin prohibit-password` and add below it:
```
PasswordAuthentication yes
```
Save (`Ctrl+X`, `Y`, Enter) and restart SSH:
```bash
systemctl restart ssh
```
This is safe to do since the VM is local and only reachable through the hotspot.

### xiv-start.sh does not exist
Re-create it following the instructions in [Step 4](#4-create-xiv-startsh) above.

---

## Credits

This setup is built entirely on top of [XivMitmLatencyMitigator](https://github.com/Soreepeong/XivMitmLatencyMitigator) by [Soreepeong](https://github.com/Soreepeong), licensed under the [Apache License 2.0](https://github.com/Soreepeong/XivMitmLatencyMitigator/blob/main/LICENSE).

`mitigate.py` and all core logic belong to the original project. This repo only documents a specific deployment setup and provides a helper shell script. Do not redistribute `mitigate.py` — download it directly from the source linked above.

`ffxiv_dx11.exe` is property of Square Enix. It is required by the mitigator to read game packet structures and must be copied from your own licensed installation.
