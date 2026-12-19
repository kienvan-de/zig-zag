//! zag-core — Transport-agnostic LLM proxy library.
//!
//! Public API surface for embedding zig-zag in any application.
//! The wrapper (HTTP server, CLI tool, etc.) injects dependencies
//! via `config.set()` and `log.setSink()`.
//!
//! ## Talking to the outside
//!
//! Core never touches the environment itself: no files, paths, environment
//! variables, processes, OS statistics or listeners. Each need is an interface the
//! consumer implements and registers; with nothing registered core degrades
//! gracefully (in-memory state, zeros, or an explicit "not configured" error).
//!
//! | Need | Register with | Interface |
//! |---|---|---|
//! | Smart-routing position | `smart_routing.setStore()` | `smart_routing.Store` |
//! | Metrics (usage + period) | `metrics.setStore()` | `metrics.Store` |
//! | Copilot OAuth token | `copilot_store.setTokenStore()` | `copilot_store.TokenStore` |
//! | Process stats (memory, CPU) | `metrics.setProcessStatsSource()` | `metrics.ProcessStatsSource` |
//! | HTTP for TLS-constrained endpoints | `transport.setTransport()` | `transport.Transport` |
//! | Interactive login (open link, receive redirect) | `auth.authorizer.setAuthorizer()` | `auth.authorizer.Authorizer` |
//!
//! Configuration itself is also the consumer's job: parse it into a
//! `config.Config` (`Config.parseFromJson`) and pass it to `config.set()`. Later
//! changes go through `config.stage()` / `Staged.commit()` (or `config.reload()`);
//! code reading the configuration takes a lease with `config.acquire()`.
//!
//! ## Quick Start (Minimal Embedder)
//!
//! ```zig
//! const core = @import("zag-core");
//!
//! // Parse JSON, construct core Config (providers, log, cost_controls)
//! var cfg = try core.config.Config.parseFromJson(allocator, parsed);
//! core.config.set(&cfg);
//! core.cache.init(allocator);
//! core.metrics.initUsageMap(allocator);
//! core.metrics.setStore(&my_metrics_store); // optional
//! core.metrics.load();
//!
//! try core.dispatcher.complete(core.chat_pipeline.run, writer, err_writer, allocator, request);
//!
//! // Auth management
//! const status = core.config.checkAuthStatus(allocator, "copilot");
//! const result = core.config.initiateAuth(allocator, "copilot");
//! ```

// =========================================================================
// High-level completion API
// =========================================================================

/// Smart-routing loop, budget enforcement, and model catalogue.
pub const dispatcher = @import("dispatcher.zig");

/// OpenAI /v1/chat/completions provider pipeline.
pub const chat_pipeline = @import("chat_pipeline.zig");

/// Anthropic /v1/messages provider pipeline.
pub const messages_pipeline = @import("messages_pipeline.zig");

/// OpenAI /v1/responses provider pipeline.
pub const responses_pipeline = @import("responses_pipeline.zig");

// =========================================================================
// Core infrastructure
// =========================================================================

/// Configuration loader and global singleton (`set`/`get`).
pub const config = @import("config.zig");

/// Centralized error types and error response builder.
pub const errors = @import("errors.zig");

/// Redaction of credentials in log output (URLs, response bodies).
pub const redact = @import("redact.zig");

/// Logging facade — pluggable sink, stack-buffer formatting, stderr default.
pub const log = @import("log.zig");

/// CPU, memory, token, and cost tracking — persisted across restarts.
pub const metrics = @import("metrics.zig");

/// Per-model token pricing rates loaded from config.
pub const pricing = @import("pricing.zig");

/// Utility functions: model parsing, budget enforcement.
pub const utils = @import("utils.zig");

/// Smart routing: ordered model fallback groups with thread-safe rollover.
pub const smart_routing = @import("smart_routing.zig");

/// GitHub Copilot OAuth-token store interface (persistence hook).
pub const copilot_store = @import("providers/copilot/store.zig");

/// Provider enum and helper functions.
pub const provider = @import("provider.zig");

/// Zig stdlib HTTP client for upstream provider calls.
pub const client = @import("client.zig");

/// Consumer-supplied HTTP transport for TLS-constrained servers (SAP IAS).
pub const transport = @import("transport.zig");

/// Authentication modules (OIDC, OAuth, PKCE, consumer-supplied authorizer).
pub const auth = @import("auth/mod.zig");

/// OAuth token caching.
pub const cache = @import("cache/token_cache.zig");

/// Application-level cache (e.g. server port for FFI).
pub const app_cache = @import("cache/app_cache.zig");

/// TCP networking primitives (replaces std.net).
pub const net = @import("net.zig");

/// Synchronization primitives (replaces std.Thread.Mutex/RwLock/Condition).
pub const sync = @import("sync.zig");

/// Time utilities (replaces std.time.timestamp/milliTimestamp/nanoTimestamp).
pub const time = @import("time.zig");


// =========================================================================
// Provider types — for callers building request/response structs
// =========================================================================

/// OpenAI chat/completions type definitions.
pub const openai_types = @import("providers/openai/chat_types.zig");

/// OpenAI shared primitive types (Model, ModelsResponse, Role, ToolFunction, etc.)
pub const openai_common_types = @import("providers/openai/types.zig");

/// OpenAI /v1/responses type definitions.
pub const openai_responses_types = @import("providers/openai/responses_types.zig");

/// Anthropic request/response type definitions.
pub const anthropic_types = @import("providers/anthropic/types.zig");

/// Google AI Studio (Gemini) request/response type definitions.
pub const google_ai_studio_types = @import("providers/google_ai_studio/types.zig");


// =========================================================================
// Unit tests
// =========================================================================

test {
    _ = @import("auth/authorizer.zig");
    _ = @import("transport.zig");
    _ = @import("auth/oauth.zig");
    _ = @import("auth/oidc.zig");
    _ = @import("auth/pkce.zig");
    _ = @import("config.zig");
    _ = @import("log.zig");
    _ = @import("redact.zig");
    _ = @import("providers/constraints.zig");
    _ = @import("providers/hai/client.zig");
    _ = @import("providers/copilot/client.zig");
    _ = @import("metrics.zig");
    _ = @import("smart_routing.zig");
    _ = @import("dispatcher.zig");
    _ = @import("utils.zig");
}
