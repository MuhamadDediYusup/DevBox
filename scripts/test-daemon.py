#!/usr/bin/env python3
"""Exercise the built supervisor over an isolated Unix socket, without root."""
import os
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1] if len(sys.argv) > 1 else '.build/socket-tests/debug/devboxd').resolve()
with tempfile.TemporaryDirectory(prefix='devboxd-tést-', dir='/tmp') as root:
    env = os.environ.copy()
    env.update(DEVBOX_HOME=root, DEVBOX_USER=os.environ['USER'])
    process = subprocess.Popen([str(binary), '--serve'], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        path = Path(root) / 'helper/socket/devboxd.sock'
        for _ in range(100):
            if path.exists() or process.poll() is not None:
                break
            time.sleep(.02)
        if not path.exists():
            error = process.stderr.read().decode(errors='replace').strip() if process.poll() is not None else ''
            raise RuntimeError(f'daemon did not create its test socket. {error}')
        def connect():
            # bind creates the socket path before listen; wait for readiness.
            for _ in range(100):
                client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                client.settimeout(4)
                try:
                    client.connect(str(path))
                    return client
                except (ConnectionRefusedError, FileNotFoundError):
                    client.close()
                    if process.poll() is not None:
                        raise RuntimeError('daemon exited before listening')
                    time.sleep(.02)
            raise RuntimeError('daemon did not start listening')

        def request(payload):
            with connect() as client:
                client.sendall(payload + b'\n')
                return client.recv(4096)

        response = request(b'{"cmd":"ping"}')
        if b'"pong"' not in response:
            raise AssertionError(f'authorized peer did not receive pong: {response!r}')
        if json.loads(response).get('protocolVersion') != 2:
            raise AssertionError('daemon does not advertise selective service control')
        disabled = json.loads(request(b'{"cmd":"start","nginx":false,"dns":false}'))
        if not disabled['ok']:
            raise AssertionError(f'disabled service targets unexpectedly attempted to start: {disabled!r}')
        # Stream sockets may split one JSON line across multiple reads.
        with connect() as client:
            client.sendall(b'{"cmd":')
            time.sleep(.1)
            client.sendall(b'"ping"}\n')
            response = client.recv(4096)
        if b'"pong"' not in response:
            raise AssertionError(f'fragmented ping did not receive pong: {response!r}')

        invalid = request(b'{"cmd":"start","tld":"../bad","loopback":"0.0.0.0","httpPort":80,"httpsPort":443}')
        if b'"ok":false' not in invalid:
            raise AssertionError(f'daemon accepted unsafe start settings: {invalid!r}')

        # A forged pid file must never signal the daemon itself.
        (Path(root) / 'helper/run/nginx.pid').write_text(f'{process.pid}\n')
        request(b'{"cmd":"stop"}')
        if process.poll() is not None:
            raise AssertionError('daemon signaled a PID from an untrusted pid file')
        # An authenticated client that never sends a request cannot wedge the
        # supervisor permanently; a subsequent client must still get service.
        with connect() as stalled, connect() as client:
            time.sleep(.1)
            client.sendall(b'{"cmd":"ping"}\n')
            response = client.recv(4096)
        if b'"pong"' not in response:
            raise AssertionError(f'stalled peer prevented subsequent ping: {response!r}')
        print('PASS — daemon accepts the current user')
    finally:
        process.terminate()
        process.wait(timeout=5)
