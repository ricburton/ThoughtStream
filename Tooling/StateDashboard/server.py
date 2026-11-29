#!/usr/bin/env python3
"""Local web dashboard server visualizing ThoughtStream live, built, and git state."""

from __future__ import annotations

import argparse
from collections import defaultdict
import datetime
import hashlib
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import threading
import time
from typing import Any
from urllib.parse import parse_qs, urlparse

TOOL_DIR = Path(__file__).resolve().parent
STATIC_DIR = TOOL_DIR / "static"
DEFAULT_REPO_ROOT = TOOL_DIR.parent.parent

# Cache expensive per-binary calculations (sha256 + codesign) keyed by (path, mtime_ns, size)
_BINARY_META_LOCK = threading.Lock()
_BINARY_META_CACHE: dict[tuple[str, int, int], dict[str, Any]] = {}

SOURCE_SCAN_ROOTS = ("Sources", "Tests", "Scripts", "Resources", "Info.plist", "Package.swift", "README.md")
IGNORED_DIR_NAMES = {".git", ".build", ".swiftpm", "node_modules", "__pycache__", ".DS_Store"}


def _now_ts() -> float:
    return time.time()


def _iso(ts: float | None) -> str | None:
    if ts is None:
        return None
    return datetime.datetime.fromtimestamp(ts).astimezone().isoformat(timespec="seconds")


