#!/usr/bin/env bash
# Inside the stand-in VM: install cloud-env as the environment's setup script would, set up the
# project, run setup.sh then the SessionStart hook, and check what came up. run-matrix.sh calls it.
set -u
cp -a /src/cloud-env /opt/cloud-env
rm -rf /opt/cloud-env/.git /opt/cloud-env/tests/vm/results

engine="${CELL_DATABASE%%-*}"
version="${CELL_DATABASE#*-}"

case "$CELL_FIXTURE" in
    laravel | version-change)
        mkdir -p /home/user && cp -a /opt/fixtures/laravel /home/user/laravel-app
        root=/home/user/laravel-app
        mkdir -p "$root/.claude"
        {
            echo "PHP_VERSION=\"$CELL_PHP\""
            if [ "$engine" = mysql ]; then
                echo "DATABASE_ENGINE=\"mysql\""
                echo "MYSQL_VERSION=\"$version\""
            else
                echo "DATABASE_ENGINE=\"pgsql\""
                echo "POSTGRES_VERSION=\"$version\""
            fi
            echo 'SITE_CHECK_PATH="/"'
        } >"$root/.claude/cloud.sh"
        ;;
    *)
        mkdir -p /home/user && cp -a "/fixtures/$CELL_FIXTURE" "/home/user/$CELL_FIXTURE"
        root="/home/user/$CELL_FIXTURE"
        # The example of the README is what runs here.
        [ -f "$root/.claude/cloud.sh" ] || { mkdir -p "$root/.claude" && cp "/opt/cloud-env/templates/custom-$CELL_FIXTURE.sh" "$root/.claude/cloud.sh"; }
        ;;
esac

cd "$root" && git init -q && git add -A && git -c user.email=t@t -c user.name=t commit -qm init && cd /

started=$(date +%s)
bash /opt/cloud-env/setup.sh
echo "setup: $(($(date +%s) - started)) s"
echo "--- steps"; cat /var/lib/cloud-env/steps
echo "--- detected"; cat /var/lib/cloud-env/detected.sh 2>/dev/null

echo "--- session start"
CLAUDE_CODE_REMOTE=true bash /opt/cloud-env/session-start.sh >/out/session-start.txt
sed -n '/## This project/,$p' /out/session-start.txt

echo "--- checks"
fail=0
check() { if eval "$2" >/tmp/check.out 2>&1; then echo "ok   $1"; else echo "FAIL $1: $(head -c 400 /tmp/check.out)"; fail=1; fi; }

failed_steps="$(awk '$2 != 0 {print $1}' /var/lib/cloud-env/steps | tr '\n' ' ')"
check "every setup step passed" "[ -z '$failed_steps' ] || { echo '$failed_steps'; false; }"

