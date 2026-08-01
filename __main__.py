"""Entry point for `python3 scripts/board`.

Running the directory puts it on `sys.path`, so the modules import each other by
plain name and the whole board copies to another project as one directory with
no packaging, no virtualenv and no lock file.
"""

from __future__ import annotations

import sys

from cli import main

if __name__ == "__main__":
    sys.exit(main())
