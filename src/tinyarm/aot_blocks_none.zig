//! Default ahead-of-time block list: empty, so tinyarm stays image-agnostic.
//!
//! An embedder builds with `-Daot-blocks=path/to/regions.zig`, a file with
//! the same declarations as this one. Each region is a run of guest
//! instruction words at one exception level; tinyarm splits it into blocks
//! exactly as it would decode them at run time and compiles each block into
//! native code. At run time a decoded block whose words match one of these
//! uses the compiled version; anything else runs as threaded code.

pub const Region = struct {
    /// Exception level the code runs at (0 = user, 1 = kernel).
    el: u2,
    /// Contiguous guest instruction words, starting at a block entry.
    words: []const u32,
};

pub const regions: []const Region = &.{};
