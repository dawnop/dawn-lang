#!/usr/bin/env python3
"""Detect whether a site command, or any process it starts, executes Java.

D12-3 (docs/site-prepare-native-design.md) removes JVM execution from site
preparation and consumption. "Does not run Java" is a claim about a whole
process tree, so it is checked by watching the tree, not by reading the
scripts: a jar export three calls away is invisible to grep and obvious to an
exec trace. Two layers, because neither is enough alone:

  sentinel  executables named java, javac, javap, jar and jshell in a private
            directory that comes first on PATH and is JAVA_HOME. Running one
            records the call and exits 97. bin/dawn picks $JAVA_HOME/bin/java,
            so its JVM selection lands here. Works on any machine, but a script
            that calls a JDK by absolute path walks around it.
  trace     `strace -f -e trace=execve,execveat` over the whole tree. An exec is
            Java when the program's base name is a JDK launcher, when its argv
            carries -jar (a renamed java), or when the program lives in a JVM
            home (the caller's JAVA_HOME, a /jvm/ directory, a graalvm
            directory). Catches the absolute path; needs strace.

The GitHub ubuntu-24.04 image does not list strace and this check does not
change the workflow, so the per-push self-test proves the sentinel layer on
real processes and the trace rules on recorded traces, and runs the real trace
controls only where strace exists, saying SKIP otherwise. Qualification runs
pass --trace require.

Self-test before verdicts: every positive control must be caught, every native
control must stay clean, and every rule, the PATH and JAVA_HOME halves of the
sentinel and strace's -f must each be load-bearing (switched off one at a
time, a positive control escapes). A detector that cannot go red proves
nothing about a green.

Scenarios record what the current tree is expected to do. K4 moved the gpu-map
harness off the JVM, so every scenario here is now an assertion that no Java
runs; `scenario` fails if the outcome changes in either direction, which is how
a return to the JVM is refused and how the next knife is made to state its
effect in the same change.

    python3 site/no-java-trace.py selftest
    python3 site/no-java-trace.py observe [--trace auto|require|off] [--no-sentinel] -- CMD...
    python3 site/no-java-trace.py scenario NAME [--strict]
"""

import argparse
import ast
import dataclasses
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
LAUNCHERS = frozenset({'java', 'javac', 'javap', 'javaw', 'jar', 'jshell', 'jlink',
                       'jmod', 'jdeps', 'jcmd', 'jdb', 'jpackage', 'keytool'})
SENTINELS = ('java', 'javac', 'javap', 'jar', 'jshell')
SENTINEL_EXIT = 97
QUOTED = r'"(?:[^"\\]|\\.)*"'
EXEC = re.compile(r'^(?:\d+\s+)?(execve|execveat)\((.*)$')


@dataclasses.dataclass(frozen=True)
class Rules:
    """Each detection rule, so the self-test can switch one off at a time."""
    launcher_name: bool = True
    jar_flag: bool = True
    jvm_home: bool = True


ALL = Rules()


@dataclasses.dataclass
class Report:
    returncode: int
    traced: bool
    execs: int
    findings: list
    sentinel_hits: list
    output: str

    @property
    def java(self):
        return bool(self.findings or self.sentinel_hits)

    def describe(self):
        lines = [f'exit {self.returncode}; '
                 + (f'{self.execs} exec(s) traced' if self.traced else 'not traced (no strace)')]
        for path, argv, reasons in self.findings:
            lines.append(f'  JAVA exec ({", ".join(reasons)}): {path} {shlex.join(argv[1:])[:300]}')
        for hit in self.sentinel_hits:
            lines.append(f'  JAVA sentinel: {hit[:300]}')
        if not self.java:
            lines.append('  no Java execution')
        return '\n'.join(lines)


def unquote(token):
    # strace prints C string escapes; a Python bytes literal reads the same set.
    return ast.literal_eval('b' + token).decode('utf-8', 'surrogateescape')


MISSING = re.compile(r'=\s*-1\s+(?:ENOENT|ENOTDIR)\b')
RESUMED = re.compile(r'^(\d+)\s+<\.\.\. execve(?:at)? resumed>')


