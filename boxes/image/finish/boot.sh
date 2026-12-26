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

