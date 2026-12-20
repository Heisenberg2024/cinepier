#!/usr/bin/env python3
"""Exercise the actual SwiftUI player window on a visible external 5K display.

Run sequentially with other graphics tests. One ACT record per published
window, with durations in ms except t, media, sec, seen and flowSec (s).
"""
import argparse
from contextlib import contextmanager
from http.server import ThreadingHTTPServer
import math
import os
import statistics
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import threading
import uuid

SCRIPT = Path(__file__).resolve().parent
ROOT = SCRIPT.parent
NAME = "CinePier"


def check(rows, duration, *, hidden=False):
    if not rows or not all(float(rows[-1][k]) >= duration for k in ("t", "media", "seen")):
        raise ValueError("Incomplete wall, media or sampled time")
    if hidden or any(r["visible"] != "true" or r["external"] != "true" for r in rows):
        raise ValueError("Keep the test window visible on the external display")
    if any(r["source"] != "3840x2160" for r in rows):
        raise ValueError("Expected 4K input")
    if any(int(r[k]) != 0 for r in rows for k in ("errors", "uploadBytes", "poolDrops", "failed")):
        raise ValueError("GPU or optical-flow failure, fallback upload or surface allocation stall")
    rates = {int(row["hz"]) for row in rows}
    if len(rates) != 1 or min(rates) < 60:
        raise ValueError("The 4K60 window study needs a stable refresh rate of at least 60 Hz")
    # A draw interval can disappear while the window is hidden. A later
    # sample must not fill the missing seconds in a continuous study.
    previous = {}
    offsets = {}
    elapsed = 0.0
    for row in rows:
        duration_sec = float(row["sec"])
        elapsed += duration_sec
        if not (duration_sec > 0 and math.isfinite(elapsed) and
                math.isclose(elapsed, float(row["seen"]), abs_tol=1e-5)):
            raise ValueError("Incomplete sample sequence")
        for key, tolerance in (("sample", 1e-5), ("t", 0.25), ("media", 0.25)):
            value = float(row[key])
            if not math.isfinite(value) or value < previous.get(key, 0):
                raise ValueError(f"Invalid or decreasing {key} clock")
            baseline = offsets.setdefault(key, value - elapsed)
            if abs(value - elapsed - baseline) > tolerance:
                raise ValueError(f"Discontinuous {key} clock")
            previous[key] = value
        if min(int(row[k]) for k in ("present", "real", "generated")) < 0:
            raise ValueError("Negative count")
    sync = [abs(float(r["av"])) for r in rows if r["av"] != "N/A"]
    if not sync or any(not math.isfinite(x) or x >= 100 for x in sync):
        raise ValueError("Missing mpv A/V clock samples or drift of at least 100 ms")
    if duration >= 600:
        def median(start, end):
            return statistics.median(int(r["physical"]) for r in rows if start < float(r["seen"]) <= end)
        delta = median(elapsed - 180, elapsed) - median(120, 300)
        print(f"MEMORY warmToEndMiB={delta}")
        if delta >= 128:
            raise ValueError("Investigate post-warmup physical footprint growth")
    if any(int(r["real"]) + int(r["generated"]) > int(r["present"]) for r in rows):
        raise ValueError("Invalid presentation counts")
    seconds = sum(float(r["sec"]) for r in rows)
    real, generated, presented = (sum(int(r[k]) for r in rows) / seconds
                                  for k in ("real", "generated", "present"))
    print(f"WINDOW seconds={seconds:.3f} realFPS={real:.3f} generatedFPS={generated:.3f} "
          f"repeatFPS={presented - real - generated:.3f}")
    if real <= 54 or (min(rates) >= 120 and generated <= 50):
        raise ValueError("4K60 presentation rate below the player-window test threshold")


def check_transition(mode, event, close):
    if not close or any(close.get(k) != "true" for k in ("empty", "released")):
        raise ValueError("The last frame or playback state survived close")
    if not mode:
        return
    if not event or event.get("mode") != mode or any(
            event.get(k) != "true" for k in ("newSurface", "sameLoad", "resumed")):
        raise ValueError("No fresh presentation from the same load after interruption")
    slept = float(event["slept"])
    if mode == "wake" and not (math.isfinite(slept) and slept > 0.5):
        raise ValueError("No measured system sleep interval")


