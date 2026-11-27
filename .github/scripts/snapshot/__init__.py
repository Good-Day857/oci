"""Snapshot v3: immutable, verified environment and workspace snapshots.

The public entry point is ../snapshotctl.py.  This package deliberately has no
third-party dependencies; the CI runner only guarantees Python 3, git, tar,
gzip and the GitHub CLI.
"""

__all__ = ["__version__"]
__version__ = "3.0.0"
