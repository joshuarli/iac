#!/bin/sh
# Put what only a test needs on a worker's disk that is mounted at $1.
set -eu
share=$(dirname "$0")
mkdir -p "$1/var/lib/pretend"
install -m 755 "$share/tailscale" "$1/usr/bin/tailscale"
install -m 755 "$share/tailscaled" "$1/usr/sbin/tailscaled"
install -m 755 "$share/hook" "$1/etc/worker/drain.d/pretended"
install -m 755 "$share/network" "$1/etc/init.d/pretend"
# QEMU has neither Azure's cards nor the clock of its host, so another card and QEMU's own clock stand for them.
sed -i -e 's/^const PASSED = .*/const PASSED = rx"^e1000e$"/' -e 's/^const HOST_CLOCK = .*/const HOST_CLOCK = "KVM virtual PTP"/' "$1/opt/worker/worker.xsh"
grep -q '^const PASSED = rx"^e1000e' "$1/opt/worker/worker.xsh"
grep -q '^const HOST_CLOCK = "KVM' "$1/opt/worker/worker.xsh"
ln -s /etc/init.d/pretend "$1/etc/runlevels/boot/pretend"
# At AWS one network card leads to both the internet and the link-local addresses. Here the first one may not claim the latter.
printf 'interface eth0\nnoipv4ll\n' >> "$1/etc/dhcpcd.conf"
