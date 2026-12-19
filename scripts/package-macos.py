#!/usr/bin/env python3
"""Stage and test the unsigned macOS backend archive (internal gate helper).

Usage (from scripts/check-macos.sh only): package-macos.py TRIPLE SCRATCH

Builds cataly-host and local_chat for the native TRIPLE, checks both Mach-O
images, and writes exactly SCRATCH/package/cataly-backend-TRIPLE.tar.gz and
its .sha256 sibling. The archive is then verified against the staged files and
extracted with /usr/bin/tar into the new directory SCRATCH/Install Root 한글/.
"""
from __future__ import annotations

import gzip
import hashlib
import io
import json
import os
import re
import stat
import struct
import subprocess
import sys
import tarfile
import unicodedata
import zlib
from pathlib import Path

# Native triple -> (uname machine, Mach-O CPU type).
TRIPLES = {
    "aarch64-apple-darwin": ("arm64", 0x0100000C),
    "x86_64-apple-darwin": ("x86_64", 0x01000007),
}
FEATURE = "macos-local"
STDLIB_NOTICE = "COPYRIGHT-library.html"
MODES = {
    "BUILD": 0o644,
    STDLIB_NOTICE: 0o644,
    "SHA256SUMS": 0o644,
    "THIRD-PARTY-NOTICES": 0o644,
    "cataly-host": 0o755,
    "local_chat": 0o755,
}
SUMMED = tuple(name for name in sorted(MODES) if name != "SHA256SUMS")
NOTICE_PREFIXES = ("license", "licence", "copying", "copyright", "notice", "unlicense")
INSTALL_ROOT = "Install Root 한글"


class PackageError(Exception):
    pass


def package_root(triple: str) -> str:
    if triple not in TRIPLES:
        raise PackageError(f"unsupported target {triple!r}")
    return f"cataly-backend-{triple}"


def package_members(files: dict) -> dict:
    """Return FILES (the SUMMED payload) plus their SHA256SUMS manifest."""
    if set(files) != set(SUMMED):
        raise PackageError("payload must be exactly " + ", ".join(SUMMED))
    sums = "".join(f"{hashlib.sha256(files[name]).hexdigest()}  {name}\n" for name in SUMMED)
    return dict(files, SHA256SUMS=sums.encode())


class _HashingWriter:
    def __init__(self, raw):
        self.raw, self.hash = raw, hashlib.sha256()

    def write(self, data) -> int:
        self.hash.update(data)
        return self.raw.write(data)

    def flush(self) -> None:
        self.raw.flush()


def _header(name: str, kind: bytes, mode: int, size: int) -> tarfile.TarInfo:
    info = tarfile.TarInfo(name)
    info.type, info.mode, info.size = kind, mode, size
    info.uid = info.gid = info.mtime = 0
    info.uname = info.gname = ""
    return info


def write_package(triple: str, members: dict, directory: Path) -> tuple:
    """Create the new DIRECTORY with only the archive and its .sha256.

    MEMBERS comes from package_members. Returns (archive path, sha256 hex).
    """
    root = package_root(triple)
    directory.mkdir()
    archive = directory / f"{root}.tar.gz"
    with open(archive, "xb") as raw:
        out = _HashingWriter(raw)
        with gzip.GzipFile(filename="", mode="wb", fileobj=out, mtime=0) as gz, \
                tarfile.open(fileobj=gz, mode="w", format=tarfile.USTAR_FORMAT) as tar:
            tar.addfile(_header(root, tarfile.DIRTYPE, 0o755, 0))
            for name in sorted(MODES):
                data = members[name]
                tar.addfile(_header(f"{root}/{name}", tarfile.REGTYPE, MODES[name], len(data)), io.BytesIO(data))
    digest = out.hash.hexdigest()
    with open(f"{archive}.sha256", "x") as sidecar:
        sidecar.write(f"{digest}  {archive.name}\n")
    return archive, digest


