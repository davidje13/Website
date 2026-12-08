#!/bin/sh
set -ex

BASEDIR="$(dirname "$0")";
BACKUP_FILE="$1";

if [ -z "$BACKUP_FILE" ]; then
  set +x;
  echo "Must specify backup file (.tar.gz)" >&2;
  exit 1;
fi;

rm -rf temp-backup || true;
mkdir -p temp-backup;
tar -xzf "$1" -C temp-backup;
if ! grep 'authorization: enabled' < /etc/mongod.conf > /dev/null; then
  mongorestore temp-backup/dump;
else
  sudo cat "$BASEDIR/../env/mongo-admin-password" | mongorestore --authenticationDatabase=admin -u admin temp-backup/dump;
fi;
rm -rf temp-backup;

SERVICE_PORTS="4080 4081";
if ! echo " $* " | grep ' --nostart ' >/dev/null; then
  for PORT in $SERVICE_PORTS; do
    sudo systemctl restart "refacto$PORT.service";
  done;
fi;
