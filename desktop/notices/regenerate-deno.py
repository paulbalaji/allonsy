#!/usr/bin/env python3
"""Regenerate deno-2.8.3.txt with python3 desktop/notices/regenerate-deno.py."""

import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
from pathlib import Path, PurePosixPath
import re
from subprocess import check_output
import tarfile


DENO = "2.8.3"
DENO_SOURCE_SHA256 = "f5aad48de4230de51a3c4125e325c798d49bc1543a7cd1ad9662eff39dc510e5"
LOCK_SHA256 = "0a0846847e1e7529e06aa377ec243f546df2c4385bcf30aa3521715797b1dcae"
V8 = "73d19698991616a34a00ca691a6e697dbb69e2ef"
RUST = "1.95.0"
RUSTC_ARCHIVE_SHA256 = "149e85a285b6eba58eb6c8bdf7deb1b93763890598e62cb635a712e3a8454f04"
SPDX = "v3.27.0"
GITHUB = "https://raw.githubusercontent.com"
LICENSE_NAME = re.compile(r"^(LICEN[SC]ES?|UNLICENSE|COPYING|COPYRIGHT|NOTICES?)([.\-_ ].*)?$", re.I)

V8_LICENSES = (
    "LICENSE.fdlibm", "LICENSE.strongtalk", "LICENSE.v8",
    *(f"third_party/{name}/LICENSE" for name in (
        "colorama", "fp16", "glibc", "highway", "inspector_protocol", "jsoncpp",
        "rapidhash-v8", "re2", "siphash", "utf8-decoder", "v8/builtins",
        "v8/codegen", "valgrind", "vtune", "wasm-api",
    )),
)

# The V8 dependency commits below come from the DEPS file at V8 above.
CHROMIUM_LICENSES = (
    ("Abseil", "src/third_party/abseil-cpp.git", "5e42a36a85a252d8cdee6c39661d2bfd9883fd5c"),
    ("ICU", "deps/icu.git", "ee5f27adc28bd3f15b2c293f726d14d2e336cbd5"),
    ("simdutf", "src/third_party/simdutf", "f7356eed293f8208c40b3c1b344a50bd70971983"),
    ("zlib", "src/third_party/zlib.git", "89921383f1f51331f48a2dc843403779770ea3a9"),
)

EXTRA_LICENSES = (
    *((f"V8-{path.replace('/', '-')}", f"{GITHUB}/denoland/v8/{V8}/{path}") for path in V8_LICENSES),
    *((f"{name}-LICENSE", f"https://chromium.googlesource.com/chromium/{repository}/+/{revision}/LICENSE?format=TEXT")
      for name, repository, revision in CHROMIUM_LICENSES),
    *((f"Rust-{name}", f"{GITHUB}/rust-lang/rust/{RUST}/{name}")
      for name in ("COPYRIGHT", "LICENSE-APACHE", "LICENSE-MIT")),
    *((f"Dragonbox-{name}", f"{GITHUB}/jk-jeon/dragonbox/beeeef91cf6fef89a4d4ba5e95d47ca64ccb3a44/{name}")
      for name in ("LICENSE-Apache2-LLVM", "LICENSE-Boost")),
    *((f"FastFloat-{name}", f"{GITHUB}/fastfloat/fast_float/05087a303dad9c98768b33c829d398223a649bc6/{name}")
      for name in ("LICENSE-APACHE", "LICENSE-BOOST", "LICENSE-MIT")),
    *((f"SPDX-{name}.txt", f"{GITHUB}/spdx/license-list-data/{SPDX}/text/{name}.txt")
      for name in ("Apache-2.0", "BSD-2-Clause", "BSD-3-Clause", "BSL-1.0", "CC0-1.0",
                   "LGPL-2.1-or-later", "LLVM-exception", "MIT", "Zlib")),
)


def fetch(url, expected=None):
    data = check_output([
        "curl", "-qfsSL", "--retry", "2", "--connect-timeout", "15",
        "--proto", "=https", "--proto-redir", "=https", url,
    ])
    if expected is not None and hashlib.sha256(data).hexdigest() != expected:
        raise ValueError(f"Unexpected source checksum: {url}")
    return data


def text(data):
    try:
        decoded = data.decode("utf-8-sig")
    except UnicodeDecodeError:
        decoded = data.decode("latin-1")
    return "\n".join(line.rstrip() for line in decoded.splitlines()).strip()


def value(manifest, key):
    match = re.search(rf'^{re.escape(key)}\s*=\s*"([^"]+)"', manifest, re.M)
    return match[1] if match else ""


