#!/bin/sh
set -ex

# this script runs as root

ANYDOMAIN="$(head -n1 "/var/www/domains.txt")"

is_dns_ready() {
  # fetch own IPv6 address
  MYIP6="$(dig -6 +short myip.opendns.com AAAA @resolver1.opendns.com)";
  DNS_AAAA="$(dig +short "$ANYDOMAIN" AAAA @8.8.8.8 | grep ':')";
  if [ -n "$DNS_AAAA" ] && [ "$DNS_AAAA" = "$MYIP6" ]; then
    echo "IPv6 address $MYIP6 matches domain $ANYDOMAIN";
    return 0;
  fi;

  # only check IPv4 if there is no IPv6 record, since certbot will always prefer IPv6 if present
  if [ -z "$DNS_AAAA" ]; then
    # can also use e.g. $(curl -s4 https://checkip.amazonaws.com)
    MYIP4="$(dig -4 +short myip.opendns.com A @resolver1.opendns.com)";
    DNS_A="$(dig +short "$ANYDOMAIN" A @8.8.8.8 | grep '\.[0-9]\+\.')";
    if [ -n "$DNS_A" ] && [ "$DNS_A" = "$MYIP4" ]; then
      echo "IPv4 address $MYIP4 matches domain $ANYDOMAIN (IPv6 not configured)";
      return 0;
    fi;
  fi;

  return 1;
}

reload_nginx() {
  rm /etc/nginx/sites-enabled/* || true;
  rm /etc/nginx/site-extras-enabled/* || true;
  cp -P /etc/nginx/sites-ready/* /etc/nginx/sites-enabled;
  cp -P /etc/nginx/site-extras-ready/* /etc/nginx/site-extras-enabled;
  nginx -t;
  nginx -s reload;
}

make_self_signed() {
  # https://letsencrypt.org/docs/certificates-for-localhost/#making-and-trusting-your-own-certificates
  rm -r /var/www/selfsigned || true;
  mkdir -p /var/www/selfsigned;

  cat >/var/www/selfsigned/root.conf <<EOF ;
[req]
distinguished_name=dn
prompt=no

[dn]
CN=$ANYDOMAIN
EOF

  cat >/var/www/selfsigned/site.conf <<EOF ;
[req]
distinguished_name=dn
prompt=no

[dn]
CN=$ANYDOMAIN
EOF

  DNSID=1;
  cat >/var/www/selfsigned/domains.ext <<EOF ;
keyUsage=digitalSignature
extendedKeyUsage=serverAuth
subjectAltName=@alternate_names

[alternate_names]
$(for DOMAIN in $(cat /var/www/domains.txt); do echo "DNS.$DNSID=$DOMAIN"; DNSID=$((DNSID+1)); done;)
EOF

  echo "Generating self-signed root CA";
  openssl req -config /var/www/selfsigned/root.conf -x509 -new -nodes -sha256 -days 1 \
    -addext basicConstraints=critical,CA:TRUE,pathlen:0 \
    -newkey rsa:4096 \
    -keyout /var/www/selfsigned/root.key -out /var/www/selfsigned/root.crt;
  echo "Generating CSR, config:";
  cat /var/www/selfsigned/site.conf;
  openssl req -config /var/www/selfsigned/site.conf -nodes -sha256 \
    -newkey rsa:2048 \
    -keyout /var/www/selfsigned/site.key -out /var/www/selfsigned/site.csr;
  echo "Self-signing certificate";
  openssl x509 -req -sha256 -days 1 \
    -in /var/www/selfsigned/site.csr -extfile /var/www/selfsigned/domains.ext \
    -CA /var/www/selfsigned/root.crt -CAkey /var/www/selfsigned/root.key -CAcreateserial \
    -out /var/www/selfsigned/site.crt;
  rm /var/www/selfsigned/*.conf /var/www/selfsigned/*.csr /var/www/selfsigned/root.key;

  cat > /etc/nginx/sites-available/ssl-keys-extra.inc <<EOF ;
# self-signed key
ssl_certificate /var/www/selfsigned/site.crt;
ssl_certificate_key /var/www/selfsigned/site.key;
EOF

  cat > /etc/nginx/sites-available/ssl-keys-wild.inc <<EOF ;
# self-signed key
ssl_certificate /var/www/selfsigned/site.crt;
ssl_certificate_key /var/www/selfsigned/site.key;
EOF

  echo "Using a self-signed certificate: /var/www/root.crt" >&2;
}

if [ "$(wc -l < /var/www/extra-domains.txt)" -gt 0 ] || ! [ -f /opt/certbot/aws.config ] && ! [ -f /etc/letsencrypt/live/extra/fullchain.pem ]; then
  set +x;
  if ! is_dns_ready; then
    if echo " $* " | grep ' --immediate ' >/dev/null; then
      echo "DNS not ready - ensure domain DNS points to this instance.";
      make_self_signed;
      reload_nginx;
      exit 1;
    fi;

    sleep 10;
    while ! is_dns_ready; do
      echo "DNS not ready - ensure domain DNS points to this instance.";
      sleep 10;
    done;
  fi;
  set -x;
fi;

echo "Requesting certificate...";

if [ "$(wc -l < /var/www/extra-domains.txt)" -gt 0 ]; then
  < "/var/www/extra-domains.txt" sed 's/[^a-zA-Z0-9.].*//' \
  | grep '.\+' \
  | sed 's/\(.*\)/-d "\1"/' \
  | xargs -x sudo -u certbot-runner /opt/certbot/bin/certbot certonly \
    --non-interactive \
    --agree-tos \
    --register-unsafely-without-email \
    --preferred-profile tlsserver \
    --keep-until-expiring \
    --cert-name extra \
    --webroot \
    -w /var/www/http;

  cat > /etc/nginx/sites-available/ssl-keys-extra.inc <<EOF ;
# certbot-generated files
ssl_certificate /etc/letsencrypt/live/extra/fullchain.pem;
ssl_certificate_key /etc/letsencrypt/live/extra/privkey.pem;
EOF
else
  rm /etc/nginx/sites-available/ssl-keys-extra.inc 2>/dev/null || true;
fi;

if [ -f /opt/certbot/aws.config ]; then
  < "/var/www/wild-domains.txt" sed 's/[^a-zA-Z0-9.*].*//' \
  | grep '.\+' \
  | sed 's/\(.*\)/-d "\1"/' \
  | xargs -x sudo -u certbot-runner AWS_CONFIG_FILE=/opt/certbot/aws.config /opt/certbot/bin/certbot certonly \
    --non-interactive \
    --agree-tos \
    --register-unsafely-without-email \
    --preferred-profile tlsserver \
    --keep-until-expiring \
    --cert-name wild \
    --dns-route53;
else
  < "/var/www/primary-domains.txt" sed 's/[^a-zA-Z0-9.].*//' \
  | grep '.\+' \
  | sed 's/\(.*\)/-d "\1"/' \
  | xargs -x sudo -u certbot-runner /opt/certbot/bin/certbot certonly \
    --non-interactive \
    --agree-tos \
    --register-unsafely-without-email \
    --preferred-profile tlsserver \
    --keep-until-expiring \
    --cert-name wild \
    --webroot \
    -w /var/www/http;
fi;

cat > /etc/nginx/sites-available/ssl-keys-wild.inc <<EOF ;
# certbot-generated files
ssl_certificate /etc/letsencrypt/live/wild/fullchain.pem;
ssl_certificate_key /etc/letsencrypt/live/wild/privkey.pem;
EOF

# Enable applications
reload_nginx;

# Remove any temporary self-signed certificate (cleanup)
rm -r /var/www/selfsigned || true;
