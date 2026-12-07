#!/bin/sh
set -ex

BASEDIR="$(dirname "$0")";
DOMAIN="$1";

. "$BASEDIR/common/utils.sh";

# Stop previous deploy if still ongoing
kill_process_by_name_fragment 'get-certificate.sh';

# Fix some cloud-init issues before the first restart

if [ -f /etc/netplan/50-cloud-init.yaml ]; then
  # Fix permissions warning due to old version of cloud-init on Debian
  # https://github.com/canonical/cloud-init/issues/6405
  sudo chmod 0600 /etc/netplan/50-cloud-init.yaml;
fi;

if ! [ -f /etc/cloud/cloud-init.disabled ]; then
  # Disable cloud-init for subsequent boots
  # Fix issue where all SSH host keys are regenerated on restart when metadata endpoint is disabled
  # similar to https://github.com/canonical/cloud-init/issues/6270
  sudo touch /etc/cloud/cloud-init.disabled;
fi;

# Update packages

set_node_version 26;
set_nginx_repo;
# warning: do not upgrade mongodb by more than one revision at a time
# specifically: make sure that the following command result is correct before updating:
# sudo cat env/mongo-admin-password | mongosh admin -u admin --eval 'db.adminCommand({getParameter:1,featureCompatibilityVersion:1})'
# change with:
# sudo cat env/mongo-admin-password | mongosh admin -u admin --eval 'db.adminCommand({setFeatureCompatibilityVersion:"8.3",confirm:true})'
set_mongodb_version '9.0' '9';
sudo apt-get -o DPkg::Lock::Timeout=5 update;
sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=5 dist-upgrade -y;

if ! systemctl status tmp.mount 2>/dev/null | grep 'Loaded: masked' >/dev/null; then
  # do not use RAM disk for /tmp - the server does not have enough
  sudo systemctl mask tmp.mount;
  sudo touch /var/run/reboot-required;
fi;

if [ -f /var/run/reboot-required ]; then
  set +x;
  echo;
  echo;
  echo "Restart required. Restart now then re-run this script.";
  echo "sudo shutdown -r now";
  exit 1;
fi;

# Check inputs

if [ -z "$DOMAIN" ]; then
  set +x;
  echo "Must specify domain! (e.g. 'davidje13.com')" >&2;
  exit 1;
fi;

# Prevent certbot trying to renew certificates while we're installing
sudo systemctl disable --now certbot.timer || true;

# Configure system

"$BASEDIR/common/prepare-system.sh";
sudo rm -f /etc/nginx/sites-ready/* || true;
sudo rm -f /etc/nginx/site-extras-ready/* || true;
DOMAIN="$DOMAIN" "$BASEDIR/proxy/installer.sh";

# Install monitor
"$BASEDIR/monitor/installer.sh";

# Install applications

DOMAIN="$DOMAIN" "$BASEDIR/www/installer.sh";
DOMAIN="$DOMAIN" "$BASEDIR/assets/installer.sh";
DOMAIN="$DOMAIN" "$BASEDIR/web-listener/installer.sh";
DOMAIN="$DOMAIN" "$BASEDIR/refacto/installer.sh";
if [ -d "$HOME/additional-sites" ]; then
  for APP in $(ls "$HOME/additional-sites"); do
    echo "Installing additional site ~/additional-sites/$APP...";
    DOMAIN="$DOMAIN" "$HOME/additional-sites/$APP/installer.sh";
  done;
fi;

# Request SSL certificate

for DOMAIN in $(grep -h 'server_name' /etc/nginx/sites-ready/* | sed -e 's/server_name//' -e 's/;//g'); do
  echo "$DOMAIN";
done | grep -v '^\.' | sort | uniq | sudo tee "/var/www/domains.txt" > /dev/null;

{
  echo "$DOMAIN";
  echo "*.$DOMAIN";
} | sudo tee "/var/www/wild-domains.txt" > /dev/null;

grep "$DOMAIN" < /var/www/domains.txt | sudo tee "/var/www/primary-domains.txt" > /dev/null;
grep -v "$DOMAIN" < /var/www/domains.txt | sudo tee "/var/www/extra-domains.txt" > /dev/null;

# start auto-update mechanisms
sudo systemctl daemon-reload;
sudo systemctl start assets-updater.timer || true;
sudo systemctl start web-listener-updater.timer || true;
sudo systemctl start refacto-updater.timer || true;

# prevent GPG Agent running in background all the time; gpg is only needed when setting up new repositories
if which gpg >/dev/null; then
  sudo apt-get -o DPkg::Lock::Timeout=5 remove -y --autoremove gpg;
fi;

if sudo "$BASEDIR/proxy/get-certificate.sh" --immediate; then
  sudo systemctl start certbot.timer || true;
  set +x;
  echo;
  echo;
  echo "Done.";
elif [ -z "$NO_DNS_POLL" ]; then
  sudo systemctl start certbot.timer || true;
  set +x;
  echo;
  echo;
  printf "Poll until DNS is ready? [y/N]: ";
  read POLL;
  echo;
  if [ "$POLL" = "y" ]; then
    set -x;
    nohup sudo "$BASEDIR/proxy/get-certificate.sh" </dev/null >"$HOME/get-certificate.log" 2>&1 &
    set +x;
    echo "Created background task waiting for $DOMAIN DNS to point to this instance (see ~/get-certificate.log)";
  else
    echo "Not polling. Polling can be started later by re-running this script, or running:"
    echo "sudo $BASEDIR/proxy/get-certificate.sh";
  fi;
fi;

# thanks,
# https://gist.github.com/nrollr/9a39bb636a820fb97eec2ed85e473d38
# https://bjornjohansen.no/redirect-to-https-with-nginx
# http://tumblr.intranation.com/post/766288369/using-nginx-reverse-proxy
# https://certbot.eff.org/
# https://letsencrypt.org/docs/profiles/#tlsserver
# https://certbot-dns-route53.readthedocs.io/en/stable/index.html
# https://letsencrypt.org/docs/challenge-types/#dns-01-challenge
# https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/specifying-conditions-route53.html
# https://help.ubuntu.com/lts/serverguide/automatic-updates.html
# https://github.com/mvo5/unattended-upgrades
# https://cloud-images.ubuntu.com/locator/ec2/
# https://gist.github.com/alonisser/a2c19f5362c2091ac1e7
# https://www.freedesktop.org/software/systemd/man/systemd.service.html
# https://github.com/nodesource/distributions#manual-installation
# https://www.belle-aurore.com/mike/ubuntu-upgrade-woes/removing-canonicals-ubuntu-advantage-ssh-login-spam/
# https://wiki.archlinux.org/title/Simple_stateful_firewall
# https://www.linode.com/docs/guides/how-to-use-nftables/
# https://wiki.nftables.org/wiki-nftables/index.php/Scripting
# https://wiki.archlinux.org/title/nftables
# https://wiki.nftables.org/wiki-nftables/index.php/Quick_reference-nftables_in_10_minutes
# https://wiki.debian.org/nftables
# https://www.nginx.com/blog/rate-limiting-nginx/
# https://www.nginx.com/blog/avoiding-top-10-nginx-configuration-mistakes/
# https://github.com/Skyedra/UnspamifyUbuntu
# https://wiki.debian.org/ZRam
# https://wiki.archlinux.org/title/Zram
# https://docs.kernel.org/admin-guide/blockdev/zram.html
# https://chrisdown.name/2026/03/24/zswap-vs-zram-when-to-use-what.html#zram-on-fedora
