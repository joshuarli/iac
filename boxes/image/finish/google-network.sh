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

