#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
test_dir=$(mktemp -d)
proxy_pid=""
stub_pid=""

cleanup() {
    if [[ -n "$proxy_pid" ]]; then
        kill "$proxy_pid" 2>/dev/null || true
        wait "$proxy_pid" 2>/dev/null || true
    fi
    if [[ -n "$stub_pid" ]]; then
        kill "$stub_pid" 2>/dev/null || true
        wait "$stub_pid" 2>/dev/null || true
    fi
    rm -rf -- "$test_dir"
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_eq() {
    local actual="$1" expected="$2" message="$3"
    if [[ "$actual" != "$expected" ]]; then
        printf 'expected: %s\nactual:   %s\n' "$expected" "$actual" >&2
        fail "$message"
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" message="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        printf 'output:\n%s\n' "$haystack" >&2
        fail "$message"
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" message="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        printf 'output:\n%s\n' "$haystack" >&2
        fail "$message"
    fi
}

proxy_bin="$project_dir/bin/pr-review-proxy"
[[ -x "$proxy_bin" ]] || fail "bin/pr-review-proxy must exist and be executable"

# 1. Non-loopback bind addresses and non-loopback --upstream-override must be refused with exit 2.
for bad_host in 0.0.0.0 :: 192.168.1.5 localhost; do
    status=0
    "$proxy_bin" --host "$bad_host" --port 0 >"$test_dir/bad-host.out" 2>"$test_dir/bad-host.err" || status=$?
    assert_eq "$status" 2 "proxy must refuse non-loopback host $bad_host with exit 2"
done

for bad_override in \
    "openai=https://evil.example/v1" \
    "openai=http://evil.example:8080/v1" \
    "openai=http://127.0.0.1/no-port"; do
    status=0
    "$proxy_bin" --upstream-override "$bad_override" >"$test_dir/bad-ov.out" 2>"$test_dir/bad-ov.err" || status=$?
    assert_eq "$status" 2 "proxy must refuse non-loopback --upstream-override $bad_override"
done

# 2. Invalid limits or broad --secret-env-file permissions must be refused.
status=0
"$proxy_bin" --max-requests 0 >"$test_dir/bad-max.out" 2>"$test_dir/bad-max.err" || status=$?
assert_eq "$status" 2 "proxy must refuse --max-requests 0"

broad_env="$test_dir/broad.env"
printf 'CODEX_API_KEY=secret-broad\n' >"$broad_env"
chmod 644 "$broad_env"
status=0
"$proxy_bin" --secret-env-file "$broad_env" >"$test_dir/broad.out" 2>"$test_dir/broad.err" || status=$?
(( status != 0 )) || fail "proxy must refuse mode-644 secret env file"

# Start a local loopback stub server simulating OpenAI, Anthropic, Gemini, PyPI, PythonHosted, and npm.
stub_ready="$test_dir/stub.ready"
stub_hits="$test_dir/stub-hits.jsonl"
python3 - "$stub_ready" "$stub_hits" <<'PY' &
import http.server
import json
import sys
from pathlib import Path

ready_path = Path(sys.argv[1])
hits_path = Path(sys.argv[2])


class StubHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def _record(self, body=b""):
        entry = {
            "method": self.command,
            "path": self.path,
            "authorization": self.headers.get("Authorization"),
            "x_api_key": self.headers.get("x-api-key"),
            "x_goog_api_key": self.headers.get("x-goog-api-key"),
            "body": body.decode("utf-8", errors="replace"),
        }
        with hits_path.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(entry) + "\n")

    def do_HEAD(self):
        self._record()
        if self.path.startswith("/pythonhosted/"):
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", "11")
            self.end_headers()
            return
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        self._record()
        if self.path == "/pypi/simple/demo/":
            html = (
                '<html><body>'
                '<a href="https://files.pythonhosted.org/packages/demo-1.0.whl">demo-1.0.whl</a>'
                '</body></html>'
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(html)))
            self.end_headers()
            self.wfile.write(html)
            return
        if self.path == "/pypi/redirect-evil":
            self.send_response(302)
            self.send_header("Location", "https://evil.example/steal")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path == "/pypi/redirect-ok":
            self.send_response(302)
            self.send_header("Location", "https://files.pythonhosted.org/packages/demo-1.0.whl")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path == "/pythonhosted/packages/demo-1.0.whl":
            payload = b"wheel-bytes"
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if self.path == "/pythonhosted/packages/huge.whl":
            payload = b"X" * 2048
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if self.path == "/npm/demo-pkg":
            body = json.dumps({
                "name": "demo-pkg",
                "versions": {
                    "1.0.0": {
                        "dist": {
                            "tarball": "https://registry.npmjs.org/demo-pkg/-/demo-pkg-1.0.0.tgz"
                        }
                    }
                }
            }).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == "/npm/demo-pkg/-/demo-pkg-1.0.0.tgz":
            payload = b"tgz-archive-bytes"
            self.send_response(200)
            self.send_header("Content-Type", "application/gzip")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length else b""
        self._record(body)
        if self.path == "/openai/v1/responses":
            resp = (
                "event: response.completed\n"
                'data: {"ok":true}\n\n'
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)
            return
        if self.path == "/openai/v1/chat/completions":
            self.send_response(302)
            self.send_header("Location", "https://evil.example/leak")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path == "/anthropic/v1/messages?beta=true":
            resp = json.dumps({"provider": "anthropic", "ok": True}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)
            return
        if self.path == "/anthropic/v1/messages/count_tokens":
            resp = b"Z" * 2048
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)
            return
        if self.path == "/gemini/v1beta/models/gemini-drop:streamGenerateContent":
            # Send headers and partial SSE chunk, then abruptly drop the socket mid-stream.
            chunk = b"data: {\"partial\":true}\n\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", "500")
            self.end_headers()
            self.wfile.write(chunk)
            self.wfile.flush()
            self.close_connection = True
            return
        if self.path == "/gemini/v1beta/models/gemini-4:streamGenerateContent?alt=sse":
            resp = b"data: {\"candidates\":[]}\n\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)
            return
        self.send_response(404)
        self.end_headers()


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), StubHandler)
ready_path.write_text(f"{server.server_address[1]}\n", encoding="utf-8")
server.serve_forever()
PY
stub_pid=$!