def install(archive: Path, digest: str, triple: str, members: dict, root: Path) -> Path:
    """Check ARCHIVE against DIGEST and MEMBERS, extract it into the new ROOT.

    DIGEST and MEMBERS are what write_package was given and returned; nothing
    read back from disk is trusted as the expected value.
    """
    name = package_root(triple)
    data = archive.read_bytes()
    if (hashlib.sha256(data).hexdigest() != digest
            or Path(f"{archive}.sha256").read_text() != f"{digest}  {archive.name}\n"):
        raise PackageError("archive or .sha256 differs from the staged digest")
    expected = [name] + [f"{name}/{leaf}" for leaf in sorted(MODES)]
    seen = []
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r|gz") as tar:
            for member in tar:
                seen.append(member.name)
                if seen != expected[:len(seen)]:
                    raise PackageError(f"unexpected archive member {member.name!r}")
                leaf = member.name[len(name) + 1:]
                if not leaf:
                    valid = member.isdir() and member.mode == 0o755
                else:
                    valid = (member.type == tarfile.REGTYPE and member.mode == MODES[leaf]
                             and tar.extractfile(member).read() == members[leaf])
                if not valid:
                    raise PackageError(f"archive member {member.name!r} has the wrong type, mode or bytes")
    except (OSError, EOFError, tarfile.TarError, zlib.error) as error:
        raise PackageError(f"unreadable archive: {error}") from error
    if seen != expected:
        raise PackageError("archive is missing members")
    root.mkdir()
    run(["/usr/bin/tar", "-x", "-p", "-z", "-f", "-", "-C", str(root)], input=data)
    target = root / name
    if os.listdir(root) != [name]:
        raise PackageError("extraction created unexpected entries")
    _expect(target, stat.S_ISDIR, 0o755)
    if sorted(os.listdir(target)) != sorted(MODES):
        raise PackageError("installed directory has missing or extra entries")
    for leaf, mode in MODES.items():
        _expect(target / leaf, stat.S_ISREG, mode)
        if (target / leaf).read_bytes() != members[leaf]:
            raise PackageError(f"installed {leaf} differs from the staged file")
    return target


def _expect(path: Path, kind, mode: int) -> None:
    status = os.lstat(path)
    if not kind(status.st_mode) or stat.S_IMODE(status.st_mode) != mode:
        raise PackageError(f"{path.name} is not a {oct(mode)} {'directory' if kind is stat.S_ISDIR else 'file'}")


def host_package(metadata: dict) -> dict:
    members = set(metadata["workspace_members"])
    hosts = [p for p in metadata["packages"] if p["name"] == "cataly-host" and p["id"] in members]
    if len(hosts) != 1:
        raise PackageError("cargo metadata has no unique cataly-host member")
    return hosts[0]


def third_party_notices(metadata: dict, built: set, triple: str) -> bytes:
    """Notices for non-workspace crates reachable from cataly-host and built."""
    packages = {p["id"]: p for p in metadata["packages"]}
    nodes = {n["id"]: n for n in metadata["resolve"]["nodes"]}
    host = host_package(metadata)
    if host["id"] not in built:
        raise PackageError("cargo did not report building cataly-host")
    reached, pending = set(), [host["id"]]
    while pending:
        current = pending.pop()
        if current in reached:
            continue
        reached.add(current)
        for dep in nodes[current]["deps"]:
            kinds = {kind["kind"] for kind in dep["dep_kinds"]}
            # The shipped example may also link the host's own dev-dependencies.
            if None in kinds or (current == host["id"] and "dev" in kinds):
                pending.append(dep["pkg"])
    first_party = set(metadata["workspace_members"])
    crates = sorted((packages[i] for i in reached & built if i not in first_party),
                    key=lambda p: (p["name"], p["version"]))
    lines = [f"Third-party notices for cataly-backend {host['version']} ({triple}, feature {FEATURE})",
             "",
             "The programs in this package are built from the locked crates below.",
             "Each crate's license and notice files are reproduced after the list.",
             f"The Rust standard library notice is the separate {STDLIB_NOTICE} file.",
             ""]
    lines += [f"{p['name']} {p['version']}: {p['license'] or 'see files'}" for p in crates]
    for crate in crates:
        lines += ["", "=" * 72, f"{crate['name']} {crate['version']}",
                  f"License: {crate['license'] or 'see files'}",
                  f"Source: {crate['source'] or 'local path'}"]
        for name, text in _license_texts(crate):
            lines += ["", f"--- {name} ---", text.rstrip("\n")]
    return ("\n".join(lines) + "\n").encode()


