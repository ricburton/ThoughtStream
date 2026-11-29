#!/usr/bin/env python3
"""Read-only local web dashboard visualizing ThoughtStream's live, built, and checked-in state."""

from __future__ import annotations

import argparse
import datetime
import glob
import hashlib
import http.server
import json
import os
import plistlib
import socketserver
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DASHBOARD_DIR = Path(__file__).resolve().parent
HOME = Path.home()

# Simple in-memory cache for binary sha256 keyed by (path, mtime_ns, size)
_HASH_CACHE: dict[tuple[str, int, int], str] = {}


def run_cmd(args: list[str], cwd: Path | None = None, timeout: float = 5.0) -> tuple[int, str, str]:
    try:
        proc = subprocess.run(
            args,
            cwd=str(cwd) if cwd else None,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except Exception as exc:
        return -1, "", str(exc)


def iso_from_ts(ts: float | None) -> str | None:
    if ts is None:
        return None
    return datetime.datetime.fromtimestamp(ts).astimezone().isoformat(timespec="seconds")


def file_sha256_short(path: Path) -> str | None:
    try:
        st = path.stat()
    except OSError:
        return None
    key = (str(path), st.st_mtime_ns, st.st_size)
    cached = _HASH_CACHE.get(key)
    if cached is not None:
        return cached
    h = hashlib.sha256()
    try:
        with path.open("rb") as f:
            while True:
                chunk = f.read(1024 * 1024)
                if not chunk:
                    break
                h.update(chunk)
    except OSError:
        return None
    digest = h.hexdigest()[:12]
    _HASH_CACHE[key] = digest
    return digest


def collect_recent_source_files(limit: int = 25) -> dict[str, Any]:
    watch_roots = [
        REPO_ROOT / "Sources",
        REPO_ROOT / "Tests",
        REPO_ROOT / "Scripts",
        REPO_ROOT / "Info.plist",
        REPO_ROOT / "Package.swift",
        REPO_ROOT / "Build-and-Open.command",
    ]
    entries: list[tuple[float, str, int]] = []
    for root in watch_roots:
        if not root.exists():
            continue
        if root.is_file():
            try:
                st = root.stat()
                entries.append((st.st_mtime, str(root.relative_to(REPO_ROOT)), st.st_size))
            except OSError:
                pass
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if d not in {".git", ".build", "__pycache__", "node_modules"}]
            for fname in filenames:
                if fname == ".DS_Store":
                    continue
                full = Path(dirpath) / fname
                try:
                    st = full.stat()
                except OSError:
                    continue
                entries.append((st.st_mtime, str(full.relative_to(REPO_ROOT)), st.st_size))

    entries.sort(key=lambda item: item[0], reverse=True)
    newest_ts = entries[0][0] if entries else None
    recent = [
        {
            "path": rel,
            "mtime_ts": ts,
            "mtime_iso": iso_from_ts(ts),
            "size": size,
        }
        for ts, rel, size in entries[:limit]
    ]
    return {
        "newest_mtime_ts": newest_ts,
        "newest_mtime_iso": iso_from_ts(newest_ts),
        "total_scanned": len(entries),
        "recent_files": recent,
    }


def parse_lstart(lstart_str: str) -> float | None:
    try:
        dt = datetime.datetime.strptime(lstart_str.strip(), "%a %b %d %H:%M:%S %Y")
        return dt.timestamp()
    except ValueError:
        return None


def find_app_bundle_for_command(args_str: str) -> str | None:
    idx = args_str.find(".app/")
    if idx == -1:
        return None
    bundle = args_str[: idx + 4]
    # Trim any leading env/wrapper tokens if present
    if bundle.startswith("/"):
        return bundle
    slash = bundle.find("/")
    return bundle[slash:] if slash != -1 else bundle


