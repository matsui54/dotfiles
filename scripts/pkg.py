#!/usr/bin/env python3
"""
Package definitions and custom recipes for user-space package manager.
"""

import io
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from typing import Any, Dict, List, Optional, Sequence
import zipfile

from pkglib import (
    BIN_DIR,
    LOCAL_DIR,
    SRC_DIR,
    ArchiveSpec,
    Custom,
    GitHubRelease,
    GoInstall,
    NpmPackage,
    Pkg,
    UrlArchive,
    UvTool,
    cargo_bin_dir,
    compute_sha256_bytes,
    download_bytes,
    fetch_json,
    http_get,
    link_executable,
    run_cli,
    unlink_bins,
    verify_sha256,
)


# ============================================================================
# Custom Resolvers & Recipes
# ============================================================================


def resolve_zig() -> ArchiveSpec:
    info = fetch_json("https://ziglang.org/download/index.json")
    stable_versions = []
    for key, entry in info.items():
        if key == "master" or not isinstance(entry, dict) or "x86_64-linux" not in entry:
            continue
        parts = key.split(".")
        if all(p.isdigit() for p in parts):
            stable_versions.append((tuple(int(p) for p in parts), key, entry))
    if not stable_versions:
        raise RuntimeError("No stable x86_64-linux Zig release found")
    _, version, release = max(stable_versions, key=lambda item: item[0])
    pack = release["x86_64-linux"]
    return ArchiveSpec(
        version=release.get("version", version),
        url=pack["tarball"],
        size=int(pack.get("size", 0)),
        sha256=pack.get("shasum"),
    )


def resolve_go() -> ArchiveSpec:
    releases = fetch_json("https://go.dev/dl/?mode=json")
    latest = releases[0]
    version = latest["version"]
    for f in latest.get("files", []):
        if f.get("os") == "linux" and f.get("arch") == "amd64" and f.get("kind") == "archive":
            return ArchiveSpec(
                version=version,
                url=f"https://go.dev/dl/{f['filename']}",
                size=int(f.get("size", 0)),
                sha256=f.get("sha256"),
            )
    raise RuntimeError(f"No linux-amd64 archive found in Go release {version}")


def _is_valid_sha256(value: Optional[str]) -> bool:
    return (
        bool(value)
        and len(value) == 64
        and all(c in "0123456789abcdef" for c in value.lower())
    )


def resolve_node() -> ArchiveSpec:
    releases = fetch_json("https://nodejs.org/dist/index.json")
    latest_lts = next(
        (r for r in releases if r.get("lts") and "linux-x64" in r.get("files", [])),
        None,
    )
    if latest_lts is None:
        latest_lts = next(
            (r for r in releases if "linux-x64" in r.get("files", [])),
            None,
        )
    if latest_lts is None:
        raise RuntimeError("No linux-x64 Node.js release found")
    version = latest_lts["version"]
    filename = f"node-{version}-linux-x64.tar.xz"
    url = f"https://nodejs.org/dist/{version}/{filename}"
    sha256 = None
    with http_get(f"https://nodejs.org/dist/{version}/SHASUMS256.txt") as resp:
        for line in resp.read().decode("utf-8").splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[1] == filename:
                sha256 = parts[0].lower()
                break
    if not _is_valid_sha256(sha256):
        raise RuntimeError(
            f"Failed to find valid SHA256 for {filename} in Node.js {version} SHASUMS256.txt"
        )
    return ArchiveSpec(version=version, url=url, size=0, sha256=sha256)


def resolve_konata() -> ArchiveSpec:
    url = "https://shioyadan.github.io/Konata/konata-latest.zip"
    data = download_bytes(url)
    sha256 = compute_sha256_bytes(data)
    version = f"master-{sha256[:7]}"
    with zipfile.ZipFile(io.BytesIO(data)) as zf:
        for name in zf.namelist():
            if name.endswith("/konata.sh") or name == "konata.sh":
                text = zf.read(name).decode("utf-8", errors="replace")
                for line in text.splitlines():
                    if line.startswith("build="):
                        raw_build = line.split("=", 1)[1].strip()
                        parts = raw_build.split("-", 2)
                        if len(parts) == 3:
                            _, commit_hash, build_date = parts
                            version = f"{build_date}-{commit_hash}"
                        else:
                            version = raw_build
                        break
                break
    return ArchiveSpec(version=version, url=url, size=len(data), sha256=sha256, data=data)


