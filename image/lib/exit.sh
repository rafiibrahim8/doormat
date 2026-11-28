# shellcheck shell=bash
# Exit role: terminates the tunnel(s) and NATs AP-host traffic out to the internet.
#   vps         -> WireGuard client to the VPS hub (dials out, keepalive)
#   exit-public -> WireGuard server, the AP host dials in
#   ap-public   -> WireGuard client, dials the AP host (keepalive)

exit_ifaces() {
  local l=()
  mode_enabled vps && l+=("$VPS_WG_IF")
  mode_enabled exit-public && l+=("$EXIT_PUBLIC_WG_IF")
  mode_enabled ap-public && l+=("$AP_PUBLIC_WG_IF")
  echo "${l[@]}"
}
exit_subnets() {
  local l=()
  mode_enabled vps && l+=("$VPS_SUBNET")
  mode_enabled exit-public && l+=("$EXIT_PUBLIC_SUBNET")
  mode_enabled ap-public && l+=("$AP_PUBLIC_SUBNET")
  echo "${l[@]}"
}

exit_apply_nft() {
  local ifs subs
  ifs=$(exit_ifaces); subs=$(exit_subnets)
  ifs="\"${ifs// /\", \"}\""; subs=${subs// /, }
  {
    echo "table inet doormat"
    echo "delete table inet doormat"
    echo "table inet doormat {"
    echo "  chain forward {"
    echo "    type filter hook forward priority filter; policy accept;"
    echo "    ct state invalid counter drop comment \"not NAT-able: would leave un-NATed\""
    if ! is_false "$EXIT_BLOCK_LAN"; then
      echo "    iifname { $ifs } ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3 } counter drop comment \"no access to the exit node's LAN / special ranges\""
    fi
    if [[ -n $EXIT_BLOCK_EXTRA ]]; then
      echo "    iifname { $ifs } ip daddr { ${EXIT_BLOCK_EXTRA// /, } } counter drop comment \"EXIT_BLOCK_EXTRA\""
    fi
    echo "    iifname { $ifs } meta nfproto ipv6 drop"
    echo "  }"
    echo "  chain input {"
    echo "    type filter hook input priority filter; policy accept;"
    echo "    iifname { $ifs } ct state != { established, related } counter drop comment \"tunnel peers can't open anything on the exit container\""
    echo "  }"
    echo "  chain postrouting {"
    echo "    type nat hook postrouting priority srcnat; policy accept;"
    echo "    ip saddr { $subs } oifname != { $ifs } masquerade"
    echo "  }"
    echo "}"
  } >"$RUN_DIR/rules.nft"
  nft -f "$RUN_DIR/rules.nft" || { log "nft rules failed to load"; return 1; }
}

exit_setup() {
  local rc=0
  if mode_enabled vps; then
    wg_up "$VPS_WG_IF" "$(host_cidr "$VPS_SUBNET" "$VPS_EXIT_ID")" || rc=1
    wg_maintain_endpoint "$VPS_WG_IF"
  fi
  if mode_enabled exit-public; then
    wg_up "$EXIT_PUBLIC_WG_IF" "$(host_cidr "$EXIT_PUBLIC_SUBNET" "$EXIT_PUBLIC_EXIT_ID")" || rc=1
  fi
  if mode_enabled ap-public; then
    wg_up "$AP_PUBLIC_WG_IF" "$(host_cidr "$AP_PUBLIC_SUBNET" "$AP_PUBLIC_EXIT_ID")" || rc=1
    wg_maintain_endpoint "$AP_PUBLIC_WG_IF"   # re-resolve AP_PUBLIC_ENDPOINT (DDNS) when stale
  fi
  return $rc
}

exit_main() {
  trap 'for i in $(exit_ifaces); do wg_down "$i"; done; exit 0' TERM INT
  exit_apply_nft || die "could not load NAT rules"
  until with_lock exit_setup; do log "tunnel setup failed, retrying"; nap 5; done
  log "exit node ready (modes: $MODES_ENABLED)"
  while :; do
    nap "$WATCHDOG_INTERVAL"
    with_lock exit_setup || log "tunnel check failed"
  done
}

exit_status() {
  local i
  echo "role      : exit"
  for i in $(exit_ifaces); do
    if ip link show dev "$i" >/dev/null 2>&1; then
      echo "tunnel    : $i up, last handshake $(fmt_age "$(wg_handshake_age "$i")")"
      wg show "$i" | sed 's/^/  /'
    else
      echo "tunnel    : $i DOWN"
    fi
  done
}

exit_health() {
  local i
  for i in $(exit_ifaces); do ip link show dev "$i" >/dev/null 2>&1 || { echo "$i down"; return 1; }; done
  echo ok
}
