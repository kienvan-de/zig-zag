<p align="center">
  <img src="docs/logo.png" alt="zig-zag logo" width="120">
</p>

<h1 align="center">zig-zag</h1>

<p align="center">
  <strong>⚡ Blazing-fast LLM proxy written in Zig</strong>
</p>

<p align="center">
  <a href="#features">Features</a> •
  <a href="#installation">Installation</a> •
  <a href="#quick-start">Quick Start</a> •
  <a href="#macos-app">macOS App</a> •
  <a href="#configuration">Configuration</a> •
  <a href="#api">API</a>
</p>

---

## Why zig-zag?

- **🚀 Ultra-fast**: Written in Zig for maximum performance with minimal memory footprint (~21MB)
- **🔌 Universal**: One OpenAI-compatible API for all your LLM providers
- **🔄 Real-time**: Full SSE streaming support with protocol translation
- **🎯 Zero config**: Works out of the box, just add your API keys
- **🖥️ Native macOS app**: Beautiful menu bar app with real-time stats

## Features

- **OpenAI-compatible API** — drop-in replacement for any OpenAI client
- **Anthropic Messages API** — native `/v1/messages` endpoint for Anthropic clients
- **OpenAI Responses API** — `/v1/responses` endpoint support
- **Multi-provider** — OpenAI, Anthropic, Google AI Studio, SAP AI Core, SAP HAI, GitHub Copilot, and any OpenAI/Anthropic-compatible provider
- **Unified model namespace** — access all models via `{provider}/{model}`
- **Streaming** — full SSE streaming with automatic protocol translation across providers
- **Cost tracking** — per-request pricing with auto-updating price tables
- **Budget controls** — reject requests when a spending limit is reached, with automatic period resets
- **Smart Routing** — automatic failover across models when a provider hits quota or goes down
- **Config UI** — web-based configuration at `GET /v1/html/config`
- **Real-time metrics** — CPU, memory, network I/O, token usage, and cost — persisted across restarts
- **Native macOS app** — menu bar app with one-click start/stop and live stats
- **Cross-platform** — macOS (Apple Silicon & Intel), Linux (x86_64 & ARM64)

## Supported Providers

| Provider | Type | Description |
|----------|------|-------------|
| `openai` | Native | OpenAI API (GPT-4, GPT-4o, etc.) |
| `anthropic` | Native | Anthropic Messages API (Claude 3.5, Claude 4) |
| `sap_ai_core` | Native | SAP AI Core with OAuth client credentials |
| `hai` | Native | SAP HAI with OIDC browser auth + OAuth token refresh |
| `copilot` | Native | GitHub Copilot with OAuth device flow + automatic token exchange |
| `google_ai_studio` | Native | Google AI Studio (Gemini models) |
| Any | Compatible | OpenAI/Anthropic-compatible APIs (Groq, Azure, Together, etc.) |

## Installation

### macOS App (menu bar) — recommended

```bash
brew tap kienvan-de/tap
brew install --cask kienvan-de/tap/zig-zag
```

> If Gatekeeper blocks the app on first launch:
> ```bash
> xattr -dr com.apple.quarantine /Applications/zig-zag.app
> ```

### CLI

```bash
brew tap kienvan-de/tap
brew install kienvan-de/tap/zig-zag
```

Works on macOS (Apple Silicon & Intel) and Linux (x86_64 & ARM64).

### Build from Source

#### 1. Build

```bash
zig build
```

#### 2. Configure

Create `~/.config/zig-zag/config.json`:

```json
{
  "providers": {
    "anthropic": {
      "api_key": "sk-ant-your-key"
    },
    "openai": {
      "api_key": "sk-your-key"
    }
  }
}
```

#### 3. Run

```bash
zig build run
```

#### 4. Use

```bash
# Chat completion
curl http://localhost:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "anthropic/claude-sonnet-4-20250514",
    "messages": [{"role": "user", "content": "Hello!"}]
  }'

# With streaming
curl http://localhost:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "openai/gpt-4o",
    "messages": [{"role": "user", "content": "Hello!"}],
    "stream": true
  }'

# List all models
curl http://localhost:8080/v1/models
```

## macOS App

zig-zag comes with a native macOS menu bar app for easy server management.

<p align="center">
  <img src="docs/menubar.png" alt="macOS Menu Bar App" width="280">
</p>

**Features:**
- One-click start/stop server
- Configurable statistics display
- Real-time statistics:
  - 💾 Memory usage (actual footprint, like `top`)
  - ⚡ CPU usage (calculated per-second)
  - 📊 Network I/O (rx/tx bytes)
  - 🔌 Provider status (active/configured)
  - 🔢 Token usage (input/output separately)
  - 💰 Cost tracking or budget remaining
