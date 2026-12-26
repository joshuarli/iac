#!/bin/sh
# What only Google Cloud needs, run as root in the finished control-plane guest by usr's disk builder.
set -eu
authorized_key='@AUTHORIZED_KEY@'

fail() { printf 'finish: %s\n' "$*" >&2; exit 1; }

apk add --quiet dhcpcd partx sfdisk xfsprogs-extra

# Compute Engine's Arm machines have another serial port, NVMe disks and Google's own network card:
# https://docs.cloud.google.com/compute/docs/machine-resource
kernel=$(uname -r)
case "$(uname -m)" in
    aarch64) console=ttyAMA0 features=nvme early=nvme network=gve ;;
    *) console=ttyS0 features='scsi virtio' early='virtio_scsi virtio_net' network=virtio_net ;;
esac