def launch_environment(env, packaged):
    if not packaged:
        return env
    # The verified app has to stand on its own. Keep only system search
    # paths and ask the test copy to identify its actual libmpv image.
    result = {k: v for k, v in env.items() if k != "SRV_PLAYBACK_PREFIX" and not k.startswith("DYLD_")}
    result.update(PATH="/usr/bin:/bin", SRV_STUDY_PACKAGED="1")
    return result


def build(temp, env, packaged):
    # All edits and signing stay inside the disposable copy. No benchmark
    # arguments or automatic media loads are present in the shipping app.
    for name in ("Package.swift", "Info.plist", "make-app.sh", "AppIcon.png"):
        shutil.copyfile(ROOT / name, temp / name)
    scripts = temp / "script"
    scripts.mkdir()
    shutil.copyfile(SCRIPT / "package-resources.sh", scripts / "package-resources.sh")
    for folder in ("Sources", "Tests"):
        shutil.copytree(ROOT / folder, temp / folder)
    sources = temp / "Sources" / NAME
    shutil.copyfile(SCRIPT / "ScreenPlaybackStudy.swift", sources / "ScreenPlaybackStudy.swift")
    shutil.copyfile(temp / "Tests" / (NAME + "Tests") / "PlaybackMemory.swift", sources / "PlaybackMemory.swift")
    app = sources / (NAME + "App.swift")
    code = app.read_text()
    anchor = "NSApplication.shared.activate(ignoringOtherApps: true)"
    if code.count(anchor) != 1:
        raise RuntimeError("Check the app startup hook before running the study")
    launch = anchor
    if env.get("SRV_STUDY_SPACES") == "1":
        # Avoid taking focus from (or switching away from) another
        # application's fullscreen Space. The test window floats there.
        code = code.replace("setActivationPolicy(.regular)", "setActivationPolicy(.accessory)")
        launch = ""
    app.write_text(code.replace(anchor, launch + """
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                ScreenPlaybackStudy.startOnExternalScreen(Self.sharedViewModel)
            }"""))
    if packaged:
        for name in ("LICENSE", "THIRD_PARTY_NOTICES.md", "make-dist.sh"):
            shutil.copyfile(ROOT / name, temp / name)
        for name in ("bundle-libraries.py", "macho.py", "prepare_runtime.py", "verify_dist.py"):
            shutil.copyfile(SCRIPT / name, scripts / name)
        command = ["bash", "make-dist.sh"]
        bundle = temp / "dist" / (NAME + ".app")
    else:
        command = ["bash", "make-app.sh", "-c", "release"]
        bundle = temp / (NAME + "-build") / (NAME + ".app")
    subprocess.run(command, cwd=temp, env=env, check=True, stdout=sys.stderr)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "local.srv.visible." + str(uuid.uuid4()), bundle / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", bundle], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
    binary = bundle / "Contents/MacOS" / NAME
    prefix = env.get("SRV_PLAYBACK_PREFIX")
    if prefix and not packaged:
        commands = subprocess.check_output(["otool", "-l", binary], text=True)
        if f"path {prefix}/Frameworks (offset " not in commands:
            raise RuntimeError("Test binary did not link the selected playback runtime")
    return binary


