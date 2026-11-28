# shellcheck shell=bash
# AP role: hotspot (hostapd + dnsmasq) -> kill switch -> active WireGuard tunnel.
# Everything here runs inside the doormat container's own network namespace.

MODE_FILE=$STATE_DIR/mode
LEASES=$STATE_DIR/dnsmasq.leases
HOSTAPD_CONF=$RUN_DIR/hostapd.conf
DNSMASQ_CONF=$RUN_DIR/dnsmasq.conf
HOSTAPD_PID=$RUN_DIR/hostapd.pid
DNSMASQ_PID=$RUN_DIR/dnsmasq.pid
NFT_TABLE=doormat

# ---------------------------------------------------------------- mode / tunnel
current_mode() {
  local m=""
  [[ -r $MODE_FILE ]] && m=$(<"$MODE_FILE")
  if [[ -z $m ]] || ! mode_enabled "$m"; then m=$MODE; fi
  echo "$m"
}
tun_for() {
  case $1 in
    vps)    echo "$VPS_WG_IF" ;;
    exit-public) echo "$EXIT_PUBLIC_WG_IF" ;;
    ap-public)   echo "$AP_PUBLIC_WG_IF" ;;
    *) die "unknown mode '$1'" ;;
  esac
}
tun_addr_for() {
  case $1 in
    vps)    host_cidr "$VPS_SUBNET" "$VPS_AP_ID" ;;
    exit-public) host_cidr "$EXIT_PUBLIC_SUBNET" "$EXIT_PUBLIC_AP_ID" ;;
    ap-public)   host_cidr "$AP_PUBLIC_SUBNET" "$AP_PUBLIC_AP_ID" ;;
  esac
}

# ---------------------------------------------------------------- hotspot card
# Permanent (wiphy) and current MAC of a card, space-padded; MAC randomisation changes only the latter.
card_macs() { echo " $(cat "/sys/class/net/$1/phy80211/macaddress" 2>/dev/null) $(cat "/sys/class/net/$1/address" 2>/dev/null) "; }

