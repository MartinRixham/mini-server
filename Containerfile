FROM quay.io/almalinuxorg/almalinux-bootc:10

# Add packages and configuration for the server here, e.g.:
# RUN dnf -y install tmux && dnf clean all
# COPY files/ /

RUN bootc container lint
