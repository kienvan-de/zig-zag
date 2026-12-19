# Refactoring plan — core talks to the outside only through consumer-implemented interfaces

Status legend: `[ ]` todo · `[x]` done · `[~]` done with a note (see "Notes / deviations" at the end).
This file is the checklist for the final evaluation: every box must be checked, or the deviation explained.

---

## 0. Principle

`zag-core` (`src/core/`) is business logic. It never decides **how** to talk to the environment:

- it never opens/reads/writes/renames/deletes files, resolves paths, or reads environment variables;
- it never spawns processes (curl, browser) or reads process/OS statistics;
- it never runs a listener for an OAuth redirect.

Whenever it needs something from the outside it **calls a function the consumer registered** and works
with the value it gets back. Whenever it has something worth keeping it **hands the value to the consumer**.
With nothing registered core degrades gracefully (in-memory state, zeros, or an explicit "not configured" error).

Kept in core on purpose (runtime primitives, not environment access): `time`, `sync`, `net` (TCP/HTTP client
sockets used for provider calls), `log` (default sink writes stderr), the HTTP client for provider APIs.

## 1. Phase 1 — persistence (DONE in previous iterations, listed for the final evaluation)

| Item | Core interface | Consumer implementation |
|---|---|---|
| Smart-routing position | `smart_routing.Store` / `setStore` (`save(allocator, []RoutingState)`) | `src/config.zig` (`installRoutingStore`) — patches `current_model` into `config.json` |
| Metrics (usage + period) | `metrics.Store` / `setStore` (`load`, `save`) | `src/metrics.zig` (`install`) — `metrics.json` |
| Copilot OAuth token | `copilot_store.TokenStore` / `setTokenStore` (`load`, `save`, `delete`; keyed by `client_id`) | `src/copilot.zig` (`install`) — `apps.json` |
| `config.json` access | none in core; `config.set(cfg)` only | `src/config.zig` — path, load, `readRaw`/`writeRaw`, mutex |
| File helpers | none in core | `src/fs.zig` (read/write, `atomicWriteFile`, dirs, path conventions) |
| Other issue items | `metrics.setPeriodStart`, `log.setLevelSink` + truncation fix, `dispatcher.completeOutcome` | — |

Phase 1 checklist (all done): [x] stores · [x] wrapper implementations · [x] `fs.zig` moved to wrapper ·
[x] `no_file_access_test.zig` · [x] `scripts/check-core-fs.sh` · [x] docs · [x] 41/41 integration.

## 2. Phase 2 — environment access (THIS PLAN)

Decisions (agreed):
- **A. Pull model for interactive auth**: core builds PKCE/state/URL, asks the consumer to obtain the
  authorization `code` (open link + listen for the redirect), then verifies `state` and exchanges the code itself.
- **Transport interface for curl**: core no longer knows curl. It asks a consumer-registered HTTP transport.
- **Process stats** come from a consumer-registered source.
- **No authorizer registered** → HAI interactive auth fails with an explicit error (there is no link to open).
- **`env` moves to the wrapper**; `callback_server` (listener + browser opener) moves to the wrapper.

### 2.1 New / changed interfaces in core

#### (a) Authorizer — `src/core/auth/authorizer.zig` (new), exported as `core.auth.authorizer`
```zig
pub const AuthorizationRequest = struct {
    auth_url: []const u8,        // fully built authorization URL (PKCE challenge + state included)
    redirect_port: u16,          // where the IdP will redirect (from the provider config)
    redirect_path: []const u8,
    expected_state: []const u8,  // the consumer may validate it early (to serve an error page); core re-checks
    timeout_ms: u64,
};
pub const AuthorizationResponse = struct { code: []u8, state: []u8; deinit(allocator) };  // allocated with the passed allocator
pub const Authorizer = *const fn (allocator: Allocator, request: AuthorizationRequest) anyerror!AuthorizationResponse;
pub fn setAuthorizer(?Authorizer) void;
pub fn authorize(allocator, request) !AuthorizationResponse; // error.AuthorizerNotConfigured when none
pub const AuthorizerError = error{ AuthorizerNotConfigured, StateMismatch };
```
Core flow (`HaiClient.browserAuthFlow`): discover → PKCE → redirect URI → auth URL → **`authorize()`** →
**core verifies `response.state == expected_state`** (`error.StateMismatch`) → exchange code (verifier never leaves core) → cache.
`BrowserAuthOptions` and `AuthOptions` (`callback_success_html`, `callback_error_html`) are removed from core;
the consumer's authorizer owns the pages. `initiateAuth(allocator, provider)` loses its `options` parameter.

