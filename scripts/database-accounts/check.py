import os
import pathlib
import shutil
import socket
import subprocess
import sys
import tempfile
import time

test_binary = sys.argv[1]


def available_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def check(command, **kwargs):
    result = subprocess.run(command, capture_output=True, text=True, **kwargs)
    if result.returncode:
        raise RuntimeError(f"{pathlib.Path(command[0]).name} exited {result.returncode}: {result.stderr[-1000:]}")
    return result


def postgresql(binary, auth):
    with tempfile.TemporaryDirectory(prefix="devbox-pg-", dir="/tmp") as scratch:
        root = pathlib.Path(scratch)
        data = root / "data"
        sock = root / "socket"
        data.mkdir()
        sock.mkdir()
        password = root / "initial-password"
        password.write_text("temporary-admin-pass\n")
        password.chmod(0o600)
        port = available_port()
        check([str(binary / "initdb"), "-D", str(data), "-U", "fixture_admin",
               "--auth-local=trust", f"--auth-host={auth}", "--pwfile", str(password)])
        started = False
        try:
            check([str(binary / "pg_ctl"), "-D", str(data), "-l", str(root / "postgres.log"),
                   "-o", f"-p {port} -h 127.0.0.1 -k {sock} -c log_statement=all", "-w", "start"])
            started = True
            result = check([test_binary, "postgresql", str(binary), str(data), str(port), auth])
            print(result.stdout, end="")
            log = (root / "postgres.log").read_text()
            assert "temporary_'\\pass:one" not in log and "temporary_'\\pass:two" not in log
            print("PASS: PostgreSQL general statement log does not contain the new passwords")
        finally:
            if started:
                check([str(binary / "pg_ctl"), "-D", str(data), "-m", "immediate", "-w", "stop"])


def mysql(binary, kind):
    scratch = pathlib.Path(tempfile.mkdtemp(prefix="devbox-mysql-", dir="/tmp"))
    data = scratch / "data"
    data.mkdir()
    sock = scratch / "db.sock"
    pid = scratch / "db.pid"
    log = scratch / "db.log"
    general = scratch / "general.log"
    port = available_port()
    basedir = binary.parent
    server = binary / ("mariadbd" if (binary / "mariadbd").exists() else "mysqld")
    client = binary / ("mariadb" if (binary / "mariadb").exists() else "mysql")
    started = False
    try:
        if kind == "mariadb":
            installer = next((binary / name for name in ("mariadb-install-db", "mysql_install_db")
                              if (binary / name).exists()), None)
            if not installer:
                print("SKIP: MariaDB initializer is unavailable")
                return
            check([str(installer), f"--basedir={basedir}", f"--datadir={data}",
                   "--auth-root-authentication-method=normal"], timeout=100)
        else:
            check([str(server), "--no-defaults", "--initialize-insecure",
                   f"--basedir={basedir}", f"--datadir={data}"], timeout=100)
        command = [str(server), "--no-defaults", f"--basedir={basedir}", f"--datadir={data}",
                   f"--port={port}", f"--socket={sock}", f"--pid-file={pid}", f"--log-error={log}",
                   f"--general-log-file={general}", "--general-log=ON", "--bind-address=127.0.0.1"]
        if kind == "mysql":
            check(command + ["--mysqlx=OFF", "--daemonize"], timeout=60)
            started = True
        else:
            process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                       start_new_session=True)
            started = True
            for _ in range(100):
                if process.poll() is not None:
                    raise RuntimeError("MariaDB exited during startup")
                with socket.socket() as probe:
                    if probe.connect_ex(("127.0.0.1", port)) == 0:
                        break
                time.sleep(0.1)
            else:
                raise RuntimeError("MariaDB did not start")
        result = check([test_binary, kind, str(binary), str(data), str(port)])
        print(result.stdout, end="")
        if general.exists():
            text = general.read_text()
            for password in ("temporary_'\\pass:one", "temporary_'\\pass:two"):
                assert password not in text and password.encode().hex() not in text.lower()
            print(f"PASS: {kind} general log does not contain the new passwords")
    finally:
        if started:
            subprocess.run([str(client), "--no-defaults", "-h", "127.0.0.1",
                            "-P", str(port), "-u", "root", "-e", "SHUTDOWN"],
                           capture_output=True, timeout=15)
            for _ in range(100):
                if not pid.exists():
                    break
                time.sleep(0.1)
        if pid.exists():
            print(f"FAIL: isolated {kind} is still running; fixture retained at {scratch}", file=sys.stderr)
            raise SystemExit(1)
        shutil.rmtree(scratch)


pg = pathlib.Path("/opt/homebrew/opt/postgresql@18/bin")
if not (pg / "initdb").exists():
    psql = shutil.which("psql")
    pg = pathlib.Path(psql).resolve().parent if psql else None
if pg and (pg / "initdb").exists() and (pg / "pg_ctl").exists():
    postgresql(pg, "scram-sha-256")
    postgresql(pg, "trust")
else:
    print("SKIP: PostgreSQL binaries are unavailable")

native = pathlib.Path(os.environ["DEVBOX_REAL_HOME"]) / "Library/Application Support/DevBox/shared"
for kind in ("mysql", "mariadb"):
    versions = sorted((native / kind).glob("*/bin"))
    path_client = shutil.which("mariadb" if kind == "mariadb" else "mysql")
    if path_client:
        versions.append(pathlib.Path(path_client).resolve().parent)
    binary = next((path for path in versions if (path / "mysqld").exists()
                   or (path / "mariadbd").exists()), None)
    if binary:
        mysql(binary, kind)
    else:
        print(f"SKIP: {kind} binaries are unavailable")
