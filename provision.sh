#!/bin/bash
set -e

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y apache2 mariadb-server mariadb-client php php-cli php-mysql php-gd \
  php-mbstring php-xml php-curl php-zip php-intl php-soap libapache2-mod-php \
  iproute2 iputils-ping curl wget whiptail unzip

a2enmod rewrite
systemctl enable --now mariadb apache2
sed -i 's/^;*max_input_vars.*/max_input_vars = 5000/' /etc/php/8.4/apache2/php.ini
sed -i 's/^;*max_input_vars.*/max_input_vars = 5000/' /etc/php/8.4/cli/php.ini

if [ ! -r /vagrant/.env ]; then
  echo "Missing /vagrant/.env. Copy .env.example to .env and set test credentials first." >&2
  exit 1
fi
set -a
. <(sed 's/\r$//' /vagrant/.env)
set +a
: "${LAB_SQL_USER:?Set LAB_SQL_USER in .env}"
: "${LAB_SQL_PASSWORD:?Set LAB_SQL_PASSWORD in .env}"
: "${LAB_APP_USER:?Set LAB_APP_USER in .env}"
: "${LAB_APP_PASSWORD:?Set LAB_APP_PASSWORD in .env}"

if [[ ! "$LAB_SQL_USER" =~ ^[A-Za-z0-9_]+$ ]]; then
  echo "LAB_SQL_USER must contain only letters, digits, or underscores." >&2
  exit 1
fi
for password in "$LAB_SQL_PASSWORD" "$LAB_APP_PASSWORD"; do
  if [[ ! "$password" =~ ^[A-Za-z0-9_@#%+=.,:/-]{16,}$ ]]; then
    echo "Lab passwords must be at least 16 characters and use only letters, digits, or _@#%+=.,:/-." >&2
    exit 1
  fi
done
if [[ "$LAB_SQL_PASSWORD" == replace-* || "$LAB_APP_PASSWORD" == replace-* ]]; then
  echo "Replace the example passwords in .env before provisioning." >&2
  exit 1
fi

mariadb <<SQL
CREATE DATABASE IF NOT EXISTS wordpress CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS moodle CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$LAB_SQL_USER'@'localhost' IDENTIFIED BY '$LAB_SQL_PASSWORD';
GRANT ALL PRIVILEGES ON wordpress.* TO '$LAB_SQL_USER'@'localhost';
GRANT ALL PRIVILEGES ON moodle.* TO '$LAB_SQL_USER'@'localhost';
FLUSH PRIVILEGES;
SQL

IP=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -nE 's/.* src ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+).*/\1/p')
[ -n "$IP" ] || IP=$(hostname -I | awk '{print $1}')

mkdir -p /var/www/wordpress
if [ ! -f /var/www/wordpress/index.php ]; then
  cd /tmp
  curl -fsSL https://wordpress.org/latest.zip -o wordpress.zip
  unzip -q wordpress.zip -d /var/www
fi
if [ ! -x /usr/local/bin/wp ]; then
  curl -fsSL https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar -o /usr/local/bin/wp
  chmod 755 /usr/local/bin/wp
fi

if [ ! -f /var/www/wordpress/wp-config.php ]; then
  cat > /var/www/wordpress/wp-config.php <<EOF
<?php
define('DB_NAME', 'wordpress');
define('DB_USER', '$LAB_SQL_USER');
define('DB_PASSWORD', '$LAB_SQL_PASSWORD');
define('DB_HOST', 'localhost');
define('DB_CHARSET', 'utf8mb4');
define('DB_COLLATE', '');
\$table_prefix = 'wp_';
define('WP_DEBUG', false);
if (!defined('ABSPATH')) define('ABSPATH', __DIR__ . '/');
require_once ABSPATH . 'wp-settings.php';
EOF
fi

chown -R www-data:www-data /var/www/wordpress
if ! runuser -u www-data -- wp core is-installed --path=/var/www/wordpress >/dev/null 2>&1; then
  runuser -u www-data -- wp core install \
    --path=/var/www/wordpress --url="http://$IP/" --title="Laboratorio IP" \
    --admin_user="$LAB_APP_USER" --admin_password="$LAB_APP_PASSWORD" \
    --admin_email="lab@example.test" --skip-email
fi
runuser -u www-data -- wp option update lab_test_url "http://$IP/wp-test" --path=/var/www/wordpress

if [ ! -f /var/www/html/moodle/config.php ]; then
  mkdir -p /var/www/html/moodle /var/moodledata
  cd /tmp
  curl -fsSL https://download.moodle.org/download.php/direct/stable501/moodle-latest-501.tgz -o moodle.tgz
  tar -xzf moodle.tgz -C /var/www/html
  chown -R www-data:www-data /var/www/html/moodle /var/moodledata
  chmod 2777 /var/moodledata

  install_cmd=$(mktemp /tmp/moodle-install.XXXXXX.php)
  trap 'rm -f "$install_cmd"' EXIT
  cat > "$install_cmd" <<'PHP'
<?php
$argv = [
    'install.php',
    '--chmod=2770',
    '--lang=en',
    '--wwwroot=' . getenv('LAB_MOODLE_WWWROOT'),
    '--dataroot=/var/moodledata',
    '--dbtype=mariadb',
    '--dbhost=localhost',
    '--dbname=moodle',
    '--dbuser=' . getenv('LAB_SQL_USER'),
    '--dbpass=' . getenv('LAB_SQL_PASSWORD'),
    '--prefix=mdl_',
    '--fullname=Laboratorio Moodle',
    '--shortname=LAB',
    '--adminuser=' . getenv('LAB_APP_USER'),
    '--adminpass=' . getenv('LAB_APP_PASSWORD'),
    '--agree-license',
    '--non-interactive',
];
$argc = count($argv);
$_SERVER['argv'] = $argv;
$_SERVER['argc'] = $argc;
require '/var/www/html/moodle/admin/cli/install.php';
PHP
  chmod 600 "$install_cmd"
  chown www-data:www-data "$install_cmd"
  LAB_MOODLE_WWWROOT="http://$IP/moodle" runuser -u www-data --preserve-environment -- php "$install_cmd"
  rm -f "$install_cmd"
  trap - EXIT
else
  echo "Existing Moodle config.php found; preserving Moodle files and database."
fi

cat >/etc/apache2/sites-available/000-default.conf <<'EOF'
<VirtualHost *:80>
    DocumentRoot /var/www/wordpress
    <Directory /var/www/wordpress>
        Options FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>
    <Directory /var/www/html/moodle>
        Options FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>
    Alias /moodle /var/www/html/moodle
    ErrorLog ${APACHE_LOG_DIR}/error.log
    CustomLog ${APACHE_LOG_DIR}/access.log combined
</VirtualHost>
EOF
systemctl restart apache2

cp /vagrant/actualizador_de_IP-V17.sh /usr/local/src/actualizador_de_IP-V17.sh
chmod 755 /usr/local/src/actualizador_de_IP-V17.sh
chmod 755 /vagrant/tests/*.sh
echo "Provisioning complete"
