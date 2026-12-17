#!/usr/bin/env python3
"""Launch a separate app with isolated real engines, then request normal AppKit quit.

Uses installed binaries read-only. All data, config, ports and discovery roots
belong to a temporary DEVBOX_HOME; existing DevBox/Herd/DBngin services are excluded.
Requires a logged-in macOS desktop session. Does not register a login item.
"""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import uuid

app = Path(sys.argv[1] if len(sys.argv) > 1 else 'build/DevBox-startup.app').resolve()
binary = app / 'Contents/MacOS/DevBox'
installed = Path.home() / 'Library/Application Support/DevBox'


def port_open(port):
    try:
        with socket.create_connection(('127.0.0.1', port), timeout=.2):
            return True
    except OSError:
        return False


def free_port():
    with socket.socket() as connection:
        connection.bind(('127.0.0.1', 0))
        return connection.getsockname()[1]


def quit_app(process):
    command = '''ObjC.import('AppKit');
    function run(argv) {
        const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(argv[0]));
        if (app.isNil() || !app.terminate) throw Error('Could not request app termination');
    }'''
    subprocess.run(['/usr/bin/osascript', '-l', 'JavaScript', '-e', command, str(process.pid)],
                   check=True, capture_output=True, timeout=15)
    process.wait(timeout=100)
    if process.returncode:
        raise AssertionError(f'App exited {process.returncode}')


with tempfile.TemporaryDirectory(prefix='dv-life-', dir='/tmp') as temporary:
    root = Path(temporary).resolve()
    env = os.environ.copy()
    env.update(DEVBOX_HOME=str(root), HOMEBREW_PREFIX=str(root / 'brew'),
               DEVBOX_DBNGIN_PLIST=str(root / 'missing-dbngin.plist'))
    for name in ['runtime', 'runtime/php', 'config/php/8.4', 'Sites']:
        (root / name).mkdir(parents=True, exist_ok=True)
    (root / 'Sites/lifecycle').mkdir()
    (root / 'Sites/lifecycle/index.html').write_text('DevBox isolated lifecycle test')
    records = []
    for kind in ['redis', 'mysql', 'postgresql']:
        candidates = sorted((installed / 'shared' / kind).glob('*/bin'))
        if not candidates:
            raise RuntimeError(f'No installed {kind} binary available for integration')
        source = candidates[-1].parent
        target = root / 'shared' / kind / source.name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.symlink_to(source, target_is_directory=True)
        name = f'lifecycle-{kind}'
        records.append(dict(id=str(uuid.uuid4()).upper(), name=name, engine=f'{kind}-{source.name}',
                            port=free_port(), dataDir=str(root / 'Engines' / f'{kind}-{source.name}' / name)))
    for name in ['php84', 'php84-fpm']:
        (root / 'runtime/php' / name).symlink_to(installed / 'runtime/php' / name)
    (root / 'runtime/nginx').symlink_to(installed / 'runtime/nginx')
    (root / 'config/php/8.4/php.ini').write_text('memory_limit=128M\n')
    http_port, https_port = free_port(), free_port()
    (root / 'instances.json').write_text(json.dumps(records))
    (root / 'webserver.json').write_text(json.dumps(dict(tld='test', loopback='127.0.0.1',
        httpPort=http_port, httpsPort=https_port, paths=[str(root / 'Sites')], linked={}, defaultPHP='8.4', phpPins={},
        secured=[], dnsEnabled=False, proxies={}, aliases={})))
    preferences = dict(startOnOpen=False, nginx=True, dns=False, phpVersions=['8.4'],
                       databaseIDs=[f"devbox-{record['id']}" for record in records], brewPHPVersions=[])
    preferences_path = root / 'services.json'
    log_path = root / 'app.log'
    process = None
    try:
        with log_path.open('w') as log:
            preferences_path.write_text(json.dumps(preferences))
            process = subprocess.Popen([str(binary)], env=env, stdout=log, stderr=log)
            time.sleep(3)
            assert process.poll() is None, 'App failed during launch'
            assert not any(port_open(record['port']) for record in records), 'Opt-out started a database'
            assert not port_open(http_port), 'Opt-out started nginx'
            quit_app(process)
            print('PASS — opt-out app launch starts no service and quits normally')

            preferences['startOnOpen'] = True
            preferences_path.write_text(json.dumps(preferences))
            process = subprocess.Popen([str(binary)], env=env, stdout=log, stderr=log)
            deadline = time.monotonic() + 120
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise AssertionError('App exited during startup')
                if all(port_open(record['port']) for record in records) and port_open(http_port):
                    break
                time.sleep(.2)
            else:
                raise AssertionError('Selected services did not become ready')
            php_socket = root / 'run/php84.sock'
            with socket.socket(socket.AF_UNIX) as connection:
                connection.connect(str(php_socket))
            mysql_record = next(record for record in records if record['engine'].startswith('mysql-'))
            mysql_log = Path(mysql_record['dataDir']) / 'mysqld.log'
            mysql_output = mysql_log.read_text(errors='replace')
            assert 'ready for connections' in mysql_output, 'MySQL did not report readiness'
            assert 'Plugin mysqlx reported' not in mysql_output, 'MySQL X socket/port conflict was logged'
            print('PASS — selected nginx, PHP, Redis, MySQL and PostgreSQL start on app launch')
            quit_app(process)
            assert not any(port_open(record['port']) for record in records), 'Database listener survived normal quit'
            assert not port_open(http_port), 'nginx listener survived normal quit'
            assert not php_socket.exists(), 'PHP socket survived normal quit'
            print('PASS — normal AppKit quit stops every isolated service before exit')
    except Exception:
        print(log_path.read_text(), file=sys.stderr)
        for path in (root / 'Log').glob('*.log'):
            print(f'{path.name}: {path.read_text(errors="replace")[-1500:]}', file=sys.stderr)
        for record in records:
            for path in Path(record['dataDir']).glob('*.log'):
                print(f'{path.name}: {path.read_text(errors="replace")[-1500:]}', file=sys.stderr)
        raise
    finally:
        if process is not None and process.poll() is None:
            # Request app cleanup rather than SIGTERM, which bypasses AppKit quit.
            try:
                quit_app(process)
            except Exception as error:
                print(f'Cleanup needs attention at {root}: {error}', file=sys.stderr)
                # Preserve data/logs if service shutdown could not be established.
                subprocess.run([str(app / 'Contents/MacOS/devboxctl'), 'service', 'stop-all'],
                               env=env, timeout=120, check=False)
                process.kill()
                process.wait(timeout=5)
