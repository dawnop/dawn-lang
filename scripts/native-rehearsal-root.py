#!/usr/bin/env python3
"""Expose the pinned distribution fixture without changing installer semantics."""
from native_rehearsal_root import main

if __name__ == '__main__':
    raise SystemExit(main())