def collect_processes() -> dict[str, Any]:
    rc, out, _ = run_cmd(["ps", "-axo", "pid=,ppid=,lstart=,args="])
    gui_apps: list[dict[str, Any]] = []
    helpers: list[dict[str, Any]] = []
    other_related: list[dict[str, Any]] = []

    if rc != 0:
        return {"gui_apps": [], "helpers": [], "other": [], "error": "ps failed"}

    for raw_line in out.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        # Format: PID PPID Day Mon DD HH:MM:SS YYYY ARGS...
        parts = line.split(None, 7)
        if len(parts) < 8:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
        except ValueError:
            continue
        lstart_str = " ".join(parts[2:7])
        args_str = parts[7]

        lower = args_str.lower()
        if "thoughtstream" not in lower and "unfold" not in lower:
            continue
        if "statusdashboard/server.py" in lower:
            continue

        started_ts = parse_lstart(lstart_str)
        bundle_path = find_app_bundle_for_command(args_str)
        bundle_name_lower = Path(bundle_path).name.lower() if bundle_path else ""
        is_thoughtstream_bundle = bool(
            bundle_path and ("thoughtstream" in bundle_name_lower or "unfold" in bundle_name_lower)
        )
        if not is_thoughtstream_bundle:
            continue

        is_gui = bool(
            "/Contents/MacOS/" in args_str
            and (
                "thoughtstream" in args_str.split("/Contents/MacOS/", 1)[1].split()[0].lower()
                or "unfold" in args_str.split("/Contents/MacOS/", 1)[1].split()[0].lower()
            )
        )
        is_helper = "/Contents/Resources/" in args_str

        entry = {
            "pid": pid,
            "ppid": ppid,
            "started_ts": started_ts,
            "started_iso": iso_from_ts(started_ts),
            "lstart": lstart_str,
            "args": args_str,
            "bundle_path": bundle_path,
            "binary_name": Path(args_str.split()[0]).name if args_str else "",
        }
        if is_gui:
            gui_apps.append(entry)
        elif is_helper:
            helpers.append(entry)
        else:
            other_related.append(entry)

    gui_pids = {g["pid"] for g in gui_apps}
    gui_bundles = {g["bundle_path"] for g in gui_apps if g["bundle_path"]}

    for h in helpers:
        attached_by_pid = h["ppid"] in gui_pids
        attached_by_bundle = bool(h["bundle_path"] and h["bundle_path"] in gui_bundles)
        h["orphaned"] = not (attached_by_pid or attached_by_bundle)
        h["attached_gui_pid"] = h["ppid"] if attached_by_pid else next(
            (g["pid"] for g in gui_apps if g["bundle_path"] == h["bundle_path"]), None
        )

    gui_apps.sort(key=lambda x: x["started_ts"] or 0, reverse=True)
    helpers.sort(key=lambda x: (not x["orphaned"], -(x["started_ts"] or 0)))

    return {
        "gui_apps": gui_apps,
        "helpers": helpers,
        "other": other_related,
    }


def classify_bundle_role(path: Path) -> str:
    s = str(path)
    if ".ThoughtStream-previous-" in s:
        return "backup"
    if "WORKING.app" in s:
        return "working"
    if "/Library/Caches/UnfoldNative/Build/" in s:
        return "build-cache"
    if s.startswith("/Applications/"):
        return "system-app"
    if s.startswith(str(HOME / "Applications")):
        return "user-app"
    return "other"


