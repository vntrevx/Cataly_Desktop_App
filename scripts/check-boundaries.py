"""Keep the desktop's only Rust target a private, file-only worker."""
import json
import subprocess
import sys
from pathlib import Path


ALLOWED = {
    None: {"rustix", "serde", "serde_json", "similar", "libc"},
    "dev": {"tempfile"},
}


def violations(metadata):
    packages = metadata["packages"]
    if len(packages) != 1 or packages[0]["name"] != "cataly-tern":
        yield "Unclassified workspace membership; review the dependency policy"
        return
    worker = packages[0]
    if worker["publish"] != []:
        yield "The Cataly file worker must remain private"
    targets = [(t["name"], t["kind"]) for t in worker["targets"] if t["kind"] != ["test"]]
    if targets != [("cataly-tern", ["bin"])]:
        yield f"Unexpected production targets: {targets}"
    for dep in worker["dependencies"]:
        # Metadata names the original crate even for renamed or target-specific deps.
        if dep.get("path") or dep["name"] not in ALLOWED.get(dep["kind"], ()):
            yield f"Unclassified dependency: {dep['name']} ({dep['kind'] or 'normal'}, {dep['target'] or 'all'})"


if __name__ == "__main__":
    data = subprocess.check_output(
        ["cargo", "metadata", "--format-version", "1", "--frozen", "--no-deps"],
        cwd=Path(__file__).resolve().parent.parent,
    )
    failures = list(violations(json.loads(data)))
    if failures:
        sys.exit("\n".join(failures))
    print("Workspace dependency boundaries OK")
