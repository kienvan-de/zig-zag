# Embedding `zag-core`

`zag-core` (`src/core/`) is a transport-agnostic library. The HTTP server (`zig-zag`) and the
macOS app are just two consumers of it; a host application can embed it in-process.

## Rule: core talks to the outside only through interfaces you implement

Core is business logic. It never opens, reads, writes or deletes files, resolves paths, reads
environment variables, spawns processes (curl, a browser), reads OS statistics, or runs a
listener. Whenever it needs something from the outside it **calls a function you registered**;
whenever it has something worth keeping it **hands the value to you**. How that happens — a
file, a database, a keychain, curl, an embedded HTTP stack, a native browser view — is your
business. With nothing registered, core degrades gracefully (in-memory state, zeros, or an
explicit "not configured" error).

| Domain | Register | Interface | Core calls it to ... |
|---|---|---|---|
| Smart-routing position | `core.smart_routing.setStore(&store)` | `smart_routing.Store` | `save(allocator, []RoutingState)` after every rollover and reset |
| Metrics | `core.metrics.setStore(&store)` | `metrics.Store` | `load(allocator) ?State`, `save(allocator, State)` — budget period start + per-model usage |
| Copilot OAuth token | `core.copilot_store.setTokenStore(&store)` | `copilot_store.TokenStore` | `load` / `save` / `delete`, keyed by GitHub OAuth app `client_id` |
| Process stats | `core.metrics.setProcessStatsSource(&fn)` | `metrics.ProcessStatsSource` | `fn () ProcessStats` (memory bytes, CPU µs) for `metrics.snapshot()`; zeros without one |
| HTTP for TLS-constrained endpoints | `core.transport.setTransport(&t)` | `transport.Transport` | `request(allocator, Request) !Response` — used for the HAI OIDC/OAuth calls |
| Interactive login | `core.auth.authorizer.setAuthorizer(&fn)` | `auth.authorizer.Authorizer` | `fn (allocator, AuthorizationRequest) !AuthorizationResponse` — get the user to log in, return `code` + `state` |

Common contract:

- Callbacks may be called from **any request thread**. (`smart_routing.Store.save` calls are
  serialized by core, so a stale snapshot cannot overwrite a newer one.)
- `allocator` is scratch memory (or, for returned values, the allocator that will free them).
- A failing persistence callback is logged as a warning and never fails a request.
- The registered value must outlive its registration; pass `null` to unregister.
- Optional per hook: register only the ones you need.
- Callbacks are plain function pointers with no context argument; keep your own state (database
  handle, etc.) in module-level variables.

### Interactive login (authorizer)

For providers that need a browser login (HAI), core runs the security-sensitive parts itself:
PKCE pair, `state`, authorization URL, and — after your authorizer returns — the `state` check
and the code exchange (the PKCE verifier never leaves core). Your authorizer only does the part
that needs the outside world:

```zig
fn authorize(allocator: Allocator, req: core.auth.AuthorizationRequest) anyerror!core.auth.AuthorizationResponse {
    // open req.auth_url for the user, wait (at most req.timeout_ms) for the redirect to
    // http://localhost:<req.redirect_port><req.redirect_path>?code=...&state=...
    return .{ .code = try allocator.dupe(u8, code), .state = try allocator.dupe(u8, state) };
}
core.auth.authorizer.setAuthorizer(&authorize);
```

Without an authorizer the login fails with `AuthorizerNotConfigured`. An embedder with its own
web server can implement `authorize` by publishing the URL and waiting on its own redirect handler.

### Transport

HAI's identity provider sends a TLS client-certificate request the Zig standard library cannot
answer, so OIDC discovery and token calls go through `core.transport`. `Request` carries method,
URL, headers and optional body; return the status and body (allocated with the given allocator).
Any error you return is logged and surfaces as `TransportFailed`; with no transport registered the
call fails with `TransportNotConfigured`.

`config.json` is the consumer's business too: parse your configuration into a
`core.config.Config` (`Config.parseFromJson` accepts an in-memory JSON value) and call
`core.config.set(&cfg)`. Core has no config path. To restore a smart-routing position, put
`current_model` in the JSON you pass to `core.smart_routing.init`.

### Changing the configuration at runtime

Providers, `cost_controls` and `rates` can be replaced without a restart:

```zig
const staged = try core.config.stage(json);   // parses; error.InvalidJson / InvalidConfigFormat, nothing changes
try persist(json);                            // your storage; on failure: staged.discard()
staged.commit();                              // new requests use it; running ones finish on the old one
// or, when there is nothing to persist first: try core.config.reload(json);
```

