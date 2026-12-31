# The metadata, name, address and time services of the providers stay on the machine's own network when everything else goes through an exit node.
# Tailscale's own rules begin at 5210.
cat > /etc/network/interfaces <<'INTERFACES'
auto lo
iface lo inet loopback
    up ip rule add to 169.254.0.0/16 priority 5000 table main
    up ip rule add to 168.63.129.16/32 priority 5000 table main
iface lo inet6 loopback
    up ip -6 rule add to fd00:ec2::/32 priority 5000 table main
INTERFACES
printf '\nallowinterfaces eth*\nia_na\n' >> /etc/dhcpcd.conf
# Nearly everything that a worker talks to is behind AWS's internet gateway, which takes no packets above 1500 bytes. Google's network takes no
# larger ones than it says by DHCP, and dhcpcd applies that to IPv4 routes alone:
# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/network_mtu.html and https://docs.cloud.google.com/vpc/docs/mtu
cat > /etc/dhcpcd.exit-hook <<'HOOK'
mtu=${new_interface_mtu:-$(cat "/sys/class/net/$interface/mtu")}
[ "$mtu" -le 1500 ] || mtu=1500
ip link set dev "$interface" mtu "$mtu"
HOOK
rc-update --quiet add dhcpcd default

# Only the provider's own server answers, and all of them smear leap seconds alike:
# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configure-ec2-ntp.html and https://developers.google.com/time/smear
sed -i -e 's/^pool pool\.ntp\.org iburst$/server fd00:ec2::123 prefer iburst minpoll 4 maxpoll 4\nserver 169.254.169.123 iburst minpoll 4 maxpoll 4\nserver 169.254.169.254 iburst/' /etc/chrony/chrony.conf
grep -q '^server fd00:ec2::123 ' /etc/chrony/chrony.conf || fail 'chrony.conf names no pool to replace'

# `worker device` writes there which clock Azure's host has. mdev reads the first rules first, and goes on after those with a dash.
printf 'confdir /run/chrony-host\n' >> /etc/chrony/chrony.conf
# Alpine's chronyd filters its own system calls, and the filter kills it when it reads such a clock. Another machine keeps the filter.
printf '%s\n' '[ ! -e /run/chrony-host/clock.conf ] || command_args="-F 0"' >> /etc/conf.d/chronyd
printf '%s\n' '-SUBSYSTEM=net;.* root:root 600 @/usr/local/bin/worker device' '-ptp[0-9]+ root:root 600 @/usr/local/bin/worker device' | cat - /etc/mdev.conf > /etc/mdev.conf.new
mv /etc/mdev.conf.new /etc/mdev.conf

# usr's settings turn GitHub's HTTPS addresses into SSH ones, and a worker holds no key. Git takes the first of two equal rules, and reads this one first.
cat > /etc/gitconfig <<'GIT'
[url "https://github.com/"]
	insteadOf = https://github.com/
GIT

# Rust links procedural macros with -lgcc_s, and of Alpine's packages only gcc has the file by that name.
[ -e /usr/lib/libgcc_s.so ] || ln -s libgcc_s.so.1 /usr/lib/libgcc_s.so
# LLVM's own tools, by the names that the build scripts of C libraries look for.
for tool in ar ranlib nm strip objcopy; do ln -sf "/usr/bin/llvm-$tool" "/usr/local/bin/$tool"; done
ln -sf /usr/bin/clang /usr/local/bin/cc
ln -sf /usr/bin/clang++ /usr/local/bin/c++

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