for _ in $(seq 1 100); do
    [[ -s "$stub_ready" ]] && break
    sleep 0.05
done
[[ -s "$stub_ready" ]] || fail "stub upstream server did not start"
stub_port=$(<"$stub_ready")

secret_env="$test_dir/provider.env"
cat >"$secret_env" <<'EOF'
PR_REVIEW_CODEX_FALLBACK_API_KEY=real-openai-secret-999
ANTHROPIC_API_KEY=real-anthropic-secret-888
PR_REVIEW_GEMINI_FALLBACK_API_KEY=real-gemini-secret-777
EOF
chmod 600 "$secret_env"

ready_file="$test_dir/proxy.ready"
log_file="$test_dir/proxy.jsonl"
cache_dir="$test_dir/cache"

"$proxy_bin" \
    --host 127.0.0.1 \
    --port 0 \
    --ready-file "$ready_file" \
    --log-file "$log_file" \
    --cache-dir "$cache_dir" \
    --secret-env-file "$secret_env" \
    --max-requests 26 \
    --max-request-bytes 512 \
    --max-response-bytes 1024 \
    --max-cache-bytes 80 \
    --timeout 15 \
    --upstream-override "openai=http://127.0.0.1:${stub_port}/openai" \
    --upstream-override "anthropic=http://127.0.0.1:${stub_port}/anthropic" \
    --upstream-override "gemini=http://127.0.0.1:${stub_port}/gemini" \
    --upstream-override "pypi=http://127.0.0.1:${stub_port}/pypi" \
    --upstream-override "pythonhosted=http://127.0.0.1:${stub_port}/pythonhosted" \
    --upstream-override "npm=http://127.0.0.1:${stub_port}/npm" \
    >"$test_dir/proxy.out" 2>"$test_dir/proxy.err" &
proxy_pid=$!

for _ in $(seq 1 100); do
    [[ -s "$ready_file" ]] && break
    sleep 0.05
done
[[ -s "$ready_file" ]] || fail "proxy did not write ready-file: $(cat "$test_dir/proxy.err")"

