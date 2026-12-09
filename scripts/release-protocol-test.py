#!/usr/bin/env python3
"""Contract tests for the schema 2 release protocol.

Why a fake `gh` and a fake compiler: the protocol's interesting behaviour is
what happens when an upload is cut off, when a name already exists with other
bytes, when a release is sealed and incomplete. None of that can be provoked on
demand against the real service, and none of it needs a real compiler. The fake
compiler is a tiny static ELF that answers `--version` and `version -m` like
dawnc does; everything the protocol checks (digests, sizes, build ids, ELF
shape) is a property of those bytes.

Every refusal below is a control: it must fail with the named rejection, and
the pristine package must pass first, so a green run cannot mean "nothing was
looked at".
"""

import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import native_release as nr  # noqa: E402
import native_seed.contract as c  # noqa: E402
from native_seed import lockchain, test_support  # noqa: E402
import release_publish as rp  # noqa: E402

installer = nr.installer
ROOT = HERE.parent
CANDIDATE = ROOT / "scripts/native-seed-candidate-v0.104.0.json"
LOCK = None  # a qualified fixture lock, made in main(): the repository's own lock needs a real promotion
passed = 0


def ok(condition, name):
    global passed
    if not condition:
        raise AssertionError(name)
    passed += 1
    print("OK  " + name, flush=True)


def refuses(name, code, thunk):
    try:
        thunk()
    except (c.Rejected, ValueError, KeyError, TypeError) as exc:
        ok(code in str(exc), f"{name} is refused ({code})")
        return
    raise AssertionError(f"{name} was accepted")


FAKE = r'''
#include <stdio.h>
#include <string.h>
int main(int n, char **v) {
  if (n == 2 && !strcmp(v[1], "--version")) { puts("dawnc " VERSION " (native) " SHORT); return 0; }
  if (n == 4 && !strcmp(v[1], "version") && !strcmp(v[2], "-m")) { printf("\tbuild\t" FULL "\n"); return 0; }
  return 2;
}
'''


def fake_compiler(work, name, version, build):
    source = work / (name + ".c")
    source.write_text(FAKE)
    binary = work / name
    subprocess.run(["cc", "-static", "-O0", f'-DVERSION="{version}"',
                    f'-DSHORT="{build[:15]}"', f'-DFULL="{build}"', str(source), "-o", str(binary)],
                   check=True, capture_output=True)
    return binary


class FakeGh:
    """A release store. It can create, list, download and upload, and nothing else:
    there is deliberately no delete and no replace, so no code path can use one."""

    def __init__(self):
        self.releases = {}
        self.uploads = []
        self.fail_at = None
        self.cut_off = False
        self.late = {}
        self.starter = False
        self.states = {}
        self.downloads = []

    def exists(self, tag):
        return tag in self.releases

    def create(self, tag):
        assert tag not in self.releases
        self.releases[tag] = {}

    def assets(self, tag):
        return [dict(name=name, state=self.states.get((tag, name), "uploaded"))
                for name in sorted(self.releases[tag]) + sorted(self.late.get(tag, {}))]

    def download(self, tag, name):
        assert self.states.get((tag, name), "uploaded") == "uploaded", "an unfinished upload was downloaded"
        self.downloads.append(name)
        store = {**self.releases[tag], **self.late.get(tag, {})}
        return store[name]

    def upload(self, tag, path):
        name = Path(path).name
        assert name not in self.releases[tag], "an upload would replace an existing asset"
        self.uploads.append(name)
        if self.fail_at is not None and len(self.uploads) == self.fail_at:
            if self.cut_off:
                self.late.setdefault(tag, {})[name] = Path(path).read_bytes()
            if self.starter:
                self.releases[tag][name] = b""
                self.states[tag, name] = "starter"
            raise subprocess.CalledProcessError(1, "gh release upload", stderr=b"HTTP 502: Bad Gateway")
        self.releases[tag][name] = Path(path).read_bytes()