#### (b) Transport — `src/core/transport.zig` (new, replaces `curl.zig`), exported as `core.transport`
```zig
pub const Request = struct { method: []const u8, url: []const u8, headers: []const std.http.Header, body: ?[]const u8 };
pub const Response = struct { status: std.http.Status, body: []u8, allocator; deinit() };
pub const Transport = struct { request: *const fn (allocator: Allocator, request: Request) anyerror!Response };
pub fn setTransport(?*const Transport) void;
pub const Client = struct { /* same duck-typed methods as HttpClient/CurlClient:
    get, getJson, getUncompressed, post, postForm, postFormUncompressed */ };
pub const TransportError = error{ TransportNotConfigured, TransportFailed, OutOfMemory };
```
`oauth.zig`, `oidc.zig` and the HAI client keep their `anytype` client usage; `HaiClient.curl_client` → `transport_client`.
`HaiClient.init` no longer fails when curl is missing; the failure surfaces on the first request
(`TransportNotConfigured` / `TransportFailed`). Consumer errors are logged and mapped to `TransportFailed`.

#### (c) Process stats — in `src/core/metrics.zig`
```zig
pub const ProcessStats = struct { memory_bytes: u64 = 0, cpu_time_us: u64 = 0 };
pub const ProcessStatsSource = *const fn () ProcessStats;
pub fn setProcessStatsSource(?ProcessStatsSource) void;   // snapshot() calls it; zeros when none
```
`getProcessStats` (mach `task_info`, `/proc/self/statm`, Windows `K32GetProcessMemoryInfo`, rusage, CPU clock) leaves core.

### 2.2 Consumer (wrapper) implementations

| New wrapper file | Contents | Registered by |
|---|---|---|
| `src/curl.zig` | curl arg building, spawn, child pipe reading, status parsing, curl path probing (old `core/platform.zig` + `core/curl.zig`) | `curl.install()` → `transport.setTransport` |
| `src/auth_callback.zig` | old `core/auth/callback_server.zig` (listener, state check, success/error pages, `openBrowser`) + `authorize()` glue using `templates/` pages | `auth_callback.install()` → `auth.authorizer.setAuthorizer` |
| `src/process_stats.zig` | old `getProcessStats` incl. `/proc` read | `process_stats.install()` → `metrics.setProcessStatsSource` |
| `src/env.zig` | old `core/env.zig` (`getenv` wrapper) | — (used by wrapper modules) |

`main.zig` and `lib.zig` call all `install()` functions (next to the Phase-1 ones) before anything can use them.

### 2.3 Removed from core
`src/core/sys.zig`, `src/core/platform.zig`, `src/core/curl.zig`, `src/core/auth/callback_server.zig`, `src/core/env.zig`;
exports `core.curl`, `core.platform`, `core.env`; `errors.CallbackError`, `errors.CurlError` (replaced by `AuthorizerError`/`TransportError`);
`auth.CallbackConfig`/`CallbackResult` re-exports.

### 2.4 Behaviour that must NOT change (for the shipped server/app)
- HAI auth via `POST /v1/config/hai/auth` still opens the browser, waits ≤120 s, exchanges, caches. Pages are the same templates.
- Auto re-auth (`utils.tryAutoReauth`) still works for HAI/SAP AI Core. (HAI now uses the REST pages instead of the inline default pages — noted.)
- `GET /v1/models`, chat/messages, metrics output, `lib.zig` stats (`memory_bytes`, `cpu_time_us`) unchanged.
- curl is invoked with exactly the same arguments as before.

---

## 3. Work breakdown (checklist)

