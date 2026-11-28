# shellcheck shell=bash
# Shared helpers: logging, config, IPv4 math, WireGuard interface management.
# Used inside the containers and (IPv4 math only) by gen.sh.

DOORMAT_LIB=${DOORMAT_LIB:-/usr/local/lib/doormat}
DOORMAT_CONF=${DOORMAT_CONF:-/etc/doormat/doormat.conf}
WG_DIR=${WG_DIR:-/etc/doormat/wireguard}
STATE_DIR=${STATE_DIR:-/var/lib/doormat}
RUN_DIR=${RUN_DIR:-/run/doormat}
LOCK_FILE=$RUN_DIR/lock

# ---------------------------------------------------------------- logging
log()   { printf '%s [%s] %s\n' "$(date '+%F %T')" "${ROLE:-?}" "$*" >&2; }
debug() { [[ ${LOG_LEVEL:-info} == debug ]] && log "debug: $*"; return 0; }
die()   { log "fatal: $*"; exit 1; }
is_true() { [[ ${1,,} == true || ${1,,} == yes || $1 == 1 ]]; }
is_false() { [[ ${1,,} == false || ${1,,} == no || $1 == 0 ]]; }   # safety switches: off only when explicit

load_config() {
  [[ -r $DOORMAT_CONF ]] || die "config not found: $DOORMAT_CONF"
  # shellcheck disable=SC1090
  . "$DOORMAT_CONF"
  # shellcheck source=defaults.sh
  . "$DOORMAT_LIB/defaults.sh"
  mkdir -p "$RUN_DIR" "$STATE_DIR"
}

mode_enabled() { [[ " $MODES_ENABLED " == *" $1 "* ]]; }

# Serialise watchdog cycles and CLI actions (fd 9).
with_lock() { ( flock 9 || die "could not get lock"; "$@" ) 9>"$LOCK_FILE"; }

# ---------------------------------------------------------------- IPv4 math
ip2int() { local IFS=.; read -r a b c d <<<"$1"; echo $(( (a<<24) + (b<<16) + (c<<8) + d )); }
int2ip() { local n=$1; echo "$(( (n>>24)&255 )).$(( (n>>16)&255 )).$(( (n>>8)&255 )).$(( n&255 ))"; }
cidr_prefix() { echo "${1#*/}"; }
cidr_mask_int() { local p; p=$(cidr_prefix "$1"); (( p == 0 )) && echo 0 || echo $(( (0xFFFFFFFF << (32-p)) & 0xFFFFFFFF )); }
cidr_netmask() { int2ip "$(cidr_mask_int "$1")"; }
cidr_network_int() { echo $(( $(ip2int "${1%/*}") & $(cidr_mask_int "$1") )); }
# host address: subnet + id, e.g. host_ip 10.66.2.0/24 3 -> 10.66.2.3
host_ip() { int2ip $(( $(cidr_network_int "$1") + $2 )); }
# host address with prefix, e.g. 10.66.2.3/24
host_cidr() { echo "$(host_ip "$1" "$2")/$(cidr_prefix "$1")"; }
ip_in_cidr() { (( ( $(ip2int "$1") & $(cidr_mask_int "$2") ) == $(cidr_network_int "$2") )); }
cidr_overlap() {
  local m1 m2 m
  m1=$(cidr_mask_int "$1"); m2=$(cidr_mask_int "$2"); m=$(( m1 & m2 ))
  (( ( $(ip2int "${1%/*}") & m ) == ( $(ip2int "${2%/*}") & m ) ))
}
# Octets/prefixes without leading zeros: bash arithmetic would read "010" as octal 8.
valid_ip() {
  local oct='(0|[1-9][0-9]{0,2})'
  [[ $1 =~ ^$oct\.$oct\.$oct\.$oct$ ]] || return 1
  local o; for o in "${BASH_REMATCH[@]:1}"; do (( o <= 255 )) || return 1; done
}
valid_cidr() { [[ $1 == */* ]] && valid_ip "${1%/*}" && [[ ${1#*/} =~ ^(0|[1-9][0-9]?)$ ]] && (( ${1#*/} <= 32 )); }

# ---------------------------------------------------------------- Wi-Fi channel width
# 5 GHz 40 MHz pairs start at these channels; 80 MHz blocks at the second list.
HT40_LOWER_5G=(36 44 52 60 100 108 116 124 132 140 149 157)
VHT80_START_5G=(36 52 100 116 132 149)
# Prints [HT40+] or [HT40-] for <band> <channel>, empty if no 40 MHz pairing exists.
ht40_dir() {
  local band=$1 ch=$2 l
  if [[ $band == 2.4 ]]; then
    (( ch >= 1 && ch <= 13 )) || return 0
    (( ch <= 7 )) && echo "[HT40+]" || echo "[HT40-]"; return 0
  fi
  for l in "${HT40_LOWER_5G[@]}"; do
    (( ch == l )) && { echo "[HT40+]"; return 0; }
    (( ch == l + 4 )) && { echo "[HT40-]"; return 0; }
  done
}
# Centre channel index for 5 GHz <channel> at <width> 40|80; empty if invalid.
vht_center() {
  local ch=$1 w=$2 s dir
  if (( w == 40 )); then
    dir=$(ht40_dir 5 "$ch"); [[ -z $dir ]] && return 0
    [[ $dir == "[HT40+]" ]] && echo $(( ch + 2 )) || echo $(( ch - 2 )); return 0
  fi
  for s in "${VHT80_START_5G[@]}"; do
    (( ch >= s && ch <= s + 12 && (ch - s) % 4 == 0 )) && { echo $(( s + 6 )); return 0; }
  done
}

# ---------------------------------------------------------------- WireGuard
# Config files under $WG_DIR/<ifname>.conf are plain wg(8) format.
# The Endpoint line is applied separately so a DNS failure never blocks the
# interface from existing (fail-closed routing stays intact).

wg_conf() { echo "$WG_DIR/$1.conf"; }

# Public key of the (single) peer that has an Endpoint, if any.
wg_endpoint_peer() {
  awk '/^\[Peer\]/{pk=""} /^[[:space:]]*PublicKey[[:space:]]*=/{sub(/^[^=]*=[[:space:]]*/,""); pk=$0}
       /^[[:space:]]*Endpoint[[:space:]]*=/{print pk; exit}' "$1"
}
wg_endpoint_value() {
  awk '/^[[:space:]]*Endpoint[[:space:]]*=/{sub(/^[^=]*=[[:space:]]*/,""); print; exit}' "$1"
}

wg_create_link() {
  local ifc=$1
  case $WG_IMPL in
    kernel)    ip link add "$ifc" type wireguard ;;
    userspace) wireguard-go "$ifc" 9>&- ;;
    *) die "WG_IMPL must be kernel or userspace (got '$WG_IMPL')" ;;
  esac
}