- Tooltips on all metrics
- Keyboard shortcuts (⌘Q to quit)

### Install the macOS App

**Via Homebrew (recommended):**

```bash
brew tap kienvan-de/tap
brew install --cask kienvan-de/tap/zig-zag
```

> If Gatekeeper blocks the app on first launch:
> ```bash
> xattr -dr com.apple.quarantine /Applications/zig-zag.app
> ```

**Build from source:**

```bash
# Build the Zig library
zig build lib:rls

# Open in Xcode and build
open ui/macos/zig-zag/zig-zag.xcodeproj
```

## API Endpoints

| Endpoint | Method | Description |
|----------|--------|-------------|
| `/v1/chat/completions` | POST | Chat completion — OpenAI format (streaming & non-streaming) |
| `/v1/responses` | POST | Responses API — OpenAI Responses API format |
| `/v1/messages` | POST | Chat completion — Anthropic Messages API format |
| `/v1/models` | GET | List available models from all configured providers |
| `/v1/html/config` | GET | Web-based configuration UI |
| `/v1/config/data` | GET / POST | Read / write `config.json` via REST |
| `/v1/config/{provider}/auth` | GET / POST / DELETE | Provider auth status, start auth flow, revoke |
| `/v1/config/smart_routing/{idx}/reset` | POST | Reset a smart routing group's active model back to its main model |

## Configuration

### Server Options

```json
{
  "server": {
    "host": "0.0.0.0",
    "port": 8080,
    "http_pool_size": 8,
    "io_pool_size": 4,
    "read_timeout_ms": 30000
  },
  "logging": {
    "level": "info",
    "output": "stderr",
    "path": null,
    "max_file_size_mb": 10,
    "max_files": 5,
    "buffer_size": 8192,
    "flush_interval_ms": 1000
  }
}
```

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `server.host` | string | `"0.0.0.0"` | Server bind address |
| `server.port` | number | `8080` | Server port |
| `server.http_pool_size` | number | auto | HTTP connection pool size |
| `server.io_pool_size` | number | auto | I/O worker pool size |
| `server.read_timeout_ms` | number | `30000` | Read timeout per connection in ms (0 = disabled) |
| `logging.level` | string | `"info"` | Log level: `debug`, `info`, `warn`, `err` |
| `logging.output` | string | `"stderr"` | Output destination: `"stderr"` or `"file"` |
| `logging.path` | string | `null` | Log file path when `output` is `"file"` (null = OS default) |
| `logging.max_file_size_mb` | number | `10` | Max log file size before rotation (file output only) |
| `logging.max_files` | number | `5` | Number of rotated log files to keep (file output only) |
| `logging.buffer_size` | number | `8192` | Buffer size in bytes before flush |
| `logging.flush_interval_ms` | number | `1000` | Auto-flush interval in ms |

### Statistics Display

Control which stats rows appear in the macOS menu bar app:

```json
{
  "statistics": {
    "show_performance": true,
    "show_llm": true,
    "show_cost": true
  }
}
```

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `show_performance` | bool | `true` | Show RAM, CPU, Network row |
| `show_llm` | bool | `true` | Show Providers, Tokens row |
| `show_cost` | bool | `true` | Show Cost row |

### Cost Controls

Set a budget limit to cap spending:

```json
{
  "cost_controls": {
    "enabled": true,
    "budget": 10.00,
    "days_duration": 30
  }
}
```

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `enabled` | bool | `false` | Enable budget mode |
| `budget` | number | `0.0` | Budget limit in USD |
| `days_duration` | number | `0` | Reset period in days (0 = lifetime, 1 = daily, 30 = monthly) |

When enabled:
- **Requests are rejected** (`429 Too Many Requests`) once the budget is reached
- The budget period is checked **at startup** — if the period expired while the proxy was offline, costs and tokens reset immediately before any request is served
- The period resets automatically on the first request after expiry
- The macOS cost row always shows **remaining budget** instead of total spent; the icon changes color as budget depletes (gray → orange at 20% → red at 0%)

### Smart Routing

Automatically fail over to alternative models when the active model returns a quota error (429) or a provider error (4xx/5xx). No client reconfiguration needed.

```json
{
  "smart_routing": [
    {
      "name": "My Claude",
      "enabled": true,
      "main_model": "hai/claude-opus-4.8",
      "alternatives": [
        "copilot/claude-opus-5",
        "sap_ai_core/anthropic--claude-4.8-opus"
      ],
      "current_model": "hai/claude-opus-4.8"
    }
  ]
}
```

