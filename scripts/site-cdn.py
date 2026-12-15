#!/usr/bin/env python3
"""The site deploy's file plan, its Cloudflare cache purge and its check.

Why this exists. site/redeploy.sh used to ship the tree with one
`rsync --delete` and then ask a helper on the server to refresh the previous
CDN. Two things broke that once the pages moved behind a cache that also
holds HTML:

* `--delete` removed the old fingerprinted assets in the same pass that
  replaced the pages. A visitor who already had the old page open (or an edge
  that still held it) then asked for `assets/<name>.<old hash>.js` and got
  404, most visibly on the Playground's dynamic imports. The plan below
  splits the upload: new fingerprinted files first, then everything else
  (rsync replaces each file by rename, so a page is never half written), and
  the old fingerprinted files of the release being replaced stay one more
  release before they are removed.
* The refresh was skipped when the server had no helper, and a failed
  refresh only warned. With HTML at the edge, a deploy whose purge did not
  happen is a deploy nobody sees, and printing "done" over it is the failure
  this script exists to stop: a purge that does not come back
  `success: true` exits non-zero, and `verify` reads the public pages back
  and requires the fingerprinted names this build wrote.

The purge runs on the deploying machine, not on the server: its credential is
a Cloudflare API token limited to Cache Purge on the one zone, in a file only
the deploying user can read (DAWN_CF_TOKEN_FILE), next to the zone id
(DAWN_CF_ZONE_ID). Neither is an argument, so neither shows in a process
list, and every message this script prints has both removed, including text
Cloudflare sends back. Nothing here names a zone, a token or a server.

What is purged: every file that is not fingerprinted, from the old tree and
the new one together (a removed page must stop being served too), plus the
directory URL of every index.html (`/`, `/zh/`, `/tutorial/`). Fingerprinted
names change when their bytes do, so they never need it. URLs go in batches
of at most 100, the per-request limit Cloudflare documents for single-file
purge; 429 is waited out (Retry-After, capped), anything else is a failure.

Subcommands, all used by site/redeploy.sh:

    check-cf                     credentials present and private; no network
    plan  --dist D --remote-list L --prev-manifest M --origin O --out DIR
    purge --urls FILE            Cloudflare, credentials from the environment
    verify --dist D --origin O --play-origin P
    urls  --origin O --list L    a NUL-separated tree listing as purge URLs
                                 (for a rollback, see playground/deploy/DEPLOY.md)
    --self-test                  offline: plan, batching, credentials, purge
                                 and verify against a local mock server
"""

import argparse
import contextlib
import http.server
import io
import json
import os
import re
import stat
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API_BASE = "https://api.cloudflare.com/client/v4"
BATCH = 100
RETRY_429 = 5
RETRY_AFTER_CAP = 60
TIMEOUT = 30
MANIFEST = ".dawn-manifest"
# Cloudflare answers urllib's default `Python-urllib/3.x` with 403 on the
# proxied site (observed 2026-12-15), so every request names this client.
USER_AGENT = "dawn-site-deploy"

ZONE_RE = re.compile(r"[0-9a-f]{32}")
TOKEN_RE = re.compile(r"[A-Za-z0-9_-]{20,200}")
# gen/fingerprint.dawn: `<stem>.<8 hex>.<ext>`, written only under assets/.
FINGERPRINT_RE = re.compile(r"assets/(?:[^/]+/)*[^/]+\.[0-9a-f]{8}\.[^./]+")
ASSET_REF_RE = re.compile(r"""(?:\.\./|/)?(assets/[A-Za-z0-9_./-]+\.[0-9a-f]{8}\.[A-Za-z0-9]+)""")


class Failure(Exception):
    """A refusal with a message that is safe to print."""


def redact(text, secrets):
    text = str(text)
    for s in secrets:
        if s:
            text = text.replace(s, "<redacted>")
    return text


# --- the plan ----------------------------------------------------------------

def check_path(p):
    """A relative tree path with no way out of the tree and one line long."""
    parts = p.split("/")
    if (not p or p.startswith("/") or "\n" in p or "\0" in p or "\r" in p
            or any(part in ("", ".", "..") for part in parts)):
        raise Failure(f"refusing an unsafe tree path: {p!r}")
    return p


def is_fingerprinted(p):
    return FINGERPRINT_RE.fullmatch(p) is not None


def read_nul_list(path):
    data = Path(path).read_bytes()
    return {check_path(x.decode("utf-8")) for x in data.split(b"\0") if x}


