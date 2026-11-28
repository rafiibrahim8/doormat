# doormat

A travel hotspot whose clients reach the internet through an **exit node** of your choice —
no VPN app on the phone. It runs on any Linux machine with Docker and a Wi-Fi card that can be
an access point: a Raspberry Pi, a mini PC, a laptop (the **AP host**). Only hotspot traffic is
tunneled; the AP host and its other containers keep using the local network. If the tunnel is
down, hotspot clients get no internet (kill switch); DNS is forced through the tunnel and IPv6 is
blocked.

```
Phone ─Wi-Fi─► AP host [doormat] ══WireGuard══► VPS hub ══► exit node ─► internet (exit node's IP)
                                 └═══ or directly, whichever side has a public IPv4 ═══┘
```

Everything runs in Docker; nothing on any host is changed outside the bundle directory (the
one exception: the Wi-Fi regulatory country is kernel-wide on the AP host, runtime only).
Design, threat model and tested hardware: [DESIGN.md](DESIGN.md).

## Example: your home internet, anywhere

You travel with the AP host (say a Raspberry Pi in your bag) and leave a PC running at home as
the exit node. Somewhere else — another city, a friend's place, a hotel without a login page —
connect the AP host to the local network and join its hotspot from your phone:

- apps and websites see your **home IP** — banking, streaming and region-locked apps behave as if
  you were at home;
