# doormat — design

## Goal

A small Linux machine you carry while travelling — a Raspberry Pi, a mini PC, a laptop (the
**AP host**) — broadcasts a Wi-Fi hotspot. Anything that joins it
(typically a phone) reaches the internet through an **exit node** of your choice, never
through the local network the AP host is plugged into. The phone runs **no VPN** — useful when an
app refuses to work over a VPN — it only sees an ordinary Wi-Fi network.

- Only hotspot traffic is tunneled. The AP host itself and any other containers on it keep using
  the local uplink.
- **Isolation:** on the AP host, doormat behaves as if it isn't there — no changes to host routing,
  host firewall, `DOCKER-USER`, host sysctls or host interface names, and no effect on other
  containers. Everything runs in Docker.
- **Fail closed:** if the tunnel is down, hotspot clients have no internet. DNS is forced
  through the tunnel; IPv6 is blocked.
- Captive portals (hotel login pages) are **not supported**: any path around the tunnel would
  weaken the kill switch. The AP host's uplink must already have working internet.

## Topology

```
                         ┌─────────────────── vps ─────────────────────────────┐
Phone ─Wi-Fi─► [doormat] ╡ dm-vps ══► VPS hub ◄══ exit node ─► internet           │
                  │      └────────────────────────────────────────────────────┘
                  │      ┌─────────────────── exit-public ─────────────────────┐
                  │      │ dm-exit-pub ══► exit node (public IPv4) ─► internet  │  (traffic leaves
                  │      └────────────────────────────────────────────────────┘   from the exit
                  │      ┌─────────────────── ap-public ───────────────────────┐   node's IP)
                  │      │ dm-ap-pub ◄══ exit node dials in ─► internet          │
                  │      └────────────────────────────────────────────────────┘
                  └─ container eth0 → Docker NAT → AP host's uplink (Ethernet, Wi-Fi, …)
```

| Mode | Who listens | Who dials | Needs | Use when |
|---|---|---|---|---|
| `vps` | VPS hub | AP host and exit | a VPS with one open UDP port | neither side has a public IPv4 (CGNAT) |
| `exit-public` | exit node | AP host | public IPv4 + UDP port-forward at the exit | the exit (e.g. home) has a public IPv4 |
| `ap-public` | AP host | exit node | public IPv4 + inbound UDP at the AP host's location | the AP host has a public IPv4 where it is, home doesn't |

The traffic direction is the same in every mode (hotspot → tunnel → exit → internet); the modes
only differ in which side accepts the WireGuard connection. In `ap-public` the AP host's address
changes as you travel: set `AP_PUBLIC_ENDPOINT` to a hostname you keep updated (e.g. DDNS) — the
exit re-resolves it whenever the handshake goes stale — or edit it and redeploy the exit bundle.

On/off is `docker compose up -d` / `down`. `MODE` is only the *initial* tunnel: after
`doormat use <mode>` the choice is saved in `state/mode` (kept across redeploys) and wins over
`MODE`. Delete `state/mode` on the AP host to fall back to `MODE`.

## AP host

### Isolation model

The doormat container has **its own network namespace** on an ordinary Docker bridge network.
The hotspot Wi-Fi card is **moved into that namespace**: it disappears from the host while
doormat runs and returns automatically when the container goes away.

```
AP host: uplink, other containers ── unchanged
 ├─ doormat       own netns, bridge network, caps NET_ADMIN + NET_RAW
 │   ├─ <hotspot card>   hostapd + dnsmasq (DHCP only)
 │   ├─ routing, kill switch, DNS force, NAT   (all inside this netns)
 │   ├─ dm-vps / dm-exit-pub / dm-ap-pub   WireGuard (client; server in ap-public)
 │   └─ eth0 → Docker bridge → host   (the host sees a container sending UDP; in ap-public
 │                                     also receiving it on the published AP_PUBLIC_PORT)
 └─ doormat-phy   helper: moves the hotspot card into doormat's netns
```

Facts this relies on (verified on hardware):
- A Wi-Fi phy can be moved into another network namespace with `iw phy <phy> set netns <pid>`
  and returns to the host when that namespace is destroyed.
- The interface **name and type persist** across the move: a rename inside the container comes
  back to the host renamed; a card left in AP mode comes back in AP mode (and brcmfmac then
  hangs on `iw scan`). Hence doormat never renames the card and resets it to `managed` on stop
  and before moving it in.
- `rfkill: Cannot open RFKILL control device` from hostapd in the container is harmless.

### Hotspot card selection

`AP_MATCH` selects the card by `driver=…`, `mac=…` or `name=…`; the kernel name is resolved at
runtime. Cards tested:

