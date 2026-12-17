#!/usr/bin/env python3
"""Keep site consumption separate from compiler and raw metadata preparation.

Receipts bind bytes and complete SourcePlan input trees rather than mtimes or
versions. Documentation is always regenerated in fresh staging; its receipt
is a sidecar, so the compiler's JSON contract remains the only document schema.
"""
import argparse
import concurrent.futures
import contextlib
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parent.parent
NATIVE = ROOT / 'site/build/native'
TOOL = NATIVE / 'dawnc.tool.json'
PREPARE_LOCK = ROOT / 'site/build/.prepare.lock'
PREPARED = ROOT / 'site/build/prepared.json'
DATA = ROOT / 'site/build/java-metadata/manifest.json'
LOCK = ROOT / 'site/java-metadata.lock.json'
TOOL_SCHEMA = 'dawn-doc-tool-v3'
PREPARED_SCHEMA = 'dawn-site-prepared-v2'
# site/native_tool.py is its own producer fingerprint even though it is run
# out of process: a change there changes what the tool receipt attests.
RECIPE = ['site/inputs.py', 'site/native_tool.py', 'site/prepare.sh', 'site/dawnc.sh', 'bin/dawn',
          'scripts/native-seed-chain.py', 'scripts/native_seed/launcher.py', 'scripts/fetch_transport_core.py']
TOOL_FILES = frozenset({'dawnc', 'chain-receipt.json', 'generation.json', 'committed.json'})
TOOL_FIELDS = frozenset({
    'schema', 'backend', 'producer', 'execution', 'source_commit',
    'compilation', 'compilation_sha256', 'compilation_without_toolchain_sha256',
    'generation', 'binary', 'controls', 'recipe', 'capture_before',
})
CORRUPT_HINT = 'delete site/build/native/tools and site/build/native/dawnc.tool.json, then rerun site/prepare.sh'
SHA_RE = re.compile('[0-9a-f]{64}')
COMMIT_RE = re.compile('[0-9a-f]{40}')
BUILD_ID_RE = re.compile('b1:[0-9a-f]{64}')


class Stale(ValueError):
    """A receipt that is legitimately out of date, which preparation rebuilds.

    Separated from every other refusal because the two must not share an
    answer: an integrity failure that is treated as a miss is repaired by
    rebuilding, which is how a corrupt prepared directory becomes an attested
    one (docs/site-prepare-native-design.md section 2.4). A consumer refuses
    both; only prepare tells them apart, and it rebuilds on this one alone.
    """


def require(ok, message):
    if not ok:
        raise ValueError(message)


def corrupt(ok, message):
    if not ok:
        raise ValueError(message + '; ' + CORRUPT_HINT)


def fresh(ok, message):
    if not ok:
        raise Stale(message)


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'),
                      ensure_ascii=False, allow_nan=False).encode()


def identity(value):
    return sha(canonical(value))


def native_identity(value):
    # native_seed.contract.canonical ends its bytes with a newline, and the
    # compilation digests in the receipt are taken over those bytes.
    return sha(canonical(value) + b'\n')


def write_json(path, value):
    path.write_bytes(canonical(value) + b'\n')


def fsync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def atomic_write_json(path, value):
    # The tool receipt is the one commit point of a cold or controls-only
    # prepare (docs/site-prepare-native-design.md section 2.3 steps 5 and 6):
    # a reader must never observe a partially written one.
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(dir=path.parent, prefix='.tool-')
    name = Path(name)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(canonical(value) + b'\n')
            out.flush()
            os.fsync(out.fileno())
        os.replace(name, path)
        fsync_dir(path.parent)
    except BaseException:
        name.unlink(missing_ok=True)
        raise


@contextlib.contextmanager
def prepare_lock():
    # Exclusive here, shared throughout build.sh (section 6 note 5): prepare's
    # cleanup of old tools/ directories must never race a build in progress.
    PREPARE_LOCK.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(PREPARE_LOCK, os.O_CREAT | os.O_RDWR, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def run_native_tool(*argv):
    # Isolated to a subprocess: native_tool.py importing native_seed.builder
    # installs a process-wide audit hook and patches os.open, written for the
    # builder's own read-boundary contract, not for what this module does.
    result = subprocess.run([sys.executable, '-B', str(ROOT / 'site/native_tool.py'), *argv],
                            cwd=ROOT, capture_output=True, text=True)
    require(result.returncode == 0,
            'native_tool.py ' + ' '.join(argv) + ': ' + result.stderr.strip())
    return json.loads(result.stdout)


def tool_binary():
    return NATIVE / read_json(TOOL)['binary']['path']


def read_json_bytes(raw):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, 'duplicate JSON key: ' + key)
            result[key] = value
        return result

    def reject_constant(token):
        raise ValueError('invalid JSON constant: ' + token)

    return json.loads(raw, object_pairs_hook=unique, parse_constant=reject_constant)