### Step 1 — Interfaces in core (tests first)
- [x] 1.1 `auth/authorizer.zig`: types, `setAuthorizer`, `authorize`, `AuthorizerError`; export from `auth/mod.zig`
- [x] 1.2 `transport.zig`: `Request`/`Response`/`Transport`, `setTransport`, `Client` (6 duck-typed methods), `TransportError`; export from `root.zig`
- [x] 1.3 `metrics.zig`: `ProcessStats`, `ProcessStatsSource`, `setProcessStatsSource`; `snapshot()` uses it; delete `getProcessStats` + mach/Windows externs
- [x] 1.4 `errors.zig`: drop `CallbackError`/`CurlError`, add `TransportError` (and keep `AuthorizerError` next to the interface)

### Step 2 — Core flow changes
- [x] 2.1 `hai/client.zig`: `transport_client`; `browserAuthFlow()` uses `authorize()` + core state check; no `BrowserAuthOptions`
- [x] 2.2 `config.zig`: remove `AuthOptions`; `initiateAuth(allocator, provider)`; `initiateHaiAuth` without options; docs
- [x] 2.3 `utils.zig`: `tryAutoReauth` call without options
- [x] 2.4 delete `curl.zig`, `platform.zig`, `sys.zig`, `auth/callback_server.zig`, `env.zig` from core; fix `root.zig` exports and unit-test list

### Step 3 — Wrapper implementations
- [x] 3.1 `src/env.zig` (moved); update `fs.zig`, `config.zig`, `metrics.zig`, `log.zig`, `handlers/tools.zig`, tests; integration tooling gets env without a second module owning the same file
- [x] 3.2 `src/curl.zig` (+ probing), tested against a fake `curl` script
- [x] 3.3 `src/auth_callback.zig` (+ `authorize()`), listener tests kept
- [x] 3.4 `src/process_stats.zig`
- [x] 3.5 `main.zig`, `lib.zig`: register all; `handlers/config.zig`: drop `AuthOptions` usage; `fs.zig`: re-add `File.readAll`
- [x] 3.6 `src/unit_tests.zig`: include the new modules

### Step 4 — Guard and docs
- [x] 4.1 `scripts/check-core-fs.sh`: no exemptions; also forbid `std.process.spawn`, `/proc/`, `getenv`, `posix.open/read`, `@import("env.zig")`, `curl`/browser commands
- [x] 4.2 `docs/embedding.md`, `README.md`, `AGENTS.md`, `root.zig` header: interface table (6 hooks) and rules
- [x] 4.3 `build.zig`: wrapper modules for test tooling if needed; `justfile` unchanged

### Step 5 — Verification
- [x] 5.1 `zig build check-core-fs` (zero exemptions)
- [x] 5.2 `zig build test-unit` (core + wrapper), no leaks
- [x] 5.3 `zig build test` full (41/41 integration)
- [x] 5.4 builds: debug, `exec:rls`, `lib:dbg`, Linux x86_64 cross-compile
- [x] 5.5 old-vs-new binary comparison on the REST surface (config GET/POST, smart-routing reset, Copilot status/DELETE) — unchanged
- [x] 5.6 process stats: wrapper unit test returns non-zero memory (macOS), `lib:dbg` compiles; **plus** HAI login end-to-end, old vs new binary (see notes)

---

## 4. Test plan

| Area | Test | Where |
|---|---|---|
| Authorizer | `authorize` calls the registered fn and returns code/state; none registered → `AuthorizerNotConfigured` | core `auth/authorizer.zig` |
| HAI flow | fake transport (discovery + token JSON) + fake authorizer → token cached; state mismatch → `StateMismatch`, no exchange; authorizer error propagates; no authorizer → error | core `providers/hai/client.zig` |
| Transport | request mapping for all 6 methods (method/url/headers/body); consumer error → `TransportFailed`; none → `TransportNotConfigured`; response freed | core `transport.zig` |
| Process stats | source used by `snapshot()`; zeros without source | core `metrics.zig` |
| curl impl | fake `curl` shell script: args are `-s -S -w "\n%{http_code}" -X M -H … -d … url`, status/body parsed, non-zero exit → error, missing binary → error | wrapper `src/curl.zig` |
| Probing | `resolveToolPath` finds first existing candidate, errors when none | wrapper `src/curl.zig` |
| Callback listener | existing `CallbackResult` test + state/ path handling via loopback connection | wrapper `src/auth_callback.zig` |
| Process stats impl | non-zero memory on macOS/Linux; CPU time ≥ 0 | wrapper `src/process_stats.zig` |
| No OS access | `no_file_access_test` extended: with **nothing registered**, run HAI-less flows (+ `snapshot()`), scratch dir stays empty | wrapper `src/no_file_access_test.zig` |
| Guard | `check-core-fs.sh` fails when a forbidden call is added to a core file (checked manually once) | script |

