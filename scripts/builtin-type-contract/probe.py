#!/usr/bin/env python3
from concurrent.futures import ThreadPoolExecutor
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lsp_hover import hover_code  # noqa: E402


ROOT = Path(__file__).resolve().parents[2]
TIMEOUT = 180
PUBLIC_TYPES = [
    {"name": "Int", "params": []},
    {"name": "Char", "params": []},
    {"name": "Loc", "params": []},
    {"name": "Float", "params": []},
    {"name": "Bool", "params": []},
    {"name": "String", "params": []},
    {"name": "Bytes", "params": []},
    {"name": "I64Buf", "params": []},
    {"name": "F64Buf", "params": []},
    {"name": "Unit", "params": []},
    {"name": "List", "params": ["T"]},
    {"name": "Map", "params": ["K", "V"]},
    {"name": "Set", "params": ["T"]},
]
PUBLIC_NAMES = {info["name"] for info in PUBLIC_TYPES}
DOCUMENTED_TYPES = [
    {**info, "use": "any"} for info in PUBLIC_TYPES
] + [{"name": "Never", "params": [], "use": "return"}]
PRELUDE_ADTS = {"Option", "Result", "ForeignError"}
HIDDEN_TYPES = {"Array", "Never"}
NEWLY_DOCUMENTED_FUNCTIONS = {
    "char_is_letter",
    "char_is_digit",
    "char_is_alnum",
    "char_is_upper",
    "char_is_lower",
    "char_is_space",
}


def detect_probe_jobs():
    raw = os.environ.get("DAWN_PROBE_JOBS", "").strip()
    if raw:
        try:
            n = int(raw)
        except ValueError:
            raise SystemExit(f"error: DAWN_PROBE_JOBS must be a positive integer: {raw}")
        if n < 1:
            raise SystemExit(f"error: DAWN_PROBE_JOBS must be >= 1: {raw}")
        return min(n, 4)
    try:
        cpus = len(os.sched_getaffinity(0))
    except AttributeError:
        cpus = os.cpu_count() or 1
    return max(1, min(cpus, 4))


_NATIVE_MODE = False


def java_command(jar, *args):
    if _NATIVE_MODE:
        return [str(jar), *args]
    java_bin = os.environ.get("DAWN_JAVA") or "java"
    return [
        java_bin,
        "-XX:-UsePerfData",
        "-XX:TieredStopAtLevel=1",
        "-Xss512m",
        "-Xmx2g",
        "-XX:+UseSerialGC",
        "-jar",
        str(jar),
        *args,
    ]


def parse_diagnostics(lines):
    return [
        fields[4:6]
        for fields in (line.split("\t") for line in lines)
        if len(fields) >= 6 and fields[0] == "D"
    ]


def split_sections(output, expected):
    wanted = set(expected)
    sections = {}
    cur = None
    buf = []
    for line in output.splitlines():
        if line.startswith("== ") and line.endswith(" =="):
            cand = line[3:-3]
            if cand in wanted:
                if cur is not None:
                    sections[cur] = buf
                cur = cand
                buf = []
                continue
        if cur is not None:
            buf.append(line)
    if cur is not None:
        sections[cur] = buf
    return sections


def batch_checker_diagnostics(jar, files, cwd):
    if not files:
        return {}
    proc = subprocess.run(
        java_command(jar, "__check", *files),
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=TIMEOUT,
    )
    if len(files) == 1:
        if proc.returncode != 0:
            return {files[0]: None}
        return {files[0]: parse_diagnostics(proc.stdout.splitlines())}
    sections = split_sections(proc.stdout, files)
    if proc.returncode == 0 and all(f in sections for f in files):
        return {f: parse_diagnostics(sections[f]) for f in files}
    mid = len(files) // 2
    out = batch_checker_diagnostics(jar, files[:mid], cwd)
    out.update(batch_checker_diagnostics(jar, files[mid:], cwd))
    return out


def checker_is_complete(jar):
    source = (
        "fn accepts[@s](c: Char, b: Bytes, w: I64Buf@s, m: Map[String, Int], "
        "s: Set[Int]) -> Unit = ()\n"
        "fn rejects(x: Zzzzz) -> Unit = ()\n"
    )
    expected_hint = (
        "builtin types: Int, Char, Loc, Float, Bool, String, Bytes, I64Buf, F64Buf, Unit, "
        "List, Map, Set — or declare `type Zzzzz = ...`"
    )
    with tempfile.TemporaryDirectory(prefix="dawn-builtin-types-") as tmp:
        path = Path(tmp) / "probe.dawn"
        path.write_text(source)
        diags = batch_checker_diagnostics(jar, [str(path)], ROOT)[str(path)]
    return diags is not None and diags == [["unknown type: Zzzzz", expected_hint]]