def read_json(path):
    return read_json_bytes(path.read_bytes())


def run(argv, **kwargs):
    return subprocess.run([str(x) for x in argv], cwd=ROOT, check=True, **kwargs)


def commit():
    return run(['git', 'rev-parse', 'HEAD'], capture_output=True,
               text=True).stdout.strip()


def safe(path):
    require(path.is_absolute(), 'input path must be absolute')
    for part in [path, *path.parents]:
        require(not part.is_symlink(), 'symbolic input: ' + str(part))
    return path


def file_record(path, label):
    safe(path)
    require(path.is_file(), 'missing regular input: ' + str(path))
    digest = hashlib.sha256()
    size = 0
    with path.open('rb') as stream:
        while chunk := stream.read(256 * 1024):
            digest.update(chunk)
            size += len(chunk)
    return {'path': label, 'size': size, 'sha256': digest.hexdigest()}


def file_sha(path):
    return file_record(path, '')['sha256']


def tree_records(path):
    safe(path)
    require(path.is_dir(), 'missing input tree: ' + str(path))
    result = []
    for base, dirs, files in os.walk(path, followlinks=False):
        for name in sorted(dirs + files):
            entry = Path(base) / name
            safe(entry)
            if not entry.is_dir():
                result.append(file_record(entry, entry.relative_to(path).as_posix()))
    return sorted(result, key=lambda item: item['path'])


def source_state(manifest):
    require(manifest.startswith('dawn-source-inputs-v1\n') and manifest.endswith('\n'),
            'invalid SourcePlan input manifest')
    lines = manifest.splitlines()[1:]
    require(lines and lines == sorted(set(lines)), 'invalid SourcePlan record order')
    states = []
    for line in lines:
        scope, kind, spelling = line.split('\t')
        require(scope in ('R', 'A') and kind in ('F', 'O', 'T'),
                'invalid SourcePlan input record')
        path = Path(spelling)
        require(str(path) == spelling and '..' not in path.parts,
                'noncanonical SourcePlan input path')
        require(path.is_absolute() == (scope == 'A'), 'invalid SourcePlan scope')
        path = path if scope == 'A' else ROOT / path
        safe(path)
        if kind == 'T':
            value = tree_records(path)
        elif kind == 'O' and not path.exists():
            value = None
        else:
            value = file_record(path, spelling)
        states.append({'record': line, 'value': value})
    # SourcePlan records dependency manifests and trees. Bind each optional
    # dependency lock too, including absence, without resolving dependencies.
    locks = []
    for line in lines:
        scope, kind, spelling = line.split('\t')
        if kind == 'F' and Path(spelling).name == 'dawn.toml':
            path = Path(spelling).with_name('dawn.lock')
            path = path if scope == 'A' else ROOT / path
            safe(path)
            locks.append({'path': str(path), 'value':
                          file_record(path, str(path)) if path.exists() else None})
    return identity({'manifest': manifest, 'inputs': states, 'locks': locks})


def plan(project):
    # The prepared driver answers this itself (`__source-inputs`, selfhost/src/
    # nmain.dawn). The helper program that used to answer it was compiled from
    # the same compiler-plan source by the same dawnc, so it was never a second
    # opinion; JVM agreement is now the site's explicit oracle instead
    # (scripts/site-dist-diff.sh, docs/site-prepare-native-design.md section 3).
    return run([tool_binary(), '__source-inputs', '--base', ROOT, project],
               capture_output=True, text=True).stdout


def recipe_records():
    return [file_record(ROOT / name, name) for name in RECIPE]


def recipe_sha(records=None):
    return identity(recipe_records() if records is None else records)


