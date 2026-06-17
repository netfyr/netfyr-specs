FROM factory2-rust

USER root
RUN dnf install -y \
    dnsmasq \
    iproute iptables-nft util-linux \
    rpm-build rpmlint cargo-rpm-macros systemd-rpm-macros \
    && dnf clean all
USER factory
