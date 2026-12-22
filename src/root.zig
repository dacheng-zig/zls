//! `zls` — A small, deep-module, Zig 0.17 native Language Server.
//!
//! Architecture (strict acyclic DAG, zero external dependencies, 5 deep modules):
//!   Server -> server/runtime, Transport, Features, BuildHost, Workspace
//!   Features -> features/*, Transport, Workspace, BuildHost
//!   Workspace -> uri, workspace/{store,sema,error_sets,layout} (zero JSON-RPC / Transport deps)
//!   BuildHost -> std.zig.Client / Server + std.Build.Configuration (imports only uri)
//!   Transport -> LSP wire types + JSON-RPC transport (imports only jsonrpc, uri)
//!   jsonrpc -> JSON-RPC 2.0 protocol + stream framing (imports only std)

pub const jsonrpc = @import("jsonrpc/root.zig");
pub const Transport = @import("Transport.zig");
pub const Workspace = @import("Workspace.zig");
pub const BuildHost = @import("BuildHost.zig");
pub const Features = @import("Features.zig");
pub const Server = @import("Server.zig");

pub const version = @import("build_options").version;

test {
    const testing = @import("std").testing;
    testing.refAllDecls(@This());
    testing.refAllDecls(jsonrpc);
    testing.refAllDecls(@import("uri.zig"));
}