def capture_fields(value, recipe_digest):
    return {'compilation': value['compilation'],
            'compilation_sha256': value['compilation_sha256'],
            'compilation_without_toolchain_sha256': value['compilation_without_toolchain_sha256'],
            'controls': value['controls'],
            'development_cc': value['development_cc'],
            'recipe_sha256': recipe_digest}


def is_sha(value):
    return type(value) is str and SHA_RE.fullmatch(value) is not None


def sweep_staging():
    # A killed prepare leaves its staging directory behind. Safe to sweep only
    # under the exclusive prepare lock (section 2.4).
    if not NATIVE.is_dir():
        return
    for leftover in NATIVE.glob('.tool-staging-*'):
        if leftover.is_symlink() or leftover.is_file():
            leftover.unlink(missing_ok=True)
        elif leftover.is_dir():
            shutil.rmtree(leftover, ignore_errors=True)


def validate_tool_dir(tool_dir, expected_digests):
    tools_dir = NATIVE / 'tools'
    try:
        safe(tools_dir)
    except ValueError as error:
        corrupt(False, str(error))
    corrupt(tools_dir.is_dir(), 'missing site tools directory')
    for entry in sorted(tools_dir.iterdir()):
        corrupt(not entry.is_symlink() and entry.is_dir(),
                'unexpected entry in site tools directory: ' + entry.name)
    try:
        safe(tool_dir)
    except ValueError as error:
        corrupt(False, str(error))
    corrupt(tool_dir.is_dir(), 'missing prepared tool directory: ' + tool_dir.name)
    actual = set()
    for entry in sorted(tool_dir.iterdir()):
        corrupt(not entry.is_symlink(), 'symbolic link in prepared tool directory: ' + entry.name)
        corrupt(entry.is_file(), 'unexpected directory in prepared tool directory: ' + entry.name)
        actual.add(entry.name)
    missing = sorted(TOOL_FILES - actual)
    extra = sorted(actual - TOOL_FILES)
    corrupt(not missing, 'missing prepared tool artifact(s): ' + ', '.join(missing))
    corrupt(not extra, 'unexpected file(s) in prepared tool directory: ' + ', '.join(extra))
    binary = tool_dir / 'dawnc'
    corrupt(os.access(binary, os.X_OK), 'prepared native tool is not executable')
    corrupt(file_sha(binary) == expected_digests['dawnc'],
            'prepared driver is not the one the receipt attests')
    for name in ('chain-receipt.json', 'generation.json', 'committed.json'):
        corrupt(file_sha(tool_dir / name) == expected_digests[name],
                'prepared tool artifact disagrees with receipt: ' + name)


