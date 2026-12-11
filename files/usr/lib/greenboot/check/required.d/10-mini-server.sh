#!/bin/bash
# greenboot health check: a boot is good once the services needed to reach
# and use the server are running. If they aren't after an update, greenboot
# reboots, and after 3 failed boots goes back to the previous image (see the
# Containerfile). greenboot-healthcheck.service.d orders this after them.
# Missing disks and a missing network link are not checked: they are not the
# image's fault (disk-health.service reports disks).
set -u
units=(NetworkManager.service sshd.service)
[ "$(systemctl get-default)" = graphical.target ] && units+=(gdm.service)
status=0
for unit in "${units[@]}"; do
  systemctl is-active --quiet "$unit" || { echo "$unit is not running" >&2; status=1; }
done
exit $status
