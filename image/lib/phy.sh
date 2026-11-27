# shellcheck shell=bash
# doormat-phy (ROLE=phy): runs on the host network, shares doormat's PID namespace.
# Moves the hotspot card into doormat's network namespace (PID 1 = doormat's init).
# doormat-reset (ROLE=reset): one-shot, host network; resets a card left in AP mode.

# Print "<ifname> <phy>" of the hotspot card if it is in this (host) netns.
host_find_card() {
  local p n key=${AP_MATCH%%=*} val=${AP_MATCH#*=} hit
  for p in /sys/class/net/*/phy80211; do
    [[ -e $p ]] || continue
    n=$(basename "$(dirname "$p")"); hit=
    case $key in
      driver) [[ $(basename "$(readlink -f "/sys/class/net/$n/device/driver")") == "$val" ]] && hit=1 ;;
      mac)    [[ " $(cat "/sys/class/net/$n/phy80211/macaddress" 2>/dev/null) $(<"/sys/class/net/$n/address") " == *" ${val,,} "* ]] && hit=1 ;;
      name)   [[ $n == "$val" ]] && hit=1 ;;
      *) die "AP_MATCH must be driver=…, mac=… or name=… (got '$AP_MATCH')" ;;
    esac
    [[ -n $hit ]] && { echo "$n $(basename "$(readlink -f "$p")")"; return 0; }
  done
  return 1
}

if_type() { iw dev "$1" info 2>/dev/null | awk '$1=="type"{print $2; exit}'; }

# Reset to a clean client-mode card (down, managed) if it was left in AP mode.
reset_card() {
  local ifc=$1 t
  t=$(if_type "$ifc")
  if [[ $t != managed ]]; then
    ip link set dev "$ifc" down 2>/dev/null || true
    iw dev "$ifc" set type managed && log "reset $ifc: type ${t:-?} -> managed"
  fi
}

phy_main() {
  local ifc phy
  trap 'exit 0' TERM INT
  log "waiting for hotspot card ($AP_MATCH) on the host"
  # Move exactly one card, once. If doormat restarts, this helper dies with its PID
  # namespace and Docker restarts it, so the card is moved again then. Never keep
  # sweeping: a later card that also matches (second dongle, re-plugged uplink that
  # got the same name) must stay on the host.
  while :; do
    if read -r ifc phy < <(host_find_card); then
      reset_card "$ifc"
      if iw phy "$phy" set netns 1; then
        log "moved $phy ($ifc) into doormat's network namespace"
        break
      fi
      log "failed to move $phy ($ifc); retrying"
    fi
    nap 2
  done
  while :; do nap 3600; done
}

reset_main() {
  local ifc phy
  if read -r ifc phy < <(host_find_card); then
    reset_card "$ifc"
    log "$ifc ($phy) is on the host, type $(if_type "$ifc")"
  else
    log "hotspot card ($AP_MATCH) is not on the host (doormat running?) — nothing to reset"
  fi
}
