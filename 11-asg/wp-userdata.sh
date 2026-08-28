#!/bin/bash
set -euo pipefail
# Tracing is enabled selectively below — NOT globally — since -x would echo
# the DB password to /var/log/user-data.log and the EC2 console output.

exec > >(tee /var/log/user-data.log | logger -t user-data -s 2>/dev/console) 2>&1
export DEBIAN_FRONTEND=noninteractive

# ============================================================
# CONFIGURATION — edit these before launch
# ============================================================
AWS_REGION="eu-north-1"
DB_NAME="my-project-1-db"
DB_HOST="my-project-1-db.cbimqqm4oa0x.eu-north-1.rds.amazonaws.com"
DB_PORT="3306"

# SELF-MANAGED RDS CREDENTIALS
DB_USER="admin"
DB_PASSWORD="12345678"

EFS_ID="fs-0f80c9342a6443382"
EFS_MOUNT_TARGET="${EFS_ID}.efs.${AWS_REGION}.amazonaws.com"
# ============================================================

set -x   # Safe to trace from here — nothing sensitive yet

# ---------------------------
# 1. System updates & base packages
# ---------------------------
apt-get update -y
apt-get upgrade -y
apt-get install -y nginx mysql-client-core wget unzip curl jq software-properties-common nfs-common

# ---------------------------
# 2. Install PHP-FPM + extensions & detect socket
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
  PHP_FPM_SOCK=$(find /run/php -name "php*-fpm.sock" ! -type l 2>/dev/null | head -n 1)
  [ -n "$PHP_FPM_SOCK" ] && break
  sleep 1
done
if [ -z "$PHP_FPM_SOCK" ]; then
  echo "ERROR: PHP-FPM socket not found under /run/php — aborting."
  exit 1
fi

# ---------------------------
# 3. Mount EFS for shared wp-content
# ---------------------------
mkdir -p /mnt/efs

for i in $(seq 1 30); do
  if getent hosts "${EFS_MOUNT_TARGET}" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

mount -t nfs4 -o nfsvers=4.1,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2,noresvport \
  "${EFS_MOUNT_TARGET}:/" /mnt/efs

grep -q "${EFS_MOUNT_TARGET}:/ /mnt/efs" /etc/fstab || \
  echo "${EFS_MOUNT_TARGET}:/ /mnt/efs nfs4 nfsvers=4.1,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2,noresvport,_netdev 0 0" >> /etc/fstab

# ---------------------------
# 4. Install WordPress CORE files locally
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
# 5. Point wp-content at EFS
# ---------------------------
if [ -z "$(ls -A /mnt/efs 2>/dev/null)" ]; then
  echo "EFS is empty — seeding it from local wp-content."
  cp -r /var/www/html/wp-content/* /mnt/efs/
fi

rm -rf /var/www/html/wp-content
mkdir -p /var/www/html/wp-content
mount --bind /mnt/efs /var/www/html/wp-content

grep -q "/mnt/efs /var/www/html/wp-content" /etc/fstab || \
  echo "/mnt/efs /var/www/html/wp-content none bind,_netdev 0 0" >> /etc/fstab

# ---------------------------
# 6. Configure wp-config.php
# ---------------------------
cd /var/www/html
if [ ! -f wp-config.php ]; then
  cp wp-config-sample.php wp-config.php

  sed -i "s/database_name_here/${DB_NAME}/" wp-config.php
  sed -i "s/username_here/${DB_USER}/" wp-config.php
  sed -i "s/localhost/${DB_HOST}:${DB_PORT}/" wp-config.php

  set +x
  export DB_PASSWORD
  php -r "
  \$c = file_get_contents('wp-config.php');
  \$c = str_replace('password_here', getenv('DB_PASSWORD'), \$c);
  file_put_contents('wp-config.php', \$c);
  "
  set -x

  if [ ! -f /mnt/efs/.wp-salts ]; then
    curl -s https://api.wordpress.org/secret-key/1.1/salt/ > /mnt/efs/.wp-salts
  fi

  # Inject WordPress salts and ALB HTTPS proxy header configuration
  php -r "
  \$content = file_get_contents('wp-config.php');
  
  // Replace default salt placeholders
  \$content = preg_replace(
    '/define\(\s*\x27AUTH_KEY\x27.*?NONCE_SALT\x27,\s*\x27put your unique phrase here\x27\s*\);/s',
    trim(file_get_contents('/mnt/efs/.wp-salts')),
    \$content
  );

  // Append ALB HTTPS proxy header rules before stop editing line
  \$https_block = \"\n// Force WordPress to recognize HTTPS forwarded by the ALB\nif (isset(\\\$_SERVER['HTTP_X_FORWARDED_PROTO']) && \\\$_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') {\n    \\\$_SERVER['HTTPS'] = 'on';\n}\n\ndefine('WP_HOME', 'https://edvinbprojects.xyz');\ndefine('WP_SITEURL', 'https://edvinbprojects.xyz');\n\n\";
  
  \$content = str_replace(\"/* That's all, stop editing!\", \$https_block . \"/* That's all, stop editing!\", \$content);
  
  file_put_contents('wp-config.php', \$content);
  "
fi

# ---------------------------
# 7. Auto-create database on RDS
# ---------------------------
set +ex
MYSQL_PWD="${DB_PASSWORD}" mysql -h "${DB_HOST}" -P "${DB_PORT}" -u "${DB_USER}" \
  -e "CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`;" 2>/dev/null
set -ex

# ---------------------------
# 8. File permissions
# ---------------------------
chown -R www-data:www-data /var/www/html
find /var/www/html -type d -exec chmod 755 {} \;
find /var/www/html -type f -exec chmod 644 {} \;

# ---------------------------
# 9. Configure Nginx for ALB
# ---------------------------
cat > /etc/nginx/sites-available/wordpress <<NGINX_EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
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
        fastcgi_param HTTP_HOST \$http_host;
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

# Remove default sites completely to avoid conflicting pages
rm -f /etc/nginx/sites-enabled/default
rm -f /etc/nginx/sites-available/default
ln -sf /etc/nginx/sites-available/wordpress /etc/nginx/sites-enabled/wordpress

nginx -t
systemctl restart nginx
systemctl enable nginx
systemctl restart "$PHP_FPM_SERVICE"

echo "=== WordPress deployment finished (PHP-FPM: ${PHP_FPM_SERVICE}, socket: ${PHP_FPM_SOCK}, EFS: ${EFS_ID}) ==="