def tree_files(dist):
    dist = Path(dist)
    out = set()
    for f in dist.rglob("*"):
        if f.is_file() and not f.is_symlink():
            out.add(check_path(f.relative_to(dist).as_posix()))
    return out


def page_urls(origin, paths):
    """Purge URLs for tree paths: each file, and each index.html's directory."""
    origin = origin.rstrip("/")
    urls = set()
    for p in paths:
        urls.add(f"{origin}/{urllib.parse.quote(p, safe='/')}")
        if p == "index.html" or p.endswith("/index.html"):
            d = p[: -len("index.html")]
            urls.add(f"{origin}/{urllib.parse.quote(d, safe='/')}")
    return sorted(urls)


def plan(new, remote, prev_manifest, origin):
    """Split the upload and pick what to delete and purge.

    new: files of this build (including the manifest it ships); remote: files
    on the server now; prev_manifest: the files the release being replaced
    shipped, or None when the server has no manifest (the first deploy with
    one), in which case no fingerprinted file is deleted yet.
    """
    hashed = sorted(p for p in new if is_fingerprinted(p))
    rest = sorted(p for p in new if not is_fingerprinted(p))
    delete = []
    for p in sorted(remote - new):
        if is_fingerprinted(p):
            if prev_manifest is None or p in prev_manifest:
                continue  # still named by the release being replaced
        delete.append(p)
    purge = page_urls(origin, [p for p in (new | remote) if not is_fingerprinted(p)])
    return {"hashed": hashed, "rest": rest, "delete": delete, "purge": purge}


def cmd_plan(a):
    dist = Path(a.dist)
    remote = read_nul_list(a.remote_list)
    prev = None
    if MANIFEST in remote:
        text = Path(a.prev_manifest).read_text(encoding="utf-8")
        prev = {check_path(x) for x in text.splitlines() if x}
        if not prev:
            raise Failure(f"the server lists {MANIFEST} but it read back empty")
    new = tree_files(dist) - {MANIFEST}
    new.add(MANIFEST)
    (dist / MANIFEST).write_text("".join(p + "\n" for p in sorted(new)), encoding="utf-8")
    result = plan(new, remote, prev, a.origin)
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    for key in ("hashed", "rest", "delete"):
        (out / f"{key}.list0").write_bytes(b"".join(p.encode() + b"\0" for p in result[key]))
    (out / "purge.urls").write_text("".join(u + "\n" for u in result["purge"]), encoding="utf-8")
    kept = sum(1 for p in remote - new if is_fingerprinted(p)) - sum(
        1 for p in result["delete"] if is_fingerprinted(p))
    print(f"plan: {len(result['hashed'])} fingerprinted first, {len(result['rest'])} others after, "
          f"{len(result['delete'])} to delete, {kept} old fingerprinted kept one release, "
          f"{len(result['purge'])} URLs to purge")
    return 0


def cmd_urls(a):
    for u in page_urls(a.origin, sorted(read_nul_list(a.list))):
        print(u)
    return 0


# --- Cloudflare --------------------------------------------------------------

def credentials(env=None):
    """(zone, token) from DAWN_CF_ZONE_ID and DAWN_CF_TOKEN_FILE, or Failure.

    No message carries either value: a mistyped token pasted into the zone
    variable must not be echoed back into a terminal log.
    """
    env = os.environ if env is None else env
    zone = env.get("DAWN_CF_ZONE_ID", "")
    if not zone:
        raise Failure("DAWN_CF_ZONE_ID is unset or empty")
    if not ZONE_RE.fullmatch(zone):
        raise Failure("DAWN_CF_ZONE_ID is not a zone id (32 lowercase hex digits)")
    path = env.get("DAWN_CF_TOKEN_FILE", "")
    if not path:
        raise Failure("DAWN_CF_TOKEN_FILE is unset or empty")
    try:
        st = os.lstat(path)
    except OSError:
        raise Failure("DAWN_CF_TOKEN_FILE names no readable file") from None
    if not stat.S_ISREG(st.st_mode):
        raise Failure("DAWN_CF_TOKEN_FILE is not a regular file (symlinks are refused)")
    if st.st_uid != os.geteuid():
        raise Failure("DAWN_CF_TOKEN_FILE is not owned by the deploying user")
    if st.st_mode & 0o077:
        raise Failure("DAWN_CF_TOKEN_FILE is readable by group or others; chmod 600 it")
    try:
        token = Path(path).read_text(encoding="ascii").strip()
    except (OSError, UnicodeDecodeError):
        raise Failure("DAWN_CF_TOKEN_FILE could not be read as one ASCII token") from None
    if not TOKEN_RE.fullmatch(token):
        raise Failure("DAWN_CF_TOKEN_FILE does not hold one API token on one line")
    return zone, token


