"""Exercise the oracle through the real shell launcher without building a JAR.

A deployed launcher and a recording Java stand-in expose the actual arguments,
inherited CPU allowance, bytes and status. Running this before qualification
keeps caller JVM settings from silently restoring a host-sized compiler pool.
"""
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
from unittest.mock import patch


def verify_oracle(oracle, root):
    with tempfile.TemporaryDirectory(prefix='doc-oracle-') as directory:
        tree = Path(directory)
        (tree / 'bin').mkdir()
        (tree / 'build').mkdir()
        (tree / 'build/dawn-selfhost.jar').touch()
        launcher = tree / 'bin/dawn'
        shutil.copy2(root / 'bin/dawn', launcher)
        jdk = tree / 'jdk'
        (jdk / 'bin').mkdir(parents=True)
        java = jdk / 'bin/java'
        java.write_text(f'#!{sys.executable}\n'
                        'import json, resource, sys\n'
                        'print(json.dumps(dict(args=sys.argv[1:], '
                        'limit=resource.getrlimit(resource.RLIMIT_CPU))))\n'
                        'sys.stderr.buffer.write(b"probe\\x00stderr")\n'
                        'sys.exit(7)\n')
        java.chmod(0o755)
        hostile = '-XX:ActiveProcessorCount=256 -XX:+UseParallelGC'
        with patch.dict(os.environ, JAVA_HOME=str(jdk), DAWN_SEED_CHAIN='jar',
                        DAWN_JVM_OPTS=hostile):
            result = oracle([str(launcher), 'doc', 'source.dawn'])
            assert os.environ['DAWN_JVM_OPTS'] == hostile
        assert (result.returncode, result.stderr) == (7, b'probe\x00stderr'), result
        value = json.loads(result.stdout)
        options = value['args'][:value['args'].index('-jar')]
        assert [x for x in options if x.startswith('-XX:ActiveProcessorCount=')] == [
            '-XX:ActiveProcessorCount=2'], options
        assert '-XX:+UseSerialGC' in options and '-XX:+UseParallelGC' not in options
        assert value['args'][-2:] == ['doc', 'source.dawn'], value
        assert value['limit'] == [30, 31], value
    print('OK doc JVM oracle: bounded processors, caller isolation, CPU allowance, bytes/status')


if __name__ == '__main__':
    from doc_metadata import ROOT, jvm_oracle
    verify_oracle(jvm_oracle, ROOT)
