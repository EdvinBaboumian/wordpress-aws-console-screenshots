#!/bin/bash
set -euo pipefail
# Tracing is enabled selectively below — NOT globally — since -x would echo
# the DB password to /var/log/user-data.log and the EC2 console output.

exec > >(tee /var/log/user-data.log | logger -t user-data -s 2>/dev/console) 2>&1
export DEBIAN_FRONTEND=noninteractive

# ============================================================
# CONFIGURATION — edit these before launch
# ============================================================
AWS_REGION="eu-north-1" #<-- your AWS region
DB_NAME="my-project-1-db" #<-- your RDS database name
DB_HOST="my-project-1-db.cbimqqm4oa0x.eu-north-1.rds.amazonaws.com"  #<-- your RDS endpoint
DB_PORT="3306" #<-- your RDS DB port

# SELF-MANAGED RDS CREDENTIALS
DB_USER="admin"    #<-- enter your RDS master/db username here
DB_PASSWORD="12345678" #<-- enter your RDS password here

EFS_ID="fs-0f80c9342a6443382"                     # <-- your EFS filesystem ID
EFS_MOUNT_TARGET="${EFS_ID}.efs.${AWS_REGION}.amazonaws.com"
# ============================================================
# NOTE: Security groups must allow:
#   - this instance -> RDS on port 3306
#   - this instance -> EFS mount targets on port 2049
# ============================================================

set -x   # safe to trace from here — nothing sensitive yet

# ---------------------------
# 1. Determine public IP for the Nginx server_name (best-effort)
# ---------------------------
TOKEN=$(curl -s -S -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
SITE_DOMAIN=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4 || true)
[ -z "$SITE_DOMAIN" ] && SITE_DOMAIN="_"

# ---------------------------
# 2. System updates & base packages (nfs-common added for EFS)
# ---------------------------
apt-get update -y
apt-get upgrade -y
apt-get install -y nginx mysql-client-core wget unzip curl jq software-properties-common nfs-common

# ---------------------------
# 3. Install PHP-FPM + extensions
# ---------------------------
apt-get install -y \
  php-cli php-fpm php-mysql php-curl php-gd php-mbstring php-xml php-soap php-intl php-zip

PHP_FPM_SERVICE=$(systemctl list-unit-files | grep -oE '^php[0-9.]*-fpm\.service' | head -n 1)
if [ -z "$PHP_FPM_SERVICE" ]; then
  echo "ERROR: could not detect a php-fpm systemd service — aborting."
  exit 1
fi
systemctl enable "$PHP_FPM_SERVICE"
systemctl start "$PHP_FPM_SERVICE"

PHP_FPM_SOCK=""
for i in $(seq 1 10); do
  PHP_FPM_SOCK=$(find /run/php -name "php*-fpm.sock" 2>/dev/null | head -n 1)
  [ -n "$PHP_FPM_SOCK" ] && break
  sleep 1
done
if [ -z "$PHP_FPM_SOCK" ]; then
  echo "ERROR: PHP-FPM socket not found under /run/php — aborting."
  exit 1
fi

# ---------------------------
# 4. Mount EFS for shared wp-content
#    Mounted first to a neutral path (/mnt/efs), then bind-mounted into
#    wp-content later — this ordering avoids fighting with the WordPress
#    extraction step below.
# ---------------------------
mkdir -p /mnt/efs

# Wait for the EFS mount target to be reachable (it can take a minute after
# the filesystem/mount target is first created).
for i in $(seq 1 30); do
  if getent hosts "${EFS_MOUNT_TARGET}" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

mount -t nfs4 -o nfsvers=4.1,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2,noresvport \
  "${EFS_MOUNT_TARGET}:/" /mnt/efs

# Persist across reboots (idempotent — only add if not already present)
grep -q "${EFS_MOUNT_TARGET}:/ /mnt/efs" /etc/fstab || \
  echo "${EFS_MOUNT_TARGET}:/ /mnt/efs nfs4 nfsvers=4.1,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2,noresvport,_netdev 0 0" >> /etc/fstab

