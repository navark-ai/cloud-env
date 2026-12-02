#!/usr/bin/env bash
# apt sources, packages and the PHP site, for setup.sh, and for session-start.sh and cloud-sync, which
# switch to another PHP when the checkout asks for one (follow_checkout_php). Sourced after lib.sh.

IMAGE_PHP_VERSION="8.3"
IMAGE_MYSQL_VERSION="8.0"
IMAGE_POSTGRES_VERSION="16"
ONDREJ_PHP_KEY_URL="https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xB8DC7E53946656EFBCE4C1DD71DAEAAB4AD4CAB6"
MYSQL_KEY_URL="https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xBCA43417C3B485DD128EC6D4B7B3B788A8D3785C"
PGDG_KEY_URL="https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xB97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8"
# Launchpad serves the same archive from two front ends, and one can fail while the other answers: on
# 2026-11-23 the first one gave a 503 after 6 to 14 seconds to most requests while the second answered
# in under a second. The first that answers is used. The second is plain HTTP, like MySQL's source: apt
# checks every index and package against the key above, whatever the transport. Its host is among the
# default allowed domains of a cloud environment ("Allow package managers").
ONDREJ_PHP_SOURCES="https://ppa.launchpadcontent.net/ondrej/php/ubuntu http://ppa.launchpad.net/ondrej/php/ubuntu"

php_at_least() {
    [ "$(printf '%s\n%s\n' "$1" "$PHP_VERSION" | sort -V | head -n 1)" = "$1" ]
}

php_packages() {
    [ "$STACK" = "laravel" ] || return 0
    local extension extensions="$PHP_EXTENSIONS"

    [ "$DATABASE_ENGINE" = "pgsql" ] && extensions="$extensions pgsql"
    for extension in $extensions; do
        # OPcache is part of PHP itself from 8.5, with no package of its own.
        [ "$extension" = "opcache" ] && php_at_least 8.5 && continue
        printf 'php%s-%s ' "$PHP_VERSION" "$extension"
    done
    echo nginx
}

add_apt_source() {
    local name="$1" key_url="$2" source="$3"

    curl -fsSL --connect-timeout 10 --max-time 30 --retry 2 --retry-delay 2 "$key_url" \
        | gpg --dearmor --yes -o "/usr/share/keyrings/$name.gpg" || return 1
    echo "deb [signed-by=/usr/share/keyrings/$name.gpg] $source" >"/etc/apt/sources.list.d/$name.list"
}

# Prints the first of the given apt archives whose index answers within 5 seconds, twice in a row: a front
# end that fails one request in two must not pass. When none does, prints the first one, and apt then
# fails within its limits. Usage: answering_source <archive url>...
answering_source() {
    local source index

    for source in "$@"; do
        index="$source/dists/noble/InRelease"
        if curl -fsS -o /dev/null --connect-timeout 5 --max-time 5 "$index" \
            && curl -fsS -o /dev/null --connect-timeout 5 --max-time 5 "$index"; then
            echo "$source"
            return 0
        fi
        echo "cloud-env: $source does not answer in time" >&2
    done

    echo "$1"
}

add_version_sources() {
    local source

    if [ "$STACK" = "laravel" ] && [ "$PHP_VERSION" != "$IMAGE_PHP_VERSION" ]; then
        # shellcheck disable=SC2086
        source="$(answering_source $ONDREJ_PHP_SOURCES)"
        echo "cloud-env: PHP $PHP_VERSION comes from $source" >&2
        add_apt_source ondrej-php "$ONDREJ_PHP_KEY_URL" "$source noble main" || return 1
    fi
    if [ "$DATABASE_ENGINE" = "mysql" ] && [ "$MYSQL_VERSION" != "$IMAGE_MYSQL_VERSION" ]; then
        add_apt_source mysql "$MYSQL_KEY_URL" "http://repo.mysql.com/apt/ubuntu noble mysql-$MYSQL_VERSION-lts" || return 1
    fi
    if [ "$DATABASE_ENGINE" = "pgsql" ] && [ "$POSTGRES_VERSION" != "$IMAGE_POSTGRES_VERSION" ]; then
        add_apt_source pgdg "$PGDG_KEY_URL" "https://apt.postgresql.org/pub/repos/apt noble-pgdg main" || return 1
    fi
}

database_packages() {
    case "$DATABASE_ENGINE" in
        mysql)
            if [ "$MYSQL_VERSION" = "$IMAGE_MYSQL_VERSION" ]; then
                echo "mysql-server-$MYSQL_VERSION"
            else
                echo "mysql-community-server"
            fi
            ;;
        pgsql)
            echo "postgresql-$POSTGRES_VERSION postgresql-client-$POSTGRES_VERSION"
            ;;
    esac
}

