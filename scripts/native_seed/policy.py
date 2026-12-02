"""Share lock tag and temporary-path rules without importing a consumer.

Builders and installers must enforce the same environment boundary. This
module has no acquisition or user interaction and is the only policy input
needed by the builder; transport and installer bytes stay outside its closure.
"""
import os
from pathlib import Path
import re
import tempfile


def require(condition, message):
    if not condition:
        raise ValueError(message)


def release_tag(tag, environment="prod"):
    require(environment in ("prod", "rehearsal"), "unknown release environment")
    pattern = r"v[0-9]+\.[0-9]+\.[0-9]+" if environment == "prod" else r"rehearsal-p3-[0-9]+(?:-[0-9]+)*"
    require(isinstance(tag, str) and re.fullmatch(pattern, tag),
            "expected a release tag for environment " + environment)
    return tag


def rehearsal_destination(path):
    """An explicit temporary destination, outside every source checkout."""
    require(path is not None, "rehearsal requires an explicit temporary destination")
    path = Path(path).absolute()
    resolved = path.resolve()
    require(path == resolved, "rehearsal destination must not traverse symlinks")
    roots = [Path("/tmp"), Path("/var/tmp")]
    configured = Path(tempfile.gettempdir()).resolve()
    if configured not in (Path('/'), Path.home().resolve()):
        roots.append(configured)
    if os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted" and os.environ.get("RUNNER_TEMP"):
        roots.append(Path(os.environ["RUNNER_TEMP"]).resolve())
    require(any(root in resolved.parents for root in roots), "rehearsal destination must be temporary")
    require(not any((parent / ".git").exists() for parent in (resolved, *resolved.parents)),
            "rehearsal cannot write inside a source checkout")
    return path