def batches(urls, size=BATCH):
    return [urls[i:i + size] for i in range(0, len(urls), size)]


def purge(urls, zone, token, api_base=API_BASE, opener=None, sleep=time.sleep, out=print):
    """Purge the URLs in batches; raise Failure (redacted) unless all succeed."""
    if not urls:
        raise Failure("no URLs to purge (the plan is empty?)")
    opener = opener or urllib.request.build_opener()
    secrets = (token, zone)
    endpoint = f"{api_base}/zones/{zone}/purge_cache"
    parts = batches(urls)
    for i, part in enumerate(parts, 1):
        body = json.dumps({"files": part}).encode()
        for attempt in range(RETRY_429 + 1):
            req = urllib.request.Request(endpoint, data=body, method="POST", headers={
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json",
                "User-Agent": USER_AGENT,
            })
            try:
                with opener.open(req, timeout=TIMEOUT) as resp:
                    status, raw = resp.status, resp.read()
            except urllib.error.HTTPError as e:
                status, raw = e.code, e.read()
                if status == 429 and attempt < RETRY_429:
                    try:
                        wait = int(e.headers.get("Retry-After", "5"))
                    except (TypeError, ValueError):
                        wait = 5
                    wait = max(1, min(wait, RETRY_AFTER_CAP))
                    out(f"purge batch {i}/{len(parts)}: 429, retrying in {wait}s")
                    sleep(wait)
                    continue
            except (urllib.error.URLError, OSError) as e:
                raise Failure(redact(f"purge batch {i}/{len(parts)}: request failed: "
                                     f"{getattr(e, 'reason', e)}", secrets)) from None
            break
        try:
            answer = json.loads(raw)
        except ValueError:
            answer = None
        if status != 200 or not isinstance(answer, dict) or answer.get("success") is not True:
            errors = answer.get("errors") if isinstance(answer, dict) else None
            detail = json.dumps(errors)[:500] if errors else raw[:300].decode("utf-8", "replace")
            raise Failure(redact(f"purge batch {i}/{len(parts)}: HTTP {status}, "
                                 f"not success=true: {detail}", secrets))
        out(f"purge batch {i}/{len(parts)}: {len(part)} URLs, success")
    return len(parts)


def cmd_check_cf(_a):
    credentials()
    print("Cloudflare credentials: zone id set, token file private")
    return 0


def cmd_purge(a):
    zone, token = credentials()
    urls = [u for u in Path(a.urls).read_text(encoding="utf-8").splitlines() if u]
    n = purge(urls, zone, token)
    print(f"purged {len(urls)} URLs in {n} batches")
    return 0


# --- verify ------------------------------------------------------------------

# The pages a visitor lands on and the two the Playground runs in.
VERIFY_PAGES = (("index.html", ""), ("zh/index.html", "zh/"),
                ("playground.html", "playground.html"),
                ("zh/playground.html", "zh/playground.html"))