## 5. Risks
1. **HAI auth has no integration coverage** → mitigated by the fake-transport/fake-authorizer unit tests and the fake-curl wrapper test.
2. **`env.zig` file shared by two modules** in the test tooling graph → avoid by not creating a standalone `env` module for the same file.
3. **`lib.zig` (macOS app) path** is not exercised by tests → review the `install()` calls there by hand.
4. **Behaviour change**: auto-reauth now shows the REST template pages; documented above.
5. **Public API break** for external embedders: `core.curl`, `core.platform`, `core.env`, `initiateAuth` signature.

## 6. Out of scope
`time`, `sync`, `net`, `log` default stderr sink, the provider HTTP client (`core/client.zig`), `AuthStatus` semantics,
version bump (`just release`), any commit (waits for review).

## 7. Notes / deviations (filled in after implementation)

Results: guard OK (no exemptions) · unit tests 62 core + 33 wrapper, no leaks · 41/41 integration · builds: debug, `exec:rls`, `lib:dbg`, Linux x86_64 cross-compile (Linux tests not run).

1. **HAI login verified end-to-end, old binary vs new binary.** Real curl, real local listener, a fake `open` on PATH that delivers the redirect, and a python mock IdP (discovery + token endpoint). `status → POST auth → status` gave `unauthenticated → authenticated → authenticated` on both; the IdP saw exactly one token request with the code and a PKCE verifier on both.
2. **Pre-existing: `waitForCallback` does not enforce its timeout when nobody connects.** `accept()` blocks, and the deadline is only checked between connections, so a login the user never completes blocks the thread (and the HAI "auth in progress" flag) indefinitely instead of failing after 120 s. The code was moved verbatim; a test would hang, so none covers it. Not fixed here (scope) — candidate follow-up: `poll()` the listening socket with the remaining time.
3. **Pre-existing: a forged-`state` request to the listener is ignored** (listener keeps waiting for the real redirect); only missing `code`/`state` abort. Kept; core additionally verifies `state` on the response (`StateMismatch`), which is new defence in depth. Both behaviours are unit-tested.
4. **`env` is re-exported from `src/fs.zig`** (`fs.env`) so the integration-test tooling, which receives `fs.zig` as a module, needs a single import (a second module owning `env.zig` would put the file in two modules).
5. **`HaiClient.init` can no longer fail because curl is missing**; the failure appears on the first request as `TransportFailed` (curl not found/failed) or `TransportNotConfigured`. `checkAuthStatus("hai")` therefore no longer reports unauthenticated *because of* a missing curl — it reports it because there is no cached token (same observable result).
6. **Auto re-auth now serves the REST template pages** (the registered authorizer always uses `templates/callback_*.html`); previously `tryAutoReauth` used the inline default pages.
7. **`initiateAuth` lost its `options` parameter**, `AuthOptions`, `BrowserAuthOptions`, `CallbackConfig`/`CallbackResult` re-exports, `core.curl`, `core.platform`, `core.env` — breaking for external embedders (none known).
8. **Without an authorizer** `initiateAuth("hai")` returns `.err = "No authorizer configured"`.
9. Windows-specific process-stats code (`K32GetProcessMemoryInfo`) moved verbatim and was **not compiled for Windows** here.
10. `curl.zig` unit tests execute a real `curl` once (loopback port 1, expects a failure) in addition to the fake-script tests; they need `/tmp` and `/bin/sh`.

---

## 8. Phase 3 — runtime config reload and listener timeout (follow-up)

Triggered by two findings while testing on the dev server (see section 7, items about the listener and the
config POST). Plan and results:

