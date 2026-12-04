"""Exercise the one-file phone transfer against the desktop engine's LAN socket."""

import ctypes
import errno
import json
import os
from pathlib import Path
import re
import socket
import struct
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.parse import quote, urlsplit
from urllib.request import ProxyHandler, Request, build_opener


def expect_closed(host, port):
    deadline = time.monotonic() + 6
    last_error = None
    while time.monotonic() < deadline:
        try:
            with socket.create_connection((host, port), timeout=0.4):
                pass
        except OSError as error:
            if error.errno == errno.ECONNREFUSED or getattr(error, "winerror", None) == 10061:
                return
            # Closing a listening socket can reset a handshake that had
            # already entered its backlog. Retry until a fresh connection is
            # refused. A timeout by itself cannot prove the socket closed.
            if not isinstance(error, (ConnectionResetError, TimeoutError)):
                raise
            last_error = error
        time.sleep(0.05)
    raise AssertionError(f"Phone transfer listener did not close at {host}:{port}") from last_error


def windows_listeners():
    # Windows can drop connection attempts to closed ports. Read the IPv4
    # LISTEN table directly so a timeout cannot be mistaken for teardown.
    get_table = ctypes.windll.iphlpapi.GetExtendedTcpTable
    dword = ctypes.c_uint32
    get_table.argtypes = [ctypes.c_void_p, ctypes.POINTER(dword), ctypes.c_int, dword, ctypes.c_int, dword]
    get_table.restype = dword
    size = dword()
    buffer = None
    for _ in range(4):
        status = get_table(buffer, ctypes.byref(size), 0, socket.AF_INET, 3, 0)  # TCP_TABLE_OWNER_PID_LISTENER
        if status == 0:
            break
        if status != 122:  # ERROR_INSUFFICIENT_BUFFER
            raise ctypes.WinError(status)
        buffer = ctypes.create_string_buffer(size.value)
    else:
        raise AssertionError("Windows TCP listener table kept changing size")
    count, = struct.unpack_from("=I", buffer)
    # MIB_TCPROW_OWNER_PID consists of six DWORD fields.
    row = struct.Struct("=6I")
    return {
        (socket.inet_ntoa(struct.pack("=I", address)), socket.ntohs(port & 0xffff))
        for _, address, port, _, _, _ in row.iter_unpack(buffer[4:4 + count * row.size])
    }


def share_listeners(share):
    url = urlsplit(share["endpoint"])
    return {(url.hostname, url.port), ("127.0.0.1", share["port"])}


def expect_share_closed(share):
    addresses = share_listeners(share)
    if os.name != "nt":
        for host, port in addresses:
            expect_closed(host, port)
        return
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        remaining = addresses & windows_listeners()
        if not remaining:
            return
        time.sleep(0.05)
    raise AssertionError(f"Phone transfer listeners stayed open at {remaining}")


def exercise_transfer(engine, directory):
    local_app_data = directory / "AppData"
    local_app_data.mkdir()
    env = dict(os.environ, HOME=str(directory), XDG_STATE_HOME=str(directory), LOCALAPPDATA=str(local_app_data))
    opener = build_opener(ProxyHandler({}))

    def bridge(op, **fields):
        result = subprocess.run(
            [str(engine)], input=json.dumps({"op": op, **fields}), env=env,
            encoding="utf-8", capture_output=True, check=True, timeout=10,
        )
        return json.loads(result.stdout)

    def expect_status(url, expected, **fields):
        try:
            response = opener.open(Request(url, **fields), timeout=4)
        except HTTPError as error:
            response = error
        with response:
            assert response.status == expected, (response.status, expected)
            return response.headers, response.read()

    def import_file(path, payload):
        path.write_bytes(payload)
        assert bridge("library_import", source=str(path))["ok"]
        return bridge("snapshot")["data"]["media"][-1]["id"]

    networks = bridge("transfer_interfaces")
    assert networks["ok"], networks
    assert not bridge("transfer_open", id=1, address="127.0.0.1")["ok"]
    if not networks["data"]:
        print("No private LAN interface available for phone transfer validation")
        return
    address = networks["data"][0]["address"]
    assert not bridge("transfer_open", id=999, address=address)["ok"]

    filename = "Field recording été.mp4"
    contents = b"phone transfer fixture"
    file_id = import_file(directory / filename, contents)
    separate_id = import_file(directory / "not shared.mp4", b"not part of the share")
    assert file_id != separate_id
    reply = bridge("transfer_open", id=file_id, address=address)
    assert reply["ok"], reply
    share = reply["data"]
    endpoint = share["endpoint"]
    url = urlsplit(endpoint)
    assert url.scheme == "http" and url.hostname == address and url.port != share["port"]
    assert re.fullmatch("/[a-f0-9]{32}", url.path) and re.fullmatch("[a-f0-9]{32}", share["stop_token"])
    assert url.path[1:] != share["stop_token"] and share["expires_in"] == 600
    try:
        if os.name == "nt":
            assert share_listeners(share) <= windows_listeners()
        headers, response = expect_status(endpoint, 200)
        assert response == contents and headers["Cache-Control"] == "no-store"
        assert headers["Content-Type"] == "application/octet-stream"
        assert headers["Content-Disposition"].endswith("filename*=UTF-8''" + quote(filename))
        assert expect_status(endpoint, 206, headers={"Range": "bytes=2-7"})[1] == contents[2:8]
        assert expect_status(endpoint, 416, headers={"Range": "bytes=999-"})[0]["Content-Range"] == f"bytes */{len(contents)}"
        headers, response = expect_status(endpoint, 200, method="HEAD")
        assert headers["Content-Length"] == str(len(contents)) and response == b""
        expect_status(endpoint, 405, method="POST")
        expect_status(endpoint, 404, headers={"Host": "localhost"})
        expect_status(endpoint, 404, headers={"Origin": "https://other.example"})
        expect_status(endpoint + "/not%20shared.mp4", 404)
        expect_status(endpoint.replace(url.path, "/" + share["stop_token"]), 404)
        assert not bridge("transfer_stop", port=share["port"], source=url.path[1:])["ok"]

        # A client trickling a header must not delay the stop operation.
        with socket.create_connection((url.hostname, url.port), timeout=3) as slow_client:
            slow_client.sendall(b"G")
            assert bridge("transfer_stop", port=share["port"], source=share["stop_token"])["ok"]
    finally:
        assert bridge("transfer_stop", port=share["port"], source=share["stop_token"])["ok"]

    expect_share_closed(share)

    # The share must also close if the desktop host exits without sending stop.
    owner = subprocess.run(
        [sys.executable, "-c", "import subprocess, sys; subprocess.run([sys.argv[1]], check=True)", str(engine)],
        input=json.dumps({"op": "transfer_open", "id": file_id, "address": address}),
        env=env, encoding="utf-8", capture_output=True, check=True, timeout=10,
    )
    owned = json.loads(owner.stdout)
    assert owned["ok"], owned
    expect_share_closed(owned["data"])

    missing = directory / "missing.mp4"
    missing_id = import_file(missing, b"removed after import")
    missing.unlink()
    missing.mkdir()
    assert not bridge("transfer_open", id=missing_id, address=address)["ok"]
    print("Phone transfer download, byte ranges, invalid requests, cancellation, and host exit passed")


if __name__ == "__main__":
    assert len(sys.argv) == 2, "usage: python3 tests/transfer.py path/to/allonsy-engine"
    with tempfile.TemporaryDirectory(prefix="allonsy-transfer-") as directory:
        exercise_transfer(Path(sys.argv[1]).resolve(), Path(directory))