NEOVIM_REPO_URL = "https://github.com/neovim/neovim.git"
NEOVIM_PKGS = ("nvim", "nvim-nightly", "nvim-bin", "nvim-nightly-bin")


def _neovim_conflicts(name: str) -> List[str]:
    return [pkg_name for pkg_name in NEOVIM_PKGS if pkg_name != name]


def _neovim_prefix(pkg: Pkg) -> Path:
    return LOCAL_DIR / pkg.name


def _neovim_src_dir(pkg: Pkg) -> Path:
    return SRC_DIR / ("neovim" if pkg.name == "nvim" else "neovim-nightly")


def _git_ls_remote_refs(repo_url: str, refs: Sequence[str]) -> Dict[str, str]:
    out = subprocess.check_output(
        ["git", "ls-remote", repo_url, *refs],
        text=True,
    )
    ref_map: Dict[str, str] = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2:
            ref_map[parts[1]] = parts[0]
    return ref_map


def lock_neovim_source(_pkg: Pkg) -> Dict[str, Any]:
    """Resolve Neovim 'stable' release version and exact commit SHA."""
    rel = fetch_json("https://api.github.com/repos/neovim/neovim/releases/latest", is_api=True)
    tag_name = rel["tag_name"]
    ref_map = _git_ls_remote_refs(
        NEOVIM_REPO_URL,
        [
            f"refs/tags/{tag_name}",
            f"refs/tags/{tag_name}^{{}}",
            "refs/tags/stable",
            "refs/tags/stable^{}",
        ],
    )

    commit = (
        ref_map.get(f"refs/tags/{tag_name}^{{}}")
        or ref_map.get(f"refs/tags/{tag_name}")
        or ref_map.get("refs/tags/stable^{}")
        or ref_map.get("refs/tags/stable")
    )
    if not commit:
        raise RuntimeError("Failed to resolve commit SHA for Neovim stable release")
    return {"version": tag_name, "commit": commit}


def lock_neovim_nightly(_pkg: Pkg) -> Dict[str, Any]:
    """Resolve Neovim HEAD commit SHA."""
    ref_map = _git_ls_remote_refs(NEOVIM_REPO_URL, ["HEAD"])
    commit = ref_map.get("HEAD")
    if not commit:
        raise RuntimeError("Failed to resolve commit SHA for Neovim HEAD")
    return {"version": f"nightly-{commit[:7]}", "commit": commit}


