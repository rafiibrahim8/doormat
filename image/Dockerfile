# Targets:
#   base       kernel WireGuard only (default; every target host has the module)
#   userspace  base + wireguard-go, for WG_IMPL=userspace (Go stage only built then)

FROM golang:1.26-alpine AS wireguard-go
# Upstream: https://git.zx2c4.com/wireguard-go (WireGuard's official userspace implementation).
# Tag and the exact commit it must resolve to: the build fails if the tag is ever moved.
ARG WIREGUARD_GO_TAG=0.0.20250522
ARG WIREGUARD_GO_COMMIT=f333402bd9cbe0f3eeb02507bd14e23d7d639280
RUN apk add --no-cache git make \
 && git clone --depth 1 --branch "$WIREGUARD_GO_TAG" https://git.zx2c4.com/wireguard-go /src \
 && cd /src && test "$(git rev-parse HEAD)" = "$WIREGUARD_GO_COMMIT" \
 && CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /out/wireguard-go .

FROM alpine:3.24 AS base
RUN apk add --no-cache \
      bash curl iproute2 nftables iw su-exec \
      hostapd dnsmasq \
      wireguard-tools-wg
COPY lib/ /usr/local/lib/doormat/
COPY bin/ /usr/local/bin/
RUN chmod 755 /usr/local/bin/doormat /usr/local/bin/doormat-entrypoint
ENTRYPOINT ["/usr/local/bin/doormat-entrypoint"]

FROM base AS userspace
COPY --from=wireguard-go /out/wireguard-go /usr/local/bin/wireguard-go
