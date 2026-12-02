"""Run with: python3 -m unittest discover tests"""
import os
import pathlib
import shutil
import stat
import subprocess
import tempfile
import unittest

from tests.isolation import without_machine_state

ROOT = pathlib.Path(__file__).resolve().parent.parent
LIB = ROOT / 'lib.sh'


class FrontendFingerprintTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = pathlib.Path(directory.name)
        self.git('init', '--quiet')
        self.write('resources/js/List.vue', '<template>one</template>')
        self.write('app/Models/User.php', '<?php')
        self.git('add', '-A')
        self.commit('first')

    def git(self, *arguments):
        subprocess.run(['git', '-C', str(self.root), '-c', 'core.hooksPath=/dev/null', *arguments], check=True, capture_output=True)

    def commit(self, message):
        self.git('-c', 'user.name=test', '-c', 'user.email=test@example.com', 'commit', '--quiet', '-m', message)

    def write(self, path, content):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(content)

    def fingerprint(self):
        script = f'source "{LIB}" 2>/dev/null\nROOT_DIR="{self.root}"\nfrontend_fingerprint\n'
        with without_machine_state(os.environ) as environment:
            return subprocess.run(['bash', '-s'], input=script, capture_output=True, text=True, check=True, env=environment).stdout.strip()

    def test_a_commit_of_the_same_content_keeps_the_fingerprint(self):
        self.write('resources/js/List.vue', '<template>two</template>')
        self.write('resources/js/New.vue', '<template>new</template>')
        edited = self.fingerprint()

        self.git('add', '-A')
        self.assertEqual(edited, self.fingerprint())
        self.commit('second')
        self.assertEqual(edited, self.fingerprint())

    def test_a_change_of_content_changes_the_fingerprint(self):
        before = self.fingerprint()

        self.write('resources/js/List.vue', '<template>two</template>')
        edited = self.fingerprint()
        self.assertNotEqual(before, edited)

        self.write('resources/js/New.vue', '<template>new</template>')
        self.assertNotEqual(edited, self.fingerprint())

    def test_a_deleted_file_changes_the_fingerprint_once(self):
        before = self.fingerprint()

        (self.root / 'resources/js/List.vue').unlink()
        deleted = self.fingerprint()
        self.assertNotEqual(before, deleted)

        self.git('add', '-A')
        self.commit('delete')
        self.assertEqual(deleted, self.fingerprint())

    def test_a_file_the_build_does_not_read_is_ignored(self):
        before = self.fingerprint()

        self.write('app/Models/User.php', '<?php // changed')
        self.write('resources/views/notes.txt', 'notes')
        self.assertEqual(before, self.fingerprint())