def validate_tool_receipt():
    """Reject a tool receipt that disagrees with itself or the prepared binary.

    Deliberately separate from the freshness comparison against the live tree
    (docs/site-prepare-native-design.md section 2.4): this alone decides
    whether a receipt is a usable starting point, so prepare can tell "stale
    but otherwise a sound record" from "not a record at all" without first
    forcing every staleness into the same full rebuild.
    """
    try:
        safe(TOOL)
    except ValueError as error:
        corrupt(False, str(error))
    corrupt(TOOL.is_file(), 'site tool receipt is not a regular file')
    raw = TOOL.read_bytes()
    try:
        tool = read_json_bytes(raw)
    except (UnicodeError, ValueError) as error:
        corrupt(False, 'invalid site tool receipt JSON: ' + str(error))
    corrupt(type(tool) is dict and 'schema' in tool, 'site tool receipt is missing schema')
    fresh(tool['schema'] == TOOL_SCHEMA,
          'site tool receipt is of another generation: ' + str(tool['schema']))
    corrupt(raw == canonical(tool) + b'\n', 'site tool receipt is not in canonical form')
    missing = sorted(TOOL_FIELDS - set(tool))
    extra = sorted(set(tool) - TOOL_FIELDS)
    corrupt(not missing, 'site tool receipt is missing field(s): ' + ', '.join(missing))
    corrupt(not extra, 'site tool receipt has unexpected field(s): ' + ', '.join(extra))
    corrupt(tool['backend'] == 'native' and tool['producer'] == 'native-launcher-generation-copy',
            'unsupported site tool receipt')
    execution = tool['execution']
    corrupt(type(execution) is dict and set(execution) == {'development', 'development_cc'} and
            execution['development'] is True and type(execution['development_cc']) is bool,
            'invalid tool execution record')
    corrupt(type(tool['source_commit']) is str and COMMIT_RE.fullmatch(tool['source_commit']) is not None,
            'invalid tool source commit')
    compilation = tool['compilation']
    corrupt(type(compilation) is dict and is_sha(tool['compilation_sha256']) and
            is_sha(tool['compilation_without_toolchain_sha256']),
            'invalid tool compilation identity')
    without = {k: v for k, v in compilation.items() if k != 'toolchain_sha256'}
    corrupt(tool['compilation_sha256'] == native_identity(compilation) and
            tool['compilation_without_toolchain_sha256'] == native_identity(without),
            'tool compilation digest disagrees with compilation object')
    generation = tool['generation']
    corrupt(type(generation) is dict and
            set(generation) == {'key', 'generation_json_sha256', 'committed_sha256', 'chain_receipt_sha256'} and
            all(is_sha(generation[k]) for k in generation),
            'invalid tool generation record')
    binary_rec = tool['binary']
    corrupt(type(binary_rec) is dict and set(binary_rec) == {'path', 'elf_sha256', 'build_id'} and
            binary_rec['path'] == 'tools/' + generation['key'] + '/dawnc' and
            is_sha(binary_rec['elf_sha256']) and
            type(binary_rec['build_id']) is str and BUILD_ID_RE.fullmatch(binary_rec['build_id']) is not None,
            'invalid tool binary record')
    controls = tool['controls']
    corrupt(type(controls) is dict and
            set(controls) == {'lock_sha256', 'revoked_sha256', 'history_sha256', 'seed_sha256'} and
            all(is_sha(controls[k]) for k in controls),
            'invalid tool controls record')
    comp_seed = compilation.get('seed', {}).get('seed', {}) if type(compilation.get('seed')) is dict else {}
    corrupt(type(comp_seed) is dict and controls['seed_sha256'] == comp_seed.get('sha256'),
            'tool controls seed disagrees with compilation seed')
    recipe = tool['recipe']
    corrupt(type(recipe) is list and len(recipe) == len(RECIPE) and
            all(type(item) is dict and set(item) == {'path', 'size', 'sha256'} and
                type(item['path']) is str and type(item['size']) is int and is_sha(item['sha256'])
                for item in recipe) and
            [item['path'] for item in recipe] == RECIPE,
            'invalid tool recipe record')
    # Receipt against itself first: preparation records this before building
    # and recomputes it after, so a difference means an input moved while it
    # ran and the receipt attests a tree that never existed.
    corrupt(tool['capture_before'] == capture_fields(
        dict(tool, development_cc=execution['development_cc']), identity(recipe)),
            'tool inputs moved during preparation')
    validate_tool_dir(NATIVE / 'tools' / generation['key'], {
        'dawnc': binary_rec['elf_sha256'],
        'chain-receipt.json': generation['chain_receipt_sha256'],
        'generation.json': generation['generation_json_sha256'],
        'committed.json': generation['committed_sha256'],
    })
    return tool


def check_tool():
    """Refuse a prepared driver that is not the attested one; report expiry as expiry.

    A receipt of another generation, or inputs that have moved since it was
    written, is expiry: the bytes on disk are still what preparation produced,
    they just no longer answer today's tree. Anything else is the receipt or
    the prepared directory disagreeing with itself, which no rebuild may paper
    over (docs/site-prepare-native-design.md section 2.4).
    """
    if not TOOL.exists() and not TOOL.is_symlink():
        raise Stale('no site tool receipt')
    tool = validate_tool_receipt()
    live = run_native_tool('capture')
    for key, value in {'compilation_without_toolchain_sha256': live['compilation_without_toolchain_sha256'],
                       'controls': live['controls'], 'recipe': recipe_records()}.items():
        fresh(tool[key] == value, 'stale site tool receipt: ' + key)
    return tool


