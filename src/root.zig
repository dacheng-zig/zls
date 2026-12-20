//! `zls` — A small, deep-module, Zig 0.17 native Language Server.
//!
//! Architecture (strict acyclic DAG, zero external dependencies, 5 deep modules):
//!   Server -> server/runtime, Transport, Features, BuildHost, Workspace
//!   Features -> features/*, Transport, Workspace, BuildHost
//!   Workspace -> uri, workspace/{store,sema,error_sets,layout} (zero JSON-RPC / Transport deps)
//!   BuildHost -> std.zig.Client / Server + std.Build.Configuration (imports only uri)
//!   Transport -> JSON-RPC 2.0 + LSP wire types over std.Io.Reader / Writer (imports only uri)

pub const Transport = @import("Transport.zig");
pub const Workspace = @import("Workspace.zig");
pub const BuildHost = @import("BuildHost.zig");
pub const Features = @import("Features.zig");
pub const Server = @import("Server.zig");

pub const version = @import("build_options").version;

test {
    @import("std").testing.refAllDecls(@This());
    @import("std").testing.refAllDecls(@import("uri.zig"));
}