def install_neovim_source(
    pkg: Pkg,
    force: bool,
    state: Dict[str, str],
    lock_entry: Optional[Dict[str, Any]] = None,
) -> Optional[str]:
    src_dir = _neovim_src_dir(pkg)
    dest_prefix = _neovim_prefix(pkg)
    nvim_bin = dest_prefix / "bin" / "nvim"

    missing = [
        t
        for t in ["git", "make", "gcc", "g++", "cmake", "gettext", "curl"]
        if not shutil.which(t) and not (BIN_DIR / t).exists()
    ]
    if missing:
        if shutil.which("dnf"):
            hint = "sudo dnf install -y git gcc gcc-c++ make cmake gettext ninja-build curl glibc-gconv-extra"
        else:
            hint = "sudo apt install -y git build-essential cmake gettext ninja-build curl"
        raise RuntimeError(
            f"Missing required build tools for Neovim: {', '.join(missing)}.\n"
            f"Please install them via system package manager (e.g. {hint})"
        )

    if lock_entry is None:
        lock_entry = pkg.source.lock(pkg)
    target_version = lock_entry["version"]
    target_commit = lock_entry["commit"]

    if not force and state.get(pkg.name) == target_version and is_neovim_installed(pkg):
        if src_dir.exists():
            try:
                cur_head = subprocess.check_output(
                    ["git", "rev-parse", "HEAD"], cwd=src_dir, text=True
                ).strip()
                if cur_head.lower() == target_commit.lower():
                    print(f"[{pkg.name}] Already up to date ({target_version})")
                    return None
            except Exception:
                pass
        else:
            print(f"[{pkg.name}] Already up to date ({target_version})")
            return None

    if not src_dir.exists():
        print(f"[{pkg.name}] Cloning neovim/neovim to {src_dir}...")
        src_dir.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [
                "git",
                "clone",
                "--filter=blob:none",
                "--no-checkout",
                NEOVIM_REPO_URL,
                str(src_dir),
            ],
            check=True,
        )
    else:
        print(f"[{pkg.name}] Fetching latest commits/tags in {src_dir}...")
        subprocess.run(
            ["git", "fetch", "--tags", "--force", "origin"], cwd=src_dir, check=True
        )

    has_commit = (
        subprocess.run(
            ["git", "cat-file", "-e", f"{target_commit}^{{commit}}"],
            cwd=src_dir,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        ).returncode
        == 0
    )
    if not has_commit:
        subprocess.run(
            ["git", "fetch", "--force", "origin", target_commit],
            cwd=src_dir,
            check=True,
        )

    print(f"[{pkg.name}] Checking out locked commit {target_commit[:12]} ({target_version})...")
    subprocess.run(["git", "checkout", "--detach", "--force", target_commit], cwd=src_dir, check=True)
    actual_head = subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=src_dir, text=True
    ).strip()
    if actual_head.lower() != target_commit.lower():
        raise RuntimeError(
            f"[{pkg.name}] Commit verification failed! Expected {target_commit}, got {actual_head}"
        )

    env = os.environ.copy()
    env["PATH"] = f"{BIN_DIR}:{env.get('PATH', '')}"
    if (src_dir / "build").exists() or (src_dir / ".deps").exists():
        print(f"[{pkg.name}] Cleaning previous Neovim build artifacts (make distclean)...")
        subprocess.run(["make", "distclean"], cwd=src_dir, env=env, check=True)

    print(
        f"[{pkg.name}] Building Neovim ({target_version}) with "
        f"'make CMAKE_BUILD_TYPE=Release CMAKE_INSTALL_PREFIX={dest_prefix}'..."
    )
    subprocess.run(
        ["make", "CMAKE_BUILD_TYPE=Release", f"CMAKE_INSTALL_PREFIX={dest_prefix}"],
        cwd=src_dir,
        env=env,
        check=True,
    )

    LOCAL_DIR.mkdir(parents=True, exist_ok=True)
    staging_root = LOCAL_DIR / f".tmp_{pkg.name}_{os.getpid()}"
    staged_prefix = staging_root / dest_prefix.relative_to(dest_prefix.anchor)
    try:
        if staging_root.exists():
            shutil.rmtree(staging_root)
        install_env = env.copy()
        install_env["DESTDIR"] = str(staging_root)
        print(f"[{pkg.name}] Installing Neovim cleanly into {dest_prefix}...")
        subprocess.run(
            ["make", "CMAKE_BUILD_TYPE=Release", f"CMAKE_INSTALL_PREFIX={dest_prefix}", "install"],
            cwd=src_dir,
            env=install_env,
            check=True,
        )
        staged_bin = staged_prefix / "bin" / "nvim"
        if not staged_bin.exists():
            raise RuntimeError(f"[{pkg.name}] Staged binary not found at {staged_bin}")

        backup_prefix = LOCAL_DIR / f".bak_{pkg.name}_{os.getpid()}"
        if backup_prefix.exists():
            shutil.rmtree(backup_prefix)
        moved_old = False
        try:
            if dest_prefix.exists():
                dest_prefix.rename(backup_prefix)
                moved_old = True
            staged_prefix.rename(dest_prefix)
        except Exception:
            if moved_old and backup_prefix.exists() and not dest_prefix.exists():
                backup_prefix.rename(dest_prefix)
            raise
        else:
            if moved_old and backup_prefix.exists():
                shutil.rmtree(backup_prefix, ignore_errors=True)
    finally:
        if staging_root.exists():
            shutil.rmtree(staging_root, ignore_errors=True)

    link_executable(nvim_bin, "nvim")
    return target_version