def collect_bundles(processes: dict[str, Any], newest_source_ts: float | None) -> tuple[list[dict[str, Any]], int]:
    primary_patterns = [
        "/Applications/ThoughtStream*.app",
        "/Applications/Unfold*.app",
        str(HOME / "Applications/ThoughtStream*.app"),
        str(HOME / "Applications/Unfold*.app"),
        str(HOME / "Library/Caches/UnfoldNative/Build/*.app"),
    ]
    backup_matches = sorted(glob.glob(str(HOME / "Applications/.ThoughtStream-previous-*.app")))

    seen_real: set[str] = set()
    ordered: list[tuple[Path, str]] = []

    build_symlink = REPO_ROOT / "build/ThoughtStream.app"
    symlink_target = str(build_symlink.resolve()) if build_symlink.exists() else None

    for pattern in primary_patterns:
        for match in sorted(glob.glob(pattern)):
            p = Path(match)
            if p.is_dir():
                real = str(p.resolve())
                if real not in seen_real:
                    seen_real.add(real)
                    ordered.append((p, real))

    # Also include any bundle referenced by a live process (e.g. a still-running backup!)
    for proc in processes["gui_apps"] + processes["helpers"]:
        bp = proc.get("bundle_path")
        if bp and os.path.isdir(bp):
            p = Path(bp)
            real = str(p.resolve())
            if real not in seen_real:
                seen_real.add(real)
                ordered.append((p, real))

    dormant_backup_count = sum(
        1 for m in backup_matches if os.path.isdir(m) and str(Path(m).resolve()) not in seen_real
    )

    gui_by_bundle: dict[str, list[dict[str, Any]]] = {}
    for g in processes["gui_apps"]:
        if g["bundle_path"]:
            gui_by_bundle.setdefault(str(Path(g["bundle_path"]).resolve()), []).append(g)

    helper_by_bundle: dict[str, list[dict[str, Any]]] = {}
    for h in processes["helpers"]:
        if h["bundle_path"]:
            helper_by_bundle.setdefault(str(Path(h["bundle_path"]).resolve()), []).append(h)

    bundles: list[dict[str, Any]] = []
    for p, real in ordered:
        plist_path = p / "Contents/Info.plist"
        info: dict[str, Any] = {}
        if plist_path.is_file():
            try:
                with plist_path.open("rb") as f:
                    info = plistlib.load(f)
            except Exception:
                info = {}

        exe = info.get("CFBundleExecutable", "")
        bin_path = p / "Contents/MacOS" / exe if exe else None
        bin_mtime_ts: float | None = None
        bin_size: int | None = None
        sha_short: str | None = None
        if bin_path and bin_path.is_file():
            try:
                st = bin_path.stat()
                bin_mtime_ts = st.st_mtime
                bin_size = st.st_size
            except OSError:
                pass
            sha_short = file_sha256_short(bin_path)

        live_guis = gui_by_bundle.get(real, [])
        live_helpers = helper_by_bundle.get(real, [])

        stale_seconds: float | None = None
        if newest_source_ts is not None and bin_mtime_ts is not None:
            stale_seconds = max(0.0, newest_source_ts - bin_mtime_ts)

        bundles.append(
            {
                "path": str(p),
                "display_path": str(p).replace(str(HOME), "~"),
                "name": p.name,
                "role": classify_bundle_role(p),
                "bundle_display_name": info.get("CFBundleDisplayName") or info.get("CFBundleName") or p.name,
                "bundle_id": info.get("CFBundleIdentifier") or "?",
                "version": str(info.get("CFBundleShortVersionString") or "?"),
                "build": str(info.get("CFBundleVersion") or "?"),
                "executable": exe,
                "binary_mtime_ts": bin_mtime_ts,
                "binary_mtime_iso": iso_from_ts(bin_mtime_ts),
                "binary_size": bin_size,
                "sha256": sha_short,
                "is_repo_build_symlink_target": (real == symlink_target),
                "stale_vs_sources": bool(stale_seconds and stale_seconds > 1.0),
                "stale_seconds": round(stale_seconds, 1) if stale_seconds is not None else None,
                "live_gui_pids": [g["pid"] for g in live_guis],
                "live_gui_started_iso": live_guis[0]["started_iso"] if live_guis else None,
                "live_helper_count": len(live_helpers),
                "orphaned_helper_count": sum(1 for h in live_helpers if h.get("orphaned")),
            }
        )

    bundles.sort(key=lambda b: b["binary_mtime_ts"] or 0, reverse=True)
    return bundles, dormant_backup_count


def parse_numstat(raw: str) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    for line in raw.splitlines():
        parts = line.split("	")
        if len(parts) != 3:
            continue
        add_s, del_s, path = parts
        rows.append(
            {
                "path": path,
                "added": None if add_s == "-" else int(add_s),
                "deleted": None if del_s == "-" else int(del_s),
                "binary": add_s == "-",
            }
        )
    return rows


