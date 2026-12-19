// Copyright 2025 kienvan.de
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Persistence hook for the GitHub OAuth token used by the Copilot provider.
//!
//! Core does not know where (or whether) the long-lived GitHub OAuth token is
//! stored — a file, a keychain, a database, ... The consumer registers a
//! `TokenStore` via `setTokenStore()`. With no store registered the token only
//! lives in memory (the short-lived Copilot API token is always memory-only), so
//! after a restart the Copilot provider reports `AuthRequired` until the user
//! authenticates again.
//!
//! Tokens are addressed by the GitHub OAuth app `client_id`. How an entry is
//! keyed or laid out in the consumer's storage is the consumer's business.
//!
//! Callbacks may be invoked from any request or auth thread. A failing callback
//! is logged and never crashes a request.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const TokenStore = struct {
    /// Return the stored OAuth token for `client_id`, allocated with `allocator`
    /// (the caller frees it), or `null` if there is none.
    load: *const fn (allocator: Allocator, client_id: []const u8) anyerror!?[]u8,

    /// Store (or replace) the OAuth token for `client_id`. Entries of other
    /// clients must be preserved. `allocator` is scratch memory for the call.
    save: *const fn (allocator: Allocator, client_id: []const u8, token: []const u8) anyerror!void,

    /// Remove the OAuth token for `client_id`. Removing a missing token is not an
    /// error. `allocator` is scratch memory for the call.
    delete: *const fn (allocator: Allocator, client_id: []const u8) anyerror!void,
};

/// Active store. The pointee must outlive its registration (the consumer owns it).
var g_store: std.atomic.Value(?*const TokenStore) = std.atomic.Value(?*const TokenStore).init(null);

/// Register the consumer's token store, or pass `null` to disable persistence
/// (the default).
pub fn setTokenStore(store: ?*const TokenStore) void {
    g_store.store(store, .release);
}

/// The currently registered store, if any.
pub fn getTokenStore() ?*const TokenStore {
    return g_store.load(.acquire);
}