def parse_trace(text):
    """[(program, argv)] for every exec attempt that found a program.

    A PATH search tries each directory in turn, and the attempts that find no
    file there (ENOENT, ENOTDIR) execute nothing; with the sentinel first on
    PATH every lookup of `sh` would otherwise count as a call into a JVM home.
    An attempt that did find a file counts whatever its result, finished or
    not. A record strace split in two is matched with its resumption by pid.
    """
    result, pending = [], {}
    for line in text.splitlines():
        line = line.strip()
        resumed = RESUMED.match(line)
        if resumed is not None:
            index = pending.pop(resumed[1], None)
            if index is not None and MISSING.search(line):
                result[index] = None
            continue
        match = EXEC.match(line)
        if match is None:
            continue
        rest = match[2]
        if match[1] == 'execveat':
            rest = rest.split(',', 1)[1].lstrip()
        program = re.match(QUOTED, rest)
        if program is None:
            raise ValueError('unreadable exec record: ' + line[:200])
        tail = rest[program.end():]
        argv_text = re.match(r',\s*\[(.*?)\](?:,|\s|$)', tail)
        argv = [unquote(t) for t in re.findall(QUOTED, argv_text[1])] if argv_text else []
        if MISSING.search(tail):
            continue
        if tail.rstrip().endswith('<unfinished ...>'):
            pid = line.split(None, 1)[0]
            if pid.isdigit():
                pending[pid] = len(result)
        result.append((unquote(program[0]), argv))
    return [item for item in result if item is not None]


def classify(program, argv, homes, rules=ALL):
    reasons = []
    if rules.launcher_name and Path(program).name in LAUNCHERS:
        reasons.append('JDK launcher name')
    if rules.jar_flag and '-jar' in argv[1:]:
        reasons.append('-jar argument')
    if rules.jvm_home:
        parts = Path(program).parts
        absolute = Path(os.path.normpath(program)) if os.path.isabs(program) else None
        if 'jvm' in parts or any(p.startswith('graalvm') for p in parts) or (
                absolute is not None and any(h == absolute or h in absolute.parents for h in homes)):
            reasons.append('JVM home')
    return reasons


def install_sentinels(work):
    home = work / 'sentinel-jdk'
    (home / 'bin').mkdir(parents=True)
    marker = work / 'sentinel.log'
    for name in SENTINELS:
        path = home / 'bin' / name
        path.write_text('#!/bin/sh\n'
                        f'printf \'%s\\n\' "$0 $*" >> {shlex.quote(str(marker))}\n'
                        f'exit {SENTINEL_EXIT}\n')
        path.chmod(0o755)
    return home, marker


def observe(argv, *, cwd=ROOT, env=None, trace='auto', sentinel=True, sentinel_path=True,
            sentinel_home=True, follow=True, rules=ALL, quiet=True):
    """Run argv; report every Java execution in its process tree."""
    env = dict(os.environ if env is None else env)
    homes = [Path(os.path.normpath(env['JAVA_HOME']))] if os.path.isabs(env.get('JAVA_HOME', '')) else []
    strace = shutil.which('strace') if trace != 'off' else None
    if trace == 'require' and strace is None:
        raise SystemExit('error: --trace require, but strace is not installed')
    with tempfile.TemporaryDirectory(prefix='no-java-trace-') as temporary:
        work = Path(temporary)
        marker = work / 'sentinel.log'
        if sentinel:
            home, marker = install_sentinels(work)
            homes.append(home)
            if sentinel_path:
                env['PATH'] = str(home / 'bin') + os.pathsep + env.get('PATH', '')
            if sentinel_home:
                env['JAVA_HOME'] = str(home)
        log = work / 'exec.trace'
        command = [str(a) for a in argv]
        if strace:
            command = [strace, *(['-f'] if follow else []), '-qq', '-s', '4096',
                       '-e', 'trace=execve,execveat', '-o', str(log), '--', *command]
        out = None if not quiet else work / 'output.log'
        if out is None:
            returncode = subprocess.run(command, cwd=cwd, env=env).returncode
            output = ''
        else:
            with open(out, 'wb') as stream:
                returncode = subprocess.run(command, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                            stdout=stream, stderr=subprocess.STDOUT).returncode
            output = out.read_bytes().decode('utf-8', 'replace')
        execs = parse_trace(log.read_text('utf-8', 'surrogateescape')) if strace else []
        findings = [(p, a, r) for p, a in execs if (r := classify(p, a, homes, rules))]
        hits = marker.read_text().splitlines() if marker.exists() else []
        return Report(returncode, strace is not None, len(execs), findings, hits, output)


