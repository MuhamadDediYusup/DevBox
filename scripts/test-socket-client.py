#!/usr/bin/env python3
"""Check the CLI's Unix-socket failure boundaries using isolated fake peers."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time

binary = Path(sys.argv[1] if len(sys.argv) > 1 else '.build/socket-tests/debug/devboxctl').resolve()
with tempfile.TemporaryDirectory(prefix='dévbox-', dir='/tmp') as root:
    env = os.environ.copy()
    env.update(DEVBOX_HOME=root, HOMEBREW_PREFIX=root + '/brew', DEVBOX_DBNGIN_PLIST=root + '/none')
    path = Path(root) / 'helper/socket/devboxd.sock'
    path.parent.mkdir(parents=True)
    for mode in ['fragmented', 'reset', 'trickle']:
        listener = socket.socket(socket.AF_UNIX)
        listener.bind(str(path))
        listener.listen()
        listener.settimeout(3)
        received = []

        def serve():
            try:
                with listener.accept()[0] as peer, peer.makefile('rb') as stream:
                    peer.settimeout(3)
                    received.append(json.loads(stream.readline(8192)))
                    if mode == 'reset':
                        return
                    payload = json.dumps(dict(ok=True, message='isolated', nginx=True, dnsmasq=False,
                                              protocolVersion=2)).encode() + b'\n'
                    for byte in payload:
                        peer.sendall(bytes([byte]))
                        if mode == 'trickle':
                            time.sleep(.1)
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass

        thread = threading.Thread(target=serve)
        thread.start()
        start = time.monotonic()
        result = subprocess.run([str(binary), 'serve', 'status'], env=env,
                                capture_output=True, text=True, timeout=5)
        elapsed = time.monotonic() - start
        thread.join(timeout=5)
        listener.close()
        path.unlink()
        if result.returncode:
            raise AssertionError(f'{mode}: CLI exited {result.returncode}: {result.stderr}')
        if thread.is_alive():
            raise AssertionError(f'{mode}: peer was not disconnected')
        if not received or received[0].get('cmd') != 'status':
            raise AssertionError(f'{mode}: CLI never sent a status request to the isolated peer')
        daemon_line = next(line for line in result.stdout.splitlines() if line.strip().startswith('daemon '))
        expected = 'installed' if mode == 'fragmented' else 'not installed'
        if daemon_line.split(maxsplit=1)[1] != expected:
            raise AssertionError(f'{mode}: unexpected daemon status: {daemon_line.strip()}')
        if mode == 'trickle' and elapsed > 3:
            raise AssertionError(f'status deadline was reset by trickling bytes: {elapsed:.2f}s')
        print(f'PASS — CLI Unix socket {mode}, UTF-8 path, {elapsed:.2f}s')
