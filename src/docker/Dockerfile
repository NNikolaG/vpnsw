FROM alpine:3.21

RUN apk add --no-cache \
    openconnect \
    openvpn \
    wireguard-tools \
    iproute2 \
    iptables \
    openresolv \
    ca-certificates \
    curl

ARG TARGETARCH
ARG GOST_VERSION=3.2.4
RUN curl -fsSL -o /tmp/gost.tar.gz \
      "https://github.com/go-gost/gost/releases/download/v${GOST_VERSION}/gost_${GOST_VERSION}_linux_${TARGETARCH}.tar.gz" \
 && tar -xzf /tmp/gost.tar.gz -C /usr/local/bin gost \
 && rm /tmp/gost.tar.gz \
 && chmod +x /usr/local/bin/gost

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