# ---- self-test ----

RECORDED = {
    # name: (trace line, the rule that must catch it, or None for native)
    'absolute launcher': ('101 execve("/opt/jdk-21.0.2/bin/java", '
                          '["java", "-version"], 0x7ffd /* 40 vars */) = 0', 'launcher_name'),
    'renamed launcher': ('102 execve("/tmp/x/runner", ["runner", "-jar", "a.jar"], '
                         '0x7ffd /* 40 vars */) = 0', 'jar_flag'),
    'tool in a JVM home': ('103 execve("/usr/lib/jvm/jdk-21/lib/jspawnhelper", '
                           '["jspawnhelper"], 0x7ffd /* 3 vars */) = 0', 'jvm_home'),
    'execveat form': ('104 execveat(AT_FDCWD, "/x/bin/javac", ["javac", "A.java"], '
                      '0x7ffd /* 3 vars */, 0) = 0', 'launcher_name'),
    'unfinished record': ('105 execve("/x/bin/jar", ["jar", "tf", "a.jar"], 0x7ffd /* 3 vars */ '
                          '<unfinished ...>', 'launcher_name'),
    'escaped path': ('106 execve("/x/a\\"b/javap", ["javap", "-c"], 0x7ffd /* 3 vars */) = 0',
                     'launcher_name'),
    'missing program in a JVM home': ('112 execve("/usr/lib/jvm/jdk-21/bin/sh", ["sh", "-c", "x"], '
                                      '0x7ffd /* 3 vars */) = -1 ENOENT (No such file or directory)', None),
    'native compiler': ('107 execve("/w/site/build/native/dawnc", ["dawnc", "doc", "--stdlib"], '
                        '0x7ffd /* 3 vars */) = 0', None),
    'C compiler': ('108 execve("/usr/lib/llvm-18/bin/clang", ["clang", "-c", "javascript.c"], '
                   '0x7ffd /* 3 vars */) = 0', None),
    'node with a jar-like name': ('109 execve("/usr/bin/node", ["node", "jar.mjs", "--jarfile"], '
                                  '0x7ffd /* 3 vars */) = 0', None),
}


def check(condition, label, failures, passed):
    (passed if condition else failures).append(label)


def recorded_controls(failures, passed):
    """Every rule on recorded traces; runs everywhere, strace or not.

    Each Java record is built so that exactly one rule catches it: that rule
    alone must catch it and every other rule together must not, which is what
    makes the rule load-bearing rather than shadowed by a neighbour.
    """
    names = ('launcher_name', 'jar_flag', 'jvm_home')
    for name, (line, rule) in RECORDED.items():
        parsed = parse_trace(line)
        if rule is None and 'ENOENT' in line:
            check(parsed == [], f'recorded {name}: not an execution', failures, passed)
            continue
        check(len(parsed) == 1, f'recorded {name}: parsed', failures, passed)
        if len(parsed) != 1:
            continue
        program, argv = parsed[0]
        if rule is None:
            check(not classify(program, argv, []), f'recorded {name}: clean', failures, passed)
            continue
        only = Rules(**{r: r == rule for r in names})
        without = dataclasses.replace(ALL, **{rule: False})
        check(bool(classify(program, argv, [], only)), f'recorded {name}: caught by {rule}',
              failures, passed)
        check(not classify(program, argv, [], without), f'recorded {name}: escapes without {rule}',
              failures, passed)
    check(parse_trace('111 execve("/x/a\\"b/javap", ["javap"], 0x0 /* 0 vars */) = 0')[0][0]
          == '/x/a"b/javap', 'recorded escape decoding', failures, passed)
    split = ('113 execve("/usr/lib/jvm/jdk-21/bin/java", ["java"], 0x0 /* 0 vars */ <unfinished ...>\n'
             '114 execve("/usr/bin/true", ["true"], 0x0 /* 0 vars */) = 0\n'
             '113 <... execve resumed>) = -1 ENOENT (No such file or directory)\n'
             '115 execve("/opt/jdk/bin/java", ["java"], 0x0 /* 0 vars */ <unfinished ...>\n'
             '115 <... execve resumed>) = 0\n')
    check([p for p, _ in parse_trace(split)] == ['/usr/bin/true', '/opt/jdk/bin/java'],
          'recorded split records: matched by pid', failures, passed)
    try:
        parse_trace('110 execve(garbled')
    except ValueError:
        passed.append('recorded garbled exec: refused')
    else:
        failures.append('recorded garbled exec: refused')


