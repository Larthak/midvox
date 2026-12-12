"""Low-memory Cobalt and yt-dlp session adapter for the local BotGuard provider."""

import atexit
import html
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


HOST = os.getenv("YT_SESSION_HOST", "127.0.0.1")
PORT = int(os.getenv("YT_SESSION_PORT", "8081"))
PROXY = os.getenv("COBALT_PROXY_URL", "").strip()
TOKEN_TTL = max(30, int(os.getenv("YT_SESSION_TTL", "240")))
# Keep this major version in sync with bgutil-ytdlp-pot-provider in
# bot/requirements.txt. The plugin refuses a server with a different major.
PLUGIN_VERSION = os.getenv("YT_SESSION_PLUGIN_VERSION", "2.0.2")
WARP_PROXY_FILE = "/tmp/midvox-warp-proxy.txt"
# The Rust provider has a long-lived server mode that keeps one initialised
# BotGuard VM. Shelling out for every token works but pays the full challenge
# each time (~15s on this container), so the adapter front-ends the server and
# keeps the version handshake area stable.
BGUTIL_HOST = os.getenv("YT_BGUTIL_HOST", "127.0.0.1")
BGUTIL_PORT = int(os.getenv("YT_BGUTIL_PORT", "4416"))
BGUTIL_URL = f"http://{BGUTIL_HOST}:{BGUTIL_PORT}"
# Set YT_BGUTIL_SERVER=0 to fall back to one process per token without a code
# change if the resident provider ever exceeds this instance's memory budget.
BGUTIL_SERVER_ENABLED = (
    os.getenv("YT_BGUTIL_SERVER", "1").strip().lower()
    not in ("0", "false", "no", "off")
)
USER_AGENT = (
    os.getenv("MIDVOX_BROWSER_USER_AGENT")
    or os.getenv("DISCORD_USER_AGENT")
    or "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"
)

_cached = {}
_lock = threading.Lock()
_server_process = None
_server_ready = False
_shutting_down = False


def _youtube_opener(proxy=""):
    handlers = []
    if proxy:
        handlers.append(urllib.request.ProxyHandler({"http": proxy, "https": proxy}))
    return urllib.request.build_opener(*handlers)


def _visitor_data(proxy=""):
    request = urllib.request.Request(
        "https://www.youtube.com/",
        headers={"User-Agent": USER_AGENT, "Accept-Language": "en-US,en;q=0.9"},
    )
    page = _youtube_opener(proxy).open(request, timeout=25).read().decode("utf-8", "replace")
    for pattern in (r'"VISITOR_DATA":"([^"]+)"', r'"visitorData":"([^"]+)"'):
        match = re.search(pattern, page)
        if match:
            return html.unescape(json.loads(f'"{match.group(1)}"'))
    raise RuntimeError("YouTube response did not contain visitor data")


def _provider_ping():
    try:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        opener.open(f"{BGUTIL_URL}/ping", timeout=1).read()
        return True
    except Exception:
        return False


