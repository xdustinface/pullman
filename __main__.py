"""Entry point for running the board directory with `python3`.

Running the directory puts it on `sys.path`, so the modules import each other by plain name.
"""

from __future__ import annotations

import sys

from cli import main

if __name__ == "__main__":
    sys.exit(main())