def checker_diagnostics(jar, source, standalone=False):
    with tempfile.TemporaryDirectory(prefix="dawn-never-context-") as tmp:
        path = Path(tmp) / "probe.dawn"
        path.write_text(source)
        cwd = Path(tmp) if standalone else ROOT
        return batch_checker_diagnostics(jar, [str(path)], cwd)[str(path)]


def checker_accepts(jar, source):
    return checker_diagnostics(jar, source) == []


def checker_rejects(jar, source, message, standalone=False):
    diagnostics = checker_diagnostics(jar, source, standalone=standalone)
    return diagnostics is not None and [fields[0] for fields in diagnostics] == [message]


def batched_root_checks(jar):
    storage_message = "`Never` can only be written as a function return type"
    expected_hint = (
        "builtin types: Int, Char, Loc, Float, Bool, String, Bytes, I64Buf, F64Buf, Unit, "
        "List, Map, Set — or declare `type Zzzzz = ...`"
    )
    cases = [
        (
            "CHECKER_TYPE_INVENTORY",
            "fn accepts[@s](c: Char, b: Bytes, w: I64Buf@s, m: Map[String, Int], "
            "s: Set[Int]) -> Unit = ()\n"
            "fn rejects(x: Zzzzz) -> Unit = ()\n",
        ),
        ("NEVER_TOP_RETURN", 'fn top_return_contract() -> Never = panic("top")\n'),
        (
            "NEVER_LOCAL_RETURN",
            "fn local_return_outer() -> Never = {\n"
            '  fn local_return_contract() -> Never = panic("local")\n'
            "  local_return_contract()\n"
            "}\n",
        ),
        (
            "NEVER_TRAIT_RETURN",
            "trait TraitReturnContract[T] {\n"
            "  fn trait_return_contract(value: T) -> Never\n"
            '  fn trait_default_contract(value: T) -> Never = panic("default")\n'
            "}\n",
        ),
        (
            "NEVER_IMPL_RETURN",
            "trait ImplReturnTrait[T] {\n"
            "  fn impl_return_contract(value: T) -> Never\n"
            "}\n"
            "type ImplReturnToken = ImplReturnToken\n"
            "impl ImplReturnTrait[ImplReturnToken] {\n"
            '  fn impl_return_contract(value: ImplReturnToken) -> Never = panic("impl")\n'
            "}\n",
        ),
        (
            "NEVER_EFFECT_RETURN",
            "effect EffectReturnContract {\n"
            "  fn effect_return_contract() -> Never\n"
            "}\n",
        ),
        (
            "NEVER_FUNCTION_TYPE_RETURN",
            "alias NeverFunctionContract = fn() -> Never\n"
            "alias NestedNeverFunctionContract = fn(Int) -> fn() -> Never\n"
            "type NeverFunctionHolder = { run: fn() -> Never }\n",
        ),
        (
            "NEVER_STORAGE_PARAMETER",
            "fn storage_parameter_contract(value: Never) -> Unit = ()\n",
        ),
        (
            "NEVER_STORAGE_FIELD",
            "type StorageFieldContract = { value: Never }\n",
        ),
        (
            "NEVER_STORAGE_CONST",
            'const NEVER_STORAGE_CONST_CONTRACT: Never = panic("const")\n',
        ),
        (
            "NEVER_STORAGE_LET",
            "fn storage_let_outer() -> Unit = {\n"
            '  let storage_let_contract: Never = panic("let")\n'
            "  ()\n"
            "}\n",
        ),
        (
            "NEVER_STORAGE_GENERIC",
            "fn storage_generic_contract() -> List[Never] = []\n",
        ),
        (
            "NEVER_STORAGE_TUPLE",
            'fn storage_tuple_contract() -> (Never, Int) = panic("tuple")\n',
        ),
        (
            "NEVER_FUNCTION_PARAMETER",
            "fn function_parameter_contract(f: fn(Never) -> Unit) -> Unit = ()\n",
        ),
        (
            "NEVER_STORAGE_ASSOC",
            "trait StorageAssocTrait[T] {\n"
            "  type Item\n"
            "  fn assoc_owner(value: T) -> T\n"
            "}\n"
            "type StorageAssocSubject = StorageAssocSubject\n"
            "impl StorageAssocTrait[StorageAssocSubject] {\n"
            "  type Item = Never\n"
            "  fn assoc_owner(value: StorageAssocSubject) -> StorageAssocSubject = value\n"
            "}\n",
        ),
        (
            "NEVER_ALIAS_DIRECT",
            "alias AliasDirectContract = Never\n",
        ),
        (
            "NEVER_RESERVED_TYPE",
            "type Never = ReservedNameContract\n",
        ),
        (
            "NEVER_RESERVED_TPARAM",
            "fn reserved_type_parameter_contract[Never](value: Int) -> Unit = ()\n",
        ),
        (
            "NEVER_BODY_DIVERGES",
            "fn body_contract() -> Never = ()\n",
        ),
    ]
    with tempfile.TemporaryDirectory(prefix="dawn-builtin-types-") as tmp:
        tmp_path = Path(tmp)
        key_to_path = {}
        files = []
        for idx, (key, source) in enumerate(cases):
            case_dir = tmp_path / f"c{idx:02d}"
            case_dir.mkdir()
            p = case_dir / "probe.dawn"
            p.write_text(source)
            s = str(p)
            key_to_path[key] = s
            files.append(s)
        results = batch_checker_diagnostics(jar, files, ROOT)

    def accepts(key):
        return results[key_to_path[key]] == []

    def rejects(key, message):
        diags = results[key_to_path[key]]
        return diags is not None and [fields[0] for fields in diags] == [message]

    inv_diags = results[key_to_path["CHECKER_TYPE_INVENTORY"]]
    checker_complete = (
        inv_diags is not None
        and inv_diags == [["unknown type: Zzzzz", expected_hint]]
    )
    never_root = {
        "NEVER_TOP_RETURN": accepts("NEVER_TOP_RETURN"),
        "NEVER_LOCAL_RETURN": accepts("NEVER_LOCAL_RETURN"),
        "NEVER_TRAIT_RETURN": accepts("NEVER_TRAIT_RETURN"),
        "NEVER_IMPL_RETURN": accepts("NEVER_IMPL_RETURN"),
        "NEVER_EFFECT_RETURN": accepts("NEVER_EFFECT_RETURN"),
        "NEVER_FUNCTION_TYPE_RETURN": accepts("NEVER_FUNCTION_TYPE_RETURN"),
        "NEVER_STORAGE_PARAMETER": rejects("NEVER_STORAGE_PARAMETER", storage_message),
        "NEVER_STORAGE_FIELD": rejects("NEVER_STORAGE_FIELD", storage_message),
        "NEVER_STORAGE_CONST": rejects("NEVER_STORAGE_CONST", storage_message),
        "NEVER_STORAGE_LET": rejects("NEVER_STORAGE_LET", storage_message),
        "NEVER_STORAGE_GENERIC": rejects("NEVER_STORAGE_GENERIC", storage_message),
        "NEVER_STORAGE_TUPLE": rejects("NEVER_STORAGE_TUPLE", storage_message),
        "NEVER_FUNCTION_PARAMETER": rejects("NEVER_FUNCTION_PARAMETER", storage_message),
        "NEVER_STORAGE_ASSOC": rejects("NEVER_STORAGE_ASSOC", storage_message),
        "NEVER_ALIAS_DIRECT": rejects("NEVER_ALIAS_DIRECT", storage_message),
        "NEVER_RESERVED_NAME": (
            rejects(
                "NEVER_RESERVED_TYPE",
                "`Never` is a builtin type and cannot be redefined",
            )
            and rejects(
                "NEVER_RESERVED_TPARAM",
                "`Never` is a compiler-owned type name and cannot be a type parameter",
            )
        ),
        "NEVER_BODY_DIVERGES": rejects(
            "NEVER_BODY_DIVERGES",
            "function `body_contract` declares return type Never but its body is Unit",
        ),
    }
    return checker_complete, never_root


