#!/usr/bin/env python3
"""Loopback-only reverse proxy for pr-review model APIs and read-only registries."""

import argparse
from datetime import datetime, timezone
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
import zlib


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

MODEL_ALLOWED_PATHS = {
    "openai": re.compile(r"^v1/(?:responses|chat/completions)$"),
    "anthropic": re.compile(r"^v1/messages(?:/count_tokens)?$"),
    "gemini": re.compile(
        r"^v1beta/models/[A-Za-z0-9._-]+:(?:generateContent|streamGenerateContent|countTokens)$"
    ),
}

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
SAFE_LOG_CHARS_RE = re.compile(r"[^A-Za-z0-9._/@:+-]")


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


def resolve_secrets(secret_env_file, allowed_routes):
    merged = dict(os.environ)
    if secret_env_file:
        merged.update(load_secret_env_file(secret_env_file))
    all_secrets = {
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
    return {
        route: (value if route in allowed_routes else "")
        for route, value in all_secrets.items()
    }


def validate_upstream_url(url, is_override=False):
    parsed = urllib.parse.urlsplit(url)
    if is_override:
        if parsed.scheme != "http" or parsed.hostname != "127.0.0.1" or parsed.port is None:
            raise ValueError(
                f"--upstream-override must target http://127.0.0.1:<port>: {url}"
            )
        return parsed
    if parsed.scheme != "https" or not parsed.hostname:
        raise ValueError(f"default upstream must be an HTTPS URL with a host: {url}")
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


def is_cacheable_registry_request(route, rest, query):
    if query:
        return False
    if route == "pythonhosted":
        return rest.startswith("packages/") and len(rest) > len("packages/")
    if route == "npm":
        return "/-/" in rest and not rest.endswith("/-/")
    return False


def response_allows_caching(resp):
    cache_control = (resp.getheader("Cache-Control") or "").lower()
    if "no-store" in cache_control or "private" in cache_control:
        return False
    vary_headers = resp.headers.get_all("Vary") or []
    for raw_vary in vary_headers:
        for token in raw_vary.split(","):
            norm = token.strip().lower()
            if norm and norm != "accept-encoding":
                return False
    return True


def read_bounded_response(resp, max_bytes):
    chunks = []
    total = 0
    while True:
        chunk = resp.read(65536)
        if not chunk:
            break
        total += len(chunk)
        if total > max_bytes:
            raise ValueError("upstream response exceeded max-response-bytes")
        chunks.append(chunk)
    return b"".join(chunks)


def decompress_gzip_bounded(raw_bytes, max_bytes):
    decompressor = zlib.decompressobj(16 + zlib.MAX_WBITS)
    out = decompressor.decompress(raw_bytes, max_bytes + 1)
    if len(out) > max_bytes or decompressor.unconsumed_tail:
        raise ValueError("decompressed gzip response exceeded max-response-bytes")
    tail = decompressor.flush()
    if len(out) + len(tail) > max_bytes:
        raise ValueError("decompressed gzip response exceeded max-response-bytes")
    return out + tail


class ProxyContext:
    def __init__(
        self,
        upstreams,
        allowed_routes,
        secrets,
        max_requests,
        timeout,
        client_timeout,
        max_concurrency,
        max_request_bytes,
        max_response_bytes,
        max_cache_bytes,
        log_file,
        cache_dir,
    ):
        self.upstreams = upstreams
        self.allowed_routes = allowed_routes
        self.secrets = secrets
        self.max_requests = max_requests
        self.timeout = timeout
        self.client_timeout = client_timeout
        self.max_request_bytes = max_request_bytes
        self.max_response_bytes = max_response_bytes
        self.max_cache_bytes = max_cache_bytes
        self.log_file = Path(log_file) if log_file else None
        self.cache_dir = Path(cache_dir) if cache_dir else None
        self.ssl_context = ssl.create_default_context()
        self.port = 0
        self._count = 0
        self._count_lock = threading.Lock()
        self._log_lock = threading.Lock()
        self._cache_lock = threading.Lock()
        self._secret_values = tuple(v for v in secrets.values() if v)

        if self.cache_dir is not None:
            self.cache_dir.mkdir(parents=True, exist_ok=True)
            os.chmod(self.cache_dir, 0o700)
        if self.log_file is not None:
            self.log_file.parent.mkdir(parents=True, exist_ok=True)
            fd = os.open(self.log_file, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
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

    def sanitize_log_fields(self, route, raw_path):
        if route not in DEFAULT_UPSTREAMS and route != "limit":
            return "invalid", "/_redacted_"
        if route == "limit":
            return "limit", "/_limit_"
        path_only = urllib.parse.urlsplit(raw_path).path
        for secret in self._secret_values:
            if secret in path_only:
                path_only = path_only.replace(secret, "_redacted_")
        cleaned = SAFE_LOG_CHARS_RE.sub("_", path_only)
        if len(cleaned) > 128:
            cleaned = cleaned[:125] + "..."
        return route, cleaned or "/"

    def log_request(self, method, route, raw_path, status, cached=False):
        if self.log_file is None:
            return
        safe_route, safe_path = self.sanitize_log_fields(route, raw_path)
        entry = {
            "ts": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "method": method,
            "route": safe_route,
            "path": safe_path,
            "status": status,
            "cached": cached,
        }
        line = (json.dumps(entry, separators=(",", ":")) + "\n").encode("utf-8")
        with self._log_lock:
            fd = os.open(self.log_file, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
            try:
                os.fchmod(fd, 0o600)
                os.write(fd, line)
            finally:
                os.close(fd)

    def _cache_paths(self, route, rest):
        key = hashlib.sha256(f"{route}:{rest}".encode("utf-8")).hexdigest()
        return self.cache_dir / f"{key}.meta.json", self.cache_dir / f"{key}.body"

    def _evict_cache_locked(self, needed_bytes):
        entries = []
        total = 0
        for body_path in self.cache_dir.glob("*.body"):
            meta_path = body_path.with_name(body_path.name[:-5] + ".meta.json")
            try:
                st = body_path.stat()
                meta_size = meta_path.stat().st_size if meta_path.is_file() else 0
            except OSError:
                continue
            size = st.st_size + meta_size
            total += size
            entries.append((st.st_mtime, size, body_path, meta_path))
        entries.sort(key=lambda item: item[0])
        for _mtime, size, body_path, meta_path in entries:
            if total + needed_bytes <= self.max_cache_bytes:
                break
            body_path.unlink(missing_ok=True)
            meta_path.unlink(missing_ok=True)
            total -= size

    def cache_get(self, route, rest):
        if self.cache_dir is None:
            return None
        meta_path, body_path = self._cache_paths(route, rest)
        with self._cache_lock:
            if not (meta_path.is_file() and body_path.is_file()):
                return None
            try:
                meta = json.loads(meta_path.read_text(encoding="utf-8"))
                body = body_path.read_bytes()
                os.utime(body_path, None)
            except (OSError, ValueError):
                return None
            return meta, body

    def cache_put(self, route, rest, content_type, body):
        if self.cache_dir is None:
            return
        meta_bytes = (json.dumps({"content_type": content_type}, separators=(",", ":")) + "\n").encode("utf-8")
        entry_size = len(body) + len(meta_bytes)
        if entry_size > self.max_cache_bytes:
            return
        meta_path, body_path = self._cache_paths(route, rest)
        with self._cache_lock:
            self._evict_cache_locked(entry_size)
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

    def rewrite_redirect_location(self, route, location):
        if not location or CONTROL_RE.search(location):
            return None
        if location.startswith("/") and not location.startswith("//"):
            if has_unsafe_path(location):
                return None
            return f"http://127.0.0.1:{self.port}/{route}{location}"

        allowed_prefixes = [
            ("https://files.pythonhosted.org/", f"http://127.0.0.1:{self.port}/pythonhosted/"),
            ("https://pypi.org/", f"http://127.0.0.1:{self.port}/pypi/"),
            ("https://registry.npmjs.org/", f"http://127.0.0.1:{self.port}/npm/"),
        ]
        for reg_route in REGISTRY_ROUTES:
            parsed = self.upstreams[reg_route]
            if parsed.scheme == "http" and parsed.hostname == "127.0.0.1" and parsed.port is not None:
                base_path = parsed.path.rstrip("/")
                prefix = f"http://127.0.0.1:{parsed.port}{base_path}/"
                allowed_prefixes.append((prefix, f"http://127.0.0.1:{self.port}/{reg_route}/"))

        for prefix, target in allowed_prefixes:
            if location.startswith(prefix):
                suffix = location[len(prefix):]
                if has_unsafe_path("/" + suffix):
                    return None
                return target + suffix
        return None


class BoundedThreadingHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, server_address, handler_class, max_concurrency):
        self._worker_sem = threading.BoundedSemaphore(max_concurrency)
        super().__init__(server_address, handler_class)

    def process_request(self, request, client_address):
        if not self._worker_sem.acquire(blocking=False):
            try:
                request.settimeout(2.0)
                request.sendall(
                    b"HTTP/1.1 503 Service Unavailable\r\n"
                    b"Content-Type: text/plain; charset=utf-8\r\n"
                    b"Content-Length: 32\r\n"
                    b"Connection: close\r\n"
                    b"\r\n"
                    b"proxy concurrency limit reached\n"
                )
            except OSError:
                pass
            finally:
                self.shutdown_request(request)
            return

        def _worker():
            try:
                self.process_request_thread(request, client_address)
            finally:
                self._worker_sem.release()

        thread = threading.Thread(target=_worker, daemon=self.daemon_threads)
        try:
            thread.start()
        except Exception:
            self._worker_sem.release()
            self.shutdown_request(request)
            raise


def make_handler(ctx):
    class ReverseProxyHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def setup(self):
            self.request.settimeout(ctx.client_timeout)
            super().setup()

        def log_message(self, format, *args):
            pass

        def _send_simple(self, status, message, route="invalid", cached=False, log_path=None):
            body = (message + "\n").encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
            ctx.log_request(
                self.command,
                route,
                log_path if log_path is not None else self.path,
                status,
                cached=cached,
            )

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
                self._send_simple(400, "invalid request path", route="invalid")
                return
            if not raw_path.startswith("/") or raw_path.startswith("//"):
                self._send_simple(403, "absolute proxy URI forbidden", route="invalid")
                return
            if has_unsafe_path(raw_path):
                self._send_simple(403, "unsafe path forbidden", route="invalid")
                return

            parsed = urllib.parse.urlsplit(raw_path)
            trimmed = parsed.path.lstrip("/")
            if "/" in trimmed:
                route, rest = trimmed.split("/", 1)
            else:
                route, rest = trimmed, ""

            if route not in DEFAULT_UPSTREAMS:
                self._send_simple(404, "route not allowed", route="invalid")
                return
            if route not in ctx.allowed_routes:
                self._send_simple(
                    403,
                    "route disabled for this host",
                    route=route,
                    log_path=f"/{route}/_disabled_",
                )
                return

            if route in MODEL_ROUTES:
                self._handle_model_route(route, rest, parsed.query)
            else:
                self._handle_registry_route(route, rest, parsed.query)

        def _handle_model_route(self, route, rest, query):
            if self.command != "POST":
                self._send_simple(
                    405,
                    "model routes allow POST only",
                    route=route,
                    log_path=f"/{route}/_method-blocked_",
                )
                return

            if not MODEL_ALLOWED_PATHS[route].match(rest):
                self._send_simple(
                    403,
                    "model endpoint not allowed",
                    route=route,
                    log_path=f"/{route}/_blocked_",
                )
                return

            secret = ctx.secrets.get(route, "")
            if not secret:
                self._send_simple(503, f"{route} API key is not configured", route=route)
                return

            if "transfer-encoding" in {k.lower() for k in self.headers.keys()}:
                self._send_simple(411, "chunked request bodies are not supported", route=route)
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
            if content_length > ctx.max_request_bytes:
                self._send_simple(413, "request body exceeds max-request-bytes", route=route)
                return
            try:
                body = self.rfile.read(content_length) if content_length > 0 else b""
            except OSError:
                self._send_simple(408, "client read timeout", route=route)
                return
            if len(body) != content_length:
                self._send_simple(400, "truncated request body", route=route)
                return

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
            headers_sent = False
            try:
                conn.request(self.command, target, body=body if body else None, headers=forward_headers)
                resp = conn.getresponse()
                if 300 <= resp.status < 400:
                    self._send_simple(502, "upstream redirect blocked on model route", route=route)
                    return
                upstream_cl = resp.getheader("Content-Length")
                if upstream_cl is not None:
                    try:
                        if int(upstream_cl) > ctx.max_response_bytes:
                            self._send_simple(502, "upstream model response exceeded max-response-bytes", route=route)
                            return
                    except ValueError:
                        pass
                headers_sent = True
                self.send_response(resp.status, resp.reason)
                for key, value in resp.getheaders():
                    low = key.lower()
                    if low in HOP_BY_HOP_HEADERS or low == "location":
                        continue
                    self.send_header(key, value)
                self.send_header("Connection", "close")
                self.end_headers()
                streamed = 0
                truncated = False
                while True:
                    chunk = resp.read1(8192)
                    if not chunk:
                        break
                    streamed += len(chunk)
                    if streamed > ctx.max_response_bytes:
                        truncated = True
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
                ctx.log_request(
                    self.command,
                    route,
                    self.path,
                    502 if truncated else resp.status,
                    cached=False,
                )
            except (OSError, http.client.HTTPException) as exc:
                if not headers_sent:
                    self._send_simple(502, f"upstream error: {exc}", route=route)
                else:
                    ctx.log_request(self.command, route, self.path, 502, cached=False)
            finally:
                conn.close()

        def _handle_registry_route(self, route, rest, query):
            if self.command not in ("GET", "HEAD"):
                self._send_simple(405, "registry routes are read-only (GET/HEAD only)", route=route)
                return

            cacheable = self.command == "GET" and is_cacheable_registry_request(route, rest, query)
            if cacheable:
                hit = ctx.cache_get(route, rest)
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

                rewritten_location = None
                if 300 <= resp.status < 400:
                    raw_location = resp.getheader("Location")
                    if raw_location is not None:
                        rewritten_location = ctx.rewrite_redirect_location(route, raw_location)
                        if rewritten_location is None:
                            self._send_simple(502, "unapproved upstream redirect blocked", route=route)
                            return

                if self.command == "HEAD":
                    raw_body = b""
                else:
                    raw_body = read_bounded_response(resp, ctx.max_response_bytes)
                content_type = resp.getheader("Content-Type") or "application/octet-stream"
                content_encoding = (resp.getheader("Content-Encoding") or "").lower()
                if self.command == "GET" and content_encoding == "gzip":
                    raw_body = decompress_gzip_bounded(raw_body, ctx.max_response_bytes)

                if cacheable and resp.status == 200 and response_allows_caching(resp):
                    ctx.cache_put(route, rest, content_type, raw_body)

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
                        if rewritten_location is not None:
                            value = rewritten_location
                        else:
                            continue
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
            except ValueError as exc:
                self._send_simple(502, f"upstream response rejected: {exc}", route=route)
            except (OSError, http.client.HTTPException, zlib.error) as exc:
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
    parser.add_argument("--client-timeout", type=float, default=30.0)
    parser.add_argument("--max-concurrency", type=int, default=16)
    parser.add_argument("--max-request-bytes", type=int, default=16 * 1024 * 1024)
    parser.add_argument("--max-response-bytes", type=int, default=64 * 1024 * 1024)
    parser.add_argument("--max-cache-bytes", type=int, default=256 * 1024 * 1024)
    parser.add_argument("--allow-route", action="append", default=[])
    parser.add_argument("--upstream-override", action="append", default=[])
    parser.add_argument("--exit-on-stdin-eof", action="store_true")
    args = parser.parse_args(argv)

    if args.host != "127.0.0.1":
        parser.error("--host must be 127.0.0.1")
    if not (0 <= args.port <= 65535):
        parser.error("--port must be between 0 and 65535")
    if args.max_requests < 1:
        parser.error("--max-requests must be a positive integer")
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    if args.client_timeout <= 0:
        parser.error("--client-timeout must be positive")
    if args.max_concurrency < 1:
        parser.error("--max-concurrency must be a positive integer")
    if args.max_request_bytes < 1:
        parser.error("--max-request-bytes must be a positive integer")
    if args.max_response_bytes < 1:
        parser.error("--max-response-bytes must be a positive integer")
    if args.max_cache_bytes < 0:
        parser.error("--max-cache-bytes must be non-negative")
    return args


def main(argv=None):
    args = parse_args(argv)
    if args.allow_route:
        unknown = [r for r in args.allow_route if r not in DEFAULT_UPSTREAMS]
        if unknown:
            print(f"review-proxy: unknown --allow-route value(s): {', '.join(unknown)}", file=sys.stderr)
            return 2
        allowed_routes = frozenset(args.allow_route)
    else:
        allowed_routes = frozenset(DEFAULT_UPSTREAMS.keys())

    upstreams = {
        name: validate_upstream_url(url, is_override=False)
        for name, url in DEFAULT_UPSTREAMS.items()
    }
    for override in args.upstream_override:
        if "=" not in override:
            print(f"review-proxy: invalid --upstream-override {override!r}", file=sys.stderr)
            return 2
        route, url = override.split("=", 1)
        if route not in DEFAULT_UPSTREAMS:
            print(f"review-proxy: unknown override route {route!r}", file=sys.stderr)
            return 2
        try:
            upstreams[route] = validate_upstream_url(url, is_override=True)
        except ValueError as exc:
            print(f"review-proxy: {exc}", file=sys.stderr)
            return 2

    try:
        secrets = resolve_secrets(args.secret_env_file, allowed_routes)
    except (OSError, ValueError) as exc:
        print(f"review-proxy: {exc}", file=sys.stderr)
        return 1

    ctx = ProxyContext(
        upstreams=upstreams,
        allowed_routes=allowed_routes,
        secrets=secrets,
        max_requests=args.max_requests,
        timeout=args.timeout,
        client_timeout=args.client_timeout,
        max_concurrency=args.max_concurrency,
        max_request_bytes=args.max_request_bytes,
        max_response_bytes=args.max_response_bytes,
        max_cache_bytes=args.max_cache_bytes,
        log_file=args.log_file,
        cache_dir=args.cache_dir,
    )

    server = BoundedThreadingHTTPServer(
        (args.host, args.port),
        make_handler(ctx),
        max_concurrency=args.max_concurrency,
    )
    ctx.port = server.server_address[1]

    def _trigger_shutdown():
        def _watchdog():
            os._exit(0)

        timer = threading.Timer(2.0, _watchdog)
        timer.daemon = True
        timer.start()
        server.shutdown()

    def _stop(_signum, _frame):
        threading.Thread(target=_trigger_shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    if args.exit_on_stdin_eof:
        def _watch_stdin():
            try:
                while True:
                    chunk = sys.stdin.buffer.read(64)
                    if not chunk:
                        break
            except OSError:
                pass
            _trigger_shutdown()

        threading.Thread(target=_watch_stdin, daemon=True).start()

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
