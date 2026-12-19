# AGENTS.md - AI Agent Context for zig-zag

## Overview

**zig-zag** is a blazing-fast LLM (Large Language Model) proxy written in **Zig**. It provides a unified OpenAI-compatible API that routes requests to multiple LLM providers (OpenAI, Anthropic, SAP AI Core, SAP HAI, GitHub Copilot, and any compatible provider).

| Aspect | Details |
|--------|---------|
| **Language** | Zig 0.15 |
| **Total LOC** | ~19,600 lines |
| **Purpose** | LLM API Gateway/Proxy |
| **API Style** | OpenAI-compatible + Anthropic Messages API |
| **Platforms** | macOS (native app), Linux, Windows |

---

## Project Structure

```
zig-zag/
├── version.txt                  # Single source of truth for version (semver)
├── build.zig                    # Zig build configuration (reads version.txt)
├── src/
│   ├── main.zig                 # CLI entry point (103 LOC)
│   ├── lib.zig                  # C FFI library for macOS app (366 LOC)
│   ├── server.zig               # HTTP server implementation (311 LOC)
│   ├── router.zig               # Request routing (110 LOC)
│   ├── config.zig               # Configuration loader (465 LOC)
│   ├── client.zig               # HTTP client for upstream providers (518 LOC)
│   ├── curl.zig                 # Curl-based HTTP client for TLS-constrained servers (221 LOC)
│   ├── http.zig                 # HTTP utilities (59 LOC)
│   ├── metrics.zig              # CPU, memory, token, cost tracking — persisted (397 LOC)
│   ├── pricing.zig              # Pricing engine — per-token cost, auto-update (562 LOC)
│   ├── errors.zig               # Centralized error types (100 LOC)
│   ├── log.zig                  # Logging system (461 LOC)
│   ├── utils.zig                # Utilities + budget enforcement (134 LOC)
│   ├── worker_pool.zig          # Thread pool for concurrent requests (249 LOC)
│   ├── provider.zig             # Provider abstraction (137 LOC)
│   ├── auth/                    # Authentication modules
│   │   ├── mod.zig              # Auth module exports (45 LOC)
│   │   ├── oidc.zig             # OIDC discovery (427 LOC)
│   │   ├── oauth.zig            # OAuth token exchange & refresh (740 LOC)
│   │   ├── pkce.zig             # PKCE challenge generation (104 LOC)
│   │   └── callback_server.zig  # Local callback server for browser auth (353 LOC)
│   ├── cache/
│   │   ├── token_cache.zig      # OAuth token caching (238 LOC)
│   │   └── app_cache.zig        # Application-level cache (123 LOC)
│   ├── handlers/                # HTTP request handlers
│   │   ├── chat.zig             # /v1/chat/completions handler (610 LOC)
│   │   ├── messages.zig         # /v1/messages handler — Anthropic Messages API (437 LOC)
│   │   ├── models.zig           # /v1/models handler (467 LOC)
│   │   ├── config.zig           # /v1/config/* handler — read/write config, auth flows (504 LOC)
│   │   └── template.zig         # /v1/html/* handler — serves embedded HTML pages (151 LOC)
│   ├── templates/               # Compile-time embedded HTML pages
│   │   ├── mod.zig              # Template registry (@embedFile) (30 LOC)
│   │   ├── config.html          # Web-based configuration UI
│   │   └── device_flow.html     # GitHub Copilot device flow auth page
│   └── providers/               # LLM provider implementations
│       ├── openai/              # OpenAI provider
│       │   ├── client.zig       # API client (213 LOC)
│       │   ├── transformer.zig  # Request/response transformation (741 LOC)
│       │   └── types.zig        # Type definitions (987 LOC)
│       ├── anthropic/           # Anthropic/Claude provider
│       │   ├── client.zig       # API client (203 LOC)
│       │   ├── transformer.zig  # Protocol translation — Messages API ↔ OpenAI (1024 LOC)
│       │   └── types.zig        # Type definitions (959 LOC)
│       ├── sap_ai_core/         # SAP AI Core provider
│       │   ├── client.zig       # Client with OAuth (365 LOC)
│       │   ├── transformer.zig  # Transformation (497 LOC)
│       │   └── types.zig        # Types (203 LOC)
│       ├── hai/                 # SAP HAI provider
│       │   └── client.zig       # Client with OIDC + browser auth (478 LOC)
│       └── copilot/             # GitHub Copilot provider
│           └── client.zig       # Client with GitHub OAuth + token exchange + device flow (942 LOC)
├── include/
│   └── zig-zag.h                # C header for FFI
├── ui/
│   └── macos/
│       └── zig-zag/             # Native macOS menu bar app (Swift)
├── test/
│   ├── integration/             # Integration test framework
│   └── cases/                   # Integration test cases
├── README.md                    # Main documentation
├── AGENTS.md                    # This file
└── justfile                     # Development tasks (build, test, release)
```