def check_data(manifest=None):
    manifest = DATA if manifest is None else manifest
    lock = read_json(LOCK)
    safe(manifest)
    require(manifest.stat().st_size == lock['manifest_size'],
            'Java manifest does not match site lock')
    raw = safe(manifest).read_bytes()
    require(sha(raw) == lock['manifest_sha256'], 'Java manifest does not match site lock')
    data = read_json(manifest)
    for key in ('platform', 'modules', 'required_roots'):
        require(data[key] == lock[key], 'Java site lock mismatch: ' + key)
    expected = set()
    for entry in data['classes']:
        name = entry['path']
        require(name not in expected, 'duplicate class input: ' + name)
        expected.add(name)
        path = safe(manifest.parent / name)
        require(path.is_file(), 'missing regular input: ' + str(path))
        require(path.stat().st_size == entry['size'], 'Java class identity mismatch: ' + name)
        record = file_record(path, name)
        require(record['size'] == entry['size'] and record['sha256'] == entry['sha256'],
                'Java class identity mismatch: ' + name)
    actual = {record['path'] for record in tree_records(manifest.parent)}
    require(actual == expected | {manifest.name}, 'Java class directory inventory mismatch')
    return lock


def check_prepared():
    prepared = read_json(PREPARED)
    require(prepared['schema'] == PREPARED_SCHEMA, 'unsupported preparation receipt')
    require(prepared['tool_identity_sha256'] == file_sha(TOOL),
            'prepared tool receipt changed')
    require(prepared['java_manifest_sha256'] == file_sha(DATA),
            'prepared Java manifest changed')
    require(prepared['java_lock_sha256'] == file_sha(LOCK), 'prepared Java lock changed')
    check_tool()
    return check_data()


def cold_build_tool(capture_before):
    # The one place D12-3 invokes the native-seed launcher. staging is on the
    # same filesystem as NATIVE so the final promotion is a rename, never a
    # copy (docs/site-prepare-native-design.md section 2.3 steps 4 to 6).
    NATIVE.mkdir(parents=True, exist_ok=True)
    tools_dir = NATIVE / 'tools'
    tools_dir.mkdir(exist_ok=True)
    sweep_staging()
    staging = Path(tempfile.mkdtemp(prefix='.tool-staging-', dir=NATIVE))
    # Failed staging is intentionally preserved for diagnosis (section 2.3 step 6)
    # and never consulted by selection; the next locked prepare sweeps it.
    result = run_native_tool('build-tool', '--staging', str(staging))
    after_live = run_native_tool('capture', '--full')
    after_recipe = recipe_records()
    after_recipe_sha = identity(after_recipe)
    require(capture_fields(result, after_recipe_sha) == capture_before and
            capture_fields(after_live, after_recipe_sha) == capture_before,
            'build closure, control records or recipe moved during preparation; staging preserved at ' + str(staging))
    key = result['generation']['key']
    destination = tools_dir / key
    expected_digests = {
        'dawnc': result['binary']['elf_sha256'],
        'chain-receipt.json': result['generation']['chain_receipt_sha256'],
        'generation.json': result['generation']['generation_json_sha256'],
        'committed.json': result['generation']['committed_sha256'],
    }
    if destination.exists() or destination.is_symlink():
        # A killed prior attempt can leave the rename done but the receipt
        # unwritten; recovery must prove every artifact still agrees byte for
        # byte, never assume it and never overwrite it blind.
        validate_tool_dir(destination, expected_digests)
        shutil.rmtree(staging)
    else:
        fsync_dir(staging)
        os.rename(staging, destination)
        fsync_dir(tools_dir)
    previous_dir = None
    if TOOL.exists() and not TOOL.is_symlink():
        try:
            previous_dir = (NATIVE / read_json(TOOL)['binary']['path']).parent
        except (ValueError, KeyError, TypeError, OSError):
            previous_dir = None
    tool = {
        'schema': TOOL_SCHEMA, 'backend': 'native', 'producer': 'native-launcher-generation-copy',
        'execution': {'development': True, 'development_cc': result['development_cc']},
        'source_commit': result['source_commit'],
        'compilation': result['compilation'], 'compilation_sha256': result['compilation_sha256'],
        'compilation_without_toolchain_sha256': result['compilation_without_toolchain_sha256'],
        'generation': result['generation'],
        'binary': {'path': 'tools/' + key + '/dawnc', 'elf_sha256': result['binary']['elf_sha256'],
                   'build_id': result['binary']['build_id']},
        'controls': result['controls'], 'recipe': after_recipe,
        'capture_before': capture_before,
    }
    atomic_write_json(TOOL, tool)
    keep = {destination.name}
    if previous_dir is not None and previous_dir.parent == tools_dir:
        keep.add(previous_dir.name)
    for entry in tools_dir.iterdir():
        if entry.is_dir() and not entry.is_symlink() and entry.name not in keep:
            shutil.rmtree(entry)
    for legacy in ('dawnc', 'dawnc.stamp', 'site_source_inputs'):
        (NATIVE / legacy).unlink(missing_ok=True)