if [ "$CELL_FIXTURE" = version-change ]; then
    php_is() { php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;' | grep -qx "$1" && pgrep -x "php-fpm$1" && ! pgrep -x "php-fpm$2"; }
    site_answers() { [ "$(curl -s -o /dev/null -w '%{http_code}' http://localhost/)" = 200 ]; }
    # The session starts on the branch the snapshot was made from, which still asks for PHP 8.3.
    check "a session on a branch that asks for 8.3 stays on 8.3" "php_is 8.3 8.4 && ! grep -q 'asks for PHP' /out/session-start.txt && grep -q 'All services answer' /out/session-start.txt"

    # Then a branch whose commit asks for PHP 8.4 and MySQL 8.4 (the ticket's case: a push after the snapshot).
    start_branch="$(git -C "$root" branch --show-current)"
    git -C "$root" checkout -q -b dev
    sed -i -e 's/^PHP_VERSION=.*/PHP_VERSION="8.4"/' -e 's/^MYSQL_VERSION=.*/MYSQL_VERSION="8.4"/' "$root/.claude/cloud.sh"
    # A change Composer reads, so that it runs after the switch. Only the description: the lock and
    # vendor/ stay as they are, and Composer downloads nothing.
    sed -i 's/^    "description": "[^"]*"/    "description": "Moved to PHP 8.4"/' "$root/composer.json"
    git -C "$root" -c user.email=t@t -c user.name=t commit -qam "Move to PHP 8.4 and MySQL 8.4"
    (cd "$root" && cloud-sync >/out/sync-to-8.4.txt 2>&1)
    check "cloud-sync switches to php 8.4 after the checkout" "grep -qx 'php: switched from 8.3 to 8.4 (the checkout asks for it)' /out/sync-to-8.4.txt && tail -n 1 /out/sync-to-8.4.txt | grep -qx 'cloud-sync: ok'"
    check "composer runs after the switch, on php 8.4" "sed -n '/^php: switched/,\$p' /out/sync-to-8.4.txt | grep -qx 'composer: installed'"
    check "php 8.4 runs alone after cloud-sync" "php_is 8.4 8.3"
    check "the site answers 200 on php 8.4 after cloud-sync" "site_answers"
    (cd "$root" && cloud-sync >/out/sync-again.txt 2>&1)
    check "a second cloud-sync does nothing for php" "! grep -q '^php:' /out/sync-again.txt && grep -qx 'cloud-sync: ok' /out/sync-again.txt"

    # Back to the branch that asks for 8.3: its php-fpm is still there, so nothing is downloaded.
    git -C "$root" checkout -q "$start_branch"
    touch /tmp/before-back
    (cd "$root" && cloud-sync >/out/sync-to-8.3.txt 2>&1)
    check "cloud-sync goes back to php 8.3" "grep -qx 'php: switched from 8.4 to 8.3 (the checkout asks for it)' /out/sync-to-8.3.txt && tail -n 1 /out/sync-to-8.3.txt | grep -qx 'cloud-sync: ok'"
    check "going back downloads nothing" "! find /var/lib/apt/lists /var/cache/apt/archives -type f -newer /tmp/before-back | grep . && ! grep -q 'comes from' /var/log/cloud-env/sync-php.log"
    check "php 8.3 runs alone, and the site answers 200" "php_is 8.3 8.4 && site_answers"

    # A new session on the 8.4 branch: the session start switches, as before this cloud-sync change. The
    # PHP 8.4 that cloud-sync installed goes first, so that the session start installs it again with apt.
    git -C "$root" checkout -q dev
    # shellcheck disable=SC2046
    apt-get purge -y -qq $(dpkg-query -W -f='${Package}\n' 'php8.4*') >/out/purge-php-8.4.txt 2>&1
    check "php 8.4 is gone before the session start" "! [ -x /usr/sbin/php-fpm8.4 ]"
    CLAUDE_CODE_REMOTE=true bash /opt/cloud-env/session-start.sh >/out/session-start.txt
    check "the session start installs php 8.4 with apt" "grep -q 'PHP 8.4 comes from' /var/log/cloud-env/session-php.log && [ -x /usr/sbin/php-fpm8.4 ]"
    check "php 8.4 replaced the snapshot's 8.3" "php -r 'echo PHP_MAJOR_VERSION.\".\".PHP_MINOR_VERSION;' | grep -qx 8.4 && pgrep -x php-fpm8.4 && ! pgrep -x php-fpm8.3"
    check "the site answers 200 on php 8.4" "[ \"\$(curl -s -o /dev/null -w '%{http_code}' http://localhost/)\" = 200 ]"
    check "the session warns about php in english" "grep -q 'WARNING: the checkout asks for PHP 8.4, and this snapshot has PHP 8.3. This session installed PHP 8.4' /out/session-start.txt"
    check "the session warns about mysql" "grep -q 'WARNING: the checkout asks for MySQL 8.4, and this snapshot has MySQL 8.0, which this session uses' /out/session-start.txt"
    check "the context names the server that runs" "grep -q 'Also running: MySQL 8.0' /out/session-start.txt && mysql -uroot -h127.0.0.1 -N -e 'SELECT VERSION()' | grep -q '^8\.0\.'"
    check "the switch is kept for a resume" "grep -qx \"INSTALLED_PHP_VERSION='8.4'\" /var/lib/cloud-env/installed.sh"
    CLAUDE_CODE_REMOTE=true bash /opt/cloud-env/session-start.sh >/out/session-resume.txt
    check "a resume does not install php again, and still warns about mysql" "! grep -q 'PHP 8.4, and this snapshot' /out/session-resume.txt && grep -q 'asks for MySQL 8.4' /out/session-resume.txt && grep -q 'All services answer' /out/session-resume.txt"
fi

if [ "$CELL_FIXTURE" = laravel ]; then
    check "php is $CELL_PHP" "php -r 'echo PHP_MAJOR_VERSION.\".\".PHP_MINOR_VERSION;' | grep -qx '$CELL_PHP'"
    check "php-fpm $CELL_PHP runs" "pgrep -x php-fpm$CELL_PHP"
    check "cloud-sync runs clean" "cloud-sync | grep -qx 'cloud-sync: ok'"
    check "extensions load" "php -r 'foreach ([\"redis\",\"imagick\",\"intl\",\"bcmath\",\"gd\",\"zip\",\"soap\",\"mbstring\",\"gmp\",\"pdo_sqlite\",\"Zend OPcache\"] as \$e) if (!extension_loaded(\$e)) { echo \"missing \$e\"; exit(1); }'"
    check "no php startup warning" "! php -v 2>&1 | grep -iE 'warning|unable to load'"
    if [ "$engine" = mysql ]; then
        check "mysql is $version" "mysql -uroot -h127.0.0.1 -N -e 'SELECT VERSION()' | grep -q '^$version\.'"
        check "pdo_mysql loads" "php -r 'exit(extension_loaded(\"pdo_mysql\") ? 0 : 1);'"
    else
        check "postgres is $version" "psql -h 127.0.0.1 -U postgres -tAc 'SHOW server_version' | grep -q '^$version\.'"
        check "pdo_pgsql loads" "php -r 'exit(extension_loaded(\"pdo_pgsql\") ? 0 : 1);'"
    fi
    check "migrations ran on the app database" "cd $root && php artisan migrate:status --no-interaction | grep -q create_users_table"
    check "migrations ran on the test database" "cd $root && DB_DATABASE=test APP_ENV=testing php artisan migrate:status --no-interaction | grep -q create_users_table"
    check "the cache goes through redis" "cd $root && php artisan tinker --execute='Cache::put(\"cloud\", \"ok\", 60); echo Cache::get(\"cloud\");' | grep -qx ok && redis-cli --scan | grep -q cloud"
    check "site answers 200" "[ \"\$(curl -s -o /dev/null -w '%{http_code}' http://localhost/)\" = 200 ]"
    check "a session survives a request (redis sessions)" "curl -s -c /tmp/jar http://localhost/ >/dev/null && grep -q -- '-session' /tmp/jar && redis-cli --scan | grep -q ."
    check "assets built" "[ -f $root/public/build/manifest.json ]"
fi

if [ "$CELL_FIXTURE" = django ]; then
    check "postgres 16 answers" "psql -h 127.0.0.1 -U postgres -tAc 'SHOW server_version' | grep -q '^16\\.'"
    check "the venv has django" "$root/.venv/bin/python -c 'import django'"
    check "migrations ran on both databases" "psql -h 127.0.0.1 -U postgres -d django -tAc 'SELECT count(*) FROM django_migrations' | grep -qv '^0$' && psql -h 127.0.0.1 -U postgres -d test -tAc 'SELECT count(*) FROM django_migrations' | grep -qv '^0$'"
    check "the worker serves the admin login" "[ \"\$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8000/admin/login/)\" = 200 ]"
    check "the seeded admin signs in" "cd $root && .venv/bin/python manage.py shell -c 'from django.contrib.auth import authenticate; import sys; sys.exit(0 if authenticate(username=\"admin\", password=\"cloud-admin\") else 1)'"
    check "the values file names the site" "grep -qx \"SITE_URL='http://localhost:8000'\" /var/lib/cloud-env/values.sh"
    check "no php or nginx was installed" "! command -v nginx && ! dpkg -l | grep -q 'php8.3-fpm'"
    check "cloud-sync migrates after a new migration" "mkdir -p $root/shop/migrations && touch $root/shop/migrations/__init__.py && cloud-sync | grep -q 'migrations: done'"
fi

if [ "$CELL_FIXTURE" = node-mise ]; then
    check "mise installed node 20 for the agent's shells, in the repository" "cd $root && bash -ic 'node --version' 2>/dev/null | grep -qx v20.19.5"
    # Not checked: the session's worker check. Under Docker's amd64 emulation on an arm Mac, node shows
    # other arguments in `ps` until it boots, which takes longer than the check waits (fixtures/node-mise).
    check "the worker runs on that node" "[ \"\$(curl -s http://localhost:3000/)\" = v20.19.5 ]"
fi

cp -a /var/log/cloud-env /out/logs 2>/dev/null
[ "$fail" = 0 ] && echo "RESULT pass" || echo "RESULT FAIL"
