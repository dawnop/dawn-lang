"""Scope rehearsal readers explicitly, without an inherited environment override.

The standalone installer owns tag and temporary-path policy. A process-local
context lets the existing lock and protocol readers share every structural
check; only CLI entry points opt in, and subprocesses start in production.
"""

from contextvars import ContextVar
import importlib.util
from pathlib import Path

MODE = ContextVar('native_seed_environment', default='prod')
from functools import lru_cache


@lru_cache(maxsize=1)
def installer():
    spec = importlib.util.spec_from_file_location('native_seed_installer_policy',
                                                Path(__file__).resolve().parents[1] / 'install-native.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def select(mode, destination=None):
    if mode not in ('prod', 'rehearsal'):
        raise ValueError('unknown release environment')
    if mode == 'rehearsal':
        installer().rehearsal_destination(destination)
    MODE.set(mode)


def tag(value):
    return installer().release_tag(value, MODE.get())