# The yt-dlp plugin abandons a token request after 20 seconds, so leave a
# little room for the one-shot fallback instead of blocking past that budget.
def _provider_post(payload, timeout=18):
    request = urllib.request.Request(
        f"{BGUTIL_URL}/get_pot",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    # The provider is loopback-only; never let an inherited proxy env route it.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    return json.load(opener.open(request, timeout=timeout))


def _start_provider_server():
    global _server_process, _server_ready
    if not BGUTIL_SERVER_ENABLED or not shutil.which("bgutil-pot"):
        return
    child_env = {
        key: value for key, value in os.environ.items()
        if key.upper() not in {
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
            "GLOBAL_AGENT_HTTP_PROXY",
        }
    }
    child_env.setdefault("RUST_LOG", "warn")
    # Keep the provider cache in the writable tmpfs; the container's home
    # directory is not guaranteed to persist across a restart.
    child_env.setdefault("CACHE_DIR", "/tmp/midvox-bgutil-cache")
    try:
        _server_process = subprocess.Popen(
            [
                "bgutil-pot", "server",
                "--host", BGUTIL_HOST,
                "--port", str(BGUTIL_PORT),
            ],
            stdout=sys.stderr,
            stderr=sys.stderr,
            env=child_env,
        )
    except Exception as error:
        print(
            f"[yt-session] provider server failed to start: {type(error).__name__}",
            flush=True,
        )
        _server_process = None
        return
    for _ in range(40):
        if _provider_ping():
            _server_ready = True
            print(f"[yt-session] provider server ready on {BGUTIL_URL}", flush=True)
            return
        if _server_process.poll() is not None:
            print("[yt-session] provider server exited; using one-shot mints", flush=True)
            _server_process = None
            return
        time.sleep(0.5)
    print("[yt-session] provider server is slow to start; using one-shot mints", flush=True)


def _stop_provider_server():
    global _server_process, _shutting_down
    _shutting_down = True
    process = _server_process
    _server_process = None
    if process is not None and process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()


def _provider_supervisor():
    global _server_ready
    if not BGUTIL_SERVER_ENABLED:
        return
    while not _shutting_down:
        if _server_process is None or _server_process.poll() is not None:
            _server_ready = False
            _start_provider_server()
        elif not _server_ready and _provider_ping():
            # A transient request error disabled the fast path; the server
            # itself is still healthy, so put it back in front.
            _server_ready = True
            print("[yt-session] provider server recovered", flush=True)
        time.sleep(30)


def _generate_cli(binding="", proxy=PROXY):
    content_binding = (binding or "").strip() or _visitor_data(proxy)
    command = ["bgutil-pot", "--content-binding", content_binding]
    if proxy:
        command.extend(["--proxy", proxy])
    completed = subprocess.run(
        command,
        check=True,
        capture_output=True,
        text=True,
        timeout=90,
        env={
            key: value for key, value in os.environ.items()
            if key.upper() not in {
                "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                "GLOBAL_AGENT_HTTP_PROXY",
            }
        },
    )
    result = json.loads(completed.stdout)
    token = result.get("poToken") or result.get("po_token")
    if not token:
        raise RuntimeError("BotGuard provider returned no PoToken")
    return {
        "poToken": token,
        "contentBinding": content_binding,
        "potoken": token,
        "visitor_data": content_binding,
        "updated": int(time.time()),
    }


# Fields the Rust provider understands. Forwarding only these keeps a future
# yt-dlp plugin from sending a field the server rejects with a 422 and dropping
# us back onto the slow one-shot path.
_PROVIDER_FIELDS = {
    "content_binding",
    "proxy",
    "bypass_cache",
    "challenge",
    "disable_innertube",
    "disable_tls_verification",
    "innertube_context",
    "source_address",
}


def _generate(binding="", proxy=PROXY, request_data=None):
    global _server_ready
    if _server_ready:
        payload = {
            key: value for key, value in (request_data or {}).items()
            if key in _PROVIDER_FIELDS
        }
        # An empty binding tells the provider to mint its own visitor data,
        # which is what Cobalt expects. Sending an empty string instead would
        # make it mint a token for a meaningless binding.
        if binding:
            payload["content_binding"] = binding
        else:
            payload.pop("content_binding", None)
        if proxy:
            payload["proxy"] = proxy
        else:
            payload.pop("proxy", None)
        try:
            result = _provider_post(payload)
            token = result.get("poToken") or result.get("po_token")
            if token:
                bound = (
                    result.get("contentBinding")
                    or result.get("content_binding")
                    or binding
                )
                return {
                    "poToken": token,
                    "contentBinding": bound,
                    "potoken": token,
                    "visitor_data": bound,
                    "updated": int(time.time()),
                }
        except Exception as error:
            # Stop paying the server timeout on every token request while the
            # supervisor restarts it; the one-shot minter still works.
            _server_ready = False
            print(
                f"[yt-session] provider server request failed: "
                f"{type(error).__name__}",
                flush=True,
            )
    return _generate_cli(binding, proxy)


def session(binding="", proxy=PROXY, force=False, request_data=None):
    """Return a token for Cobalt (default binding) or yt-dlp (explicit binding)."""
    binding_key = (binding or "").strip()
    proxy_key = (proxy or "").strip()
    # Tokens are bound to both the content and the egress IP that minted them.
    # Keeping the proxy in the key prevents a WARP-minted token from being
    # reused for a direct yt-dlp request (or the reverse).
    key = (binding_key, proxy_key)
    now = time.time()
    with _lock:
        cached = _cached.get(key)
        if not force and cached and now - cached["updated"] < TOKEN_TTL:
            return cached
    # Generate outside the lock: a boot-time WARP warmup can take as long as a
    # real token request, and serializing them would make the first link miss
    # yt-dlp's 20-second token budget. The provider serializes mints anyway.
    value = _generate(binding_key, proxy_key, request_data)
    current = time.time()
    with _lock:
        _cached[key] = value
        for stale in [item for item, entry in _cached.items()
                      if current - entry["updated"] >= TOKEN_TTL]:
            _cached.pop(stale, None)
    print(
        "[yt-session] refreshed YouTube session token"
        + (" for yt-dlp" if binding_key else ""),
        flush=True,
    )
    return value


def request_proxy(data):
    """Pick the egress used to mint a token for a request.

    Cobalt sends no proxy and must inherit the sidecar's WARP egress. yt-dlp
    always sends the proxy it will use (``null`` when direct), so its token is
    minted through exactly the same egress and cannot be rejected as bound to
    the wrong IP.
    """
    if "proxy" not in data:
        return PROXY
    proxy = data.get("proxy")
    return proxy if isinstance(proxy, str) else ""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        return

    def _json(self, status, value):
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except (TypeError, ValueError):
            return {}
        if length <= 0 or length > 64 * 1024:
            return {}
        try:
            value = json.loads(self.rfile.read(length))
        except (UnicodeDecodeError, ValueError):
            return {}
        return value if isinstance(value, dict) else {}

    def do_GET(self):
        if self.path == "/health":
            self._json(200 if _cached else 503, {"ready": bool(_cached)})
        elif self.path == "/ping":
            # Used by bgutil-ytdlp-pot-provider to verify the server version.
            self._json(200, {"version": PLUGIN_VERSION})
        elif self.path == "/token":
            self._serve(False)
        elif self.path == "/update":
            self._serve(True)
        else:
            self._json(404, {"error": "not_found"})

    def do_POST(self):
        if self.path == "/get_pot":
            self._serve_from_request(False)
        elif self.path == "/update":
            self._serve_from_request(True)
        else:
            self._json(404, {"error": "not_found"})

    def _serve_from_request(self, force):
        data = self._body()
        binding = data.get("content_binding") or ""
        if not isinstance(binding, str):
            binding = ""
        # Cobalt sends no body and inherits the sidecar's configured proxy.
        # yt-dlp sends the proxy it uses (null for direct), keeping the token
        # bound to the same egress as the request.
        proxy = request_proxy(data)
        self._serve(
            force or bool(data.get("bypass_cache")), binding, proxy, data,
        )

    def _serve(self, force, binding="", proxy=PROXY, request_data=None):
        try:
            self._json(200, session(binding, proxy, force, request_data))
        except BrokenPipeError:
            # A short health-check timeout can disconnect while the one-shot
            # minter is still finishing. The generated token remains cached.
            return
        except Exception as error:
            print(f"[yt-session] generation failed: {type(error).__name__}", flush=True)
            try:
                self._json(503, {"error": "session_generation_failed"})
            except BrokenPipeError:
                pass


def _warp_proxy():
    try:
        with open(WARP_PROXY_FILE, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return ""


def _warp_expected():
    return (os.getenv("COBALT_WARP") or os.getenv("WARP") or "").strip() == "1"


def _warmup():
    if PROXY:
        # The configured egress was ready before this adapter started, so prime
        # the provider immediately.
        try:
            session()
        except Exception as error:
            print(
                f"[yt-session] initial generation failed: {type(error).__name__}",
                flush=True,
            )
        return
    if not _warp_expected():
        try:
            session()
        except Exception as error:
            print(
                f"[yt-session] initial generation failed: {type(error).__name__}",
                flush=True,
            )
        return
    # The provider keeps a single BotGuard VM; the first mint initialises it.
    # In low-memory mode WARP starts in the background, so wait for its proxy
    # and prime the provider before the first real link needs a token.
    for _ in range(90):
        proxy = _warp_proxy()
        if proxy:
            try:
                session("", proxy, force=True)
                print("[yt-session] warmed the WARP provider cache", flush=True)
            except Exception as error:
                print(
                    f"[yt-session] WARP warmup failed: {type(error).__name__}",
                    flush=True,
                )
            return
        time.sleep(2)


def _terminate(*_args):
    _stop_provider_server()
    raise SystemExit(0)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, _terminate)
    atexit.register(_stop_provider_server)
    _start_provider_server()
    threading.Thread(target=_provider_supervisor, daemon=True).start()
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"[yt-session] listening on http://{HOST}:{PORT}", flush=True)
    threading.Thread(target=_warmup, daemon=True).start()
    server.serve_forever()