def io_exit_unit_ok(jar):
    return checker_rejects(
        jar,
        "use std/io\n"
        "use std/io.{Exit}\n"
        "fn io_exit_unit_contract(code: Int) -> Unit !Exit = io.exit(code)\n"
        "fn io_exit_never_contract(code: Int) -> Never !Exit = io.exit(code)\n",
        "function `io_exit_never_contract` declares return type Never but its body is Unit",
        standalone=True,
    )


def never_context_results(jar):
    _, root_results = batched_root_checks(jar)
    root_results["IO_EXIT_UNIT"] = io_exit_unit_ok(jar)
    return root_results


def lsp_exchange(jar, messages, wanted_ids):
    payload = b""
    for message in messages:
        body = json.dumps(message).encode()
        payload += b"Content-Length: %d\r\n\r\n%s" % (len(body), body)
    proc = subprocess.run(
        java_command(jar, "lsp"),
        cwd=ROOT,
        input=payload,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=TIMEOUT,
    )
    if proc.returncode != 0:
        return None
    data = proc.stdout
    offset = 0
    out = {}
    while offset < len(data):
        header_end = data.find(b"\r\n\r\n", offset)
        if header_end < 0:
            return None
        length = None
        for line in data[offset:header_end].decode("utf-8", "replace").split("\r\n"):
            if line.lower().startswith("content-length:"):
                length = int(line.split(":", 1)[1].strip())
        if length is None:
            return None
        body_start = header_end + 4
        frame = json.loads(data[body_start:body_start + length])
        offset = body_start + length
        frame_id = frame.get("id")
        if frame_id in wanted_ids:
            out[frame_id] = frame.get("result")
    return out if set(out) == set(wanted_ids) else None


