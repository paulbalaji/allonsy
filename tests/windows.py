"""Exercise the process tree through the built Windows CLI and desktop engine."""

import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def wait_for_pid(path):
    for _ in range(100):
        if path.exists() and (value := path.read_text(encoding="ascii")):
            return int(value)
        time.sleep(0.05)
    raise AssertionError(f"Missing fixture PID: {path.name}")


def main():
    cli, engine, fake_downloader = (Path(path).resolve() for path in sys.argv[1:])
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.OpenProcess.argtypes = (wintypes.DWORD, wintypes.BOOL, wintypes.DWORD)
    kernel.OpenProcess.restype = wintypes.HANDLE
    kernel.WaitForSingleObject.argtypes = (wintypes.HANDLE, wintypes.DWORD)
    kernel.WaitForSingleObject.restype = wintypes.DWORD
    kernel.CloseHandle.argtypes = (wintypes.HANDLE,)

    with tempfile.TemporaryDirectory(prefix="allonsy-win-") as fixture:
        home = Path(fixture)
        tools = home / "tools"
        tools.mkdir()
        for name in ("yt-dlp.exe", "ffmpeg.exe", "deno.exe"):
            shutil.copyfile(fake_downloader, tools / name)
        env = dict(os.environ, HOME=fixture, XDG_STATE_HOME=fixture, PATH=f"{tools};{os.environ['PATH']}")

        def request(op, **data):
            result = subprocess.run([engine], input=json.dumps({"op": op, **data}), encoding="utf-8",
                                    capture_output=True, env=env, check=True, timeout=15)
            return json.loads(result.stdout)

        queued = request("enqueue", source="https://example.test/quiet")
        job_id = queued["data"]["id"]
        for action in ("pause", "cancel", "worker_crash"):
            if action != "pause":
                (home / "downloader").unlink()
                (home / "child").unlink()
            if action == "cancel":
                subprocess.run([cli, "queue", "resume", str(job_id)], env=env, check=True, timeout=15)
            elif action == "worker_crash":
                job_id = request("enqueue", source="https://example.test/recovery")["data"]["id"]
            with subprocess.Popen([cli, "queue", "run", str(job_id)], env=env) as run:
                tree = []
                pids = []
                try:
                    for name in ("downloader", "child"):
                        pid = wait_for_pid(home / name)
                        pids.append(pid)
                        process = kernel.OpenProcess(0x00100000, False, pid)  # SYNCHRONIZE
                        assert process
                        tree.append(process)
                    snapshot = request("snapshot")["data"]
                    active = snapshot["jobs"][-1]["job"]
                    assert snapshot["worker_active"] and active["status"] == "running"
                    if action == "cancel":
                        stale = request("cancel", id=job_id, attempt=active["attempt"] - 1)
                        assert not stale["ok"]
                    if action == "worker_crash":
                        (home / "previous-pids").write_text("\n".join(map(str, pids)), encoding="ascii")
                        following = request("enqueue", source="https://example.test/after-crash")["data"]["id"]
                        run.kill()
                    else:
                        assert request(action, id=job_id, attempt=active["attempt"])["ok"]
                    code = run.wait(timeout=12)
                    assert code != 0 if action == "worker_crash" else code == 0
                    if action == "worker_crash":
                        subprocess.run([cli, "queue", "run", str(following)], env=env, check=True, timeout=15)
                    for process in tree:
                        assert kernel.WaitForSingleObject(process, 5000) == 0
                    state = request("snapshot")["data"]
                    assert not state["worker_active"]
                    expected = {"pause": "paused", "cancel": "cancelled", "worker_crash": "failed"}
                    previous = next(view["job"] for view in state["jobs"] if view["job"]["id"] == job_id)
                    assert previous["status"] == expected[action]
                finally:
                    if run.poll() is None:
                        run.kill()
                    for process in tree:
                        kernel.CloseHandle(process)
    print("Windows queue locks, Job Object cancellation, and worker recovery passed")


if __name__ == "__main__":
    main()
