#!/usr/bin/env python3
"""Build and sign ThoughtStream WORKING, then stage it or install and optionally open it."""
import argparse
import datetime
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent

BLUE_ICON_SWIFT = r"""import AppKit
import Foundation
let root = CommandLine.arguments[1]
let dir = URL(fileURLWithPath: root).appendingPathComponent("ThoughtStream.iconset")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let image = NSImage(size: NSSize(width: pixels, height: pixels))
        image.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: pixels, height: pixels)
        let s = CGFloat(pixels) / 1024
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 45*s, dy: 45*s), xRadius: 205*s, yRadius: 205*s)
        NSGradient(starting: NSColor(red: 0.08, green: 0.56, blue: 0.96, alpha: 1),
                   ending: NSColor(red: 0.04, green: 0.24, blue: 0.58, alpha: 1))!.draw(in: shape, angle: -75)
        for (i, width) in [560.0, 420.0, 280.0].enumerated() {
            let row = NSRect(x: 232*s, y: CGFloat(652-i*166)*s, width: width*s, height: 76*s)
            NSColor.white.withAlphaComponent(CGFloat(1.0 - Double(i)*0.18)).setFill()
            NSBezierPath(roundedRect: row, xRadius: 38*s, yRadius: 38*s).fill()
        }
        image.unlockFocus()
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        let data = rep.representation(using: .png, properties: [:])!
        try data.write(to: dir.appendingPathComponent("icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"))
    }
}
"""


def run(*args, capture=False, cwd=None, env=None):
    return subprocess.run(
        [str(a) for a in args],
        check=True,
        text=True,
        capture_output=capture,
        cwd=cwd,
        env=env,
    )


def working_pids() -> list[int]:
    listing = run("/bin/ps", "-axo", "pid=,comm=", capture=True).stdout
    return [
        int(line.strip().split(None, 1)[0])
        for line in listing.splitlines()
        if line.rstrip().endswith("/ThoughtStream WORKING.app/Contents/MacOS/ThoughtStreamWorking")
    ]


def quit_running_working(destination: Path):
    pids = working_pids()
    if not pids:
        return
    for pid in pids:
        subprocess.run(
            [
                "/usr/bin/osascript", "-l", "JavaScript", "-e",
                f"ObjC.import('AppKit'); const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier({pid}); if (app && !app.isNil()) {{ void app.terminate; }}",
            ],
            check=False,
        )
    deadline = time.monotonic() + 10
    while working_pids() and time.monotonic() < deadline:
        time.sleep(0.2)
    if working_pids():
        raise RuntimeError(f"Existing {destination.name} did not quit cleanly.")


