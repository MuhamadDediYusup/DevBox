import http.client
import http.server
import json
import os
import pathlib
import shutil
import socket
import subprocess
import sys
import threading
import time

nginx = shutil.which("nginx")
if not nginx:
    print("SKIP: nginx is not installed")
    raise SystemExit(0)


class Upstream(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        keys = ["Origin", "Host", "X-Forwarded-Host", "X-Forwarded-Proto", "X-Forwarded-Port"]
        body = json.dumps({key: self.headers.get(key) for key in keys}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
threading.Thread(target=upstream.serve_forever, daemon=True).start()
sock = socket.socket()
sock.bind(("127.0.0.1", 0))
port = sock.getsockname()[1]
sock.close()
generated = subprocess.run([sys.argv[1], str(port), str(upstream.server_port)],
                           check=True, capture_output=True, text=True)
config = pathlib.Path(generated.stdout.strip())
subprocess.run([nginx, "-t", "-c", str(config)], check=True, capture_output=True, text=True)
server = subprocess.Popen([nginx, "-c", str(config), "-g", "daemon off;"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    def request(path, **headers):
        for _ in range(40):
            try:
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
                conn.request("GET", path, headers={"Host": "fixture.test", **headers})
                response = conn.getresponse()
                result = json.loads(response.read())
                conn.close()
                return result
            except ConnectionRefusedError:
                time.sleep(0.1)
        raise AssertionError("isolated nginx did not start")

    host = "fixture-random.trycloudflare.com"
    origin = "https://" + host
    same = {"X-Forwarded-Host": host, "Origin": origin, "Sec-Fetch-Site": "same-origin"}
    result = request("/_next/static/fixture.js", **same)
    assert result["Origin"] == "http://localhost"
    assert result["X-Forwarded-Host"] == host
    assert result["X-Forwarded-Proto"] == "https"
    assert result["X-Forwarded-Port"] == "443"
    print("PASS: same-origin Cloudflare Next assets receive the checked origin")

    result = request("/api/fixture", **same)
    assert result["Origin"] == origin and result["X-Forwarded-Host"] == host
    print("PASS: application routes retain the public Origin for Server Actions")

    for label, headers in [
        ("mismatched origin", {**same, "Origin": "https://other.trycloudflare.com"}),
        ("cross-site request", {**same, "Sec-Fetch-Site": "cross-site"}),
        ("invalid hostname", {**same, "X-Forwarded-Host": host + ".invalid"}),
        ("null origin", {**same, "Origin": "null"}),
        ("missing fetch metadata", {"X-Forwarded-Host": host, "Origin": origin}),
        ("cross-origin WebSocket", {"X-Forwarded-Host": host, "Origin": "https://other.trycloudflare.com",
                                    "Upgrade": "websocket"}),
    ]:
        result = request("/_next/static/fixture.js", **headers)
        assert result["Origin"] == headers["Origin"] and result["X-Forwarded-Host"] == "fixture.test", label
        print("PASS:", label, "is not rewritten")

    result = request("/_next/hmr", **{"X-Forwarded-Host": host, "Origin": origin, "Upgrade": "websocket"})
    assert result["Origin"] == "http://localhost" and result["X-Forwarded-Host"] == host
    print("PASS: same-origin WebSocket handshake is supported")

    result = request("/_next/static/fixture.js")
    assert result["Origin"] is None and result["X-Forwarded-Host"] == "fixture.test"
    assert result["X-Forwarded-Proto"] == "http" and result["X-Forwarded-Port"] == str(port)
    print("PASS: ordinary local requests keep their existing headers")
finally:
    server.terminate()
    try:
        server.wait(timeout=8)
    except subprocess.TimeoutExpired:
        server.kill()
        server.wait()
    upstream.shutdown()