| Card (driver) | 2.4 GHz AP | 5 GHz AP | Notes |
|---|---|---|---|
| Pi 4 built-in BCM4345/6 (`brcmfmac`) | yes | yes, 20/40/80 MHz | 1 spatial stream (~70 Mbps at 40 MHz). 2.4 GHz range suffers next to USB 3 devices (known Pi 4 interference). |
| Realtek RTL8822BU (`rtw_8822bu`) | yes | **no** | rtw88 enforces the dongle's EEPROM country: every 5 GHz channel is "No IR". With some kernel country codes it reports `AP-ENABLED` but sends no beacons. |
| MediaTek MT7921AU (`mt7921u`) | yes | yes, 20/40/80 MHz | 2×2, Wi-Fi 6. `iw` reports a bogus 3 dBm tx power in AP mode; the actual signal is normal. |

### Helper `doormat-phy`

- `network_mode: host` (to see the card), `pid: "service:doormat"` (PID 1 = doormat's init),
  cap `NET_ADMIN`. No Docker socket, no `pid: host`, not privileged.
- Finds the card matching `AP_MATCH` on the host, resets it to `managed` if it was left in AP
  mode, moves it into doormat's namespace **once**. It never sweeps again, and if doormat's
  namespace already holds a wireless interface (`/proc/1/net/wireless`, PID 1 being doormat; on
  kernels without it, a name check that ignores loopback, Docker's eth*, our tunnels and the
  fallback tunnel devices like `sit0`) it moves nothing — so restarting only the helper can't grab a second matching card (identical
  dongle, re-plugged uplink with the same name).
- Then it **drops privileges**: `su-exec nobody` with an empty capability set for the rest of its
  life, so no root process holding `NET_ADMIN` in the host network namespace idles inside the
  PID namespace that hostapd/dnsmasq (which parse client input) share.
- When doormat restarts, the helper dies with the shared PID namespace and Docker restarts it,
  so the card is moved into the new instance.
- One-shot service `doormat-reset` (compose profile `tools`): resets a card left on the host
  in AP mode after a crash that was never recovered.

### Inside the doormat container

- **hostapd** on the hotspot card. The regulatory domain `AP_COUNTRY` (default `US`) is set
  with `iw reg set` at every start because it is kernel-wide and survives restarts. `00`
  (world) does not allow a 5 GHz AP.
- **Channel choice:** phones apply the regulatory rules of the country/mobile network they are
  in and won't scan channels that country forbids — e.g. in some countries 5 GHz ch 36–48 is
  not allowed, so a 5 GHz hotspot must use 149–165 there. `AP_WIDTH` 20/40/80 picks the HT40
  direction and VHT centre automatically; `gen.sh` rejects impossible combinations and warns
  on DFS channels (52–144).
- **dnsmasq** — DHCP only (its DNS server is disabled). Hands out `CLIENT_DNS`.
- **WireGuard** `dm-vps` / `dm-exit-pub` (client) or `dm-ap-pub` (server, publishes
  `AP_PUBLIC_PORT`), without routes of its own. `WG_IMPL=kernel`
  (default) or `userspace` (wireguard-go; uses the `-userspace` image variant and maps
  `/dev/net/tun`). The endpoint is applied separately from the interface (DNS failure never
  prevents the interface from existing) and resolved without wg's internal retries, under a
  15 s timeout — the watchdog retries.
- **Policy routing:** `iif <hotspot card> → table RT_TABLE`, which contains
  `default dev <active tunnel>` and a `blackhole default` fallback. The container's own
  traffic (WireGuard UDP, endpoint DNS) uses its normal default route.