def native_controls(failures, passed, trace):
    controls = {'true': ['/bin/true'], 'python': [sys.executable, '-c', 'pass'],
                'shell pipeline': ['sh', '-c', 'ls / | wc -l > /dev/null'],
                # execvp tries the sentinel directory first and finds nothing.
                'PATH search past the sentinel': [sys.executable, '-c',
                                                  'import subprocess; subprocess.run(["true"], check=True)']}
    dawnc = os.environ.get('DAWNC_BIN')
    if not dawnc:
        run = subprocess.run([sys.executable, 'site/inputs.py', 'check'], cwd=ROOT,
                             capture_output=True, text=True)
        dawnc = run.stdout.strip() if run.returncode == 0 else None
    if dawnc and os.path.isfile(dawnc) and os.access(dawnc, os.X_OK):
        controls['dawnc --version'] = [dawnc, '--version']
    else:
        print('SKIP: native dawnc control (no prepared dawnc; run site/prepare.sh)')
    for name, argv in controls.items():
        report = observe(argv, trace=trace)
        check(report.returncode == 0 and not report.java, f'native {name}: clean', failures, passed)


def stand_in_jdk(work):
    """A JDK look-alike whose launchers exit 0: what a mutant escapes to.

    Without it a mutant would run whatever real JDK the machine has, or fail
    with 127 where there is none; either way the result would depend on the
    host rather than on the half of the sentinel that was switched off.
    """
    home = work / 'stand-in-jdk'
    (home / 'bin').mkdir(parents=True)
    for name in SENTINELS:
        path = home / 'bin' / name
        path.write_text('#!/bin/sh\nexit 0\n')
        path.chmod(0o755)
    return home


def sentinel_controls(failures, passed):
    launcher = ('JAVA=java\n'
                'if [ -n "$JAVA_HOME" ] && [ -x "$JAVA_HOME/bin/java" ]; then JAVA="$JAVA_HOME/bin/java"; fi\n'
                'exec "$JAVA" -jar /nonexistent.jar --version\n')
    positives = {
        'PATH java': (['sh', '-c', 'java -version'], 'sentinel_path'),
        'JAVA_HOME java': (['sh', '-c', '"$JAVA_HOME/bin/java" -version'], 'sentinel_home'),
        'nested javac': ([sys.executable, '-c',
                          'import subprocess; subprocess.run(["bash", "-c", "javac A.java"])'],
                         'sentinel_path'),
        'launcher-shaped selection': (['sh', '-c', launcher], 'sentinel_home'),
    }
    with tempfile.TemporaryDirectory(prefix='no-java-stand-in-') as temporary:
        home = stand_in_jdk(Path(temporary))
        env = dict(os.environ, JAVA_HOME=str(home),
                   PATH=str(home / 'bin') + os.pathsep + os.environ.get('PATH', ''))
        for name, (argv, half) in positives.items():
            report = observe(argv, env=env, trace='off')
            # A caller may ignore the child's status (the nested control does);
            # the record of the call is the verdict, not the exit code.
            check(bool(report.sentinel_hits), f'sentinel {name}: caught', failures, passed)
            mutant = observe(argv, env=env, trace='off', **{half: False})
            check(not mutant.sentinel_hits and mutant.returncode == 0,
                  f'sentinel {name}: escapes without {half}', failures, passed)


def trace_controls(failures, passed):
    with tempfile.TemporaryDirectory(prefix='no-java-fake-jdk-') as temporary:
        work = Path(temporary)
        script = '#!/bin/sh\nexit 0\n'
        fake = {'absolute java': work / 'elsewhere/bin/java',
                'renamed runner': work / 'tools/runner',
                'graalvm tool': work / 'graalvm-ce-21/lib/helper'}
        for path in fake.values():
            path.parent.mkdir(parents=True)
            path.write_text(script)
            path.chmod(0o755)
        positives = {
            'absolute java off PATH': [str(fake['absolute java']), '-version'],
            'renamed java with -jar': [str(fake['renamed runner']), '-jar', 'a.jar'],
            'tool in a graalvm home': [str(fake['graalvm tool'])],
        }
        for name, argv in positives.items():
            report = observe(argv, trace='require')
            check(bool(report.findings) and not report.sentinel_hits, f'trace {name}: caught', failures, passed)
        nested = [sys.executable, '-c',
                  f'import subprocess; subprocess.run(["sh", "-c", {str(fake["absolute java"])!r}])']
        report = observe(nested, trace='require')
        check(bool(report.findings), 'trace nested absolute java: caught', failures, passed)
        mutant = observe(nested, trace='require', follow=False)
        check(not mutant.findings, 'trace nested absolute java: escapes without -f', failures, passed)


