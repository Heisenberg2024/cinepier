#!/usr/bin/env python3
"""Use loopback and synthetic media. Audio markers require the null output."""
import os
import re
import shutil
import socket
import socketserver
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]


PROFILES = [(720, 24), (1080, 24), (1080, 30), (1080, 60), (1440, 30), (1440, 60),
            (2160, 24), (2160, 30), (2160, 60)]


def select_playback_tools():
    prefix = os.environ.get("SRV_PLAYBACK_PREFIX")
    if not prefix:
        return
    helpers = Path(prefix) / "Helpers"
    if not helpers.is_absolute() or not all((helpers / name).is_file() and os.access(helpers / name, os.X_OK)
                                             for name in ("ffmpeg", "ffprobe")):
        raise SystemExit("Invalid playback toolchain in SRV_PLAYBACK_PREFIX")
    os.environ["PATH"] = str(helpers) + os.pathsep + os.environ["PATH"]


def color_fixtures(directory):
    """Known nonlinear RGB, encoded as lossless 10-bit HEVC. Never use the
    older transfer-tag-only samples to infer pixel values. Keep bright bars
    confined to a small strip for the opt-in real-display test."""
    colors = [(v, v, v) for v in (0, .25, .5, .75, 1)]
    colors += [(.75, .25, .25), (.25, .75, .25), (.25, .25, .75)]
    profiles = [
        ("pq-limited", "smpte2084", "bt2020", "tv"),
        ("pq-full", "smpte2084", "bt2020", "pc"),
        ("hlg-limited", "arib-std-b67", "bt2020", "tv"),
        ("hlg-full", "arib-std-b67", "bt2020", "pc"),
        ("wide-sdr", "bt709", "bt2020", "tv"),
        ("display-p3", "iec61966-2-1", "smpte432", "tv"),
        ("bt709", "bt709", "bt709", "tv"),
    ]
    for tag, transfer, primaries, levels in profiles:
        kr, kb = (.2627, .0593) if primaries == "bt2020" else (.2126, .0722)
        matrix = "bt2020nc" if primaries == "bt2020" else "bt709"
        bars = []
        for r, g, b in colors:
            y = kr * r + (1 - kr - kb) * g + kb * b
            cb = (b - y) / (2 * (1 - kb))
            cr = (r - y) / (2 * (1 - kr))
            chroma = 896 if levels == "tv" else 1023
            bars.append((round(64 + y * 876 if levels == "tv" else y * 1023),
                         round(512 + chroma * cb), round(512 + chroma * cr)))
        raw = b""
        for index, scale in enumerate((1, 2, 2)):
            band = b"".join(struct.pack("<H", p[index]) * (80 // scale) for p in bars)
            black = struct.pack("<H", bars[0][index]) * (640 // scale) * (160 // scale)
            raw += black + band * (40 // scale) + black
        # A small luma code outside the bars identifies the actual image
        # independently of potentially late video-params notifications.
        marker = {"bt709": 0.05, "pq-limited": 0.15, "hlg-limited": 0.20, "hlg-full": 0.25}.get(tag, 0)
        if marker:
            code = round(64 + 876 * marker if levels == "tv" else 1023 * marker)
            pixels = bytearray(raw)
            for row in range(16):
                pixels[row * 1280:row * 1280 + 32] = struct.pack("<H", code) * 16
            raw = bytes(pixels)
        params = f"setparams=range={levels}:color_trc={transfer}:color_primaries={primaries}:colorspace={matrix}"
        path = tag + ".mp4"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", "yuv420p10le",
                        "-video_size", "640x360", "-framerate", "24", "-i", "-",
                        "-vf", "tpad=stop_mode=clone:stop=71," + params,
                        "-c:v", "libx265", "-preset", "ultrafast", "-tag:v", "hvc1",
                        "-x265-params", "lossless=1:keyint=24:bframes=0:log-level=error:pools=2:frame-threads=2",
                        "-movflags", "+faststart", path], input=raw, check=True, cwd=directory)
        decoded = subprocess.check_output(["ffmpeg", "-nostdin", "-v", "error", "-i", path, "-frames:v", "1",
                                           "-pix_fmt", "yuv420p10le", "-f", "rawvideo", "-"], cwd=directory)
        metadata = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
                                            "-show_entries", "stream=color_range,color_space,color_transfer,color_primaries",
                                            "-of", "csv=p=0", path], text=True, cwd=directory)
        if decoded != raw or metadata.strip().split(",") != [levels, matrix, transfer, primaries]:
            raise RuntimeError(f"Unexpected color signal for {tag}: {metadata}")

    # Sequential SPS changes, same dimensions and pixel depth. Remove
    # persistent alternative-transfer SEI so it cannot override a later SPS.
    mixed = directory / "switch.ts"
    transfers = []
    with mixed.open("wb") as stream:
        for i, tag in enumerate(("bt709", "pq-limited", "hlg-full", "pq-limited", "hlg-limited", "bt709")):
            subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-i", tag + ".mp4", "-frames:v", "24",
                            "-map", "0:v", "-c", "copy", "-bsf:v", "hevc_mp4toannexb,filter_units=remove_types=39|40",
                            "-output_ts_offset", str(i + .1), "-f", "mpegts", "-"], cwd=directory, stdout=stream, check=True)
            transfers += [next(p[1] for p in profiles if p[0] == tag)] * 24
    actual = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries",
                                      "frame=color_transfer", "-of", "csv=p=0", mixed], text=True)
    if actual.splitlines() != transfers:
        raise RuntimeError("Unexpected HEVC transfer sequence")

    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-i", "pq-limited.mp4", "-vf", "fps=60",
                    "-c:v", "libx265", "-preset", "ultrafast", "-tag:v", "hvc1",
                    "-x265-params", "lossless=1:keyint=60:log-level=error:pools=2:frame-threads=2",
                    "-movflags", "+faststart", "pq60.mp4"], check=True, cwd=directory)