def prepare_tool():
    # Only a receipt of another generation, or no receipt at all, is treated
    # as "nothing usable, proceed cold": every other failure here is the
    # receipt or prepared directory disagreeing with itself, which must
    # refuse exactly as check_tool() does, never be rebuilt over in silence
    # (docs/site-prepare-native-design.md section 2.4).
    tool = None
    if TOOL.exists() or TOOL.is_symlink():
        try:
            tool = validate_tool_receipt()
        except Stale:
            tool = None
    live = run_native_tool('capture', '--full')
    live_recipe = recipe_records()
    capture_before = capture_fields(live, identity(live_recipe))
    if (tool is not None and tool['compilation_sha256'] == live['compilation_sha256'] and
            tool['recipe'] == live_recipe and tool['execution']['development_cc'] == live['development_cc']):
        probed = run_native_tool('probe-binary', '--binary', str(NATIVE / tool['binary']['path']))
        corrupt(probed['elf_sha256'] == tool['binary']['elf_sha256'] and
                probed['build_id'] == tool['binary']['build_id'],
                'prepared driver build ID or bytes disagree with receipt')
        if tool['controls'] != live['controls']:
            # Legitimate staleness confined to control records that name no new
            # seed or binary (docs/site-prepare-native-design.md section 2.4):
            # capture --full already verified the lock chain and refused a
            # revoked seed, so only the controls field is rewritten in place.
            refreshed = dict(tool, controls=live['controls'],
                             capture_before=dict(tool['capture_before'], controls=live['controls']))
            atomic_write_json(TOOL, refreshed)
        sweep_staging()
        check_tool()
        return
    cold_build_tool(capture_before)
    check_tool()


def prepare(jdk):
    with prepare_lock():
        prepare_tool()
        if DATA.parent.exists():
            check_data()
        else:
            require(jdk is not None, 'metadata preparation requires --jdk or JAVA_HOME')
            spec = importlib.util.spec_from_file_location(
                'java_prepare', ROOT / 'scripts/java-metadata/prepare.py')
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)
            module.prepare(jdk, DATA.parent)
            check_data()
        atomic_write_json(PREPARED, {
            'schema': PREPARED_SCHEMA,
            'tool_identity_sha256': file_sha(TOOL),
            'java_manifest_sha256': file_sha(DATA),
            'java_lock_sha256': file_sha(LOCK),
        })
    print('OK: native site tool and locked raw Java metadata prepared')


def targets(lock):
    actual = sorted(path.parent.name for path in (ROOT / 'packages').glob('*/dawn.toml'))
    require(actual == lock['packages'], 'site package inventory differs from reviewed lock')
    require(set(lock['java_targets']) <= set(actual), 'unknown Java documentation target')
    result = []
    for name in actual:
        directory = 'packages/' + name
        manifest = tomllib.loads((ROOT / directory / 'dawn.toml').read_text())
        inputs = plan(directory)
        argv = ['doc']
        if name in lock['java_targets']:
            argv += ['--java-signatures', str(DATA)]
        argv += [directory]
        result.append({
            'directory': directory, 'name': manifest['name'],
            'version': manifest.get('version'), 'use_as': name.replace('-', '_'),
            'argv': argv, 'source_inputs': inputs,
            'source_inputs_sha256': source_state(inputs),
            'output': 'packages/' + name + '.json',
        })
    return result


def doc(argv, path):
    with path.open('wb') as out:
        run([tool_binary(), *argv], stdout=out)
    value = read_json(path)
    schema = 'dawn-doc-stdlib-v1' if argv == ['doc', '--stdlib'] else 'dawn-doc-project-v1'
    check_doc(value, schema)
    return schema


def check_doc(value, schema):
    keys = {'modules'} if schema == 'dawn-doc-project-v1' else {'groups', 'traits', 'modules'}
    require(schema in ('dawn-doc-project-v1', 'dawn-doc-stdlib-v1'), 'unknown doc schema')
    require(isinstance(value, dict) and set(value) == keys
            and all(isinstance(value[k], list) for k in keys), 'invalid documentation schema')


