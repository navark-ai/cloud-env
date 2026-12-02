"""Keeps the scripts under test away from the state of the machine that runs the tests."""
import contextlib
import tempfile


@contextlib.contextmanager
def without_machine_state(inherited=(), **own):
    """Yields an environment for a script that sources lib.sh, with its state, log and home folders in an empty temporary folder.

    As soon as it is sourced, lib.sh reads /var/lib/cloud-env (root-dir, detected.sh, installed.sh, the
    project file) and searches /home/user for the repository. In a cloud VM where cloud-env is installed,
    they hold that VM's real values; in CI they do not exist. So the environment is built in this order:
    `inherited` (os.environ, or nothing), then the isolated folders, then the test's `own` variables. A
    CLOUD_ENV_* that the machine exports never wins over the isolation, and one the test sets does: a test
    that needs its own state folder, to put files in it, passes CLOUD_ENV_STATE_DIR and keeps the rest.
    """
    with tempfile.TemporaryDirectory() as directory:
        yield {
            **dict(inherited),
            'CLOUD_ENV_STATE_DIR': f'{directory}/state',
            'CLOUD_ENV_LOG_DIR': f'{directory}/logs',
            'CLOUD_ENV_HOME_DIR': f'{directory}/home',
            **own,
        }