def lsp_combined_results(jar):
    comp_cases = {
        "root": ("", 0, 0),
        "return": ("fn f() -> Nev", 0, len("fn f() -> Nev")),
        "function_type": ("alias F = fn() -> Nev", 0, len("alias F = fn() -> Nev")),
        "effect_return": (
            "effect Stop { fn stop() -> Nev",
            0,
            len("effect Stop { fn stop() -> Nev"),
        ),
        "parameter": ("fn f(value: Nev", 0, len("fn f(value: Nev")),
        "match_arm": (
            "fn f(value: Int) -> Int = match value { _ -> Nev",
            0,
            len("fn f(value: Int) -> Int = match value { _ -> Nev"),
        ),
    }
    hover_cases = {
        "top": 'fn hover_top() -> Never = panic("top")\n',
        "function_type": "alias HoverFn = fn() -> Never\n",
        "storage": "fn hover_storage(value: Never) -> Unit = ()\n",
        "handler_function_return": (
            "effect HoverHandlerFn { fn call(value: fn() -> Never) -> Unit }\n"
            "fn hover_handler_function_return() -> Unit = {\n"
            "  with handle HoverHandlerFn { call(value: fn() -> Never) => () }\n"
            "  ()\n"
            "}\n"
        ),
        "handler_storage": (
            "effect HoverHandlerStorage { fn stop(value: Int) -> Unit }\n"
            "fn hover_handler_storage() -> Unit = {\n"
            "  with handle HoverHandlerStorage { stop(value: Never) => () }\n"
            "  ()\n"
            "}\n"
        ),
    }
    messages = [
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"processId": None, "rootUri": None, "capabilities": {}},
        },
        {"jsonrpc": "2.0", "method": "initialized", "params": {}},
    ]
    comp_ids = {}
    hover_ids = {}
    next_id = 2
    for name, (source, line, character) in comp_cases.items():
        uri = (ROOT / f"zz_builtin_type_{name}.dawn").as_uri()
        messages.append({
            "jsonrpc": "2.0",
            "method": "textDocument/didOpen",
            "params": {
                "textDocument": {
                    "uri": uri,
                    "languageId": "dawn",
                    "version": 1,
                    "text": source,
                }
            },
        })
        comp_ids[next_id] = name
        messages.append({
            "jsonrpc": "2.0",
            "id": next_id,
            "method": "textDocument/completion",
            "params": {
                "textDocument": {"uri": uri},
                "position": {"line": line, "character": character},
            },
        })
        next_id += 1
    for name, source in hover_cases.items():
        uri = (ROOT / f"zz_builtin_type_hover_{name}.dawn").as_uri()
        messages.append({
            "jsonrpc": "2.0",
            "method": "textDocument/didOpen",
            "params": {
                "textDocument": {
                    "uri": uri,
                    "languageId": "dawn",
                    "version": 1,
                    "text": source,
                }
            },
        })
        offset = source.rindex("Never") + 1
        prefix = source[:offset]
        line = prefix.count("\n")
        character = len(prefix.rsplit("\n", 1)[-1])
        hover_ids[next_id] = name
        messages.append({
            "jsonrpc": "2.0",
            "id": next_id,
            "method": "textDocument/hover",
            "params": {
                "textDocument": {"uri": uri},
                "position": {"line": line, "character": character},
            },
        })
        next_id += 1
    messages.extend([
        {"jsonrpc": "2.0", "id": next_id, "method": "shutdown", "params": None},
        {"jsonrpc": "2.0", "method": "exit", "params": {}},
    ])
    frames = lsp_exchange(jar, messages, set(comp_ids) | set(hover_ids))
    if frames is None:
        return None, None
    comp_out = {}
    for frame_id, name in comp_ids.items():
        result = frames[frame_id]
        # a list not yet whole comes as a CompletionList (`isIncomplete`):
        # an empty word, as in `root` (docs/lsp-auto-import-design.md)
        if isinstance(result, dict):
            result = result.get("items")
        if not isinstance(result, list):
            comp_out = None
            break
        comp_out[name] = {item.get("label") for item in result}
    if comp_out is not None and set(comp_out) != set(comp_cases):
        comp_out = None

    hover_out = {}
    for frame_id, name in hover_ids.items():
        result = frames[frame_id]
        if result is None:
            hover_out[name] = None
            continue
        if not isinstance(result, dict) or not isinstance(result.get("contents"), dict):
            hover_out = None
            break
        hover_out[name] = hover_code(result)
    if hover_out is not None and set(hover_out) != set(hover_cases):
        hover_out = None
    return comp_out, hover_out


