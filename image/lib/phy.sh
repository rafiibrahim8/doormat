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

# Does doormat's network namespace already hold a wireless card? /proc/1/net is the namespace of
# PID 1 in our shared PID namespace, i.e. doormat's. /proc/<pid>/net/wireless lists exactly the
# wireless interfaces there (CONFIG_CFG80211_WEXT, standard on distro kernels). Only if a kernel
# lacks it, fall back to "any interface that isn't loopback, Docker's eth*, a tunnel of ours, or
# one of the fallback tunnel devices the kernel creates in every new namespace".
doormat_holds_card() {
  local n
  if [[ -r /proc/1/net/wireless ]]; then
    awk 'NR>2 && NF{found=1} END{exit !found}' /proc/1/net/wireless
    return
  fi
  for n in $(awk -F: 'NR>2{gsub(/[[:space:]]/,"",$1); print $1}' /proc/1/net/dev 2>/dev/null); do
    case " lo $VPS_WG_IF $EXIT_PUBLIC_WG_IF $AP_PUBLIC_WG_IF sit0 tunl0 gre0 gretap0 erspan0 ip_vti0 ip6_vti0 ip6tnl0 ip6gre0 " in
      *" $n "*) continue ;;
    esac
    [[ $n == eth* ]] && continue
    return 0
  done
  return 1
}

phy_main() {
  local ifc phy
  trap 'exit 0' TERM INT
  # Move exactly one card. If doormat already holds one (e.g. only this helper was restarted),
  # move nothing: a second matching card (identical dongle, re-plugged uplink with the same name)
  # must stay on the host. When doormat restarts, this helper dies with its PID namespace and is
  # restarted by Docker, so the card is moved into the new instance.
  if doormat_holds_card; then
    log "doormat already holds a wireless card; not moving another"
  else
    log "waiting for hotspot card ($AP_MATCH) on the host"
    while :; do
      doormat_holds_card && break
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
  fi
  # Nothing left to do with root or NET_ADMIN on the host network: idle as nobody with no
  # capabilities, so a compromised process in doormat can't borrow them (ptrace etc.).
  log "dropping privileges (nobody, no capabilities) until doormat restarts"
  exec su-exec nobody:nobody sh -c 'trap "exit 0" TERM INT; while :; do sleep 3600 & wait $!; done'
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
