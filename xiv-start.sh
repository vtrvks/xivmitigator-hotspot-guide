#!/bin/bash

# =============================================================================
# XivMitmLatencyMitigator — session startup script
# Run as root: sudo su, then /root/xiv-start.sh
# =============================================================================

# --- Root check ---
if [ "$EUID" -ne 0 ]; then
  echo "[ERROR] This script must be run as root."
  echo "        Switch to root first: sudo su"
  exit 1
fi

# --- Auto-detect NAT interface and gateway ---
# VirtualBox NAT gateways always live in 10.0.x.x.
# The bridge adapter (hotspot) uses a 192.168.x.x gateway — filtered out here.
NAT_GW=$(ip route show default | awk '$3 ~ /^10\.0\./ {print $3}' | head -n1)
NAT_IFACE=$(ip route show default | awk -v gw="$NAT_GW" '$3 == gw {print $5}' | head -n1)

# --- If not found, try to recover the NAT adapter automatically ---
# This happens when the kernel skips the NAT default route because the bridge
# adapter already claimed one. We bring up each non-bridge interface, run
# dhclient, derive the VirtualBox NAT gateway from the assigned IP, and add
# the missing default route with a higher metric.
if [ -z "$NAT_GW" ] || [ -z "$NAT_IFACE" ]; then
  echo "[WARN] NAT default route not found. Attempting automatic recovery..."

  for iface in $(ip -o link show | awk -F': ' '{print $2}' | grep -v lo); do
    # Skip the bridge/hotspot adapter (it has a 192.168.x.x address)
    if ip addr show "$iface" | grep -q '192\.168\.'; then
      continue
    fi
    echo "[..] Trying $iface..."
    ip link set "$iface" up
    dhclient "$iface" 2>/dev/null
    sleep 2
    IFACE_IP=$(ip addr show "$iface" | awk '/inet 10\.0\./ {print $2}' | cut -d/ -f1 | head -n1)
    if [ -n "$IFACE_IP" ]; then
      # VirtualBox NAT gateway is always x.x.x.2
      GW=$(echo "$IFACE_IP" | awk -F. '{print $1"."$2"."$3".2"}')
      ip route add default via "$GW" dev "$iface" metric 200 2>/dev/null
      echo "[OK] Recovered: $iface ($IFACE_IP) → gateway $GW"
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

# --- Enable IP forwarding ---
echo 1 > /proc/sys/net/ipv4/ip_forward
echo "[OK] IP forwarding enabled"

# --- NAT masquerade (idempotent) ---
if ! iptables -t nat -C POSTROUTING -o "$NAT_IFACE" -j MASQUERADE 2>/dev/null; then
  iptables -t nat -A POSTROUTING -o "$NAT_IFACE" -j MASQUERADE
  echo "[OK] iptables MASQUERADE rule added"
else
  echo "[OK] iptables MASQUERADE rule already present, skipping"
fi

# --- FFXIV server routes (idempotent via 'replace') ---
FFXIV_SUBNETS=(
  "204.2.29.0/24"
  "119.252.36.0/24"
  "119.252.37.0/24"
  "153.254.80.0/24"
  "80.239.145.0/24"
)

for subnet in "${FFXIV_SUBNETS[@]}"; do
  ip route replace "$subnet" via "$NAT_GW" dev "$NAT_IFACE"
  echo "[OK] Route: $subnet via $NAT_GW"
done

echo ""
echo "-----------------------------------------------"
echo " All routes configured. Starting mitigator..."
echo "-----------------------------------------------"
echo ""

# --- Run mitigator ---
python3 /root/mitigate.py
