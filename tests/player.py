"""Exercise the desktop engine's local playback server with generated media."""

import errno
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen
from urllib.parse import urlsplit
import wave


def expect_status(url, expected, **request):
    try:
        response = urlopen(Request(url, **request), timeout=3)
    except HTTPError as error:
        response = error
    with response:
        assert response.status == expected, (url, response.status, expected)
        return response.headers, response.read()


def exercise_player(engine, directory, host, *, base_env=None, helpers=None, video_fixture=None):
    env = dict(os.environ if base_env is None else base_env, HOME=str(directory), XDG_STATE_HOME=str(directory))
    if os.name == "nt":
        env["LOCALAPPDATA"] = str(directory)
        preview_root = directory / "Temp"
        preview_root.mkdir()
    else:
        env["TMPDIR"] = str(directory)
        preview_root = directory

    def bridge(op, **fields):
        result = subprocess.run(
            [str(engine)], input=json.dumps({"op": op, **fields}), env=env,
            encoding="utf-8", capture_output=True, check=True, timeout=10,
        )
        return json.loads(result.stdout)

    def import_file(media):
        imported = bridge("library_import", source=str(media))
        assert imported["ok"], imported
        return bridge("snapshot")["data"]["media"][-1]["id"]

    def wait_ready(endpoint):
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            state = json.loads(expect_status(endpoint + "status", 200)[1])
            if state["state"] != "preparing":
                assert state["state"] == "ready", state
                return state
            time.sleep(0.1)
        raise AssertionError("Playback preparation timed out")

    def open_player(id, target="mp4", transcode=False):
        reply = bridge("player_open", id=id, player_target=target, transcode=transcode)
        assert reply["ok"], reply
        endpoint = reply["data"]["endpoint"]
        url = urlsplit(endpoint)
        assert url.scheme == "http" and url.hostname == "127.0.0.1"
        assert len(bytes.fromhex(url.path.strip("/"))) == 16
        return endpoint

    def close_player(endpoint):
        expect_status(endpoint + "close", 204, method="POST")
        address = urlsplit(endpoint)
        deadline = time.monotonic() + 6
        last_failure = None
        while time.monotonic() < deadline:
            try:
                with socket.create_connection((address.hostname, address.port), timeout=3):
                    pass
            except OSError as error:
                if error.errno == errno.ECONNREFUSED or getattr(error, "winerror", None) == 10061:
                    return
                last_failure = error
            time.sleep(0.1)
        raise AssertionError("Playback listener did not close") from last_failure

    assert not bridge("player_open", id=999)["ok"]
    audio = directory / "fixture.wav"
    with wave.open(str(audio), "wb") as output:
        output.setparams((1, 2, 8000, 0, "NONE", "not compressed"))
        output.writeframes(b"\0" * 16000)
    captions = b"WEBVTT\n\n00:00:00.000 --> 00:00:00.500\nFixture caption\n"
    audio.with_suffix(".vtt").write_bytes(b"Not a WebVTT subtitle")
    audio.with_suffix(".en-GB.vtt").write_bytes(captions)
    audio_id = import_file(audio)
    if os.name == "posix":
        # A read-only stdout rejects the receipt. The engine must reap the worker before exiting.
        with open(os.devnull, "rb") as unwritable:
            with subprocess.Popen([str(engine)], env=env, stdin=subprocess.PIPE, stdout=unwritable,
                                  start_new_session=True) as process:
                process.communicate(json.dumps({"op": "player_open", "id": audio_id}).encode(), timeout=10)
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("Player survived a failed receipt write")
    endpoint = open_player(audio_id)
    try:
        state = wait_ready(endpoint)
        assert state["type"] == "audio/wav" and state["subtitle"] is True
        media = audio.read_bytes()
        headers, body = expect_status(endpoint + "media", 200, method="HEAD")
        assert headers["Content-Length"] == str(len(media)) and body == b""
        headers, body = expect_status(endpoint + "media", 206, headers={"Range": "bytes=2-9"})
        assert headers["Content-Range"] == f"bytes 2-9/{len(media)}" and body == media[2:10]
        assert expect_status(endpoint + "media", 206, headers={"Range": "bytes=-8"})[1] == media[-8:]
        assert expect_status(endpoint + "media", 200)[1] == media
        assert expect_status(endpoint + "captions.vtt", 200)[1] == captions
        origin = {"darwin": "null", "win32": "https://allonsy.test"}.get(sys.platform, "allonsy://app")
        headers, _ = expect_status(endpoint + "status", 200, headers={"Origin": origin})
        assert headers["Access-Control-Allow-Origin"] == origin
        expect_status(endpoint + "status", 404, headers={"Origin": "https://example.com"})
        headers, _ = expect_status(endpoint + "status", 204, method="OPTIONS", headers={
            "Origin": origin, "Access-Control-Request-Method": "GET",
            "Access-Control-Request-Private-Network": "true",
        })
        assert headers["Access-Control-Allow-Private-Network"] == "true"
        expect_status(endpoint + "media", 416, headers={"Range": "bytes=20000-"})
        expect_status(endpoint + "media", 404, headers={"Host": "localhost"})
        expect_status(endpoint + "../media", 404)
        expect_status(endpoint.replace(urlsplit(endpoint).path, "/00000000000000000000000000000000/") + "media", 404)
        expect_status(endpoint + "close", 404)
        expect_status(endpoint + "thumbnail/0", 404)
    finally:
        close_player(endpoint)
    assert bridge("library_search_subtitles", source="Fixture caption", embedded=True, media_ids=[])["data"] == {
        "complete": True, "hits": [],
    }

    if host is not None:
        subprocess.run(
            [str(host), "--smoke-test"],
            env=dict(env, ALLONSY_TEST_PLAYBACK="1"),
            check=True, timeout=50,
        )
        print("Native desktop playback, seeking, and cleanup passed")

    ffmpeg = str(helpers / "ffmpeg") if helpers else shutil.which("ffmpeg", path=env["PATH"])
    if not ffmpeg:
        print("Player smoke passed (WAV and range support, FFmpeg missing)")
        return
    video = directory / "fixture.mkv"
    subtitle = directory / "embedded.vtt"
    subtitle.write_bytes(captions)
    if video_fixture is None:
        video_input = ["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=12:duration=1"]
        video_codec = "libx264"
    else:
        video_input = ["-i", str(video_fixture)]
        video_codec = "copy"
    subprocess.run([
        ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin",
        *video_input, "-i", str(subtitle), "-c:v", video_codec,
        "-c:s", "srt", "-metadata:s:s:0", "language=eng", str(video),
    ], check=True, timeout=15, env=env)
    original = video.read_bytes()
    id = import_file(video)
    has_ffprobe = helpers is not None or shutil.which("ffprobe", path=env["PATH"])
    if has_ffprobe:
        matches = bridge("library_search_subtitles", source="Fixture caption", embedded=True, language="eng", media_ids=[id])
        assert matches["ok"], matches
        assert matches["data"] == {"complete": True, "hits": [{"id": id, "track": "Embedded · eng", "seconds": 0}]}
        entries = sorted((directory / "allonsy" / "caption-cache-v1").glob("?" * 64))
        assert len(entries) == 2
        for entry in entries:
            os.utime(entry, (1_753_188_000, 1_753_188_000))
        cached = bridge("library_search_subtitles", source="caption", embedded=True, language="eng", media_ids=[id])
        assert cached == matches
        assert bridge("library_search_subtitles", source="Fixture caption", embedded=True, language="fra")["data"]["hits"] == []
        assert all(entry.stat().st_mtime == 1_753_188_000 for entry in entries)
    for target, force in (("mp4", False), ("mp4", True), ("webm", True)):
        endpoint = open_player(id, target, force)
        try:
            state = wait_ready(endpoint)
            assert state["type"] == f"video/{target}" and state["subtitle"] is True
            payload = expect_status(endpoint + "media", 200)[1]
            assert (payload[4:8] == b"ftyp" if target == "mp4" else payload.startswith(b"\x1aE\xdf\xa3"))
            assert b"Fixture caption" in expect_status(endpoint + "captions.vtt", 200)[1]
            if not force:
                headers, thumb = expect_status(endpoint + "thumbnail/0", 200)
                assert headers["Content-Type"] == "image/jpeg" and thumb.startswith(b"\xff\xd8")
                assert expect_status(endpoint + "thumbnail/0", 200)[1] == thumb
                expect_status(endpoint + "thumbnail/4294967295", 404)
            preview, = preview_root.glob("allonsy-preview-*")
            assert urlsplit(endpoint).path.strip("/") not in preview.name
        finally:
            close_player(endpoint)
        assert not list(preview_root.glob("allonsy-preview-*"))
    converted = directory / "converted.mp4"
    reply = bridge("convert", id=id, output=str(converted))
    assert reply["ok"], reply
    payload = converted.read_bytes()
    assert payload[4:8] == b"ftyp"
    assert not bridge("convert", id=id, output=str(converted))["ok"]
    assert converted.read_bytes() == payload
    assert not list(directory.glob(".allonsy-convert-*"))
    assert video.read_bytes() == original
    if has_ffprobe:
        refreshed = video.with_name("refreshed.mkv")
        subtitle.write_bytes(captions.replace(b"Fixture caption", b"Replacement caption for the cache"))
        subprocess.run([
            ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin",
            "-i", str(video), "-i", str(subtitle), "-map", "0:v:0", "-map", "1:0",
            "-c:v", "copy", "-c:s", "srt", "-metadata:s:s:0", "language=eng", str(refreshed),
        ], check=True, timeout=15, env=env)
        refreshed.replace(video)
        assert bridge("library_search_subtitles", source="Fixture caption", embedded=True, language="eng", media_ids=[id])["data"]["hits"] == []
        assert bridge("library_search_subtitles", source="Replacement caption", embedded=True, language="eng", media_ids=[id])["data"] == matches["data"]
        print("Embedded subtitle search reuses cached tracks and refreshes them when media changes")
    print("Player smoke passed (WAV, seek ranges, remux, MP4 and WebM previews, subtitles, conversion)")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="allonsy-player-") as directory:
        host = Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else None
        exercise_player(Path(sys.argv[1]).resolve(), Path(directory), host)