---

## Core Components

| Component | File(s) | Purpose |
|-----------|---------|---------|
| **HTTP Server** | `server.zig`, `router.zig` | Accept incoming requests, route to handlers |
| **Request Handlers** | `handlers/chat.zig`, `handlers/messages.zig`, `handlers/models.zig` | Process `/v1/chat/completions`, `/v1/messages`, and `/v1/models` |
| **Config Handler** | `handlers/config.zig` | REST API for reading/writing config and triggering provider auth flows |
| **Template Handler** | `handlers/template.zig`, `templates/` | Serve embedded HTML pages (`/v1/html/*`) |
| **Provider System** | `provider.zig`, `providers/*/` | Abstract interface for multiple LLM backends |
| **Pricing Engine** | `pricing.zig` | Per-token cost calculation with auto-updating price tables from GitHub Releases |
| **HTTP Client** | `client.zig` | Zig stdlib HTTP client for upstream providers |
| **Curl Client** | `curl.zig` | System curl wrapper for servers requiring client cert TLS |
| **Auth System** | `auth/` | OIDC discovery, OAuth token exchange/refresh, PKCE, browser auth |
| **Configuration** | `config.zig` | Load and write `~/.config/zig-zag/config.json` |
| **Metrics** | `metrics.zig` | Track performance, tokens, and costs — persisted across restarts |
| **Budget Enforcement** | `utils.zig` | Per-request and startup budget period check; reject requests when limit reached |
| **Worker Pool** | `worker_pool.zig` | Thread pool for concurrent request handling |
| **C FFI** | `lib.zig`, `zig-zag.h` | Expose functions for macOS Swift app |

---

## API Endpoints

| Endpoint | Method | Description |
|----------|--------|-------------|
| `/v1/chat/completions` | POST | Chat completion — OpenAI format (streaming & non-streaming) |
| `/v1/messages` | POST | Chat completion — Anthropic Messages API format |
| `/v1/models` | GET | List available models from all configured providers |
| `/v1/html/config` | GET | Web-based configuration UI (served from embedded HTML) |
| `/v1/config/data` | GET / POST | Read / write `config.json` via REST |
| `/v1/config/{provider}/auth` | GET / POST / DELETE | Provider auth status, start auth flow, revoke |

---

## Supported Providers

| Provider | Auth Type | Special Features |
|----------|-----------|------------------|
| **OpenAI** | API Key | Native support |
| **Anthropic** | API Key | Protocol translation (Messages API to OpenAI format) |
| **SAP AI Core** | OAuth 2.0 Client Credentials | Token caching, automatic refresh |
| **HAI** | OIDC + Browser Auth | Browser login, token refresh, uses curl for auth (TLS compat) |
| **Copilot** | GitHub OAuth + Token Exchange | Reads `~/.config/github-copilot/apps.json`, device flow fallback, dynamic `api_base` |
| **Compatible** | API Key | Any OpenAI/Anthropic-compatible API |

---

## HTTP Client Architecture

zig-zag has two HTTP clients with the same interface (`get`/`post` methods):

| Client | File | Used For | Why |
|--------|------|----------|-----|
| **HttpClient** | `client.zig` | API calls (chat, models) | Fast, Zig native stdlib |
| **CurlClient** | `curl.zig` | HAI auth flow (OIDC, OAuth) | SAP IAS servers send CertificateRequest during TLS handshake, unsupported by Zig stdlib |

Auth functions in `auth/oidc.zig` and `auth/oauth.zig` use `anytype` parameters to accept either client via comptime duck typing.

---

## macOS App

A native Swift menu bar application located in `ui/macos/zig-zag/`:
- Starts/stops the Zig server via C FFI
- Displays real-time metrics (memory, CPU, network I/O, tokens, costs)
- Configurable stats rows via `statistics` config section
- Budget mode with remaining budget display via `cost_controls` config
- Tooltips on all stat items
- Communicates with Zig code via `include/zig-zag.h` header

### UI Rows