| Field | Type | Description |
|-------|------|-------------|
| `name` | string | Display name for the group (shown in the config UI) |
| `enabled` | bool | When `false`, the group is skipped and requests pass through unchanged |
| `main_model` | string | The model string clients send (e.g. what you set in Claude Code). Must be unique across all groups. |
| `alternatives` | array | Ordered list of fallback models tried when the active model fails |
| `current_model` | string | The model currently being used. Written back to config on first successful failover. |

**How it works:**

1. A request arrives for `main_model` (e.g. `hai/claude-opus-4.8`)
2. zig-zag looks up the group and forwards to `current_model`
3. If the upstream returns 429, 401, 403, or 5xx, it rolls over to the next alternative and retries transparently
4. On success after a rollover, `current_model` is written to `config.json` so subsequent requests skip the broken model
5. If all alternatives are exhausted, the original error is returned to the client

**Resetting:** Open the config UI, navigate to Smart Routing → your group, and click **Reset** to restore `current_model` to `main_model`. You can also `POST /v1/config/smart_routing/{idx}/reset`.

**Streaming:** Failover only applies if the upstream fails before any response bytes are sent. A mid-stream failure is returned as an error.

> **Tip:** Configure smart routing in the web UI at `GET /v1/html/config` — the Smart Routing section fetches all available models from all configured providers automatically.

### Provider Examples

#### Anthropic

```json
{
  "anthropic": {
    "api_key": "sk-ant-your-key"
  }
}
```

#### OpenAI

```json
{
  "openai": {
    "api_key": "sk-your-key"
  }
}
```

#### SAP AI Core

```json
{
  "sap_ai_core": {
    "api_domain": "https://api.ai.prod.us-east-1.aws.ml.hana.ondemand.com",
    "deployment_id": "your-deployment-id",
    "resource_group": "your-resource-group",
    "oauth_domain": "https://your-tenant.authentication.us10.hana.ondemand.com",
    "oauth_client_id": "your-client-id",
    "oauth_client_secret": "your-client-secret"
  }
}
```

#### SAP HAI

```json
{
  "hai": {
    "api_url": "https://api.hyperspace.tools.sap",
    "client_id": "your-oidc-client-id",
    "auth_domain": "https://your-tenant.accounts400.ondemand.com",
    "oidc_config_path": "/.well-known/openid-configuration",
    "redirect_port": 8335,
    "redirect_path": "/auth-code",
    "models_path": "/v1/models",
    "chat_completions_path": "/v1/chat/completions",
    "messages_path": "/v1/messages",
    "responses_path": "/v1/responses",
    "gemini_path": "/gemini/v1beta/models"
  }
}
```

> **Note:** HAI uses OIDC browser-based authentication. On first use, a browser window opens for login. Tokens are cached and automatically refreshed.
>
> `gemini_path` is the base path only (e.g. `/gemini/v1beta/models`); the model and mode are appended automatically: `{gemini_path}/{model}:generateContent` (non-streaming) or `{gemini_path}/{model}:streamGenerateContent?alt=sse` (streaming).
>
> `messages_path`, `responses_path`, and `gemini_path` are optional. When set, requests are routed to the matching transformer based on model name prefix (`anthropic--` → Messages, `gpt-5` → Responses, `gemini` → Gemini). All others fall back to `chat_completions_path`.

#### GitHub Copilot

```json
{
  "copilot": {}
}
```

No configuration needed! zig-zag reads your existing GitHub Copilot token from `~/.config/github-copilot/apps.json` (installed by VS Code, JetBrains, etc.). If no token is found, a browser-based device flow is initiated automatically.

> **Note:** Requires an active GitHub Copilot subscription. The Copilot API token is short-lived (~30 min) and automatically refreshed via the OAuth token. `api_base` is dynamic — returned by the token exchange endpoint.

Optional overrides:

```json
{
  "copilot": {
    "client_id": "Iv1.b507a08c87ecfe98",
    "editor_version": "vscode/1.95.0",
    "editor_plugin_version": "copilot-chat/0.26.7",
    "user_agent": "GitHubCopilotChat/0.26.7",
    "api_version": "2025-04-01"
  }
}
```

#### Google AI Studio

```json
{
  "google_ai_studio": {
    "api_key": "AIza-your-key"
  }
}
```

#### Compatible Providers (Groq, Azure, etc.)

```json
{
  "groq": {
    "api_key": "gsk-your-key",
    "api_url": "https://api.groq.com/openai",
    "compatible": "openai"
  }
}
```

### Provider Options Reference

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `api_key` | string | - | API key for authentication |
| `api_url` | string | Provider default | Base URL for API |
| `compatible` | string | - | `"openai"` or `"anthropic"` for compatible providers |
| `api_schema` | string | `"legacy"` | API schema version: `"legacy"` or `"latest"` (OpenAI-compatible providers) |
| `max_response_size_mb` | number | `10` | Maximum response size in MB |

