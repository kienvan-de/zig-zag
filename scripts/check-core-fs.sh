#!/bin/sh
# Guard: core (src/core) must not talk to the environment on its own.
#
# Core is business logic. Whenever it needs something from the outside (files,
# environment variables, processes, OS statistics, a browser, a listener) it calls
# a function the consumer registered, and whenever it has something to keep it
# hands the value to the consumer:
#   smart_routing.Store, metrics.Store, copilot_store.TokenStore   (persistence)
#   metrics.setProcessStatsSource                                  (process stats)
#   transport.setTransport                                         (HTTP for TLS-constrained endpoints)
#   auth.authorizer.setAuthorizer                                  (interactive login step)
#
# So nothing under src/core may open/read/write/rename/delete files, resolve paths,
# read environment variables, spawn processes or read /proc. There are no exemptions
# except comment lines. The implementations live in the wrapper (src/fs.zig,
# src/env.zig, src/curl.zig, src/auth_callback.zig, src/process_stats.zig, ...).
#
# Usage: scripts/check-core-fs.sh   (run from the repository root; exits 1 on violations)

cd "$(dirname "$0")/.." || exit 2

PATTERN='@import\("(\.\./)*(fs|env|sys|platform)\.zig"\)|fs\.cwd\(\)|openFileAbsolute|std\.fs\.|std\.Io\.Dir|createFile|atomicWriteFile|deleteFile|readFileAlloc|zigZagDataPath|vendorConfigPath|std\.process\.(spawn|run|Child|exec)|/proc/|getenv|posix\.(open|read)|std\.c\.(open|read|fork|execv)|xdg-open|cmd\.exe|"curl"'

violations=$(grep -rnE "$PATTERN" src/core --include='*.zig' \
    | grep -vE ':[0-9]+:[[:space:]]*//')

if [ -n "$violations" ]; then
    echo "check-core-fs: core must not talk to the environment — register a consumer interface instead:" >&2
    echo "$violations" >&2
    exit 1
fi

echo "check-core-fs: ok"