configure_php() {
    local directory

    for directory in "/etc/php/$PHP_VERSION/cli/conf.d" "/etc/php/$PHP_VERSION/fpm/conf.d"; do
        cp "$CLOUD_DIR/config/php.ini" "$directory/99-cloud.ini"
    done

    sed -i -E \
        -e 's/^user = .*/user = root/' \
        -e 's/^group = .*/group = root/' \
        -e 's/^listen\.owner = .*/listen.owner = root/' \
        -e 's/^listen\.group = .*/listen.group = root/' \
        -e 's/^pm\.max_children = .*/pm.max_children = 16/' \
        "/etc/php/$PHP_VERSION/fpm/pool.d/www.conf"
    mkdir -p /run/php
}

configure_nginx() {
    sed -e "s#__ROOT_DIR__#$ROOT_DIR#" -e "s#__PHP_VERSION__#$PHP_VERSION#" "$CLOUD_DIR/config/nginx-site.conf" >/etc/nginx/sites-available/cloud
    rm -f /etc/nginx/sites-enabled/default
    ln -sf /etc/nginx/sites-available/cloud /etc/nginx/sites-enabled/cloud
    sed -i 's/^user www-data;/user root;/' /etc/nginx/nginx.conf
    nginx -t
}

php_fpm_installed() {
    [ -x "/usr/sbin/php-fpm$1" ]
}

# Installs the PHP a checkout asks for when the VM has another one, for this VM only: about a minute the
# first time, until a new snapshot has it. The database is never touched. Prints nothing; the caller
# reports. Usage: switch_php_version <version>
switch_php_version() {
    local wanted="$1"

    [[ "$wanted" =~ ^8\.[0-9]{1,2}$ ]] || return 1
    PHP_VERSION="$wanted"
    if ! php_fpm_installed "$wanted"; then
        add_version_sources || return 1
        apt_get "$APT_UPDATE_LIMIT" update -qq || return 1
        # shellcheck disable=SC2046
        apt_get "$APT_INSTALL_LIMIT" install -y -qq --no-install-recommends $(php_packages) || return 1
    fi
    update-alternatives --set php "/usr/bin/php$wanted" || return 1
    ln -sf /usr/bin/php "/usr/local/bin/php${wanted//./}"
    configure_php || return 1
    configure_nginx || return 1
}

# Stops the site on the given PHP (stop_web of the stack), waits about 5 s for it to stop, then starts it
# on $PHP_VERSION. Returns 1 when the old processes are still there: start_web would then leave them be.
# Usage: restart_web <old version>
restart_web() {
    local old="$1" attempt

    PHP_VERSION="$old" stop_web
    for attempt in $(seq 1 20); do
        pgrep -x nginx >/dev/null || pgrep -x "php-fpm$old" >/dev/null || break
        sleep 0.25
    done
    if pgrep -x nginx >/dev/null || pgrep -x "php-fpm$old" >/dev/null; then
        return 1
    fi
    start_web
}

# Whether php-fpm of $PHP_VERSION and nginx run, waiting about 5 s for them: a daemon that dies while it
# starts still lets start_web return 0.
web_is_up() {
    local attempt

    for attempt in $(seq 1 20); do
        pgrep -x "php-fpm$PHP_VERSION" >/dev/null && pgrep -x nginx >/dev/null && return 0
        sleep 0.25
    done
    return 1
}

# The one place where a VM follows the PHP of its checkout, for session-start.sh and cloud-sync. When the
# checkout is a Laravel project that asks for another PHP than the VM's: switches to it (apt only when its
# php-fpm is missing), serves the site with it and records it in installed.sh, so that a resume or the next
# cloud-sync does nothing. When that fails, puts back the PHP the VM had, for the command line and the site.
# Does nothing, with no network call, when the versions match or the stack is not laravel. Prints nothing:
# its output goes to the log, and the caller reports, comparing PHP_VERSION to what it was.
# Usage: follow_checkout_php <wanted stack> <wanted php> <log>; returns 1 when the switch failed.
follow_checkout_php() {
    local wanted_stack="$1" wanted="$2" log="$3" previous="$PHP_VERSION"

    [ "$STACK" = "laravel" ] && [ "$wanted_stack" = "laravel" ] || return 0
    [ -n "$wanted" ] && [ "$wanted" != "$previous" ] || return 0

    {
        if switch_php_version "$wanted" && restart_web "$previous" && web_is_up && write_installed_versions; then
            echo "cloud-env: PHP $previous -> $wanted"
            return 0
        fi

        echo "cloud-env: PHP $wanted failed, back to PHP $previous"
        PHP_VERSION="$previous"
        update-alternatives --set php "/usr/bin/php$previous"
        configure_nginx
        write_installed_versions
        # The site goes back on the old PHP, unless it still runs there untouched (the install failed).
        if pgrep -x "php-fpm$wanted" >/dev/null || ! pgrep -x "php-fpm$previous" >/dev/null || ! pgrep -x nginx >/dev/null; then
            restart_web "$wanted"
        fi
        return 1
    } >"$log" 2>&1
}