def collect_git_state() -> dict[str, Any]:
    _, branch_out, _ = run_cmd(["git", "rev-parse", "--abbrev-ref", "HEAD"], cwd=REPO_ROOT)
    branch = branch_out.strip() or "(detached)"

    _, head_sha, _ = run_cmd(["git", "rev-parse", "--short", "HEAD"], cwd=REPO_ROOT)
    _, head_subj, _ = run_cmd(["git", "log", "-1", "--pretty=%s", "HEAD"], cwd=REPO_ROOT)
    _, origin_sha, _ = run_cmd(["git", "rev-parse", "--short", "origin/main"], cwd=REPO_ROOT)
    _, origin_subj, _ = run_cmd(["git", "log", "-1", "--pretty=%s", "origin/main"], cwd=REPO_ROOT)

    _, counts_out, _ = run_cmd(["git", "rev-list", "--left-right", "--count", "HEAD...origin/main"], cwd=REPO_ROOT)
    ahead, behind = 0, 0
    if counts_out.strip():
        parts = counts_out.strip().split()
        if len(parts) == 2:
            ahead, behind = int(parts[0]), int(parts[1])

    _, ahead_commits_out, _ = run_cmd(
        ["git", "log", "origin/main..HEAD", "--pretty=%h	%ci	%s", "-n", "20"], cwd=REPO_ROOT
    )
    ahead_commits = [
        {"sha": p[0], "date": p[1], "subject": p[2]}
        for line in ahead_commits_out.splitlines()
        if len(p := line.split("	", 2)) == 3
    ]

    _, behind_commits_out, _ = run_cmd(
        ["git", "log", "HEAD..origin/main", "--pretty=%h	%ci	%s", "-n", "20"], cwd=REPO_ROOT
    )
    behind_commits = [
        {"sha": p[0], "date": p[1], "subject": p[2]}
        for line in behind_commits_out.splitlines()
        if len(p := line.split("	", 2)) == 3
    ]

    _, tags_out, _ = run_cmd(["git", "tag", "--sort=-creatordate"], cwd=REPO_ROOT)
    recent_tags = [t.strip() for t in tags_out.splitlines()[:8] if t.strip()]

    _, stash_out, _ = run_cmd(["git", "stash", "list"], cwd=REPO_ROOT)
    stashes = [s for s in stash_out.splitlines() if s.strip()]

    # Raw porcelain status vs HEAD
    _, status_out, _ = run_cmd(["git", "status", "--porcelain=v1"], cwd=REPO_ROOT)
    staged: list[dict[str, str]] = []
    unstaged: list[dict[str, str]] = []
    untracked: list[str] = []
    for line in status_out.splitlines():
        if len(line) < 4:
            continue
        x, y, path = line[0], line[1], line[3:]
        if x == "?" and y == "?":
            untracked.append(path)
        else:
            if x != " ":
                staged.append({"status": x, "path": path})
            if y != " ":
                unstaged.append({"status": y, "path": path})

    # Compare untracked files against origin/main tree
    _, origin_tree_out, _ = run_cmd(["git", "ls-tree", "-r", "--name-only", "origin/main"], cwd=REPO_ROOT)
    origin_files = set(origin_tree_out.splitlines())

    untracked_in_origin: list[str] = []
    untracked_local_only: list[str] = []
    for rel in sorted(untracked):
        if rel in origin_files:
            untracked_in_origin.append(rel)
        else:
            untracked_local_only.append(rel)

    # Actual diff of tracked files in working tree against origin/main
    # Note: files deleted only because they are untracked locally (present in origin/main and present on disk)
    # show up as deleted in `git diff origin/main` because git index doesn't track them!
    # So we inspect `git diff --numstat origin/main` and filter out paths that actually exist on disk as untracked
    # (comparing their bytes against origin/main separately).
    _, diff_origin_out, _ = run_cmd(["git", "diff", "--numstat", "origin/main"], cwd=REPO_ROOT)
    raw_origin_diff = parse_numstat(diff_origin_out)

    untracked_set = set(untracked)
    true_modified_vs_origin: list[dict[str, Any]] = []
    true_deleted_vs_origin: list[dict[str, Any]] = []
    untracked_modified_vs_origin: list[str] = []

    for row in raw_origin_diff:
        rel = row["path"]
        full = REPO_ROOT / rel
        if rel in untracked_set:
            # Exists on disk AND on origin/main, just untracked in local HEAD's index.
            # Check whether bytes actually differ from origin/main.
            rc_show, blob_out, _ = run_cmd(["git", "show", f"origin/main:{rel}"], cwd=REPO_ROOT)
            try:
                disk_text = full.read_text(encoding="utf-8", errors="replace")
            except OSError:
                disk_text = None
            if rc_show == 0 and disk_text is not None and disk_text != blob_out:
                untracked_modified_vs_origin.append(rel)
            continue

        if not full.exists():
            true_deleted_vs_origin.append(row)
        else:
            true_modified_vs_origin.append(row)

    # Sort modified by total churn descending
    true_modified_vs_origin.sort(
        key=lambda r: (r["added"] or 0) + (r["deleted"] or 0),
        reverse=True,
    )

    return {
        "branch": branch,
        "head": {"sha": head_sha.strip(), "subject": head_subj.strip()},
        "origin_main": {"sha": origin_sha.strip(), "subject": origin_subj.strip()},
        "ahead": ahead,
        "behind": behind,
        "ahead_commits": ahead_commits,
        "behind_commits": behind_commits,
        "recent_tags": recent_tags,
        "stash_count": len(stashes),
        "raw_vs_head": {
            "staged_count": len(staged),
            "unstaged_count": len(unstaged),
            "untracked_count": len(untracked),
            "staged": staged,
            "unstaged": unstaged,
            "untracked": sorted(untracked),
        },
        "truth_vs_origin_main": {
            "local_only_new_files": untracked_local_only,
            "already_on_origin_untracked": untracked_in_origin,
            "already_on_origin_but_edited": untracked_modified_vs_origin,
            "modified_files": true_modified_vs_origin,
            "deleted_files": true_deleted_vs_origin,
        },
    }