def run_redeploy_fixture(redeploy_text=None, *, trace='auto', sentinel=True):
    """Run site/redeploy.sh in an offline throwaway git repo and watch its tree.

    Remote commands (ssh, rsync) and network CDN calls (verify, purge) are
    stubbed while scripts/site-cdn.py plan runs for real; site/build.sh is a
    local stub that records DAWN_SEED_CHAIN and emits valid wasm + playground
    HTML so the full redeploy script executes end-to-end without touching a
    server or requiring a wasm toolchain.
    """
    with tempfile.TemporaryDirectory(prefix='no-java-redeploy-') as temporary:
        work = Path(temporary)
        repo = work / 'repo'
        shims = work / 'shims'
        home = work / 'home'
        for sub in ('site', 'scripts', 'selfhost/src'):
            (repo / sub).mkdir(parents=True)
        shims.mkdir(parents=True)
        home.mkdir(parents=True)
        for name in ('ssh', 'rsync'):
            shim = shims / name
            shim.write_text('#!/bin/sh\nexit 0\n')
            shim.chmod(0o755)
        shutil.copy2(ROOT / 'scripts/repo.env', repo / 'scripts/repo.env')
        shutil.copy2(ROOT / 'scripts/deploy-backup.sh', repo / 'scripts/deploy-backup.sh')
        shutil.copy2(ROOT / 'scripts/site-cdn.py', repo / 'scripts/site-cdn-real.py')
        (repo / 'scripts/site-cdn.py').write_text(
            'import os, subprocess, sys\n'
            'cmd = sys.argv[1] if len(sys.argv) > 1 else ""\n'
            'if cmd in ("check-cf", "plan"):\n'
            '    real = os.path.join(os.path.dirname(os.path.abspath(__file__)), "site-cdn-real.py")\n'
            '    sys.exit(subprocess.call([sys.executable, "-B", real] + sys.argv[1:]))\n'
        )
        redeploy_path = repo / 'site/redeploy.sh'
        if redeploy_text is None:
            shutil.copy2(ROOT / 'site/redeploy.sh', redeploy_path)
        else:
            redeploy_path.write_text(redeploy_text)
        redeploy_path.chmod(0o755)
        (repo / 'selfhost/src/version.dawn').write_text('pub const VERSION: String = "9.9.9"\n')
        build_stub = repo / 'site/build.sh'
        build_stub.write_text(
            '#!/bin/sh\n'
            'set -eu\n'
            'sleep 0.05\n'
            'printf \'%s\' "${DAWN_SEED_CHAIN+set:$DAWN_SEED_CHAIN}" >"$REDEPLOY_CHAIN_LOG"\n'
            'mkdir -p site/build/tea site/dist/assets site/dist/zh\n'
            'for name in counter todo search; do\n'
            '  printf \'\\000asm\\001\\000\\000\\000\' >"site/build/tea/$name.wasm"\n'
            '  printf \'\\000asm\\001\\000\\000\\000\' >"site/dist/assets/tea-$name.wasm"\n'
            'done\n'
            'printf \'<div data-endpoint="%s/api/run"></div>\\n\' "$DAWN_SITE_PLAY_ORIGIN" >site/dist/playground.html\n'
            'printf \'<div data-endpoint="%s/api/run"></div>\\n\' "$DAWN_SITE_PLAY_ORIGIN" >site/dist/zh/playground.html\n'
        )
        build_stub.chmod(0o755)
        git = ['git', '-C', str(repo)]
        subprocess.run(git + ['init', '-q'], check=True)
        subprocess.run(git + ['config', 'gc.auto', '0'], check=True)
        git_cfg = ['-c', 'user.name=t', '-c', 'user.email=t@t',
                   '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=/dev/null']
        subprocess.run(git + git_cfg + ['add', '-A'], check=True)
        subprocess.run(git + git_cfg + ['commit', '-q', '-m', 'fixture'], check=True)
        head_sha = subprocess.check_output(git + ['rev-parse', 'HEAD'], text=True).strip()
        chain_log = work / 'chain.log'
        path_dirs = [str(shims)]
        py_dir = str(Path(sys.executable).resolve().parent)
        if py_dir not in ('/usr/bin', '/bin'):
            path_dirs.append(py_dir)
        path_dirs.extend(['/usr/bin', '/bin'])
        env = {
            'PATH': os.pathsep.join(path_dirs),
            'HOME': str(home),
            'DEPLOY_USER': 'u',
            'DEPLOY_HOST': 'origin.example.test',
            'DAWN_DEPLOY_COMMIT': head_sha,
            'DAWN_SITE_PLAY_ORIGIN': 'https://play.example.test',
            'DAWN_SITE_CDN': 'none',
            'REDEPLOY_CHAIN_LOG': str(chain_log),
        }
        report = observe(['bash', str(redeploy_path)], cwd=repo, env=env,
                         trace=trace, sentinel=sentinel)
        chain_val = chain_log.read_text().strip() if chain_log.exists() else ''
        return report, chain_val


