const std = @import("std");

/// Zajednički kontekst koji se provlači kroz sve komande.
pub const Ctx = struct {
    /// Arena za sve alokacije — CLI je kratkog veka, ništa se ne oslobađa ručno.
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
};
