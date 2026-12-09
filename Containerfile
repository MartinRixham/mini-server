FROM quay.io/almalinuxorg/almalinux-bootc:10

# "Server with GUI": the same package selection as the AlmaLinux installer
# option, baked into the image (a bootc install copies the image as-is, so
# software can't be picked in the installer). Boot to the graphical login.
RUN dnf -y group install graphical-server-environment && \
    dnf clean all && \
    systemctl set-default graphical.target

# Add packages and configuration for the server here, e.g.:
# RUN dnf -y install tmux && dnf clean all
# COPY files/ /

RUN bootc container lint