def redeploy_controls(failures, passed, trace):
    """site/redeploy.sh must stay Java-free and must not export DAWN_SEED_CHAIN=jar."""
    report, chain_val = run_redeploy_fixture(trace=trace)
    check(report.returncode == 0 and '=== done ===' in report.output and not report.java and chain_val == '',
          'redeploy clean: no Java and no DAWN_SEED_CHAIN export', failures, passed)
    source = (ROOT / 'site/redeploy.sh').read_text()
    anchor = 'set -euo pipefail'
    check(source.count(anchor) == 1, 'redeploy mutant anchor present once', failures, passed)
    if source.count(anchor) == 1:
        mut_chain = source.replace(anchor, anchor + '\nexport DAWN_SEED_CHAIN=jar', 1)
        _, mut_chain_val = run_redeploy_fixture(mut_chain, trace='off')
        check(mut_chain_val == 'set:jar', 'redeploy mutant (export DAWN_SEED_CHAIN=jar): caught',
              failures, passed)
        mut_java = source.replace(anchor, anchor + '\njava -version || true', 1)
        mut_report, _ = run_redeploy_fixture(mut_java, trace=trace)
        caught = bool(mut_report.sentinel_hits) and (trace != 'require' or bool(mut_report.findings))
        check(caught, 'redeploy mutant (java exec): caught', failures, passed)


def selftest():
    failures, passed = [], []
    recorded_controls(failures, passed)
    sentinel_controls(failures, passed)
    if shutil.which('strace'):
        native_controls(failures, passed, 'require')
        trace_controls(failures, passed)
        redeploy_controls(failures, passed, 'require')
    else:
        native_controls(failures, passed, 'off')
        redeploy_controls(failures, passed, 'off')
        print('SKIP: real exec-trace controls (strace is not installed); recorded traces still checked')
    for label in failures:
        print('FAIL: ' + label)
    if failures:
        raise SystemExit(f'no-Java detector self-test: {len(failures)} control(s) failed')
    print(f'OK: no-Java detector, {len(passed)} controls')


# ---- scenarios ----

def prepared_dawnc():
    run = subprocess.run([sys.executable, 'site/inputs.py', 'check'], cwd=ROOT,
                         capture_output=True, text=True)
    if run.returncode != 0:
        raise SystemExit('error: the site is not prepared; run site/prepare.sh first\n' + run.stderr)
    return run.stdout.strip()


