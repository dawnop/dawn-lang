"""Embed shared sources in the single installer asset without duplicating rules.

Source consumers import normally. A downloaded installer has no checkout, so
the producer materializes these exact two modules before its ordinary imports.
There is still one policy and one retry implementation to review and test.
"""
from pathlib import Path


def source(root, repository):
    root=Path(root)
    modules=(('native_seed.policy','scripts/native_seed/policy.py'),
             ('fetch_transport_core','scripts/fetch_transport_core.py'))
    prelude='''# Shared source modules embedded by the release producer.
import sys as _dawn_sys
import types as _dawn_types
if 'native_seed' not in _dawn_sys.modules:
    _dawn_package = _dawn_types.ModuleType('native_seed')
    _dawn_package.__path__ = []
    _dawn_sys.modules['native_seed'] = _dawn_package
def _dawn_embed(name, text):
    module = _dawn_types.ModuleType(name)
    module.__file__ = __file__
    _dawn_sys.modules[name] = module
    exec(compile(text, name, 'exec'), module.__dict__)
'''
    for name,path in modules:
        prelude+='_dawn_embed('+repr(name)+', '+repr((root/path).read_text())+')\n'
    return prelude+'\n'+(root/'scripts/install-native.py').read_text().replace('@REPOSITORY@',repository)