- **nftables** (own table, container netns only). The policy route only covers packets that
  *arrive* on the card, so the firewall also has to stop the container itself from being
  tricked into sending anything out of the uplink:
  - **anti-spoofing** (prerouting, priority raw — before conntrack and NAT): hotspot packets
    must come from `AP_SUBNET` (or `0.0.0.0` for DHCP). Otherwise a client could forge
    `src=X` and make the container *reply* to X through the uplink.
  - **forward, policy drop:** only hotspot → active tunnel, and tunnel → hotspot for
    established/related flows. Everything else — tunnel → uplink (a tunnel peer pivoting to the
    AP host/LAN), uplink → tunnel, extra interfaces — is dropped. This is the kill switch.
  - **output:** the only thing the container may send out of the uplink is UDP from its own
    address (WireGuard, plus Docker's embedded-DNS forwarding for the endpoint name). DHCP ports
    67/68 are dropped explicitly. Echo replies, ICMP errors generated while forwarding, TCP
    resets, etc. never leave via the uplink.
  - conntrack-`invalid` packets are dropped first in forward (they can't be NAT'd).
  - **input:** from the hotspot only DHCP, echo-request and established/related; from the
    tunnel only established/related.
  - IPv6 from the hotspot dropped (IPv6 also disabled in the netns)
  - DNS force: any port-53 traffic from the hotspot is DNAT'd to `CLIENT_DNS`
  - masquerade the hotspot subnet into the tunnel; TCP MSS clamped to `WG_MTU − 40`
  - safety switches (`KILL_SWITCH`, `FORCE_DNS`, `EXIT_BLOCK_LAN`): `gen.sh` only accepts
    `true`/`false`; inside the containers anything other than an explicit `false`/`no`/`0` keeps
    them on. IPv6 is always blocked (not configurable — it is never tunneled).
- **Sysctls** via compose (namespaced): `ip_forward=1`, `rp_filter=2`, `disable_ipv6=1`.
- **Watchdog** (every `WATCHDOG_INTERVAL`): if the effective mode (`state/mode`, else `MODE`) or
  the container's uplink address differs from what the firewall/routing were built for, rebuild
  them with a full switch; recreate a missing or half-configured tunnel, re-resolve the endpoint
  when the handshake is stale, restore the route, restart hostapd/dnsmasq. If the hotspot card
  vanishes (USB reset, re-plug) doormat exits non-zero so Docker restarts both containers from
  a clean state.
- **Startup order:** kill switch → routing → tunnel → DHCP → hostapd. Stale PID files from a
  previous run are removed first. No container = no hotspot.
- **Clean stop** (SIGTERM): hostapd and dnsmasq stop, card set down + `managed`, tunnel down.

### What the host sees

| Item | Effect |
|---|---|
| Docker | one bridge network + veth, two containers — like any compose project |
| Published port | only with ap-public enabled: UDP `AP_PUBLIC_PORT` (default 31820, below the ephemeral range) is published on the AP host — even while another mode is active — and must be free there |
| Hotspot card | absent from the host while doormat runs; returns on stop |
| Wi-Fi regulatory domain | **kernel-wide**, not per-namespace: doormat sets `AP_COUNTRY` for the whole AP host (runtime only; a reboot resets it). The only global side effect. |
| WireGuard kernel module | loaded on first use (shared kernel) |
| Routing, `ip rule`, nftables/iptables, `DOCKER-USER`, sysctls, interface names, files outside the bundle | **unchanged** |
| Removal | `docker compose down` → namespace destroyed, card back on the host |

doormat is uplink-agnostic: it egresses through Docker, so whatever the AP host's default route is
gets used.

## VPS

One container, Docker bridge network, published UDP `VPS_PORT`, cap `NET_ADMIN`, namespaced
sysctls `ip_forward=1`, `rp_filter=2`.
- WireGuard hub without routes of its own. Peers: AP host (`/32`), exit node (`0.0.0.0/0`).
- Inside the container only: `iif dm-vps → table VPS_RT_TABLE → default dev dm-vps` (plus a
  blackhole fallback, set up *before* the tunnel), so AP host traffic is handed to the exit peer and
  replies go back to the AP host (WireGuard picks the most specific `AllowedIPs`). The VPS forwards
  only the AP host's tunnel address to the AP host, so the exit node cannot reach anything else through it.
- Firewall: forward policy drop except tunnel → tunnel; tunnel peers can't open connections to
  the container; output: only WireGuard UDP leaves (ICMP errors the hub generates while
  forwarding — TTL exceeded, host unreachable — would otherwise reveal the VPS's IP).
- **No NAT**: nothing ever egresses from the VPS IP. The host is untouched; open the UDP port in
  the provider firewall if it has one. (Docker-published ports bypass ufw's INPUT rules.)

## Exit node

One container, Docker bridge network, cap `NET_ADMIN`, sysctl `ip_forward=1`.
- `vps` mode: WireGuard client to the VPS with `PersistentKeepalive`. No published ports, no
  router changes.
- `exit-public` mode: WireGuard server, published UDP `EXIT_PUBLIC_PORT` (router port-forward
  needed).
- `ap-public` mode: WireGuard client that dials `AP_PUBLIC_ENDPOINT` with `PersistentKeepalive`
  (re-resolved when the handshake is stale). No published ports, no router changes. It dials for
  as long as ap-public is enabled in its bundle — whatever network now has that address sees
  WireGuard traffic from the exit's IP — so enable it only while you use it. On the AP side the
  exit's last address is saved (`state/ap-public.endpoint`) and restored whenever the tunnel is
  recreated, so the AP re-handshakes at once instead of waiting for the exit to rekey.
- Masquerades the tunnel subnets out of the container → Docker NAT → internet.
- `EXIT_BLOCK_LAN` (default on): tunnel clients cannot reach private, loopback, link-local,
  CGNAT, benchmarking or multicast ranges — i.e. the exit host's LAN. `EXIT_BLOCK_EXTRA` adds
  more addresses, e.g. the exit's own public IP (otherwise reachable via NAT hairpin, which can
  expose the router's admin page or port-forwarded services).
- Trust: the exit node's network sees your traffic metadata and anything not TLS-encrypted,
  and your traffic leaves under its IP. **In vps mode the VPS sees the same**: it decrypts the
  AP host's packets and re-encrypts them to the exit (DNS queries to `CLIENT_DNS`, TLS SNI, IPs).
  Use a VPS you trust, or `exit-public` / `ap-public`.
- Keys: one WireGuard key per role (`ap`, `exit`, `vps`), shared by all modes, no preshared key.
  Whoever holds a key *is* that role: a leaked `exit` key allows full man-in-the-middle of the
  hotspot traffic (dial the hub, or the AP's `ap-public` port — the kill switch doesn't help, it
  only guarantees the tunnel); a leaked `ap` key allows egress through your exit. Two machines
  running the same key just flap. If a key may have leaked, delete it from `keys/`, re-run
  `gen.sh` and redeploy the bundles that changed.
- Exit firewall: `ct state invalid` dropped; tunnel peers can't open connections to the exit
  container (input: established/related only).

## Addressing (all configurable)

| Network | Default | Members |
|---|---|---|
| Hotspot | `10.77.0.0/24` | AP host `.1`, DHCP `.50–.150` |
| vps tunnel | `10.66.2.0/24` | VPS `.1`, AP host `.2`, exit `.3` |
| exit-public tunnel | `10.66.1.0/24` | exit `.1`, AP host `.2` |
| ap-public tunnel | `10.66.3.0/24` | AP host `.1`, exit `.2` |
| doormat Docker network (AP host) | Docker picks, or `DOCKER_SUBNET` | |

`WG_MTU` 1380 by default: fits a 1500-byte path with headroom for PPPoE, IPv6 underlays and
the smaller MTUs common on hotel/mobile links. MSS is clamped to match.

## Configuration

A single `doormat.conf` (shell `KEY=value`) is read by `gen.sh`; `image/lib/defaults.sh` holds
every default and is shared by `gen.sh` and the containers. `doormat.conf.example` lists every
key. Required: `AP_MATCH` (the hotspot card; no default, since the AP host can be any
hardware), `AP_PASSPHRASE`, plus `VPS_ENDPOINT` (vps), `EXIT_PUBLIC_ENDPOINT` (exit-public) or `AP_PUBLIC_ENDPOINT`
(ap-public) for each enabled mode.

`gen.sh` validates before writing anything:
- required keys per enabled mode; booleans; integer ranges (no leading zeros — bash would read
  them as octal)
- passphrase 8–63 printable ASCII; SSID 1–32 bytes, no control characters
- channel valid for the band; width/channel combinations; 5 GHz needs a real country; DFS warning
- strict IPv4/CIDR syntax; hotspot address not network/broadcast; DHCP range inside the subnet
- `WG_IMPL` kernel|userspace; `IMAGE_REPO` lower-case without a tag; `IMAGE_VERSION` a plain tag
- subnet overlaps between hotspot, tunnels, `DOCKER_SUBNET` and `AVOID_SUBNETS`
- endpoints without a port (ports have their own keys); tunnel interface names ≤ 15 chars and
  not colliding with common system names
- `CLIENT_DNS` not private while `EXIT_BLOCK_LAN` is on; whitespace in lists normalised

## Tooling and packaging

- **One image**, Alpine 3.24 (hostapd 2.11, dnsmasq 2.92, nftables 1.1.6), role chosen by
  `ROLE=ap|phy|reset|vps|exit`. Packages: hostapd, dnsmasq, wireguard-tools (wg), iproute2,
  nftables, iw, su-exec, bash, curl. Build target `base`; `userspace` adds wireguard-go
  0.0.20250522 built from the official repo with Go 1.26, pinned to the tag's commit hash (the
  build fails if the tag is moved).
- **Published images** (`.github/workflows/docker-publish.yml`): pushing a tag that matches
  `VERSION` builds amd64 + arm64 natively and publishes `ghcr.io/<owner>/doormat:<version>` /
  `:latest` (base) and `:<version>-userspace` / `:userspace`.
- **Which image a bundle uses:** `IMAGE_REPO` (default `ghcr.io/rafiibrahim8/doormat`) +
  `IMAGE_VERSION` (default: the repo's `VERSION`); the variant follows `WG_IMPL`. The pin is a
  version string, so it only matches these scripts if `image/` is unchanged since tag
  `v$VERSION`: `gen.sh` warns when that tag doesn't exist or `image/` differs from it (bump
  `VERSION` and release, or build locally). `IMAGE_REPO=""` builds locally from `image/` instead (the
  bundle then includes `image/`).
- **`gen.sh [-c CONFIG] [DIR]`** (default `DIR` = current directory): validates, creates
  WireGuard keys once in `DIR/keys/` (never rotated on re-run) and writes `DIR/{ap,vps,exit}/`,
  each with `compose.yml`, that host's config subset, its WireGuard config and the image
  source. Each host only gets what it needs (the VPS and exit never see the hotspot
  passphrase). No SSH, no deploy step. Run it in a private directory outside the repo.
- **Compose-first, no host CLI:** plain `docker compose` + `docker exec`; all checks and
  resets live in the containers. Bundle layout (dir `700`, keys/config `600`):
  ```
  <bundle>/
    compose.yml
    doormat.conf      # this host's config subset
    wireguard/        # this host's tunnel config + keys, mounted read-only
    image/            # Dockerfile + scripts — only with IMAGE_REPO="" (local build)
    state/            # current mode (AP host), mounted into the container
  ```
- **Config changes are applied:** each service carries a `doormat.config-hash` label (hash of
  its config and WireGuard files), so `docker compose up -d` recreates the container whenever the
  bundle's config changed. Without it Compose would keep the old container, and a single-file
  bind mount keeps showing the old file after rsync replaces it. Local builds are tagged
  `doormat:local-<hash of image/>-<variant>`, so script changes are rebuilt automatically.
- **On/off persists via Docker:** `restart: unless-stopped` brings containers back after a
  reboot or crash. `docker stop`/`docker kill` count as manual stops and are not restarted —
  use `docker compose up -d`.

## Operations (AP host)

```
docker compose up -d                          # on (in the bundle dir)
docker compose -p doormat down                # off; card returns to the host
docker compose -p doormat logs -f
docker exec doormat doormat status            # mode, handshake, exit IP, clients, kill-switch drops
docker exec doormat doormat clients
docker exec doormat doormat use <mode>        # vps | exit-public | ap-public; hotspot keeps running
docker compose run --rm doormat-reset         # only after a crash that never recovered
```

## Test plan

Isolation (on the AP host):
1. Snapshot `ip rule`, `ip route show table all`, `nft -s list ruleset`, `iptables -S`,
   sysctls and links before deploying; compare while running and after `down`. Expected: only
   Docker's rules for the new bridge network, and the hotspot card absent while running.
2. Other containers keep working throughout.
3. `docker compose down` → card back on the host, same name, `managed`, down.
4. Kill the entrypoint process from the host (a real crash) → Docker restarts both containers,
   the helper moves the card in again, hotspot back within seconds.
5. Reboot → returns to the last state, including the helper starting after doormat (Docker
   starts restart-policy containers in no fixed order at boot; the crash case in item 4 has been
   verified on hardware, the boot ordering has not).

End-to-end (phone on the hotspot, AP host on a network other than the exit's):
6. Exit IP = the exit node's public IP; DNS only via `CLIENT_DNS`; no IPv6.
7. Capture on the AP host's uplink while browsing: no DNS or other client traffic, only WireGuard UDP.
8. Stop the exit/tunnel → the phone loses internet; the AP host and its other containers don't.

Simulation (no Wi-Fi hardware needed): VPS and exit containers from generated bundles, plus a
container running the real `ap.sh` firewall/routing with a Docker network standing in for the
hotspot and a "phone" container. Checks: all three modes carry traffic and the target only sees the
exit's address; forced DNS; with the tunnel removed the phone is blocked even though the target
is reachable from the AP host's uplink; watchdog recovery; mode switch; a tunnel peer trying to reach
the AP host's LAN through the tunnel is dropped.

## Decisions

- Isolated design (own netns + phy moved in) over a host-network container, to leave the host
  untouched. Verified on brcmfmac, rtw88 and mt7921u cards.
- WireGuard only; the exit node is any Linux box with Docker. A VPS hub makes it work behind
  CGNAT without port-forwards and never egresses traffic itself.
- No captive-portal support and no host CLI script — both would add paths or files outside the
  container.
- MTU 1380 by default for travel networks.