# Find the hotspot card inside this netns (moved in by doormat-phy).
find_ap_if() {
  local p n key=${AP_MATCH%%=*} val=${AP_MATCH#*=}
  for p in /sys/class/net/*/phy80211; do
    [[ -e $p ]] || continue
    n=$(basename "$(dirname "$p")")
    case $key in
      driver) [[ $(basename "$(readlink -f "/sys/class/net/$n/device/driver")") == "$val" ]] && { echo "$n"; return 0; } ;;
      mac)    [[ $(card_macs "$n") == *" ${val,,} "* ]] && { echo "$n"; return 0; } ;;
      name)   [[ $n == "$val" ]] && { echo "$n"; return 0; } ;;
      *) die "AP_MATCH must be driver=…, mac=… or name=… (got '$AP_MATCH')" ;;
    esac
  done
  return 1
}

wait_for_ap_if() {
  local n=0 ifc
  until ifc=$(find_ap_if); do
    (( n % 15 == 0 )) && log "waiting for the hotspot card ($AP_MATCH) — doormat-phy moves it in"
    n=$((n+1)); nap 2
  done
  echo "$ifc"
}

uplink_dev() { ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'; }

# ---------------------------------------------------------------- firewall
# Own table only; Docker's embedded-DNS rules in this netns are left alone.
# Safety switches (KILL_SWITCH, FORCE_DNS) are only off on an explicit false/no/0; IPv6 is always blocked.
apply_nft() {
  local ap=$1 tun=$2 up upaddr dns mss
  up=$(uplink_dev)
  upaddr=$(uplink_addr)
  dns=${CLIENT_DNS%% *}
  mss=$(( WG_MTU - 40 ))
  {
    echo "table inet $NFT_TABLE"
    echo "delete table inet $NFT_TABLE"
    echo "table inet $NFT_TABLE {"
    # Before conntrack/NAT: hotspot packets must carry a hotspot source address. Otherwise a
    # client could forge src=X and make the container *reply* to X via the uplink.
    echo "  chain antispoof {"
    echo "    type filter hook prerouting priority raw; policy accept;"
    echo "    iifname \"$ap\" meta nfproto ipv6 counter drop comment \"no-ipv6\""
    echo "    iifname \"$ap\" ip saddr != { $AP_SUBNET, 0.0.0.0 } counter drop comment \"spoofed source from hotspot\""
    echo "  }"
    echo "  chain input {"
    echo "    type filter hook input priority filter; policy accept;"
    echo "    iifname \"$ap\" ct state established,related accept"
    echo "    iifname \"$ap\" udp sport 68 udp dport 67 accept comment \"dhcp\""
    echo "    iifname \"$ap\" icmp type echo-request accept"
    echo "    iifname \"$ap\" counter drop comment \"nothing else on the container\""
    echo "    iifname \"$tun\" ct state != { established, related } counter drop comment \"tunnel peers may not open anything on the container\""
    echo "  }"
    echo "  chain forward {"
    echo "    type filter hook forward priority filter; policy drop;"
    echo "    ct state invalid counter drop comment \"not NAT-able\""
    echo "    oifname \"$tun\" tcp flags syn tcp option maxseg size > $mss tcp option maxseg size set $mss"
    echo "    iifname \"$tun\" tcp flags syn tcp option maxseg size > $mss tcp option maxseg size set $mss"
    echo "    iifname \"$ap\" oifname \"$tun\" accept"
    echo "    iifname \"$tun\" oifname \"$ap\" ct state established,related accept"
    if is_false "$KILL_SWITCH"; then
      echo "    iifname \"$ap\" oifname \"$up\" accept comment \"KILL_SWITCH=false\""
      echo "    iifname \"$up\" oifname \"$ap\" ct state established,related accept"
    fi
    echo "    iifname \"$ap\" counter drop comment \"killswitch\""
    echo "    counter drop comment \"only hotspot <-> tunnel is forwarded\""
    echo "  }"
    # The container itself only ever needs to send WireGuard (UDP) out of the uplink. Anything
    # else leaving via the uplink (echo replies, ICMP errors from forwarding, TCP resets) would
    # bypass the tunnel, so it is dropped.
    echo "  chain output {"
    echo "    type filter hook output priority filter; policy accept;"
    echo "    oifname \"$up\" udp sport { 67, 68 } counter drop comment \"DHCP never leaves via the uplink\""
    if [[ -n $upaddr ]]; then
      echo "    oifname \"$up\" meta l4proto udp ip saddr $upaddr accept comment \"WireGuard\""
    else
      echo "    oifname \"$up\" meta l4proto udp accept comment \"WireGuard\""
    fi
    echo "    oifname \"$up\" counter drop comment \"container emits nothing else via the uplink\""
    echo "  }"
    echo "  chain prerouting {"
    echo "    type nat hook prerouting priority dstnat; policy accept;"
    if ! is_false "$FORCE_DNS"; then
      echo "    iifname \"$ap\" meta l4proto { tcp, udp } th dport 53 dnat ip to $dns"
    fi
    echo "  }"
    echo "  chain postrouting {"
    echo "    type nat hook postrouting priority srcnat; policy accept;"
    echo "    oifname \"$tun\" ip saddr $AP_SUBNET masquerade"
    is_false "$KILL_SWITCH" && echo "    oifname \"$up\" ip saddr $AP_SUBNET masquerade"
    echo "  }"
    echo "}"
  } >"$RUN_DIR/rules.nft"
  nft -f "$RUN_DIR/rules.nft" || { log "nft rules failed to load"; return 1; }
}

# ---------------------------------------------------------------- routing
apply_rules() {
  local ap=$1 tun=$2
  while ip rule del pref 1000 2>/dev/null; do :; done
  while ip rule del pref 1001 2>/dev/null; do :; done
  ip rule add pref 1000 iif "$ap" lookup "$RT_TABLE"
  ip rule add pref 1001 oif "$tun" lookup "$RT_TABLE"   # for `doormat status` exit-IP check
  ip route flush table "$RT_TABLE" 2>/dev/null || true
  is_false "$KILL_SWITCH" || ip route replace blackhole default metric 32000 table "$RT_TABLE"
  ensure_tun_route "$tun"
}

ensure_tun_route() {
  local tun=$1
  ip link show dev "$tun" >/dev/null 2>&1 || return 0
  ip route replace default dev "$tun" metric 100 table "$RT_TABLE"
}

# ap-public: the AP has no Endpoint for the exit (the exit dials in). After the interface is
# recreated (restart, mode switch) it can't send until the exit re-handshakes, which can take
# up to ~3 min. Remember the exit's last address and restore it so the AP re-handshakes at once.
AP_PUBLIC_EP_FILE=$STATE_DIR/ap-public.endpoint
ap_public_save_endpoint() {
  local tun=$1 ep age
  age=$(wg_handshake_age "$tun"); (( age >= 0 && age <= HANDSHAKE_STALE )) || return 0
  ep=$(wg show "$tun" endpoints 2>/dev/null | awk '$2!="(none)"{print $2; exit}')
  [[ -n $ep && $ep != "$(cat "$AP_PUBLIC_EP_FILE" 2>/dev/null)" ]] && echo "$ep" >"$AP_PUBLIC_EP_FILE"
  return 0
}
ap_public_restore_endpoint() {
  local tun=$1 ep pk
  [[ -r $AP_PUBLIC_EP_FILE ]] || return 0
  ep=$(<"$AP_PUBLIC_EP_FILE"); pk=$(wg show "$tun" peers 2>/dev/null | head -1)
  [[ -n $ep && -n $pk ]] || return 0
  wg set "$tun" peer "$pk" endpoint "$ep" 2>/dev/null && debug "$tun: restored exit endpoint $ep"
  return 0
}

# wg_up for <mode>'s tunnel, plus the ap-public endpoint restore.
tun_up() {
  local mode=$1 tun
  tun=$(tun_for "$mode")
  wg_up "$tun" "$(tun_addr_for "$mode")" || return 1
  # only for a freshly created interface: on a live one the current (roamed) endpoint wins
  [[ $mode == ap-public && $WG_UP_CREATED == 1 ]] && ap_public_restore_endpoint "$tun"
  return 0
}

# Bring the tunnel for <mode> up, take any other tunnel down, re-point routing/NAT.
switch_tunnel() {
  local mode=$1 ap=$2 tun m
  tun=$(tun_for "$mode")
  for m in vps exit-public ap-public; do
    mode_enabled "$m" || continue
    [[ $m == "$mode" ]] || wg_down "$(tun_for "$m")"
  done
  apply_nft "$ap" "$tun" || return 1      # kill switch points at the new tunnel first
  apply_rules "$ap" "$tun"
  tun_up "$mode" || log "tunnel $tun not up yet (watchdog retries)"
  ensure_tun_route "$tun"
  echo "$mode $(uplink_addr)" >"$RUN_DIR/applied"     # what nft/routing are built for
}

uplink_addr() { ip -4 -o addr show dev "$(uplink_dev)" 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}'; }

# ---------------------------------------------------------------- hotspot daemons
write_hostapd_conf() {
  local ap=$1 hw=g
  [[ $AP_BAND == 5 ]] && hw=a
  {
    echo "interface=$ap"
    echo "driver=nl80211"
    echo "ctrl_interface=/run/hostapd"
    echo "ssid=$AP_SSID"
    echo "utf8_ssid=1"
    if [[ $AP_COUNTRY != 00 ]]; then
      echo "country_code=$AP_COUNTRY"
      echo "ieee80211d=1"
    fi
    echo "hw_mode=$hw"
    echo "channel=$AP_CHANNEL"
    echo "ieee80211n=1"
    [[ $AP_BAND == 5 ]] && echo "ieee80211ac=1"
    if [[ $AP_WIDTH != 20 ]]; then
      echo "ht_capab=$(ht40_dir "$AP_BAND" "$AP_CHANNEL")"
    fi
    if [[ $AP_BAND == 5 ]]; then
      case $AP_WIDTH in
        20) echo "vht_oper_chwidth=0" ;;
        40) echo "vht_oper_chwidth=0"; echo "vht_oper_centr_freq_seg0_idx=$(vht_center "$AP_CHANNEL" 40)" ;;
        80) echo "vht_oper_chwidth=1"; echo "vht_oper_centr_freq_seg0_idx=$(vht_center "$AP_CHANNEL" 80)" ;;
      esac
    fi
    echo "wmm_enabled=1"
    echo "ignore_broadcast_ssid=$(is_true "$AP_HIDDEN" && echo 1 || echo 0)"
    echo "ap_isolate=$(is_true "$AP_CLIENT_ISOLATION" && echo 1 || echo 0)"
    echo "max_num_sta=$AP_MAX_CLIENTS"
    echo "auth_algs=1"
    echo "wpa=2"
    echo "wpa_key_mgmt=WPA-PSK"
    echo "rsn_pairwise=CCMP"
    echo "wpa_passphrase=$AP_PASSPHRASE"
    [[ -n $AP_HOSTAPD_EXTRA ]] && printf '%s\n' "$AP_HOSTAPD_EXTRA"
  } >"$HOSTAPD_CONF"
  chmod 600 "$HOSTAPD_CONF"
}

write_dnsmasq_conf() {
  local ap=$1 start=${DHCP_RANGE%,*} end=${DHCP_RANGE#*,}
  {
    echo "port=0"                     # DHCP only, no DNS server
    echo "interface=$ap"
    echo "bind-interfaces"
    echo "except-interface=lo"
    echo "dhcp-authoritative"
    echo "dhcp-range=$start,$end,$(cidr_netmask "$AP_SUBNET"),$DHCP_LEASE"
    echo "dhcp-option=option:router,$AP_ADDRESS"
    echo "dhcp-option=option:dns-server,${CLIENT_DNS// /,}"
    echo "dhcp-leasefile=$LEASES"
    echo "log-facility=-"
    [[ $LOG_LEVEL == debug ]] && echo "log-dhcp"
  } >"$DNSMASQ_CONF"
}

pid_alive() { [[ -r $1 ]] && kill -0 "$(<"$1")" 2>/dev/null; }

# The regulatory domain is kernel-wide and survives container restarts, so set it
# explicitly every time (00 also undoes a country left behind by an earlier run).
set_regdomain() {
  local now
  # Reload the kernel's regulatory database first: if regulatory.db was missing at boot and has
  # since been installed (wireless-regdb), the kernel otherwise keeps the cached failure.
  iw reg reload 2>/dev/null || true
  iw reg set "$AP_COUNTRY" 2>/dev/null || log "could not set regulatory domain $AP_COUNTRY"
  sleep 1
  now=$(iw reg get 2>/dev/null | awk '/^country/{sub(":","",$2); print $2; exit}')
  if [[ $now != "$AP_COUNTRY" ]]; then
    # Usually the AP host lacks the kernel's regulatory database (/lib/firmware/regulatory.db,
    # package wireless-regdb); the kernel then stays on 00, which forbids e.g. 5 GHz AP mode.
    log "regulatory domain is '${now:-?}', not '$AP_COUNTRY': install wireless-regdb (regulatory.db) on the AP host, then restart doormat"
  else
    debug "regulatory domain set to $AP_COUNTRY"
  fi
}

start_hostapd() {
  local args=()
  [[ $LOG_LEVEL == debug ]] && args+=(-d)
  hostapd "${args[@]}" "$HOSTAPD_CONF" 9>&- &
  echo $! >"$HOSTAPD_PID"
  log "hostapd started (ssid '$AP_SSID', ${AP_BAND} GHz ch $AP_CHANNEL ${AP_WIDTH} MHz, country $AP_COUNTRY)"
}

start_dnsmasq() {
  dnsmasq -k -C "$DNSMASQ_CONF" 9>&- &
  echo $! >"$DNSMASQ_PID"
  log "dnsmasq (DHCP) started"
}

prepare_ap_if() {
  local ap=$1
  ip link set dev "$ap" down 2>/dev/null || true
  ip addr flush dev "$ap"
  ip addr add "$AP_ADDRESS/$(cidr_prefix "$AP_SUBNET")" dev "$ap"
}

# Leave the card clean for the host: AP daemons stopped, type managed, down.
release_ap_if() {
  local ap=$1
  [[ -n $ap ]] || return 0
  ip link set dev "$ap" down 2>/dev/null || true
  ip addr flush dev "$ap" 2>/dev/null || true
  iw dev "$ap" set type managed 2>/dev/null || true
}

# ---------------------------------------------------------------- status
ap_status() {
  local mode tun ap age hs st exit_ip drops
  mode=$(current_mode); tun=$(tun_for "$mode"); ap=$(find_ap_if || true)
  echo "role      : ap"
  echo "mode      : $mode  (enabled: $MODES_ENABLED)"
  if ip link show dev "$tun" >/dev/null 2>&1; then
    age=$(wg_handshake_age "$tun")
    hs=$(fmt_age "$age")
    echo "tunnel    : $tun up, last handshake $hs, endpoint $(wg show "$tun" endpoints | awk '{print $2}')"
    echo "transfer  : $(wg show "$tun" transfer | awk '{printf "rx %.1f MiB, tx %.1f MiB", $2/1048576, $3/1048576}')"
    if [[ -n $IP_CHECK_URL ]]; then
      exit_ip=$(curl -4 -s -m 8 --interface "$tun" "$IP_CHECK_URL" 2>/dev/null || true)
      echo "exit IP   : ${exit_ip:-unreachable (no handshake yet?)}"
    fi
  else
    echo "tunnel    : $tun DOWN"
  fi
  if [[ -n $ap ]]; then
    st=$(hostapd_cli -p /run/hostapd -i "$ap" status 2>/dev/null | awk -F= '$1=="state"{print $2}')
    echo "hotspot   : $ap '$AP_SSID' ${st:-hostapd not running}, $(iw dev "$ap" station dump 2>/dev/null | grep -c '^Station') client(s)"
  else
    echo "hotspot   : card ($AP_MATCH) not in container"
  fi
  echo "kill switch: $(is_false "$KILL_SWITCH" && echo OFF || echo on), DNS -> ${CLIENT_DNS%% *}$(is_false "$FORCE_DNS" || echo ' (forced)')"
  drops=$(nft list chain inet "$NFT_TABLE" forward 2>/dev/null | awk '/killswitch/{for(i=1;i<=NF;i++) if($i=="packets"){print $(i+1); exit}}')
  echo "blocked   : ${drops:-0} packets dropped by kill switch"
}

ap_clients() {
  local ap mac ip host
  ap=$(find_ap_if) || { echo "hotspot card not in container"; return 1; }
  printf '%-18s %-15s %-20s %s\n' MAC IP HOSTNAME SIGNAL
  while read -r mac; do
    ip=-; host=-
    if [[ -r $LEASES ]]; then
      read -r _ _ ip host _ < <(awk -v m="$mac" 'tolower($2)==tolower(m)' "$LEASES")
    fi
    printf '%-18s %-15s %-20s %s\n' "$mac" "${ip:--}" "${host:--}" \
      "$(iw dev "$ap" station get "$mac" 2>/dev/null | awk '/signal:/{print $2" dBm"; exit}')"
  done < <(iw dev "$ap" station dump 2>/dev/null | awk '/^Station/{print $2}')
}

ap_health() {
  local tun age
  pid_alive "$HOSTAPD_PID" || { echo "hostapd not running"; return 1; }
  tun=$(tun_for "$(current_mode)")
  age=$(wg_handshake_age "$tun")
  (( age >= 0 && age <= HANDSHAKE_STALE )) || { echo "tunnel $tun handshake $(fmt_age "$age")"; return 1; }
  echo ok
}

ap_use() {
  local mode=$1 ap
  mode_enabled "$mode" || die "mode '$mode' is not enabled (MODES_ENABLED='$MODES_ENABLED')"
  [[ -r $(wg_conf "$(tun_for "$mode")") ]] || die "no WireGuard config for $mode"
  ap=$(find_ap_if) || die "hotspot card not in container yet"
  switch_tunnel "$mode" "$ap" || die "switch to $mode failed; saved mode unchanged (the watchdog brings the previous tunnel back)"
  # persist only after the switch succeeded; if it can't be saved the watchdog would revert
  echo "$mode" >"$MODE_FILE" || die "switched to $mode but could not save $MODE_FILE (read-only/full?); the watchdog will revert to the saved mode"
  log "switched to $mode"
}

# ---------------------------------------------------------------- main
ap_cycle() {
  local ap=$1 mode tun applied
  mode=$(current_mode); tun=$(tun_for "$mode")
  # Reconcile: if the effective mode (state/mode or MODE) or the uplink address differs from what
  # the firewall/routing were built for, rebuild them properly instead of only re-adding a route.
  applied=$(cat "$RUN_DIR/applied" 2>/dev/null || true)
  if [[ $applied != "$mode $(uplink_addr)" ]]; then
    log "reconciling: firewall/routing built for '${applied:-nothing}', want '$mode $(uplink_addr)'"
    switch_tunnel "$mode" "$ap" || log "reconcile failed; retrying next cycle"
  fi
  tun_up "$mode" || true     # idempotent: creates, or repairs a half-configured interface
  ensure_tun_route "$tun"
  wg_maintain_endpoint "$tun"
  [[ $mode == ap-public ]] && ap_public_save_endpoint "$tun"
  pid_alive "$HOSTAPD_PID" || { log "hostapd not running, restarting"; start_hostapd; }
  pid_alive "$DNSMASQ_PID" || { log "dnsmasq not running, restarting"; start_dnsmasq; }
}

ap_main() {
  [[ ${#AP_PASSPHRASE} -ge 8 ]] || die "AP_PASSPHRASE must be at least 8 characters"
  rm -f "$RUN_DIR"/*.pid "$RUN_DIR"/*.setconf   # /run/doormat survives container restarts
  local ap saved
  saved=$(cat "$MODE_FILE" 2>/dev/null || true)
  if [[ -n $saved ]] && ! mode_enabled "$saved"; then
    log "saved mode '$saved' (state/mode) is not enabled; using MODE=$MODE"
  fi
  ap=$(wait_for_ap_if)
  AP_IF=$ap
  log "hotspot card: $ap ($AP_MATCH)"

  ap_shutdown() {
    log "stopping"
    pid_alive "$HOSTAPD_PID" && kill "$(<"$HOSTAPD_PID")" 2>/dev/null
    pid_alive "$DNSMASQ_PID" && kill "$(<"$DNSMASQ_PID")" 2>/dev/null
    sleep 1
    release_ap_if "$AP_IF"
    local m; for m in vps exit-public ap-public; do mode_enabled "$m" && wg_down "$(tun_for "$m")"; done
    log "card $AP_IF released (managed, down)"
    exit 0
  }
  trap ap_shutdown TERM INT

  # Order: kill switch + routing -> tunnel -> DHCP -> hostapd.
  with_lock switch_tunnel "$(current_mode)" "$ap" || die "could not set up firewall/routing"
  prepare_ap_if "$ap"
  set_regdomain
  write_dnsmasq_conf "$ap"
  write_hostapd_conf "$ap"
  start_dnsmasq
  start_hostapd

  while :; do
    nap "$WATCHDOG_INTERVAL"
    # Card gone or renamed (USB reset/re-plug): exit non-zero so Docker restarts both
    # containers and the helper moves the card in again from a clean state.
    if [[ $(find_ap_if || true) != "$ap" ]]; then
      log "hotspot card $ap vanished; exiting so Docker restarts doormat cleanly"
      pid_alive "$HOSTAPD_PID" && kill "$(<"$HOSTAPD_PID")" 2>/dev/null
      pid_alive "$DNSMASQ_PID" && kill "$(<"$DNSMASQ_PID")" 2>/dev/null
      exit 1
    fi
    with_lock ap_cycle "$ap"
  done
}
