"""Scope shared pure policy without loading the network-facing installer."""
from contextvars import ContextVar
from native_seed import policy

MODE = ContextVar('native_seed_environment', default='prod')


def select(mode, destination=None):
    if mode not in ('prod', 'rehearsal'):
        raise ValueError('unknown release environment')
    if mode == 'rehearsal':
        policy.rehearsal_destination(destination)
    MODE.set(mode)


def tag(value):
    return policy.release_tag(value, MODE.get())
