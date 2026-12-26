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

# Compute Engine shows what is written to its serial console, and its import rejects `quiet`.
sed -i -e '/^GRUB_CMDLINE_LINUX_DEFAULT=/s/ quiet\b//' /etc/default/grub
grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=.*console='"$console" /etc/default/grub ||
    sed -i -e "/^GRUB_CMDLINE_LINUX_DEFAULT=/s/\"\$/ console=$console,115200\"/" /etc/default/grub
grub-mkconfig -o /boot/grub/grub.cfg
grep -q "^[[:space:]]*linux.*console=$console" /boot/grub/grub.cfg || fail 'the boot menu has no serial console'
! grep -q '^[[:space:]]*linux.* quiet' /boot/grub/grub.cfg || fail 'the boot menu is quiet'
grep -q "^$console:.*getty" /etc/inittab || fail "there is no login on $console"

for feature in $features; do
    grep -q "^features=.*\b$feature\b" /etc/mkinitfs/mkinitfs.conf ||
        sed -i -e "s/^features=\"/&$feature /" /etc/mkinitfs/mkinitfs.conf
done
mkinitfs "$kernel"
for driver in $early; do
    gzip -dc /boot/initramfs-stable | cpio -t 2>/dev/null | grep -q "/$driver\.ko" ||
        grep -q "/$driver\.ko" "/lib/modules/$kernel/modules.builtin" ||
        fail "the initramfs has no $driver"
done
grep -q "/$network\.ko" "/lib/modules/$kernel/modules.dep" "/lib/modules/$kernel/modules.builtin" || fail "there is no driver $network"

printf 'auto lo\niface lo inet loopback\niface lo inet6 loopback\n' > /etc/network/interfaces
# Compute Engine hands out a /128 by DHCPv6 and only the route by router advertisement, so an address is asked for
# whatever the advertisement's flags say.
printf '\nallowinterfaces eth*\nnoipv4ll\nia_na\n' >> /etc/dhcpcd.conf
# dhcpcd applies the DHCP MTU to IPv4 routes alone. Google's network drops larger IPv6 packets too.
cat > /etc/dhcpcd.exit-hook <<'HOOK'
[ -z "${new_interface_mtu:-}" ] || ip link set dev "$interface" mtu "$new_interface_mtu"
HOOK
rc-update --quiet add dhcpcd default

# pool.ntp.org has no IPv6 addresses. Google's server smears leap seconds and must not be mixed with others.
sed -i -e 's/^pool pool\.ntp\.org iburst$/server 169.254.169.254 iburst/' /etc/chrony/chrony.conf
grep -q '^server 169\.254\.169\.254 ' /etc/chrony/chrony.conf || fail 'chrony.conf names no pool to replace'

cat > /etc/init.d/grow-root <<'SERVICE'
#!/sbin/openrc-run

description="Grow the root filesystem to the end of its disk"

depend() {
	need localmount
	keyword -docker -lxc
}

start() {
	ebegin "Growing the root filesystem"
	grow
	eend $?
}

grow() {
	local part number disk free
	part=$(awk '$2 == "/" { device = $1 } END { sub("^/dev/", "", device); print device }' /proc/mounts)
	number=$(cat "/sys/class/block/$part/partition") || return 1
	disk=$(basename "$(dirname "$(readlink -f "/sys/class/block/$part")")")
	free=$(($(cat "/sys/class/block/$disk/size") - $(cat "/sys/class/block/$part/start") - $(cat "/sys/class/block/$part/size")))
	# Alignment and the second partition table leave less than 2 MiB behind a partition that is already grown.
	if [ "$free" -gt 4096 ]; then
		echo ', +' | sfdisk --quiet --no-reread --no-tell-kernel -N "$number" "/dev/$disk" || return 1
		partx --update --nr "$number" "/dev/$disk" || return 1
	fi
	xfs_growfs -d / >/dev/null
}
SERVICE
chmod 755 /etc/init.d/grow-root
rc-update --quiet add grow-root boot

printf 'boxes\n' > /etc/hostname
sed -i -e '/^127\.0\.0\.1[[:space:]]/d' /etc/hosts
printf '127.0.0.1 localhost.localdomain localhost boxes\n' >> /etc/hosts

mkdir -p /var/lib/boxes
chattr +i /var/lib/boxes
printf 'LABEL=boxes-data\t/var/lib/boxes\txfs\tnofail,noatime\t0 0\n' >> /etc/fstab

install -d -m 700 -o josh -g josh /home/josh/.ssh
printf '%s\n' "$authorized_key" > /home/josh/.ssh/authorized_keys
chown josh:josh /home/josh/.ssh/authorized_keys
chmod 600 /home/josh/.ssh/authorized_keys
