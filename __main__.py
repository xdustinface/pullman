"""Runs the board from this clone with `python3 <clone>`, which puts the clone on `sys.path`."""

from __future__ import annotations

import sys

from pullman.cli import main

if __name__ == "__main__":
    sys.exit(main())
