#!/usr/bin/env python3
"""Test only synthetic, silent media on a server bound to loopback."""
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


def fixtures(directory, soak=0):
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

    if soak:
        # Loop packets, not a playback list. This exercises one continuous
        # demuxer session, including eviction, without reinitializing the GPU.
        ffmpeg("-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=24:duration=8",
               "-c:v", "libx264", "-preset", "veryfast", "-crf", "23", "-g", "48", "loop.mp4")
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
    args = sys.argv[1:]
    soak = 0
    if args[:1] == ["--soak"]:
        if len(args) != 2 or not args[1].isdigit() or not 10 <= int(args[1]) <= 7200:
            raise SystemExit("Usage: python3 script/test-network.py --soak <10..7200 seconds>")
        soak = int(args[1])
        args = ["--filter", "NetworkPlaybackTests.testContinuousNetworkPlayback"]
    with tempfile.TemporaryDirectory(prefix="srv-test-") as temp:
        directory = Path(temp)
        fixtures(directory, soak)
        # Keep the temporary key outside the directory served over HTTP.
        with tempfile.TemporaryDirectory() as tls_dir, \
                ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, \
                ThreadingHTTPServer(("127.0.0.1", 0), Handler) as tls, \
                socketserver.ThreadingTCPServer(("127.0.0.1", 0), RTSP) as rtsp:
            key, cert = Path(tls_dir) / "key", Path(tls_dir) / "cert"
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                            "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=localhost",
                            "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1"],
                           stderr=subprocess.DEVNULL, check=True)
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(cert, key)
            tls.socket = context.wrap_socket(tls.socket, server_side=True)
            server.first_failure = server.interrupt_start = 0
            rtsp.directory = tls.directory = server.directory = directory
            threading.Thread(target=rtsp.serve_forever, daemon=True).start()
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                rtmp_port = probe.getsockname()[1]
            threading.Thread(target=tls.serve_forever, daemon=True).start()
            threading.Thread(target=server.serve_forever, daemon=True).start()
            env = dict(os.environ, SRV_TEST_HTTP=f"http://127.0.0.1:{server.server_port}",
                       SRV_TEST_CA=str(cert), SRV_TEST_FFMPEG=shutil.which("ffmpeg"),
                       SRV_TEST_RTSP=f"rtsp://127.0.0.1:{rtsp.server_address[1]}/test",
                       SRV_TEST_RTMP=f"rtmp://127.0.0.1:{rtmp_port}/live/clip",
                       SRV_TEST_TLS=f"https://127.0.0.1:{tls.server_port}",
                       SRV_TEST_PLAYBACK_FILE=str(directory / "clip.mp4"))
            if soak:
                env["SRV_NETWORK_SOAK_SECONDS"] = str(soak)
            if args:
                scratch = Path(os.environ.get("TMPDIR", "/tmp")) / "SuperResVideoPlayer-build"
                if soak:
                    scratch = scratch.with_name("SuperResVideoPlayer-soak")
                command = ["swift", "test", "--scratch-path", str(scratch), "-Xswiftc", "-gnone",
                           *args]
            else:
                command = ["bash", "run-tests.sh"]
            try:
                return subprocess.call(command, env=env, cwd=ROOT)
            finally:
                server.shutdown()
                tls.shutdown()
                rtsp.shutdown()


if __name__ == "__main__":
    sys.exit(main())
