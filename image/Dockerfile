# Targets:
#   base       kernel WireGuard only (default; every target host has the module)
#   userspace  base + wireguard-go, for WG_IMPL=auto|userspace (Go stage only built then)

FROM golang:1.22-alpine AS wireguard-go
ARG WIREGUARD_GO_TAG=0.0.20230223
RUN apk add --no-cache git make \
 && git clone --depth 1 --branch "$WIREGUARD_GO_TAG" https://git.zx2c4.com/wireguard-go /src \
 && cd /src && CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /out/wireguard-go .

FROM alpine:3.20 AS base
RUN apk add --no-cache \
      bash curl iproute2 nftables iw \
      hostapd dnsmasq \
      wireguard-tools-wg
COPY lib/ /usr/local/lib/doormat/
COPY bin/ /usr/local/bin/
RUN chmod 755 /usr/local/bin/doormat /usr/local/bin/doormat-entrypoint
ENTRYPOINT ["/usr/local/bin/doormat-entrypoint"]

FROM base AS userspace
COPY --from=wireguard-go /out/wireguard-go /usr/local/bin/wireguard-go