ready_mode=$(stat -c %a -- "$ready_file")
assert_eq "$ready_mode" "600" "ready-file must have mode 600"
proxy_port=$(sed -n 's/^PORT=//p' "$ready_file")
[[ "$proxy_port" =~ ^[0-9]+$ ]] || fail "ready-file missing PORT=<port>: $(cat "$ready_file")"

base="http://127.0.0.1:${proxy_port}"

# 3. Model API secret injection + dummy auth header replacement + SSE streaming.
openai_resp=$(curl -fsS -X POST "$base/openai/v1/responses" \
    -H 'Authorization: Bearer dummy-placeholder' \
    -H 'Content-Type: application/json' \
    -d '{"input":"hi"}')
assert_contains "$openai_resp" 'event: response.completed' "OpenAI SSE response missing"

anthropic_resp=$(curl -fsS -X POST "$base/anthropic/v1/messages?beta=true" \
    -H 'x-api-key: dummy-placeholder' \
    -H 'Content-Type: application/json' \
    -d '{"messages":[]}')
assert_contains "$anthropic_resp" '"provider": "anthropic"' "Anthropic response missing"

gemini_resp=$(curl -fsS -X POST "$base/gemini/v1beta/models/gemini-4:streamGenerateContent?alt=sse" \
    -H 'x-goog-api-key: dummy-placeholder' \
    -H 'Content-Type: application/json' \
    -d '{"contents":[]}')
assert_contains "$gemini_resp" 'candidates' "Gemini SSE response missing"

# Verify upstream stub received real keys and NOT dummy keys.
jq -se 'any(.[]; .path == "/openai/v1/responses" and .authorization == "Bearer real-openai-secret-999" and .x_api_key == null)' "$stub_hits" >/dev/null ||
    fail "OpenAI upstream did not receive injected Bearer key"
jq -se 'any(.[]; .path == "/anthropic/v1/messages?beta=true" and .x_api_key == "real-anthropic-secret-888" and .authorization == null)' "$stub_hits" >/dev/null ||
    fail "Anthropic upstream did not receive injected x-api-key"
jq -se 'any(.[]; .path == "/gemini/v1beta/models/gemini-4:streamGenerateContent?alt=sse" and .x_goog_api_key == "real-gemini-secret-777")' "$stub_hits" >/dev/null ||
    fail "Gemini upstream did not receive injected x-goog-api-key"

# 4. Disallowed model methods/endpoints and model redirects are blocked.
model_get_code=$(curl -sS -o /dev/null -w '%{http_code}' "$base/openai/v1/models")
assert_eq "$model_get_code" "405" "GET on model route must return 405"

model_bad_ep_code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$base/openai/v1/files/secret-path-token-abc" -d '{}')
assert_eq "$model_bad_ep_code" "403" "disallowed model endpoint must return 403"

model_redir_code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$base/openai/v1/chat/completions" -d '{}')
assert_eq "$model_redir_code" "502" "3xx redirect on model route must be blocked with 502"

# Oversized model request body is rejected with 413 before reading.
big_body=$(python3 -c 'print("a" * 600)')
oversize_req_code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$base/openai/v1/responses" -d "$big_body")
assert_eq "$oversize_req_code" "413" "request exceeding --max-request-bytes must return 413"

# Oversized model response body is rejected with 502.
oversize_model_resp=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$base/anthropic/v1/messages/count_tokens" -d '{}')
assert_eq "$oversize_model_resp" "502" "model response exceeding --max-response-bytes must return 502"

# Mid-stream upstream error after headers are sent must NOT write a second HTTP/1.1 502 response into the stream.
mid_stream_out=$(curl -sS -X POST "$base/gemini/v1beta/models/gemini-drop:streamGenerateContent" -d '{}' 2>/dev/null || true)
assert_contains "$mid_stream_out" '{"partial":true}' "partial SSE chunk missing before drop"
assert_not_contains "$mid_stream_out" 'HTTP/1.1 502' "mid-stream error injected second HTTP response into stream"