def uhd_color_fixture(directory):
    # Keep the bright portion to a thin, fixed horizontal strip. A small,
    # low-contrast patch moves in one corner to exercise actual frame changes.
    graph = ("[0:v]crop=640:8:0:176,pad=640:360:0:176:black,scale=3840:2160:flags=neighbor[bg];"
             "[1:v]format=yuv420p10le,lutyuv=y='64+val*0.1':u=512:v=512[fg];"
             "[bg][fg]overlay=x=24:y=24:format=yuv420p10,"
             "setparams=range=tv:color_trc=smpte2084:color_primaries=bt2020:colorspace=bt2020nc")
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", "pq60.mp4", "-f", "lavfi", "-i",
                    "testsrc2=size=160x90:rate=60:duration=1", "-filter_complex", graph, "-frames:v", "60",
                    "-c:v", "libx265", "-preset", "ultrafast", "-tag:v", "hvc1",
                    "-x265-params", "lossless=1:keyint=60:bframes=0:log-level=error:pools=4:frame-threads=3",
                    "pq-loop.mp4"], check=True, cwd=directory)
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-stream_loop", "89", "-i", "pq-loop.mp4",
                    "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", "90", "-c:v", "copy",
                    "-c:a", "aac", "-movflags", "+faststart", "pq-uhd.mp4"], check=True, cwd=directory)


