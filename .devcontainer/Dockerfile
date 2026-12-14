FROM mcr.microsoft.com/devcontainers/base:ubuntu-24.04

ARG XRAY_VERSION=v26.11.9

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        iproute2 \
        iptables \
        microsocks \
        openssh-client \
        openvpn \
        procps \
        python3-minimal \
        unzip \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL -o /tmp/xray.zip \
        "https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/Xray-linux-64.zip" \
    && mkdir -p /usr/local/share/xray /usr/local/etc/xray \
    && unzip -q /tmp/xray.zip -d /usr/local/share/xray \
    && install -m 0755 /usr/local/share/xray/xray /usr/local/bin/xray \
    && rm -rf /tmp/xray.zip