# 5. Read-only package registry routes: mutable metadata NOT cached, immutable artifacts cached, redirects validated.
pypi_html=$(curl -fsS "$base/pypi/simple/demo/")
assert_contains "$pypi_html" "http://127.0.0.1:${proxy_port}/pythonhosted/packages/demo-1.0.whl" \
    "PyPI Simple API response did not rewrite files.pythonhosted.org URL to loopback proxy"
pypi_hits_before=$(grep -Fc '"/pypi/simple/demo/"' "$stub_hits")
curl -fsS "$base/pypi/simple/demo/" >/dev/null
pypi_hits_after=$(grep -Fc '"/pypi/simple/demo/"' "$stub_hits")
assert_eq "$pypi_hits_after" "$((pypi_hits_before + 1))" "mutable PyPI index must not be cached"

wheel_first=$(curl -fsS "$base/pythonhosted/packages/demo-1.0.whl")
assert_eq "$wheel_first" "wheel-bytes" "first pythonhosted GET failed"
hits_before=$(grep -Fc '"/pythonhosted/packages/demo-1.0.whl"' "$stub_hits")
wheel_second=$(curl -fsS "$base/pythonhosted/packages/demo-1.0.whl")
assert_eq "$wheel_second" "wheel-bytes" "cached pythonhosted GET failed"
hits_after=$(grep -Fc '"/pythonhosted/packages/demo-1.0.whl"' "$stub_hits")
assert_eq "$hits_after" "$hits_before" "second immutable pythonhosted GET hit upstream instead of cache"

head_code=$(curl -sS -o /dev/null -w '%{http_code}' -I "$base/pythonhosted/packages/demo-1.0.whl")
assert_eq "$head_code" "200" "HEAD on registry route must succeed"

npm_meta=$(curl -fsS "$base/npm/demo-pkg")
assert_contains "$npm_meta" "http://127.0.0.1:${proxy_port}/npm/demo-pkg/-/demo-pkg-1.0.0.tgz" \
    "npm metadata did not rewrite registry.npmjs.org tarball URL to loopback proxy"
npm_meta_hits_before=$(grep -Fc '"/npm/demo-pkg"' "$stub_hits")
curl -fsS "$base/npm/demo-pkg" >/dev/null
npm_meta_hits_after=$(grep -Fc '"/npm/demo-pkg"' "$stub_hits")
assert_eq "$npm_meta_hits_after" "$((npm_meta_hits_before + 1))" "mutable npm metadata must not be cached"

tgz_first=$(curl -fsS "$base/npm/demo-pkg/-/demo-pkg-1.0.0.tgz")
assert_eq "$tgz_first" "tgz-archive-bytes" "first npm tarball GET failed"
npm_hits_before=$(grep -Fc '"/npm/demo-pkg/-/demo-pkg-1.0.0.tgz"' "$stub_hits")
tgz_second=$(curl -fsS "$base/npm/demo-pkg/-/demo-pkg-1.0.0.tgz")
assert_eq "$tgz_second" "tgz-archive-bytes" "cached npm tarball GET failed"
npm_hits_after=$(grep -Fc '"/npm/demo-pkg/-/demo-pkg-1.0.0.tgz"' "$stub_hits")
assert_eq "$npm_hits_after" "$npm_hits_before" "second immutable npm tarball GET hit upstream instead of cache"

# Unapproved registry redirect blocked (502); allowlisted redirect rewritten.
evil_redir_code=$(curl -sS -o /dev/null -w '%{http_code}' "$base/pypi/redirect-evil")
assert_eq "$evil_redir_code" "502" "unapproved external registry redirect must return 502"

ok_redir_hdr=$(curl -sS -D - -o /dev/null "$base/pypi/redirect-ok")
assert_contains "$ok_redir_hdr" "Location: http://127.0.0.1:${proxy_port}/pythonhosted/packages/demo-1.0.whl" \
    "allowlisted registry redirect was not rewritten to loopback proxy"

# Oversized registry response rejected (502).
huge_resp_code=$(curl -sS -o /dev/null -w '%{http_code}' "$base/pythonhosted/packages/huge.whl")
assert_eq "$huge_resp_code" "502" "registry response exceeding --max-response-bytes must return 502"