# ---------------------------
# 5. Install WordPress CORE files locally (NOT shared)
#    Idempotent: skip if already installed on this instance.
# ---------------------------
if [ ! -f /var/www/html/wp-load.php ]; then
  rm -rf /tmp/wordpress /tmp/latest.tar.gz
  cd /tmp
  wget -q https://wordpress.org/latest.tar.gz
  tar -xzf latest.tar.gz
  mkdir -p /var/www/html
  cp -r /tmp/wordpress/* /var/www/html/
  rm -rf /tmp/wordpress /tmp/latest.tar.gz
fi

# ---------------------------
# 6. Point wp-content at EFS
#    - If EFS is empty (first instance ever), seed it from the freshly
#      downloaded wp-content so plugins/themes/uploads dir structure exists.
#    - Then remove the local wp-content and bind-mount EFS in its place.
# ---------------------------
if [ -z "$(ls -A /mnt/efs 2>/dev/null)" ]; then
  echo "EFS is empty — seeding it from the local wp-content (first instance)."
  cp -r /var/www/html/wp-content/* /mnt/efs/
fi

rm -rf /var/www/html/wp-content
mkdir -p /var/www/html/wp-content
mount --bind /mnt/efs /var/www/html/wp-content

grep -q "/mnt/efs /var/www/html/wp-content" /etc/fstab || \
  echo "/mnt/efs /var/www/html/wp-content none bind,_netdev 0 0" >> /etc/fstab

# ---------------------------
# 7. Configure wp-config.php (skip if already configured — idempotency)
# ---------------------------
cd /var/www/html
if [ ! -f wp-config.php ]; then
  cp wp-config-sample.php wp-config.php

  sed -i "s/database_name_here/${DB_NAME}/" wp-config.php
  sed -i "s/username_here/${DB_USER}/" wp-config.php
  sed -i "s/localhost/${DB_HOST}:${DB_PORT}/" wp-config.php

  # Password injected via PHP env var — avoids sed breaking on special
  # characters and avoids the value appearing as a literal argument anywhere.
  set +x
  export DB_PASSWORD
  php -r "
  \$c = file_get_contents('wp-config.php');
  \$c = str_replace('password_here', getenv('DB_PASSWORD'), \$c);
  file_put_contents('wp-config.php', \$c);
  "
  set -x

  # IMPORTANT: auth salts must be IDENTICAL across every instance sharing
  # this site, or logins/sessions break when users hit a different server.
  # Fetch once and reuse — store the salt block on EFS so every instance
  # after the first pulls the SAME salts instead of generating fresh ones.
  if [ ! -f /mnt/efs/.wp-salts ]; then
    curl -s https://api.wordpress.org/secret-key/1.1/salt/ > /mnt/efs/.wp-salts
  fi
  php -r "
  \$content = file_get_contents('wp-config.php');
  \$content = preg_replace(
    '/define\(\s*\x27AUTH_KEY\x27.*?NONCE_SALT\x27,\s*\x27put your unique phrase here\x27\s*\);/s',
    trim(file_get_contents('/mnt/efs/.wp-salts')),
    \$content
  );
  file_put_contents('wp-config.php', \$content);
  "
fi

# ---------------------------
# 8. Auto-create database on RDS (sensitive — tracing off; idempotent by nature)
# ---------------------------
set +ex
MYSQL_PWD="${DB_PASSWORD}" mysql -h "${DB_HOST}" -P "${DB_PORT}" -u "${DB_USER}" \
  -e "CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;" 2>/dev/null
if [ $? -ne 0 ]; then
  echo "WARNING: Could not auto-create DB — check RDS Security Group rules for inbound ${DB_PORT}."
fi
set -ex

# ---------------------------
# 9. File permissions
# ---------------------------
chown -R www-data:www-data /var/www/html
find /var/www/html -type d -exec chmod 755 {} \;
find /var/www/html -type f -exec chmod 644 {} \;

# ---------------------------
# 10. Configure Nginx
# ---------------------------
cat > /etc/nginx/sites-available/wordpress <<NGINX_EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${SITE_DOMAIN};
    root /var/www/html;
    index index.php index.html index.htm;

    client_max_body_size 64M;

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass unix:${PHP_FPM_SOCK};
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_read_timeout 300;
    }

    location ~* \.(jpg|jpeg|png|gif|ico|css|js|woff|woff2|svg)\$ {
        expires max;
        log_not_found off;
    }

    location ~ /\.ht {
        deny all;
    }

    location = /favicon.ico { log_not_found off; access_log off; }
    location = /robots.txt  { allow all; log_not_found off; access_log off; }
}
NGINX_EOF

rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/wordpress /etc/nginx/sites-enabled/wordpress

nginx -t
systemctl restart nginx
systemctl enable nginx
systemctl restart "$PHP_FPM_SERVICE"

echo "=== WordPress deployment finished (PHP-FPM: ${PHP_FPM_SERVICE}, socket: ${PHP_FPM_SOCK}, EFS: ${EFS_ID}, server_name: ${SITE_DOMAIN}) ==="
