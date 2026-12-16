#!/usr/bin/env python3
"""Contract for the gateway's single-use warm sandbox pool and close logging.

The pool trades one rule for latency: a pre-started child may serve exactly
one connection and is destroyed with it.  The properties that keep that rule
true are behavioural (which PID served whom, which PIDs are still alive after
a shutdown, when a warm child is replaced), so they are checked against a
running gateway in front of fake_lsp.py, whose FAKE_LSP_STARTUP_DELAY stands
in for the real server's std preparation and whose FAKE_LSP_PID_LOG says which
process received a session's first message.

A green run here means nothing unless the checks can fail, so the same run
mutates the gateway source six ways (no pool cleanup at shutdown, a claimed
child handed back to the pool, no age rotation, no spawn backoff, a claim
without the liveness check, a child judged dead dropped without a stop) and
requires each mutant to turn its own check red with its own assertion.  Cases run in parallel threads: each owns its gateway, port and files.
"""

import asyncio
import concurrent.futures
import importlib.util
import logging
import os
import re
import shlex
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import traceback


HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
GATEWAY = os.path.join(ROOT, "playground", "lsp_gateway.py")
FAKE = os.path.join(HERE, "fake_lsp.py")
WRAPPER = os.path.join(ROOT, "playground", "sandbox", "run-lsp-sandboxed.sh")

_spec = importlib.util.spec_from_file_location(
    "_dawn_lsp_contract_helpers", os.path.join(HERE, "lsp_contract.py")
)
c = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(c)

# The fake's pre-read pause; cold initialize can be no faster than this, a
# warm one has already paid it.
STARTUP = 1.0
COLD_FLOOR = 0.9
HIT_CEILING = 0.3


def read_text(path):
    with open(path, encoding="utf-8", errors="replace") as stream:
        return stream.read()


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    try:
        stat = read_text("/proc/%d/stat" % pid)
    except OSError:
        return False
    return stat[stat.rfind(")") + 2:][:1] not in ("Z", "X")


def wait_for(predicate, timeout, label):
    deadline = time.monotonic() + timeout
    while True:
        value = predicate()
        if value:
            return value
        if time.monotonic() >= deadline:
            raise AssertionError(label)
        time.sleep(0.02)


