"""Exercise the production Raw TCP command inside a PTY and a loopback socket."""
import errno
import os
import pty
import select
import signal
import socket
import subprocess
import sys
import time


def read_until(fd, expected):
    data = b""
    deadline = time.monotonic() + 8
    while expected not in data:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
            raise AssertionError(f"terminal did not return {expected!r}: {data!r}")
        try:
            block = os.read(fd, 4096)
        except OSError as error:
            if error.errno == errno.EIO:
                block = b""
            else:
                raise
        if not block:
            raise AssertionError(f"terminal closed before {expected!r}: {data!r}")
        data += block
    return data


def check_session(user_exit):
    with socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        server.listen(1)
        server.settimeout(8)
        command = subprocess.check_output(
            [sys.argv[1], "--tcp", str(server.getsockname()[1])], text=True
        ).strip()
        settings_read, settings_write = os.pipe()
        pid, master = pty.fork()
        if pid == 0:
            os.close(settings_read)
            os.write(settings_write, subprocess.check_output(["/bin/stty", "-g"]))
            os.close(settings_write)
            os.execl("/bin/sh", "sh", "-c", "exec " + command)
        os.close(settings_write)
        original = os.read(settings_read, 8192).strip()
        os.close(settings_read)
        try:
            with server.accept()[0] as peer:
                peer.settimeout(8)
                payload = b"A\r\x03\x1b[C"
                os.write(master, payload)
                received = b""
                while len(received) < len(payload):
                    part = peer.recv(len(payload) - len(received))
                    if not part:
                        raise AssertionError("peer closed before receiving all test bytes")
                    received += part
                assert received == payload, received
                peer.sendall(b"probe-reply")
                displayed = read_until(master, b"probe-reply")
                assert payload not in displayed, "terminal echoed user input locally"
                if user_exit:
                    os.write(master, b"\x1d")
                    assert peer.recv(1) == b"", "exit key leaked into TCP"
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                child, status = os.waitpid(pid, os.WNOHANG)
                if child:
                    pid = None
                    expected = 130 if user_exit else 0
                    assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == expected, f"process status {status}"
                    restored = subprocess.check_output(["/bin/stty", "-g"], stdin=master).strip()
                    assert original == restored, f"termios changed: {original!r} -> {restored!r}"
                    break
                time.sleep(0.02)
            else:
                raise AssertionError("terminal session did not exit")
        finally:
            if pid:
                try:
                    os.killpg(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                os.waitpid(pid, 0)
            os.close(master)


check_session(user_exit=True)
check_session(user_exit=False)
print("PASS: loopback TCP raw input, CR, Ctrl+C, duplex, Ctrl+] exit, peer EOF and termios restore")