def build_alerts(
    processes: dict[str, Any],
    bundles: list[dict[str, Any]],
    git_info: dict[str, Any],
    sources: dict[str, Any],
    restarts_paused: bool,
) -> list[dict[str, str]]:
    alerts: list[dict[str, str]] = []

    gui_count = len(processes["gui_apps"])
    if gui_count > 1:
        alerts.append(
            {
                "level": "warn",
                "title": f"{gui_count} ThoughtStream GUI apps running simultaneously",
                "detail": "Multiple builds are open at once: "
                + ", ".join(f"{Path(g['bundle_path']).name} (PID {g['pid']})" for g in processes["gui_apps"] if g["bundle_path"]),
            }
        )
    elif gui_count == 0:
        alerts.append(
            {
                "level": "info",
                "title": "No ThoughtStream GUI app is currently running",
                "detail": "Only built bundles and repository state are shown below.",
            }
        )

    orphans = [h for h in processes["helpers"] if h.get("orphaned")]
    if orphans:
        alerts.append(
            {
                "level": "danger",
                "title": f"{len(orphans)} orphaned background helper process(es)",
                "detail": "Helpers still alive whose parent app is closed: "
                + ", ".join(f"{h['binary_name']} (PID {h['pid']})" for h in orphans),
            }
        )

    live_bundles = [b for b in bundles if b["live_gui_pids"]]
    newest_src_ts = sources.get("newest_mtime_ts")
    if live_bundles and newest_src_ts:
        newest_live = max(live_bundles, key=lambda b: b["binary_mtime_ts"] or 0)
        if newest_live["stale_vs_sources"]:
            newer_files = [
                f["path"]
                for f in sources["recent_files"]
                if newest_live["binary_mtime_ts"] and f["mtime_ts"] > newest_live["binary_mtime_ts"]
            ]
            alerts.append(
                {
                    "level": "warn",
                    "title": f"Newest running app ({newest_live['name']}) is behind {len(newer_files)} edited file(s)",
                    "detail": "Edited after build: " + ", ".join(newer_files[:6]) + (" …" if len(newer_files) > 6 else ""),
                }
            )

    if git_info["behind"] > 0:
        already_pushed = len(git_info["truth_vs_origin_main"]["already_on_origin_untracked"])
        alerts.append(
            {
                "level": "warn",
                "title": f"Local main is {git_info['behind']} commit(s) behind origin/main (ahead {git_info['ahead']})",
                "detail": f"This inflates git status: {already_pushed} of your {git_info['raw_vs_head']['untracked_count']} untracked files are already merged on origin/main.",
            }
        )

    if restarts_paused:
        alerts.append(
            {
                "level": "info",
                "title": "Automatic app restarts are paused",
                "detail": "~/Library/Caches/UnfoldNative/restarts-paused is active per AGENTS.md.",
            }
        )

    return alerts


