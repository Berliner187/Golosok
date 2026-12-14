"""Probe signed feeds on loopback with the same Sparkle binary and key as Release."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import threading


class Feed(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/rss+xml; charset=utf-8")
        self.send_header("Content-Length", str(len(self.server.feed)))
        self.end_headers()
        self.wfile.write(self.server.feed)


def run(*args):
    subprocess.run(args, check=True, timeout=60)


derived, initial, release = map(Path, sys.argv[1:])
contents = derived / "Build/Products/Release/Golosok.app/Contents"
config = plistlib.loads((contents / "Info.plist").read_bytes())
version = config["CFBundleShortVersionString"]
build = int(config["CFBundleVersion"])
frameworks = derived / "SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"

with tempfile.TemporaryDirectory() as work, HTTPServer(("127.0.0.1", 0), Feed) as server:
    bundle = Path(work) / "Probe.app"
    executable = bundle / "Contents/MacOS/Probe"
    executable.parent.mkdir(parents=True)
    run("ditto", contents / "Frameworks", bundle / "Contents/Frameworks")
    run("swiftc", "-swift-version", "6", "-parse-as-library", "-F", frameworks, "-Xlinker", "-rpath", "-Xlinker",
        "@executable_path/../Frameworks", Path(__file__).with_name("Probe.swift"), "-o", executable)
    config.update(CFBundleIdentifier="kozak-developer.Golosok.FeedProbe",
                  CFBundleExecutable="Probe", CFBundleName="Probe", SUEnableAutomaticChecks=False,
                  SUFeedURL=f"http://localhost:{server.server_port}/appcast.xml")
    threading.Thread(target=server.serve_forever, daemon=True).start()
    data = release.read_bytes()
    for number, server.feed, expected in (
        (build - 1, initial.read_bytes(), "none"),
        (build, initial.read_bytes(), "none"),
        (build, data, "none"),
        (build + 1, data, "none"),
        (build - 1, data, version),
        (build - 1, data.replace(b"<title>Golosok", b"<title>Invalid", 1), "invalid"),
    ):
        config["CFBundleVersion"] = str(number)
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(config))
        run("codesign", "--force", "--sign", "-", bundle)
        run(executable, expected)
    server.shutdown()
