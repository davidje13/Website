#!/bin/sh
set -e

OLD_KEY="$1"
OLD_SERVER_USER="$2"
OLD_SERVER="$3"
NEW_KEY="$4"
NEW_SERVER_USER="$5"
NEW_SERVER="$6"
DOMAIN="$7"
HOSTS_BACKUP="/etc/hosts-webmigrate-original";

if [ -z "$DOMAIN" ]; then
  echo "Must specify: $0 old_key old_server_user old_server_host new_key new_server_user new_server_host domain";
  exit 1;
fi;

restore_hosts() {
  if [ -f "$HOSTS_BACKUP" ]; then
    echo "Found an old hosts backup. Restoring (password required)";
    sudo cp -fp "$HOSTS_BACKUP" /etc/hosts;
    sudo rm "$HOSTS_BACKUP";
    sudo dscacheutil -flushcache;
    sudo killall -HUP mDNSResponder;
  fi;
}

restore_hosts;

echo "Preparing new server";
ssh -Ti "$NEW_KEY" "$NEW_SERVER_USER@$NEW_SERVER" \
  'sudo apt-get update && sudo apt-get install -y git && git clone --depth=1 https://github.com/davidje13/Website.git ~/Website; cd Website && git pull; cd ..; Website/installer.sh || true; if [ -f /var/run/reboot-required ]; then sudo shutdown -r now; fi';

# Ensure old server scripts are up-to-date, make initial backup (later a second - offline - backup will be used to ensure no loss of data)
echo "Creating online backup";
ssh -Ti "$OLD_KEY" "$OLD_SERVER_USER@$OLD_SERVER" \
  'cd Website && git stash && git pull; cd ..; mkdir -p old-backups; rm backup-*-online.tar.gz backup-*-offline.tar.gz || true; mv backup-*.tar.gz old-backups || true; Website/refacto/backup.sh && cp backup-refacto-*.tar.gz backup-refacto-migrate-online.tar.gz';

# Wait for new server to be available again after reboot
echo "Waiting for new server to restart";
while ! ssh -qTi "$NEW_KEY" "$NEW_SERVER_USER@$NEW_SERVER" true; do
  sleep 1
done;

# Copy backup files
echo "Transferring online backup";
rm backup-*-online.tar.gz || true;
scp -i "$OLD_KEY" "$OLD_SERVER_USER@$OLD_SERVER:/home/$OLD_SERVER_USER/backup-refacto-migrate-online.tar.gz" backup-refacto-migrate-online.tar.gz;
scp -i "$NEW_KEY" backup-refacto-migrate-online.tar.gz "$NEW_SERVER_USER@$NEW_SERVER:/home/$NEW_SERVER_USER/backup-refacto-migrate-online.tar.gz";

# Copy secrets
echo "Copying secrets";
ssh -qTi "$OLD_KEY" "$OLD_SERVER_USER@$OLD_SERVER" \
  'sudo cat /var/www/refacto/secrets.env' \
| ssh -qTi "$NEW_KEY" "$NEW_SERVER_USER@$NEW_SERVER" \
  'cat > Website/env/refacto.env && chmod 0600 Website/env/refacto.env';

# Install additional sites
echo;
echo "Action required: Install any additional sites and their data.";
echo;
echo "ssh -i '$NEW_KEY' '$NEW_SERVER_USER@$NEW_SERVER'";
echo;
echo "Press enter to continue";
read NEXT;

# Build new server
echo "Building new server";
ssh -Ti "$NEW_KEY" "$NEW_SERVER_USER@$NEW_SERVER" \
  "REFACTO_DATA_FILE=backup-refacto-migrate-online.tar.gz NO_DNS_POLL=y Website/installer.sh '$DOMAIN'";

echo "Fetching new server details for local testing";

# Get IP of new server
TEST_NEW_IP="$(ssh -qTi "$NEW_KEY" "$NEW_SERVER_USER@$NEW_SERVER" 'dig -4 +short myip.opendns.com A @resolver1.opendns.com')";

# Get domains of new server
TEST_NEW_DOMAINS="$(ssh -qTi "$NEW_KEY" "$NEW_SERVER_USER@$NEW_SERVER" 'cat /var/www/domains.txt')";

# Get certificate of new server
ssh -qTi "$NEW_KEY" "$NEW_SERVER_USER@$NEW_SERVER" \
  'sudo cat /var/www/selfsigned/root.crt' > selfsigned-ca.crt;