| Row | Content | Visibility |
|-----|---------|------------|
| Status | Port, Uptime, Version | Always |
| Performance | RAM, CPU, Network | `statistics.show_performance` |
| LLM | Providers (active/configured), Input/Output tokens | `statistics.show_llm` |
| Cost | Total cost or remaining budget, Input/Output cost | `statistics.show_cost` or `cost_controls.enabled` |
| Actions | Start/Stop, Quit | Always |

---

## Versioning

Single source of truth: **`version.txt`** at the project root (semver format, e.g. `0.3.2`).

### How It Works

```
version.txt ──@embedFile──> build.zig ──build options──> main.zig (CLI: --version)
                                                          lib.zig  (C API: getVersion())
```

- `build.zig` reads `version.txt` via `@embedFile` and injects it as a compile-time build option into all executable and library targets.
- `src/main.zig` supports `--version` / `-v` flag and logs the version on startup.
- `src/lib.zig` exports `getVersion()` via C FFI so the macOS Swift app can display it.
- The macOS Xcode project has its own `MARKETING_VERSION` in `project.pbxproj` — kept in sync by the release recipe.

### Bumping Version

```bash
just release patch   # 0.3.1 → 0.3.2
just release minor   # 0.3.2 → 0.4.0
just release major   # 0.4.0 → 1.0.0
```

This single command:
1. Reads current version from `version.txt`
2. Bumps it according to semver
3. Updates `version.txt`
4. Updates Xcode `MARKETING_VERSION` in `project.pbxproj`
5. Commits all changes
6. Creates a git tag `vX.Y.Z`

Then push with:

```bash
just push-release    # pushes main + tag → triggers GitHub Actions Release workflow
```

### Checking Version

```bash
just current-version          # reads from version.txt
./zig-out/bin/zig-zag --version  # prints "zig-zag X.Y.Z"
```

---

## Build Commands

```bash
zig build              # Build everything (default)
zig build run          # Build and run CLI
zig build exec:dbg     # Build debug executable
zig build exec:rls     # Build release executable (smallest size)
zig build lib:dbg      # Build debug shared library (for macOS app)
zig build lib:rls      # Build release shared library
zig build test         # Core-filesystem guard + unit tests + integration tests
zig build test-unit    # Unit tests only (core + wrapper)
zig build test-integration  # Integration tests only
zig build check-core-fs     # Fail if src/core touches the filesystem
zig build check-log-secrets # Fail if a log line may leak credentials
```

---

## Configuration

Location: `~/.config/zig-zag/config.json`

```json
{
  "server": {
    "host": "127.0.0.1",
    "port": 8080,
    "io_pool_size": 4
  },
  "logging": {
    "level": "info"
  },
  "statistics": {
    "show_performance": true,
    "show_llm": true,
    "show_cost": true
  },
  "cost_controls": {
    "enabled": false,
    "budget": 10.00,
    "days_duration": 30
  },
  "providers": {
    "openai": { "api_key": "sk-..." },
    "anthropic": { "api_key": "sk-ant-..." },
    "sap_ai_core": {
      "api_domain": "...",
      "deployment_id": "...",
      "oauth_domain": "...",
      "oauth_client_id": "...",
      "oauth_client_secret": "..."
    },
    "hai": {
      "api_url": "...",
      "oidc_url": "...",
      "client_id": "...",
      "client_secret": "..."
    }
  }
}
```

### Config Sections

| Section | Purpose |
|---------|---------|
| `server` | Server bind address, port, pool sizes |
| `logging` | Log level, file path, rotation |
| `statistics` | Toggle display of stats rows in macOS app |
| `cost_controls` | Budget limits and duration (future: server-side enforcement) |
| `providers` | LLM provider configurations |

### Statistics Display Options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `show_performance` | bool | `true` | Show RAM, CPU, Network row |
| `show_llm` | bool | `true` | Show Providers, Tokens row |
| `show_cost` | bool | `true` | Show Cost row (overridden if `cost_controls.enabled`) |

### Cost Controls

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `enabled` | bool | `false` | Enable budget mode |
| `budget` | number | `0.0` | Budget limit in USD |
| `days_duration` | number | `0` | Reset period in days (0 = lifetime, 1 = daily, 30 = monthly) |

When `cost_controls.enabled = true`:
- The cost row always shows regardless of `show_cost`, and displays **remaining budget** instead of total spent
- Requests are **rejected** (`429 Too Many Requests`) once the budget is reached
- The budget period is checked **at startup** — if the period expired while the proxy was offline, costs **and token counts** are reset immediately before any request is served
- On period reset, both costs and tokens are zeroed together (`resetCosts()` in `metrics.zig`)