def _license_texts(crate: dict) -> list:
    label = f"{crate['name']} {crate['version']}"
    root = Path(crate["manifest_path"]).parent.resolve()
    found = {path.name: path for path in root.iterdir() if path.name.lower().startswith(NOTICE_PREFIXES)}
    if crate.get("license_file"):
        path = root / crate["license_file"]
        found[Path(os.path.normpath(crate["license_file"])).as_posix()] = path
    texts = []
    for name in sorted(found):
        path = found[name].resolve()
        if not path.is_file():
            continue
        if root not in path.parents:
            raise PackageError(f"{label}: {name} is outside the crate")
        try:
            texts.append((name, path.read_bytes().decode("utf-8")))
        except UnicodeDecodeError as error:
            raise PackageError(f"{label}: {name} is not UTF-8") from error
    if not texts:
        raise PackageError(f"{label} has no license or notice files")
    return texts


def build_info(triple: str, version: str, signature: str, commit: str | None) -> bytes:
    package_root(triple)
    lines = ["package=cataly-backend", f"version={version}", f"target={triple}",
             f"features={FEATURE}", f"code-signature={signature}", "developer-id=none", "notarized=no"]
    if commit is not None:
        if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", commit):
            raise PackageError("GITHUB_SHA is not a lowercase commit hash")
        lines.append(f"ci-event-sha={commit}")
    return ("\n".join(lines) + "\n").encode()


def path_forms(path: Path) -> set:
    return {unicodedata.normalize(form, text)
            for text in (str(path), str(path.resolve())) for form in ("NFC", "NFD")}


def remap_flags(mapping: dict) -> str:
    """CARGO_ENCODED_RUSTFLAGS; later (longer) prefixes win in rustc."""
    flags = []
    for source in sorted(mapping, key=len):
        flag = f"--remap-path-prefix={source}={mapping[source]}"
        try:
            flag.encode("utf-8")
        except UnicodeEncodeError as error:
            raise PackageError("build paths must be UTF-8") from error
        if "\x1f" in flag or "=" in mapping[source]:
            raise PackageError("build path cannot be encoded for rustc")
        flags.append(flag)
    return "\x1f".join(flags)


def check_macho(data: bytes, triple: str) -> None:
    if len(data) < 16:
        raise PackageError("image is too short for Mach-O")
    magic, cpu, _, filetype = struct.unpack_from("<IIII", data)
    if magic != 0xFEEDFACF or filetype != 2:
        raise PackageError("image is not a thin 64-bit Mach-O executable")
    if cpu != TRIPLES[triple][1]:
        raise PackageError(f"image is not native {TRIPLES[triple][0]}")


def check_dylibs(listing: str) -> None:
    """Validate `otool -L` output (header line, then one library per line)."""
    libraries = [line.split(" (")[0].strip() for line in listing.splitlines()[1:] if line.strip()]
    if not libraries:
        raise PackageError("image has no dynamic libraries listed")
    foreign = [lib for lib in libraries if not lib.startswith(("/usr/lib/", "/System/Library/"))]
    if foreign:
        raise PackageError(f"image links non-system libraries: {', '.join(foreign)}")


def signature_kind(display: str, returncode: int, triple: str) -> str:
    """Classify `codesign -d` stderr: unsigned (x86_64 only) or ad hoc, never an identity."""
    if returncode != 0:
        if triple == "x86_64-apple-darwin" and "code object is not signed at all" in display:
            return "none"
        raise PackageError("codesign could not read a signature from the image")
    lines = display.splitlines()
    if "Signature=adhoc" not in lines or any(line.startswith("Authority=") for line in lines):
        raise PackageError("image carries a signature other than ad hoc")
    return "ad hoc"


def check_paths(data: bytes, prefixes, label: str) -> None:
    for prefix in prefixes:
        if prefix.encode("utf-8") in data:
            raise PackageError(f"{label} embeds a local build path")


def run(argv: list, **options) -> bytes:
    try:
        return subprocess.run(argv, check=True, stdout=subprocess.PIPE, **options).stdout
    except (OSError, subprocess.CalledProcessError) as error:
        raise PackageError(f"{Path(argv[0]).name} failed: {error}") from error


