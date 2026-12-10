FROM quay.io/almalinuxorg/almalinux-bootc:10

# "Server with GUI": the same package selection as the AlmaLinux installer
# option, baked into the image (a bootc install copies the image as-is, so
# software can't be picked in the installer). Boot to the graphical login.
# mcelog only supports Intel CPUs: on AMD it fails at every boot and leaves the
# system 'degraded'. The kernel reports machine checks itself, so drop it.
RUN dnf -y group install graphical-server-environment && \
    dnf -y remove mcelog && \
    dnf clean all && \
    systemctl set-default graphical.target

# The GUI group pulls in NetworkManager-config-server, whose 00-server.conf sets
# no-auto-default=*: a NIC not configured in the installer would stay down.
# Undo that so any wired NIC comes up with DHCP out of the box.
RUN printf '[main]\nno-auto-default=\n' \
      > /usr/lib/NetworkManager/conf.d/50-auto-default.conf

# Add packages and configuration for the server here, e.g.:
# RUN dnf -y install tmux && dnf clean all
# COPY files/ /

RUN bootc container lint
