#!/usr/bin/env python3
"""Test only synthetic, silent media on a server bound to loopback."""
import os
import re
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]


def fixtures(directory):
    def ffmpeg(*args):
        subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", *args],
                       check=True, cwd=directory)

    (directory / "page.html").write_text(
        '<html><head><title>Loopback</title></head><body>'
        '<video src="/clip.mp4" controls></video></body></html>')
    (directory / "overlay.srt").write_text("1\n00:00:00,100 --> 00:00:04,000\nOverlay test\n")
    ffmpeg("-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=12",
           "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=12", "-i", "overlay.srt",
           "-map", "0:v", "-map", "1:a", "-map", "1:a", "-map", "2:s",
           "-c:v", "libx264", "-preset", "ultrafast", "-g", "24", "-c:a", "aac",
           "-c:s", "mov_text", "-disposition:s:0", "default", "-movflags", "+faststart", "clip.mp4")
    for destination in ["clip.mkv", "video.mp4", "audio.m4a", "master.m3u8", "master.mpd"]:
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
    ffmpeg("-i", "clip.mp4", "-t", "4", "-vf", "scale=320:180", "-c:v", "libvpx",
           "-deadline", "realtime", "-cpu-used", "8", "-c:a", "libopus", "-sn", "clip.webm")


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
        if name == "stall":
            time.sleep(12)
            return
        if name == "encoded%20name%2Fx":
            if url.query != "x=1+2&x=%2F%26%25&sig=a==":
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
                except (ConnectionResetError, BrokenPipeError):
                    pass


def main():
    with tempfile.TemporaryDirectory(prefix="srv-test-") as temp:
        directory = Path(temp)
        fixtures(directory)
        # Keep the temporary key outside the directory served over HTTP.
        with tempfile.TemporaryDirectory() as tls_dir, \
                ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, \
                ThreadingHTTPServer(("127.0.0.1", 0), Handler) as tls:
            key, cert = Path(tls_dir) / "key", Path(tls_dir) / "cert"
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                            "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=localhost"],
                           stderr=subprocess.DEVNULL, check=True)
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(cert, key)
            tls.socket = context.wrap_socket(tls.socket, server_side=True)
            tls.directory = server.directory = directory
            threading.Thread(target=tls.serve_forever, daemon=True).start()
            threading.Thread(target=server.serve_forever, daemon=True).start()
            env = dict(os.environ, SRV_TEST_HTTP=f"http://127.0.0.1:{server.server_port}",
                       SRV_TEST_TLS=f"https://127.0.0.1:{tls.server_port}",
                       SRV_TEST_PLAYBACK_FILE=str(directory / "clip.mp4"))
            if len(sys.argv) > 1:
                scratch = Path(os.environ.get("TMPDIR", "/tmp")) / "SuperResVideoPlayer-build"
                command = ["swift", "test", "--scratch-path", str(scratch), "-Xswiftc", "-gnone",
                           *sys.argv[1:]]
            else:
                command = ["bash", "run-tests.sh"]
            try:
                return subprocess.call(command, env=env, cwd=ROOT)
            finally:
                server.shutdown()
                tls.shutdown()


if __name__ == "__main__":
    sys.exit(main())