def check_image(path: Path, triple: str, prefixes) -> tuple:
    status = os.lstat(path)
    if not stat.S_ISREG(status.st_mode):
        raise PackageError(f"{path.name} is not a regular file")
    data = path.read_bytes()
    check_macho(data, triple)
    check_dylibs(run(["/usr/bin/otool", "-L", str(path)]).decode())
    shown = subprocess.run(["/usr/bin/codesign", "-d", "--verbose=2", str(path)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
                           env=dict(os.environ, LC_ALL="C"))
    kind = signature_kind(shown.stderr, shown.returncode, triple)
    if kind != "none":
        run(["/usr/bin/codesign", "--verify", "--strict", str(path)])
    check_paths(data, prefixes, path.name)
    return data, kind


def main(argv: list) -> int:
    if len(argv) != 2 or argv[0] not in TRIPLES:
        raise PackageError(f"usage: package-macos.py {{{'|'.join(TRIPLES)}}} /absolute/scratch")
    triple, scratch = argv[0], Path(argv[1])
    if sys.platform != "darwin" or os.uname().machine != TRIPLES[triple][0]:
        raise PackageError(f"{triple} must be packaged natively on macOS")
    status = os.lstat(scratch) if scratch.is_absolute() else None
    if (status is None or not stat.S_ISDIR(status.st_mode) or status.st_uid != os.getuid()
            or status.st_mode & 0o022):
        raise PackageError("scratch must be an absolute private directory owned by this user")
    home = Path(os.environ.get("HOME", ""))
    if not home.is_absolute() or home == Path("/"):
        raise PackageError("HOME must be an absolute path")
    repo = Path(__file__).resolve().parent.parent
    target = scratch / "target"
    sources = [(home, "~"), (scratch, "/scratch"), (target, "/target"), (repo, "/cataly")]
    if os.environ.get("CARGO_HOME"):
        sources.append((repo / os.environ["CARGO_HOME"], "/cargo"))
    mapping = {form: to for path, to in sources for form in path_forms(path)}
    env = dict(os.environ, CARGO_TARGET_DIR=str(target), CARGO_ENCODED_RUSTFLAGS=remap_flags(mapping))

    metadata = json.loads(run(["cargo", "metadata", "--frozen", "--format-version", "1",
                               "--filter-platform", triple, "--features", f"cataly-host/{FEATURE}"],
                              cwd=repo, env=env))
    host = host_package(metadata)
    output = run(["cargo", "build", "--release", "--frozen", "--target", triple, "-p", "cataly-host",
                  "--features", FEATURE, "--bin", "cataly-host", "--example", "local_chat",
                  "--message-format", "json-render-diagnostics"], cwd=repo, env=env)
    artifacts = [json.loads(line) for line in output.splitlines() if line.strip()]
    artifacts = [a for a in artifacts if a.get("reason") == "compiler-artifact"]
    built = {a["package_id"] for a in artifacts}
    release = target / triple / "release"
    wanted = {("cataly-host", "bin"): release / "cataly-host",
              ("local_chat", "example"): release / "examples" / "local_chat"}
    reported = {(a["target"]["name"], kind): a["executable"] for a in artifacts
                if a["package_id"] == host["id"] for kind in a["target"]["kind"]}
    images, kinds = {}, set()
    for key, path in wanted.items():
        if reported.get(key) is None or Path(reported[key]).resolve() != path.resolve():
            raise PackageError(f"cargo did not build {path.name} at the expected path")
        images[key[0]], kind = check_image(path, triple, mapping)
        kinds.add(kind)
    if len(kinds) != 1:
        raise PackageError("the two images have different signature kinds")
    sysroot = run([os.environ.get("RUSTC") or "rustc", "--print", "sysroot"], cwd=repo, env=env)
    stdlib = Path(sysroot.decode().strip()) / "share" / "doc" / "rust" / STDLIB_NOTICE
    if not stdlib.is_file():
        raise PackageError(f"the toolchain lacks share/doc/rust/{STDLIB_NOTICE} (Rust standard library "
                           "notice); package with an installed toolchain that ships it")

    files = dict(images)
    files[STDLIB_NOTICE] = stdlib.read_bytes()
    # Only the CI event's SHA, not a claim about the working tree that was built.
    event = os.environ.get("GITHUB_SHA") if os.environ.get("GITHUB_ACTIONS") == "true" else None
    files["BUILD"] = build_info(triple, host["version"], kinds.pop(), event)
    files["THIRD-PARTY-NOTICES"] = third_party_notices(metadata, built, triple)
    for name in ("BUILD", "THIRD-PARTY-NOTICES"):
        check_paths(files[name], mapping, name)
    members = package_members(files)
    archive, digest = write_package(triple, members, scratch / "package")
    installed = install(archive, digest, triple, members, scratch / INSTALL_ROOT)
    print(f"{digest}  {archive.name}")
    print(f"Installed and verified {installed / 'cataly-host'}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (PackageError, OSError) as error:
        print(f"package-macos: {error}", file=sys.stderr)
        sys.exit(1)