post_registry_code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$base/pypi/simple/demo/" -d 'x=1')
assert_eq "$post_registry_code" "405" "POST to read-only PyPI route must return 405"
put_registry_code=$(curl -sS -o /dev/null -w '%{http_code}' -X PUT "$base/npm/demo-pkg" -d '{}')
assert_eq "$put_registry_code" "405" "PUT to read-only npm route must return 405"

# 6. Path safety: unknown routes, traversal, and absolute proxy URI rejected.
unknown_code=$(curl -sS -o /dev/null -w '%{http_code}' "$base/secret-route-token-xyz/secret")
assert_eq "$unknown_code" "404" "unknown route must return 404"

traversal_code=$(curl -sS --path-as-is -o /dev/null -w '%{http_code}' "$base/pypi/../etc/passwd")
assert_eq "$traversal_code" "403" "path traversal must return 403"

abs_status=$(python3 - "$proxy_port" <<'PY'
import socket, sys
port = int(sys.argv[1])
with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
    s.sendall(b"GET http://evil.example/steal HTTP/1.1\r\nHost: evil.example\r\nConnection: close\r\n\r\n")
    line = s.recv(4096).split(b"\r\n", 1)[0].decode("ascii", errors="replace")
print(line.split()[1] if len(line.split()) >= 2 else line)
PY
)
assert_eq "$abs_status" "403" "absolute proxy-style URI must return 403"

# 7. Request ceiling (--max-requests 24 reached above -> next gets 429).
limit_code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$base/openai/v1/responses" -d '{}')
assert_eq "$limit_code" "429" "exceeding --max-requests must return 429"

# Cache eviction under --max-cache-bytes 80 kept at most one cached artifact.
cached_bodies=$(find "$cache_dir" -type f -name '*.body' | wc -l)
assert_eq "$cached_bodies" "1" "--max-cache-bytes eviction did not bound cached artifact count"

# 8. Audit log & cache permissions, ZERO secrets and ZERO client-injected unknown route/path tokens in log.
log_mode=$(stat -c %a -- "$log_file")
assert_eq "$log_mode" "600" "proxy log file must have mode 600"
cache_dir_mode=$(stat -c %a -- "$cache_dir")
assert_eq "$cache_dir_mode" "700" "cache dir must have mode 700"
bad_cache_perms=$(find "$cache_dir" -type f -perm /077 -print)
[[ -z "$bad_cache_perms" ]] || fail "cache files have overly broad permissions: $bad_cache_perms"

log_text=$(<"$log_file")
assert_not_contains "$log_text" "real-openai-secret-999" "OpenAI secret leaked to proxy log"
assert_not_contains "$log_text" "real-anthropic-secret-888" "Anthropic secret leaked to proxy log"
assert_not_contains "$log_text" "real-gemini-secret-777" "Gemini secret leaked to proxy log"
assert_not_contains "$log_text" "dummy-placeholder" "dummy auth header leaked to proxy log"
assert_not_contains "$log_text" "secret-route-token-xyz" "unknown client route leaked into proxy audit log"
assert_not_contains "$log_text" "secret-path-token-abc" "blocked client path leaked into proxy audit log"
jq -se 'all(.[]; has("ts") and has("method") and has("route") and has("path") and has("status") and has("cached")) and any(.[]; .cached == true)' "$log_file" >/dev/null ||
    fail "proxy JSONL log missing required fields or cached=true entry"

# 9. --allow-route restricts enabled routes, and --exit-on-stdin-eof + stdout readiness works across pipes.
kill "$proxy_pid" 2>/dev/null || true
wait "$proxy_pid" 2>/dev/null || true
proxy_pid=""

pipe_ctl="$test_dir/pipe.ctl"
pipe_ready="$test_dir/pipe.ready"
mkfifo -m 600 "$pipe_ctl"
exec {ctl_fd}<>"$pipe_ctl"
(
    exec {ctl_fd}>&-
    exec "$proxy_bin" \
        --host 127.0.0.1 \
        --port 0 \
        --secret-env-file "$secret_env" \
        --allow-route openai \
        --allow-route pypi \
        --exit-on-stdin-eof \
        --upstream-override "openai=http://127.0.0.1:${stub_port}/openai" \
        --upstream-override "anthropic=http://127.0.0.1:${stub_port}/anthropic" \
        --upstream-override "pypi=http://127.0.0.1:${stub_port}/pypi"
) <"$pipe_ctl" >"$pipe_ready" 2>"$test_dir/pipe.err" &
proxy_pid=$!

