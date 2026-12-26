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
