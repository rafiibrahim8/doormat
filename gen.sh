#!/usr/bin/env bash
# gen.sh [-c CONFIG] [DIR]
#
# Reads DIR/doormat.conf (or CONFIG), validates it, creates WireGuard keys once
# in DIR/keys/, and writes one bundle per host: DIR/ap, DIR/vps, DIR/exit.
# No SSH, no deploy: copy each bundle to its host and run `docker compose up -d`.
set -euo pipefail
shopt -s inherit_errexit   # errors inside $(...) must stop the script too

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB=$SRC/image/lib

usage() { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

CONF=""
while getopts ":c:h" o; do
  case $o in
    c) CONF=$OPTARG ;;
    h) usage 0 ;;
    *) usage 2 ;;
  esac
done
shift $((OPTIND-1))
(( $# <= 1 )) || usage 2
mkdir -p "${1:-.}"
DIR=$(cd "${1:-.}" && pwd)
CONF=${CONF:-$DIR/doormat.conf}

mkdir -p "$DIR"
if [[ ! -f $CONF ]]; then
  install -m 600 "$SRC/doormat.conf.example" "$CONF"
  echo "Created $CONF from the example. Edit it (at least AP_MATCH, AP_PASSPHRASE and VPS_ENDPOINT), then re-run."
  exit 0
fi
command -v wg >/dev/null || { echo "gen.sh needs 'wg' (wireguard-tools) on this machine" >&2; exit 1; }

ROLE=gen
# shellcheck disable=SC1090
. "$CONF"
# shellcheck source=image/lib/defaults.sh
. "$LIB/defaults.sh"
# shellcheck source=image/lib/common.sh
. "$LIB/common.sh"

# Normalise whitespace-separated lists (stray/double spaces would break dnsmasq/nft).
norm_list() { local -a a; read -ra a <<<"$1"; echo "${a[*]}"; }
CLIENT_DNS=$(norm_list "$CLIENT_DNS"); MODES_ENABLED=$(norm_list "$MODES_ENABLED")
[[ -n $MODE ]] || MODE=${MODES_ENABLED%% *}      # default: the first enabled mode
AVOID_SUBNETS=$(norm_list "$AVOID_SUBNETS")

# ------------------------------------------------------------------ validation
ERRORS=()
err() { ERRORS+=("$*"); }
WARNINGS=()
warn() { WARNINGS+=("$*"); }

is_int() { [[ $1 =~ ^(0|[1-9][0-9]*)$ ]]; }   # no leading zeros (bash would read them as octal)
check_bool() { local v; for v in "$@"; do [[ ${!v} == true || ${!v} == false ]] || err "$v must be true or false (got '${!v}')"; done; }
check_int() { local v=$1 lo=$2 hi=$3; is_int "${!v}" && (( ${!v} >= lo && ${!v} <= hi )) || err "$v must be an integer $lo..$hi (got '${!v}')"; }
check_cidr() {   # valid and network-aligned (no host bits), e.g. 10.77.0.0/24 not 10.77.0.1/24
  local v
  for v in "$@"; do
    if ! valid_cidr "${!v}"; then err "$v is not a valid IPv4 CIDR (got '${!v}')"
    elif (( $(ip2int "${!v%/*}") != $(cidr_network_int "${!v}") )); then
      err "$v has host bits set ('${!v}'); use the network address $(int2ip "$(cidr_network_int "${!v}")")/$(cidr_prefix "${!v}")"
    fi
  done; }
check_ifname() {
  local v=$1
  [[ ${!v} =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || err "$v must be 1-15 chars of [A-Za-z0-9_.-] (got '${!v}')"
  # Must not collide with interfaces that already exist in the containers or on hosts.
  [[ ${!v} =~ ^(lo|eth[0-9]*|wlan[0-9]*|wlp.*|enp.*|docker[0-9]*|br-.*|veth.*|tailscale[0-9]*|wg[0-9]*)$ ]] \
    && err "$v '${!v}' collides with a common system interface name; use something like dm-vps"
  [[ $AP_MATCH == "name=${!v}" ]] && err "$v must not be the hotspot card's name"
  return 0
}
check_endpoint() {   # IPv4 address or hostname, without a port (tunnels are IPv4-only)
  local v=$1 e=${!1}
  [[ -z $e ]] && return 0
  if [[ $e == *:*:* ]]; then err "$v: IPv6 endpoints are not supported (the containers are IPv4-only); use an IPv4 address or a hostname with an A record"; return 0; fi
  [[ $e == *:* ]] && err "$v must not include a port ('$e'); set the *_PORT / *_ENDPOINT_PORT keys instead"
  [[ $e =~ ^[A-Za-z0-9.-]+$ ]] || err "$v '$e' is not a valid IP address or hostname"
  if valid_ip "$e"; then
    local doc
    for doc in 192.0.2.0/24 198.51.100.0/24 203.0.113.0/24; do
      ip_in_cidr "$e" "$doc" && err "$v $e is a documentation/example address ($doc); set your real endpoint"
    done
  fi
  return 0
}
subnet_size() { echo $(( 1 << (32 - $(cidr_prefix "$1")) )); }
check_id() {  # check_id SUBNET_VAR ID_VAR
  local s=$1 i=$2
  valid_cidr "${!s}" || return 0
  is_int "${!i}" && (( ${!i} >= 1 && ${!i} < $(subnet_size "${!s}") - 1 )) || err "$i must be a host number inside $s (got '${!i}')"
}

seen_modes=" "
for m in $MODES_ENABLED; do
  if [[ $m == direct ]]; then err "MODES_ENABLED: mode 'direct' was renamed to 'exit-public' (and DIRECT_* keys to EXIT_PUBLIC_*)"
  elif [[ ! $m =~ ^(vps|exit-public|ap-public)$ ]]; then err "MODES_ENABLED: unknown mode '$m' (vps, exit-public, ap-public)"
  elif [[ $seen_modes == *" $m "* ]]; then err "MODES_ENABLED lists '$m' more than once"; fi
  seen_modes+="$m "
done
for v in $(compgen -v DIRECT_); do err "$v is no longer used: DIRECT_* keys were renamed to EXIT_PUBLIC_* (mode 'direct' -> 'exit-public')"; done
[[ -n ${MODES_ENABLED// /} ]] || err "MODES_ENABLED is empty"
[[ $MODE =~ ^(vps|exit-public|ap-public)$ ]] && mode_enabled "$MODE" || err "MODE must be one mode that is in MODES_ENABLED ('$MODES_ENABLED'); got '$MODE'"

(( ${#AP_PASSPHRASE} >= 8 && ${#AP_PASSPHRASE} <= 63 )) || err "AP_PASSPHRASE must be 8-63 characters"
[[ -z $AP_PASSPHRASE ]] || (LC_ALL=C; [[ $AP_PASSPHRASE =~ ^[[:print:]]+$ ]]) || err "AP_PASSPHRASE must be printable ASCII (WPA2 requirement)"
ssid_bytes=$(LC_ALL=C; echo "${#AP_SSID}")
(( ssid_bytes >= 1 && ssid_bytes <= 32 )) || err "AP_SSID must be 1-32 bytes (got $ssid_bytes)"
[[ $AP_SSID == *[[:cntrl:]]* ]] && err "AP_SSID must not contain control characters / newlines"
if [[ -z $AP_MATCH ]]; then
  err "AP_MATCH is required: the hotspot Wi-Fi card on the AP host, e.g. driver=mt7921u or mac=aa:bb:cc:dd:ee:ff (README, step 2)"
elif [[ ! $AP_MATCH =~ ^(driver|mac|name)=.+$ ]]; then
  err "AP_MATCH must be driver=…, mac=… or name=… (got '$AP_MATCH')"
fi
[[ $AP_COUNTRY =~ ^([A-Z]{2}|00)$ ]] || err "AP_COUNTRY must be 00 (world) or a 2-letter upper-case country code (got '$AP_COUNTRY')"
[[ $AP_BAND == 2.4 || $AP_BAND == 5 ]] || err "AP_BAND must be 2.4 or 5 (got '$AP_BAND')"
[[ $AP_BAND == 5 && $AP_COUNTRY == 00 ]] && err "AP_BAND=5 needs a real AP_COUNTRY (the world domain 00 forbids an access point on 5 GHz)"
check_int AP_CHANNEL 1 196
CH5=" 36 40 44 48 52 56 60 64 100 104 108 112 116 120 124 128 132 136 140 144 149 153 157 161 165 169 173 177 "
if is_int "$AP_CHANNEL"; then
  if [[ $AP_BAND == 2.4 ]]; then
    (( AP_CHANNEL >= 1 && AP_CHANNEL <= 13 )) || err "AP_CHANNEL $AP_CHANNEL is not usable on 2.4 GHz (1-13; 14 is 802.11b-only in Japan)"
    (( AP_CHANNEL >= 12 )) && warn "AP_CHANNEL $AP_CHANNEL is not allowed in some countries (e.g. US/CA) and many phones skip it; prefer 1, 6 or 11"
  elif [[ $AP_BAND == 5 ]]; then
    [[ $CH5 == *" $AP_CHANNEL "* ]] || err "AP_CHANNEL $AP_CHANNEL is not a 5 GHz channel"
    (( AP_CHANNEL >= 52 && AP_CHANNEL <= 144 )) && warn "AP_CHANNEL $AP_CHANNEL is a DFS (radar) channel: hostapd may refuse or wait 60 s+; prefer 36-48 or 149-165"
  fi
fi
case $AP_WIDTH in
  20) ;;
  40) [[ -n $(ht40_dir "$AP_BAND" "$AP_CHANNEL") ]] || err "AP_WIDTH=40: channel $AP_CHANNEL has no 40 MHz pair (5 GHz pairs: 36/40 44/48 … 149/153 157/161; 165 cannot)" ;;
  80) [[ $AP_BAND == 5 ]] || err "AP_WIDTH=80 needs AP_BAND=5"
      [[ $AP_BAND != 5 || -n $(vht_center "$AP_CHANNEL" 80) ]] || err "AP_WIDTH=80: channel $AP_CHANNEL is not in an 80 MHz block (36-48, 52-64, 100-112, 116-128, 132-144, 149-161)" ;;
  *) err "AP_WIDTH must be 20, 40 or 80 (got '$AP_WIDTH')" ;;
esac
check_int AP_MAX_CLIENTS 1 2007
check_bool AP_HIDDEN AP_CLIENT_ISOLATION FORCE_DNS KILL_SWITCH EXIT_BLOCK_LAN
[[ $LOG_LEVEL == info || $LOG_LEVEL == debug ]] || err "LOG_LEVEL must be info or debug"
[[ $WG_IMPL =~ ^(kernel|userspace)$ ]] || err "WG_IMPL must be kernel or userspace (got '$WG_IMPL')"
# Image: pull the published one (variant follows WG_IMPL, tag pinned to VERSION) or build locally.
[[ -n $IMAGE_VERSION ]] || IMAGE_VERSION=$(tr -d '[:space:]' < "$SRC/VERSION")
[[ $IMAGE_VERSION =~ ^[A-Za-z0-9._-]+$ ]] || err "IMAGE_VERSION must be a plain tag like 0.1.0 or latest (got '$IMAGE_VERSION')"
if [[ -n $IMAGE_REPO ]]; then
  [[ $IMAGE_REPO =~ ^[a-z0-9][a-z0-9._/-]*(:[0-9]+/[a-z0-9._/-]+)?$ && $IMAGE_REPO != *:*:* ]] \
    || err "IMAGE_REPO must be a lower-case image name without a tag, e.g. ghcr.io/owner/doormat (got '$IMAGE_REPO')"
  if [[ $WG_IMPL == userspace ]]; then
    [[ $IMAGE_VERSION == latest ]] && IMAGE_TAG=userspace || IMAGE_TAG=$IMAGE_VERSION-userspace
  else
    IMAGE_TAG=$IMAGE_VERSION
  fi
  IMAGE=$IMAGE_REPO:$IMAGE_TAG; BUILD_LOCAL=false
  # The pin is a version string: the published image only matches these scripts if image/ is
  # unchanged since the v$VERSION tag. Warn when that can't be true.
  repo_version=$(tr -d '[:space:]' < "$SRC/VERSION")
  if [[ $IMAGE_VERSION != "$repo_version" ]]; then
    warn "IMAGE_VERSION=$IMAGE_VERSION but this repo is $repo_version: the image's scripts may not understand this config (modes, keys). Prefer the default, or IMAGE_REPO=\"\""
  elif git -C "$SRC" rev-parse --git-dir >/dev/null 2>&1; then
    rel_tag=""
    for t in "v$repo_version" "$repo_version"; do      # the workflow accepts both tag forms
      git -C "$SRC" rev-parse -q --verify "refs/tags/$t" >/dev/null 2>&1 && { rel_tag=$t; break; }
    done
    if [[ -z $rel_tag ]]; then
      warn "no tag v$repo_version here: $IMAGE is probably not published yet (release it, or use IMAGE_REPO=\"\" to build locally)"
    elif ! git -C "$SRC" diff --quiet "$rel_tag" -- image/ 2>/dev/null || [[ -n $(git -C "$SRC" status --porcelain --untracked-files=all -- image/ 2>/dev/null) ]]; then
      warn "image/ differs from tag $rel_tag (or git couldn't tell): $IMAGE may not contain these scripts (bump VERSION and release, or use IMAGE_REPO=\"\")"
    fi
  fi
else
  # Tag = hash of the image source + variant: any script change or WG_IMPL switch is a new
  # tag, so `docker compose up -d` rebuilds instead of reusing a stale local image.
  src_hash=$(cd "$SRC/image" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -c1-12)
  IMAGE=doormat:local-$src_hash-$([[ $WG_IMPL == userspace ]] && echo userspace || echo base); BUILD_LOCAL=true
fi
check_int WG_MTU 1280 1500
check_int WG_KEEPALIVE 1 3600
check_int WATCHDOG_INTERVAL 5 3600
check_int HANDSHAKE_STALE 150 86400   # WireGuard re-handshakes every ~2 min while traffic flows
# With keepalives every WG_KEEPALIVE s, a healthy tunnel re-handshakes within ~120 s + keepalive.
if is_int "$HANDSHAKE_STALE" && is_int "$WG_KEEPALIVE" && (( HANDSHAKE_STALE < WG_KEEPALIVE + 135 )); then
  err "HANDSHAKE_STALE ($HANDSHAKE_STALE) must be at least WG_KEEPALIVE + 135 (= $((WG_KEEPALIVE + 135))), or healthy tunnels look stale"
fi
[[ $DHCP_LEASE =~ ^([1-9][0-9]*[smhdw]?|infinite)$ ]] || err "DHCP_LEASE must look like 12h, 30m, 3600 or infinite (got '$DHCP_LEASE')"
check_int RT_TABLE 1 252
check_int VPS_RT_TABLE 1 252
[[ $COMPOSE_PROJECT =~ ^[a-z0-9][a-z0-9_-]*$ ]] || err "COMPOSE_PROJECT must match [a-z0-9][a-z0-9_-]*"
[[ $CPU_LIMIT =~ ^[0-9]+(\.[0-9]+)?$ ]] || err "CPU_LIMIT must be a number (got '$CPU_LIMIT')"
[[ $MEM_LIMIT =~ ^[0-9]+[bkmgBKMG]?$ ]] || err "MEM_LIMIT must look like 128m (got '$MEM_LIMIT')"

check_cidr AP_SUBNET
valid_ip "$AP_ADDRESS" || err "AP_ADDRESS is not an IPv4 address"
if valid_cidr "$AP_SUBNET" && valid_ip "$AP_ADDRESS"; then
  ip_in_cidr "$AP_ADDRESS" "$AP_SUBNET" || err "AP_ADDRESS $AP_ADDRESS is not inside AP_SUBNET $AP_SUBNET"
  bcast=$(( $(cidr_network_int "$AP_SUBNET") | (~$(cidr_mask_int "$AP_SUBNET") & 0xFFFFFFFF) ))
  a_int=$(ip2int "$AP_ADDRESS")
  (( a_int != $(cidr_network_int "$AP_SUBNET") && a_int != bcast )) || err "AP_ADDRESS must not be the network or broadcast address of AP_SUBNET"
  (( $(cidr_prefix "$AP_SUBNET") <= 30 )) || err "AP_SUBNET must be /30 or larger"
  if [[ $DHCP_RANGE =~ ^([0-9.]+),([0-9.]+)$ ]]; then
    s=${BASH_REMATCH[1]}; e=${BASH_REMATCH[2]}
    if valid_ip "$s" && valid_ip "$e"; then
      ip_in_cidr "$s" "$AP_SUBNET" && ip_in_cidr "$e" "$AP_SUBNET" || err "DHCP_RANGE must be inside AP_SUBNET"
      (( $(ip2int "$s") <= $(ip2int "$e") )) || err "DHCP_RANGE start must be <= end"
      (( $(ip2int "$AP_ADDRESS") < $(ip2int "$s") || $(ip2int "$AP_ADDRESS") > $(ip2int "$e") )) || err "AP_ADDRESS must be outside DHCP_RANGE"
    else err "DHCP_RANGE has an invalid address"; fi
  else err "DHCP_RANGE must be 'start,end' (got '$DHCP_RANGE')"; fi
fi
for d in $CLIENT_DNS; do
  valid_ip "$d" || { err "CLIENT_DNS: '$d' is not an IPv4 address"; continue; }
  if [[ $EXIT_BLOCK_LAN == true ]]; then
    for p in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16; do
      ip_in_cidr "$d" "$p" && err "CLIENT_DNS $d is a private address but EXIT_BLOCK_LAN=true blocks private destinations at the exit"
    done
  fi
done
[[ -n ${CLIENT_DNS// /} ]] || err "CLIENT_DNS is empty"
EXIT_BLOCK_EXTRA=$(norm_list "$EXIT_BLOCK_EXTRA")
for c in $EXIT_BLOCK_EXTRA; do valid_cidr "$c" || valid_ip "$c" || err "EXIT_BLOCK_EXTRA: '$c' is not an IPv4 address or CIDR"; done

NETS=("AP_SUBNET")
if mode_enabled vps; then
  [[ -n $VPS_ENDPOINT ]] || err "VPS_ENDPOINT is required when vps mode is enabled"
  check_endpoint VPS_ENDPOINT
  check_int VPS_PORT 1 65535; check_int VPS_ENDPOINT_PORT 1 65535
  check_cidr VPS_SUBNET; check_ifname VPS_WG_IF
  check_id VPS_SUBNET VPS_HOST_ID; check_id VPS_SUBNET VPS_AP_ID; check_id VPS_SUBNET VPS_EXIT_ID
  [[ $VPS_HOST_ID != "$VPS_AP_ID" && $VPS_HOST_ID != "$VPS_EXIT_ID" && $VPS_AP_ID != "$VPS_EXIT_ID" ]] || err "VPS_*_ID values must be distinct"
  NETS+=("VPS_SUBNET")
fi
if mode_enabled exit-public; then
  [[ -n $EXIT_PUBLIC_ENDPOINT ]] || err "EXIT_PUBLIC_ENDPOINT is required when exit-public mode is enabled"
  check_endpoint EXIT_PUBLIC_ENDPOINT
  check_int EXIT_PUBLIC_PORT 1 65535; check_int EXIT_PUBLIC_ENDPOINT_PORT 1 65535
  check_cidr EXIT_PUBLIC_SUBNET; check_ifname EXIT_PUBLIC_WG_IF
  check_id EXIT_PUBLIC_SUBNET EXIT_PUBLIC_EXIT_ID; check_id EXIT_PUBLIC_SUBNET EXIT_PUBLIC_AP_ID
  [[ $EXIT_PUBLIC_EXIT_ID != "$EXIT_PUBLIC_AP_ID" ]] || err "EXIT_PUBLIC_*_ID values must be distinct"
  NETS+=("EXIT_PUBLIC_SUBNET")
fi
if mode_enabled ap-public; then
  [[ -n $AP_PUBLIC_ENDPOINT ]] || err "AP_PUBLIC_ENDPOINT is required when ap-public mode is enabled (the AP host's public IP or hostname)"
  check_endpoint AP_PUBLIC_ENDPOINT
  check_int AP_PUBLIC_PORT 1 65535; check_int AP_PUBLIC_ENDPOINT_PORT 1 65535
  check_cidr AP_PUBLIC_SUBNET; check_ifname AP_PUBLIC_WG_IF
  check_id AP_PUBLIC_SUBNET AP_PUBLIC_AP_ID; check_id AP_PUBLIC_SUBNET AP_PUBLIC_EXIT_ID
  [[ $AP_PUBLIC_AP_ID != "$AP_PUBLIC_EXIT_ID" ]] || err "AP_PUBLIC_*_ID values must be distinct"
  if is_int "$AP_PUBLIC_PORT" && (( AP_PUBLIC_PORT >= 32768 && AP_PUBLIC_PORT <= 60999 )) && [[ $MODES_ENABLED != ap-public ]]; then
    warn "AP_PUBLIC_PORT $AP_PUBLIC_PORT is in Linux's ephemeral port range; the AP host's other tunnels could pick it by chance. Prefer a port below 32768 (default 31820)."
  fi
  NETS+=("AP_PUBLIC_SUBNET")
fi
# Tunnel interface names of enabled modes must be distinct.
seen_ifs=" "; seen_m=" "
for m in $MODES_ENABLED; do
  [[ $seen_m == *" $m "* ]] && continue; seen_m+="$m "     # duplicates are reported above
  case $m in vps) v=VPS_WG_IF ;; exit-public) v=EXIT_PUBLIC_WG_IF ;; ap-public) v=AP_PUBLIC_WG_IF ;; *) continue ;; esac
  [[ $seen_ifs == *" ${!v} "* ]] && err "$v '${!v}' is used by another enabled mode; tunnel interface names must differ"
  seen_ifs+="${!v} "
done
if [[ -n $DOCKER_SUBNET ]]; then check_cidr DOCKER_SUBNET; NETS+=("DOCKER_SUBNET"); fi

for ((i=0; i<${#NETS[@]}; i++)); do
  a=${NETS[i]}; valid_cidr "${!a}" || continue
  for ((j=i+1; j<${#NETS[@]}; j++)); do
    b=${NETS[j]}; valid_cidr "${!b}" || continue
    cidr_overlap "${!a}" "${!b}" && err "$a (${!a}) overlaps $b (${!b})"
  done
  [[ $a == DOCKER_SUBNET ]] && continue
  for av in $AVOID_SUBNETS; do
    valid_cidr "$av" || { err "AVOID_SUBNETS: '$av' is not a CIDR"; continue; }
    cidr_overlap "${!a}" "$av" && err "$a (${!a}) overlaps AVOID_SUBNETS entry $av"
  done
done

if (( ${#ERRORS[@]} )); then
  echo "doormat.conf has problems:" >&2
  printf '  - %s\n' "${ERRORS[@]}" >&2
  exit 1
fi

# ------------------------------------------------------------------ keys
umask 077
mkdir -p "$DIR/keys"
genkey() {
  local k=$DIR/keys/$1
  [[ -s $k.key ]] || { wg genkey >"$k.key"; echo "  new key: keys/$1.key"; }
  wg pubkey <"$k.key" >"$k.pub"
}
priv() { cat "$DIR/keys/$1.key"; }
pub()  { cat "$DIR/keys/$1.pub"; }
genkey ap; genkey exit
mode_enabled vps && genkey vps

# ------------------------------------------------------------------ helpers
endpoint() { if [[ $1 == *:* ]]; then echo "[$1]:$2"; else echo "$1:$2"; fi; }

image_target() { [[ $WG_IMPL == userspace ]] && echo userspace || echo base; }
# compose lines that make a service use the image: build it locally or pull it.
image_lines() {  # image_lines main|aux
  echo "    image: $IMAGE"
  if [[ $BUILD_LOCAL == true ]]; then
    if [[ $1 == main ]]; then
      printf '    build:\n      context: ./image\n      target: %s\n' "$(image_target)"
    else
      echo "    pull_policy: never"        # built by the doormat service
    fi
  else
    echo "    pull_policy: missing"
  fi
}

COMMON_VARS=(LOG_LEVEL MODES_ENABLED WG_IMPL WG_MTU WG_KEEPALIVE WATCHDOG_INTERVAL HANDSHAKE_STALE)
AP_VARS=(MODE AP_MATCH AP_SSID AP_PASSPHRASE AP_HIDDEN AP_COUNTRY AP_BAND AP_CHANNEL AP_WIDTH
         AP_CLIENT_ISOLATION AP_MAX_CLIENTS AP_HOSTAPD_EXTRA AP_SUBNET AP_ADDRESS DHCP_RANGE DHCP_LEASE
         CLIENT_DNS FORCE_DNS KILL_SWITCH IP_CHECK_URL RT_TABLE
         VPS_WG_IF VPS_SUBNET VPS_AP_ID EXIT_PUBLIC_WG_IF EXIT_PUBLIC_SUBNET EXIT_PUBLIC_AP_ID
         AP_PUBLIC_WG_IF AP_PUBLIC_SUBNET AP_PUBLIC_AP_ID AP_PUBLIC_PORT)
VPS_VARS=(VPS_WG_IF VPS_SUBNET VPS_HOST_ID VPS_RT_TABLE VPS_PORT)
EXIT_VARS=(VPS_WG_IF VPS_SUBNET VPS_EXIT_ID EXIT_PUBLIC_WG_IF EXIT_PUBLIC_SUBNET EXIT_PUBLIC_EXIT_ID EXIT_PUBLIC_PORT
           AP_PUBLIC_WG_IF AP_PUBLIC_SUBNET AP_PUBLIC_EXIT_ID EXIT_BLOCK_LAN EXIT_BLOCK_EXTRA)

write_conf() {  # write_conf <file> <role> <vars...>
  local f=$1 role=$2 v; shift 2
  {
    echo "# Generated by gen.sh — edit the source doormat.conf and re-run gen.sh instead."
    printf 'ROLE=%q\n' "$role"
    for v in "${COMMON_VARS[@]}" "$@"; do printf '%s=%q\n' "$v" "${!v}"; done
  } >"$f"
  chmod 600 "$f"
}

prepare_bundle() {  # prepare_bundle <role> -> prints bundle dir
  local b=$DIR/$1
  mkdir -p "$b/state" "$b/wireguard"
  chmod 700 "$b" "$b/wireguard"
  rm -rf "$b/image" "$b/wireguard/"*.conf "$b/compose.yml" "$b/doormat.conf"
  [[ $BUILD_LOCAL == true ]] && cp -r "$SRC/image" "$b/image"
  echo "$b"
}

compose_header() {
  cat <<EOF
# Generated by gen.sh. Start: docker compose up -d   Stop: docker compose down
name: $COMPOSE_PROJECT
services:
EOF
}

# Hash of this bundle's config. Compose only recreates a container when its service definition
# changes, and a single-file bind mount keeps showing the old file after rsync replaces it, so
# without this label a config change (even KILL_SWITCH) would silently not be applied.
config_hash() {
  local f
  for f in "$b/doormat.conf" "$b"/wireguard/*.conf; do if [[ -f $f ]]; then cat "$f"; fi; done | sha256sum | cut -c1-16
}

compose_main_service() {  # compose_main_service <role>   (uses $b from the caller)
  local role=$1
  cat <<EOF
  doormat:
$(image_lines main)
    labels:
      doormat.config-hash: "$(config_hash)"
    container_name: $COMPOSE_PROJECT
    restart: unless-stopped
    init: true
    environment:
      ROLE: $role
    cap_add: [NET_ADMIN$([[ $role == ap ]] && echo ", NET_RAW")]
EOF
  [[ $WG_IMPL == userspace ]] && printf '    devices:\n      - /dev/net/tun:/dev/net/tun\n'
  cat <<EOF
    sysctls:
      net.ipv4.ip_forward: "1"
      net.ipv4.conf.all.rp_filter: "2"
      net.ipv4.conf.default.rp_filter: "2"
EOF
  if [[ $role == ap ]]; then   # IPv6 is never tunneled: always off in the AP container
    printf '      net.ipv6.conf.all.disable_ipv6: "1"\n      net.ipv6.conf.default.disable_ipv6: "1"\n'
  fi
  cat <<EOF
    volumes:
      - ./doormat.conf:/etc/doormat/doormat.conf:ro
      - ./wireguard:/etc/doormat/wireguard:ro
EOF
  [[ $role == ap ]] && echo "      - ./state:/var/lib/doormat"
  cat <<EOF
    cpus: $CPU_LIMIT
    mem_limit: $MEM_LIMIT
    stop_grace_period: 20s
    healthcheck:
      test: ["CMD", "doormat", "health"]
      interval: 60s
      timeout: 20s
      start_period: 90s
      retries: 3
EOF
}

# ------------------------------------------------------------------ ap bundle (hotspot host)
gen_ap() {
  local b; b=$(prepare_bundle ap)
  write_conf "$b/doormat.conf" ap "${AP_VARS[@]}"
  if mode_enabled vps; then
    cat >"$b/wireguard/$VPS_WG_IF.conf" <<EOF
[Interface]
PrivateKey = $(priv ap)

[Peer]
# VPS hub
PublicKey = $(pub vps)
AllowedIPs = 0.0.0.0/0
Endpoint = $(endpoint "$VPS_ENDPOINT" "$VPS_ENDPOINT_PORT")
PersistentKeepalive = $WG_KEEPALIVE
EOF
  fi
  if mode_enabled exit-public; then
    cat >"$b/wireguard/$EXIT_PUBLIC_WG_IF.conf" <<EOF
[Interface]
PrivateKey = $(priv ap)

[Peer]
# exit node (exit-public: the AP host dials the exit)
PublicKey = $(pub exit)
AllowedIPs = 0.0.0.0/0
Endpoint = $(endpoint "$EXIT_PUBLIC_ENDPOINT" "$EXIT_PUBLIC_ENDPOINT_PORT")
PersistentKeepalive = $WG_KEEPALIVE
EOF
  fi
  if mode_enabled ap-public; then
    cat >"$b/wireguard/$AP_PUBLIC_WG_IF.conf" <<EOF
[Interface]
PrivateKey = $(priv ap)
ListenPort = $AP_PUBLIC_PORT

[Peer]
# exit node (ap-public: the exit dials the AP host; it owns everything else)
PublicKey = $(pub exit)
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = $WG_KEEPALIVE
EOF
  fi
  {
    compose_header
    compose_main_service ap
    if mode_enabled ap-public; then
      printf '    ports:\n      - "%s:%s/udp"\n' "$AP_PUBLIC_PORT" "$AP_PUBLIC_PORT"
    fi
    echo "    networks: [doormat]"
    cat <<EOF

  # Moves the hotspot card into doormat's network namespace. Host network only to
  # see the card; shares doormat's PID namespace so PID 1 = doormat. No Docker socket.
  doormat-phy:
$(image_lines aux)
    labels:
      doormat.config-hash: "$(config_hash)"
    container_name: $COMPOSE_PROJECT-phy
    restart: unless-stopped
    depends_on: [doormat]
    environment:
      ROLE: phy
    network_mode: host
    pid: "service:doormat"
    cap_add: [NET_ADMIN]
    volumes:
      - ./doormat.conf:/etc/doormat/doormat.conf:ro
    cpus: 0.1
    mem_limit: 32m

  # One-shot: docker compose run --rm doormat-reset
  # Resets the card if a crash left it on the host in AP mode.
  doormat-reset:
$(image_lines aux)
    profiles: [tools]
    environment:
      ROLE: reset
    network_mode: host
    cap_add: [NET_ADMIN]
    volumes:
      - ./doormat.conf:/etc/doormat/doormat.conf:ro

networks:
  doormat:
    driver: bridge
EOF
    if [[ -n $DOCKER_SUBNET ]]; then
      printf '    ipam:\n      config:\n        - subnet: %s\n' "$DOCKER_SUBNET"
    fi
  } >"$b/compose.yml"
}

# ------------------------------------------------------------------ vps bundle
gen_vps() {
  local b; b=$(prepare_bundle vps)
  write_conf "$b/doormat.conf" vps "${VPS_VARS[@]}"
  cat >"$b/wireguard/$VPS_WG_IF.conf" <<EOF
[Interface]
PrivateKey = $(priv vps)
ListenPort = $VPS_PORT

[Peer]
# AP host (hotspot)
PublicKey = $(pub ap)
AllowedIPs = $(host_ip "$VPS_SUBNET" "$VPS_AP_ID")/32

[Peer]
# exit node — owns everything else
PublicKey = $(pub exit)
AllowedIPs = 0.0.0.0/0
EOF
  {
    compose_header
    compose_main_service vps
    printf '    ports:\n      - "%s:%s/udp"\n' "$VPS_PORT" "$VPS_PORT"
  } >"$b/compose.yml"
}

# ------------------------------------------------------------------ exit bundle
gen_exit() {
  local b; b=$(prepare_bundle exit)
  write_conf "$b/doormat.conf" exit "${EXIT_VARS[@]}"
  if mode_enabled vps; then
    cat >"$b/wireguard/$VPS_WG_IF.conf" <<EOF
[Interface]
PrivateKey = $(priv exit)

[Peer]
# VPS hub
PublicKey = $(pub vps)
AllowedIPs = $VPS_SUBNET
Endpoint = $(endpoint "$VPS_ENDPOINT" "$VPS_ENDPOINT_PORT")
PersistentKeepalive = $WG_KEEPALIVE
EOF
  fi
  if mode_enabled exit-public; then
    cat >"$b/wireguard/$EXIT_PUBLIC_WG_IF.conf" <<EOF
[Interface]
PrivateKey = $(priv exit)
ListenPort = $EXIT_PUBLIC_PORT

[Peer]
# AP host (hotspot)
PublicKey = $(pub ap)
AllowedIPs = $(host_ip "$EXIT_PUBLIC_SUBNET" "$EXIT_PUBLIC_AP_ID")/32
EOF
  fi
  if mode_enabled ap-public; then
    cat >"$b/wireguard/$AP_PUBLIC_WG_IF.conf" <<EOF
[Interface]
PrivateKey = $(priv exit)

[Peer]
# AP host (ap-public: the exit dials it)
PublicKey = $(pub ap)
AllowedIPs = $(host_ip "$AP_PUBLIC_SUBNET" "$AP_PUBLIC_AP_ID")/32
Endpoint = $(endpoint "$AP_PUBLIC_ENDPOINT" "$AP_PUBLIC_ENDPOINT_PORT")
PersistentKeepalive = $WG_KEEPALIVE
EOF
  fi
  {
    compose_header
    compose_main_service exit
    if mode_enabled exit-public; then
      printf '    ports:\n      - "%s:%s/udp"\n' "$EXIT_PUBLIC_PORT" "$EXIT_PUBLIC_PORT"
    fi
  } >"$b/compose.yml"
}

# ------------------------------------------------------------------ run
gen_ap
gen_exit
if mode_enabled vps; then gen_vps; elif [[ -d $DIR/vps ]]; then warn "vps mode disabled; old bundle $DIR/vps left untouched"; fi

echo "Image: $IMAGE ($([[ $BUILD_LOCAL == true ]] && echo "built locally from image/" || echo "pulled"))"
echo "Bundles written to $DIR:"
echo "  ap/"; mode_enabled vps && echo "  vps/"; echo "  exit/"
cat <<EOF

Deploy (copy each bundle, then start it; VPS first, then exit, then the AP host):
  rsync -a --delete --exclude state/ $DIR/<role>/ <host>:doormat/
  ssh <host> 'cd doormat && docker compose up -d'
EOF
mode_enabled vps && echo "  VPS: allow UDP $VPS_PORT in the provider firewall."
mode_enabled exit-public && echo "  Exit (exit-public): forward UDP $EXIT_PUBLIC_ENDPOINT_PORT on its router to the exit host's $EXIT_PUBLIC_PORT."
mode_enabled ap-public && echo "  AP host (ap-public): UDP $AP_PUBLIC_ENDPOINT_PORT must reach the AP host's $AP_PUBLIC_PORT where you are (published on the AP host while ap-public is enabled). Keep AP_PUBLIC_ENDPOINT current (DDNS name, or edit + redeploy the exit); the exit keeps dialling it while ap-public is enabled there."
if (( ${#WARNINGS[@]} )); then printf 'warning: %s\n' "${WARNINGS[@]}"; fi
exit 0