def generate_packages(items, directory):
    directory.mkdir(parents=True, exist_ok=False)
    def generate(item):
        item['doc_schema'] = doc(item['argv'], directory / Path(item['output']).name)
    jobs = int(os.environ.get('SITE_DOC_JOBS', '2'))
    require(1 <= jobs <= 2, 'SITE_DOC_JOBS must be 1 or 2')
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as executor:
        list(executor.map(generate, items))


def check_bundle(directory):
    lock = check_prepared()
    receipt = read_json(directory / 'receipt.json')
    require(receipt['schema'] == 'dawn-doc-bundle-v1', 'unsupported doc bundle receipt')
    require(receipt['source_commit'] == commit(), 'doc bundle source commit changed')
    require(receipt['tool_identity_sha256'] == file_sha(TOOL), 'doc tool identity changed')
    require(receipt['java_manifest_sha256'] == file_sha(DATA), 'doc Java identity changed')
    require(receipt['stdlib_sha256'] == identity(tree_records(ROOT / 'std')), 'doc stdlib changed')
    require(receipt['package_inventory_sha256'] == identity(lock['packages']),
            'doc package inventory changed')
    items = receipt['targets']
    require([item['directory'] for item in items] == ['packages/' + n for n in lock['packages']],
            'doc target inventory mismatch')
    for item, actual in zip(items, targets(lock)):
        require(item == dict(actual, doc_schema='dawn-doc-project-v1'),
                'doc target identity mismatch: ' + item['directory'])
    expected = {'stdlib.json'} | {'packages/' + n + '.json' for n in lock['packages']}
    actual = {r['path'] for r in tree_records(directory)}
    require(actual == expected | {'receipt.json'}, 'doc output inventory mismatch')
    records = [file_record(directory / name, name) for name in sorted(expected)]
    require(receipt['outputs'] == records, 'doc output bytes changed')
    require(receipt['stdlib_argv'] == ['doc', '--stdlib']
            and receipt['stdlib_doc_schema'] == 'dawn-doc-stdlib-v1', 'doc stdlib identity mismatch')
    for record in records:
        schema = 'dawn-doc-stdlib-v1' if record['path'] == 'stdlib.json' else 'dawn-doc-project-v1'
        check_doc(read_json(directory / record['path']), schema)


def bundle(destination):
    lock = check_prepared()
    require(not destination.exists(), 'doc destination must be fresh: ' + str(destination))
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix='.docs-', dir=destination.parent))
    try:
        items = targets(lock)
        source_commit = commit()
        std_schema = doc(['doc', '--stdlib'], staging / 'stdlib.json')
        generate_packages(items, staging / 'packages')
        outputs = sorted(tree_records(staging), key=lambda item: item['path'])
        write_json(staging / 'receipt.json', {
            'schema': 'dawn-doc-bundle-v1', 'source_commit': source_commit,
            'tool_identity_sha256': file_sha(TOOL),
            'java_manifest_sha256': file_sha(DATA),
            'stdlib_sha256': identity(tree_records(ROOT / 'std')),
            'stdlib_argv': ['doc', '--stdlib'], 'stdlib_doc_schema': std_schema,
            'package_inventory_sha256': identity(lock['packages']),
            'targets': items, 'outputs': outputs,
        })
        check_bundle(staging)
        staging.rename(destination)
    finally:
        if staging.exists():
            shutil.rmtree(staging)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    prep = sub.add_parser('prepare')
    prep.add_argument('--jdk', default=os.environ.get('JAVA_HOME'))
    sub.add_parser('check')
    sub.add_parser('recipe-sha')
    for name in ('bundle', 'check-bundle', 'packages'):
        sub.add_parser(name).add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    os.chdir(ROOT)
    try:
        if args.command == 'prepare':
            prepare(args.jdk)
        elif args.command == 'check':
            check_prepared()
            print(tool_binary())
        elif args.command == 'recipe-sha':
            print(recipe_sha())
        elif args.command == 'bundle':
            bundle(args.out.absolute())
        elif args.command == 'check-bundle':
            check_bundle(args.out.absolute())
        elif args.command == 'packages':
            items = targets(check_prepared())
            generate_packages(items, args.out.absolute())
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        print('error: site inputs: ' + str(error), file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
