#!/bin/sh
# What only a leased machine at AWS, Azure or Google needs, run as root in the finished server guest by usr's disk builder.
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

# Azure's cards: its own, and those that it passes through.
for driver in hv_netvsc mana mlx5_core hv_utils; do
    grep -q "/$driver\.ko" "/lib/modules/$(uname -r)/modules.dep" || fail "there is no driver $driver"
done
printf 'kernel/drivers/%s\n' 'hv/hv_vmbus.ko*' 'pci/controller/pci-hyperv.ko*' 'net/hyperv/hv_netvsc.ko*' > /etc/mkinitfs/features.d/hyperv.modules

# AWS has the console on ttyS0 for both architectures. Azure, Google and QEMU have another for ARM64, which is used where there is no ttyS0.
kernel=$(uname -r)
features='nvme ena hyperv' early='nvme ena hv_vmbus pci-hyperv hv_storvsc hv_netvsc sd_mod' network=ena
case "$(uname -m)" in
    aarch64) console=ttyAMA0 ;;
    *) console=ttyS0 ;;
esac

# A volume at AWS can take longer than the kernel waits, and a request that fails shuts the filesystem down:
# https://docs.aws.amazon.com/ebs/latest/userguide/nvme-ebs-volumes.html
sed -i -e '/^GRUB_CMDLINE_LINUX_DEFAULT=/s/"$/ nvme_core.io_timeout=4294967295 console=ttyS0,115200"/' /etc/default/grub

