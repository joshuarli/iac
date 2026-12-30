#!/bin/sh
# What only a leased machine at AWS or Google needs, run as root in the finished server guest by usr's disk builder.
set -eu

fail() { printf 'finish: %s\n' "$*" >&2; exit 1; }

# A virtual machine loads no firmware and no microcode, and usr installs a lot of both for real ones.
firmware=$(grep -E '^(linux-firmware|(amd|intel)-ucode)' /etc/apk/world | grep -v '^linux-firmware-none' || :)
# Kache runs rustc with jemalloc, without which musl's allocator makes large builds several times slower.
apk add --quiet dhcpcd partx sfdisk xfsprogs-extra nftables mdadm linux-firmware-none jemalloc
# shellcheck disable=SC2086 # one word for each package
[ -z "$firmware" ] || apk del --quiet $firmware

# Google's network card for ARM64, which boot.sh does not look for in this image.
grep -q '/gve\.ko' "/lib/modules/$(uname -r)/modules.dep" || fail 'there is no driver gve'

# AWS has the console on ttyS0 for both architectures. Google and QEMU have another for ARM64, which is used where there is no ttyS0.
kernel=$(uname -r)
features='nvme ena' early='nvme ena' network=ena
case "$(uname -m)" in
    aarch64) console=ttyAMA0 ;;
    *) console=ttyS0 ;;
esac

# A volume at AWS can take longer than the kernel waits, and a request that fails shuts the filesystem down:
# https://docs.aws.amazon.com/ebs/latest/userguide/nvme-ebs-volumes.html
sed -i -e '/^GRUB_CMDLINE_LINUX_DEFAULT=/s/"$/ nvme_core.io_timeout=4294967295 console=ttyS0,115200"/' /etc/default/grub