def build_package(work):
    version = nr.source_version()
    tag = "v" + version
    a = fake_compiler(work, "stage-a", version, "b1:" + "a" * 64)
    b = fake_compiler(work, "stage-b", version, "b1:" + "b" * 64)
    jar = work / "dawn-selfhost.jar"
    jar.write_bytes(b"PK jar bytes for the contract test\n")
    api = work / "api.json"
    api.write_text('{"modules": []}\n')
    diff = work / "diff.md"
    diff.write_text("# diff\n")
    out = work / "package"
    receipt = work / 'chain-receipt.json'
    c.atomic_json(receipt, test_support.chain_record(ROOT, lockchain.release_lock(LOCK), a, b))
    nr.produce(type("A", (), dict(lock=str(LOCK), native=str(b), builder=str(a), jdk21_jar=str(jar),
                                  jdk26_jar=str(jar), pub_api=str(api), pub_api_diff=str(diff),
                                  chain_receipt=str(work / "chain-receipt.json"), expect_tag=tag, skip_smoke=True, out=str(out))))
    return tag, out


def read(directory, name):
    return (directory / name).read_bytes()


def write_info(directory, info, fix_proof=True):
    """Rewrite metadata the way an attacker with a perfect printer would: still canonical."""
    (directory / installer.METADATA).write_bytes(nr.canonical(info))