def fetch(url, opener, timeout=TIMEOUT):
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with opener.open(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except (urllib.error.URLError, OSError) as e:
        return None, str(getattr(e, "reason", e)).encode()


def verify_once(dist, origin, play_origin, opener):
    """Problems with what the public origin serves now; [] when it is this build.

    The whole page is not compared: an edge may rewrite HTML (Cloudflare's
    email obfuscation, HTTPS rewrites). What must match is what makes it this
    build: the fingerprinted asset names its pages reference, and the
    Playground endpoint; and each of those assets must be served.
    """
    origin = origin.rstrip("/")
    problems, assets = [], set()
    for local, path in VERIFY_PAGES:
        want = set(ASSET_REF_RE.findall((Path(dist) / local).read_text(encoding="utf-8")))
        status, body = fetch(f"{origin}/{path}", opener)
        text = body.decode("utf-8", "replace") if isinstance(body, bytes) else ""
        if status != 200:
            problems.append(f"/{path}: HTTP {status}")
            continue
        missing = sorted(r for r in want if r not in text)
        if missing:
            problems.append(f"/{path}: not this build, lacks {missing[0]}"
                            + (f" and {len(missing) - 1} more" if len(missing) > 1 else ""))
        if local.endswith("playground.html"):
            endpoint = f'data-endpoint="{play_origin}/api/run"'
            if endpoint not in text:
                problems.append(f"/{path}: lacks {endpoint}")
        assets |= want
    for ref in sorted(assets):
        status, _ = fetch(f"{origin}/{ref}", opener)
        if status != 200:
            problems.append(f"/{ref}: HTTP {status}")
    return problems


def verify(dist, origin, play_origin, attempts=6, delay=5, opener=None,
           sleep=time.sleep, out=print):
    opener = opener or urllib.request.build_opener()
    problems = []
    for attempt in range(1, attempts + 1):
        problems = verify_once(dist, origin, play_origin, opener)
        if not problems:
            out(f"verify: {origin} serves this build (attempt {attempt})")
            return
        if attempt < attempts:
            out(f"verify attempt {attempt}/{attempts}: {problems[0]}; retrying in {delay}s")
            sleep(delay)
    raise Failure("the public origin does not serve this build:\n  " + "\n  ".join(problems[:10]))


def cmd_verify(a):
    verify(a.dist, a.origin, a.play_origin, a.attempts, a.delay)
    return 0


# --- self-test ---------------------------------------------------------------

class _Mock(http.server.BaseHTTPRequestHandler):
    """A scripted Cloudflare API and public origin, on 127.0.0.1."""

    script = []      # purge replies, consumed in order: (status, headers, body)
    seen = []        # (path, headers, json body) of each POST
    pages = {}       # GET path -> (status, body)
    agents = []      # User-Agent of each GET

    def log_message(self, *_):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        _Mock.seen.append((self.path, dict(self.headers), json.loads(self.rfile.read(n))))
        status, headers, body = _Mock.script.pop(0) if _Mock.script else (200, {}, {"success": True})
        self._reply(status, headers, body)

    def do_GET(self):
        _Mock.agents.append(self.headers.get("User-Agent"))
        status, body = _Mock.pages.get(self.path, (404, b"not found"))
        self._reply(status, {}, body)

    def _reply(self, status, headers, body):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        for k, v in headers.items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


@contextlib.contextmanager
def _server():
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Mock)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        yield f"http://127.0.0.1:{srv.server_address[1]}"
    finally:
        srv.shutdown()
        srv.server_close()