class Gateway:
    """One gateway process (the real file or a mutant copy) and its files."""

    def __init__(self, source, temp, **env):
        self.temp = temp
        self.port = c.free_port()
        self.log_path = os.path.join(temp, "gateway.log")
        self.pid_log = os.path.join(temp, "pids.log")
        path = os.path.join(temp, "lsp_gateway.py")
        with open(path, "w", encoding="utf-8") as stream:
            stream.write(source)
        environment = c.gateway_environment(self.port, os.path.join(temp, "audit.jsonl"))
        environment.update({
            "PLAY_LSP_TILE_MAIN": "",
            "PLAY_LSP_SOURCE_BYTES": "4096",
            "PLAY_LSP_SETUP_SECONDS": "10",
            "PLAY_LSP_WARM_POOL_SIZE": "1",
            "PLAY_LSP_WARM_MAX_AGE_SECONDS": "60",
            "FAKE_LSP_STARTUP_DELAY": str(STARTUP),
            "FAKE_LSP_PID_LOG": self.pid_log,
        })
        environment.update(env)
        with open(self.log_path, "wb") as log:
            self.proc = subprocess.Popen(
                [sys.executable, "-B", path],
                cwd=temp,
                env=environment,
                stdout=log,
                stderr=subprocess.STDOUT,
            )
        wait_for(self.listening, 5, "gateway did not listen")

    def listening(self):
        if self.proc.poll() is not None:
            raise AssertionError("gateway exited early:\n" + self.log())
        try:
            socket.create_connection(("127.0.0.1", self.port), timeout=0.1).close()
            return True
        except OSError:
            return False

    def log(self):
        return read_text(self.log_path)

    def events(self, kind):
        try:
            lines = read_text(self.pid_log).splitlines()
        except FileNotFoundError:
            return []
        return [int(line.split()[1]) for line in lines if line.split()[0] == kind]

    def warm_ready(self, excluded=()):
        """The pid of a started, unclaimed child older than STARTUP."""
        started = [pid for pid in self.events("start") if pid not in excluded]
        taken = set(self.events("first"))
        fresh = [pid for pid in started if pid not in taken and alive(pid)]
        if not fresh:
            return None
        time.sleep(STARTUP + 0.2)
        return fresh[-1]

    def connect(self):
        stream, response = c.upgrade_when_available(self.port)
        assert response.startswith(b"HTTP/1.1 101 "), response
        # The contract's initialize() sends two fragments; without NODELAY,
        # Nagle and delayed ACK add ~40 ms that belong to this client.
        stream.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return c.WebSocket(stream)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()

    def reap_leftovers(self):
        # A failing mutant may leave lingering fake children; never leak them.
        for pid in self.events("start") + self.events("helper"):
            if alive(pid):
                try:
                    os.kill(pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass


def run_gateway_case(case, source, **env):
    with tempfile.TemporaryDirectory(prefix="dawn-lsp-warm-") as temp:
        gateway = Gateway(source, temp, **env)
        try:
            return case(gateway)
        finally:
            gateway.stop()
            gateway.reap_leftovers()


def timed_initialize(ws, request_id=1):
    started = time.monotonic()
    c.initialize(ws, request_id)
    return time.monotonic() - started


def end_lines(gateway):
    return [line for line in gateway.log().splitlines() if " end child_rc=" in line]


def first_pid_after(gateway, before):
    return wait_for(
        lambda: next((pid for pid in gateway.events("first") if pid not in before), None),
        3,
        "no child received the session's first message",
    )


# Gateway cases.


def case_cold_baseline(gateway):
    ws = gateway.connect()
    elapsed = timed_initialize(ws)
    ws.close()
    assert elapsed >= COLD_FLOOR, ("COLD_INITIALIZE_TOO_FAST", elapsed)
    line = wait_for(lambda: end_lines(gateway), 5, "no end line")[0]
    assert " pool_hit=false " in line, line
    return elapsed


def session_pids(gateway):
    """The child pid of each session, in admission order, from the gateway."""
    return [
        int(match.group(1))
        for match in re.finditer(r" child-(?:claim warm=\w+|start) pid=(\d+)", gateway.log())
    ]


def case_hit_is_fast_and_single_use(gateway):
    warm = wait_for(gateway.warm_ready, 5, "no warm child")
    timings = []
    # Three sessions one after another.  With a pool of one, a child that
    # went back to the pool after its session would sit behind the refill
    # started at the first claim, so only the third connection can meet it.
    for index in range(3):
        if index:
            # Long enough for the refill to finish its preparation.
            time.sleep(STARTUP + 0.5)
        ws = gateway.connect()
        timings.append(timed_initialize(ws, index + 1))
        wait_for(lambda: len(session_pids(gateway)) > index, 3, "no session pid")
        ws.close()
    pids = session_pids(gateway)
    assert pids[0] == warm, ("CLAIMED_PID_IS_NOT_THE_WARM_ONE", pids, warm)
    assert len(set(pids)) == 3, ("CONNECTION_REUSED_PID", pids)
    for pid in pids:
        wait_for(lambda: not alive(pid), 5, "WARM_CHILD_SURVIVED_ITS_SESSION")
        assert pid in gateway.events("start") and pid in gateway.events("first")
    assert max(timings) < HIT_CEILING, ("WARM_INITIALIZE_NOT_FAST", timings)
    lines = wait_for(lambda: len(end_lines(gateway)) >= 3 and end_lines(gateway), 5, "end lines")
    for line in lines:
        assert " pool_hit=true " in line and " close_by=client close_code=1000 " in line, line
        assert re.search(r" init_ms=\d+ ", line), line
    return tuple(round(value * 1000, 1) for value in timings)


def case_dead_warm_child_falls_back_cold(gateway):
    warm = wait_for(gateway.warm_ready, 5, "no warm child")
    os.kill(warm, signal.SIGKILL)
    # SIGKILL is asynchronous: wait until the kernel moves the child out of a
    # live state (zombie or reaped) before connecting, so this case exercises
    # pre-claim death rather than racing claim against signal delivery.
    wait_for(lambda: not alive(warm), 5, "killed warm child did not exit")
    ws = gateway.connect()
    elapsed = timed_initialize(ws)
    first = first_pid_after(gateway, ())
    ws.close()
    assert first != warm, ("DEAD_WARM_CHILD_CLAIMED", warm)
    assert elapsed >= COLD_FLOOR, ("FALLBACK_WAS_NOT_COLD", elapsed)
    line = wait_for(lambda: end_lines(gateway), 5, "no end line")[0]
    assert " pool_hit=false " in line, line
    return elapsed


def case_age_rotation(gateway):
    first = wait_for(lambda: gateway.events("start"), 5, "no warm child")[0]
    wait_for(lambda: not alive(first), 4, "WARM_CHILD_NOT_ROTATED")
    replacement = wait_for(
        lambda: next((pid for pid in gateway.events("start") if pid != first), None),
        4,
        "ROTATED_CHILD_NOT_REPLACED",
    )
    assert "warm-retire reason=age" in gateway.log(), gateway.log()
    ws = gateway.connect()
    c.initialize(ws)
    served = first_pid_after(gateway, ())
    ws.close()
    assert served != first, ("EXPIRED_CHILD_SERVED", first)
    return replacement


def case_shutdown_reaps_everything(gateway):
    warm = wait_for(gateway.warm_ready, 5, "no warm child")
    ws = gateway.connect()
    c.initialize(ws)
    active = first_pid_after(gateway, ())
    assert active == warm
    refill = wait_for(
        lambda: next((pid for pid in gateway.events("start") if pid != active), None),
        5,
        "pool was not refilled behind the active session",
    )
    assert alive(active) and alive(refill)
    gateway.proc.terminate()
    gateway.proc.wait(timeout=15)
    ws.expect_close(1000)
    ws.stream.close()
    started = gateway.events("start") + gateway.events("helper")
    survivors = [pid for pid in started if alive(pid)]
    assert not survivors, ("CHILDREN_SURVIVED_SHUTDOWN", survivors, started)
    assert "warm-retire reason=shutdown" in gateway.log(), gateway.log()
    return started


def case_backoff(gateway):
    time.sleep(3.5)
    spawns = gateway.log().count("warm-spawn pid=")
    assert 2 <= spawns <= 5, ("WARM_SPAWN_NOT_BACKED_OFF", spawns)
    assert "warm-backoff failures=2 delay_ms=2000" in gateway.log(), gateway.log()
    return spawns


def close_with(ws, payload):
    ws.send_frame(8, payload)
    _, opcode, echoed = ws.recv_frame()
    assert opcode == 8, opcode
    ws.stream.close()
    return echoed


def case_close_reasons(gateway):
    hostile = "bye\x1b[2J\nsession=forged pool_hit=true ‮done"
    sent = (
        (struct.pack("!H", 4001) + hostile.encode("utf-8"), "4001", None),
        (struct.pack("!H", 1000) + b"fallback", "1000", '"fallback"'),
        (b"", "1005", '""'),
    )
    for index, (payload, code, _) in enumerate(sent):
        ws = gateway.connect()
        c.initialize(ws, index + 1)
        ws.send_json(c.note("textDocument/didOpen", {
            "textDocument": {"uri": c.URI, "version": 1, "text": "SOURCE_TEXT_CANARY"}
        }))
        assert ws.recv_json()["method"] == "textDocument/publishDiagnostics"
        close_with(ws, payload)
        wait_for(lambda: len(end_lines(gateway)) > index, 5, "no end line")

    ws = gateway.connect()
    c.initialize(ws, 9)
    ws.send_json(c.note("textDocument/didOpen", {
        "textDocument": {"uri": "file:///etc/passwd", "version": 1, "text": "()"}
    }))
    ws.expect_close(1008)
    ws.stream.close()
    lines = wait_for(lambda: len(end_lines(gateway)) >= 4 and end_lines(gateway), 5, "end")

    log = gateway.log()
    assert "\x1b" not in log and "‮" not in log, "CONTROL_CHARACTER_LOGGED"
    assert "SOURCE_TEXT_CANARY" not in log, "SOURCE_LOGGED"
    hostile_line = next(line for line in lines if " close_code=4001 " in line)
    assert hostile_line.endswith(
        'close_by=client close_code=4001 close_reason="bye?[2J?session=forged pool_hit=true ?done"'
    ), hostile_line
    assert hostile_line.count("pool_hit=") == 2, hostile_line
    for _, code, reason in sent[1:]:
        line = next(line for line in lines if " close_code=%s " % code in line)
        assert line.endswith("close_by=client close_code=%s close_reason=%s" % (code, reason)), line
    refused = next(line for line in lines if " close_code=1008 " in line)
    assert refused.endswith(
        'close_by=gateway close_code=1008 close_reason="only the Playground document URI is allowed"'
    ), refused
    return lines


# In-process cases: the pool and the parser as objects.


_LOADED = iter(range(1 << 30))


def load_gateway(source):
    # dataclasses look their module up in sys.modules; one name per load
    # keeps parallel cases and mutants apart.
    name = "_dawn_lsp_gateway_pool_%d" % next(_LOADED)
    module = type(sys)(name)
    module.__file__ = GATEWAY
    sys.modules[name] = module
    exec(compile(source, GATEWAY, "exec"), module.__dict__)
    return module


def pool_config(gw, **overrides):
    values = dict(
        host="127.0.0.1",
        port=0,
        origins=frozenset({c.ORIGIN}),
        max_sessions=2,
        source_bytes=4096,
        message_bytes=4096,
        idle_seconds=15,
        lifetime_seconds=20,
        setup_seconds=10,
        handshake_seconds=2,
        ping_seconds=10,
        shutdown_seconds=1,
        unsafe_local=True,
        child_argv=(sys.executable, "-B", FAKE),
        sandbox_script="",
        warm_pool_size=1,
        warm_max_age_seconds=60,
    )
    values.update(overrides)
    return gw.Config(**values)


async def until(predicate, timeout, label):
    deadline = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() >= deadline:
            raise AssertionError(label)
        await asyncio.sleep(0.01)


def recording(gw, pool):
    """Every process the pool starts, so a failing case can still reap it."""
    started = []
    spawn = pool._spawn

    async def record(config, unit_id):
        proc = await spawn(config, unit_id)
        started.append(proc)
        return proc

    pool._spawn = record
    return started


async def close_pool(pool, started, quiet=False):
    """aclose(), bounded: a mutant may leave a child aclose() waits on forever.

    ``quiet`` keeps a failure already propagating as the case's verdict.
    """
    try:
        await asyncio.wait_for(pool.aclose(), 4)
    except asyncio.TimeoutError:
        for proc in started:
            if proc.returncode is None:
                proc.kill()
        for task in list(pool._tasks):
            task.cancel()
        await asyncio.gather(*list(pool._tasks), return_exceptions=True)
        if not quiet:
            raise AssertionError("POOL_CLOSE_HUNG")


async def stop_and_release(gw, pool, child):
    await gw.stop_child(pool.config, child.unit_id, child.proc, "test", lsp_shutdown=False)
    pool.release()


def case_exhaustion_and_budget(source):
    gw = load_gateway(source)

    async def scenario():
        pool = gw.WarmSandboxPool(pool_config(gw))
        peak = [0]
        live = []

        async def counting_spawn(config, unit_id):
            proc = await gw.spawn_child(config, unit_id)
            live.append(proc)
            peak[0] = max(peak[0], sum(1 for item in live if item.returncode is None))
            return proc

        pool._spawn = counting_spawn
        started = recording(gw, pool)
        pool.start()
        try:
            await until(lambda: pool.entries, 5, "no warm child")
            warm_pid = pool.entries[0].proc.pid
            first, first_hit = await pool.acquire("a" * 32, 2)
            # Same tick: the refill has not run, so the pool is exhausted.
            second, second_hit = await pool.acquire("b" * 32, 2)
            assert first_hit and first.proc.pid == warm_pid, "FIRST_CLAIM_MISSED_POOL"
            assert not second_hit and second.proc.pid != warm_pid, "EXHAUSTED_POOL_NOT_COLD"
            assert pool.children == 2
            try:
                await pool.acquire("c" * 32, 0.3)
            except gw.GatewayError as error:
                assert error.code == 1013, error.code
            else:
                raise AssertionError("BUDGET_EXCEEDED_BY_THIRD_CHILD")
            await asyncio.sleep(0.2)
            assert not pool.entries and pool.children == 2, "REFILL_EXCEEDED_BUDGET"
            await stop_and_release(gw, pool, first)
            await until(lambda: pool.entries, 5, "no refill after a release")
            assert pool.entries[0].proc.pid not in {warm_pid, second.proc.pid}
            await stop_and_release(gw, pool, second)
        except BaseException:
            await close_pool(pool, started, quiet=True)
            raise
        await close_pool(pool, started)
        assert pool.children == 0, pool.children
        assert peak[0] <= 2, ("CHILD_BUDGET_EXCEEDED", peak[0])
        assert all(proc.returncode is not None for proc in live)
        return peak[0]

    return asyncio.run(scenario())


def case_claim_checks_liveness(source):
    gw = load_gateway(source)

    async def scenario():
        pool = gw.WarmSandboxPool(pool_config(gw, warm_max_age_seconds=60))
        started = recording(gw, pool)
        pool.start()
        try:
            await until(lambda: pool.entries, 5, "no warm child")
            warm = pool.entries[0]
            os.kill(warm.proc.pid, signal.SIGKILL)
            # Block the loop synchronously until the child is an unreaped
            # zombie, so returncode alone still says "running".
            wait_for(lambda: not alive(warm.proc.pid), 5, "killed warm child did not exit")
            assert warm.proc.returncode is None
            claimed = pool.try_claim()
            assert claimed is None, "DEAD_WARM_CHILD_CLAIMED"
            child, hit = await pool.acquire("d" * 32, 2)
            assert not hit and child.proc.pid != warm.proc.pid
            await stop_and_release(gw, pool, child)
        except BaseException:
            await close_pool(pool, started, quiet=True)
            raise
        await close_pool(pool, started)
        return pool.children

    return asyncio.run(scenario())


def case_misjudged_child_is_stopped(source):
    gw = load_gateway(source)

    async def scenario():
        pool = gw.WarmSandboxPool(pool_config(gw, max_sessions=1))
        started = recording(gw, pool)
        pool.start()
        try:
            await until(lambda: pool.entries, 5, "no warm child")
            live = pool.entries[0].proc
            # A live child the liveness probe cannot see (procfs hidepid).
            gw.process_alive = lambda proc: False
            assert pool.try_claim() is None
            await until(lambda: live.returncode is not None, 3, "MISJUDGED_CHILD_LEAKED")
            await until(lambda: pool.children <= 1, 5, "MISJUDGED_SLOT_LEAKED")
        except BaseException:
            await close_pool(pool, started, quiet=True)
            raise
        await close_pool(pool, started)
        assert pool.children == 0, ("MISJUDGED_SLOT_LEAKED", pool.children)
        return live.returncode

    return asyncio.run(scenario())


def case_lifetime_and_parser(source):
    gw = load_gateway(source)
    wrapper = read_text(WRAPPER)
    match = re.search(r"--property=RuntimeMaxSec=(\d+)m\b", wrapper)
    assert match and int(match.group(1)) * 60 == gw.SANDBOX_RUNTIME_SECONDS, (
        "GATEWAY_RUNTIME_DRIFTED_FROM_WRAPPER"
    )
    assert gw.session_lifetime_seconds(1800, 0.2) == 1800
    assert gw.session_lifetime_seconds(1800, 600) == 1230
    assert gw.session_lifetime_seconds(1800, gw.HARD_WARM_MAX_AGE_SECONDS) == 630
    assert gw.session_lifetime_seconds(20, 600) == 20
    assert (
        gw.HARD_WARM_MAX_AGE_SECONDS + gw.HARD_LIFETIME_SECONDS // 3
        <= gw.SANDBOX_RUNTIME_SECONDS - gw.SANDBOX_RUNTIME_MARGIN_SECONDS
    )

    assert gw.close_reason_for_log("a\nb\x1b ‮c") == '"a?b???c"'
    assert gw.close_reason_for_log("x" * 200) == '"' + "x" * 64 + '"'
    assert gw.close_reason_for_log("清理") == '"\\u6e05\\u7406"'

    class Writer:
        def __init__(self):
            self.data = bytearray()

        def write(self, data):
            self.data.extend(data)

        async def drain(self):
            return None

    def frame(opcode, payload):
        mask = b"\x01\x02\x03\x04"
        masked = bytes(value ^ mask[index & 3] for index, value in enumerate(payload))
        return bytes((0x80 | opcode, 0x80 | len(payload))) + mask + masked

    async def parse(payload):
        reader = asyncio.StreamReader()
        reader.feed_data(frame(8, payload))
        ws = gw.WebSocket(reader, Writer(), 4096)
        assert await ws.recv_text() is None
        return ws.peer_close, bytes(ws.writer.data)

    peer, echoed = asyncio.run(parse(struct.pack("!H", 4002) + "ré".encode()))
    assert peer == (4002, "ré") and echoed[2:4] == struct.pack("!H", 4002), (peer, echoed)
    peer, echoed = asyncio.run(parse(b""))
    assert peer == (1005, "") and echoed[2:4] == struct.pack("!H", 1000), (peer, echoed)
    return True


def case_config(source):
    gw = load_gateway(source)
    environment = {
        "PLAY_LSP_ORIGINS": c.ORIGIN,
        "PLAY_LSP_UNSAFE_LOCAL": "1",
        "PLAY_LSP_CHILD": "true",
        "PLAY_LSP_TILE_MAIN": "",
    }
    saved = dict(os.environ)
    try:
        os.environ.update(environment)
        for name in ("PLAY_LSP_WARM_POOL_SIZE", "PLAY_LSP_WARM_MAX_AGE_SECONDS", "PLAY_LSP_MAX_SESSIONS"):
            os.environ.pop(name, None)
        config = gw.Config.from_env()
        assert config.warm_pool_size == 1 and config.warm_max_age_seconds == 600
        os.environ["PLAY_LSP_MAX_SESSIONS"] = "1"
        os.environ["PLAY_LSP_WARM_POOL_SIZE"] = "2"
        try:
            gw.Config.from_env()
        except SystemExit:
            pass
        else:
            raise AssertionError("POOL_LARGER_THAN_BUDGET_ACCEPTED")
        os.environ["PLAY_LSP_WARM_POOL_SIZE"] = "0"
        assert gw.Config.from_env().warm_pool_size == 0
        os.environ["PLAY_LSP_WARM_MAX_AGE_SECONDS"] = "1201"
        try:
            gw.Config.from_env()
        except SystemExit:
            pass
        else:
            raise AssertionError("WARM_AGE_ABOVE_CEILING_ACCEPTED")
    finally:
        os.environ.clear()
        os.environ.update(saved)
    return True


def gateway(case, **env):
    return lambda source: run_gateway_case(case, source, **env)


LINGER = {"FAKE_LSP_LINGER": "30"}
EXITING_CHILD = {
    "PLAY_LSP_CHILD": "%s -c %s" % (shlex.quote(sys.executable), shlex.quote("raise SystemExit(3)")),
}

CASES = {
    "cold start pays the child's whole preparation": gateway(
        case_cold_baseline, PLAY_LSP_WARM_POOL_SIZE="0"
    ),
    "pool hit is fast, single use, and the refill is a new PID": gateway(
        case_hit_is_fast_and_single_use
    ),
    "a warm child that died falls back to a cold start": gateway(
        case_dead_warm_child_falls_back_cold
    ),
    "a warm child past its age is replaced by a new PID": gateway(
        case_age_rotation, PLAY_LSP_WARM_MAX_AGE_SECONDS="1", FAKE_LSP_STARTUP_DELAY="0.1"
    ),
    "SIGTERM leaves no active or warm child alive": gateway(
        case_shutdown_reaps_everything, **LINGER
    ),
    "a child that dies unclaimed is respawned with backoff": gateway(
        case_backoff, **EXITING_CHILD
    ),
    "peer close code/reason is logged, sanitized, without source": gateway(
        case_close_reasons, FAKE_LSP_STARTUP_DELAY="0"
    ),
    "exhausted pool starts cold and never exceeds the child budget": case_exhaustion_and_budget,
    "a claim skips a dead but unreaped warm child": case_claim_checks_liveness,
    "a live child misjudged dead is still stopped and released": case_misjudged_child_is_stopped,
    "lifetime clamp, wrapper RuntimeMaxSec and close parsing": case_lifetime_and_parser,
    "pool configuration defaults and bounds": case_config,
}

# Each mutant must turn the named case red with the named assertion, not with
# some unrelated error.
MUTANTS = (
    (
        "no pool cleanup at shutdown",
        "SIGTERM leaves no active or warm child alive",
        "CHILDREN_SURVIVED_SHUTDOWN",
        (
            ("            self.pool.begin_close()\n", ""),
            ("            await self.pool.aclose()\n", ""),
        ),
    ),
    (
        "claimed child handed back to the pool (PID reuse)",
        "pool hit is fast, single use, and the refill is a new PID",
        "CONNECTION_REUSED_PID",
        (
            (
                "    async def graceful_child_stop(self) -> None:\n"
                "        if self.child is None:\n"
                "            return\n",
                "    async def graceful_child_stop(self) -> None:\n"
                "        if self.child is None:\n"
                "            return\n"
                "        if self.pool_hit:\n"
                "            self.child.state = \"warm\"\n"
                "            self.child.spawned = time.monotonic()\n"
                "            self.pool.entries.append(self.child)\n"
                "            self.child = None\n"
                "            return\n",
            ),
        ),
    ),
    (
        "age rotation skipped",
        "a warm child past its age is replaced by a new PID",
        "WARM_CHILD_NOT_ROTATED",
        (("                if now - child.spawned >= self.max_age:\n", "                if False:\n"),),
    ),
    (
        "spawn backoff removed",
        "a child that dies unclaimed is respawned with backoff",
        "WARM_SPAWN_NOT_BACKED_OFF",
        (("WARM_BACKOFF_INITIAL_SECONDS = 1.0\n", "WARM_BACKOFF_INITIAL_SECONDS = 0.0\n"),),
    ),
    (
        "claim without liveness check",
        "a claim skips a dead but unreaped warm child",
        "DEAD_WARM_CHILD_CLAIMED",
        (("            if not process_alive(child.proc):\n", "            if False:\n"),),
    ),
    (
        "child judged dead dropped without a stop",
        "a live child misjudged dead is still stopped and released",
        "MISJUDGED_CHILD_LEAKED",
        ((
            "                self._record_failure()\n"
            "                self._retire(child, \"dead\")\n"
            "                continue\n",
            "                continue\n",
        ),),
    ),
)


def run(case, source):
    started = time.monotonic()
    try:
        value = case(source)
    except AssertionError as error:
        detail = error.args[0] if len(error.args) == 1 else error.args
        return False, time.monotonic() - started, detail if isinstance(detail, str) else repr(detail)
    except Exception:
        return False, time.monotonic() - started, traceback.format_exc()
    return True, time.monotonic() - started, value


def main():
    # In-process pool cases log through the gateway's logger; only the
    # subprocess gateways' logs are evidence here.
    logging.getLogger("dawn-play-lsp").setLevel(logging.CRITICAL)
    source = read_text(GATEWAY)
    jobs = {("case", label): (CASES[label], source) for label in CASES}
    for name, target, _, edits in MUTANTS:
        mutated = source
        for old, new in edits:
            mutated = c.mutate_once(mutated, old, new)
        jobs[("mutant", name)] = (CASES[target], mutated)

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as executor:
        futures = {key: executor.submit(run, *job) for key, job in jobs.items()}
        results = {key: future.result() for key, future in futures.items()}

    failed = 0
    for label in CASES:
        passed, seconds, detail = results[("case", label)]
        if passed:
            print("  ok  %s (%.2f s) %s" % (label, seconds, detail if isinstance(detail, (int, float, tuple)) else ""))
        else:
            failed += 1
            print("FAIL  %s (%.2f s)\n%s" % (label, seconds, detail))
    for name, target, marker, _ in MUTANTS:
        passed, seconds, detail = results[("mutant", name)]
        if passed:
            failed += 1
            print("FAIL  mutant stayed green: %s -> %s" % (name, target))
        elif marker not in detail:
            failed += 1
            print("FAIL  mutant red for another reason: %s -> %s\n%s" % (name, target, detail))
        else:
            print("  ok  mutant turns red: %s -> %s: %s" % (name, target, detail.strip().splitlines()[-1][:200]))
    total = len(CASES) + len(MUTANTS)
    print("----")
    print("%d passed, %d failed" % (total - failed, failed))
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
