"""Runs each `tests/board*-test.sh` as one pytest case, strict.

The scripts carry the assertions. This only gives them pytest's discovery,
selection (`-k`) and reporting, and fails a case on a non-zero exit.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

import pytest

TESTS = Path(__file__).resolve().parent
SCRIPTS = sorted(TESTS.glob("board*-test.sh"))

# Start the longest scripts from CI's duration reports on separate workers.
# Only change the order. A new script still runs without joining this set.
if "PYTEST_XDIST_WORKER" in os.environ:
    slow = {"board-agent-driver-test", "board-cli-test", "board-test", "board-workflow-test"}
    SCRIPTS.sort(key=lambda script: script.stem not in slow)


@pytest.mark.parametrize("script", SCRIPTS, ids=[s.stem for s in SCRIPTS])
def test_script(script: Path) -> None:
    env = {**os.environ, "PULLMAN_TEST_STRICT": "1"}
    proc = subprocess.run(
        ["bash", str(script)],
        env=env,
        capture_output=True,
        text=True,
        timeout=600,
        check=False,
    )
    assert proc.returncode == 0, (
        f"{script.name} exited {proc.returncode}\n{proc.stdout}\n{proc.stderr}"
    )
