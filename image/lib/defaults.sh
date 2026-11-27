# shellcheck shell=bash
# Single source of defaults. Sourced AFTER the user's doormat.conf by gen.sh
# (and by the containers, as a safety net). Every key can be overridden.

# --- general --------------------------------------------------------------
: "${MODES_ENABLED:=vps}"            # space-separated: vps direct
: "${MODE:=vps}"                     # initial tunnel on the AP host (must be in MODES_ENABLED)
: "${IMAGE_REPO=ghcr.io/rafiibrahim8/doormat}"   # published image; set to "" to build locally
: "${IMAGE_VERSION:=}"               # image tag; empty = the repo's VERSION file (pinned)
: "${COMPOSE_PROJECT:=doormat}"
: "${LOG_LEVEL:=info}"               # info | debug
: "${CPU_LIMIT:=0.5}"
: "${MEM_LIMIT:=128m}"
: "${DOCKER_SUBNET:=}"               # AP host's doormat Docker network; empty = Docker picks
: "${AVOID_SUBNETS=172.16.0.0/12}"   # subnets the hotspot/tunnels must not overlap (e.g. other VPNs on the
                                     # AP host); 172.16/12 = Docker's first default pools (it also
                                     # uses 192.168.0.0/16 once those run out). Empty = no check.

# --- hotspot (AP host) ----------------------------------------------------
: "${AP_MATCH:=}"                    # required: hotspot card, driver=<name> | mac=<aa:bb:..> | name=<ifname>
: "${AP_SSID:=doormat}"
: "${AP_PASSPHRASE:=}"               # required, 8..63 chars
: "${AP_HIDDEN:=false}"
: "${AP_COUNTRY:=US}"                # kernel-wide regulatory domain; 00 = world (no 5 GHz AP).
                                     # Some cards stop beaconing under some country codes.
: "${AP_BAND:=2.4}"                  # 2.4 | 5
: "${AP_CHANNEL:=6}"
: "${AP_WIDTH:=20}"                  # 20 | 40 | 80 (80: 5 GHz only)
: "${AP_CLIENT_ISOLATION:=false}"
: "${AP_MAX_CLIENTS:=8}"
: "${AP_HOSTAPD_EXTRA:=}"            # raw hostapd.conf lines, newline-separated
: "${AP_SUBNET:=10.77.0.0/24}"
: "${AP_ADDRESS:=10.77.0.1}"
: "${DHCP_RANGE:=10.77.0.50,10.77.0.150}"
: "${DHCP_LEASE:=12h}"

# --- client policy (AP host) ---------------------------------------------
: "${CLIENT_DNS:=1.1.1.1}"           # space-separated; first one is the force-DNS target
: "${FORCE_DNS:=true}"
: "${KILL_SWITCH:=true}"
: "${IP_CHECK_URL=https://api.ipify.org}"    # used by `doormat status`; empty = skip the check

# --- routing --------------------------------------------------------------
: "${RT_TABLE:=100}"                 # AP container netns
: "${VPS_RT_TABLE:=200}"             # VPS container netns

# --- wireguard ------------------------------------------------------------
: "${WG_IMPL:=kernel}"               # kernel | userspace (userspace = wireguard-go, image variant "-userspace")
: "${WG_MTU:=1380}"
: "${WG_KEEPALIVE:=25}"

# vps mode
: "${VPS_ENDPOINT:=}"                # required when vps enabled (IP or hostname)
: "${VPS_PORT:=51820}"               # UDP port the VPS container listens on / publishes
: "${VPS_ENDPOINT_PORT:=$VPS_PORT}"  # port clients dial (differs only behind provider NAT)
: "${VPS_WG_IF:=dm-vps}"
: "${VPS_SUBNET:=10.66.2.0/24}"
: "${VPS_HOST_ID:=1}"
: "${VPS_AP_ID:=2}"
: "${VPS_EXIT_ID:=3}"

# direct mode
: "${DIRECT_ENDPOINT:=}"             # required when direct enabled (exit node's public IP/name)
: "${DIRECT_PORT:=51820}"            # UDP port the exit container listens on / publishes
: "${DIRECT_ENDPOINT_PORT:=$DIRECT_PORT}"   # router's forwarded port
: "${DIRECT_WG_IF:=dm-direct}"
: "${DIRECT_SUBNET:=10.66.1.0/24}"
: "${DIRECT_EXIT_ID:=1}"
: "${DIRECT_AP_ID:=2}"

# --- exit -----------------------------------------------------------------
: "${EXIT_BLOCK_LAN:=true}"          # tunnel clients cannot reach the exit node's private networks
: "${EXIT_BLOCK_EXTRA:=}"            # more IPv4 addresses/CIDRs to block at the exit, e.g. its own public IP

# --- watchdog -------------------------------------------------------------
: "${WATCHDOG_INTERVAL:=30}"
: "${HANDSHAKE_STALE:=180}"