def resolve_signing_identity(source_app: Path) -> str:
    explicit = os.environ.get("THOUGHTSTREAM_SIGNING_IDENTITY", "").strip()
    if explicit:
        return explicit
    probe = subprocess.run(
        ["/usr/bin/codesign", "-d", "--verbose=4", str(source_app)],
        capture_output=True,
        text=True,
    )
    if probe.returncode == 0:
        for line in probe.stderr.splitlines():
            if line.startswith("Authority=Developer ID Application:") or line.startswith("Authority=Apple Development:"):
                return line.removeprefix("Authority=").strip()
    identities = run("/usr/bin/security", "find-identity", "-v", "-p", "codesigning", capture=True).stdout
    match = re.search(r'^\s*\d+\)\s+([A-F0-9]+)\s+"Developer ID Application:', identities, re.M)
    if not match:
        match = re.search(r'^\s*\d+\)\s+([A-F0-9]+)\s+"Apple Development:', identities, re.M)
    return match.group(1) if match else "-"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reuse-build", action="store_true",
                        help="Reuse the already built ~/Library/Caches/UnfoldNative/Build/ThoughtStream.app")
    parser.add_argument("--source-app", type=Path,
                        help="Use this assembled .app instead of building or reading the shared build cache")
    parser.add_argument("--output-app", type=Path,
                        help="Prepare a new .app at this path outside Applications; never install, quit, or open an app")
    parser.add_argument("--no-open", action="store_true",
                        help="Install ~/Applications/ThoughtStream WORKING.app without launching it")
    args = parser.parse_args()

    if args.source_app and args.reuse_build:
        parser.error("--source-app and --reuse-build cannot be combined")
    source_app = (args.source_app or Path.home() / "Library/Caches/UnfoldNative/Build/ThoughtStream.app").expanduser().resolve()
    prepare_only = args.output_app is not None
    destination = (args.output_app.expanduser().resolve() if prepare_only
                   else Path.home() / "Applications/ThoughtStream WORKING.app")
    if prepare_only:
        if destination.suffix.lower() != ".app":
            parser.error("--output-app must name a .app bundle")
        if any(parent.name.lower() == "applications" for parent in destination.parents):
            parser.error("--output-app must be outside Applications directories")
        if destination == source_app or source_app in destination.parents:
            parser.error("--output-app must be different from and outside the source app")
        if destination.exists() or args.output_app.expanduser().is_symlink():
            parser.error("--output-app must not already exist")
    if args.source_app and (source_app.suffix.lower() != ".app" or not source_app.is_dir()):
        parser.error("--source-app must be an existing .app bundle")

    if not args.source_app and not args.reuse_build:
        run("/bin/bash", ROOT / "Build-and-Open.command", "--no-open", cwd=ROOT)

    if not source_app.exists():
        raise SystemExit(f"Expected built app at {source_app}")

    destination.parent.mkdir(parents=True, exist_ok=True)
    identity = resolve_signing_identity(source_app)

    with tempfile.TemporaryDirectory(prefix="thoughtstream-working-") as tmp:
        tmp_path = Path(tmp)
        icon_script = tmp_path / "MakeBlueIcon.swift"
        icon_script.write_text(BLUE_ICON_SWIFT)
        run("/usr/bin/swift", icon_script, tmp_path)
        blue_icns = tmp_path / "ThoughtStream.icns"
        run("/usr/bin/iconutil", "-c", "icns", tmp_path / "ThoughtStream.iconset", "-o", blue_icns)

        stage = tmp_path / "ThoughtStream WORKING.app"
        run("/usr/bin/ditto", "--norsrc", "--noextattr", source_app, stage)
        shutil.copyfile(blue_icns, stage / "Contents/Resources/ThoughtStream.icns")
        (stage / "Contents/MacOS/ThoughtStream").rename(stage / "Contents/MacOS/ThoughtStreamWorking")

        plist_path = stage / "Contents/Info.plist"
        with plist_path.open("rb") as f:
            info = plistlib.load(f)
        info["CFBundleName"] = "ThoughtStream WORKING"
        info["CFBundleDisplayName"] = "ThoughtStream WORKING"
        info["CFBundleIdentifier"] = "app.unfold.native.working"
        info["CFBundleExecutable"] = "ThoughtStreamWorking"
        info["CFBundleIconFile"] = "ThoughtStream"
        info["SUEnableAutomaticChecks"] = False
        with plist_path.open("wb") as f:
            plistlib.dump(info, f)

        for rel in [
            "Contents/Resources/ThoughtStream_ThoughtStream.bundle/Tools/ruff-arm64",
            "Contents/Resources/ThoughtStream_ThoughtStream.bundle/Tools/ruff-x86_64",
            "Contents/Resources/CodeAnalysis/node",
        ]:
            tool = stage / rel
            if tool.exists():
                tool.chmod(0o755)
                run("/usr/bin/codesign", "--force", "--sign", "-", tool)

        run("/usr/bin/codesign", "--force", "--deep", "--sign", identity, stage)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", stage)

        stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f")
        install_stage = destination.parent / f".ThoughtStream-WORKING-install-{stamp}.app"
        backup = destination.parent / f".ThoughtStream-WORKING-previous-{stamp}.app"
        try:
            run("/usr/bin/ditto", "--norsrc", "--noextattr", stage, install_stage)
            run("/usr/bin/xattr", "-cr", install_stage)
            run("/usr/bin/codesign", "--verify", "--deep", "--strict", install_stage)
            if not prepare_only and not args.no_open:
                quit_running_working(destination)
            if destination.exists():
                if prepare_only:
                    raise FileExistsError(f"Output app appeared during preparation: {destination}")
                destination.rename(backup)
            install_stage.rename(destination)
        except Exception:
            if not destination.exists() and backup.exists():
                backup.rename(destination)
            shutil.rmtree(install_stage, ignore_errors=True)
            raise

    sig = subprocess.run(["/usr/bin/codesign", "-d", "--verbose=4", str(destination)],
                         capture_output=True, text=True)
    for line in sig.stderr.splitlines():
        if line.startswith(("Identifier=", "CDHash=", "Timestamp=", "Authority=", "Signature=")):
            print(line, flush=True)

    print(f"{'Prepared' if prepare_only else 'Installed'} {destination}", flush=True)
    if not prepare_only and not args.no_open:
        clean_env = {
            k: v for k, v in os.environ.items()
            if k != "CLAUDECODE" and k != "GEMINI_CLI" and not k.startswith("GEMINI_CLI_")
        }
        run("/usr/bin/open", "-n", destination, env=clean_env)
        print(f"Opened {destination}", flush=True)


if __name__ == "__main__":
    main()
