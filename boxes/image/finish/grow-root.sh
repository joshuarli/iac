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

