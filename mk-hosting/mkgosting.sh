
#!/usr/bin/env bash
set -Eeuo pipefail

DOMAIN="${1:-}"
PHP_VERSION="8.4"

APACHE_USER="www-data"
ADMIN_EMAIL="webmaster@domena.pl"

# Opcjonalne HTTPS:
# HTTPS_CERT=/etc/ssl/certs/domena.pem
# HTTPS_KEY=/etc/ssl/private/domena.key
HTTPS_CERT="${HTTPS_CERT:-}"
HTTPS_KEY="${HTTPS_KEY:-}"

# Walidacja
if [[ $EUID -ne 0 ]]; then
    echo "Uruchom jako root"
    exit 1
fi

if [[ ! "$DOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
    echo "Nieprawidlowa domena: $DOMAIN"
    exit 1
fi

USER="${DOMAIN//./_}"

if (( ${#USER} > 32 )); then
    echo "Nazwa uzytkownika przekracza 32 znaki"
    exit 1
fi

CHROOT_DIR="/var/www/$DOMAIN"
HOME_DIR="$CHROOT_DIR/public_html"
APACHE_CONF="/etc/apache2/sites-available/$DOMAIN.conf"
SSH_CONF="/etc/ssh/sshd_config.d/${USER}.conf"
PHP_POOL_CONF="/etc/php/$PHP_VERSION/fpm/pool.d/${USER}.conf"
PHP_SOCKET="/run/php/php${PHP_VERSION}-fpm-${USER}.sock"

CREDENTIAL_DIR="/root/hosting-credentials"
CREDENTIAL_FILE="$CREDENTIAL_DIR/${USER}.txt"

if id "$USER" &>/dev/null ||
   [[ -e "$CHROOT_DIR" ]] ||
   [[ -e "$APACHE_CONF" ]] ||
   [[ -e "$SSH_CONF" ]] ||
   [[ -e "$PHP_POOL_CONF" ]]; then
    echo "Uzytkownik lub konfiguracja juz istnieje"
    exit 1
fi

if [[ -n "$HTTPS_CERT" || -n "$HTTPS_KEY" ]]; then
    if [[ ! -f "$HTTPS_CERT" || ! -f "$HTTPS_KEY" ]]; then
        echo "Podaj istniejacy certyfikat i klucz HTTPS"
        exit 1
    fi
fi

for cmd in setfacl openssl useradd chpasswd \
           apache2ctl php-fpm8.4 sshd; do
    command -v "$cmd" >/dev/null || {
        echo "Brak polecenia: $cmd"
        exit 1
    }
done

PASSWORD="$(openssl rand -hex 16)"

echo "Tworzenie hostingu: $DOMAIN"

# 1. Uzytkownik
useradd -M -U \
    -d "$HOME_DIR" \
    -s /usr/sbin/nologin \
    "$USER"

echo "$USER:$PASSWORD" | chpasswd

# 2. Katalogi
# OpenSSH wymaga root:root dla katalogu chroot
install -d -o root -g root -m 0755 "$CHROOT_DIR"

install -d -o "$USER" -g "$USER" -m 0750 \
    "$HOME_DIR"

install -d -o "$USER" -g "$USER" -m 0700 \
    "$CHROOT_DIR/tmp" \
    "$CHROOT_DIR/sessions"

# Apache moze czytac pliki publiczne,
# ale nie otrzymuje prawa zapisu.
setfacl -m u:${APACHE_USER}:r-x "$HOME_DIR"
setfacl -m d:u:${APACHE_USER}:r-x "$HOME_DIR"

# 3. SFTP z chroot
cat > "$SSH_CONF" <<EOF
Match User $USER
    ChrootDirectory $CHROOT_DIR
    ForceCommand internal-sftp -d /public_html
    AllowTcpForwarding no
    X11Forwarding no
    PermitTTY no
    X11Forwarding no
EOF

# 4. PHP-FPM
cat > "$PHP_POOL_CONF" <<EOF
[$USER]

user = $USER
group = $USER

listen = $PHP_SOCKET
listen.owner = www-data
listen.group = www-data
listen.mode = 0660

pm = ondemand
pm.max_children = 10
pm.process_idle_timeout = 10s
pm.max_requests = 500

request_terminate_timeout = 120s

php_admin_value[upload_tmp_dir] = $CHROOT_DIR/tmp
php_admin_value[sys_temp_dir] = $CHROOT_DIR/tmp
php_admin_value[session.save_path] = $CHROOT_DIR/sessions

php_admin_value[upload_max_filesize] = 64M
php_admin_value[post_max_size] = 72M
php_admin_value[memory_limit] = 256M
php_admin_value[max_execution_time] = 120

php_admin_flag[log_errors] = on
php_admin_flag[display_errors] = off

php_admin_value[error_log] = $CHROOT_DIR/php-error.log
EOF

# 5. Apache VirtualHost
cat > "$APACHE_CONF" <<EOF
<VirtualHost *:80>
    ServerName $DOMAIN
    ServerAdmin $ADMIN_EMAIL
    DocumentRoot $HOME_DIR
    AssignUserId $USER $USER

    ErrorLog \${APACHE_LOG_DIR}/${DOMAIN}_error.log
    CustomLog \${APACHE_LOG_DIR}/${DOMAIN}_access.log combined

    <Directory "$HOME_DIR">
        Options -Indexes +FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    <FilesMatch "\\.php$">
        SetHandler "proxy:unix:$PHP_SOCKET|fcgi://localhost/"
    </FilesMatch>

    <Files "wp-config.php">
        Require all denied
    </Files>

    <Directory "$HOME_DIR/wp-content/uploads">
        <FilesMatch "\\.(?i:php|phtml|phar)$">
            Require all denied
        </FilesMatch>
    </Directory>
</VirtualHost>
EOF

# 6. Opcjonalny vhost HTTPS
if [[ -n "$HTTPS_CERT" ]]; then
cat >> "$APACHE_CONF" <<EOF

<VirtualHost *:443>
    ServerName $DOMAIN
    ServerAdmin $ADMIN_EMAIL
    DocumentRoot $HOME_DIR
    AssignUserId $USER $USER

    SSLEngine on
    SSLCertificateFile $HTTPS_CERT
    SSLCertificateKeyFile $HTTPS_KEY

    ErrorLog \${APACHE_LOG_DIR}/${DOMAIN}_ssl_error.log
    CustomLog \${APACHE_LOG_DIR}/${DOMAIN}_ssl_access.log combined

    <Directory "$HOME_DIR">
        Options -Indexes +FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    <FilesMatch "\\.php$">
        SetHandler "proxy:unix:$PHP_SOCKET|fcgi://localhost/"
    </FilesMatch>

    <Files "wp-config.php">
        Require all denied
    </Files>

    <Directory "$HOME_DIR/wp-content/uploads">
        <FilesMatch "\\.(?i:php|phtml|phar)$">
            Require all denied
        </FilesMatch>
    </Directory>
</VirtualHost>
EOF
fi

# 7. Kontrola konfiguracji
echo "Sprawdzanie konfiguracji..."

php-fpm8.4 -t
sshd -t

a2ensite "$DOMAIN.conf"
apache2ctl configtest

# 8. Aktywacja
systemctl restart php8.4-fpm
systemctl restart apache2
systemctl restart ssh

# 9. Zapis hasla
install -d -o root -g root -m 0700 "$CREDENTIAL_DIR"

(
    umask 077
    printf 'Domain: %s\nUser: %s\nPassword: %s\n' \
        "$DOMAIN" "$USER" "$PASSWORD" \
        > "$CREDENTIAL_FILE"
)

echo
echo "Utworzono hosting: $DOMAIN"
echo "Uzytkownik: $USER"
echo "Katalog: $HOME_DIR"
echo "Socket PHP: $PHP_SOCKET"
echo "Dane logowania: $CREDENTIAL_FILE"