# Update /etc/hosts on local machine for testing
echo "Updating /etc/hosts for testing (password required to modify hosts file)";
sudo cp -p /etc/hosts "$HOSTS_BACKUP";
{
  printf '\n\n# TEMP TESTING:\n';
  for SUBDOMAIN in $TEST_NEW_DOMAINS; do
    printf "$TEST_NEW_IP\t$SUBDOMAIN\n";
  done;
} | sudo tee -a /etc/hosts >/dev/null;
sudo dscacheutil -flushcache;
sudo killall -HUP mDNSResponder;

echo; # Manual check opportunity
echo "Action required: Add self-signed certificate (selfsigned-ca.crt) to browser, then test site locally.";
echo "  for Firefox: Settings -> Privacy & Security -> View Certificates -> Authorities -> Import. Also ensure DNS Over HTTPs is off, then restart Firefox to honour the new /etc/hosts config.";
echo "Press enter once testing is complete.";
read NEXT;

echo "Restoring /etc/hosts";
restore_hosts;

# Shut down nginx on new server so that nobody accesses/modifies the current data
echo "Shutting down new server";
ssh -Ti "$NEW_KEY" "$NEW_SERVER_USER@$NEW_SERVER" \
  'sudo systemctl disable --now nginx';

# Update DNS or elastic IP (outage begins)
echo;
echo "Action required:";
echo " 1. Remove the self-signed certificate from your browser.";
echo " 2. From these steps onwards, the outage begins:";
echo "   a. Note IPv6 address used by old server, detach it, and attach the same address to the new server.";
echo "   b. Update elastic IPv4 address to point to new server.";
echo " 3. Enter the new hostname for the old server (if unchanged, just press enter when ready to continue): ";
read UPDATED_OLD_SERVER;
if [ -n "$UPDATED_OLD_SERVER" ]; then
  # update known hosts to avoid SSL errors/warnings now that hosts have changed
  rm ~/.ssh/known_hosts.backup || true;
  mv ~/.ssh/known_hosts ~/.ssh/known_hosts.backup;
  grep -v "^$UPDATED_OLD_SERVER " < ~/.ssh/known_hosts.backup \
  | sed "s#^$OLD_SERVER #$UPDATED_OLD_SERVER #" \
  | sed "s#^$NEW_SERVER #$OLD_SERVER #" \
  > ~/.ssh/known_hosts;

  NEW_SERVER="$OLD_SERVER";
  OLD_SERVER="$UPDATED_OLD_SERVER";
fi;

echo "$(date) Outage begins";

# Shut down services (guarantee no data changes) and create offline backup
echo "Shutting down old server and creating offline backup";
ssh -Ti "$OLD_KEY" "$OLD_SERVER_USER@$OLD_SERVER" \
  'mkdir -p old-backups; rm backup-*-online.tar.gz backup-*-offline.tar.gz || true; mv backup-*.tar.gz old-backups || true; Website/refacto/backup.sh --offline && cp backup-refacto-*.tar.gz backup-refacto-migrate-offline.tar.gz';

# Copy offline backup to new server
echo "Transferring offline backup";
rm backup-*-offline.tar.gz || true;
scp -i "$OLD_KEY" "$OLD_SERVER_USER@$OLD_SERVER:/home/$OLD_SERVER_USER/backup-refacto-migrate-offline.tar.gz" backup-refacto-migrate-offline.tar.gz;
scp -i "$NEW_KEY" backup-refacto-migrate-offline.tar.gz "$NEW_SERVER_USER@$NEW_SERVER:/home/$NEW_SERVER_USER/backup-refacto-migrate-offline.tar.gz";

# Restore from offline backup + start services, request certificates (outage ends once certificates are obtained)
echo "Restoring offline backup, starting new server, and requesting certificates";
ssh -Ti "$NEW_KEY" "$NEW_SERVER_USER@$NEW_SERVER" \
  'Website/refacto/restore.sh backup-refacto-migrate-offline.tar.gz && sudo systemctl enable --now nginx && sudo Website/proxy/get-certificate.sh';

echo "$(date) Outage ends";

# Turn off nginx on old server so that any left-over keepalive connections are forced to close
echo "Turning off nginx on old server";
ssh -Ti "$OLD_KEY" "$OLD_SERVER_USER@$OLD_SERVER" \
  'sudo systemctl disable --now nginx';

rm ~/.ssh/known_hosts.backup || true;

echo;
echo "Deployment complete. The old server is still running. You may wish to download logs before terminating it.";
echo;
echo "ssh -i '$OLD_KEY' '$OLD_SERVER_USER@$OLD_SERVER'";
echo;