---

## Key Patterns

### Provider Implementation
Each provider in `src/providers/` follows the same pattern:
- `client.zig` - HTTP client that talks to upstream API
- `transformer.zig` - Converts between the provider's native format and OpenAI/Anthropic format
- `types.zig` - Zig structs for JSON serialization/deserialization

> **Note:** HAI reuses the Anthropic transformer. Copilot reuses the OpenAI transformer. Both only have `client.zig` for the auth flow.

### Request Flow — `/v1/chat/completions`
1. Request arrives at `server.zig`
2. `router.zig` routes to `handlers/chat.zig`
3. Handler parses request as OpenAI format
4. Provider's transformer converts OpenAI → provider-native format
5. Provider's client sends request upstream
6. Response is transformed back to OpenAI format
7. Response sent to client (streaming or buffered)

### Request Flow — `/v1/messages`
1. Request arrives at `server.zig`
2. `router.zig` routes to `handlers/messages.zig`
3. Handler parses request as Anthropic Messages API format
4. Provider's transformer converts Anthropic → provider-native format
5. Provider's client sends request upstream
6. Response is transformed back to Anthropic Messages API format
7. Response sent to client (streaming or buffered)

### Budget Enforcement
- `utils.checkBudgetPeriodOnStartup()` runs once after `metrics.load()` — if the period expired while the proxy was offline, costs **and tokens** are reset before any request is served
- `utils.enforceBudget()` runs on every chat/messages request — checks period expiry and rejects with `429` if budget is exceeded
- Both call the shared private `checkAndResetBudgetPeriod()` to avoid duplicated logic

### Streaming (SSE)
- Full Server-Sent Events support with HTTP chunked transfer encoding
- Protocol translation for Anthropic (different SSE event types and schema)

### Auth Flow (HAI)
1. On first request, HAI client checks token cache
2. If no token, initiates OIDC browser auth (opens browser, local callback server)
3. Exchanges auth code for tokens via OAuth (with PKCE)
4. Caches tokens; auto-refreshes on expiry

### Auth Flow (Copilot)
1. On first request, reads OAuth token from `~/.config/github-copilot/apps.json`
2. If no token, initiates GitHub device flow (opens browser with user code)
3. Exchanges OAuth token for a short-lived Copilot API token (~30 min)
4. Caches Copilot token; auto-refreshes via OAuth token on expiry
5. `api_base` URL is dynamic — returned by the token exchange endpoint

### Config UI & REST API
- `GET /v1/html/config` serves a web UI (HTML embedded at compile time via `@embedFile`)
- `GET /v1/config/data` returns the current `config.json`
- `POST /v1/config/data` writes a new `config.json` (validated before write)
- `GET /v1/config/{provider}/auth` returns auth status for the provider
- `POST /v1/config/{provider}/auth` triggers the provider's auth flow (browser open, device flow, etc.)
- `DELETE /v1/config/{provider}/auth` revokes cached tokens for the provider

### Template System
- All HTML pages are stored under `src/templates/` and embedded at compile time via `@embedFile`
- `templates/mod.zig` is the single registry — add a new page: drop `.html` file + add a `pub const`
- `handlers/template.zig` serves pages at `/v1/html/{name}` and handles placeholder substitution (e.g. `{{USER_CODE}}`)

---

## Testing

### Test Structure

```
test/
├── integration/              # Test framework
│   ├── main.zig              # Test orchestrator & runner
│   ├── mock_client.zig       # Simulates agent sending requests
│   ├── mock_upstream.zig     # Simulates LLM provider APIs
│   └── recorder.zig          # JSON recording utility
└── cases/                    # Test cases
    ├── case-1/
    ├── case-2/
    └── ...
```

### Test Case Files

Each test case folder (`test/cases/case-N/`) contains:

| File | Description |
|------|-------------|
| `config.json` | Test configuration - provider settings pointing to mock upstream |
| `agent_req.json` | Input - request from client to zig-zag proxy |
| `upstream_res.json` | Mock response - what the mock upstream server returns |
| `expected_upstream_req.json` | Expected - what proxy should send to upstream |
| `expected_agent_res.json` | Expected - what proxy should return to client |
| `upstream_req.json` | Actual output - recorded request sent to upstream (generated) |
| `agent_res.json` | Actual output - recorded response to client (generated) |

### Test Flow

