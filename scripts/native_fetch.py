#!/usr/bin/env python3
"""Entry point for the transport shared by qualification and release tools."""
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent / 'gates-external'))
from fetch_transport import *  # noqa: F401,F403,E402

if __name__ == '__main__':
    raise SystemExit(main())