def lsp_results(jar):
    comp_out, _ = lsp_combined_results(jar)
    return comp_out


def lsp_is_complete(results):
    if results is None:
        return False
    labels = results["root"]
    governed = labels & (PUBLIC_NAMES | PRELUDE_ADTS | HIDDEN_TYPES)
    return governed == PUBLIC_NAMES | PRELUDE_ADTS


def lsp_never_is_contextual(results):
    return (
        results is not None
        and "Never" in results["return"]
        and "Never" in results["function_type"]
        and "Never" in results["effect_return"]
        and "Never" not in results["root"]
        and "Never" not in results["parameter"]
        and "Never" not in results["match_arm"]
    )


def lsp_hover_results(jar):
    _, hover_out = lsp_combined_results(jar)
    return hover_out


def lsp_never_hover_is_contextual(results):
    expected = "Never"
    return (
        results is not None
        and results["top"] == expected
        and results["function_type"] == expected
        and results["handler_function_return"] == expected
        and results["storage"] != expected
        and results["handler_storage"] != expected
    )


def doc_results(jar):
    proc = subprocess.run(
        java_command(jar, "doc", "--builtins"),
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=TIMEOUT,
    )
    combined = proc.stdout + proc.stderr
    if proc.returncode != 0:
        if "the builtin reference omits a public function:" in combined:
            return False, None, False
        return False, None, None
    try:
        doc = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return True, None, None
    functions = {
        fn.get("name")
        for group in doc.get("groups", [])
        for fn in group.get("fns", [])
    }
    return True, doc.get("types"), NEWLY_DOCUMENTED_FUNCTIONS <= functions


def main():
    global _NATIVE_MODE
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == "--native":
        _NATIVE_MODE = True
        jar = Path(args[1]).resolve()
    elif len(args) == 1 and args[0] != "--native":
        _NATIVE_MODE = False
        jar = Path(args[0]).resolve()
    else:
        print("usage: probe.py [--native] <compiler>", file=sys.stderr)
        return 2
    jobs = detect_probe_jobs()
    if jobs > 1:
        with ThreadPoolExecutor(max_workers=jobs) as pool:
            f_root = pool.submit(batched_root_checks, jar)
            f_io = pool.submit(io_exit_unit_ok, jar)
            f_lsp = pool.submit(lsp_combined_results, jar)
            f_doc = pool.submit(doc_results, jar)
            checker_complete, never_results = f_root.result()
            io_ok = f_io.result()
            lsp, lsp_hover = f_lsp.result()
            doc_ran, types, functions_complete = f_doc.result()
    else:
        checker_complete, never_results = batched_root_checks(jar)
        io_ok = io_exit_unit_ok(jar)
        lsp, lsp_hover = lsp_combined_results(jar)
        doc_ran, types, functions_complete = doc_results(jar)
    never_results["IO_EXIT_UNIT"] = io_ok

    failed = []
    if not checker_complete:
        failed.append("CHECKER_TYPE_INVENTORY")
    if not lsp_is_complete(lsp):
        failed.append("LSP_TYPE_INVENTORY")
    if not lsp_never_is_contextual(lsp):
        failed.append("LSP_NEVER_RETURN_CONTEXT")
    if not lsp_never_hover_is_contextual(lsp_hover):
        failed.append("LSP_NEVER_RETURN_HOVER")
    for marker, passed in never_results.items():
        if not passed:
            failed.append(marker)
    if doc_ran and types != DOCUMENTED_TYPES:
        failed.append("DOC_TYPE_INVENTORY")
    if functions_complete is False:
        failed.append("DOC_FUNCTION_INVENTORY")
    elif functions_complete is None:
        failed.append("DOC_FUNCTION_INVENTORY")
    for marker in failed:
        print(f"ASSERT: {marker}")
    if failed:
        return 1
    print("builtin-type-contract: OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
