#!/bin/sh
# Guard: credentials must not reach log lines.
#
# 1. A URL can carry a secret (Google AI Studio authenticates with `?key=<api key>`,
#    others use tokens in the query string or `user:password@`), so every log line that
#    prints a URL must format it through `redact.url(...)` (`{f}` specifier).
# 2. Token endpoints answer with credentials: in the auth code and the Copilot client a
#    logged response body must go through `redact.body(...)`.
#
# Usage: scripts/check-log-secrets.sh   (run from the repository root; exits 1 on violations)

cd "$(dirname "$0")/.." || exit 2

LOG_CALL='log\.(debug|info|warn|err)\('

# 1. URL-like arguments in log calls without redaction
urls=$(grep -rnE "${LOG_CALL}.*(\burl\b|req\.url|token_endpoint|device_code_url|token_url|\buri\b)" src --include='*.zig' \
    | grep -v 'redact\.' \
    | grep -vE ':[0-9]+:[[:space:]]*//' \
    | grep -v '// log-ok')

# 2. Response bodies of token endpoints in log calls without redaction
bodies=$(grep -rnE "${LOG_CALL}.*response\.body" src/core/auth src/core/providers/copilot --include='*.zig' \
    | grep -v 'redact\.' \
    | grep -vE ':[0-9]+:[[:space:]]*//' \
    | grep -v '// log-ok' \
    | grep -v 'body\.len')

if [ -n "$urls$bodies" ]; then
    echo "check-log-secrets: log lines that may leak credentials (use redact.url / redact.body, or mark '// log-ok'):" >&2
    [ -n "$urls" ] && echo "$urls" >&2
    [ -n "$bodies" ] && echo "$bodies" >&2
    exit 1
fi

echo "check-log-secrets: ok"