# wg_up <ifname> <address/prefix>
wg_up() {
  local ifc=$1 addr=$2 conf tmp
  conf=$(wg_conf "$ifc")
  [[ -r $conf ]] || { log "missing WireGuard config $conf"; return 1; }
  WG_UP_CREATED=0
  if ip link show dev "$ifc" >/dev/null 2>&1; then
    if [[ $(wg show "$ifc" private-key 2>/dev/null) =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]]; then
      # configured: make sure address and link state are right too (idempotent repair)
      ip addr replace "$addr" dev "$ifc" 2>/dev/null || true
      ip link set dev "$ifc" mtu "$WG_MTU" up 2>/dev/null || true
      return 0
    fi
    log "$ifc exists but is not configured; recreating"
    ip link del "$ifc" 2>/dev/null || true
  fi
  wg_create_link "$ifc" || { log "could not create $ifc"; return 1; }
  tmp=$RUN_DIR/$ifc.setconf
  ( umask 077; grep -viE '^[[:space:]]*Endpoint[[:space:]]*=' "$conf" >"$tmp" )   # holds the private key
  if ! wg setconf "$ifc" "$tmp"; then rm -f "$tmp"; ip link del "$ifc" 2>/dev/null; return 1; fi
  rm -f "$tmp"
  ip addr replace "$addr" dev "$ifc"
  ip link set dev "$ifc" mtu "$WG_MTU" up
  WG_UP_CREATED=1
  log "tunnel $ifc up ($addr)"
  wg_set_endpoint "$ifc" || true
}

wg_down() {
  local ifc=$1
  ip link show dev "$ifc" >/dev/null 2>&1 || return 0
  ip link del "$ifc" && log "tunnel $ifc down"
}

# (Re-)resolve and apply the endpoint. Returns non-zero if it cannot be set.
wg_set_endpoint() {
  local ifc=$1 conf pk ep
  conf=$(wg_conf "$ifc")
  pk=$(wg_endpoint_peer "$conf"); ep=$(wg_endpoint_value "$conf")
  [[ -n $pk && -n $ep ]] || return 0
  local out
  # wg retries DNS failures for ~70 s by default; fail fast and let the watchdog retry.
  if out=$(WG_ENDPOINT_RESOLUTION_RETRIES=0 timeout 15 wg set "$ifc" peer "$pk" endpoint "$ep" 2>&1); then
    debug "$ifc endpoint set to $ep"
  else
    log "$ifc: cannot resolve/set endpoint $ep (will retry): ${out:-timeout}"
    return 1
  fi
}

# Seconds since the newest handshake on <ifname>; prints -1 if never.
wg_handshake_age() {
  local ifc=$1 newest=0 ts
  while read -r _ ts; do (( ts > newest )) && newest=$ts; done < <(wg show "$ifc" latest-handshakes 2>/dev/null)
  if (( newest == 0 )); then echo -1; else echo $(( $(date +%s) - newest )); fi
}

# Re-resolve the endpoint when the handshake is stale (dynamic DNS, roaming).
wg_maintain_endpoint() {
  local ifc=$1 age
  [[ -n $(wg_endpoint_value "$(wg_conf "$ifc")") ]] || return 0
  age=$(wg_handshake_age "$ifc")
  if (( age < 0 || age > HANDSHAKE_STALE )); then
    debug "$ifc handshake age $age s, re-applying endpoint"
    wg_set_endpoint "$ifc" || true
  fi
}

fmt_age() { local s=$1; (( s < 0 )) && { echo never; return; }; printf '%dm%02ds ago' $((s/60)) $((s%60)); }

# Sleep that returns promptly on signals (traps run).
nap() { sleep "$1" & wait $! 2>/dev/null || true; }