## Model Naming

All models use the `{provider}/{model}` format:

```
anthropic/claude-sonnet-4-20250514
anthropic/claude-3-5-sonnet-latest
openai/gpt-4o
openai/gpt-4-turbo
sap_ai_core/gpt-4o
hai/anthropic--claude-4.5-opus
copilot/gpt-4o
copilot/claude-sonnet-4.5
google_ai_studio/gemini-2.0-flash
groq/llama-3.1-70b-versatile
```

## Development

### Build

```bash
# Build and run (default)
zig build run

# Build debug executable
zig build exec:dbg

# Build release executable (smallest size)
zig build exec:rls

# Build debug library (for macOS app development)
zig build lib:dbg

# Build release library (for macOS app distribution)
zig build lib:rls
```

### Run Tests

```bash
# Everything: core-filesystem guard + unit tests + integration tests
zig build test

# Only the unit tests (core + wrapper)
zig build test-unit --summary all

# Only the integration tests
zig build test-integration
```

### Version

The version is defined in `version.txt` at the project root (single source of truth). It is embedded at compile time into both the CLI binary and the shared library.

```bash
# Check current version
just current-version

# Check version from built binary
./zig-out/bin/zig-zag --version
```

### Releasing

```bash
# Bump version (updates version.txt + Xcode project, commits, tags)
just release patch   # 0.3.1 → 0.3.2
just release minor   # 0.3.2 → 0.4.0
just release major   # 0.4.0 → 1.0.0

# Push to trigger GitHub Actions release
just push-release
```

### Project Structure

```
├── version.txt               # Version (single source of truth)
├── src/
│   ├── main.zig              # CLI entry point (--version flag)
│   ├── lib.zig               # Library entry point (C API for macOS app)
│   ├── server.zig            # HTTP server
│   ├── router.zig            # Request routing
│   ├── config.zig            # Config file: location, load, raw read/write, routing-state persistence
│   ├── fs.zig                # Filesystem helpers (read/write, atomic writes, path conventions)
│   ├── env.zig               # Environment variable access
│   ├── curl.zig              # curl-backed HTTP transport (HAI OIDC/OAuth)
│   ├── auth_callback.zig     # Browser opener + local redirect listener (interactive login)
│   ├── process_stats.zig     # Memory / CPU statistics source
│   ├── metrics.zig           # File-backed metrics store (metrics.json)
│   ├── copilot.zig           # File-backed Copilot token store (apps.json)
│   ├── core/                 # Core business logic
│   │   ├── client.zig        # HTTP client for upstream providers
│   │   ├── completion.zig    # Completion request handling
│   │   ├── metrics.zig       # Metrics tracking (CPU, memory, tokens, costs)
│   │   ├── pricing.zig       # Pricing engine (per-token cost tracking, auto-update)
│   │   ├── provider.zig      # Provider abstraction
│   │   ├── smart_routing.zig # Model failover groups (quota/error-based rollover)
│   │   ├── transport.zig     # Consumer-supplied HTTP transport interface
│   │   ├── auth/             # Authentication modules (OIDC, OAuth, PKCE)
│   │   ├── cache/            # Token & model caching
│   │   └── providers/
│   │       ├── openai/       # OpenAI provider
│   │       ├── anthropic/    # Anthropic provider
│   │       ├── sap_ai_core/  # SAP AI Core provider
│   │       ├── hai/          # SAP HAI provider
│   │       ├── copilot/      # GitHub Copilot provider
│   │       └── google_ai_studio/ # Google AI Studio provider
│   ├── handlers/
│   │   ├── chat.zig          # /v1/chat/completions
│   │   ├── responses.zig     # /v1/responses (OpenAI Responses API)
│   │   ├── messages.zig      # /v1/messages (Anthropic Messages API)
│   │   ├── models.zig        # /v1/models
│   │   ├── config.zig        # /v1/config/*
│   │   └── template.zig      # /v1/html/*
│   └── templates/            # Embedded HTML pages (config UI, device flow)
├── scripts/
│   └── check-core-fs.sh      # Guard: core must not touch the filesystem
├── include/
│   └── zig-zag.h             # C header for FFI
├── ui/
│   └── macos/                # Native macOS menu bar app (Swift)
└── test/
    ├── cases/                # Integration test cases
    └── integration/          # Integration test framework
```

## License

Apache License 2.0 - See [LICENSE](LICENSE) and [NOTICE](NOTICE) for details.

---

<p align="center">
  Made with ⚡ and 🦎 Zig
</p>