def fixtures(directory, soak=0, matrix=False, auto_height=None, auto_rate=None, profiles=PROFILES):
    def ffmpeg(*args):
        subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", *args],
                       check=True, cwd=directory)

    (directory / "external.m3u").write_text("#EXTM3U\n" + (directory / "clip.mp4").as_uri() + "\n")
    (directory / "page.html").write_text(
        '<html><head><title>Loopback</title></head><body>'
        '<video src="/clip.mp4" controls></video></body></html>')
    (directory / "overlay.srt").write_text("1\n00:00:00,100 --> 00:00:04,000\nOverlay test\n")
    ffmpeg("-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=12",
           "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=12", "-i", "overlay.srt",
           "-map", "0:v", "-map", "1:a", "-map", "1:a", "-map", "2:s",
           "-c:v", "libx264", "-preset", "ultrafast", "-g", "24", "-c:a", "aac",
           "-c:s", "mov_text", "-disposition:s:0", "default", "-movflags", "+faststart", "clip.mp4")
    for destination in ["clip.mkv", "video.mp4", "audio.m4a", "master.m3u8", "master.mpd", "test.ts"]:
        args = ["-i", "clip.mp4", "-c", "copy", "-sn"]
        if destination == "video.mp4":
            args += ["-an", "-movflags", "+faststart"]
        if destination == "audio.m4a":
            args += ["-vn", "-movflags", "+faststart"]
        if destination.endswith(".m3u8"):
            args += ["-hls_time", "1", "-hls_list_size", "0"]
        if destination.endswith(".mpd"):
            args += ["-seg_duration", "2"]
        ffmpeg(*args, destination)
    ffmpeg("-f", "lavfi", "-i", "color=red:s=320x180:r=24:d=3", "-f", "lavfi", "-i",
           "color=blue:s=320x180:r=24:d=3", "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0",
           "-c:v", "libx264", "-g", "24", "-movflags", "+faststart", "colors.mp4")
    ffmpeg("-i", "clip.mp4", "-t", "4", "-vf", "scale=320:180", "-c:v", "libvpx",
           "-deadline", "realtime", "-cpu-used", "8", "-c:a", "libopus", "-sn", "clip.webm")

    if not matrix and not soak:
        color_fixtures(directory)
        ffmpeg("-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=60:duration=6",
               "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=6",
               "-c:v", "libx264", "-preset", "ultrafast", "-g", "60", "-c:a", "aac",
               "-movflags", "+faststart", "sixty.mp4")
        # Offline A/V sync check. Nested paths are inaccessible to Handler.
        # Never play this fixture. Only the export and readback test uses it.
        (directory / "offline").mkdir()
        ffmpeg("-f", "lavfi", "-i",
               "color=black:s=320x180:r=24:d=2.5,drawbox=c=white:t=fill:enable='between(n,12,14)+between(n,48,50)'",
               "-f", "lavfi", "-i",
               "aevalsrc='0.5*sin(2*PI*1200*t)*(between(t,0.5,0.54)+between(t,2,2.04))':s=48000:d=2.5",
               "-c:v", "libx264", "-g", "24", "-c:a", "aac", "-b:a", "128k", "offline/markers.mp4")
        # Transfer-tag fixtures only. These prove bypass, not HDR calibration.
        for name, transfer in [("pq", "smpte2084"), ("hlg", "arib-std-b67")]:
            ffmpeg("-i", "clip.mp4", "-t", "3", "-c:v", "libx264", "-preset", "ultrafast",
                   "-vf", f"setparams=color_trc={transfer}:color_primaries=bt2020:colorspace=bt2020nc",
                   "-c:a", "copy", "-sn", "-movflags", "+faststart", name + ".mp4")
            actual = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
                                              "-show_entries", "stream=color_transfer", "-of", "csv=p=0",
                                              name + ".mp4"], text=True, cwd=directory).strip()
            if actual != transfer:
                raise RuntimeError(f"Expected {transfer} transfer metadata, got {actual}")
        ffmpeg("-i", "clip.mp4", "-vf", "scale=854:480", "-c:v", "libx264",
               "-preset", "ultrafast", "-c:a", "copy", "-sn", "-movflags", "+faststart", "low.mp4")
        ffmpeg("-i", "clip.mp4", "-vf",
               "scale=1280:720,drawbox=0:0:400:200:red:fill,drawbox=0:0:400:200:blue:fill:enable='gte(t,4)'", "-c:v", "libx264",
               "-preset", "ultrafast", "-an", "-sn", "-movflags", "+faststart", "high.mp4")
    if matrix:
        for height, fps in profiles:
            width = height * 16 // 9
            ffmpeg("-f", "lavfi", "-i", f"testsrc2=size={width}x{height}:rate={fps}:duration=7",
                   "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=7",
                   "-c:v", "libx264", "-preset", "ultrafast", "-crf", "24", "-g", str(fps),
                   "-c:a", "aac", "-movflags", "+faststart", f"profile_{height}_{fps}.mp4")
    if soak:
        # Loop packets, not a playback list. This exercises one continuous
        # demuxer session, including eviction, without reinitializing the GPU.
        height = auto_height or 720
        rate = auto_rate or (24 if height == 720 else 30)
        pattern = f"testsrc2=size={height * 16 // 9}x{height}:rate={rate}:duration=8"
        if auto_height:
            # Low-contrast fine texture exercises the general preset, while
            # the flat, high-contrast matrix clips exercise edge protection.
            pattern += ",drawgrid=width=13:height=17:thickness=3:color=gray@0.2"
        ffmpeg("-f", "lavfi", "-i", pattern, "-c:v", "libx264", "-preset", "veryfast",
               "-crf", "23", "-g", str(rate * 2), "loop.mp4")
        ffmpeg("-stream_loop", str(soak // 8 + 3), "-i", "loop.mp4", "-f", "lavfi", "-i",
               "anullsrc=r=48000:cl=stereo", "-t", str(soak + 10), "-c:v", "copy", "-c:a", "aac",
               "-movflags", "+faststart", "continuous.mp4")


class RTSP(socketserver.StreamRequestHandler):
    """One synthetic MP2T track via interleaved RTP over loopback TCP."""

    def handle(self):
        self.connection.settimeout(5)
        try:
            while True:
                line = self.rfile.readline(4096)
                if not line:
                    return
                method = line.split()[0]
                seq = b"1"
                while True:
                    value = self.rfile.readline(4096).strip()
                    if not value:
                        break
                    if value.lower().startswith(b"cseq:"):
                        seq = value.split()[1]
                status = b"RTSP/1.0 200 OK\r\nCSeq: " + seq + b"\r\n"
                body = b""
                if method == b"OPTIONS":
                    status += b"Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN\r\n"
                if method == b"DESCRIBE":
                    status += b"Content-Type: application/sdp\r\n"
                    body = (b"v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=Test\r\nt=0 0\r\n"
                            b"a=control:*\r\nm=video 0 RTP/AVP 33\r\nc=IN IP4 127.0.0.1\r\n"
                            b"a=rtpmap:33 MP2T/90000\r\na=control:trackID=0\r\n")
                if method == b"SETUP":
                    status += b"Transport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n"
                if method in (b"SETUP", b"PLAY"):
                    status += b"Session: 12345678\r\n"
                self.wfile.write(status + b"Content-Length: %d\r\n\r\n" % len(body) + body)
                if method == b"PLAY":
                    media = (self.server.directory / "test.ts").read_bytes()
                    for n, pos in enumerate(range(0, len(media), 1316)):
                        rtp = struct.pack("!BBHII", 128, 33, n, n * 450, 0x12345678) + media[pos:pos + 1316]
                        self.wfile.write(b"$\x00" + struct.pack("!H", len(rtp)) + rtp)
                        time.sleep(0.002)
                    return
        except (OSError, IndexError):
            return


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.serve(False)

    def do_GET(self):
        self.serve(True)

    def serve(self, send_body):
        url = urlsplit(self.path)
        name = url.path[1:]
        slow = name == "starve.mp4"
        cut = name == "interrupt.mp4" and self.server.interrupt_start == 0
        if name == "interrupt.mp4":
            if cut:
                self.server.interrupt_start = time.monotonic()
            elif time.monotonic() - self.server.interrupt_start < 2.8:
                return self.send_error(503)
            name = "clip.mp4"
        if slow:
            name = "clip.mp4"
        if name == "expired.mp4":
            return self.send_error(403)
        if name == "offline":
            return self.send_error(503)
        if name == "once":
            if time.monotonic() - self.server.first_failure < 0.65:
                return self.send_error(503)
            if self.server.first_failure == 0:
                self.server.first_failure = time.monotonic()
                return self.send_error(503)
            name = "clip.mp4"
        if name == "live.m3u8":
            # A real sliding window. The fourth segment is unavailable in
            # the first manifest, so advancing past it requires a reload.
            now = time.monotonic()
            if self.server.hls_start is None:
                self.server.hls_start = now
            sequence = min(9, int(now - self.server.hls_start))
            lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:1",
                     f"#EXT-X-MEDIA-SEQUENCE:{sequence}"]
            for index in range(sequence, sequence + 3):
                lines.extend(["#EXTINF:1.000000,", f"master{index}.ts"])
            playlist = ("\n".join(lines) + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/vnd.apple.mpegurl")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(playlist)))
            self.end_headers()
            if send_body:
                self.wfile.write(playlist)
            return
        if name == "live.ts":
            self.send_response(200)
            self.send_header("Content-Type", "video/mp2t")
            self.end_headers()
            try:
                for index in range(12):
                    self.wfile.write((self.server.directory / f"master{index}.ts").read_bytes())
                    time.sleep(0.55)
            except (ConnectionResetError, BrokenPipeError):
                pass
            return
        if name == "stall":
            time.sleep(12)
            return
        if name == "encoded%20name%2Fx":
            if url.query != "x=1+2&x=%2F%26%25&sig=a==":
                return self.send_error(403)
            name = "clip.mp4"
        if name == "quoted.mp4":
            if self.headers.get("X-Test") != "O'Leary --version, 20%":
                return self.send_error(403)
            name = "clip.mp4"
        if name == "protected":
            if self.headers.get("User-Agent") != "Player/1" or self.headers.get("X-Test") != "a,b":
                return self.send_error(403)
            name = "clip.mp4"
        if name in ("video-track", "audio-track"):
            if (self.headers.get("User-Agent") != "Fixture/1"
                    or self.headers.get("Referer") != f"http://127.0.0.1:{self.server.server_port}/"
                    or url.query != "sig=one%2Ftwo&v=0&v=1"):
                return self.send_error(403)
            name = "high.mp4" if name == "video-track" else "audio.m4a"
        if name == "private":
            if self.headers.get("X-Test") is not None:
                return self.send_error(403)
            name = "clip.mp4"
        if not re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9]+", name):
            return self.send_error(404)
        file = self.server.directory / name
        if not file.is_file():
            return self.send_error(404)
        mime = {".html": "text/html", ".mp4": "video/mp4", ".m4a": "audio/mp4", ".webm": "video/webm",
                ".mkv": "video/x-matroska", ".m3u8": "application/vnd.apple.mpegurl",
                ".ts": "video/mp2t", ".mpd": "application/dash+xml"}
        size = file.stat().st_size
        request = re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        start, end = 0, size - 1
        if request:
            start = int(request[1])
            end = min(end, int(request[2] or end))
            if start > end:
                return self.send_error(416)
        self.send_response(206 if request else 200)
        self.send_header("Content-Type", mime.get(file.suffix, "application/octet-stream"))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        if request:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if send_body:
            with file.open("rb") as stream:
                stream.seek(start)
                remaining = end - start + 1
                try:
                    while remaining:
                        data = stream.read(min(remaining, 65536))
                        if not data:
                            break
                        self.wfile.write(data)
                        remaining -= len(data)
                        if stream.tell() == 512 * 1024:
                            if cut:
                                return
                            if slow:
                                time.sleep(4)
                except (ConnectionResetError, BrokenPipeError):
                    pass


