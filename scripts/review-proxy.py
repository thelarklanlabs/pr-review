#!/usr/bin/env python3
"""Loopback-only reverse proxy for pr-review model APIs and read-only registries."""

import argparse
from datetime import datetime, timezone
import gzip
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import re
import signal
import ssl
import sys
import tempfile
import threading
import urllib.parse


DEFAULT_UPSTREAMS = {
    "openai": "https://api.openai.com",
    "anthropic": "https://api.anthropic.com",
    "gemini": "https://generativelanguage.googleapis.com",
    "pypi": "https://pypi.org",
    "pythonhosted": "https://files.pythonhosted.org",
    "npm": "https://registry.npmjs.org",
}

MODEL_ROUTES = frozenset(("openai", "anthropic", "gemini"))
REGISTRY_ROUTES = frozenset(("pypi", "pythonhosted", "npm"))

HOP_BY_HOP_HEADERS = frozenset((
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
))

AUTH_HEADERS = frozenset((
    "authorization",
    "x-api-key",
    "x-goog-api-key",
    "api-key",
))

ENV_LINE_RE = re.compile(r"^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
CONTROL_RE = re.compile(r"[\r\n\x00]")


def parse_env_value(raw):
    value = raw.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        return value[1:-1]
    return value


def load_secret_env_file(path):
    target = Path(path)
    if not target.is_file():
        raise ValueError(f"secret env file does not exist or is not a regular file: {target}")
    mode = target.stat().st_mode
    if mode & 0o077:
        raise ValueError(f"secret env file permissions are too broad; run chmod 600 on {target}")
    loaded = {}
    for raw_line in target.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        match = ENV_LINE_RE.match(line)
        if match:
            loaded[match.group(1)] = parse_env_value(match.group(2))
    return loaded


def resolve_secrets(secret_env_file):
    merged = dict(os.environ)
    if secret_env_file:
        merged.update(load_secret_env_file(secret_env_file))
    return {
        "openai": (
            merged.get("CODEX_API_KEY")
            or merged.get("PR_REVIEW_CODEX_FALLBACK_API_KEY")
            or merged.get("OPENAI_API_KEY")
            or ""
        ).strip(),
        "anthropic": (merged.get("ANTHROPIC_API_KEY") or "").strip(),
        "gemini": (
            merged.get("GEMINI_API_KEY")
            or merged.get("PR_REVIEW_GEMINI_FALLBACK_API_KEY")
            or merged.get("GOOGLE_API_KEY")
            or ""
        ).strip(),
    }


def validate_upstream_url(url):
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme == "https":
        if not parsed.hostname:
            raise ValueError(f"upstream HTTPS URL missing host: {url}")
    elif parsed.scheme == "http":
        if parsed.hostname != "127.0.0.1" or parsed.port is None:
            raise ValueError(f"plain HTTP upstream override must target 127.0.0.1:<port>: {url}")
    else:
        raise ValueError(f"unsupported upstream scheme in {url}")
    return parsed


def write_private_bytes(path, data):
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = tempfile.NamedTemporaryFile(mode="wb", dir=target.parent, delete=False)
    tmp_path = Path(tmp.name)
    try:
        with tmp:
            os.fchmod(tmp.fileno(), 0o600)
            tmp.write(data)
        os.replace(tmp_path, target)
    finally:
        tmp_path.unlink(missing_ok=True)


def sanitize_logged_path(raw_path):
    parts = urllib.parse.urlsplit(raw_path)
    return parts.path


def has_unsafe_path(raw_path):
    if CONTROL_RE.search(raw_path):
        return True
    parsed = urllib.parse.urlsplit(raw_path)
    for candidate in (parsed.path, urllib.parse.unquote(parsed.path)):
        if CONTROL_RE.search(candidate) or "\\" in candidate:
            return True
        for segment in candidate.split("/"):
            if segment == "..":
                return True
    return False


class ProxyContext:
    def __init__(self, upstreams, secrets, max_requests, timeout, log_file, cache_dir):
        self.upstreams = upstreams
        self.secrets = secrets
        self.max_requests = max_requests
        self.timeout = timeout
        self.log_file = Path(log_file) if log_file else None
        self.cache_dir = Path(cache_dir) if cache_dir else None
        self.ssl_context = ssl.create_default_context()
        self.port = 0
        self._count = 0
        self._count_lock = threading.Lock()
        self._log_lock = threading.Lock()
        self._cache_lock = threading.Lock()

        if self.cache_dir is not None:
            self.cache_dir.mkdir(parents=True, exist_ok=True)
            os.chmod(self.cache_dir, 0o700)
        if self.log_file is not None:
            self.log_file.parent.mkdir(parents=True, exist_ok=True)
            fd = os.open(self.log_file, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            try:
                os.fchmod(fd, 0o600)
            finally:
                os.close(fd)

    def acquire_request_slot(self):
        with self._count_lock:
            if self._count >= self.max_requests:
                return False
            self._count += 1
            return True

    def log_request(self, method, route, raw_path, status, cached=False):
        if self.log_file is None:
            return
        entry = {
            "ts": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "method": method,
            "route": route,
            "path": sanitize_logged_path(raw_path),
            "status": status,
            "cached": cached,
        }
        line = (json.dumps(entry, separators=(",", ":")) + "\n").encode("utf-8")
        with self._log_lock:
            fd = os.open(self.log_file, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            try:
                os.fchmod(fd, 0o600)
                os.write(fd, line)
            finally:
                os.close(fd)

    def _cache_paths(self, route, rest_with_query):
        key = hashlib.sha256(f"{route}:{rest_with_query}".encode("utf-8")).hexdigest()
        return self.cache_dir / f"{key}.meta.json", self.cache_dir / f"{key}.body"

    def cache_get(self, route, rest_with_query):
        if self.cache_dir is None:
            return None
        meta_path, body_path = self._cache_paths(route, rest_with_query)
        with self._cache_lock:
            if not (meta_path.is_file() and body_path.is_file()):
                return None
            try:
                meta = json.loads(meta_path.read_text(encoding="utf-8"))
                body = body_path.read_bytes()
            except (OSError, ValueError):
                return None
            return meta, body

    def cache_put(self, route, rest_with_query, content_type, body):
        if self.cache_dir is None:
            return
        meta_path, body_path = self._cache_paths(route, rest_with_query)
        meta_bytes = (json.dumps({"content_type": content_type}, separators=(",", ":")) + "\n").encode("utf-8")
        with self._cache_lock:
            write_private_bytes(body_path, body)
            write_private_bytes(meta_path, meta_bytes)

    def rewrite_registry_body(self, route, content_type, body):
        ctype = (content_type or "").lower()
        if route == "pypi" and ("html" in ctype or "json" in ctype or "text/" in ctype or not ctype):
            return (
                body.replace(
                    b"https://files.pythonhosted.org/",
                    f"http://127.0.0.1:{self.port}/pythonhosted/".encode("ascii"),
                ).replace(
                    b"https://pypi.org/",
                    f"http://127.0.0.1:{self.port}/pypi/".encode("ascii"),
                )
            )
        if route == "npm" and ("json" in ctype or "text/" in ctype):
            return body.replace(
                b"https://registry.npmjs.org/",
                f"http://127.0.0.1:{self.port}/npm/".encode("ascii"),
            )
        return body

    def rewrite_redirect_location(self, location):
        replacements = (
            ("https://files.pythonhosted.org/", f"http://127.0.0.1:{self.port}/pythonhosted/"),
            ("https://pypi.org/", f"http://127.0.0.1:{self.port}/pypi/"),
            ("https://registry.npmjs.org/", f"http://127.0.0.1:{self.port}/npm/"),
        )
        for prefix, target in replacements:
            if location.startswith(prefix):
                return target + location[len(prefix):]
        return location


def make_handler(ctx):
    class ReverseProxyHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format, *args):
            pass

        def _send_simple(self, status, message, route="unknown", cached=False):
            body = (message + "\n").encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
            ctx.log_request(self.command, route, self.path, status, cached=cached)

        def _open_upstream(self, parsed_upstream):
            if parsed_upstream.scheme == "https":
                return http.client.HTTPSConnection(
                    parsed_upstream.hostname,
                    parsed_upstream.port or 443,
                    timeout=ctx.timeout,
                    context=ctx.ssl_context,
                )
            return http.client.HTTPConnection(
                parsed_upstream.hostname,
                parsed_upstream.port,
                timeout=ctx.timeout,
            )

        def _build_upstream_target(self, parsed_upstream, rest, query):
            base_path = parsed_upstream.path.rstrip("/")
            target = f"{base_path}/{rest.lstrip('/')}" if rest else (base_path or "/")
            if query:
                target = f"{target}?{query}"
            return target

        def _handle_request(self):
            self.close_connection = True
            if not ctx.acquire_request_slot():
                self._send_simple(429, "request limit exceeded", route="limit")
                return

            raw_path = self.path
            if CONTROL_RE.search(raw_path):
                self._send_simple(400, "invalid request path")
                return
            if not raw_path.startswith("/") or raw_path.startswith("//"):
                self._send_simple(403, "absolute proxy URI forbidden")
                return
            if has_unsafe_path(raw_path):
                self._send_simple(403, "unsafe path forbidden")
                return

            parsed = urllib.parse.urlsplit(raw_path)
            trimmed = parsed.path.lstrip("/")
            if "/" in trimmed:
                route, rest = trimmed.split("/", 1)
            else:
                route, rest = trimmed, ""

            if route in MODEL_ROUTES:
                self._handle_model_route(route, rest, parsed.query)
            elif route in REGISTRY_ROUTES:
                self._handle_registry_route(route, rest, parsed.query)
            else:
                self._send_simple(404, "route not allowed", route=route or "root")

        def _handle_model_route(self, route, rest, query):
            if self.command not in ("GET", "POST", "HEAD"):
                self._send_simple(405, "method not allowed", route=route)
                return

            secret = ctx.secrets.get(route, "")
            if not secret:
                self._send_simple(503, f"{route} API key is not configured", route=route)
                return

            raw_len = self.headers.get("Content-Length", "0") or "0"
            try:
                content_length = int(raw_len)
            except ValueError:
                self._send_simple(400, "invalid Content-Length", route=route)
                return
            if content_length < 0:
                self._send_simple(400, "negative Content-Length", route=route)
                return
            body = self.rfile.read(content_length) if content_length > 0 else b""

            forward_headers = {}
            for key, value in self.headers.items():
                low = key.lower()
                if low in HOP_BY_HOP_HEADERS or low in AUTH_HEADERS:
                    continue
                if CONTROL_RE.search(key) or CONTROL_RE.search(value):
                    self._send_simple(400, "invalid header", route=route)
                    return
                forward_headers[key] = value

            if route == "openai":
                forward_headers["Authorization"] = f"Bearer {secret}"
            elif route == "anthropic":
                forward_headers["x-api-key"] = secret
            elif route == "gemini":
                forward_headers["x-goog-api-key"] = secret

            upstream_parsed = ctx.upstreams[route]
            target = self._build_upstream_target(upstream_parsed, rest, query)

            conn = self._open_upstream(upstream_parsed)
            try:
                conn.request(self.command, target, body=body if body else None, headers=forward_headers)
                resp = conn.getresponse()
                self.send_response(resp.status, resp.reason)
                for key, value in resp.getheaders():
                    low = key.lower()
                    if low in HOP_BY_HOP_HEADERS:
                        continue
                    self.send_header(key, value)
                self.send_header("Connection", "close")
                self.end_headers()
                if self.command != "HEAD":
                    while True:
                        chunk = resp.read1(8192)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        self.wfile.flush()
                ctx.log_request(self.command, route, self.path, resp.status, cached=False)
            except (OSError, http.client.HTTPException) as exc:
                self._send_simple(502, f"upstream error: {exc}", route=route)
            finally:
                conn.close()

        def _handle_registry_route(self, route, rest, query):
            if self.command not in ("GET", "HEAD"):
                self._send_simple(405, "registry routes are read-only (GET/HEAD only)", route=route)
                return

            rest_with_query = f"{rest}?{query}" if query else rest
            if self.command == "GET":
                hit = ctx.cache_get(route, rest_with_query)
                if hit is not None:
                    meta, raw_body = hit
                    content_type = meta.get("content_type", "application/octet-stream")
                    body = ctx.rewrite_registry_body(route, content_type, raw_body)
                    self.send_response(200)
                    self.send_header("Content-Type", content_type)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(body)
                    ctx.log_request(self.command, route, self.path, 200, cached=True)
                    return

            forward_headers = {"Accept-Encoding": "identity"}
            for key, value in self.headers.items():
                low = key.lower()
                if low in HOP_BY_HOP_HEADERS or low in AUTH_HEADERS or low == "accept-encoding":
                    continue
                if CONTROL_RE.search(key) or CONTROL_RE.search(value):
                    self._send_simple(400, "invalid header", route=route)
                    return
                forward_headers[key] = value

            upstream_parsed = ctx.upstreams[route]
            target = self._build_upstream_target(upstream_parsed, rest, query)

            conn = self._open_upstream(upstream_parsed)
            try:
                conn.request(self.command, target, headers=forward_headers)
                resp = conn.getresponse()
                raw_body = b"" if self.command == "HEAD" else resp.read()
                content_type = resp.getheader("Content-Type") or "application/octet-stream"
                content_encoding = (resp.getheader("Content-Encoding") or "").lower()
                if self.command == "GET" and content_encoding == "gzip":
                    raw_body = gzip.decompress(raw_body)
                    content_encoding = ""

                if self.command == "GET" and resp.status == 200:
                    ctx.cache_put(route, rest_with_query, content_type, raw_body)

                body = (
                    ctx.rewrite_registry_body(route, content_type, raw_body)
                    if self.command == "GET"
                    else b""
                )

                self.send_response(resp.status, resp.reason)
                for key, value in resp.getheaders():
                    low = key.lower()
                    if low in HOP_BY_HOP_HEADERS or low in ("content-length", "content-encoding"):
                        continue
                    if low == "location":
                        value = ctx.rewrite_redirect_location(value)
                    self.send_header(key, value)
                if self.command == "HEAD":
                    orig_len = resp.getheader("Content-Length")
                    if orig_len is not None:
                        self.send_header("Content-Length", orig_len)
                else:
                    self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(body)
                ctx.log_request(self.command, route, self.path, resp.status, cached=False)
            except (OSError, http.client.HTTPException) as exc:
                self._send_simple(502, f"upstream error: {exc}", route=route)
            finally:
                conn.close()

        do_GET = _handle_request
        do_HEAD = _handle_request
        do_POST = _handle_request
        do_PUT = _handle_request
        do_DELETE = _handle_request
        do_PATCH = _handle_request
        do_OPTIONS = _handle_request
        do_CONNECT = _handle_request

    return ReverseProxyHandler


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--ready-file", type=Path)
    parser.add_argument("--log-file", type=Path)
    parser.add_argument("--cache-dir", type=Path)
    parser.add_argument("--secret-env-file", type=Path)
    parser.add_argument("--max-requests", type=int, default=500)
    parser.add_argument("--timeout", type=float, default=60.0)
    parser.add_argument("--upstream-override", action="append", default=[])
    args = parser.parse_args(argv)

    if args.host != "127.0.0.1":
        parser.error("--host must be 127.0.0.1")
    if not (0 <= args.port <= 65535):
        parser.error("--port must be between 0 and 65535")
    if args.max_requests < 1:
        parser.error("--max-requests must be a positive integer")
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    return args


def main(argv=None):
    args = parse_args(argv)
    upstreams = {name: validate_upstream_url(url) for name, url in DEFAULT_UPSTREAMS.items()}
    for override in args.upstream_override:
        if "=" not in override:
            print(f"review-proxy: invalid --upstream-override {override!r}", file=sys.stderr)
            return 2
        route, url = override.split("=", 1)
        if route not in DEFAULT_UPSTREAMS:
            print(f"review-proxy: unknown override route {route!r}", file=sys.stderr)
            return 2
        try:
            upstreams[route] = validate_upstream_url(url)
        except ValueError as exc:
            print(f"review-proxy: {exc}", file=sys.stderr)
            return 2

    try:
        secrets = resolve_secrets(args.secret_env_file)
    except (OSError, ValueError) as exc:
        print(f"review-proxy: {exc}", file=sys.stderr)
        return 1

    ctx = ProxyContext(
        upstreams=upstreams,
        secrets=secrets,
        max_requests=args.max_requests,
        timeout=args.timeout,
        log_file=args.log_file,
        cache_dir=args.cache_dir,
    )

    server = http.server.ThreadingHTTPServer((args.host, args.port), make_handler(ctx))
    server.daemon_threads = True
    ctx.port = server.server_address[1]

    def _stop(_signum, _frame):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    ready_payload = f"PORT={ctx.port}\n"
    if args.ready_file:
        write_private_bytes(args.ready_file, ready_payload.encode("ascii"))
    else:
        sys.stdout.write(ready_payload)
        sys.stdout.flush()

    try:
        server.serve_forever()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