### 8.1 Listener timeout (`src/auth_callback.zig`)
- [x] `waitForCallback`: `poll()` the listening socket for the remaining time before every `accept()`; on expiry return `error.Timeout`
- [x] per-connection read limit (`CallbackConfig.read_timeout_ms`, default 5 s): silent/speculative connections are dropped and the listener keeps waiting
- [x] single `defer server.deinit()` (the old code could close the listener twice on error paths)
- [x] tests: no client → `Timeout` within the limit and the port is free again; a silent connection followed by the real redirect still succeeds quickly
- [x] e2e with the real binary: a login the user walks away from ends with an error after 120 s, the port is free, and a retry works immediately (see notes)

### 8.2 Config reload without restart (`src/core/config.zig`, `handlers/config.zig`)
- [x] `config.acquire()` / `Lease` (`config()`, `retain()`, `release()`) replace `config.get()`; snapshots are reference counted
- [x] `config.stage()` + `Staged.commit()/discard()`, and `config.reload()`; `error.InvalidJson` vs `error.InvalidConfigFormat`
- [x] callers converted: `dispatcher.complete`, `dispatcher.listModels`, `checkAuthStatus` / `initiateAuth` / `revokeAuth`, `handlers/stats.zig`; the Copilot device-flow task keeps its own lease
- [x] on commit: cached model lists of changed/added/removed providers are dropped; tokens are kept
- [x] `POST /v1/config/data`: stage → write file → commit → reload smart routing + pricing; an unusable config is rejected (400) *before* anything is written
- [x] tests (leak-checked): lease keeps the old generation, retained lease for background work, staged reject/discard, cache invalidation, `jsonEql`, 4 reader threads while reloading 60×
- [x] fixed a latent bug in the dispatcher test fixture (config pointer to a returned-by-value local)
- [x] dev-server check: add provider via POST → usable immediately; alias rollover persisted; `{"nope":1}` → 400 with the file untouched; remove provider → next call fails cleanly; stats/models fine
- [x] docs: `docs/embedding.md` (runtime changes), `AGENTS.md`, `root.zig` header

Not reloaded (still need a restart): server host/port/pool sizes, logging, statistics (wrapper-owned `AppConfig`).

---

## 9. Phase 4 — credentials never reach logs (follow-up)

Found while smoke-testing against the real config: with `logging.level = debug` the HTTP client logged
the full request URL, and Google AI Studio authenticates with `?key=<api key>` in the URL.

- [x] `src/core/redact.zig`: zero-allocation `{f}` formatters — `redact.url()` masks sensitive query parameters (`key`, `api_key`, `token`, `access_token`, `client_secret`, `signature`, ...; case-insensitive) and the password of `user:password@`; `redact.body()` masks string values of sensitive JSON keys (`access_token`, `refresh_token`, `id_token`, `token`, `device_code`, `client_secret`, `api_key`, ...) in raw text, including truncated/unparseable bodies
- [x] applied at every log site that prints a URL: `core/client.zig` (14 sites), `transport.zig`, `curl.zig`, `auth_callback.zig`, OAuth endpoints (`auth/oauth.zig`), SAP AI Core, HAI, Copilot
- [x] applied to token-endpoint response bodies logged on failure: `auth/oauth.zig` and the Copilot token exchange (a token response that fails to parse is still a token response)
- [x] unit tests (`redact.zig`): the exact Google `?key=` case, case-insensitivity, userinfo, fragments/no query/malformed input, nested/escaped JSON, values equal to key names, truncated bodies, and a test through the real `log` facade that the captured line contains no secret
- [x] `scripts/check-log-secrets.sh` (+ `zig build check-log-secrets`, part of `zig build test`, `just check-log-secrets`): fails on a log line that prints a URL without `redact.url`, or a token-endpoint body without `redact.body`; `// log-ok` marks a deliberate exception (checked that it catches both cases)
- [x] e2e with the real binary and debug logging against a local mock Google server: the upstream received the real key (behaviour intact), the log shows `...models?key=***`, zero occurrences of the key in the log
- [x] docs: `AGENTS.md`

Not changed on purpose: prompts and model output are still logged at debug level (SAP AI Core request payload/response, `Raw request payload` on parse errors) — privacy, not credentials; worth a separate decision.