class CloudSyncPhpTest(unittest.TestCase):
    """cloud-sync after a checkout that asks for another PHP. It runs on a copy of cloud-env whose system
    commands are stand-ins: nothing here touches the PHP, apt or nginx of the machine that runs the tests."""

    def setUp(self):
        self.directory = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.directory)
        self.calls = self.directory / 'calls'
        self.calls.touch()
        self.cloud = self.directory / 'cloud-env'
        shutil.copytree(ROOT, self.cloud, ignore=shutil.ignore_patterns('.git', '.scratch', 'tests'))
        for name in ('state', 'logs', 'bin', 'home/app'):
            (self.directory / name).mkdir(parents=True)
        self.state = self.directory / 'state'
        self.root = self.directory / 'home/app'
        (self.state / 'root-dir').write_text(str(self.root))
        (self.directory / 'php-current').write_text('8.3')
        self.fpm_installed = {'8.3'}

        # What writes outside this folder is replaced, after the real functions, and says it ran.
        with open(self.cloud / 'packages.sh', 'a') as packages:
            packages.write(f'''
php_fpm_installed() {{ grep -qx "$1" "{self.directory}/fpm-installed"; }}
add_version_sources() {{ echo "add_version_sources $PHP_VERSION" >>"{self.calls}"; }}
configure_php() {{ echo "configure_php $PHP_VERSION" >>"{self.calls}"; }}
configure_nginx() {{ echo "configure_nginx $PHP_VERSION" >>"{self.calls}"; }}
''')
        self.command('composer-install', f'echo "composer-install php $(cat "{self.directory}/php-current")" >>"{self.calls}"', folder=self.cloud / 'bin')
        self.command('update-alternatives', f'echo "update-alternatives $*" >>"{self.calls}"; echo "${{3#/usr/bin/php}}" >"{self.directory}/php-current"')
        self.command('apt-get', f'echo "apt-get $*" >>"{self.calls}"; [ ! -f "{self.directory}/apt-fails" ]')
        self.command('curl', f'echo "curl $*" >>"{self.calls}"')
        for name in ('ln', 'npm', 'php'):
            self.command(name, f'echo "{name} $*" >>"{self.calls}"')
        # The web server: a file in running/ per process. The VM serves the site on PHP 8.3 at first, and a
        # daemon whose name is in fails-to-start dies as soon as it starts.
        self.running = self.directory / 'running'
        self.running.mkdir()
        for name in ('nginx', 'php-fpm8.3'):
            (self.running / name).touch()
        for name in ('nginx', 'php-fpm8.3', 'php-fpm8.4'):
            self.command(name, f'echo "{name} $*" >>"{self.calls}"\ngrep -qx {name} "{self.directory}/fails-to-start" 2>/dev/null || touch "{self.running}/{name}"')
        self.command('pkill', f'echo "pkill $*" >>"{self.calls}"; rm -f "{self.running}/$2"')
        self.command('pgrep', f'[ -f "{self.running}/$2" ]')
        self.command('python3', f'case "$*" in *detect.py*) echo "detect.py" >>"{self.calls}" ;; esac\nexec /usr/bin/python3 "$@"')

    def command(self, name, body, folder=None):
        path = (folder or self.directory / 'bin') / name
        path.write_text(f'#!/bin/bash\n{body}\n')
        path.chmod(path.stat().st_mode | stat.S_IEXEC)

    def project(self, stack='laravel', php='8.4'):
        """The checkout: what it asks for, and what the snapshot installed (8.3)."""
        (self.state / 'detected.sh').write_text(f"STACK='{stack}'\n")
        (self.state / 'installed.sh').write_text(
            f"INSTALLED_STACK='{stack}'\nINSTALLED_PHP_VERSION='8.3'\nINSTALLED_DATABASE_ENGINE='mysql'\n"
            "INSTALLED_MYSQL_VERSION='8.0'\nINSTALLED_POSTGRES_VERSION='16'\n")
        if stack == 'laravel':
            (self.root / 'artisan').write_text('')
        (self.root / '.claude').mkdir(exist_ok=True)
        (self.root / '.claude/cloud.sh').write_text(f'PHP_VERSION="{php}"\nDATABASE_ENGINE="mysql"\n')
        (self.root / 'composer.json').write_text('{}')

    def sync(self, **extra):
        (self.directory / 'fpm-installed').write_text(''.join(f'{version}\n' for version in self.fpm_installed))
        self.calls.write_text('')
        environment = {
            'PATH': f'{self.directory}/bin:/usr/bin:/bin',
            'HOME': str(self.directory),
            'CLOUD_ENV_STATE_DIR': str(self.state),
            'CLOUD_ENV_LOG_DIR': f'{self.directory}/logs',
            'CLOUD_ENV_HOME_DIR': f'{self.directory}/home',
            **extra,
        }
        result = subprocess.run(['bash', str(self.cloud / 'bin/cloud-sync'), '--no-restart'], capture_output=True, text=True, env=environment, timeout=60)
        return result, self.calls.read_text().splitlines()

    def php_lines(self, output):
        return [line for line in output.splitlines() if line.startswith('php:')]

    def test_a_checkout_that_asks_for_another_php_switches_before_composer(self):
        self.project(php='8.4')

        result, calls = self.sync()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.php_lines(result.stdout), ['php: switched from 8.3 to 8.4 (the checkout asks for it)'])
        self.assertEqual(result.stdout.splitlines()[0], 'php: switched from 8.3 to 8.4 (the checkout asks for it)')
        self.assertEqual(result.stdout.splitlines()[-1], 'cloud-sync: ok')
        self.assertIn('composer-install php 8.4', calls)
        self.assertTrue(any(call.startswith('apt-get') and 'install' in call and 'php8.4-fpm' in call for call in calls), calls)
        # The site moves to the new PHP: the old php-fpm and nginx stop, the new ones start.
        self.assertIn('pkill -x php-fpm8.3', calls)
        self.assertIn('pkill -x nginx', calls)
        self.assertTrue(any(call.startswith('php-fpm8.4 ') for call in calls), calls)
        self.assertGreater(calls.index('nginx '), calls.index('pkill -x nginx'))
        self.assertIn("INSTALLED_PHP_VERSION='8.4'", (self.state / 'installed.sh').read_text())

    def test_a_second_sync_after_a_switch_does_nothing_for_php(self):
        self.project(php='8.4')
        self.sync()
        self.fpm_installed.add('8.4')

        result, calls = self.sync()

        self.assertEqual(self.php_lines(result.stdout), [])
        self.assertFalse([call for call in calls if call.startswith(('apt-get', 'update-alternatives', 'curl'))], calls)

    def test_going_back_to_a_php_the_vm_has_downloads_nothing(self):
        self.project(php='8.4')
        self.fpm_installed.add('8.4')
        self.sync()
        (self.root / '.claude/cloud.sh').write_text('PHP_VERSION="8.3"\nDATABASE_ENGINE="mysql"\n')

        result, calls = self.sync()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.php_lines(result.stdout), ['php: switched from 8.4 to 8.3 (the checkout asks for it)'])
        self.assertFalse([call for call in calls if call.startswith(('apt-get', 'curl'))], calls)
        self.assertIn('update-alternatives --set php /usr/bin/php8.3', calls)
        self.assertIn("INSTALLED_PHP_VERSION='8.3'", (self.state / 'installed.sh').read_text())

    def test_a_failed_install_keeps_the_old_php_skips_composer_and_fails(self):
        self.project(php='8.4')
        (self.directory / 'apt-fails').touch()

        result, calls = self.sync()

        log = f'{self.directory}/logs/sync-php.log'
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.php_lines(result.stdout), [f'php: FAILED, the checkout asks for 8.4, this VM stays on 8.3, see {log}'])
        self.assertTrue(os.path.exists(log))
        self.assertNotIn('cloud-sync: ok', result.stdout)
        self.assertFalse([call for call in calls if call.startswith('composer-install')], calls)
        # The steps that do not need Composer still run.
        self.assertIn('assets: rebuilt', result.stdout)
        self.assertEqual((self.directory / 'php-current').read_text().strip(), '8.3')
        self.assertIn('configure_nginx 8.3', calls)
        self.assertIn("INSTALLED_PHP_VERSION='8.3'", (self.state / 'installed.sh').read_text())

    def test_a_new_php_fpm_that_does_not_come_up_puts_the_site_back_on_the_old_php(self):
        self.project(php='8.4')
        (self.directory / 'fails-to-start').write_text('php-fpm8.4\n')

        result, calls = self.sync()

        log = f'{self.directory}/logs/sync-php.log'
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.php_lines(result.stdout), [f'php: FAILED, the checkout asks for 8.4, this VM stays on 8.3, see {log}'])
        self.assertNotIn('cloud-sync: ok', result.stdout)
        self.assertFalse([call for call in calls if call.startswith('composer-install')], calls)
        self.assertEqual((self.directory / 'php-current').read_text().strip(), '8.3')
        self.assertIn('configure_nginx 8.3', calls)
        self.assertIn("INSTALLED_PHP_VERSION='8.3'", (self.state / 'installed.sh').read_text())
        # The site runs again on PHP 8.3.
        self.assertEqual(sorted(path.name for path in self.running.iterdir()), ['nginx', 'php-fpm8.3'])

    def test_the_same_php_prints_nothing_and_calls_no_network(self):
        self.project(php='8.3')

        result, calls = self.sync()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.php_lines(result.stdout), [])
        self.assertIn('composer-install php 8.3', calls)
        self.assertFalse([call for call in calls if call.startswith(('apt-get', 'curl', 'update-alternatives', 'pkill', 'add_version_sources'))], calls)

    def test_inside_a_session_start_that_already_followed_the_checkout_php_is_left_alone(self):
        self.project(php='8.4')

        result, calls = self.sync(CLOUD_ENV_PHP_FOLLOWED='1')

        self.assertEqual(self.php_lines(result.stdout), [])
        self.assertFalse([call for call in calls if call.startswith(('apt-get', 'update-alternatives'))], calls)

    def test_a_custom_project_never_reads_or_changes_php(self):
        self.project(stack='custom', php='8.4')

        result, calls = self.sync()

        self.assertEqual(self.php_lines(result.stdout), [])
        self.assertFalse([call for call in calls if call.startswith(('detect.py', 'apt-get', 'update-alternatives', 'composer-install', 'pkill'))], calls)


if __name__ == '__main__':
    unittest.main()
