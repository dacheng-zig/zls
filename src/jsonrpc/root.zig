//! JSON-RPC 2.0 protocol types, validation, and stream framing adapters.
//!
//! - `protocol`: Wire types, error codes, parsing, and payload serialization.
//! - `framing`: Byte-stream framing (`ContentLength`, `Newline`) over `std.Io.Reader` / `std.Io.Writer`.

pub const protocol = @import("protocol.zig");
pub const framing = @import("framing.zig");

// Top-level re-exports.
pub const version = protocol.version;
pub const default_stringify_options = protocol.default_stringify_options;
pub const RequestId = protocol.RequestId;
pub const ErrorCode = protocol.ErrorCode;
pub const ErrorObject = protocol.ErrorObject;
pub const Request = protocol.Request;
pub const Notification = protocol.Notification;
pub const SuccessResponse = protocol.SuccessResponse;
pub const ErrorResponse = protocol.ErrorResponse;
pub const Message = protocol.Message;
pub const ItemOutcome = protocol.ItemOutcome;
pub const Incoming = protocol.Incoming;
pub const ParseOptions = protocol.ParseOptions;
pub const parseIncoming = protocol.parseIncoming;
pub const classifyObject = protocol.classifyObject;
pub const writeResponse = protocol.writeResponse;
pub const writeError = protocol.writeError;
pub const writeErrorWithData = protocol.writeErrorWithData;
pub const writeNotification = protocol.writeNotification;
pub const writeRequest = protocol.writeRequest;

pub const ContentLength = framing.ContentLength;
pub const Newline = framing.Newline;

test {
    const testing = @import("std").testing;
    testing.refAllDecls(@This());
    testing.refAllDecls(protocol);
    testing.refAllDecls(framing);
}
