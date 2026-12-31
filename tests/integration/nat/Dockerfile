# One image for every podman NAT scenario, built as localhost/storage-nat.
# Carries the storage binary + miniupnpd (for the upnp/pcp routers); scenarios
# differ only in their entrypoint scripts, which compose mounts.
# Build context = project root.
FROM ubuntu:24.04

# Changing NIM_VERSION means changing NIM_SHA256 too.
ARG NIM_VERSION=2.4.4
ARG NIM_SHA256=8b6b8f7c633d2dd90051dbf22ab3b7cbac24a59d33dcf9a6426dceac2ac4ecd2

RUN apt-get update && apt-get install -y --no-install-recommends \
    gcc g++ make cmake git curl ca-certificates xz-utils \
    libc-dev ccache pkg-config \
    iproute2 iptables nftables jq \
    libnftnl-dev libmnl-dev \
    && rm -rf /var/lib/apt/lists/*

# miniupnpd with the real nftables backend (the iptables backend no longer builds
# against modern libiptc), used by the upnp/pcp routers: its mapping requests
# install a genuine DNAT on the router, so AutoNAT's dial-back reaches the node.
RUN git clone --depth=1 --branch miniupnpd_2_3_9 \
        https://github.com/miniupnp/miniupnp.git /tmp/miniupnp-nft \
    && cd /tmp/miniupnp-nft/miniupnpd \
    && ./configure --firewall=nftables \
    && make miniupnpd \
    && install -m 755 miniupnpd /usr/local/sbin/miniupnpd-nft \
    && rm -rf /tmp/miniupnp-nft

RUN curl -fsSL -o /tmp/nim.tar.xz \
        "https://nim-lang.org/download/nim-${NIM_VERSION}-linux_x64.tar.xz" \
    && echo "${NIM_SHA256}  /tmp/nim.tar.xz" | sha256sum -c - \
    && tar -xJf /tmp/nim.tar.xz -C /opt \
    && rm /tmp/nim.tar.xz
ENV PATH="/opt/nim-${NIM_VERSION}/bin:${PATH}"

WORKDIR /app

# storage.nimble includes build.nims.
COPY storage.nimble nimble.lock build.nims config.nims ./
RUN nimble setup -l

COPY storage/ storage/
COPY storage.nim ./

ARG NIM_MM=""

RUN --mount=type=cache,target=/root/.ccache \
    export PATH="/usr/lib/ccache:$PATH" && \
    nim storage -d:disable_libbacktrace ${NIM_MM:+--mm:${NIM_MM}} build.nims