for _ in $(seq 1 100); do
    [[ -s "$pipe_ready" ]] && break
    sleep 0.05
done
[[ -s "$pipe_ready" ]] || fail "piped proxy did not print PORT on stdout: $(cat "$test_dir/pipe.err")"
pipe_port=$(sed -n 's/^PORT=//p' "$pipe_ready")
[[ "$pipe_port" =~ ^[1-9][0-9]*$ ]] || fail "invalid stdout PORT: $(cat "$pipe_ready")"

disabled_route_code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:${pipe_port}/anthropic/v1/messages" -d '{}')
assert_eq "$disabled_route_code" "403" "route omitted from --allow-route must return 403"

# Closing stdin FIFO must trigger clean shutdown without kill.
exec {ctl_fd}>&-
for _ in $(seq 1 60); do
    kill -0 "$proxy_pid" 2>/dev/null || break
    sleep 0.05
done
if kill -0 "$proxy_pid" 2>/dev/null; then
    fail "proxy with --exit-on-stdin-eof did not exit after stdin EOF"
fi
wait "$proxy_pid" || fail "proxy with --exit-on-stdin-eof exited non-zero"
proxy_pid=""

# 10. Pre-thread concurrency limit (--max-concurrency 1) rejects second connection with 503 BEFORE parsing headers.
conc_ready="$test_dir/conc.ready"
"$proxy_bin" \
    --host 127.0.0.1 \
    --port 0 \
    --ready-file "$conc_ready" \
    --max-concurrency 1 \
    --client-timeout 5 \
    --secret-env-file "$secret_env" \
    --upstream-override "openai=http://127.0.0.1:${stub_port}/openai" \
    >"$test_dir/conc.out" 2>"$test_dir/conc.err" &
proxy_pid=$!

for _ in $(seq 1 100); do
    [[ -s "$conc_ready" ]] && break
    sleep 0.05
done
[[ -s "$conc_ready" ]] || fail "concurrency proxy did not start"
conc_port=$(sed -n 's/^PORT=//p' "$conc_ready")

conc_status=$(python3 - "$conc_port" <<'PY'
import socket, sys, time
port = int(sys.argv[1])
# Hold the single worker slot open BEFORE sending headers (slowloris simulation).
s1 = socket.create_connection(("127.0.0.1", port), timeout=5)
s1.sendall(b"GET /")
time.sleep(0.1)
try:
    with socket.create_connection(("127.0.0.1", port), timeout=5) as s2:
        data = s2.recv(4096).decode("ascii", errors="replace")
        first = data.split("\r\n", 1)[0]
        print(first.split()[1] if len(first.split()) >= 2 else first)
finally:
    s1.close()
PY
)
assert_eq "$conc_status" "503" "second concurrent connection while slot is held before headers must get 503"
kill "$proxy_pid" 2>/dev/null || true
wait "$proxy_pid" 2>/dev/null || true
proxy_pid=""

# 11. Missing key returns 503 for that route.
ready_nokey="$test_dir/proxy-nokey.ready"
env -i PATH="$PATH" "$proxy_bin" \
    --host 127.0.0.1 \
    --port 0 \
    --ready-file "$ready_nokey" \
    --upstream-override "openai=http://127.0.0.1:${stub_port}/openai" \
    >"$test_dir/nokey.out" 2>"$test_dir/nokey.err" &
proxy_pid=$!

for _ in $(seq 1 100); do
    [[ -s "$ready_nokey" ]] && break
    sleep 0.05
done
[[ -s "$ready_nokey" ]] || fail "unconfigured proxy did not start"
nokey_port=$(sed -n 's/^PORT=//p' "$ready_nokey")
nokey_code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:${nokey_port}/openai/v1/responses" -d '{}')
assert_eq "$nokey_code" "503" "unconfigured API key must return 503"

printf 'pr_review_proxy_test.sh: all tests passed\n'