```
Mock Client ---agent_req.json---> zig-zag Proxy ---upstream_req.json---> Mock Upstream
Mock Client <--agent_res.json--- zig-zag Proxy <--upstream_res.json--- Mock Upstream

Validation:
  - upstream_req.json == expected_upstream_req.json
  - agent_res.json == expected_agent_res.json
```

### Running Tests

```bash
zig build test
```

---

## Core vs. wrapper: how core talks to the outside

**Core (`src/core/`) never talks to the environment itself.** No files, paths, environment
variables, processes (curl, browser), OS statistics or listeners. It calls interfaces the consumer
registers (details and contracts in `docs/embedding.md`):

| Domain | Core hook | Wrapper implementation |
|--------|-----------|------------------------|
| Smart-routing position | `smart_routing.Store` / `setStore` | `src/config.zig` — patches `current_model` into `config.json` |
| Metrics | `metrics.Store` / `setStore` | `src/metrics.zig` — `metrics.json` |
| Copilot OAuth token | `copilot_store.TokenStore` / `setTokenStore` | `src/copilot.zig` — `apps.json` |
| Process stats | `metrics.ProcessStatsSource` / `setProcessStatsSource` | `src/process_stats.zig` |
| HTTP for TLS-constrained endpoints | `transport.Transport` / `setTransport` | `src/curl.zig` — runs `curl` |
| Interactive login step | `auth.authorizer.Authorizer` / `setAuthorizer` | `src/auth_callback.zig` — browser + local redirect listener |

- Everything about the `config.json` file (path, load, raw read/write, routing patch) lives in `src/config.zig`; file helpers in `src/fs.zig`; environment access in `src/env.zig`.
- `main.zig` and `lib.zig` register all hooks at startup (`installRoutingStore()`, `metrics_file.install()`, `copilot_file.install()`, `curl_transport.install()`, `auth_callback.install()`, `process_stats.install()`). A new wrapper entry point must do the same, otherwise state is not persisted / HAI login and stats do not work.
- HAI login: core builds PKCE/state/URL and verifies `state` + exchanges the code; the authorizer only returns `code` + `state`.
- `scripts/check-core-fs.sh` enforces the rule with no exemptions (run by `zig build test` / `just check-core-fs`); `src/no_file_access_test.zig` verifies it at runtime.
- Need something new from the environment (or something new to persist)? Add an interface in the owning core module and implement it in the wrapper — never add OS access to core.
- Configuration is read through leases (`config.acquire()` … `lease.release()`), never a bare pointer: `POST /v1/config/data` parses the body (`config.stage`), writes the file, then `commit()`s, so providers/cost controls/rates apply without a restart. Server, logging and statistics sections still need a restart. Details in `docs/embedding.md`.
- **Logs never contain credentials.** URLs are logged through `redact.url()` (`log.debug("GET {f}", .{redact.url(url)})` masks `?key=`, `?token=`, `user:password@`, ...) and token-endpoint response bodies through `redact.body()`. `scripts/check-log-secrets.sh` (part of `zig build test`) fails on log lines that print a URL or a token response without it; mark a deliberate exception with `// log-ok`. Prompts and model output are still logged at debug level.
- Kept in core on purpose: `time`, `sync`, `net`, `log` default sink, the provider HTTP client.

---

## Performance Targets

| Metric | Value |
|--------|-------|
| Memory footprint | ~21 MB |
| Startup time | < 10ms |
| Request latency overhead | < 1ms |
| Binary size | ~2 MB |

---

## Development Workflow

When working on new features or bug fixes, follow this collaborative workflow:

### 1. Write Integration Test First
- Create test case in `test/cases/case-N/`
- Define expected inputs and outputs
- Follow TDD approach

### 2. Discuss Test Case with Human
- Present the test case to human co-worker
- Adjust and finalize based on feedback

### 3. Implement Code
**Important considerations:**
- **Zig 0.15**: This project uses Zig 0.15 which has significantly different interfaces from 0.14 and older. Always verify API compatibility.
- **Avoid duplicate code**: Check existing utilities and patterns before creating new ones
- **Ask before organizing**: Do NOT make self-decisions on code organization. Ask human co-worker for guidance.
- **Debate if necessary**: If you disagree with a decision, present your reasoning and discuss

### 4. Code Review
- Request code review from human co-worker
- Address all feedback
- Finalize code only after approval

### 5. Run Tests
```bash
zig build test
```

### 6. Fix Issues
- If tests fail, debug and fix
- Request re-review if changes are significant

### 7. Commit Code
- **Always get consent** from human co-worker before committing
- Write clear, descriptive commit messages