def remove_neovim_source(pkg: Pkg) -> None:
    dest_prefix = _neovim_prefix(pkg)
    dest_bin = dest_prefix / "bin" / "nvim"
    bin_link = BIN_DIR / "nvim"
    if bin_link.is_symlink() and bin_link.resolve(strict=False) == dest_bin.resolve(strict=False):
        unlink_bins(pkg.name, ["nvim"])
    if dest_prefix.exists():
        shutil.rmtree(dest_prefix)
        print(f"[{pkg.name}] Removed directory {dest_prefix}")


def is_neovim_installed(pkg: Pkg) -> bool:
    dest_bin = _neovim_prefix(pkg) / "bin" / "nvim"
    bin_link = BIN_DIR / "nvim"
    try:
        return (
            dest_bin.exists()
            and bin_link.exists()
            and bin_link.resolve() == dest_bin.resolve()
        )
    except OSError:
        return False


RUSTUP_RELEASE_URL = "https://static.rust-lang.org/rustup/release-stable.toml"
RUSTUP_ARCHIVE_BASE_URL = "https://static.rust-lang.org/rustup/archive"
RUSTUP_TARGET = "x86_64-unknown-linux-gnu"


def _resolve_rustup_version() -> str:
    with http_get(RUSTUP_RELEASE_URL) as resp:
        text = resp.read().decode("utf-8")
    m = re.search(r"""^\s*version\s*=\s*['"]([^'"]+)['"]""", text, re.MULTILINE)
    if not m:
        raise RuntimeError(f"Failed to parse rustup version from {RUSTUP_RELEASE_URL}")
    return m.group(1).strip()


def lock_rustup(_pkg: Pkg) -> Dict[str, Any]:
    rel = fetch_json("https://api.github.com/repos/rust-lang/rust/releases/latest", is_api=True)
    version = rel["tag_name"]
    rustup_version = _resolve_rustup_version()
    url = f"{RUSTUP_ARCHIVE_BASE_URL}/{rustup_version}/{RUSTUP_TARGET}/rustup-init"
    sha256_url = f"{url}.sha256"
    with http_get(sha256_url) as resp:
        sha256_text = resp.read().decode("utf-8").strip()
    sha256 = sha256_text.split()[0].lower() if sha256_text else ""
    if not _is_valid_sha256(sha256):
        raise RuntimeError(f"Invalid SHA256 from {sha256_url}: {sha256_text}")
    return {
        "version": version,
        "rustup_version": rustup_version,
        "url": url,
        "sha256": sha256,
    }


def install_rustup(
    pkg: Pkg,
    force: bool,
    state: Dict[str, str],
    lock_entry: Optional[Dict[str, Any]] = None,
) -> Optional[str]:
    cargo_dir = cargo_bin_dir()
    rustup_bin = cargo_dir / "rustup"

    if lock_entry is None:
        lock_entry = lock_rustup(pkg)
    target_version = lock_entry["version"]
    url = lock_entry["url"]
    expected_sha256 = lock_entry["sha256"]

    installed_ver = state.get(pkg.name)
    if not force and installed_ver == target_version and is_rust_installed(pkg):
        print(f"[{pkg.name}] Already up to date ({target_version})")
        return None

    if is_rust_installed(pkg):
        print(f"[{pkg.name}] Installing/setting Rust toolchain {target_version} via rustup...")
        install_cmd = [str(rustup_bin), "toolchain", "install"]
        if force:
            install_cmd.append("--force")
        install_cmd.append(target_version)
        subprocess.run(install_cmd, check=True)
        subprocess.run([str(rustup_bin), "default", target_version], check=True)
        if installed_ver and installed_ver != target_version:
            print(
                f"[{pkg.name}] Note: previous toolchain {installed_ver} is still kept; "
                f"remove it with 'rustup toolchain uninstall {installed_ver}' if unused."
            )
    else:
        print(f"[{pkg.name}] Downloading rustup-init from {url}...")
        data = download_bytes(url)
        verify_sha256(data, expected_sha256, pkg.name)
        print(f"  Verified SHA256: {expected_sha256[:16]}...")

        with tempfile.TemporaryDirectory(prefix="rustup_init_") as tmpdir:
            init_bin = Path(tmpdir) / "rustup-init"
            init_bin.write_bytes(data)
            init_bin.chmod(0o755)
            subprocess.run(
                [
                    str(init_bin),
                    "-y",
                    "--no-modify-path",
                    "--default-toolchain",
                    target_version,
                ],
                check=True,
            )

    return target_version


