"""Run with: python3 -m unittest discover tests"""
import os
import pathlib
import socket
import subprocess
import threading
import time
import unittest

from tests.isolation import without_machine_state

ROOT = pathlib.Path(__file__).resolve().parent.parent
LIB = ROOT / 'lib.sh'


def not_up(workers):
    script = f'''
source "{LIB}" 2>/dev/null
background_workers() {{ cat <<'EOF'
{workers}
EOF
}}
workers_not_up
'''
    # On stdin: pgrep on Linux would match the worker list in the argv of bash -c.
    with without_machine_state() as isolated:
        return subprocess.run(['bash', '-s'], input=script, capture_output=True, text=True, check=True, env={**os.environ, **isolated}).stdout.split()


def free_port():
    with socket.socket() as probe:
        probe.bind(('127.0.0.1', 0))
        return probe.getsockname()[1]


class WorkersNotUpTest(unittest.TestCase):
    def run_process(self, seconds):
        process = subprocess.Popen(['sleep', seconds])
        # Cleanups run last in, first out.
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return f'sleep {seconds}'

    def listen_later(self, port, delay):
        server = socket.socket()
        self.addCleanup(server.close)

        def start():
            server.bind(('127.0.0.1', port))
            server.listen()

        timer = threading.Timer(delay, start)
        self.addCleanup(timer.cancel)
        timer.start()

    def test_no_worker_means_no_wait(self):
        started = time.monotonic()
        self.assertEqual(not_up(''), [])
        self.assertLess(time.monotonic() - started, 1)

    def test_only_the_workers_that_are_down_are_named(self):
        late_port, closed_port = free_port(), free_port()
        self.listen_later(late_port, 4)

        workers = '\n'.join([
            f"alive|{self.run_process('317.5')}",
            'dead|sleep 318.5',
            f"listening-late|{self.run_process('319.5')}|{late_port}",
            f"never-listening|{self.run_process('320.5')}|{closed_port}",
            f'dead-with-port|sleep 321.5|{late_port}',
        ])

        self.assertEqual(not_up(workers), ['dead', 'never-listening', 'dead-with-port'])


class HasWorkerTest(unittest.TestCase):
    def has_worker(self, pattern, horizon='false', reverb='false', workers=None):
        replacement = f'''background_workers() {{ cat <<'EOF'
{workers}
EOF
}}''' if workers else ''
        script = f'''
set -uo pipefail
source "{LIB}" 2>/dev/null
USES_HORIZON={horizon}
USES_REVERB={reverb}
{replacement}
has_worker '{pattern}' && echo yes || echo no
'''
        with without_machine_state() as isolated:
            return subprocess.run(['bash', '-s'], input=script, capture_output=True, text=True, check=True, env={**os.environ, **isolated}).stdout.strip()

    def test_it_reads_the_workers_that_detection_gives(self):
        self.assertEqual(self.has_worker('horizon|queue:', horizon='true', reverb='true'), 'yes')
        self.assertEqual(self.has_worker('reverb|websockets', horizon='true', reverb='true'), 'yes')
        self.assertEqual(self.has_worker('reverb|websockets', horizon='true'), 'no')
        self.assertEqual(self.has_worker('horizon|queue:'), 'no')

    def test_it_reads_the_workers_of_a_project_file(self):
        workers = 'queue|php artisan queue:work\nws|php artisan websockets:serve|6001'
        self.assertEqual(self.has_worker('horizon|queue:', workers=workers), 'yes')
        self.assertEqual(self.has_worker('reverb|websockets', workers=workers), 'yes')


if __name__ == '__main__':
    unittest.main()
