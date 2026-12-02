"""Reject consumer or network dependencies before freezing a builder closure.

The walk starts from executable support, follows local imports and literal
dynamic-load paths, and inspects modules outside the declaration too. Merely
removing a network dependency from the list must not hide it from this audit.
"""
import ast
from pathlib import PurePosixPath

NETWORK = {'urllib', 'requests', 'http.client', 'socket', 'httpx', 'aiohttp', 'ftplib'}


def audit(files, roots):
    pending=list(roots);seen=set();errors=[]
    while pending:
        name=pending.pop()
        if name in seen or not name.endswith('.py'):
            continue
        seen.add(name)
        if name not in files:
            errors.append('missing builder module: '+name)
            continue
        if name.endswith('/install-native.py'):
            errors.append('builder imports installer: '+name)
        tree=ast.parse(files[name][1].decode())
        for node in ast.walk(tree):
            modules=[]
            if isinstance(node,ast.Import):modules=[a.name for a in node.names]
            elif isinstance(node,ast.ImportFrom) and node.module:
                modules=[node.module]
                modules += [node.module+'.'+a.name for a in node.names]
            for module in modules:
                if any(module==n or module.startswith(n+'.') for n in NETWORK):
                    errors.append('builder imports network module: '+name+' -> '+module)
                target='scripts/'+module.replace('.','/')+'.py'
                if target in files:pending.append(target)
            if isinstance(node,ast.Call):
                call=ast.unparse(node.func)
                if call in ('input','getpass.getpass'):
                    errors.append('builder imports user interaction: '+name)
                if node.args and isinstance(node.args[0],(ast.List,ast.Tuple)):
                    words=[n.value for n in node.args[0].elts if isinstance(n,ast.Constant) and isinstance(n.value,str)]
                    if words and (PurePosixPath(words[0]).name in ('curl','wget') or
                                  (PurePosixPath(words[0]).name=='git' and set(words)&{'fetch','clone','ls-remote','pull','push'})):
                        errors.append('builder contains external acquisition: '+name)
                if call in ('__import__','importlib.import_module') and node.args and isinstance(node.args[0],ast.Constant):
                    module=node.args[0].value
                    if isinstance(module,str):
                        if any(module==n or module.startswith(n+'.') for n in NETWORK):
                            errors.append('builder dynamically imports network module: '+name+' -> '+module)
                        target='scripts/'+module.replace('.','/')+'.py'
                        if target in files:pending.append(target)
            if isinstance(node,ast.Constant) and isinstance(node.value,str):
                for target in (node.value,'scripts/'+node.value,str(PurePosixPath(name).parent/node.value)):
                    if target in files and target.endswith('.py'):pending.append(target)
    for name in sorted(seen-set(roots)):
        errors.append('undeclared builder module: '+name)
    return sorted(set(errors))