def fixture_lock(directory, label):
    """A qualified lock whose receipt digest is a label; only the protocol reads it."""
    lockchain.initial(directory, CANDIDATE, sha256(label.encode()))
    return directory / lockchain.LOCK_NAME


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def main():
    global LOCK
    with tempfile.TemporaryDirectory(prefix="release-protocol-") as temporary:
        work = Path(temporary)
        LOCK = fixture_lock(work / "lock", "release protocol fixture")
        tag, good = build_package(work)
        info = json.loads(read(good, installer.METADATA))
        ok(info["schema"] == 2 and sorted(p.name for p in good.iterdir()) == sorted(nr.UPLOAD_ORDER),
           "the producer writes schema 2 and exactly the nine assets")
        ok(nr.UPLOAD_ORDER[-1] == installer.METADATA, "the metadata is the last asset to be uploaded")
        nr.aggregate(good, tag, LOCK)
        ok(True, "the pristine package passes the aggregate check against the seed lock")

        # Both environments consume the identical nine-asset schema. Only the
        # transport tag differs; the compiler keeps its real source version.
        from native_seed import environment
        rehearsal_tag = 'rehearsal-p3-1-1'
        rehearsal_assets = work / 'rehearsal-assets'
        shutil.copytree(good, rehearsal_assets)
        rehearsal_info = copy.deepcopy(info)
        rehearsal_info['release']['tag'] = rehearsal_tag
        proof = json.loads(read(rehearsal_assets, nr.PROOF))
        proof['identities_sha256'] = nr.identity_digest(rehearsal_info)
        (rehearsal_assets / nr.PROOF).write_bytes(nr.canonical(proof))
        rehearsal_info['proof']['sha256'] = sha256(read(rehearsal_assets, nr.PROOF))
        (rehearsal_assets / installer.METADATA).write_bytes(nr.canonical(rehearsal_info))
        environment.select('rehearsal', work)
        try:
            nr.aggregate(rehearsal_assets, rehearsal_tag, LOCK)
            ok(True, 'rehearsal uses the same nine assets and metadata commit')
            with patch.object(installer, 'release_origin', return_value=info['release']['commit']):
                target = installer.install(rehearsal_tag, work / 'rehearsal-install', rehearsal_assets, 'rehearsal')
                ok(target.read_bytes() == read(good, nr.ASSET), 'rehearsal installer executes the actual verified ELF')
        finally:
            environment.select('prod')
        refuses('production aggregate rejects rehearsal transport', 'release-metadata',
                lambda: nr.aggregate(rehearsal_assets, rehearsal_tag, LOCK))

        # The workflow passes relative paths; the producer runs the binaries with
        # an empty PATH, so a relative name must not be looked up there.
        previous = os.getcwd()
        os.chdir(work)
        try:
            nr.produce(type("A", (), dict(
                lock=str(LOCK), native="stage-b", builder="stage-a", jdk21_jar="dawn-selfhost.jar",
                jdk26_jar="dawn-selfhost.jar", pub_api="api.json", pub_api_diff="diff.md",
                chain_receipt=str(work / "chain-receipt.json"), expect_tag=tag, skip_smoke=True, out="relative-package")))
        finally:
            os.chdir(previous)
        ok(read(work / "relative-package", installer.METADATA) == read(good, installer.METADATA),
           "the producer accepts relative paths and writes the same metadata")

        def mutated(name, change, code, lock=None, rewrite_proof=False):
            directory = work / ("m-" + name.replace(" ", "-").replace("/", "-"))
            shutil.copytree(good, directory)
            change(directory)
            refuses(name, code, lambda: nr.aggregate(directory, tag, lock))

        def meta(key, value, then=None):
            def change(directory):
                value_info = copy.deepcopy(info)
                target = value_info
                parts = key.split(".")
                for part in parts[:-1]:
                    target = target[part]
                target[parts[-1]] = value
                write_info(directory, value_info)
            return change

        for key, value, code in (
                ("schema", 1, "release-metadata"), ("schema", 999, "release-metadata"),
                ("schema", True, "release-metadata"),
                ("native.kind", "jvm-jar", "release-metadata"),
                ("native.stage", "C", "release-metadata"),
                ("native.target", "aarch64-unknown-linux-gnu", "release-metadata"),
                ("native.name", "dawn-selfhost.jar", "release-metadata"),
                ("builder.name", "dawn-selfhost.jar", "release-metadata"),
                ("builder.kind", "jvm-jar", "release-metadata"),
                ("builder.kind", "unknown", "release-metadata"),
                ("builder.stage", "S", "release-metadata"),
                ("builder.version", "0.0.1", "release-metadata"),
                ("bootstrap.parent_receipt_sha256", "bad", "release-metadata"),
                ("bootstrap.std.commit", "0" * 40, "release-metadata"),
                ("jvm_reference.commit", "0" * 40, "release-metadata"),
                ("release.tag", "v0.0.1", "release-metadata"),
                ("release.commit", "abc", "release-metadata"),
                ("native.size", info["native"]["size"] + 1, "release-payload"),
                ("native.sha256", "0" * 64, "release-payload"),
                ("native.build_id", "b1:" + "0" * 64, "release-proof"),
                ("bootstrap.seed.sha256", "0" * 64, "release-proof"),
                ("bootstrap.parent_receipt_sha256", "0" * 64, "release-proof"),
                ("builder.sha256", "0" * 64, "release-proof"),
                ("recipe.recipe_sha256", "0" * 64, "release-proof"),
                ("proof.sha256", "0" * 64, "release-proof")):
            mutated(f"metadata {key}={value!r}"[:70], meta(key, value), code)

        mutated("duplicate JSON key", lambda d: (d / installer.METADATA).write_bytes(
            read(d, installer.METADATA).rstrip()[:-1] + b',"schema":2}'), "release-metadata")
        mutated("non-canonical metadata", lambda d: (d / installer.METADATA).write_bytes(
            json.dumps(info, indent=2).encode()), "release-metadata")
        for name, code in ((nr.ASSET, "release-payload"), (nr.ASSET + ".sha256", "release-payload"),
                           (nr.JAR, "release-jar"), (nr.JAR + ".sha256", "release-jar"),
                           (nr.PROOF, "release-proof")):
            mutated("tampered " + name, lambda d, n=name: (d / n).write_bytes(read(d, n) + b" "), code)
        for name in nr.UPLOAD_ORDER:
            mutated("missing " + name, lambda d, n=name: (d / n).unlink(), "release-assets")
        mutated("an extra asset", lambda d: (d / "extra.txt").write_text("x"), "release-assets")
        mutated("the seed lock differs", lambda d: None, "release-lineage",
                lock=_other_lock(work, "sequence-free"))

        # ---- promotion consumes the nine assets: what the lock would record comes from verified bytes
        spec = importlib.util.spec_from_file_location("advance_native_seed", ROOT / "scripts/advance-native-seed.py")
        advance = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(advance)
        commit = info["release"]["commit"]
        seed, std, runtime, registration = advance.evidence_from_assets(good, tag, commit, LOCK, ROOT)
        ok(seed["tag"] == tag and seed["sha256"] == info["native"]["sha256"] and
           seed["build_id"] == info["native"]["build_id"] and seed["version"] == f"dawnc {tag[1:]} (native)" and
           registration["evidence_sha256"] == sha256(read(good, installer.METADATA)),
           "promotion evidence is read from the verified nine assets")
        refuses("promotion evidence for another commit", "release-lineage",
                lambda: advance.evidence_from_assets(good, tag, "0" * 40, LOCK, ROOT))
        shutil.copytree(good, work / "promo-tampered")
        (work / "promo-tampered" / nr.ASSET).write_bytes(read(good, nr.ASSET) + b"x")
        refuses("promotion evidence from tampered payload", "release-payload",
                lambda: advance.evidence_from_assets(work / "promo-tampered", tag, commit, LOCK, ROOT))
        promoted = work / "promoted"
        shutil.copytree(LOCK.parent, promoted)
        lockchain.promote(promoted, seed, std, runtime, sha256(b"promotion receipt"), registration)
        ok(lockchain.load(promoted).lock["seed"]["tag"] == tag, "the promoted lock records the released seed")
        refuses("a package built from the seed that was just replaced", "release-lineage",
                lambda: nr.aggregate(good, tag, promoted / lockchain.LOCK_NAME))

        # A release must name the qualification its seed rests on (ruling of 2026-11-25).
        def null_qualification(directory):
            proof = json.loads(read(directory, nr.PROOF))
            proof["qualification_sha256"] = None
            proof_bytes = nr.canonical(proof)
            (directory / nr.PROOF).write_bytes(proof_bytes)
            changed = copy.deepcopy(info)
            changed["proof"]["sha256"] = sha256(proof_bytes)
            write_info(directory, changed)
        mutated("a proof that names no qualification", null_qualification, "release-qualification")
        mutated("a proof that names no qualification, with the lock", null_qualification,
                "release-qualification", lock=LOCK)
        candidate_dir = work / "candidate-as-lock"
        candidate_dir.mkdir()
        shutil.copyfile(CANDIDATE, candidate_dir / lockchain.LOCK_NAME)
        unqualified = dict(lock=str(candidate_dir / lockchain.LOCK_NAME), native=str(work / "stage-b"),
                           builder=str(work / "stage-a"), jdk21_jar=str(work / "dawn-selfhost.jar"),
                           jdk26_jar=str(work / "dawn-selfhost.jar"), pub_api=str(work / "api.json"),
                           pub_api_diff=str(work / "diff.md"), chain_receipt=str(work / "chain-receipt.json"), expect_tag=tag,
                           skip_smoke=True, out=str(work / "never"))
        refuses("producing from the unqualified candidate", "lock-", lambda: nr.produce(type("A", (), unqualified)))
        refuses("producing with no lock", "lock-missing", lambda: nr.produce(type("A", (), dict(
            unqualified, lock=str(work / "nowhere" / lockchain.LOCK_NAME)))))
        ok(not (work / "never").exists(), "a refused producer creates no output")
        revoked_dir = work / "revoked-lock"
        fixture_lock(revoked_dir, "revoked fixture")
        lockchain.revoke(revoked_dir, json.loads(CANDIDATE.read_bytes())["seed"]["sha256"], "withdrawn")
        refuses("producing from a revoked seed", "seed-revoked", lambda: nr.produce(type("A", (), dict(
            unqualified, lock=str(revoked_dir / lockchain.LOCK_NAME)))))

        # ---- the installer consumes the same package and refuses the same lies
        with tempfile.TemporaryDirectory(prefix="release-install-") as prefix:
            installed = installer.install(tag, prefix, str(good))
            ok(installed.read_bytes() == read(good, nr.ASSET), "the installer takes the nine-asset package")
            old = installed.read_bytes()
            for name, change in (("schema 1", meta("schema", 1)), ("build id", meta("native.build_id", "b1:" + "0" * 64))):
                bad = work / ("i-" + name.replace(" ", "-"))
                shutil.copytree(good, bad)
                change(bad)
                try:
                    installer.install(tag, prefix, str(bad))
                except (ValueError, KeyError, TypeError, subprocess.SubprocessError):
                    ok(installed.read_bytes() == old, f"the installer refuses {name} and keeps the old binary")
                else:
                    raise AssertionError("installer accepted " + name)

        # ---- the publisher: states, interruption points, no replacement
        listing = [dict(name=installer.METADATA, state="starter"),
                   dict(name=nr.ASSET, state="uploaded")]
        with patch.object(rp.native_fetch, "release_info", return_value={"assets": listing}) as fetch:
            ok(rp.Gh(repo="example/repo").assets(tag) == listing, "the GitHub listing preserves asset states")
            fetch.assert_called_once_with(tag, repo="example/repo")

        def stage(gh, directory=good):
            logs = []
            rp.publish(gh, tag, directory, patience=1, delay=0, log=logs.append)
            return logs

        gh = FakeGh()
        logs = stage(gh)
        ok(gh.uploads == list(nr.UPLOAD_ORDER) and any(line.startswith("R0") for line in logs),
           "R0: creates the release and uploads in the fixed order, metadata last")
        before = dict(gh.releases[tag])
        gh.uploads.clear()
        logs = stage(gh)
        ok(gh.uploads == [] and any(line.startswith("R2") for line in logs) and gh.releases[tag] == before,
           "R2: a sealed, complete release is only verified; nothing is uploaded")

        for k in range(1, len(nr.UPLOAD_ORDER) + 1):
            gh = FakeGh()
            gh.fail_at = k
            try:
                stage(gh)
            except subprocess.CalledProcessError:
                pass
            else:
                raise AssertionError("an upload failure was swallowed")
            partial = set(gh.releases[tag])
            ok(installer.METADATA not in partial, f"interruption at upload {k} never leaves a sealed release")
            gh.fail_at = None
            gh.uploads.clear()
            stage(gh)
            ok(gh.releases[tag] == before and len(set(gh.uploads)) == len(gh.uploads) and
               set(gh.uploads).isdisjoint(partial),
               f"re-run after interruption at upload {k} converges to the same assets without re-uploading any")

        for name in (nr.ASSET, installer.METADATA):
            gh = FakeGh()
            gh.fail_at, gh.cut_off = nr.UPLOAD_ORDER.index(name) + 1, True
            stage(gh)
            ok({**gh.releases[tag], **gh.late[tag]} == before and gh.uploads.count(name) == 1,
               f"a cut-off {name} upload that completes late is compared, not re-uploaded")

            gh = FakeGh()
            gh.fail_at, gh.starter = nr.UPLOAD_ORDER.index(name) + 1, True
            logs = []
            refuses(f"HTTP 502 leaving {name} in starter state", "published-interrupted-upload",
                    lambda: rp.publish(gh, tag, good, patience=1, delay=0, log=logs.append))
            partial, uploads = dict(gh.releases[tag]), list(gh.uploads)
            ok(partial[name] == b"" and name not in gh.downloads and gh.uploads[-1] == name and
               not any(line.startswith("R2") for line in logs),
               f"the {name} placeholder is neither verified nor treated as a seal")
            gh.fail_at = None
            refuses(f"rerun with {name} still in starter state", "manual incident handling required",
                    lambda: stage(gh))
            ok(gh.releases[tag] == partial and gh.uploads == uploads,
               f"the {name} placeholder is kept and the rerun uploads nothing")

        for state in ("starter", "unknown", None):
            gh = FakeGh()
            stage(gh)
            gh.states[tag, nr.ASSET] = state
            refuses(f"a sealed release with asset state {state!r}", "published-interrupted-upload",
                    lambda: stage(gh))
            ok(gh.uploads == list(nr.UPLOAD_ORDER), "an unfinished asset never makes a sealed release writable")

        gh = FakeGh()
        stage(gh)
        complete = gh.assets(tag)
        unfinished = copy.deepcopy(complete)
        next(asset for asset in unfinished if asset['name'] == installer.METADATA)['state'] = 'starter'
        gh.downloads.clear()
        with patch.object(gh, 'assets', side_effect=[complete, unfinished]):
            refuses("a starter metadata asset in the final listing", "published-interrupted-upload",
                    lambda: stage(gh))
        ok(len(gh.downloads) == len(nr.UPLOAD_ORDER) and gh.uploads == list(nr.UPLOAD_ORDER),
           "the final listing is checked before aggregate downloads, without another upload")

        gh = FakeGh()
        gh.fail_at = 2
        try:
            stage(gh)
        except subprocess.CalledProcessError:
            ok(True, "a failed upload that never appears fails the run")

        gh = FakeGh()
        stage(gh)
        gh.releases[tag][nr.ASSET] = b"different bytes"
        refuses("E2 a published asset with other bytes", "published-differs", lambda: stage(gh))
        ok(gh.releases[tag][nr.ASSET] == b"different bytes", "E2 leaves the published bytes untouched")

        gh = FakeGh()
        stage(gh)
        del gh.releases[tag][nr.PROOF]
        refuses("E1 a sealed release with a missing asset", "published-sealed-incomplete", lambda: stage(gh))
        ok(nr.PROOF not in gh.releases[tag], "E1 does not mint the missing asset")

        gh = FakeGh()
        stage(gh)
        gh.late[tag] = {nr.ASSET: read(good, nr.ASSET)}
        refuses("E3 a contract name published twice", "published-duplicate", lambda: stage(gh))
        gh.states[tag, nr.ASSET] = "starter"
        refuses("E3 duplicate names cannot be hidden by starter state", "published-duplicate", lambda: stage(gh))

        gh = FakeGh()
        gh.create(tag)
        gh.releases[tag]["historical-extra.txt"] = b"older release carried it"
        gh.states[tag, "historical-extra.txt"] = "starter"
        stage(gh)
        ok("historical-extra.txt" in gh.releases[tag], "E4 an unrelated historical asset is tolerated and kept")

        gh = FakeGh()
        gh.create(tag)
        gh.releases[tag][nr.API] = b'{"modules": ["newer"]}\n'
        gh.releases[tag][nr.API_DIFF] = b"# newer diff\n"
        stage(gh)
        ok(gh.releases[tag][nr.API] == b'{"modules": ["newer"]}\n', "the published pub-API report is adopted, not replaced")

        gh = FakeGh()
        gh.create(tag)
        gh.releases[tag][nr.API] = b"not json"
        refuses("an adopted report that is not JSON", "published-report", lambda: stage(gh))

        tampered = work / "tampered-package"
        shutil.copytree(good, tampered)
        (tampered / nr.PROOF).write_bytes(b"{}")
        gh = FakeGh()
        refuses("publishing a package that fails the aggregate check", "release-", lambda: stage(gh, tampered))
        ok(not gh.releases, "nothing is created for a package that does not pass the aggregate check")
    print(f"OK: {passed} release protocol assertions")


def _other_lock(work, label):
    return fixture_lock(work / f"lock-{label}", "another qualification receipt")


if __name__ == "__main__":
    with patch.dict(os.environ, test_support.hosted_environment(c.git(ROOT, 'rev-parse', 'HEAD').decode().strip())):
        main()
