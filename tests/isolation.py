"""Keeps the scripts under test away from the state of the machine that runs the tests."""
import contextlib
import tempfile


@contextlib.contextmanager
def without_machine_state():
    """Yields the variables that move lib.sh's state, log and home folders into an empty temporary folder.

    As soon as it is sourced, lib.sh reads /var/lib/cloud-env (root-dir, detected.sh, installed.sh, the
    project file) and searches /home/user for the repository. In a cloud VM where cloud-env is installed,
    they hold that VM's real values; in CI they do not exist. A test that sources lib.sh merges these
    variables into the environment of its script, before its own, so it gives the same result on both.
    """
    with tempfile.TemporaryDirectory() as directory:
        yield {
            'CLOUD_ENV_STATE_DIR': f'{directory}/state',
            'CLOUD_ENV_LOG_DIR': f'{directory}/logs',
            'CLOUD_ENV_HOME_DIR': f'{directory}/home',
        }
