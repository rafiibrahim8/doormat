# shellcheck shell=bash
# VPS role: WireGuard hub. AP-host traffic arriving on the tunnel is handed back into
# the tunnel (WireGuard routes it to the exit peer, which owns 0.0.0.0/0); replies
# go to the AP host (most specific AllowedIPs). No NAT: nothing egresses from the VPS.

# The hub only ever forwards tunnel -> tunnel. Anything else (e.g. decrypted AP-host traffic
# falling through to the container's eth0) is dropped; tunnel peers can't open anything here.
vps_apply_nft() {
  local ifc=$VPS_WG_IF
  {
    echo "table inet doormat"
    echo "delete table inet doormat"
    echo "table inet doormat {"
    echo "  chain forward {"
    echo "    type filter hook forward priority filter; policy drop;"
    echo "    iifname \"$ifc\" oifname \"$ifc\" accept"
    echo "    counter drop comment \"hub forwards tunnel <-> tunnel only\""
    echo "  }"
    echo "  chain input {"
    echo "    type filter hook input priority filter; policy accept;"
    echo "    iifname \"$ifc\" ct state != { established, related } counter drop"
    echo "  }"
    # Only WireGuard itself leaves the container. ICMP errors the hub generates while forwarding
    # (TTL exceeded, host unreachable) would otherwise go to internet hosts from the VPS's IP.
    echo "  chain output {"
    echo "    type filter hook output priority filter; policy accept;"
    echo "    oifname != { \"lo\", \"$ifc\" } udp sport $VPS_PORT accept comment \"WireGuard\""
    echo "    oifname != { \"lo\", \"$ifc\" } counter drop comment \"hub emits nothing else\""
    echo "  }"
    echo "}"
  } >"$RUN_DIR/rules.nft"
  nft -f "$RUN_DIR/rules.nft" || { log "nft rules failed to load"; return 1; }
}

vps_setup() {
  local ifc=$VPS_WG_IF
  # Routing first (fail-closed blackhole), then the tunnel: no window where decrypted
  # packets could fall through to the main table.
  ip rule show pref 1000 | grep -q "iif $ifc" || ip rule add pref 1000 iif "$ifc" lookup "$VPS_RT_TABLE"
  ip route replace blackhole default metric 32000 table "$VPS_RT_TABLE"
  wg_up "$ifc" "$(host_cidr "$VPS_SUBNET" "$VPS_HOST_ID")" || return 1
  ip route replace default dev "$ifc" metric 100 table "$VPS_RT_TABLE"
}

vps_main() {
  trap 'wg_down "$VPS_WG_IF"; exit 0' TERM INT
  vps_apply_nft || die "could not load firewall rules"
  until with_lock vps_setup; do log "hub setup failed, retrying"; nap 5; done
  log "hub listening on udp/$VPS_PORT"
  while :; do
    nap "$WATCHDOG_INTERVAL"
    with_lock vps_setup || log "hub check failed"
  done
}

vps_status() {
  echo "role      : vps (hub)"
  if ip link show dev "$VPS_WG_IF" >/dev/null 2>&1; then
    wg show "$VPS_WG_IF" | sed 's/^/  /'
  else
    echo "tunnel    : $VPS_WG_IF DOWN"
  fi
}

vps_health() { ip link show dev "$VPS_WG_IF" >/dev/null 2>&1 && echo ok || { echo "$VPS_WG_IF down"; return 1; }; }
