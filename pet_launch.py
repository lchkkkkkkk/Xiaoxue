"""Start the desktop pet for task events without changing a running app's mode."""

import fcntl
import subprocess


def open_pet_for_task(directory):
    executable = directory / "小雪.app" / "Contents" / "MacOS" / "VideoPet"
    try:
        with (directory / "pet-launch.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            subprocess.run(
                [str(executable), "--launch-for-task"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=2,
                check=False,
            )
    except (OSError, subprocess.SubprocessError):
        # Another hook may already be starting the pet. A failed launch also
        # must never interfere with the task that requested it.
        pass