def _run_cmd(
    args: list[str],
    cwd: Path | None = None,
    timeout: float = 10.0,
) -> tuple[int, str, str]:
    try:
        proc = subprocess.run(
            args,
            cwd=str(cwd) if cwd else None,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except (OSError, subprocess.TimeoutExpired) as exc:
        return -1, "", str(exc)


def _git(repo_root: Path, *args: str, timeout: float = 10.0) -> tuple[int, str, str]:
    return _run_cmd(["git", "--no-pager", *args], cwd=repo_root, timeout=timeout)


def _binary_metadata(binary_path: Path, app_path: Path, *, deep: bool = True) -> dict[str, Any]:
    try:
        st = binary_path.stat()
    except OSError:
        return {"exists": False}

    if not deep:
        return {
            "exists": True,
            "mtime": st.st_mtime,
            "mtime_iso": _iso(st.st_mtime),
            "size_bytes": st.st_size,
            "sha256": None,
            "sha256_short": None,
            "signed_status": "unchecked",
            "signing_authority": None,
            "team_id": None,
        }

    key = (str(binary_path), st.st_mtime_ns, st.st_size)
    with _BINARY_META_LOCK:
        cached = _BINARY_META_CACHE.get(key)
        if cached is not None:
            return dict(cached)

    sha256 = None
    try:
        h = hashlib.sha256()
        with binary_path.open("rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                h.update(chunk)
        sha256 = h.hexdigest()
    except OSError:
        sha256 = None

    authority = None
    team_id = None
    signed_status = "unknown"
    rc, _, err = _run_cmd(["/usr/bin/codesign", "-d", "--verbose=4", str(app_path)], timeout=5.0)
    if rc == 0:
        signed_status = "signed"
        for line in err.splitlines():
            if line.startswith("Authority=") and authority is None:
                authority = line.removeprefix("Authority=").strip()
            elif line.startswith("TeamIdentifier="):
                val = line.removeprefix("TeamIdentifier=").strip()
                if val and val != "not set":
                    team_id = val
            elif line.startswith("Signature=adhoc"):
                signed_status = "adhoc"
                authority = authority or "ad-hoc"
    elif "code object is not signed" in err:
        signed_status = "unsigned"

    meta = {
        "exists": True,
        "mtime": st.st_mtime,
        "mtime_iso": _iso(st.st_mtime),
        "size_bytes": st.st_size,
        "sha256": sha256,
        "sha256_short": sha256[:12] if sha256 else None,
        "signed_status": signed_status,
        "signing_authority": authority,
        "team_id": team_id,
    }
    with _BINARY_META_LOCK:
        _BINARY_META_CACHE[key] = meta
    return dict(meta)


def inspect_app_bundle(
    app_path: Path,
    *,
    source_kind: str,
    symlink_from: Path | None = None,
    deep: bool = True,
) -> dict[str, Any]:
    """Read metadata from a macOS .app bundle without modifying or launching it."""
    resolved = app_path.resolve()
    plist_path = resolved / "Contents" / "Info.plist"
    info: dict[str, Any] = {}
    if plist_path.is_file():
        try:
            with plist_path.open("rb") as f:
                loaded = plistlib.load(f)
                if isinstance(loaded, dict):
                    info = loaded
        except Exception:
            info = {}

    name = resolved.name
    display_name = str(info.get("CFBundleDisplayName") or info.get("CFBundleName") or name)
    bundle_id = str(info.get("CFBundleIdentifier") or "")
    version = str(info.get("CFBundleShortVersionString") or "")
    build_number = str(info.get("CFBundleVersion") or "")

    is_backup = name.startswith(".") or "previous" in name.lower()
    is_working = "working" in name.lower() or bundle_id.endswith(".working")
    is_beta = "beta" in name.lower() or "beta" in display_name.lower()

    exe_name = str(info.get("CFBundleExecutable", "") or "")
    binary_path = (resolved / "Contents" / "MacOS" / exe_name) if exe_name else None
    bin_meta = _binary_metadata(binary_path, resolved, deep=deep) if binary_path else {"exists": False}

    if is_backup:
        channel = "backup"
    elif is_working:
        channel = "working"
    elif source_kind == "cache_build":
        channel = "build_cache"
    elif is_beta:
        channel = "beta"
    else:
        channel = "standard"

    return {
        "path": str(app_path),
        "resolved_path": str(resolved),
        "symlink_from": str(symlink_from) if symlink_from else None,
        "name": name,
        "display_name": display_name,
        "bundle_id": bundle_id,
        "version": version,
        "build": build_number,
        "executable": exe_name,
        "source_kind": source_kind,
        "channel": channel,
        "is_backup": is_backup,
        "is_working": is_working,
        "binary_mtime": bin_meta.get("mtime"),
        "binary_mtime_iso": bin_meta.get("mtime_iso"),
        "binary_size_bytes": bin_meta.get("size_bytes"),
        "sha256": bin_meta.get("sha256"),
        "sha256_short": bin_meta.get("sha256_short"),
        "signed_status": bin_meta.get("signed_status", "unknown"),
        "signing_authority": bin_meta.get("signing_authority"),
        "team_id": bin_meta.get("team_id"),
    }


def _bundle_root_from_command(cmd_path: str) -> str | None:
    match = re.search(r"^(.*?\.app)(?:/|$)", cmd_path)
    if match:
        return match.group(1)
    return None


def _parse_ps_lstart(lstart_str: str) -> float | None:
    # Format from `ps -o lstart`: "Fri Nov 27 11:27:21 2026"
    try:
        dt = datetime.datetime.strptime(" ".join(lstart_str.split()), "%a %b %d %H:%M:%S %Y")
        return dt.timestamp()
    except ValueError:
        return None


def parse_process_lines(
    lines: list[str],
    *,
    now_ts: float | None = None,
) -> list[dict[str, Any]]:
    """Parse `ps -axo pid=,ppid=,rss=,lstart=,args=` output for ThoughtStream/Unfold processes."""
    now = now_ts if now_ts is not None else _now_ts()
    results: list[dict[str, Any]] = []
    pattern = re.compile(
        r"^\s*(\d+)\s+(\d+)\s+(\d+)\s+"
        r"([A-Z][a-z]{2}\s+[A-Z][a-z]{2}\s+\d+\s+\d{2}:\d{2}:\d{2}\s+\d{4})\s+"
        r"(.*)$"
    )
    for raw in lines:
        m = pattern.match(raw)
        if not m:
            continue
        pid = int(m.group(1))
        ppid = int(m.group(2))
        rss_kb = int(m.group(3))
        lstart_str = m.group(4)
        args = m.group(5).strip()
        lower = args.lower()

        # Ignore unrelated processes (like ChatGPT CUA node or this dashboard server itself)
        if "statedashboard/server.py" in lower or "state_dashboard" in lower:
            continue
        if "/applications/chatgpt.app/" in lower:
            continue
        if not any(tok in lower for tok in ("thoughtstream", "unfold.app", "/unfoldnative/", "inkling")):
            continue

        bundle_path = _bundle_root_from_command(args)
        started_ts = _parse_ps_lstart(lstart_str)
        uptime_sec = max(0.0, now - started_ts) if started_ts is not None else None

        is_gui = False
        role = "other"
        if bundle_path and f"{bundle_path}/Contents/MacOS/" in args:
            is_gui = True
            role = "gui_app"
        elif "codex app-server" in lower:
            role = "codex_server"
        elif "codex-code-mode-host" in lower:
            role = "codex_host"
        elif "codex" in lower:
            role = "codex_helper"
        elif "inkling" in lower:
            role = "inkling"
        elif bundle_path:
            role = "bundle_helper"

        results.append(
            {
                "pid": pid,
                "ppid": ppid,
                "rss_mb": round(rss_kb / 1024.0, 1),
                "started_ts": started_ts,
                "started_iso": _iso(started_ts),
                "uptime_sec": round(uptime_sec, 1) if uptime_sec is not None else None,
                "bundle_path": bundle_path,
                "role": role,
                "is_gui": is_gui,
                "args": args,
            }
        )
    return results


def group_live_processes(
    processes: list[dict[str, Any]],
    bundles_by_path: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    """Group running processes into live GUI app instances and orphaned helper processes."""
    by_bundle: dict[str, list[dict[str, Any]]] = defaultdict(list)
    unbundled: list[dict[str, Any]] = []

    for p in processes:
        bp = p.get("bundle_path")
        if bp:
            by_bundle[bp].append(p)
        else:
            unbundled.append(p)

    running_apps: list[dict[str, Any]] = []
    orphans: list[dict[str, Any]] = []

    for bp, plist in by_bundle.items():
        gui_procs = [p for p in plist if p["is_gui"]]
        helper_procs = [p for p in plist if not p["is_gui"]]
        resolved_bp = str(Path(bp).resolve()) if Path(bp).exists() else bp
        bundle_info = bundles_by_path.get(bp) or bundles_by_path.get(resolved_bp)

        if gui_procs:
            for gp in gui_procs:
                running_apps.append(
                    {
                        "bundle_path": bp,
                        "pid": gp["pid"],
                        "ppid": gp["ppid"],
                        "rss_mb": gp["rss_mb"],
                        "total_rss_mb": round(
                            gp["rss_mb"] + sum(h["rss_mb"] for h in helper_procs), 1
                        ),
                        "started_ts": gp["started_ts"],
                        "started_iso": gp["started_iso"],
                        "uptime_sec": gp["uptime_sec"],
                        "args": gp["args"],
                        "bundle": bundle_info,
                        "children": sorted(helper_procs, key=lambda x: x["pid"]),
                    }
                )
        else:
            for hp in helper_procs:
                orphans.append(
                    {
                        **hp,
                        "reason": "Parent GUI app for this bundle is not running",
                        "bundle": bundle_info,
                    }
                )

    for p in unbundled:
        orphans.append(
            {
                **p,
                "reason": "Standalone process not attached to a running app bundle",
                "bundle": None,
            }
        )

    running_apps.sort(key=lambda a: a.get("started_ts") or 0, reverse=True)
    orphans.sort(key=lambda o: o.get("started_ts") or 0, reverse=True)

    return {
        "running_apps": running_apps,
        "orphans": orphans,
        "total_processes": len(processes),
    }


def discover_bundles(
    repo_root: Path,
    home_dir: Path | None = None,
    active_bundle_paths: set[str] | None = None,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Find ThoughtStream/Unfold .app bundles and build cache artifacts."""
    home = home_dir or Path.home()
    active_paths = active_bundle_paths or set()
    candidates: list[tuple[Path, str, Path | None]] = []
    seen_resolved: dict[str, dict[str, Any]] = {}

    def scan_dir(directory: Path, source_kind: str) -> None:
        if not directory.is_dir():
            return
        try:
            entries = sorted(directory.iterdir(), key=lambda p: p.name.lower())
        except OSError:
            return
        for entry in entries:
            name_low = entry.name.lower()
            if not name_low.endswith(".app"):
                continue
            if not any(tok in name_low for tok in ("thoughtstream", "unfold")):
                continue
            if entry.is_symlink():
                target = entry.resolve()
                if target.is_dir():
                    candidates.append((target, source_kind, entry))
            elif entry.is_dir():
                candidates.append((entry, source_kind, None))

    scan_dir(Path("/Applications"), "system_applications")
    scan_dir(home / "Applications", "user_applications")
    scan_dir(home / "Library" / "Caches" / "UnfoldNative" / "Build", "cache_build")
    scan_dir(repo_root / "build", "repo_build")

    bundles: list[dict[str, Any]] = []
    for path, source_kind, symlink_from in candidates:
        resolved_str = str(path.resolve())
        if resolved_str in seen_resolved:
            existing = seen_resolved[resolved_str]
            if symlink_from and not existing.get("symlink_from"):
                existing["symlink_from"] = str(symlink_from)
            continue
        is_hidden_backup = path.name.startswith(".") or "previous" in path.name.lower()
        is_active = (str(path) in active_paths) or (resolved_str in active_paths)
        info = inspect_app_bundle(
            path,
            source_kind=source_kind,
            symlink_from=symlink_from,
            deep=(not is_hidden_backup) or is_active,
        )
        seen_resolved[resolved_str] = info
        bundles.append(info)

    bundles.sort(key=lambda b: b.get("binary_mtime") or 0, reverse=True)

    # Extra build/cache metadata
    cache_root = home / "Library" / "Caches" / "UnfoldNative"
    restarts_paused = (cache_root / "restarts-paused").exists()

    def dir_mtime(p: Path) -> str | None:
        try:
            return _iso(p.stat().st_mtime) if p.exists() else None
        except OSError:
            return None

    friend_releases: list[dict[str, Any]] = []
    downloads = home / "Downloads"
    if downloads.is_dir():
        try:
            for item in sorted(downloads.iterdir(), key=lambda p: p.name, reverse=True):
                if item.name.startswith("ThoughtStream-Friend-Release-") and item.is_dir():
                    friend_releases.append(
                        {
                            "name": item.name,
                            "path": str(item),
                            "mtime_iso": dir_mtime(item),
                        }
                    )
        except OSError:
            pass

    artifacts = {
        "restarts_paused": restarts_paused,
        "restarts_paused_path": str(cache_root / "restarts-paused"),
        "cache_source_mtime_iso": dir_mtime(cache_root / "Source"),
        "cache_swiftbuild_mtime_iso": dir_mtime(cache_root / "SwiftBuild"),
        "local_debug_bin_mtime_iso": dir_mtime(repo_root / ".build" / "debug" / "Unfold"),
        "local_release_bin_mtime_iso": dir_mtime(repo_root / ".build" / "release" / "Unfold"),
        "friend_releases": friend_releases[:5],
    }
    return bundles, artifacts


def scan_workspace_files(repo_root: Path) -> list[dict[str, Any]]:
    """Scan workspace source/test/script files and return sorted by newest mtime."""
    files: list[dict[str, Any]] = []

    def add_file(path: Path) -> None:
        try:
            st = path.stat()
        except OSError:
            return
        rel = str(path.relative_to(repo_root))
        files.append(
            {
                "path": rel,
                "mtime": st.st_mtime,
                "mtime_iso": _iso(st.st_mtime),
                "size_bytes": st.st_size,
            }
        )

    for root_name in SOURCE_SCAN_ROOTS:
        target = repo_root / root_name
        if not target.exists():
            continue
        if target.is_file():
            add_file(target)
        elif target.is_dir():
            for dirpath, dirnames, filenames in os.walk(target):
                dirnames[:] = [d for d in dirnames if d not in IGNORED_DIR_NAMES]
                for fname in filenames:
                    if fname in IGNORED_DIR_NAMES or fname.startswith("."):
                        continue
                    add_file(Path(dirpath) / fname)

    files.sort(key=lambda f: f["mtime"], reverse=True)
    return files


def _parse_numstat(output: str) -> dict[str, dict[str, int | bool]]:
    stats: dict[str, dict[str, int | bool]] = {}
    for line in output.splitlines():
        parts = line.split("	")
        if len(parts) < 3:
            continue
        add_s, del_s, path = parts[0], parts[1], parts[-1]
        is_binary = add_s == "-" or del_s == "-"
        stats[path] = {
            "added": 0 if is_binary else int(add_s),
            "deleted": 0 if is_binary else int(del_s),
            "binary": is_binary,
        }
    return stats


def _parse_commits(output: str) -> list[dict[str, Any]]:
    commits: list[dict[str, Any]] = []
    for line in output.splitlines():
        parts = line.split("\x1f")
        if len(parts) < 5:
            continue
        ts = int(parts[2]) if parts[2].isdigit() else None
        commits.append(
            {
                "hash": parts[0],
                "short_hash": parts[0][:7],
                "subject": parts[1],
                "timestamp": ts,
                "date_iso": _iso(float(ts)) if ts is not None else None,
                "author": parts[3],
                "refs": parts[4].strip(),
            }
        )
    return commits


def collect_git_state(repo_root: Path, file_mtimes: dict[str, float]) -> dict[str, Any]:
    """Collect git status, branch divergence, and decompose real delta vs origin/main."""
    rc, branch_out, _ = _git(repo_root, "rev-parse", "--abbrev-ref", "HEAD")
    branch = branch_out.strip() if rc == 0 else "unknown"

    rc_up, up_out, _ = _git(repo_root, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}")
    upstream = up_out.strip() if rc_up == 0 else None

    _, head_hash_out, _ = _git(repo_root, "rev-parse", "HEAD")
    head_hash = head_hash_out.strip()

    upstream_hash = None
    ahead_count = 0
    behind_count = 0
    ahead_commits: list[dict[str, Any]] = []
    behind_commits: list[dict[str, Any]] = []

    if upstream:
        rc_uh, uh_out, _ = _git(repo_root, "rev-parse", upstream)
        if rc_uh == 0:
            upstream_hash = uh_out.strip()
        rc_lr, lr_out, _ = _git(repo_root, "rev-list", "--left-right", "--count", f"HEAD...{upstream}")
        if rc_lr == 0:
            parts = lr_out.strip().split()
            if len(parts) == 2:
                ahead_count, behind_count = int(parts[0]), int(parts[1])

        fmt = "%H%x1f%s%x1f%ct%x1f%an%x1f%D"
        _, a_out, _ = _git(repo_root, "log", f"{upstream}..HEAD", f"--format={fmt}", "-n", "20")
        ahead_commits = _parse_commits(a_out)
        _, b_out, _ = _git(repo_root, "log", f"HEAD..{upstream}", f"--format={fmt}", "-n", "20")
        behind_commits = _parse_commits(b_out)

    # Check if ahead commits' touched files are already identical to upstream
    for c in ahead_commits:
        if upstream:
            _, cf_out, _ = _git(repo_root, "show", "--name-only", "--pretty=format:", c["hash"])
            touched = [f for f in cf_out.splitlines() if f.strip()]
            c["files"] = touched
            if touched:
                _, d_out, _ = _git(repo_root, "diff", upstream, c["hash"], "--", *touched)
                c["content_identical_to_upstream"] = (d_out.strip() == "")
            else:
                c["content_identical_to_upstream"] = False

    # Recent commits on HEAD and tags and stashes
    fmt = "%H%x1f%s%x1f%ct%x1f%an%x1f%D"
    _, recent_out, _ = _git(repo_root, "log", f"--format={fmt}", "-n", "12")
    recent_commits = _parse_commits(recent_out)

    _, tags_out, _ = _git(repo_root, "tag", "--sort=-creatordate", "--format=%(refname:short)%09%(creatordate:unix)")
    tags: list[dict[str, Any]] = []
    for line in tags_out.splitlines()[:8]:
        parts = line.split("	")
        if parts and parts[0]:
            ts = int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else None
            tags.append({"name": parts[0], "timestamp": ts, "date_iso": _iso(float(ts)) if ts else None})

    _, stash_out, _ = _git(repo_root, "stash", "list")
    stashes = [line for line in stash_out.splitlines() if line.strip()]

    # Raw porcelain status vs HEAD
    _, status_out, _ = _git(repo_root, "status", "--porcelain=v1", "-uall")
    staged_files: list[dict[str, Any]] = []
    modified_vs_head: list[dict[str, Any]] = []
    untracked_vs_head: list[str] = []

    for line in status_out.splitlines():
        if len(line) < 4:
            continue
        x, y = line[0], line[1]
        path = line[3:].strip()
        if " -> " in path:
            path = path.split(" -> ", 1)[1]
        if path.startswith('"') and path.endswith('"'):
            path = path[1:-1]
        if x == "?" and y == "?":
            untracked_vs_head.append(path)
        else:
            if x not in (" ", "?"):
                staged_files.append({"path": path, "code": x})
            if y not in (" ", "?"):
                modified_vs_head.append({"path": path, "code": y})

    # Decompose working tree vs upstream (the real delta!)
    compare_ref = upstream or "HEAD"
    _, upstream_tree_out, _ = _git(repo_root, "ls-tree", "-r", "--name-only", compare_ref)
    upstream_tree_files = set(upstream_tree_out.splitlines())

    _, diff_up_status_out, _ = _git(repo_root, "diff", "--name-status", compare_ref)
    _, diff_up_numstat_out, _ = _git(repo_root, "diff", "--numstat", compare_ref)
    up_numstat = _parse_numstat(diff_up_numstat_out)

    modified_vs_upstream: list[dict[str, Any]] = []
    missing_from_worktree_vs_upstream: list[dict[str, Any]] = []
    for line in diff_up_status_out.splitlines():
        parts = line.split("	")
        if len(parts) < 2:
            continue
        code = parts[0]
        path = parts[-1]
        # Skip files that are untracked in HEAD but present in upstream — handle them explicitly below
        st = up_numstat.get(path, {"added": 0, "deleted": 0, "binary": False})
        mtime = file_mtimes.get(path)
        entry = {
            "path": path,
            "status": code,
            "added": st["added"],
            "deleted": st["deleted"],
            "binary": st["binary"],
            "mtime": mtime,
            "mtime_iso": _iso(mtime),
            "in_untracked_vs_head": path in untracked_vs_head,
        }
        if code.startswith("D"):
            # Could be deleted locally OR simply never checked out because HEAD is behind upstream
            missing_from_worktree_vs_upstream.append(entry)
        else:
            modified_vs_upstream.append(entry)

    # Check untracked files: are they brand new local-only, or already on upstream?
    local_only_untracked: list[dict[str, Any]] = []
    untracked_already_on_upstream: list[dict[str, Any]] = []
    for path in sorted(untracked_vs_head):
        full = repo_root / path
        mtime = file_mtimes.get(path)
        if mtime is None and full.exists():
            try:
                mtime = full.stat().st_mtime
            except OSError:
                mtime = None
        if path in upstream_tree_files:
            # Compare bytes to upstream blob
            same = False
            try:
                blob_proc = subprocess.run(
                    ["git", "--no-pager", "show", f"{compare_ref}:{path}"],
                    cwd=str(repo_root),
                    capture_output=True,
                    timeout=5.0,
                )
                if blob_proc.returncode == 0 and full.is_file():
                    same = blob_proc.stdout == full.read_bytes()
            except Exception:
                same = False
            untracked_already_on_upstream.append(
                {
                    "path": path,
                    "identical_to_upstream": same,
                    "mtime": mtime,
                    "mtime_iso": _iso(mtime),
                }
            )
            if not same:
                # Also surface in real delta if modified vs upstream
                modified_vs_upstream.append(
                    {
                        "path": path,
                        "status": "M",
                        "added": 0,
                        "deleted": 0,
                        "binary": False,
                        "mtime": mtime,
                        "mtime_iso": _iso(mtime),
                        "in_untracked_vs_head": True,
                    }
                )
        else:
            local_only_untracked.append(
                {
                    "path": path,
                    "mtime": mtime,
                    "mtime_iso": _iso(mtime),
                }
            )

    # Files modified vs HEAD that are ACTUALLY identical to upstream (noise from behind HEAD)
    modified_up_paths = {m["path"] for m in modified_vs_upstream}
    head_noise_modified: list[str] = []
    for m in modified_vs_head:
        if m["path"] not in modified_up_paths:
            head_noise_modified.append(m["path"])

    # Deduplicate and sort modified_vs_upstream by mtime desc
    dedup_mod: dict[str, dict[str, Any]] = {}
    for item in modified_vs_upstream:
        dedup_mod[item["path"]] = item
    real_modified = sorted(
        dedup_mod.values(),
        key=lambda x: (x.get("mtime") or 0, x["path"]),
        reverse=True,
    )
    local_only_untracked.sort(key=lambda x: (x.get("mtime") or 0, x["path"]), reverse=True)

    return {
        "branch": branch,
        "head_hash": head_hash,
        "head_short": head_hash[:7],
        "upstream": upstream,
        "upstream_hash": upstream_hash,
        "upstream_short": upstream_hash[:7] if upstream_hash else None,
        "ahead_count": ahead_count,
        "behind_count": behind_count,
        "ahead_commits": ahead_commits,
        "behind_commits": behind_commits,
        "recent_commits": recent_commits,
        "tags": tags,
        "stashes": stashes,
        "staged_files": staged_files,
        "raw_vs_head": {
            "modified_count": len(modified_vs_head),
            "untracked_count": len(untracked_vs_head),
            "staged_count": len(staged_files),
            "modified": modified_vs_head,
            "untracked": sorted(untracked_vs_head),
        },
        "real_delta_vs_upstream": {
            "compare_ref": compare_ref,
            "local_only_new": local_only_untracked,
            "modified": real_modified,
            "missing_in_worktree": missing_from_worktree_vs_upstream,
            "noise_untracked_already_on_upstream": untracked_already_on_upstream,
            "noise_modified_already_on_upstream": sorted(head_noise_modified),
        },
    }


def collect_snapshot(repo_root: Path | None = None, home_dir: Path | None = None) -> dict[str, Any]:
    """Assemble the complete real-time snapshot for the dashboard."""
    root = (repo_root or DEFAULT_REPO_ROOT).resolve()
    now = _now_ts()

    # 1. Source files
    source_files = scan_workspace_files(root)
    file_mtimes = {f["path"]: f["mtime"] for f in source_files}
    newest_source = source_files[0] if source_files else None
    newest_source_ts = newest_source["mtime"] if newest_source else None

    # 2. Live processes (collected before bundle discovery so running backups get deep inspection)
    rc_ps, ps_out, _ = _run_cmd(["ps", "-axo", "pid=,ppid=,rss=,lstart=,args="], timeout=5.0)
    processes = parse_process_lines(ps_out.splitlines(), now_ts=now) if rc_ps == 0 else []
    active_bundle_paths: set[str] = set()
    for p in processes:
        bp = p.get("bundle_path")
        if bp:
            active_bundle_paths.add(bp)
            if Path(bp).exists():
                active_bundle_paths.add(str(Path(bp).resolve()))

    # 3. Built bundles & artifacts
    bundles, artifacts = discover_bundles(root, home_dir=home_dir, active_bundle_paths=active_bundle_paths)

    # Map bundles by path & resolved path, and add any running bundle not yet in discovered list
    bundles_by_path: dict[str, dict[str, Any]] = {}
    for b in bundles:
        bundles_by_path[b["path"]] = b
        bundles_by_path[b["resolved_path"]] = b
        if b.get("symlink_from"):
            bundles_by_path[b["symlink_from"]] = b

    for p in processes:
        bp = p.get("bundle_path")
        if bp and bp not in bundles_by_path and Path(bp).is_dir():
            extra = inspect_app_bundle(Path(bp), source_kind="running_external")
            bundles.append(extra)
            bundles_by_path[bp] = extra
            bundles_by_path[extra["resolved_path"]] = extra

    live = group_live_processes(processes, bundles_by_path)

    # Annotate bundles with live status and freshness vs source edits
    live_bundle_paths = set()
    for app in live["running_apps"]:
        live_bundle_paths.add(app["bundle_path"])
        if app.get("bundle"):
            live_bundle_paths.add(app["bundle"]["resolved_path"])

    sha_groups: dict[str, int] = defaultdict(int)
    for b in bundles:
        if b.get("sha256_short"):
            sha_groups[b["sha256_short"]] += 1

    for b in bundles:
        bm = b.get("binary_mtime")
        b["is_live"] = (b["path"] in live_bundle_paths) or (b["resolved_path"] in live_bundle_paths)
        b["duplicate_binary_count"] = sha_groups.get(b.get("sha256_short") or "", 0)
        if bm is not None:
            newer_files = [f for f in source_files if f["mtime"] > bm + 1.0]
            b["edited_since_build_count"] = len(newer_files)
            b["edited_since_build_sample"] = [f["path"] for f in newer_files[:8]]
            b["stale_by_sec"] = (
                round(newest_source_ts - bm, 1)
                if (newest_source_ts is not None and newest_source_ts > bm + 1.0)
                else 0.0
            )
            b["is_fresh"] = len(newer_files) == 0
        else:
            b["edited_since_build_count"] = None
            b["edited_since_build_sample"] = []
            b["stale_by_sec"] = None
            b["is_fresh"] = False

    # Refresh bundle snapshots embedded inside live.running_apps & orphans
    for app in live["running_apps"]:
        if app.get("bundle"):
            app["bundle"] = bundles_by_path.get(app["bundle"]["resolved_path"], app["bundle"])
    for orph in live["orphans"]:
        if orph.get("bundle"):
            orph["bundle"] = bundles_by_path.get(orph["bundle"]["resolved_path"], orph["bundle"])

    # 4. Git state
    git_state = collect_git_state(root, file_mtimes)

    # 5. Annotate newest files with "edited_after_latest_build"
    latest_build_ts = max((b["binary_mtime"] for b in bundles if b.get("binary_mtime")), default=None)
    newest_files_out = []
    for f in source_files[:25]:
        edited_after_build = latest_build_ts is not None and f["mtime"] > latest_build_ts + 1.0
        recently_active = (now - f["mtime"]) <= 300.0
        newest_files_out.append(
            {
                **f,
                "edited_after_latest_build": edited_after_build,
                "recently_active": recently_active,
                "age_sec": round(max(0.0, now - f["mtime"]), 1),
            }
        )

    # 6. Chronological timeline events (last 72h, up to 35 events)
    cutoff = now - 72 * 3600
    events: list[dict[str, Any]] = []
    for b in bundles:
        if b.get("is_backup") and not b.get("is_live"):
            continue
        if b.get("binary_mtime") and b["binary_mtime"] >= cutoff:
            events.append(
                {
                    "ts": b["binary_mtime"],
                    "iso": b["binary_mtime_iso"],
                    "kind": "build",
                    "label": f"Built {b['name']} (b{b['build']})",
                    "detail": b["resolved_path"],
                    "channel": b["channel"],
                }
            )
    for app in live["running_apps"]:
        if app.get("started_ts") and app["started_ts"] >= cutoff:
            name = app["bundle"]["name"] if app.get("bundle") else Path(app["bundle_path"]).name
            events.append(
                {
                    "ts": app["started_ts"],
                    "iso": app["started_iso"],
                    "kind": "launch",
                    "label": f"Launched {name} (PID {app['pid']})",
                    "detail": app["bundle_path"],
                    "channel": app["bundle"]["channel"] if app.get("bundle") else "standard",
                }
            )
    for c in (git_state["ahead_commits"] + git_state["behind_commits"] + git_state["recent_commits"][:6]):
        ts = c.get("timestamp")
        if ts and ts >= cutoff:
            events.append(
                {
                    "ts": float(ts),
                    "iso": c["date_iso"],
                    "kind": "commit",
                    "label": f"Commit {c['short_hash']}: {c['subject'][:60]}",
                    "detail": c.get("refs") or "",
                    "channel": "git",
                }
            )
    if newest_source and newest_source["mtime"] >= cutoff:
        events.append(
            {
                "ts": newest_source["mtime"],
                "iso": newest_source["mtime_iso"],
                "kind": "edit",
                "label": f"Latest edit: {newest_source['path']}",
                "detail": f"{sum(1 for f in source_files if latest_build_ts and f['mtime'] > latest_build_ts + 1.0)} files edited since latest build",
                "channel": "source",
            }
        )

    # Deduplicate commits in events
    seen_ev: set[tuple[str, str]] = set()
    unique_events: list[dict[str, Any]] = []
    for ev in sorted(events, key=lambda e: e["ts"], reverse=True):
        sig = (ev["kind"], ev["label"])
        if sig in seen_ev:
            continue
        seen_ev.add(sig)
        unique_events.append(ev)

    # 7. High-level warnings / summary verdicts
    alerts: list[dict[str, str]] = []
    if len(live["running_apps"]) > 1:
        alerts.append(
            {
                "level": "warn",
                "title": f"{len(live['running_apps'])} ThoughtStream apps running simultaneously",
                "detail": ", ".join(
                    (a["bundle"]["name"] if a.get("bundle") else Path(a["bundle_path"]).name)
                    for a in live["running_apps"]
                ),
            }
        )
    for a in live["running_apps"]:
        if a.get("bundle") and a["bundle"].get("is_backup"):
            alerts.append(
                {
                    "level": "danger",
                    "title": f"Old backup app is still running (PID {a['pid']})",
                    "detail": a["bundle_path"],
                }
            )
    if live["orphans"]:
        alerts.append(
            {
                "level": "danger",
                "title": f"{len(live['orphans'])} orphaned background helper process(es)",
                "detail": "Running without a matching parent ThoughtStream GUI app.",
            }
        )
    if latest_build_ts and newest_source_ts and newest_source_ts > latest_build_ts + 1.0:
        edited_cnt = sum(1 for f in source_files if f["mtime"] > latest_build_ts + 1.0)
        alerts.append(
            {
                "level": "warn",
                "title": f"All builds are stale ({edited_cnt} file{'s' if edited_cnt != 1 else ''} edited after latest build)",
                "detail": f"Newest edit: {newest_source['path']} ({newest_source['mtime_iso']})",
            }
        )
    if git_state["behind_count"] > 0:
        alerts.append(
            {
                "level": "info",
                "title": f"Local {git_state['branch']} is {git_state['behind_count']} commit(s) behind {git_state['upstream']}",
                "detail": "That makes raw `git status` look much dirtier than your actual delta beyond upstream.",
            }
        )
    if newest_source and (now - newest_source["mtime"]) <= 180.0:
        alerts.append(
            {
                "level": "info",
                "title": "Active edits detected in the last 3 minutes",
                "detail": f"Another chat or editor may be actively modifying {newest_source['path']}.",
            }
        )

    return {
        "generated_at": now,
        "generated_at_iso": _iso(now),
        "repo_root": str(root),
        "summary": {
            "running_apps_count": len(live["running_apps"]),
            "orphan_processes_count": len(live["orphans"]),
            "bundles_count": len(bundles),
            "primary_bundles_count": sum(1 for b in bundles if not b.get("is_backup")),
            "backup_bundles_count": sum(1 for b in bundles if b.get("is_backup")),
            "unique_binaries_count": len({b["sha256"] for b in bundles if b.get("sha256")}),
            "newest_source_path": newest_source["path"] if newest_source else None,
            "newest_source_ts": newest_source_ts,
            "newest_source_iso": newest_source["mtime_iso"] if newest_source else None,
            "latest_build_ts": latest_build_ts,
            "latest_build_iso": _iso(latest_build_ts),
            "files_edited_since_latest_build": (
                sum(1 for f in source_files if latest_build_ts and f["mtime"] > latest_build_ts + 1.0)
                if latest_build_ts
                else 0
            ),
            "real_uncommitted_new": len(git_state["real_delta_vs_upstream"]["local_only_new"]),
            "real_uncommitted_modified": len(git_state["real_delta_vs_upstream"]["modified"]),
            "raw_git_dirty_total": (
                git_state["raw_vs_head"]["modified_count"]
                + git_state["raw_vs_head"]["untracked_count"]
            ),
        },
        "alerts": alerts,
        "live": live,
        "bundles": bundles,
        "artifacts": artifacts,
        "git": git_state,
        "newest_files": newest_files_out,
        "timeline": unique_events[:35],
    }


def collect_file_diff(repo_root: Path, rel_path: str, base: str = "upstream") -> dict[str, Any]:
    """Return a unified diff (or file preview for untracked files) safely confined to repo_root."""
    root = repo_root.resolve()
    candidate = (root / rel_path).resolve()
    try:
        candidate.relative_to(root)
    except ValueError:
        return {"error": "Path escapes repository root"}

    compare_ref = "HEAD"
    if base != "HEAD":
        rc_up, up_out, _ = _git(root, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}")
        if rc_up == 0 and up_out.strip():
            compare_ref = up_out.strip()

    # Check if file exists in compare_ref
    rc_cat, _, _ = _git(root, "cat-file", "-e", f"{compare_ref}:{rel_path}")
    if rc_cat == 0:
        rc, out, err = _git(root, "diff", "--no-color", compare_ref, "--", rel_path)
        return {
            "path": rel_path,
            "base": compare_ref,
            "mode": "diff",
            "content": out if rc == 0 else err,
            "empty": (rc == 0 and out.strip() == ""),
        }

    # New local file — return bounded preview
    if candidate.is_file():
        try:
            text = candidate.read_text(encoding="utf-8", errors="replace")
            lines = text.splitlines()
            truncated = len(lines) > 400
            preview = chr(10).join(f"+{ln}" for ln in lines[:400])
            return {
                "path": rel_path,
                "base": compare_ref,
                "mode": "new_file",
                "content": preview,
                "truncated": truncated,
                "total_lines": len(lines),
            }
        except OSError as exc:
            return {"error": str(exc)}

    return {"error": "File not found on disk or in base ref"}


def make_handler(repo_root: Path, static_dir: Path = STATIC_DIR):
    class DashboardHandler(BaseHTTPRequestHandler):
        server_version = "ThoughtStreamStateDashboard/1.0"

        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            # Keep terminal output quiet unless debugging
            if os.environ.get("DASHBOARD_VERBOSE"):
                super().log_message(format, *args)

        def _send_json(self, payload: dict[str, Any], status: HTTPStatus = HTTPStatus.OK) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _send_file(self, path: Path) -> None:
            try:
                resolved = path.resolve()
                resolved.relative_to(static_dir.resolve())
            except ValueError:
                self.send_error(HTTPStatus.FORBIDDEN)
                return
            if not resolved.is_file():
                self.send_error(HTTPStatus.NOT_FOUND)
                return
            ctype, _ = mimetypes.guess_type(str(resolved))
            data = resolved.read_bytes()
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", f"{ctype or 'application/octet-stream'}; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self) -> None:  # noqa: N802
            parsed = urlparse(self.path)
            if parsed.path == "/api/state":
                try:
                    snap = collect_snapshot(repo_root=repo_root)
                    self._send_json(snap)
                except Exception as exc:
                    self._send_json({"error": str(exc)}, status=HTTPStatus.INTERNAL_SERVER_ERROR)
                return

            if parsed.path == "/api/diff":
                qs = parse_qs(parsed.query)
                rel = (qs.get("file") or [""])[0]
                base = (qs.get("base") or ["upstream"])[0]
                if not rel:
                    self._send_json({"error": "Missing file parameter"}, status=HTTPStatus.BAD_REQUEST)
                    return
                res = collect_file_diff(repo_root, rel, base=base)
                status = HTTPStatus.BAD_REQUEST if "error" in res else HTTPStatus.OK
                self._send_json(res, status=status)
                return

            if parsed.path in ("/", "/index.html"):
                self._send_file(static_dir / "index.html")
                return

            rel_static = parsed.path.lstrip("/")
            self._send_file(static_dir / rel_static)

    return DashboardHandler


def main() -> None:
    parser = argparse.ArgumentParser(description="ThoughtStream Live/Built/Checked-In State Visualizer")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=43110, help="Port to listen on (default: 43110)")
    parser.add_argument("--repo", type=Path, default=DEFAULT_REPO_ROOT, help="Repository root path")
    parser.add_argument("--snapshot", action="store_true", help="Print JSON snapshot to stdout and exit")
    args = parser.parse_args()

    if args.snapshot:
        print(json.dumps(collect_snapshot(repo_root=args.repo), indent=2))
        return

    handler = make_handler(repo_root=args.repo.resolve())
    server = ThreadingHTTPServer((args.host, args.port), handler)
    url = f"http://{args.host}:{args.port}"
    print(f"ThoughtStream State Radar running at {url} (repo: {args.repo.resolve()})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