def remove_rustup(pkg: Pkg) -> None:
    rustup_bin = cargo_bin_dir() / "rustup"
    if rustup_bin.exists():
        subprocess.run([str(rustup_bin), "self", "uninstall", "-y"], check=True)
        print(f"[{pkg.name}] Uninstalled rustup")


def is_rust_installed(_pkg: Pkg) -> bool:
    cargo_dir = cargo_bin_dir()
    return (cargo_dir / "cargo").exists() and (cargo_dir / "rustup").exists()


# ============================================================================
# Package Catalog
# ============================================================================

PACKAGES = [
    # --- Default Core Packages ---
    Pkg(
        "nvim",
        default=True,
        desc="Neovim editor (built from locked stable release commit into ~/.local/nvim)",
        conflicts=_neovim_conflicts("nvim"),
        source=Custom(
            install=install_neovim_source,
            remove=remove_neovim_source,
            is_installed=is_neovim_installed,
            lock=lock_neovim_source,
        ),
    ),
    Pkg(
        "nvim-nightly",
        default=False,
        desc="Neovim editor (built from locked HEAD commit into ~/.local/nvim-nightly)",
        depends=["zig"],
        conflicts=_neovim_conflicts("nvim-nightly"),
        source=Custom(
            install=install_neovim_source,
            remove=remove_neovim_source,
            is_installed=is_neovim_installed,
            lock=lock_neovim_nightly,
        ),
    ),
    Pkg(
        "nvim-bin",
        desc="Neovim editor (prebuilt stable release binary)",
        conflicts=_neovim_conflicts("nvim-bin"),
        source=GitHubRelease(
            repo="neovim/neovim",
            asset="nvim-linux-x86_64.tar.gz",
            old_glibc_repo="neovim/neovim-releases",
            bins=["bin/nvim"],
        ),
    ),
    Pkg(
        "nvim-nightly-bin",
        default=False,
        desc="Neovim editor (prebuilt nightly binary)",
        conflicts=_neovim_conflicts("nvim-nightly-bin"),
        source=GitHubRelease(
            repo="neovim/neovim",
            asset="nvim-linux-x86_64.tar.gz",
            old_glibc_repo="neovim/neovim-releases",
            bins=["bin/nvim"],
            tag="nightly",
        ),
    ),
    Pkg(
        "rg",
        default=True,
        desc="ripgrep fast search tool (static musl)",
        source=GitHubRelease(
            repo="BurntSushi/ripgrep",
            asset="ripgrep-*-x86_64-unknown-linux-musl.tar.gz",
            bins=["rg"],
        ),
    ),
    Pkg(
        "fd",
        default=True,
        desc="fd fast file finder (static musl)",
        source=GitHubRelease(
            repo="sharkdp/fd",
            asset="fd-*-x86_64-unknown-linux-musl.tar.gz",
            bins=["fd"],
        ),
    ),
    Pkg(
        "bat",
        default=True,
        desc="bat cat clone with syntax highlighting (static musl)",
        source=GitHubRelease(
            repo="sharkdp/bat",
            asset="bat-*-x86_64-unknown-linux-musl.tar.gz",
            bins=["bat"],
        ),
    ),
    Pkg(
        "fzf",
        default=True,
        desc="fzf command-line fuzzy finder",
        source=GitHubRelease(
            repo="junegunn/fzf",
            asset="fzf-*-linux_amd64.tar.gz",
            bins=["fzf"],
            strip=False,
        ),
    ),
    Pkg(
        "rust",
        default=True,
        desc="Rust toolchain & cargo via rustup (~/.cargo)",
        source=Custom(
            install=install_rustup,
            remove=remove_rustup,
            is_installed=is_rust_installed,
            lock=lock_rustup,
        ),
    ),
    # --- Optional Packages (LSPs, Runtimes, Tools) ---
    Pkg(
        "tree-sitter",
        desc="tree-sitter CLI (prebuilt binary)",
        source=GitHubRelease(
            repo="tree-sitter/tree-sitter",
            asset="tree-sitter-linux-x64.gz",
            bins=["tree-sitter"],
        ),
    ),
    Pkg(
        "zoxide",
        desc="zoxide smarter cd command (static musl)",
        source=GitHubRelease(
            repo="ajeetdsouza/zoxide",
            asset="zoxide-*-x86_64-unknown-linux-musl.tar.gz",
            bins=["zoxide"],
            strip=False,
        ),
    ),
    Pkg(
        "lua-language-server",
        desc="Lua Language Server",
        source=GitHubRelease(
            repo="LuaLS/lua-language-server",
            asset="lua-language-server-*-linux-x64.tar.gz",
            bins=["bin/lua-language-server"],
            strip=False,
        ),
    ),
    Pkg(
        "clangd",
        desc="clangd C/C++ LSP server",
        source=GitHubRelease(
            repo="clangd/clangd",
            asset="clangd-linux-*.zip",
            bins=["bin/clangd"],
        ),
    ),
    Pkg(
        "slang-server",
        desc="SystemVerilog LSP server",
        source=GitHubRelease(
            repo="hudson-trading/slang-server",
            asset="slang-server-linux-x64.tar.gz",
            old_glibc_asset="slang-server-old-linux-x64-gcc.tar.gz",
            bins=["slang-server"],
            strip=False,
        ),
    ),
    Pkg(
        "pyright",
        desc="pyright Python static type checker and LSP server",
        source=NpmPackage(
            package="pyright",
            bins=["pyright:index.js", "pyright-langserver:langserver.index.js"],
        ),
    ),
    Pkg(
        "node",
        desc="Node.js LTS runtime (also used by copilot.vim & pyright)",
        source=UrlArchive(resolver=resolve_node, bins=["bin/node", "bin/npm", "bin/npx"]),
    ),
    Pkg(
        "uv",
        desc="uv Python package and runtime manager (static musl)",
        source=GitHubRelease(
            repo="astral-sh/uv",
            asset="uv-x86_64-unknown-linux-musl.tar.gz",
            bins=["uv", "uvx"],
        ),
    ),
    Pkg(
        "zig",
        desc="Zig compiler (latest stable release)",
        source=UrlArchive(resolver=resolve_zig, bins=["zig"]),
    ),
    Pkg(
        "go",
        desc="Go programming language toolchain",
        source=UrlArchive(resolver=resolve_go, bins=["bin/go", "bin/gofmt"]),
    ),
    Pkg(
        "mcp-language-server",
        desc="Language server for Model Context Protocol (MCP)",
        source=GoInstall(
            package="github.com/isaacphi/mcp-language-server",
            bins=["mcp-language-server"],
        ),
    ),
    Pkg(
        "serena",
        desc="Serena coding agent toolkit (via uv tool)",
        source=UvTool(
            package="serena-agent",
            bins=["serena"],
            python="3.13",
        ),
    ),
    Pkg(
        "verible",
        default=False,
        desc="verible language server",
        source=GitHubRelease(
            repo="chipsalliance/verible",
            asset="verible-*-linux-static-x86_64.tar.gz",
            bins=["verible-verilog-ls"],
        ),
    ),
    Pkg(
        "konata",
        default=False,
        desc="Pipeline visualizer (master development build)",
        source=UrlArchive(
            resolver=resolve_konata,
            bins=["konata.sh"],
        ),
    ),
]


if __name__ == "__main__":
    run_cli(PACKAGES)
