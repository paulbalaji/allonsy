"""Exercise the released macOS disk image with a generated video and clean PATH."""

from base64 import b64decode
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread

from player import exercise_player


# Generated with FFmpeg testsrc2 (32x32, 4 fps, 1.5 s) and libaom-av1 in IVF.
AV1 = b64decode("""
REtJRgAAIABBVjAxIAAgAAQAAAABAAAA/////wAAAADXAAAAAAAAAAAAAAASAAoK
AAAAAif+bXyAIDLGARQALCAAAJALoM86mVWtoKqqWOAagAEhlTTkvrLelKIaV+Vh
LazwGDgjYXrRPxj6D7cggTwM0su3S3HlJc5eln6LzN3GnF9ivX2A0+t4WmCD41uE
dK6VjcwkR0zkIQI9h3AnRtmF6XBp0U5n6BdnNZRbRKLlOEG3fnVLEFNf5s+2ikxv
dl4EjKQvda+MP4LZcpOMi/Yrl0V44Uy4EFwddDxQtWwTWkdo7sHi1aMXR/TXjZuk
hy1XcvsrkpbUVAvM5fqo9pD4bjQAAAABAAAAAAAAABIAMjAyAeBAAAAjWYAAASBX
EADPTypo9wYbxdRZ/PL35N+wceqEURrAAQUTGMhcURSufog6AAAAAgAAAAAAAAAS
ADI2MgIAggAAI1sAAAEl1xAAF8pNMMh4SVmd9cLRAEQUB8QLidFmNnmCP9SwwzzL
IVtuXA9m365TNgAAAAMAAAAAAAAAEgAyMjIDAQRAACNcQAABIEEQABrsSyv/vyqM
zTtxgz/MfuyI0t6yk9jRqpSsz+AEuIpK2g/wKAAAAAQAAAAAAAAAEgAyJDIE4gaI
ACNegBBDAhJdcQDPUxBi1UVqqx99iJt754PEY/NvQB8AAAAFAAAAAAAAABIAMhsy
BQQGjAADZAAQRQYUBXUAxeDeoGxvylqgbug=
""")


def test_download(app, directory, base_env):
    contents = app / "Contents"
    engine = contents / "MacOS" / "allonsy-engine"
    host = contents / "MacOS" / "Allonsy"
    helpers = contents / "Helpers"
    directory.mkdir()
    env = dict(base_env, HOME=str(directory), TMPDIR=str(directory), XDG_STATE_HOME=str(directory))

    def bridge(op, **fields):
        result = subprocess.run(
            [engine], input=json.dumps({"op": op, **fields}), env=env,
            encoding="utf-8", capture_output=True, check=True, timeout=45,
        )
        return json.loads(result.stdout)

    def request(op, **fields):
        reply = bridge(op, **fields)
        assert reply["ok"], (op, reply)
        return reply["data"]

    for executable in ("brew", "uv", "python", "yt-dlp", "deno", "ffmpeg", "ffprobe"):
        assert shutil.which(executable, path=env["PATH"]) is None, executable
    tag = (contents / "Resources" / "yt-dlp-version").read_text().strip()
    assert request("setup_status") == {
        "platform": "macos", "manager_available": False, "missing": [], "bundled_tools": True, "bundled_yt_dlp": tag,
    }
    assert subprocess.check_output([helpers / "yt-dlp", "--version"], text=True, env=env, timeout=20).strip() == tag
    assert subprocess.check_output(
        [helpers / "deno", "eval", "console.log(Array.from({ length: 10000 }, (_, i) => i).at(-1))"],
        text=True, env=env, timeout=20,
    ).strip() == "9999"
    assert (contents / "Resources" / "LICENSE").stat().st_size > 0
    for notice in ("yt-dlp/LICENSE.txt", "Deno/LICENSE.md", "Deno/DEPENDENCY-NOTICES.txt", "FFmpeg/SOURCE.txt"):
        assert (contents / "Resources" / "ThirdParty" / notice).stat().st_size > 0, notice

    media = directory / "served"
    media.mkdir()
    video = media / "fixture.mp4"
    subprocess.run([
        helpers / "ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin",
        "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=3",
        "-c:v", "libx264", "-pix_fmt", "yuv420p", str(video),
    ], env=env, check=True, timeout=15)

    with ThreadingHTTPServer(("127.0.0.1", 0), partial(SimpleHTTPRequestHandler, directory=media)) as server:
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            source = f"http://127.0.0.1:{server.server_port}/{video.name}"
            assert request("inspect", source=source)["formats"]
            id = request("enqueue", source=source, options={"output_dir": str(directory / "downloads")})["id"]
            request("run", id=id)
        finally:
            server.shutdown()
            worker.join()

    snapshot = request("snapshot")
    job, = snapshot["jobs"]
    assert job["job"]["status"] == "complete", job
    file, = snapshot["media"]
    assert file["job_id"] == id and Path(file["path"]).stat().st_size > 0, file
    assert request("library_metadata", id=file["id"])["streams"]
    subprocess.run([host, "--smoke-test"], env=dict(env, ALLONSY_TEST_PLAYBACK="1"), check=True, timeout=50)
    print("Packaged Allonsy inspected, downloaded, probed, and played a generated video with a system-only PATH")

    decoders = subprocess.check_output([helpers / "ffmpeg", "-hide_banner", "-decoders"],
                                       env=env, text=True, timeout=15)
    assert "libdav1d" in decoders
    av1 = directory / "AV1 fixture.ivf"
    av1.write_bytes(AV1)
    player_directory = directory.parent / "player"
    player_directory.mkdir()
    exercise_player(engine, player_directory, None, base_env=base_env, helpers=helpers, video_fixture=av1)
    print("Packaged FFmpeg decoded AV1 in software for previews, thumbnails, and conversion")

    # A missing bundled helper must not silently resolve to an external tool.
    external = directory / "external"
    external.mkdir()
    sentinel = directory / "external-tool-launched"
    fallback = external / "ffprobe"
    fallback.write_text('#!/bin/sh\n/usr/bin/touch "$HOME/external-tool-launched"\n')
    fallback.chmod(0o755)
    env["PATH"] = f"{external}:{env['PATH']}"
    incomplete = directory / "Incomplete Allonsy.app" / "Contents"
    (incomplete / "MacOS").mkdir(parents=True)
    (incomplete / "Resources").mkdir()
    incomplete_engine = incomplete / "MacOS" / engine.name
    shutil.copy2(engine, incomplete_engine)
    shutil.copy2(contents / "Resources" / "yt-dlp-version", incomplete / "Resources")
    engine = incomplete_engine
    assert "ffprobe" in request("setup_status")["missing"]
    assert not bridge("library_metadata", id=file["id"])["ok"] and not sentinel.exists()
    (incomplete / "Resources" / "yt-dlp-version").write_text("damaged receipt\n")
    assert request("setup_status")["bundled_tools"] is True
    assert request("setup_status")["bundled_yt_dlp"] is None
    assert request("snapshot")["media"] == snapshot["media"]


if __name__ == "__main__":
    image = Path(sys.argv[1]).resolve()
    with TemporaryDirectory(prefix="allonsy-macos-") as temp:
        directory = Path(temp)
        mount = directory / "disk"
        mount.mkdir()
        subprocess.run([
            "hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, image,
        ], check=True, timeout=25)
        try:
            assert (mount / "Applications").readlink() == Path("/Applications")
            test_download(mount / "Allonsy.app", directory / "profile", {"PATH": "/usr/bin:/bin"})
        finally:
            subprocess.run(["hdiutil", "detach", mount], check=True, timeout=25)
