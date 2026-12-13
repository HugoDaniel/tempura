//! Where the bytes of a JSON value are, without a tree.
//!
//! `Op.fromJson` and `Plan.fromActionsJson` PARSE what they are handed and
//! complain with spans. A host's payload arrives one level above that: a
//! JSON ARRAY of operations, or an OBJECT with two members — an array of
//! them, or an action list beside the revision it was made at. What the
//! outer layer needs is only WHERE each inner value's bytes begin and end,
//! so the inner text reaches its reader VERBATIM and a complaint spans
//! what the host wrote.
//!
//! So this is a scan and not a parse: strings are skipped whole, brackets
//! are counted, nothing is judged. Bytes that are not well-formed JSON
//! answer `null` ("it does not end") or reach the reader that would have
//! refused them anyway — the same reader, with the same words.
//!
//! No recursion, no allocation: one pass over the bytes, bounded by their
//! length. The scan `Plan.zig`'s own action reader does over a list is
//! this one, written where a second reader needed it too.

const std = @import("std");

const testing = std.testing;

/// One pass over `src`.
pub const Scan = struct {
    src: []const u8,

    /// The first byte at or after `from` that is not JSON whitespace.
    pub fn skipWs(self: Scan, from: usize) usize {
        var i = from;
        while (i < self.src.len and std.ascii.isWhitespace(self.src[i])) : (i += 1) {}
        return i;
    }

    /// The index of the quote that closes the string opening AT `from`,
    /// escapes honoured; null when it never closes.
    pub fn stringEnd(self: Scan, from: usize) ?usize {
        var i = from + 1;
        while (i < self.src.len) : (i += 1) {
            if (self.src[i] == '\\') {
                i += 1;
                continue;
            }
            if (self.src[i] == '"') return i;
        }
        return null;
    }

    /// Just past the value that starts AT `from`: past the closing quote
    /// of a string, past the bracket that closes a container, or at the
    /// separator (``,`` / ``:`` / whitespace), at the closer of the
    /// container the value sits in, or at the end of the bytes after a
    /// bare number, word or punctuation. Null when a string or a container
    /// opened here never closes, or when `from` is not the first byte of a
    /// value at all — a comma or a closer standing alone.
    pub fn valueEnd(self: Scan, from: usize) ?usize {
        if (from >= self.src.len) return null;
        const first = self.src[from];
        if (first == ',' or first == '}' or first == ']') return null;
        if (first == '"') return (self.stringEnd(from) orelse return null) + 1;
        var depth: usize = 0;
        var i = from;
        while (i < self.src.len) : (i += 1) {
            const c = self.src[i];
            if (c == '"') {
                i = self.stringEnd(i) orelse return null;
            } else if (c == '{' or c == '[') {
                depth += 1;
            } else if (c == '}' or c == ']') {
                // A bare value runs up to its container's closer, which is
                // the container's to consume: `64}` ends the `64`.
                if (depth == 0) return i;
                depth -= 1;
                if (depth == 0) return i + 1;
            } else if (depth == 0 and (c == ',' or c == ':' or std.ascii.isWhitespace(c))) {
                return i;
            }
        }
        return if (depth == 0) self.src.len else null;
    }

    /// One top-level member of an object, as bytes: the key without its
    /// quotes, and the value's own byte range.
    pub const Member = struct { key: []const u8, value: []const u8 };

    /// The top-level members of one object, in the order they are written.
    /// `next` answers a member, `.bad` when the bytes are not an object's
    /// members, and null at the object's end.
    pub const Members = struct {
        scan: Scan,
        /// Where the next member opens, and just past the object.
        at: usize,
        end: usize,
        closed: bool = false,

        pub const Next = union(enum) { member: Member, bad: void };

        /// The next member. The separator after it is consumed with it, so
        /// a member's value may be anything — an array of operations, a
        /// string — without this pass knowing what it is.
        pub fn next(self: *Members) ?Next {
            if (self.closed) return null;
            const src = self.scan.src;
            if (self.at >= self.end) return null;
            if (src[self.at] == '}') {
                self.closed = true;
                return null;
            }
            const key_at = self.at;
            if (src[key_at] != '"') return .bad;
            const key_end = self.scan.stringEnd(key_at) orelse return .bad;
            const colon = self.scan.skipWs(key_end + 1);
            if (colon >= self.end or src[colon] != ':') return .bad;
            const from = self.scan.skipWs(colon + 1);
            const value_end = self.scan.valueEnd(from) orelse return .bad;
            if (value_end <= from or value_end > self.end) return .bad;
            const after = self.scan.skipWs(value_end);
            if (after >= self.end) return .bad;
            if (src[after] == '}') {
                self.closed = true;
            } else if (src[after] == ',') {
                self.at = self.scan.skipWs(after + 1);
            } else return .bad;
            return .{ .member = .{
                .key = src[key_at + 1 .. key_end],
                .value = src[from..value_end],
            } };
        }
    };

    /// The members of the object opening AT `at`; null when no `{` opens
    /// there or its bracket never closes. Bytes after the object are the
    /// caller's to refuse.
    pub fn members(self: Scan, at: usize) ?Members {
        if (at >= self.src.len or self.src[at] != '{') return null;
        const end = self.valueEnd(at) orelse return null;
        return .{ .scan = self, .at = self.skipWs(at + 1), .end = end };
    }

    /// The value under `key` among the object's top-level members, or null
    /// when the object does not carry it — which is also how a host tells
    /// two object shapes apart (`"actions"`, `"op"`).
    pub fn member(self: Scan, at: usize, key: []const u8) ?[]const u8 {
        var it = self.members(at) orelse return null;
        while (true) {
            // Bounded by the object's bytes: every iteration consumes a
            // member, or answers that there are no more, or that it is bad.
            const found = it.next() orelse return null;
            const one = switch (found) {
                .member => |m| m,
                .bad => return null,
            };
            if (std.mem.eql(u8, one.key, key)) return one.value;
        }
    }
};

