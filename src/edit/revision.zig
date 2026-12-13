//! A document's revision: the SHA-256 of its SOURCE BYTES, as 64 lowercase
//! hex characters.
//!
//! Why a hash of the text, and not a counter or a session's id: any host
//! can compute it without tempura (`crypto.createHash('sha256')` in node,
//! `shasum -a 256` in a shell), so a revision is a fact about the document
//! and not about the process that loaded it. It survives a restart, it
//! rides in a file (`tempura edit --record`), and a host holding nothing
//! but the text can check one. Whitespace and comments count: a re-layout
//! is a new revision, because the next edit's addresses are places in
//! these bytes.
//!
//! What it is for. "A path plus a root is an address, and an address is
//! where a node is, not which node it is" (SJON §11.2). A plan shown to an
//! author and committed after the document moved underneath it lands on
//! whatever its addresses NOW name. So a plan carries the revision of the
//! text it was made against (`Plan.revision`), and committing it against
//! another text is `plan_stale` — one sentence, spelled here, for every
//! host that has to say it: a list handed back with its revision
//! (`apply`), an edit asked of a document that is not where the caller
//! thought (`transaction.run`'s `expect`), an undo of a transaction the
//! document has moved past (`transaction.undo`).

const std = @import("std");

const Diag = @import("../Diag.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const testing = std.testing;

/// Only resource exhaustion, the part-wide rule: a revision that does not
/// match is a diagnostic.
pub const Error = error{OutOfMemory};

/// The revision of `source`: its SHA-256 as 64 lowercase hex characters.
/// No allocation, and nothing but the bytes decides it.
pub fn revision(source: []const u8) [64]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(source, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// A revision no document has: 64 zero bytes, and what a plan carries that
/// was not made against any text — one read back from an action list,
/// which names addresses and no document. No hash of anything spells it.
pub const unstated: [64]u8 = @splat(0);

/// Read a revision as a host hands one back: 64 hex digits, either case
/// (the way `doc.parseDigest` reads an anchor's `:sha256`), answered in
/// the lowercase a revision is spelled in. Anything else is null: an
/// elision, a prefix, 63 digits, a non-hex character.
pub fn parseRevision(text: []const u8) ?[64]u8 {
    if (text.len != 64) return null;
    var out: [64]u8 = undefined;
    for (text, &out) |c, *o| {
        o.* = "0123456789abcdef"[std.fmt.charToDigit(c, 16) catch return null];
    }
    return out;
}

/// Say it, once, for every host: `what` was made against one revision and
/// the document is at another, so nothing is written and the ask is to be
/// made again against the document in hand. The span is empty — the fact
/// is about two whole texts, not about a place in either. The revisions
/// are handed to the formatter as slices, not as the 64-byte arrays they
/// are: one formatting instantiation for three strings, which the module
/// already has, rather than a new one for a tuple of arrays.
pub fn sayStale(
    diags: *Diag.List,
    what: []const u8,
    made_against: [64]u8,
    found: [64]u8,
) Error!void {
    try diags.add(
        .plan_stale,
        .err,
        .{ .start = 0, .end = 0 },
        "{s} was made against revision {s} and the document is at revision {s}; plan again",
        .{ what, made_against[0..], found[0..] },
    );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// The Tide design input, `docs/plans/tide/proposed.sjon`: the document
/// the transaction is about. The caller frees.
fn tide(gpa: std.mem.Allocator) ![:0]u8 {
    const root = @import("build_options").repo_root;
    const path = try std.fs.path.join(gpa, &.{ root, "docs/plans/tide/proposed.sjon" });
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAllocOptions(
        testing.io,
        path,
        gpa,
        .limited(8 << 20),
        .of(u8),
        0,
    );
}

/// `source` with its one `from` replaced by `to`, NUL-terminated.
fn replaced(gpa: std.mem.Allocator, source: []const u8, from: []const u8, to: []const u8) ![:0]u8 {
    const at = std.mem.indexOf(u8, source, from) orelse return error.NoSuchText;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, source[0..at]);
    try out.appendSlice(gpa, to);
    try out.appendSlice(gpa, source[at + from.len ..]);
    return out.toOwnedSliceSentinel(gpa, 0);
}

test "revision: a document's revision is the SHA-256 of its bytes, pinned on the Tide proposal" {
    // `shasum -a 256 docs/plans/tide/proposed.sjon`, computed outside this
    // build: what a shell, a host and this function must agree on.
    const gpa = testing.allocator;
    const proposed = try tide(gpa);
    defer gpa.free(proposed);
    try testing.expectEqual(@as(usize, 1899), proposed.len);
    try testing.expectEqualStrings(
        "355a24949144cb0e1e82b7a24b2dbbdb34dd9a266acba81c1ec36075025c10c3",
        &revision(proposed),
    );

    // …and of nothing, SHA-256's own digest of the empty input.
    try testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &revision(""),
    );
}

test "revision: equal texts give equal revisions, and every kind of change gives a new one" {
    const gpa = testing.allocator;
    const proposed = try tide(gpa);
    defer gpa.free(proposed);
    const base = revision(proposed);

    // The same bytes in another buffer are the same document.
    const copy = try gpa.dupe(u8, proposed);
    defer gpa.free(copy);
    try testing.expectEqual(base, revision(copy));

    // A changed byte.
    const retitled = try replaced(gpa, proposed, ":title \"Tide\"", ":title \"Tide!\"");
    defer gpa.free(retitled);
    // A trailing newline — whitespace counts, because an address is a
    // place in these bytes.
    const longer = try std.mem.concat(gpa, u8, &.{ proposed, "\n" });
    defer gpa.free(longer);
    // A comment change, on the proposal's first line.
    const commented = try replaced(gpa, proposed, "; Design input.", "; Design input, edited.");
    defer gpa.free(commented);

    const others = [_][64]u8{ revision(retitled), revision(longer), revision(commented) };
    for (others, 0..) |got, i| {
        try testing.expect(!std.mem.eql(u8, &got, &base));
        for (others[i + 1 ..]) |later| try testing.expect(!std.mem.eql(u8, &got, &later));
    }
}

test "parseRevision: 64 hex digits in either case read, and nothing else does" {
    const digits = "0123456789abcdef0123456789ABCDEF0123456789abcdef0123456789abcdef";
    try testing.expectEqualStrings(
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        &parseRevision(digits).?,
    );
    // Not a revision: too short, too long, an elision, a non-hex digit.
    for ([_][]const u8{
        "",                 "355a24949144cb0e1e82b7a24b2dbbdb34dd9a266acba81c1ec36075025c10c",
        "355a24949144cb0e1e82b7a24b2dbbdb34dd9a266acba81c1ec36075025c10c34",       "355a…c3",
        "g55a24949144cb0e1e82b7a24b2dbbdb34dd9a266acba81c1ec36075025c10c3",
    }) |bad| try testing.expectEqual(@as(?[64]u8, null), parseRevision(bad));
    // The revision no document has.
    try testing.expectEqual(@as(?[64]u8, null), parseRevision(&unstated));
}

test "sayStale: plan_stale names the revision made against and the one found" {
    const gpa = testing.allocator;
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    try sayStale(&diags, "this undo", @splat('a'), @splat('b'));
    const got = diags.items();
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(Diag.Code.plan_stale, got[0].code);
    try testing.expectEqual(Diag.Severity.err, got[0].severity);
    try testing.expectEqual(Diag.Span{ .start = 0, .end = 0 }, got[0].span);
    try testing.expectEqualStrings(
        "this undo was made against revision " ++ "a" ** 64 ++
            " and the document is at revision " ++ "b" ** 64 ++ "; plan again",
        got[0].message,
    );
    diags.invariants();
}