Configuration is handed out as counted snapshots: code that needs it takes a lease
(`const lease = core.config.acquire(); defer lease.release(); const cfg = lease.config();`) and
everything borrowed from `cfg` stays valid until the lease is released, even if a reload happens
meanwhile (a streaming request can run for minutes). `lease.retain()` gives background work its own
lease. A replaced snapshot is freed when its last lease is released. On commit, cached model lists of
providers whose configuration changed (or that were added/removed) are dropped; cached tokens are
kept. Smart routing (`smart_routing.reload`) and pricing (`pricing.loadFromConfig`) are separate
calls for the consumer to make. The startup config passed to `config.set` stays yours: core never
frees it.

## Restoring metrics without a `Store`

```zig
core.metrics.initUsageMap(allocator);
core.metrics.recordUsage(provider, model, input, cache_write, cache_read, output); // replay
core.metrics.setPeriodStart(saved_period_start);                                   // then restore the period
// ... later, to save:
const snapshot = try core.metrics.snapshotUsageByProvider(allocator);
defer core.metrics.freeUsageSnapshot(allocator, snapshot);
```

Call `setPeriodStart` after replaying usage: a period start of `0` means "never initialised",
and the next `utils.enforceBudget` would zero the replayed counters.

## Logging

```zig
core.log.setLevelSink(&mySink); // fn (level: std.log.Level, msg: []const u8) void
core.log.setLevel(.info);
```

`setSink` (message only) still works; the two are mutually exclusive.

### What core logs — and where user content can appear

Prompts, tool results and model output are user data. Core never writes them at `info` or above:
a failed upstream call logs the status, the redacted URL and the *sizes* of the request and
response bodies (`Request body: <1834 bytes>`), plus the provider's error message. A test in
`src/core/client.zig` fails if a request or response body marker reaches a line at `info` or above.

**`debug` level may contain user content** (full request/response bodies, request payloads). Do not
persist or ship debug logs of a production session; `setLevel(.info)` (the default) is sufficient.
Credentials are masked separately (`redact.url` / `redact.body`) at every level.

## Listing models of one provider ("Test connection")

`core.dispatcher.listModels` merges every provider and swallows failures. To check a single
provider and get the real outcome:

```zig
const models = core.dispatcher.listProviderModels(allocator, "openai") catch |err| switch (err) {
    error.ProviderNotConfigured => ..., // name not in the current config
    else => ...,                        // AuthRequired, connect failure, timeout, upstream status, ...
};
// null  -> this provider kind has no model listing
// slice -> `provider/model` ids, free with core.dispatcher.freeModels
```

Errors are the ones the client produced, unchanged. It holds a config lease and retries once after
an automatic re-auth on `AuthRequired`, like the aggregate path.

## Which model served a request?

`core.dispatcher.completeOutcome` behaves like `complete` and also returns
`Outcome{ .effective_model, .attempts }` (caller-owned; free with `outcome.deinit(allocator)`).

## The shipped server's implementations

The wrapper (`src/`) implements every hook and registers them at startup in `main.zig` and
`lib.zig`:

| Hook | Implementation | Notes |
|---|---|---|
| Smart-routing position | `src/config.zig` (`installRoutingStore`) | `current_model` fields inside `config.json` |
| Metrics | `src/metrics.zig` (`install`) | `$ZIG_ZAG_METRICS` or `~/.config/zig-zag/metrics.json` |
| Copilot token | `src/copilot.zig` (`install`) | `~/.config/github-copilot/apps.json` |
| Process stats | `src/process_stats.zig` (`install`) | mach `task_info` / `/proc/self/statm` / Windows / rusage + CPU clock |
| Transport | `src/curl.zig` (`install`) | shells out to `curl`; finds the binary (`/usr/bin/curl`, ...) |
| Authorizer | `src/auth_callback.zig` (`install`) | opens the system browser, listens on `redirect_port` for the redirect, serves `templates/callback_*.html` |

All file handling lives in `src/fs.zig` (reading/writing, atomic writes, directories, path
conventions such as `~/.config/zig-zag/`) and environment access in `src/env.zig`.

`scripts/check-core-fs.sh` (`zig build check-core-fs`, part of `zig build test`) fails if anything
under `src/core/` touches the filesystem, reads environment variables, spawns processes or reads
`/proc` — there are no exemptions. `src/no_file_access_test.zig` additionally runs every
persistence-relevant flow (and the HAI login and `snapshot()` with nothing registered) with all
path environment variables pointing at an empty directory and asserts it stays empty.
