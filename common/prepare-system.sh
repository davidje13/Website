#!/bin/sh
set -ex

BASEDIR="$(dirname "$0")";

. "$BASEDIR/utils.sh";

# Configure sshd

if install_config "$BASEDIR/config/keepalive.conf" /etc/ssh/sshd_config.d; then
  if sudo sshd -t; then
    sudo service sshd reload;
  else
    echo 'Keepalive config broke SSHD; reverting' >&2;
    sudo rm /etc/ssh/sshd_config.d/keepalive.conf;
  fi;
fi;

if install_config "$BASEDIR/config/post-quantum-kex.conf" /etc/ssh/sshd_config.d; then
  if sudo sshd -t; then
    sudo service sshd reload;
  else
    echo 'Post quantum key exchange config broke SSHD; reverting' >&2;
    sudo rm /etc/ssh/sshd_config.d/post-quantum-kex.conf;
  fi;
fi;

# disable unused Virtual Host SSH tunnel
# https://github.com/systemd/systemd/issues/42188
# https://github.com/systemd/systemd/issues/39640
if ! grep 'systemd.ssh_auto' < /etc/default/grub >/dev/null; then
  echo 'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX systemd.ssh_auto=no"' | sudo tee -a /etc/default/grub >/dev/null;
  sudo update-grub; # auto-updates /boot/grub/grub.cfg
fi;

# Remove conflicting packages and unused AWS services

# iptables -> nftables
# awscli & python3-awscrt = unused
# gnupg = needed to configure external apt sources, but uninstall once this is done (else it keeps running unremovable background processes)
# certbot = we install this directly with pip to get the latest version
sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=5 remove -y --autoremove \
  iptables \
  awscli \
  python3-awscrt \
  gnupg \
  certbot;

# Install required packages

sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=5 install -y \
  dnsutils \
  nftables;

# Disable extraneous home files which may leak sensitive data

echo 'set viminfo=""' | sudo tee /etc/vim/vimrc.local >/dev/null;
echo 'export LESSHISTFILE=-' | sudo tee /etc/profile.d/lockdown.sh >/dev/null;
rm "$HOME/.viminfo" "$HOME/.lesshst" || true;

# Disable unused local DNS fallbacks

install_config "$BASEDIR/config/60-disable-local-resolve.conf" /etc/systemd/resolved.conf.d || true;

# Configure system

install_config "$BASEDIR/config/21auto-upgrades-local" /etc/apt/apt.conf.d || true;
install_config "$BASEDIR/config/51unattended-upgrades-local" /etc/apt/apt.conf.d || true;
# OS defaults defined in /etc/sysctl.d/50-default.conf
install_config "$BASEDIR/config/51-swappiness.conf" /etc/sysctl.d || true;
install_config "$BASEDIR/config/51-hardening.conf" /etc/sysctl.d || true;
sudo sysctl --system;

install_config "$BASEDIR/config/nftables.conf" /etc 0744 || true;
sudo systemctl enable nftables;
sudo systemctl restart nftables;

# limit journal growth
install_config "$BASEDIR/config/50-limit-journal.conf" /etc/systemd/journald.conf.d || true;

# configure zram
# zswap is not available on this base image (`grep -i zswap "/boot/config-$(uname -r)"` shows '# CONFIG_ZSWAP is not set'), so we use zram with no disk swap instead (a-la Fedora):
install_config "$BASEDIR/config/99-zram.conf" /etc/modules-load.d || true;
install_config "$BASEDIR/config/99-zram-params.conf" /etc/modprobe.d || true;
if install_config "$BASEDIR/config/99-zram.rules" /etc/udev/rules.d; then
  echo '/dev/zram0 none swap defaults,discard,pri=100,x-systemd.makefs 0 0' | sudo tee -a /etc/fstab >/dev/null;
fi;

# configure zram for current boot:
if ! [ -e /dev/zram0 ]; then
  sudo modprobe zram num_devices=1;
  sudo zramctl /dev/zram0 --algorithm zstd --size 1G; # we cannot set algorithm parameters (zramctl is too old); in the future we could add '--algorithm-params level=2' for improved speed with minimal loss of compression (also need to update 99-zram.rules)
  echo '512M' | sudo tee /sys/block/zram0/mem_limit >/dev/null;
  sudo mkswap -U clear /dev/zram0;
  sudo swapon --discard --priority 100 /dev/zram0;
fi;