def collect_snapshot() -> dict[str, Any]:
    now = time.time()
    sources = collect_recent_source_files(limit=25)
    processes = collect_processes()
    bundles, dormant_backup_count = collect_bundles(processes, sources.get("newest_mtime_ts"))
    git_info = collect_git_state()
    restarts_paused = (HOME / "Library/Caches/UnfoldNative/restarts-paused").exists()

    # Flag which recent files are newer than the newest build on disk
    newest_build_ts = max((b["binary_mtime_ts"] or 0 for b in bundles), default=0)
    newest_live_ts = max((b["binary_mtime_ts"] or 0 for b in bundles if b["live_gui_pids"]), default=0)
    for f in sources["recent_files"]:
        f["newer_than_latest_build"] = bool(newest_build_ts and f["mtime_ts"] > newest_build_ts)
        f["newer_than_latest_live"] = bool(newest_live_ts and f["mtime_ts"] > newest_live_ts)

    alerts = build_alerts(processes, bundles, git_info, sources, restarts_paused)

    return {
        "generated_at_ts": now,
        "generated_at_iso": iso_from_ts(now),
        "repo_root": str(REPO_ROOT),
        "restarts_paused": restarts_paused,
        "dormant_backup_count": dormant_backup_count,
        "alerts": alerts,
        "processes": processes,
        "bundles": bundles,
        "sources": sources,
        "git": git_info,
    }


class DashboardHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format: str, *args: Any) -> None:
        # Keep stdout clean
        pass

    def _send_bytes(self, status: int, content_type: str, payload: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path in {"/", "/index.html"}:
            html_path = DASHBOARD_DIR / "index.html"
            if not html_path.is_file():
                self._send_bytes(404, "text/plain; charset=utf-8", b"index.html not found")
                return
            self._send_bytes(200, "text/html; charset=utf-8", html_path.read_bytes())
            return

        if parsed.path == "/api/status":
            try:
                data = collect_snapshot()
                payload = json.dumps(data).encode("utf-8")
                self._send_bytes(200, "application/json; charset=utf-8", payload)
            except Exception as exc:
                err = json.dumps({"error": str(exc)}).encode("utf-8")
                self._send_bytes(500, "application/json; charset=utf-8", err)
            return

        self._send_bytes(404, "text/plain; charset=utf-8", b"Not found")


class ReusableTCPServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--snapshot", action="store_true", help="Print JSON snapshot once and exit")
    args = parser.parse_args()

    if args.snapshot:
        print(json.dumps(collect_snapshot(), indent=2))
        return 0

    port = args.port
    server: ReusableTCPServer | None = None
    for candidate in range(port, port + 20):
        try:
            server = ReusableTCPServer((args.host, candidate), DashboardHandler)
            port = candidate
            break
        except OSError:
            continue

    if server is None:
        print(f"Could not bind any port in range {args.port}..{args.port + 19}", file=sys.stderr)
        return 1

    url = f"http://{args.host}:{port}"
    print(f"ThoughtStream Status Dashboard listening on {url}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
