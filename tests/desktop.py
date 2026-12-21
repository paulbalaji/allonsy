"""Verify the desktop engine and CLI use the same state through their entry points."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import wave


def main():
    cli, engine = (Path(path).resolve() for path in sys.argv[1:])
    with tempfile.TemporaryDirectory(prefix="allonsy-desktop-") as directory:
        env = dict(os.environ, HOME=directory, XDG_STATE_HOME=directory)

        def run_cli(*args):
            return subprocess.check_output([str(cli), *args], env=env, encoding="utf-8")

        def request(op, **fields):
            result = subprocess.run(
                [str(engine)], input=json.dumps({"op": op, **fields}),
                capture_output=True, encoding="utf-8", env=env, check=True,
            )
            return json.loads(result.stdout)

        empty = request("snapshot")["data"]
        assert empty["jobs"] == [] and empty["worker_active"] is False
        setup = request("setup_status")["data"]
        assert setup["platform"] == {"darwin": "macos", "win32": "windows", "linux": "linux"}[sys.platform]
        assert isinstance(setup["manager_available"], bool)
        assert set(setup["missing"]) <= {"yt-dlp", "FFmpeg", "ffprobe", "Deno"}
        assert not list(Path(directory).rglob("setup.lock"))
        if os.name != "nt":
            import fcntl
            with (Path(directory) / "allonsy" / "runner.lock").open("a") as worker:
                fcntl.flock(worker, fcntl.LOCK_EX | fcntl.LOCK_NB)
                assert request("snapshot")["data"]["worker_active"] is True
        run_cli("queue", "add", "hHAziowW_Vg")
        first = request("snapshot")["data"]["jobs"][0]["job"]
        assert first["sources"] == ["hHAziowW_Vg"]
        assert first["status"] == "queued"

        assert request("profile_save", name="Music", options={"audio_format": "opus"})["ok"]
        assert run_cli("profile", "list").strip() == "Music"
        queued = request("enqueue", source=" https://example.com/video ", profile="Music")
        second = request("snapshot")["data"]["jobs"][1]["job"]
        assert second["id"] == queued["data"]["id"]
        assert second["options"]["audio_format"] == "opus"
        assert "https://example.com/video" in run_cli("queue", "list")

        failed = request("enqueue", source="   ")
        assert not failed["ok"] and "Enter a video URL" in failed["message"]
        assert request("subscription_add", name="Videos", source="https://example.com/feed", profile="Music")["ok"]
        assert "Videos" in run_cli("subscription", "list")
        assert not request("profile_remove", name="Music")["ok"]
        assert request("remove", id=second["id"])["ok"]
        assert len(request("snapshot")["data"]["jobs"]) == 1

        rejected = request("enqueue_batch", sources=["https://example.com/first", " "], profile="Music")
        assert not rejected["ok"]
        assert len(request("snapshot")["data"]["jobs"]) == 1
        batch = request("enqueue_batch", sources=[" https://example.com/first ", "https://example.com/second"], profile="Music")
        assert batch["ok"]
        jobs = [view["job"] for view in request("snapshot")["data"]["jobs"]][1:]
        assert [job["id"] for job in jobs] == batch["data"]["ids"]
        assert [job["sources"] for job in jobs] == [["https://example.com/first"], ["https://example.com/second"]]
        assert all(job["options"]["audio_format"] == "opus" and job["status"] == "queued" for job in jobs)
        run_cli("profile", "set", "Host profile", "--match-host", "MEDIA.example.com", "--container", "webm")
        mapped = request("enqueue_batch", sources=["https://media.example.com/video", "https://other.example.com/video"])
        assert mapped["ok"]
        current = [view["job"] for view in request("snapshot")["data"]["jobs"]][-2:]
        assert [job["options"]["container"] for job in current] == ["webm", None]
        run_cli("profile", "set", "Path profile", "--match-url", "https://media.example.com/series/*", "--container", "mp4")
        specific = request("enqueue_batch", sources=[
            "https://media.example.com/series/one",
            "https://media.example.com/other",
            "https://media.example.com@other.example.com/series/one",
            "https://media.example.com/series/%2e%2e/other",
        ])
        assert specific["ok"]
        current = [view["job"] for view in request("snapshot")["data"]["jobs"]][-4:]
        assert [job["options"]["container"] for job in current] == ["mp4", "webm", None, "webm"]
        assert request("profile_remove", name="Path profile")["ok"]
        assert request("profile_remove", name="Host profile")["ok"]

        name = " AAC settings "
        run_cli("profile", "set", name, "--audio", "aac")
        stored = request("snapshot")["data"]["profiles"][1]
        assert stored["name"] == name and stored["options"]["audio_format"] == "aac"
        stored["options"]["rate_limit"] = "2M"
        assert request("profile_save", **stored)["ok"]
        assert run_cli("profile", "list").splitlines() == ["Music", name]
        changed = json.loads(run_cli("profile", "show", name))
        assert changed["audio_format"] == "aac" and changed["rate_limit"] == "2M"

        response = request(
            "enqueue", source="hHAziowW_Vg", profile=name,
            options={"format": "137+bestaudio/137"}, disable_audio_extraction=True,
        )
        video = request("snapshot")["data"]["jobs"][-1]["job"]
        assert video["id"] == response["data"]["id"]
        assert video["options"]["format"] == "137+bestaudio/137"
        assert video["options"]["audio_format"] is None and video["options"]["rate_limit"] == "2M"
        assert request("profile_remove", name=name)["ok"]
        assert run_cli("profile", "list").splitlines() == ["Music"]

        run_cli("subscription", "add", " Feed ", "https://example.com/feed")
        assert request("subscription_active", name=" Feed ", enabled=False)["ok"]
        assert "Enable checks for subscription ' Feed ' first" in request("subscription_reconcile", name=" Feed ")["message"]
        assert request("subscription_remove", name=" Feed ")["ok"]
        assert [sub["name"] for sub in request("snapshot")["data"]["subscriptions"]] == ["Videos"]
        assert request("subscription_auto_check", enabled=True)["ok"]
        assert request("snapshot")["data"]["auto_check_subscriptions"] is True

        path = Path(directory) / "Imported résumé.mp4"
        path.write_bytes(b"fixture")
        run_cli("library", "import", str(path))
        assert request("library_import", source=str(path))["ok"]
        files = request("snapshot")["data"]["media"]
        assert len(files) == 1
        assert Path(files[0]["path"]).resolve() == path.resolve() and files[0]["job_id"] is None
        assert request("library_tags", id=files[0]["id"], tags=" Coast, field notes, coast ")["ok"]
        run_cli("library", "favorite", str(files[0]["id"]), "on")
        updated = request("snapshot")["data"]["media"][0]
        assert updated["favorite"] and updated["tags"] == ["Coast", "field notes"]
        assert files[0]["path"] in run_cli("library", "list", "field notes")
        run_cli("library", "note", str(files[0]["id"]), "Recorded at high tide.")
        assert files[0]["path"] in run_cli("library", "list", "high tide")
        caption = path.with_suffix(".en-US.vtt")
        caption.write_text(
            "WEBVTT\n\nNOTE hidden words\n\n00:00:02.500 --> 00:00:04.000\nA coastal survey\n",
            encoding="utf-8",
        )
        matches = request("library_search_subtitles", source="COASTAL SURVEY")["data"]
        assert matches == json.loads(run_cli("library", "search-subtitles", "coastal survey"))
        assert matches == [{"id": files[0]["id"], "track": caption.name, "seconds": 2.5}]
        assert request("library_search_subtitles", source="hidden words")["data"] == []
        assert request("library_search_subtitles", source="coastal survey", language="en")["data"] == matches
        assert request("library_search_subtitles", source="coastal survey", language="fr")["data"] == []
        media_id = files[0]["id"]
        state_file = Path(directory) / "allonsy" / "state.json"
        state_before_playback = state_file.read_bytes()
        assert request("playback_details", id=media_id)["data"]["position_ms"] == 0
        assert request("playback_position", id=media_id, position_ms=2500)["ok"]
        assert json.loads(run_cli("library", "bookmarks")) == []
        assert request("playback_bookmark", id=media_id, position_ms=1250, name=" Tide notes ")["ok"]
        assert request("playback_bookmark", id=media_id, position_ms=6000, name="Harbour")["ok"]
        assert request("playback_position", id=99999, position_ms=2500)["ok"] is False
        assert request("playback_bookmark", id=media_id, position_ms=1000, name="  ")["ok"] is False
        saved = request("playback_details", id=media_id)["data"]
        assert saved["position_ms"] == 2500
        assert [mark["position_ms"] for mark in saved["bookmarks"]] == [1250, 6000]
        assert json.loads(run_cli("library", "bookmarks", "TIDE")) == [
            {"id": media_id, "position_ms": 1250, "label": "Tide notes"},
        ]
        assert request("playback_bookmark", id=media_id, position_ms=6000, name=None)["ok"]
        assert len(request("playback_details", id=media_id)["data"]["bookmarks"]) == 1
        assert state_file.read_bytes() == state_before_playback
        copy = Path(directory) / "Copy.mp4"
        copy.write_bytes(b"fixture")
        run_cli("library", "import", str(copy))
        metrics = request("library_metrics")["data"]
        assert metrics == json.loads(run_cli("library", "metrics"))
        assert metrics["available"] == 2 and metrics["bytes"] == 14
        assert len(metrics["duplicates"]) == 1
        assert metrics["duplicates"][0]["ids"][0] == files[0]["id"]
        modified_at = 1_753_188_000
        os.utime(path, (modified_at, modified_at))
        copy.unlink()
        assert request("library_dates")["data"] == [{"id": files[0]["id"], "modified_at": modified_at}]
        run_cli("library", "forget", str(metrics["duplicates"][0]["ids"][1]))
        exported = Path(directory) / "library.json"
        assert request("library_export", output=str(exported))["ok"]
        assert json.loads(exported.read_text(encoding="utf-8")) == json.loads(run_cli("library", "export"))
        assert not request("library_export", output=str(exported))["ok"]
        backup = Path(directory) / "backup.json"
        archive_name = "archive-" + hashlib.sha256(b"Videos\0https://example.com/feed").hexdigest() + ".txt"
        (Path(directory) / "allonsy" / archive_name).write_text("youtube example-media\n", encoding="utf-8")
        run_cli("backup", "save", str(backup))
        legacy = json.loads(backup.read_text(encoding="utf-8"))
        assert legacy["version"] == 1 and "playback" not in legacy
        portable = Path(directory) / "backup-portable.json"
        portable_cli = Path(directory) / "backup-portable-cli.json"
        assert request("backup_save", output=str(portable), include_playback=True)["ok"]
        run_cli("backup", "save-portable", str(portable_cli))
        carried = json.loads(portable.read_text(encoding="utf-8"))
        assert carried == json.loads(portable_cli.read_text(encoding="utf-8"))
        assert carried["version"] == 2 and carried["playback"] == [{
            "id": media_id, "path": updated["path"], "position_ms": 2500,
            "bookmarks": [{"position_ms": 1250, "label": "Tide notes"}],
        }]
        original = env["XDG_STATE_HOME"]
        env["XDG_STATE_HOME"] = str(Path(directory) / "restored")
        assert request("backup_restore", source=str(backup))["ok"]
        restored_archive = Path(env["XDG_STATE_HOME"]) / "allonsy" / archive_name
        assert restored_archive.read_text(encoding="utf-8") == "youtube example-media\n"
        restored_archive.unlink()
        assert request("backup_restore", source=str(backup))["ok"]
        assert restored_archive.read_text(encoding="utf-8") == "youtube example-media\n"
        restored = request("snapshot")["data"]
        assert [profile["name"] for profile in restored["profiles"]] == ["Music"]
        assert [source["name"] for source in restored["subscriptions"]] == ["Videos"]
        assert restored["subscriptions"][0]["enabled"] is False
        assert len(restored["media"]) == 1 and restored["media"][0]["tags"] == ["Coast", "field notes"]
        assert restored["media"][0]["notes"] == "Recorded at high tide."
        restored_id = restored["media"][0]["id"]
        assert restored_id != media_id
        assert request("playback_details", id=restored_id)["data"]["position_ms"] == 0
        assert request("backup_restore", source=str(portable))["ok"]
        restored_playback = request("playback_details", id=restored_id)["data"]
        assert restored_playback == {**carried["playback"][0], "id": restored_id}
        assert request("playback_position", id=restored_id, position_ms=4000)["ok"]
        assert request("playback_bookmark", id=restored_id, position_ms=1250, name="My local note")["ok"]
        run_cli("backup", "restore", str(portable_cli))
        assert request("playback_details", id=restored_id)["data"] == {
            **restored_playback, "position_ms": 4000,
            "bookmarks": [{"position_ms": 1250, "label": "My local note"}],
        }
        env["XDG_STATE_HOME"] = str(Path(directory) / "restored-invalid")
        broken = Path(directory) / "backup-invalid-playback.json"
        entries = [dict(carried["playback"][0], position_ms=40_000_000_000)]
        broken.write_text(json.dumps(dict(carried, playback=entries)), encoding="utf-8")
        assert not request("backup_restore", source=str(broken))["ok"]
        assert request("snapshot")["data"]["media"] == []
        broken.write_text(json.dumps(dict(carried, playback=carried["playback"] * 2)), encoding="utf-8")
        assert not request("backup_restore", source=str(broken))["ok"]
        assert request("snapshot")["data"]["media"] == []
        env["XDG_STATE_HOME"] = str(Path(directory) / "restored-moved")
        moved = Path(directory) / "Relocated library"
        moved.mkdir()
        moved_media = moved / path.name
        moved_media.write_bytes(path.read_bytes())
        run_cli("library", "import", str(moved_media))
        moved_id = request("snapshot")["data"]["media"][0]["id"]
        assert request("playback_bookmark", id=moved_id, position_ms=500, name="Local marker")["ok"]
        before_move = request("snapshot")["data"]
        wrong_root = request("backup_restore", source=str(portable), old_root=str(path.parent / "wrong"), new_root=str(moved))
        assert not wrong_root["ok"] and "No library paths matched" in wrong_root["message"]
        assert request("snapshot")["data"] == before_move
        old_root = path.parent.resolve()
        run_cli("backup", "restore-moved", str(portable), old_root.as_posix(), moved.resolve().as_posix())
        moved_catalog = request("snapshot")["data"]["media"]
        assert len(moved_catalog) == 1, (carried["media"], old_root, moved_catalog)
        assert request("playback_details", id=moved_id)["data"]["bookmarks"] == [
            {"position_ms": 500, "label": "Local marker"}, {"position_ms": 1250, "label": "Tide notes"},
        ]
        if os.name == "nt":
            alternate = Path(directory) / "backup-alternate-separators.json"
            media = [dict(record, path=Path(record["path"]).as_posix()) for record in legacy["media"]]
            alternate.write_text(json.dumps(dict(legacy, media=media)), encoding="utf-8")
            env["XDG_STATE_HOME"] = original
            before = request("snapshot")["data"]["media"]
            run_cli("backup", "restore", str(alternate))
            assert request("snapshot")["data"]["media"] == before
        env["XDG_STATE_HOME"] = str(Path(directory) / "restore-with-existing-profile")
        run_cli("profile", "set", "Music", "--before-download", sys.executable)
        assert request("subscription_auto_check", enabled=True)["ok"]
        assert request("backup_restore", source=str(backup))["ok"]
        run_cli("subscription", "run")
        assert not request("subscription_run", name="Videos")["ok"]
        assert not request("subscription_reconcile", name="Videos")["ok"]
        safe = request("snapshot")["data"]
        assert safe["jobs"] == [] and safe["auto_check_subscriptions"] is True
        assert safe["profiles"][0]["options"]["before_download"]
        assert request("subscription_active", name="Videos", enabled=True)["ok"]
        assert request("snapshot")["data"]["subscriptions"][0]["enabled"] is True
        env["XDG_STATE_HOME"] = original
        if os.environ.get("ALLONSY_TEST_FFPROBE") == "1":
            assert json.loads(run_cli("library", "search-embedded-subtitles", "coastal survey", "*", "résumé")) == {
                "complete": True, "hits": matches,
            }
            tone = Path(directory) / "Metadata fixture.wav"
            with wave.open(str(tone), "wb") as output:
                output.setparams((1, 2, 8000, 8000, "NONE", "not compressed"))
                output.writeframes(bytes(16000))
            run_cli("library", "import", str(tone))
            media_id = request("snapshot")["data"]["media"][-1]["id"]
            metadata = request("library_metadata", id=media_id)["data"]
            assert metadata == json.loads(run_cli("library", "metadata", str(media_id)))
            assert metadata["format"]["format_name"] == "wav"
            assert metadata["streams"][0]["codec_name"] == "pcm_s16le"
            assert metadata["streams"][0]["channels"] == 1
            print("FFprobe metadata is available through both the CLI and desktop engine")

        # Bookmark search follows playback order and skips forgotten or replaced media.
        state = Path(directory) / "bookmark-search" / "allonsy"
        state.mkdir(parents=True)
        env["XDG_STATE_HOME"] = str(state.parent)
        media = [{"id": i, "path": str(state / f"{i}.mkv")} for i in range(1, 5)]
        entries = [dict(item, bookmarks=[{"position_ms": 1, "label": "Note"}]) for item in reversed(media)]
        (state / "playback.json").write_text(json.dumps({"version": 1, "entries": entries}))
        del media[2]
        media[1]["path"] = str(state / "new.mkv")
        (state / "state.json").write_text(json.dumps({"version": 1, "next_id": 5, "media": media}))
        hits = json.loads(run_cli("library", "bookmarks", "note"))
        assert [hit["id"] for hit in hits] == [4, 1]
        assert request("library_search_bookmarks", source="note")["data"] == hits
        filtered = state.parent / "filtered.json"
        run_cli("backup", "save-portable", str(filtered))
        assert [item["id"] for item in json.loads(filtered.read_text(encoding="utf-8"))["playback"]] == [4, 1]
        print("Desktop engine and CLI share queue, profiles, subscriptions, and library")


if __name__ == "__main__":
    main()