- apps that refuse to work over a VPN are fine, because the phone is just on Wi-Fi;
- the local network only sees encrypted WireGuard traffic (plus the AP host's own DNS lookups of
  the tunnel endpoint's name and of `IP_CHECK_URL` for `doormat status`), and if the tunnel drops
  the phone gets no internet rather than leaking onto the local network.

If your home connection has a public IPv4, the AP host connects to it directly (`exit-public`);
if the place you're staying gives the AP host a public IPv4 but home doesn't, home connects to
the AP host instead (`ap-public`); if neither has one, a small VPS relays between them (`vps`). The exit node doesn't have to
be at home — any Linux box with Docker works (a friend's place, an office, a server).

## Contents

- [Example: your home internet, anywhere](#example-your-home-internet-anywhere)
- [How it fits together](#how-it-fits-together)
- [Roles](#roles)
- [Deploy step by step](#deploy-step-by-step)
- [Everyday use](#everyday-use)
- [Changing settings, backups, updates](#changing-settings-backups-updates)
- [Limitations](#limitations)
- [Troubleshooting](#troubleshooting)
- [Repository layout](#repository-layout)

## How it fits together

| Machine | Runs | Purpose |
|---|---|---|
| **Workstation** (your laptop/PC) | `gen.sh` only | generates keys and one bundle per host |
| **AP host** (travels with you: Raspberry Pi, mini PC, laptop…) | roles `ap`, `phy` (+ `reset` on demand) | the hotspot, kill switch and tunnel client |
| **VPS** (vps mode) | role `vps` | WireGuard hub between the AP host and the exit node |
| **Exit node** (any Linux box with Docker, e.g. at home) | role `exit` | ends the tunnel; your traffic leaves from its IP |

Pick a mode:

| Mode | Use when | Needs |
|---|---|---|
| `vps` (default) | neither side has a public IPv4 (e.g. home behind CGNAT) | a small VPS with a public IP and one open UDP port |
| `exit-public` | the exit node (home) has a public IPv4 | a UDP port-forward on the exit node's router |
| `ap-public` | the AP host has a public IPv4 where you are, home doesn't | inbound UDP to the AP host there; the exit dials `AP_PUBLIC_ENDPOINT` (an IP, or a DDNS name you keep updated) |

Any combination can be enabled and switched at runtime, e.g.
`MODES_ENABLED="vps exit-public ap-public"` and `doormat use ap-public`. The traffic always
leaves from the exit node; the modes only differ in which side accepts the connection.

## Roles

All containers run the same image; `ROLE` selects what it does. `gen.sh` sets it in each
generated `compose.yml` — you never set it yourself.

| Role | Host / container | What it does |
|---|---|---|
| `ap` | AP host / `doormat` | The hotspot. Runs in its own network namespace: waits for the Wi-Fi card, loads the firewall (anti-spoofing, kill switch, forced DNS, IPv6 block), sets up policy routing so hotspot traffic can only go into the tunnel, brings up the WireGuard tunnel for the active mode (`dm-vps`, `dm-exit-pub` or `dm-ap-pub`; in ap-public it listens for the exit), then starts DHCP (dnsmasq) and the access point (hostapd). A watchdog restarts the tunnel/daemons and re-resolves the endpoint. Provides the `doormat status / clients / use` CLI. |
| `phy` | AP host / `doormat-phy` | Small helper on the host network that shares doormat's process namespace. Finds the card matching `AP_MATCH` on the host, resets it if it was left in AP mode, moves it **once** into doormat's network namespace, then idles. Restarts together with doormat. |
| `reset` | AP host / `doormat-reset` (one-shot, `docker compose run --rm doormat-reset`) | Only for recovery: if a crash left the Wi-Fi card on the host in AP mode, puts it back to normal client mode. |
| `vps` | VPS / `doormat` | WireGuard hub (vps mode). Receives the AP host's tunnel and hands its traffic to the exit node's tunnel, and replies back. No NAT: nothing ever leaves to the internet from the VPS. Firewall: only tunnel ↔ tunnel forwarding. |
| `exit` | exit node / `doormat` | Ends the tunnel(s) — dials the VPS (vps), listens for the AP host (exit-public) or dials the AP host (ap-public) — and NATs the AP host's traffic out to the internet, so it appears to come from the exit node. Blocks tunnel clients from the exit node's LAN (`EXIT_BLOCK_LAN`). |

## Deploy step by step

### 1. Prepare the machines

**All hosts (AP host, VPS, exit node):** Docker Engine with the Compose v2 plugin
(`docker compose version` works) and a user that can run `docker`. Linux kernel ≥ 5.6 for
kernel WireGuard (any current distro).

**VPS** (vps mode): allow UDP `51820` (or your `VPS_PORT`) in the provider's firewall /
security group. A host firewall such as ufw needs no change — Docker-published ports bypass it.

**Exit node** (exit-public only): forward UDP `EXIT_PUBLIC_ENDPOINT_PORT` (default `51820`) on its
router to the exit node's `EXIT_PUBLIC_PORT`. In vps and ap-public modes the exit node needs
nothing inbound.

**AP host** (ap-public only): UDP `AP_PUBLIC_PORT` (default `31820`) must reach the AP host where
you are (a public IPv4 on its uplink, or a port-forward on that network's router). Keep
`AP_PUBLIC_ENDPOINT` pointing at it — a DDNS hostname is easiest, since it changes as you travel.
While ap-public is enabled, that port is published on the AP host (even when another mode is
active), so it must be free there; and the exit keeps dialling `AP_PUBLIC_ENDPOINT`, so leave
ap-public out of `MODES_ENABLED` (and redeploy the exit) when you don't need it.

**AP host:** the kernel's wireless regulatory database (`/lib/firmware/regulatory.db`, package
`wireless-regdb` on most distros) — without it the country can't be set, the kernel stays on
world rules (`00`) and e.g. a 5 GHz hotspot is refused. Also a Wi-Fi card that can run an access point (e.g. the built-in Raspberry Pi 4 card; see the
[tested cards](DESIGN.md#hotspot-card-selection)). The AP host's own internet uplink can be Ethernet
or a second Wi-Fi card — whatever the AP host's default route is.

**Workstation:** Linux or macOS with `bash` ≥ 4.4 (macOS: `brew install bash`) and `wg`
(package `wireguard-tools`).

### 2. Find the AP host's hotspot card

On the AP host:

```sh
for i in /sys/class/net/*/phy80211; do n=$(basename "$(dirname "$i")"); \
  echo "$n driver=$(basename "$(readlink -f /sys/class/net/$n/device/driver)") mac=$(cat /sys/class/net/$n/address)"; done
```

Use the driver (or the MAC, if two cards share a driver) for `AP_MATCH`, e.g.
`AP_MATCH="driver=brcmfmac"` for a Raspberry Pi's built-in card or `AP_MATCH="driver=mt7921u"` for a
MediaTek USB dongle. Don't pick the card the AP host uses for its own internet.

### 3. Generate the bundles (on the workstation)

```sh
git clone https://github.com/rafiibrahim8/doormat.git
cd doormat
./gen.sh ~/doormat-deploy        # first run: creates ~/doormat-deploy/doormat.conf, then stops
```

Keep `~/doormat-deploy` private and **outside** the repo — it will hold the WireGuard keys and
your hotspot passphrase. Edit `~/doormat-deploy/doormat.conf`; every key is listed with its
default. The ones you usually set:

```sh
AP_MATCH="driver=brcmfmac"             # required: the hotspot card from step 2
AP_PASSPHRASE="a-long-wifi-password"   # required
VPS_ENDPOINT="203.0.113.10"            # required in vps mode: VPS public IP or hostname
#EXIT_PUBLIC_ENDPOINT="198.51.100.7"   # required if exit-public is enabled
#AP_PUBLIC_ENDPOINT="ap.example.net"   # required if ap-public is enabled
#MODES_ENABLED="vps"                   # any of: vps exit-public ap-public
AP_SSID="doormat"
AP_COUNTRY="US"                        # regulatory domain; see "Choosing a channel" below
AP_BAND="5"                            # 2.4 | 5
AP_CHANNEL=149
AP_WIDTH=40                            # 20 | 40 | 80
```

Then generate:

```sh
./gen.sh ~/doormat-deploy
```

It validates everything first (and explains any problem), creates the keys once in
`~/doormat-deploy/keys/`, and writes the `ap/`, `vps/` and `exit/` bundles. It prints the image
each bundle uses — by default the published `ghcr.io/rafiibrahim8/doormat:<version>`
(`IMAGE_REPO=""` builds locally instead; `WG_IMPL=userspace` selects the `-userspace` variant).

**Choosing a channel:** phones only use channels allowed in the country they're in. If your
phone doesn't see the hotspot, the channel is probably not allowed there — in several countries
5 GHz channels 36–48 are not, so use 149–165. Avoid 52–144 (radar/DFS). On 2.4 GHz use 1, 6
or 11. A wider channel (`AP_WIDTH=40/80`) is faster but overlaps more neighbours; 165 only
supports 20 MHz.

### 4. Copy and start each bundle — VPS first, then exit node, then AP host

```sh
D=~/doormat-deploy

rsync -a --delete --exclude state/ $D/vps/  <vps>:doormat/
ssh <vps>        'cd doormat && docker compose up -d'

rsync -a --delete --exclude state/ $D/exit/ <exit-host>:doormat/
ssh <exit-host>  'cd doormat && docker compose up -d'

rsync -a --delete --exclude state/ $D/ap/   <ap-host>:doormat/
ssh <ap-host>    'cd doormat && docker compose up -d'
```

The trailing slashes matter. Each host only receives what it needs (the VPS and exit node never
get the hotspot passphrase). Containers come back automatically after reboots.

Healthy logs (`docker compose -p doormat logs -f` on each host):

```
vps : hub listening on udp/51820
exit: exit node ready (modes: vps)
ap  : [phy] moved phy0 (wlan0) into doormat's network namespace
ap  : [ap] hotspot card: wlan0 (driver=brcmfmac)
ap  : [ap] tunnel dm-vps up (10.66.2.2/24)
ap  : wlan0: AP-ENABLED
```

### 5. Verify

On the AP host:

```sh
docker exec doormat doormat status
```

Expect a recent handshake and `exit IP` = the exit node's public IP. Then on the phone, joined
to the hotspot:

- an IP-check website shows the **exit node's** IP;
- a DNS leak test shows only your `CLIENT_DNS` provider (default Cloudflare `1.1.1.1`);
- an IPv6 test shows no IPv6;
- stop the exit node (`docker compose -p doormat down` there) → the phone loses internet while
  the AP host keeps working. Start it again.

## Everyday use

On the AP host:

```sh
cd ~/doormat && docker compose up -d          # hotspot on
docker compose -p doormat down                # hotspot off; the Wi-Fi card returns to the host
docker exec doormat doormat status            # mode, handshake, exit IP, clients, kill-switch drops
docker exec doormat doormat clients           # connected devices
docker exec doormat doormat use ap-public     # switch tunnel (vps | exit-public | ap-public)
docker compose -p doormat logs -f             # logs
```

VPS and exit node: `docker compose up -d`, `docker compose -p doormat down`,
`docker exec doormat doormat status`.

`docker stop` / `docker kill` count as a manual stop: Docker won't restart those containers
until `docker compose up -d`. Real crashes restart automatically.

## Changing settings, backups, updates

**Change a setting:** edit `~/doormat-deploy/doormat.conf`, run `./gen.sh ~/doormat-deploy`,
rsync the changed bundle(s) as in step 4 and run `docker compose up -d` there — containers whose
config changed are recreated automatically. Hotspot settings (`AP_*`, `CLIENT_DNS`, …) only change
the AP host bundle; tunnel settings (ports, subnets, MTU, modes) change all of them.

`MODE` only sets the tunnel the AP host starts with; `doormat use` saves your choice in
`state/mode` on the AP host and that wins from then on (delete it to go back to `MODE`).

**Backups:** keep a copy of `~/doormat-deploy/keys/` somewhere safe — if the keys are lost,
`gen.sh` creates new ones and all three hosts must be redeployed. Known-good configs are worth
keeping too, e.g. `cp doormat.conf backups/doormat.conf.$(date +%F)-5ghz-ch149-40mhz`; restore
by copying one back and re-running `gen.sh`.

**Update to a new release:** `git pull` in the repo, re-run `gen.sh` (bundles pin the image to
the repo's `VERSION`), rsync all bundles, then on each host:

```sh
cd doormat && docker compose up -d --build
```

A new `VERSION` is a new image tag, so it is pulled automatically; in local-build mode
(`IMAGE_REPO=""`) `--build` rebuilds from the updated scripts. With `IMAGE_VERSION=latest`, run
`docker compose pull` first.

**Publishing your own release** (maintainers/forks): bump `VERSION`, commit, then
`git tag v$(cat VERSION) && git push --tags`. The workflow builds and pushes the images to
`ghcr.io/<owner>/<repo>`. In a public repo the package is linked to it and public; if hosts get
"denied" on pull, make the package **public** once (GitHub → Packages → doormat → Package
settings) so they can pull without `docker login`.

**Uninstall:** `docker compose -p doormat down` on each host, then delete `~/doormat` there
(and `docker image rm` the doormat image if you like).

## Limitations

- **No captive-portal support.** The AP host's uplink must already have working internet; hotel
  networks with a login page won't work. Any path around the tunnel would weaken the kill switch.
- In vps mode the VPS can see the same traffic metadata as the exit node (it re-encrypts
  between the two). Use a VPS you trust, or `exit-public` / `ap-public`.
- 5 GHz hotspots need a card that allows AP mode on 5 GHz and a channel your phone's country
  allows (step 3).

## Troubleshooting

| Symptom | Look at |
|---|---|
| `waiting for the hotspot card` in the logs | `docker logs doormat-phy`; check `AP_MATCH` against step 2 |
| no handshake | vps: VPS provider firewall / `VPS_ENDPOINT` / ports. exit-public: the exit's router port-forward. ap-public: UDP `AP_PUBLIC_PORT` reaching the AP host, `AP_PUBLIC_ENDPOINT` (DDNS) current. `docker exec doormat doormat status` on each side |
| hotspot `ENABLED` but phones can't see it | channel not allowed in your country (step 3), or the card won't beacon under `AP_COUNTRY` — try another channel, country or card |
| `not allowed for AP mode … NO-IR`, or the log says the regulatory domain is `00` | install `wireless-regdb` on the AP host, then `docker compose down && docker compose up -d` (doormat reloads the database itself; no reboot needed) |
| `Hardware does not support configured channel` | the card can't run an AP on that channel/band (some dongles can't do a 5 GHz AP at all) |
| connected, but pages hang half-loaded | lower `WG_MTU` (e.g. `1280`) and redeploy all bundles |
| hotspot visible, phone gets no IP address | `docker compose -p doormat logs doormat` (dnsmasq lines) |
| containers gone after `docker stop` / `docker kill` | expected (manual stop) — `docker compose up -d` |
| after a crash, the Wi-Fi card is stuck in AP mode on the host | `docker compose run --rm doormat-reset` (or just `docker compose up -d`) |
| `docker compose up` / `pull` fails: not found or denied | no published image for that `VERSION` yet, or the GHCR package is still private — set `IMAGE_REPO=""` to build locally |
| more detail | `LOG_LEVEL=debug` in doormat.conf, re-run `gen.sh`, redeploy the bundle |

## Repository layout

```
gen.sh                 bundle generator (validates config, keys, bundles; no SSH)
doormat.conf.example   every setting with its default
VERSION                release version; push tag vX.Y.Z to publish images
image/                 Dockerfile + scripts (built into the published image)
  bin/doormat            in-container CLI (status, clients, use, health)
  bin/doormat-entrypoint role dispatcher (ap | phy | reset | vps | exit)
  lib/defaults.sh        all defaults (shared by gen.sh and the containers)
  lib/common.sh          logging, IPv4 math, Wi-Fi channel math, WireGuard helpers
  lib/ap.sh              hotspot, firewall/kill switch, policy routing, status
  lib/phy.sh             moves the hotspot card into doormat's netns / reset
  lib/vps.sh             WireGuard hub
  lib/exit.sh            exit node + NAT
.github/workflows/     multi-arch image build + publish on version tags
```

## License

[MIT](LICENSE)
