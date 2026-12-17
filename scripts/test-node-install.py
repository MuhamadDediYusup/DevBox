#!/usr/bin/env python3
"""Optional network integration: install an official Node archive in a temp root."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1] if len(sys.argv) > 1 else '.build/debug/devboxctl').resolve()
version = os.environ.get('DEVBOX_TEST_NODE_VERSION', '22.20.0')
with tempfile.TemporaryDirectory(prefix='devbox-node-test-') as root:
    env = os.environ.copy()
    env['DEVBOX_HOME'] = root
    install = subprocess.run([str(binary), 'node', 'install', version], env=env,
                             text=True, capture_output=True, timeout=240)
    executable = Path(root) / 'runtime' / 'node' / version / 'bin' / 'node'
    if install.returncode or not executable.is_file():
        raise AssertionError(f'Node install failed ({install.returncode}):\n{install.stdout}\n{install.stderr}')
    actual = subprocess.run([str(executable), '--version'], text=True, capture_output=True,
                            check=True, timeout=10).stdout.strip()
    if actual != f'v{version}':
        raise AssertionError(f'Unexpected Node version: {actual}')
    print(f'PASS — installed and ran Node {actual} in an isolated directory')