def crate_notice(package):
    name, version, digest = package
    archive_name = f"{name}-{version}"
    url = f"https://static.crates.io/crates/{name}/{archive_name}.crate"
    with tarfile.open(fileobj=io.BytesIO(fetch(url, digest)), mode="r:gz") as source:
        manifest = text(source.extractfile(f"{archive_name}/Cargo.toml").read())
        license_path = f"{archive_name}/{value(manifest, 'license-file')}"
        members = [entry for entry in source.getmembers() if entry.isfile()]
        notices = {
            entry.name.removeprefix(f"{archive_name}/"): text(source.extractfile(entry).read())
            for entry in members
            if LICENSE_NAME.fullmatch(PurePosixPath(entry.name).name) or entry.name == license_path
        }
        declared_license = value(manifest, "license") or value(manifest, "license-file")
        index = [f"{name} {version}", f"Source: {url}", f"SHA-256: {digest}"]
        if declared_license:
            index.append(f"Cargo license: {declared_license}")
        if not notices:
            # Some archives declare the license only in Cargo metadata.
            # Keep their source-header notices and published attribution.
            repository = value(manifest, "repository")
            if repository:
                index.append(f"Repository: {repository}")
            authors = re.search(r"^authors\s*=\s*\[([^\]]*)\]", manifest, re.M)
            if authors:
                index.append("Authors: " + " ".join(authors[1].split()))
            copyrights = set()
            for entry in members:
                if PurePosixPath(entry.name).suffix in {".rs", ".c", ".h", ".md", ".txt"}:
                    lines = text(source.extractfile(entry).read(2048)).splitlines()[:18]
                    copyrights.update(line.strip() for line in lines
                                      if re.search(r"Copyright (\(c\)|©|\d{4})", line, re.I))
            index.extend(sorted(copyrights))
        return index, sorted(notices.items())


def extra_notice(entry):
    name, url = entry
    payload = fetch(url)
    if url.endswith("?format=TEXT"):
        payload = base64.b64decode(payload)
    return name, url, text(payload)


def main():
    lock_url = f"{GITHUB}/denoland/deno/v{DENO}/Cargo.lock"
    lock = text(fetch(lock_url, LOCK_SHA256))
    packages = sorted(
        tuple(value(package, field) for field in ("name", "version", "checksum"))
        for package in lock.split("[[package]]")
        if value(package, "source") == "registry+https://github.com/rust-lang/crates.io-index"
    )
    with ThreadPoolExecutor(max_workers=16) as pool:
        crate_notices = list(pool.map(crate_notice, packages))
        extra_notices = list(pool.map(extra_notice, sorted(EXTRA_LICENSES)))

    rustc = f"rustc-{RUST}-aarch64-apple-darwin"
    rustc_url = f"https://static.rust-lang.org/dist/{rustc}.tar.xz"
    rustc_archive = fetch(rustc_url, RUSTC_ARCHIVE_SHA256)
    with tarfile.open(fileobj=io.BytesIO(rustc_archive), mode="r|xz") as archive:
        notice_path = f"{rustc}/rustc/share/doc/rust/COPYRIGHT-library.html"
        member = next(entry for entry in archive if entry.name == notice_path)
        rust_notices = text(archive.extractfile(member).read())
    Path(__file__).with_name(f"rust-{RUST}-standard-library.html").write_bytes((rust_notices + "\n").encode())

    output = Path(__file__).with_name(f"deno-{DENO}.txt")
    with output.open("w", encoding="utf-8", newline="\n") as out:
        print(f"""DEPENDENCY LICENSES AND NOTICES FOR DENO {DENO}

This inventory covers all {len(packages):,} registry packages in the Deno {DENO} Cargo
lockfile, including packages used only on other platforms or during builds and
tests. It is a conservative source inventory. Inclusion alone does not establish
that a component is linked into a particular Deno executable.

Deno source archive:
https://github.com/denoland/deno/releases/download/v{DENO}/deno_src.tar.gz
SHA-256: {DENO_SOURCE_SHA256}

Deno Cargo.lock:
https://github.com/denoland/deno/blob/v{DENO}/Cargo.lock
SHA-256: {LOCK_SHA256}

The registry archives below were checked against that lockfile. License and
notice files from the archives are reproduced below. Texts differing only in
whitespace are listed once. For archives without a separate notice file, the
declared license and any available authorship and source-header notices are
listed, with standard license texts included below.

Rust and V8 source provenance:
https://github.com/rust-lang/rust/tree/{RUST}
https://github.com/denoland/rusty_v8/tree/v149.3.0
https://github.com/denoland/v8/tree/{V8}
https://github.com/denoland/v8/blob/{V8}/DEPS
https://github.com/spdx/license-list-data/tree/{SPDX}/text

The upstream Rust standard library notices are in the accompanying
rust-{RUST}-standard-library.html, extracted from:
{rustc_url}
SHA-256: {RUSTC_ARCHIVE_SHA256}

RUST PACKAGE INVENTORY""", file=out)

        contents = {}
        for index, notices in crate_notices:
            print("\n" + "\n".join(index), file=out)
            for name, notice in notices:
                normalized = re.sub(r"\s+", " ", notice)
                digest = hashlib.sha256(normalized.encode()).hexdigest()
                contents.setdefault(digest, notice)
                print(f"{name}: Notice {digest}", file=out)

        print("\nADDITIONAL V8, RUST AND STANDARD LICENSE TEXTS", file=out)
        for name, url, notice in extra_notices:
            print(f"\n{'=' * 76}\n{name}\nSource: {url}\n\n{notice}", file=out)
        print("\nRUST PACKAGE NOTICE TEXTS", file=out)
        for digest, notice in sorted(contents.items()):
            print(f"\n{'=' * 76}\nNotice {digest}\n\n{notice}", file=out)


if __name__ == "__main__":
    main()