def self_test(log=print):
    failed = 0

    def check(ok, label):
        nonlocal failed
        log(f"  ok   {label}" if ok else f"FAIL   {label}")
        failed += not ok

    no_proxy = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    o = "https://site.example.test"
    a1, a2, a3 = "assets/app.0123abcd.js", "assets/app.89abcdef.js", "assets/old.fedcba98.css"

    # The plan.
    new = {"index.html", "zh/index.html", "playground.html", "assets/app.js", a2, MANIFEST}
    remote = {"index.html", "zh/index.html", "gone.html", "assets/app.js", a1, a3, MANIFEST, ".dawn-version"}
    p = plan(new, remote, {a1, "index.html"}, o)
    check(p["hashed"] == [a2], "only fingerprinted files go in the first upload")
    check(set(p["rest"]) == new - {a2}, "pages, aliases and the manifest go in the second")
    check(p["delete"] == sorted([".dawn-version", "gone.html", a3]),
          "the replaced release's fingerprinted files stay; older ones and removed pages go")
    check(a1 not in p["delete"], "an asset the replaced release named is kept one release")
    first = plan(new, remote, None, o)
    check(not any(is_fingerprinted(x) for x in first["delete"]),
          "with no manifest on the server, no fingerprinted file is deleted")
    for u in (f"{o}/", f"{o}/index.html", f"{o}/zh/", f"{o}/zh/index.html",
              f"{o}/playground.html", f"{o}/gone.html", f"{o}/assets/app.js"):
        check(u in p["purge"], f"purge names {u[len(o):]}")
    check(not any(re.search(r"\.[0-9a-f]{8}\.", u) for u in p["purge"]),
          "purge names no fingerprinted file")
    check(page_urls(o, ["a b/index.html"]) == [f"{o}/a%20b/", f"{o}/a%20b/index.html"],
          "purge URLs are percent-encoded")
    check(not is_fingerprinted("assets/app.0123ABCD.js") and not is_fingerprinted("app.0123abcd.js"),
          "uppercase hex or a fingerprint outside assets/ is not one")
    for bad in ("../x", "/etc/passwd", "a//b", "a/./b", "a\nb", ""):
        try:
            check_path(bad)
            check(False, f"unsafe path {bad!r} is refused")
        except Failure:
            check(True, f"unsafe path {bad!r} is refused")

    # plan through the command, on a real tree.
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "dist/assets").mkdir(parents=True)
        (t / "dist/zh").mkdir()
        for f in ("index.html", "zh/index.html", a2, "assets/app.js"):
            (t / "dist" / f).write_text("x")
        (t / "remote").write_bytes(b"\0".join(x.encode() for x in sorted(remote)) + b"\0")
        (t / "prev").write_text(f"{a1}\nindex.html\n")
        args = argparse.Namespace(dist=t / "dist", remote_list=t / "remote",
                                  prev_manifest=t / "prev", origin=o, out=t / "out")
        with contextlib.redirect_stdout(io.StringIO()):
            cmd_plan(args)
        lists = {k: [x.decode() for x in (t / "out" / f"{k}.list0").read_bytes().split(b"\0") if x]
                 for k in ("hashed", "rest", "delete")}
        check(lists["hashed"] == [a2] and MANIFEST in lists["rest"]
              and (t / "dist" / MANIFEST).read_text().splitlines() == sorted(
                  {"index.html", "zh/index.html", a2, "assets/app.js", MANIFEST}),
              "plan writes NUL lists and the manifest it ships")
        (t / "prev").write_text("")
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                cmd_plan(args)
            check(False, "a listed but empty manifest is refused")
        except Failure:
            check(True, "a listed but empty manifest is refused")

    # Batching at Cloudflare's 100.
    urls = [f"{o}/p{i}.html" for i in range(250)]
    check([len(b) for b in batches(urls)] == [100, 100, 50], "250 URLs go in batches of 100, 100, 50")

    # Credentials, each refusal without echoing a value.
    token = "tok_" + "A1b2C3d4" * 5
    zone = "0123456789abcdef0123456789abcdef"
    with tempfile.TemporaryDirectory() as tmp:
        tf = Path(tmp) / "token"
        tf.write_text(token + "\n")
        tf.chmod(0o600)
        good = {"DAWN_CF_ZONE_ID": zone, "DAWN_CF_TOKEN_FILE": str(tf)}
        check(credentials(good) == (zone, token), "a private token file and a zone id are accepted")
        link = Path(tmp) / "link"
        link.symlink_to(tf)
        loose = Path(tmp) / "loose"
        loose.write_text(token)
        loose.chmod(0o640)
        empty = Path(tmp) / "empty"
        empty.write_text("\n")
        empty.chmod(0o600)
        for label, env in (
            ("missing zone id", {"DAWN_CF_TOKEN_FILE": str(tf)}),
            ("malformed zone id", {**good, "DAWN_CF_ZONE_ID": token}),
            ("missing token file variable", {"DAWN_CF_ZONE_ID": zone}),
            ("token file that does not exist", {**good, "DAWN_CF_TOKEN_FILE": str(tf) + ".no"}),
            ("token file readable by group", {**good, "DAWN_CF_TOKEN_FILE": str(loose)}),
            ("token file through a symlink", {**good, "DAWN_CF_TOKEN_FILE": str(link)}),
            ("empty token file", {**good, "DAWN_CF_TOKEN_FILE": str(empty)}),
        ):
            try:
                credentials(env)
                check(False, f"{label} is refused")
            except Failure as e:
                check(token not in str(e) and zone not in str(e), f"{label} is refused, values unprinted")

    # Purge against the mock API.
    with _server() as base:
        def run(script, n_urls=150):
            _Mock.script, _Mock.seen = list(script), []
            buf, slept = io.StringIO(), []
            try:
                with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
                    purge([f"{o}/p{i}.html" for i in range(n_urls)], zone, token, api_base=base,
                          opener=no_proxy, sleep=slept.append, out=print)
                return True, buf.getvalue(), slept
            except Failure as e:
                return False, buf.getvalue() + str(e), slept

        ok, text, _ = run([])
        hdr = _Mock.seen[0][1] if _Mock.seen else {}
        check(ok and len(_Mock.seen) == 2, "150 URLs purge in two successful requests")
        check(all(s[0] == f"/zones/{zone}/purge_cache" for s in _Mock.seen)
              and hdr.get("Authorization") == f"Bearer {token}"
              and [len(s[2]["files"]) for s in _Mock.seen] == [100, 50],
              "each request carries the zone path, the bearer token and at most 100 files")
        check(token not in text and zone not in text, "a successful purge prints neither value")
        check(hdr.get("User-Agent") == USER_AGENT, "the purge request names this client, not Python-urllib")
        leak = {"success": False, "errors": [{"code": 10000, "message": f"bad token {token} zone {zone}"}]}
        for label, script in (
            ("success=false", [(200, {}, leak)]),
            ("HTTP 403", [(403, {}, leak)]),
            ("a reply that is not JSON", [(200, {}, b"<html>oops</html>")]),
            ("success missing", [(200, {}, {"result": {}})]),
            ("second batch failing", [(200, {}, {"success": True}), (500, {}, leak)]),
        ):
            ok, text, _ = run(script)
            check(not ok and token not in text and zone not in text,
                  f"{label} fails the purge, and the error shows neither value")
        ok, text, slept = run([(429, {"Retry-After": "7"}, {"success": False}),
                               (429, {"Retry-After": "9999"}, {"success": False})], n_urls=3)
        check(ok and slept == [7, RETRY_AFTER_CAP] and len(_Mock.seen) == 3,
              "429 is waited out per Retry-After, capped")
        ok, text, _ = run([(429, {}, {"success": False})] * (RETRY_429 + 1), n_urls=3)
        check(not ok, "429 that never clears fails")
        try:
            purge([], zone, token, api_base=base, opener=no_proxy)
            check(False, "an empty URL list is refused")
        except Failure:
            check(True, "an empty URL list is refused")

    # Verify against the mock origin.
    with tempfile.TemporaryDirectory() as tmp, _server() as base:
        dist = Path(tmp)
        (dist / "zh").mkdir()
        play = "https://play.example.test"
        page = f'<script src="/{a2}"></script><div id="dawn-playground" data-endpoint="{play}/api/run">'
        home = f'<link href="/{a3}">'
        for local, _ in VERIFY_PAGES:
            (dist / local).write_text(page if "playground" in local else home)
        live = {"/": (200, home.encode()), "/zh/": (200, home.encode()),
                "/playground.html": (200, page.encode()), "/zh/playground.html": (200, page.encode()),
                f"/{a2}": (200, b"js"), f"/{a3}": (200, b"css")}

        def ver(pages):
            _Mock.pages = pages
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    verify(dist, base, play, attempts=2, delay=0, opener=no_proxy, sleep=lambda _s: None)
                return True
            except Failure:
                return False

        _Mock.agents = []
        check(ver(dict(live)), "the public origin serving this build verifies")
        check(bool(_Mock.agents) and all(a == USER_AGENT for a in _Mock.agents),
              "every read-back request names this client, not Python-urllib")
        stale = dict(live, **{"/zh/playground.html": (200, page.replace(a2, a1).encode())})
        check(not ver(stale), "a page that still names the old asset fails verify")
        wrong = dict(live, **{"/playground.html": (200, page.replace(play, "https://other.test").encode())})
        check(not ver(wrong), "a page calling another Playground origin fails verify")
        gone = dict(live)
        del gone[f"/{a2}"]
        check(not ver(gone), "a referenced asset that is not served fails verify")
        down = dict(live, **{"/": (502, b"bad gateway")})
        check(not ver(down), "a home page that does not answer 200 fails verify")

    log(f"\nsite-cdn self-test: {failed} failed")
    return failed


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--self-test", action="store_true")
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("check-cf")
    s = sub.add_parser("plan")
    for name in ("--dist", "--remote-list", "--prev-manifest", "--origin", "--out"):
        s.add_argument(name, required=True)
    s = sub.add_parser("purge")
    s.add_argument("--urls", required=True)
    s = sub.add_parser("verify")
    for name in ("--dist", "--origin", "--play-origin"):
        s.add_argument(name, required=True)
    s.add_argument("--attempts", type=int, default=6)
    s.add_argument("--delay", type=float, default=5)
    s = sub.add_parser("urls")
    s.add_argument("--origin", required=True)
    s.add_argument("--list", required=True)
    a = ap.parse_args(argv)
    if a.self_test:
        return 1 if self_test() else 0
    commands = {"check-cf": cmd_check_cf, "plan": cmd_plan, "purge": cmd_purge,
                "verify": cmd_verify, "urls": cmd_urls}
    if a.cmd not in commands:
        ap.error("a subcommand or --self-test is required")
    try:
        return commands[a.cmd](a)
    except Failure as e:
        print(f"error: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