@contextmanager
def media_server(enabled, temp, handler):
    """Expose only the generated silent clip, never the temporary build tree."""
    if not enabled:
        yield None
        return

    class Clip(handler):
        def serve(self, send_body):
            if self.path != "/continuous.mp4":
                return self.send_error(404)
            super().serve(send_body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Clip) as server:
        server.directory = temp
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield server.server_port
        finally:
            server.shutdown()
            worker.join()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("seconds", type=int, help="12 to 1800 seconds. Allow 8 GiB for 30 minutes.")
    parser.add_argument("--packaged", action="store_true",
                        help="Run the distribution build in the disposable copy and check its linked libmpv")
    parser.add_argument("--hud", action="store_true", help="Show the performance HUD throughout playback")
    parser.add_argument("--http", action="store_true", help="Stream the clip from a private loopback HTTP server")
    parser.add_argument("--across-spaces", action="store_true",
                        help="Keep the study window visible across Spaces, with mouse clicks passing through")
    transition = parser.add_mutually_exclusive_group()
    transition.add_argument("--wake", action="store_true",
                            help="After READY, manually sleep, wake and unlock the Mac within 10 minutes")
    transition.add_argument("--restore", action="store_true",
                            help="Minimize and restore only the disposable test window")
    options = parser.parse_args()
    mode = "wake" if options.wake else "restore" if options.restore else None
    allowance = 600 if options.wake else 12 if options.restore else 0
    duration = options.seconds
    if not 12 <= duration <= 1800:
        parser.error("Choose a duration from 12 through 1800 seconds")
    support = runpy.run_path(str(SCRIPT / "test-network.py"))
    support["select_playback_tools"]()
    with tempfile.TemporaryDirectory(prefix="srv-window-") as folder:
        temp = Path(folder).resolve()
        env = {k: v for k, v in os.environ.items() if not k.startswith("SRV_") or k == "SRV_PLAYBACK_PREFIX"}
        env.update(TMPDIR=str(temp) + "/", SRV_BUILD_ONLY="1", SRV_LOOP_TIME=str(duration),
                   SRV_LOCAL_SAMPLE=str(temp / "continuous.mp4"))
        # The same moving 4K60 pattern and silent AAC as --motion-soak.
        support["fixtures"](temp, soak=duration + 30 + allowance, auto_height=2160, auto_rate=60)
        if mode:
            env["SRV_TRANSITION"] = mode
        if options.across_spaces:
            env["SRV_STUDY_SPACES"] = "1"
        if options.hud:
            env["SRV_WINDOW_HUD"] = "1"
        binary = build(temp, env, options.packaged)
        args = [binary, "-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        rows = []
        finished = False
        bundled = False
        hidden = False
        event = close = None
        with media_server(options.http, temp, support["Handler"]) as port:
            if port:
                env["SRV_LOOP_PORT"] = str(port)
            with subprocess.Popen(args, env=launch_environment(env, options.packaged), cwd=temp,
                                  stdout=subprocess.PIPE, text=True) as app:
                # A stalled main thread cannot honor the in-app watchdog.
                timeout = threading.Timer(duration + allowance + 60, app.kill)
                timeout.start()
                try:
                    for line in app.stdout:
                        if line.startswith("RUNTIME bundled=true "):
                            bundled = True
                        if line.startswith(("RUNTIME ", "ACT ", "VIS ", "ALLOC ", "READY ", "POWER ", "RESUME ",
                                            "CLOSE ", "FINISHED ", "FAILED ")):
                            print(line, end="", flush=True)
                        if line.startswith(("RESUME ", "CLOSE ")):
                            record = dict(item.split("=", 1) for item in line.split()[1:])
                            if line.startswith("RESUME "):
                                event = record
                            else:
                                close = record
                        # Exclude the requested transition before the first
                        # measured sample and ignore visibility after close.
                        if rows and close is None and line.startswith("VIS ") and "visible=false" in line:
                            hidden = True
                        if line.startswith("ACT "):
                            rows.append(dict(item.split("=", 1) for item in line.split()[1:]))
                        if line.startswith("FINISHED "):
                            finished = True
                    if app.wait() != 0 or not finished:
                        raise RuntimeError("The study exited before completion")
                finally:
                    timeout.cancel()
                    if app.poll() is None:
                        app.kill()
        if options.packaged and not bundled:
            raise ValueError("A packaged study must confirm the loaded libmpv image")
        expected = "http" if options.http else "local"
        if any(row["sourceType"] != expected or row["hud"] != str(options.hud).lower() for row in rows):
            raise ValueError("Unexpected media source or HUD state")
        check_transition(mode, event, close)
        check(rows, duration, hidden=hidden)


if __name__ == "__main__":
    main()