def main():
    select_playback_tools()
    args = sys.argv[1:]
    release = args[:1] == ["--release"]
    if release:
        args = args[1:]
    soak = 0
    matrix = None
    profiles = PROFILES
    motion_load = False
    auto_height = auto_rate = None
    if args[:1] in (["--auto-displays"], ["--auto-fullscreen"]):
        if len(args) > 3 or any(not re.fullmatch(r"[0-9]{2,4}", arg) for arg in args[1:]):
            raise SystemExit("Use --auto-displays or --auto-fullscreen [height [fps]]")
        auto_height = int(args[1]) if len(args) >= 2 else 1080
        auto_rate = int(args[2]) if len(args) == 3 else (24 if auto_height == 720 else 30)
        if (auto_height, auto_rate) not in PROFILES:
            raise SystemExit("Choose a display profile from " + str(PROFILES))
        args = [args[0].replace("--auto-", "--")]
    elif args[:1] in (["--motion-soak"], ["--motion-load"]):
        motion_load = args[0] == "--motion-load"
        auto_height, auto_rate = 2160, 60
        args[0] = "--soak"
    elif args[:1] == ["--auto-soak"]:
        auto_height = 1080
        args[0] = "--soak"
    player = args in (["--player-window"], ["--player-window-hud"], ["--player-window-queue"])
    overlays = args[0].removeprefix("--player-window-") if player and args[0] != "--player-window" else "off"
    if player:
        auto_height, auto_rate = 2160, 60
    fullscreen = args == ["--fullscreen"]
    displays = args == ["--displays"] or fullscreen or player
    colors = args in (["--color-displays"], ["--color-fullscreen"])
    color_fullscreen = args == ["--color-fullscreen"]
    markers = args == ["--marker-display"]
    if markers:
        args = ["--filter", "NetworkPlaybackTests.testMarkerPresentationAndAudioClock"]
    elif colors:
        args = ["--filter", "NetworkPlaybackTests.testColorWindowAcrossDisplays"]
    elif displays:
        args = ["--filter", "NetworkPlaybackTests.testWindowAcrossDisplays"]
    elif args[:1] == ["--matrix"]:
        matrix = args[1] if len(args) > 1 else "smoke"
        if matrix not in ("smoke", "full", "motion", "auto", "targets") or len(args) not in (1, 2, 4):
            raise SystemExit("Usage: python3 script/test-network.py --matrix [full|motion|auto|targets [height fps]]")
        if matrix == "targets":
            profiles = [pair for pair in PROFILES if pair[0] == 1080]
        if len(args) == 4:
            profiles = [pair for pair in profiles if args[2:] == list(map(str, pair))]
            if not profiles:
                raise SystemExit("Unknown profile for the selected matrix")
        args = ["--filter", "NetworkPlaybackTests.testPlaybackMatrix"]
    elif args[:1] == ["--soak"]:
        if len(args) != 2 or not args[1].isdigit() or not 10 <= int(args[1]) <= 7200:
            raise SystemExit("Usage: python3 script/test-network.py --soak <10..7200 seconds>")
        soak = int(args[1])
        args = ["--filter", "NetworkPlaybackTests.testContinuousNetworkPlayback"]
    with tempfile.TemporaryDirectory(prefix="srv-test-") as temp:
        directory = Path(temp)
        fixtures(directory, 60 if displays else soak, matrix, auto_height, auto_rate, profiles)
        if markers:
            # Local / loopback playback uses ao=null exclusively. Leave the
            # export-only fixture under offline/ inaccessible to this server.
            box = "x=240:y=140:w=160:h=80:t=fill"
            edge = "+".join(f"between(n,{i},{i+2})" for i in (45, 90, 135, 180))
            audio = "+".join(f"between(t,{i},{i + .04})" for i in (1.5, 3, 4.5, 6))
            subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
                            f"testsrc2=s=640x360:r=30:d=7,drawbox={box}:c=black,drawbox={box}:c=white:enable='{edge}'",
                            "-f", "lavfi", "-i", f"aevalsrc='0.5*sin(2*PI*1200*t)*({audio})':s=48000:d=7",
                            "-c:v", "libx264", "-preset", "veryfast", "-g", "30", "-c:a", "aac",
                            "-b:a", "128k", "-movflags", "+faststart", directory / "sync.mp4"], check=True)
        if colors:
            uhd_color_fixture(directory)
        # Keep the temporary key outside the directory served over HTTP.
        with tempfile.TemporaryDirectory() as tls_dir, \
                ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, \
                ThreadingHTTPServer(("127.0.0.1", 0), Handler) as tls, \
                ThreadingHTTPServer(("127.0.0.1", 0), Handler) as mismatch, \
                socketserver.ThreadingTCPServer(("127.0.0.1", 0), RTSP) as rtsp:
            # Both isolated test certificates are trusted by the test
            # player. Only the first one names the loopback host.
            ca = Path(tls_dir) / "ca.pem"
            for host, names in ((tls, "DNS:localhost,IP:127.0.0.1"), (mismatch, "DNS:unrelated.invalid")):
                key, cert = Path(tls_dir) / "key", Path(tls_dir) / "cert"
                subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                                "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=" + names[4:].split(",")[0],
                                "-addext", "subjectAltName=" + names], stderr=subprocess.DEVNULL, check=True)
                with ca.open("ab") as roots:
                    roots.write(cert.read_bytes())
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                context.load_cert_chain(cert, key)
                host.socket = context.wrap_socket(host.socket, server_side=True)
            server.first_failure = server.interrupt_start = 0
            server.hls_start = tls.hls_start = mismatch.hls_start = None
            rtsp.directory = tls.directory = mismatch.directory = server.directory = directory
            threading.Thread(target=rtsp.serve_forever, daemon=True).start()
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                rtmp_port = probe.getsockname()[1]
            threading.Thread(target=mismatch.serve_forever, daemon=True).start()
            threading.Thread(target=tls.serve_forever, daemon=True).start()
            threading.Thread(target=server.serve_forever, daemon=True).start()
            env = dict(os.environ, SRV_TEST_HTTP=f"http://127.0.0.1:{server.server_port}",
                       SRV_TEST_CA=str(ca), SRV_TEST_MISMATCH_TLS=f"https://127.0.0.1:{mismatch.server_port}",
                       SRV_TEST_FFMPEG=shutil.which("ffmpeg"),
                       SRV_TEST_RTSP=f"rtsp://127.0.0.1:{rtsp.server_address[1]}/test",
                       SRV_TEST_RTMP=f"rtmp://127.0.0.1:{rtmp_port}/live/clip",
                       SRV_TEST_TLS=f"https://127.0.0.1:{tls.server_port}",
                       SRV_TEST_PLAYBACK_FILE=str(directory / "clip.mp4"))
            archive_pc = "/opt/homebrew/opt/libarchive/lib/pkgconfig"
            env["PKG_CONFIG_PATH"] = os.pathsep.join(filter(None, [archive_pc, env.get("PKG_CONFIG_PATH")]))
            if auto_height:
                env["SRV_AUTO_HEIGHT"] = str(auto_height)
            if auto_rate:
                env["SRV_AUTO_RATE"] = str(auto_rate)
            if markers:
                env["SRV_CLOCK_MARKERS"] = "1"
            if colors:
                env["SRV_COLOR_DISPLAYS"] = "fullscreen" if color_fullscreen else "window"
            if displays:
                env["SRV_WINDOW_TEST"] = "player" if player else "fullscreen" if fullscreen else "window"
            if player:
                env["SRV_TEST_OVERLAYS"] = overlays
            if motion_load:
                env["SRV_MOTION_LOAD"] = "1"
            if soak:
                env["SRV_NETWORK_SOAK_SECONDS"] = str(soak)
            if matrix:
                env["SRV_PLAYBACK_MATRIX"] = matrix
                env["SRV_TEST_PROFILES"] = ",".join(f"{height}_{fps}" for height, fps in profiles)
            if args or release:
                scratch = Path(os.environ.get("TMPDIR", "/tmp")) / "SuperResVideoPlayer-build"
                if soak:
                    scratch = scratch.with_name("SuperResVideoPlayer-soak")
                if matrix:
                    scratch = scratch.with_name("SuperResVideoPlayer-matrix")
                command = ["swift", "test", "--scratch-path", str(scratch), "-Xswiftc", "-gnone",
                           *(["--configuration", "release"] if release else []), *args]
            else:
                command = ["bash", "run-tests.sh"]
            try:
                return subprocess.call(command, env=env, cwd=ROOT)
            finally:
                server.shutdown()
                tls.shutdown()
                mismatch.shutdown()
                rtsp.shutdown()


if __name__ == "__main__":
    sys.exit(main())