# name: (argv, needs DAWNC_BIN from the prepared site, expected outcome, the knife that flips it)
SCENARIOS = {
    'prepare-hot': (['site/prepare.sh'], False, 'clean', None),
    # K3 built the site tool from the native-seed launcher instead of the JVM
    # emitter; a real miss (the receipt is deleted first) is an assertion too,
    # not only the cheap hot recheck above. Expensive under a full trace
    # (section 7.1): a real launcher invocation plus a live source rescan,
    # never run by the per-push self-test.
    'prepare-cold': (['site/prepare.sh'], False, 'clean', None),
    # K4 built the gpu-map harness natively; both of these are assertions now,
    # and a return to the JVM fails them without --strict.
    'gpu-map': ([sys.executable, 'site/gpu-map/record.py'], True, 'clean', None),
    'build': (['site/build.sh'], False, 'clean', None),
    # Prints a CI cache key from the source tree alone, before any restore: its
    # whole exec set must stay shell tools, python3 and git, never ./bin/dawn
    # (D12-3 K5 retired the source stamp it used to ask the launcher for).
    'cache-keys': (['bash', 'site/cache-keys.sh'], False, 'clean', None),
    # D12-4a removed the dead DAWN_SEED_CHAIN=jar pin from site/redeploy.sh;
    # offline fixture verifies zero Java execution and no JAR chain export.
    'redeploy': (None, False, 'clean', None),
}


def scenario(name, strict, trace):
    argv, with_dawnc, expected, knife = SCENARIOS[name]
    if name == 'redeploy':
        report, chain_val = run_redeploy_fixture(trace=trace)
        outcome = 'java' if (report.java or chain_val == 'set:jar') else 'clean'
        print(f'scenario {name}: {outcome}; chain={chain_val or "unset"}; ' + report.describe())
        if report.returncode != 0 and not report.java:
            print(report.output[-3000:])
            raise SystemExit(f'scenario {name}: command failed without Java execution')
        if chain_val != '':
            raise SystemExit(f'FAIL: scenario {name} exported DAWN_SEED_CHAIN ({chain_val})')
        if report.java:
            raise SystemExit(f'FAIL: scenario {name} executed Java')
        if '=== done ===' not in report.output:
            raise SystemExit(f'FAIL: scenario {name} did not finish redeploy')
        print(f'OK: scenario {name} executed no Java and exported no DAWN_SEED_CHAIN')
        return
    env = dict(os.environ)
    if with_dawnc:
        env['DAWNC_BIN'] = prepared_dawnc()
    elif name == 'prepare-hot':
        prepared_dawnc()
    elif name == 'prepare-cold':
        # A miss needs a prior successful preparation to know deleting the
        # receipt creates one, rather than exercising an unprepared checkout.
        prepared_dawnc()
        (ROOT / 'site/build/native/dawnc.tool.json').unlink()
    report = observe(argv, env=env, trace=trace)
    outcome = 'java' if report.java else 'clean'
    print(f'scenario {name}: {outcome}; ' + report.describe())
    if report.returncode != 0 and not report.java:
        print(report.output[-3000:])
        raise SystemExit(f'scenario {name}: command failed without Java execution')
    if strict:
        if report.java:
            raise SystemExit(f'FAIL: scenario {name} executed Java')
        print(f'OK: scenario {name} executed no Java')
        return
    if outcome != expected:
        raise SystemExit(f'FAIL: scenario {name} expected {expected}, got {outcome}; '
                         'update SCENARIOS in the change that moved it')
    if expected == 'java':
        print(f'KNOWN RED until {knife}: scenario {name} executes Java (docs/site-prepare-native-design.md)')
    else:
        print(f'OK: scenario {name} executed no Java')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)
    sub.add_parser('selftest')
    obs = sub.add_parser('observe')
    obs.add_argument('--trace', choices=('auto', 'require', 'off'), default='auto')
    obs.add_argument('--no-sentinel', action='store_true')
    obs.add_argument('argv', nargs=argparse.REMAINDER)
    sce = sub.add_parser('scenario')
    sce.add_argument('name', choices=sorted(SCENARIOS))
    sce.add_argument('--strict', action='store_true')
    sce.add_argument('--trace', choices=('auto', 'require', 'off'), default='auto')
    args = parser.parse_args()
    if args.command == 'selftest':
        selftest()
    elif args.command == 'observe':
        argv = args.argv[1:] if args.argv[:1] == ['--'] else args.argv
        if not argv:
            parser.error('observe needs a command after --')
        if args.no_sentinel and args.trace != 'require':
            parser.error('--no-sentinel needs --trace require: nothing else would see Java')
        report = observe(argv, trace=args.trace, sentinel=not args.no_sentinel, quiet=False)
        print(report.describe())
        return 1 if report.java else report.returncode
    else:
        scenario(args.name, args.strict, args.trace)
    return 0


if __name__ == '__main__':
    sys.exit(main())
