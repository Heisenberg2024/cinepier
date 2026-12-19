#!/usr/bin/env python3
"""Exercise the actual SwiftUI player window on a visible external 5K display.

Run sequentially with other graphics tests. One ACT record per published
window, with durations in ms except t, media, sec, seen and flowSec (s).
"""
import argparse
from contextlib import contextmanager
from http.server import ThreadingHTTPServer
import os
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
NAME = "SuperResVideoPlayer"


def check(rows, duration):
    if not rows or not all(float(rows[-1][k]) >= duration for k in ("t", "media", "seen")):
        raise ValueError("Incomplete wall, media or sampled time")
    if any(r["visible"] != "true" or r["external"] != "true" for r in rows):
        raise ValueError("Keep the test window visible on the external display")
    if any(r["source"] != "3840x2160" for r in rows):
        raise ValueError("Expected 4K input")
    if any(int(r[k]) != 0 for r in rows for k in ("errors", "uploadBytes", "poolDrops")):
        raise ValueError("GPU failure, fallback upload or surface allocation stall")
    if any(int(r["real"]) + int(r["generated"]) > int(r["present"]) for r in rows):
        raise ValueError("Invalid presentation counts")
    seconds = sum(float(r["sec"]) for r in rows)
    real, generated, presented = (sum(int(r[k]) for r in rows) / seconds
                                  for k in ("real", "generated", "present"))
    print(f"WINDOW seconds={seconds:.3f} realFPS={real:.3f} generatedFPS={generated:.3f} "
          f"repeatFPS={presented - real - generated:.3f}")
    hz = min(int(r["hz"]) for r in rows)
    if (hz >= 60 and real <= 54) or (hz >= 120 and generated <= 50):
        raise ValueError("4K60 presentation rate below the player-window test threshold")


def build(temp, env):
    # All edits and signing stay inside the disposable copy. No benchmark
    # arguments or automatic media loads are present in the shipping app.
    for name in ("Package.swift", "Info.plist", "make-app.sh", "AppIcon.png"):
        shutil.copyfile(ROOT / name, temp / name)
    for folder in ("Sources", "Tests"):
        shutil.copytree(ROOT / folder, temp / folder)
    sources = temp / "Sources" / NAME
    shutil.copyfile(SCRIPT / "ScreenPlaybackStudy.swift", sources / "ScreenPlaybackStudy.swift")
    app = sources / (NAME + "App.swift")
    code = app.read_text()
    anchor = "NSApplication.shared.activate(ignoringOtherApps: true)"
    if code.count(anchor) != 1:
        raise RuntimeError("Check the app startup hook before running the study")
    app.write_text(code.replace(anchor, anchor + """
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                ScreenPlaybackStudy.startOnExternalScreen(Self.sharedViewModel)
            }"""))
    bundle = temp / (NAME + "-build") / (NAME + ".app")
    subprocess.run(["bash", "make-app.sh", "-c", "release"], cwd=temp, env=env, check=True,
                   stdout=sys.stderr)
    subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string",
                    "local.srv.visible." + str(uuid.uuid4()), bundle / "Contents/Info.plist"], check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", bundle], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
    return bundle / "Contents/MacOS" / NAME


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
    parser.add_argument("--hud", action="store_true", help="Show the performance HUD throughout playback")
    parser.add_argument("--http", action="store_true", help="Stream the clip from a private loopback HTTP server")
    parser.add_argument("--across-spaces", action="store_true",
                        help="Keep the study window visible across Spaces, with mouse clicks passing through")
    options = parser.parse_args()
    duration = options.seconds
    if not 12 <= duration <= 1800:
        parser.error("Choose a duration from 12 through 1800 seconds")
    with tempfile.TemporaryDirectory(prefix="srv-window-") as folder:
        temp = Path(folder).resolve()
        env = {k: v for k, v in os.environ.items() if not k.startswith("SRV_")}
        env.update(TMPDIR=str(temp) + "/", SRV_BUILD_ONLY="1", SRV_LOOP_TIME=str(duration),
                   SRV_LOCAL_SAMPLE=str(temp / "continuous.mp4"))
        binary = build(temp, env)
        # The same moving 4K60 pattern and silent AAC as --motion-soak.
        support = runpy.run_path(str(SCRIPT / "test-network.py"))
        support["fixtures"](temp, soak=duration + 30, auto_height=2160, auto_rate=60)
        if options.across_spaces:
            env["SRV_STUDY_SPACES"] = "1"
        if options.hud:
            env["SRV_WINDOW_HUD"] = "1"
        args = [binary, "-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        rows = []
        finished = False
        with media_server(options.http, temp, support["Handler"]) as port:
            if port:
                env["SRV_LOOP_PORT"] = str(port)
            with subprocess.Popen(args, env=env, cwd=temp, stdout=subprocess.PIPE, text=True) as app:
                # A stalled main thread cannot honor the in-app watchdog.
                timeout = threading.Timer(duration + 60, app.kill)
                timeout.start()
                try:
                    for line in app.stdout:
                        if line.startswith(("ACT ", "VIS ", "FINISHED ", "FAILED ")):
                            print(line, end="", flush=True)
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
        expected = "http" if options.http else "local"
        if any(row["sourceType"] != expected or row["hud"] != str(options.hud).lower() for row in rows):
            raise ValueError("Unexpected media source or HUD state")
        check(rows, duration)


if __name__ == "__main__":
    main()