/// The contents of a JSON string token that carries no escape — the way a
/// revision, a name or any value a host spells in plain ASCII is written.
/// Null for anything else: a token that is not a string, and one the
/// reader would have to unescape to judge.
pub fn plainString(token: []const u8) ?[]const u8 {
    if (token.len < 2 or token[0] != '"' or token[token.len - 1] != '"') return null;
    const inner = token[1 .. token.len - 1];
    if (std.mem.indexOfScalar(u8, inner, '\\') != null) return null;
    return inner;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "scan: a value ends past its own closer, its quote or its separator, nesting and all" {
    const src = "{ \"a\": [1, {\"b\": \"x,y}]\\\"\"}, true ], \"c\": \"d\" }  tail";
    const scan: Scan = .{ .src = src };
    const open = scan.skipWs(0);

    // The whole object, and nothing of the tail.
    const object = src[open .. scan.valueEnd(open).?];
    try testing.expectEqualStrings(
        "{ \"a\": [1, {\"b\": \"x,y}]\\\"\"}, true ], \"c\": \"d\" }",
        object,
    );
    try testing.expectEqual(@as(usize, src.len - 4), scan.skipWs(object.len + open));

    // …its members, in order, with the escaped quote and the brackets
    // inside the string skipped whole.
    var it = scan.members(open).?;
    const first = it.next().?.member;
    try testing.expectEqualStrings("a", first.key);
    try testing.expectEqualStrings("[1, {\"b\": \"x,y}]\\\"\"}, true ]", first.value);
    const second = it.next().?.member;
    try testing.expectEqualStrings("c", second.key);
    try testing.expectEqualStrings("\"d\"", second.value);
    try testing.expectEqual(@as(?Scan.Members.Next, null), it.next());
    try testing.expectEqual(@as(?Scan.Members.Next, null), it.next());

    try testing.expectEqualStrings("\"d\"", scan.member(open, "c").?);
    try testing.expectEqual(@as(?[]const u8, null), scan.member(open, "zz"));
}

test "scan: a bare scalar ends at its separator, and what never closes answers null" {
    const scan: Scan = .{ .src = "  [ 12 , true ]" };
    const open = scan.skipWs(0);
    try testing.expectEqual(@as(usize, 2), open);
    const array = scan.src[open .. scan.valueEnd(open).?];
    try testing.expectEqualStrings("[ 12 , true ]", array);
    const inner: Scan = .{ .src = array };
    // The bare `12` ends at the space before its comma; `true` at the
    // array's closer, which is the array's to consume.
    const twelve = inner.skipWs(1);
    try testing.expectEqualStrings("12", array[twelve..inner.valueEnd(twelve).?]);
    const comma = inner.skipWs(inner.valueEnd(twelve).?);
    try testing.expectEqual(@as(usize, 5), comma);
    const yes = inner.skipWs(comma + 1);
    try testing.expectEqualStrings("true", array[yes..inner.valueEnd(yes).?]);

    // A scalar that runs to the end of the bytes ends there; a string or
    // a container that never closes has no end; neither has a comma or a
    // closer standing alone.
    const loose: Scan = .{ .src = "null" };
    try testing.expectEqual(@as(usize, 4), loose.valueEnd(0).?);
    for ([_][]const u8{ "\"open", "[1, 2", "{", "]", "}", "," }) |bad| {
        const broken: Scan = .{ .src = bad };
        try testing.expectEqual(@as(?usize, null), broken.valueEnd(0));
    }
    // A bare value runs up to the closer of the container it sits in,
    // which is that container's to consume — `64}` ends the `64`, and a
    // word is ended by a bracket the reader downstream judges.
    const clipped: Scan = .{ .src = "{\"n\":64}" };
    try testing.expectEqual(@as(usize, 7), clipped.valueEnd(5).?);
    const word: Scan = .{ .src = "x]" };
    try testing.expectEqual(@as(usize, 1), word.valueEnd(0).?);

    // …and the members of anything but an object.
    try testing.expectEqual(@as(?Scan.Members, null), scan.members(0));
    try testing.expectEqual(@as(?[]const u8, null), scan.member(open, "a"));
}

test "scan: an object whose members do not read is bad, member by member" {
    // Each of these is an OBJECT — its bracket closes — and no member of
    // it reads: a bare key, no colon, a value that is not one, two members
    // with no comma between them. (A comma right before the `}` is not
    // judged: nothing in here is.)
    for ([_][]const u8{
        "{a: 1}", "{ \"a\" 1 }", "{ \"a\": }", "{ \"a\": 1 \"b\": 2 }",
    }) |src| {
        const scan: Scan = .{ .src = src };
        var it = scan.members(0).?;
        try testing.expectEqual(Scan.Members.Next.bad, it.next().?);
    }
    // …and one that closes empty is an object with no members.
    const empty: Scan = .{ .src = "{ }" };
    var none = empty.members(0).?;
    try testing.expectEqual(@as(?Scan.Members.Next, null), none.next());
}

test "plainString: a string with no escape is its own bytes; the rest is null" {
    try testing.expectEqualStrings("355a", plainString("\"355a\"").?);
    try testing.expectEqualStrings("", plainString("\"\"").?);
    for ([_][]const u8{ "355a", "\"a\\\"b\"", "\"open", "\"" }) |bad| {
        try testing.expectEqual(@as(?[]const u8, null), plainString(bad));
    }
}
