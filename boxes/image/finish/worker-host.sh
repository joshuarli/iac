# The metadata, name and time services of AWS stay on the machine's own network when everything else goes through an exit node.
# Tailscale's own rules begin at 5210.
cat > /etc/network/interfaces <<'INTERFACES'
auto lo
iface lo inet loopback
    up ip rule add to 169.254.0.0/16 priority 5000 table main
iface lo inet6 loopback
    up ip -6 rule add to fd00:ec2::/32 priority 5000 table main
INTERFACES
printf '\nallowinterfaces eth*\nia_na\n' >> /etc/dhcpcd.conf
# Nearly everything that a worker talks to is behind the internet gateway, which takes no larger packets:
# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/network_mtu.html
cat > /etc/dhcpcd.exit-hook <<'HOOK'
ip link set dev "$interface" mtu 1500
HOOK
rc-update --quiet add dhcpcd default

# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configure-ec2-ntp.html
sed -i -e 's/^pool pool\.ntp\.org iburst$/server fd00:ec2::123 prefer iburst minpoll 4 maxpoll 4\nserver 169.254.169.123 iburst minpoll 4 maxpoll 4/' /etc/chrony/chrony.conf
grep -q '^server fd00:ec2::123 ' /etc/chrony/chrony.conf || fail 'chrony.conf names no pool to replace'

# One worker builds for one campaign, so all of its memory but this is for jobs. Without the launcher nothing could enter
# the tree, and agent-admit starts jobs without a budget only where there is none.
if [ -x /usr/local/bin/smolrunners-launcher ]; then
    printf 'experimental_memory_reserved=448M\n' >> /etc/conf.d/experimental-cgroup
else
    rc-update --quiet --all del experimental-cgroup
fi

grep -q '^Include /etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config || fail 'sshd does not read /etc/ssh/sshd_config.d'
rc-update --quiet add nftables boot
mkdir -p /etc/worker/drain.d /var/lib/worker
