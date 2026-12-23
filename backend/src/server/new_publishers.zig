//! /new-publishers — authors whose first record landed inside the window.
//!
//! Sibling of /subscribed and /recommended, one question over: not who is
//! biggest, but who just arrived. Two views:
//!   - `readers`: newcomers somebody else has recommended or subscribed to,
//!                ranked by those signals with volume as a damped tiebreak.
//!   - `posts`:   every newcomer, ranked by how much they have published.
//!
//! "First record" is the creation time encoded in the record key (a TID), not
//! the author-set `created_at`: it cannot be backdated, and an archive import
//! counts as arriving when it was written to the network. The few authors with
//! non-TID keys fall back to their earliest `created_at`.
//!
//! Local-replica only. The corpus pass is `SELECT uri ... ORDER BY uri`, which
//! SQLite answers from the primary-key index alone, so it never reads a
//! document row (rows carry the article body; scanning them evicts the page
//! cache search depends on). Everything else is a pass over the small
//! recommends/subscriptions tables plus point lookups for the rows returned.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const json = std.json;
const logfire = @import("logfire");

const db = @import("../db.zig");
const policy = @import("../policy.zig");
const classifier = @import("../ingest/classifier.zig");
const visibility = @import("../visibility.zig");
const search = @import("search.zig");
const recommended = @import("recommended.zig");
const pubkey = @import("pubkey.zig");

pub const Window = enum {
    two_weeks,
    month,
    quarter,

    pub fn fromString(s: ?[]const u8) Window {
        const str = s orelse return .month;
        if (std.mem.eql(u8, str, "14d")) return .two_weeks;
        if (std.mem.eql(u8, str, "90d")) return .quarter;
        return .month;
    }

    pub fn slug(self: Window) []const u8 {
        return switch (self) {
            .two_weeks => "14d",
            .month => "30d",
            .quarter => "90d",
        };
    }

    fn days(self: Window) i64 {
        return switch (self) {
            .two_weeks => 14,
            .month => 30,
            .quarter => 90,
        };
    }
};

pub const View = enum {
    readers,
    posts,

    pub fn fromString(s: ?[]const u8) View {
        const str = s orelse return .readers;
        if (std.mem.eql(u8, str, "posts")) return .posts;
        return .readers;
    }

    pub fn slug(self: View) []const u8 {
        return @tagName(self);
    }
};

const MAX_ROWS = 100;
const MAX_SAMPLES = 2;
/// newest uris kept per author; more than MAX_SAMPLES so a hidden or untitled
/// document does not leave the row without a sample.
const SAMPLE_CANDIDATES = 4;
const URI_MAX = 512;
const DAY_US: i64 = 86_400 * 1_000_000;
/// TIDs did not exist before atproto; anything earlier is a key that merely
/// looks like one.
const TID_FLOOR_US: i64 = 1_640_995_200 * 1_000_000; // 2022-01-01

const TID_ALPHABET = "234567abcdefghijklmnopqrstuvwxyz";

/// Microseconds since the epoch encoded in a TID record key, or null when the
/// key is not a TID.
pub fn tidMicros(rkey: []const u8) ?i64 {
    if (rkey.len != 13) return null;
    var v: u64 = 0;
    for (rkey, 0..) |c, i| {
        const digit = std.mem.indexOfScalar(u8, TID_ALPHABET, c) orelse return null;
        if (i == 0 and digit >= 16) return null; // top bit of a TID is always 0
        v = (v << 5) | digit;
    }
    return @intCast(v >> 10);
}

const Author = struct {
    did: []const u8,
    posts: u32,
    first_us: i64,
    /// has a document whose key carries no timestamp
    undated: bool,
    /// newest first
    recent: []const []const u8,
    recommenders: u32 = 0,
    subscribers: u32 = 0,
    samples: ?[]const Sample = null,

    fn score(self: Author) f64 {
        return 100.0 * log1(self.recommenders) + 60.0 * log1(self.subscribers) + 20.0 * log1(self.posts);
    }

    fn log1(n: u32) f64 {
        return std.math.log10(1.0 + @as(f64, @floatFromInt(n)));
    }
};

const Board = struct {
    authors: []Author,
    now_us: i64,
};

/// One author's documents, accumulated while the uri scan walks their run.
const Group = struct {
    did_buf: [256]u8 = undefined,
    did_len: usize = 0,
    posts: u32 = 0,
    first_us: i64 = std.math.maxInt(i64),
    undated: bool = false,
    top: [SAMPLE_CANDIDATES]Recent = undefined,
    top_n: usize = 0,

    const Recent = struct {
        key: i64,
        buf: [URI_MAX]u8,
        len: usize,
    };

    fn did(self: *const Group) []const u8 {
        return self.did_buf[0..self.did_len];
    }

    fn start(self: *Group, d: []const u8) void {
        self.* = .{};
        @memcpy(self.did_buf[0..d.len], d);
        self.did_len = d.len;
    }

    fn add(self: *Group, uri: []const u8, stamp: ?i64) void {
        self.posts += 1;
        if (stamp) |us| {
            if (us < self.first_us) self.first_us = us;
        } else self.undated = true;

        if (uri.len > URI_MAX) return;
        const key = stamp orelse 0;
        var slot: usize = self.top_n;
        if (self.top_n < SAMPLE_CANDIDATES) {
            self.top_n += 1;
        } else {
            slot = 0;
            for (self.top[0..], 0..) |r, i| {
                if (r.key < self.top[slot].key) slot = i;
            }
            if (key <= self.top[slot].key) return;
        }
        self.top[slot].key = key;
        self.top[slot].len = uri.len;
        @memcpy(self.top[slot].buf[0..uri.len], uri);
    }

    fn finish(self: *Group, alloc: Allocator, out: *std.ArrayList(Author), cutoff_us: i64) !void {
        if (self.posts == 0) return;
        if (self.first_us < cutoff_us) return;

        std.mem.sort(Recent, self.top[0..self.top_n], {}, struct {
            fn newer(_: void, a: Recent, b: Recent) bool {
                return a.key > b.key;
            }
        }.newer);
        const recent = try alloc.alloc([]const u8, self.top_n);
        for (self.top[0..self.top_n], 0..) |r, i| recent[i] = try alloc.dupe(u8, r.buf[0..r.len]);

        try out.append(alloc, .{
            .did = try alloc.dupe(u8, self.did()),
            .posts = self.posts,
            .first_us = self.first_us,
            .undated = self.undated,
            .recent = recent,
        });
    }
};

const SCAN_SQL = "SELECT uri FROM documents ORDER BY uri";

/// Every author whose first record is within the widest window, with their
/// recommender and subscriber counts. Window and view are applied by `render`.
fn compute(alloc: Allocator, local: *db.LocalDb, now_us: i64) !Board {
    const cutoff_us = now_us - Window.quarter.days() * DAY_US;
    const ceiling_us = now_us + DAY_US;

    var authors: std.ArrayList(Author) = .empty;
    {
        var rows = try local.query(SCAN_SQL, .{});
        defer rows.deinit();
        var group: Group = .{};
        while (try rows.next()) |row| {
            const uri = row.text(0);
            const parsed = pubkey.parse(uri) orelse continue;
            if (parsed.did.len > group.did_buf.len) continue;
            if (!std.mem.eql(u8, parsed.did, group.did())) {
                try group.finish(alloc, &authors, cutoff_us);
                group.start(parsed.did);
            }
            const stamp: ?i64 = if (tidMicros(parsed.rkey)) |us|
                (if (us >= TID_FLOOR_US and us <= ceiling_us) us else null)
            else
                null;
            group.add(uri, stamp);
        }
        try group.finish(alloc, &authors, cutoff_us);
    }

    // authors with keys that carry no timestamp: date them by created_at, and
    // drop the ones that cannot be dated at all.
    var kept: usize = 0;
    for (authors.items) |*a| {
        if (a.undated) {
            var rows = try local.query(
                \\SELECT COALESCE(MIN(CAST(strftime('%s', NULLIF(created_at, '')) AS INTEGER)), 0)
                \\FROM documents WHERE did = ?
            , .{a.did});
            defer rows.deinit();
            const secs = if (try rows.next()) |row| row.int(0) else 0;
            if (secs <= 0) continue;
            a.first_us = @min(a.first_us, secs * 1_000_000);
            if (a.first_us < cutoff_us or a.first_us > ceiling_us) continue;
        }
        authors.items[kept] = a.*;
        kept += 1;
    }
    authors.shrinkRetainingCapacity(kept);

    var by_did: std.StringHashMapUnmanaged(u32) = .empty;
    try by_did.ensureTotalCapacity(alloc, @intCast(authors.items.len));
    for (authors.items, 0..) |a, i| by_did.putAssumeCapacity(a.did, @intCast(i));

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    {
        var rows = try local.query("SELECT document_uri, did FROM recommends", .{});
        defer rows.deinit();
        while (try rows.next()) |row| {
            const parsed = pubkey.parse(row.text(0)) orelse continue;
            const idx = by_did.get(parsed.did) orelse continue;
            if (try firstSighting(alloc, &seen, 'r', idx, row.text(1), parsed.did))
                authors.items[idx].recommenders += 1;
        }
    }
    {
        var rows = try local.query("SELECT publication_did, did FROM subscriptions WHERE publication_did IS NOT NULL", .{});
        defer rows.deinit();
        while (try rows.next()) |row| {
            const owner = row.text(0);
            const idx = by_did.get(owner) orelse continue;
            if (try firstSighting(alloc, &seen, 's', idx, row.text(1), owner))
                authors.items[idx].subscribers += 1;
        }
    }

    return .{ .authors = authors.items, .now_us = now_us };
}

/// True the first time `actor` is seen against author `idx` for this signal.
/// An author endorsing themselves never counts.
fn firstSighting(alloc: Allocator, seen: *std.StringHashMapUnmanaged(void), kind: u8, idx: u32, actor: []const u8, author: []const u8) !bool {
    if (actor.len == 0 or std.mem.eql(u8, actor, author)) return false;
    var buf: [320]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{c}{d}:{s}", .{ kind, idx, actor }) catch return false;
    const gop = try seen.getOrPut(alloc, key);
    if (gop.found_existing) return false;
    gop.key_ptr.* = try alloc.dupe(u8, key);
    return true;
}

/// Same rule as search and /document: excluded authors stay excluded here.
fn excluded(did: []const u8) bool {
    if (policy.isBanned(did)) return true;
    return classifier.isLabeledDid(did) and !policy.isKept(did);
}

const Sample = struct {
    uri: []const u8,
    title: []const u8,
    url: []const u8,
};

const JsonRow = struct {
    did: []const u8,
    /// when their first indexed record was created (ISO 8601, UTC).
    firstAt: []const u8,
    posts: u32,
    /// distinct other people who recommended any of their documents.
    recommenders: u32,
    /// distinct other people subscribed to any of their publications.
    subscribers: u32,
    /// their newest visible documents, newest first.
    samples: []const Sample,
};

const SAMPLE_SQL =
    \\SELECT d.title, d.rkey, COALESCE(d.platform, ''),
    \\  COALESCE(NULLIF(d.base_path, ''), p.base_path, ''),
    \\  COALESCE(d.path, ''), COALESCE(d.has_publication, 0),
    \\  COALESCE(d.publication_uri, '')
    \\FROM documents d LEFT JOIN publications p ON d.publication_uri = p.uri
    \\WHERE d.uri = ?
    \\AND (d.is_bridgyfed IS NULL OR d.is_bridgyfed = 0)
    \\AND (d.url_dead IS NULL OR d.url_dead = 0)
;

fn samplesFor(alloc: Allocator, local: *db.LocalDb, author: Author) ![]const Sample {
    var out: std.ArrayList(Sample) = .empty;
    for (author.recent) |uri| {
        if (out.items.len == MAX_SAMPLES) break;
        var rows = try local.query(SAMPLE_SQL, .{uri});
        defer rows.deinit();
        const row = try rows.next() orelse continue;
        const title = std.mem.trim(u8, row.text(0), " \t\r\n");
        if (title.len == 0) continue;
        const platform = row.text(2);
        const base_path = row.text(3);
        if (visibility.isUndiscoverableDoc(row.text(6), author.did, base_path)) continue;
        const doc_type: []const u8 = if (row.int(5) != 0) "article" else "looseleaf";
        try out.append(alloc, .{
            .uri = uri,
            .title = try alloc.dupe(u8, title),
            .url = search.buildDocUrl(alloc, doc_type, platform, base_path, row.text(4), row.text(1), author.did),
        });
    }
    return out.items;
}

fn isoFromMicros(alloc: Allocator, us: i64) ![]const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divFloor(us, 1_000_000)) };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const clock = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u8, month_day.day_index) + 1,
        clock.getHoursIntoDay(),
        clock.getMinutesIntoHour(),
        clock.getSecondsIntoMinute(),
    });
}

fn render(alloc: Allocator, local: *db.LocalDb, board: Board, view: View, window: Window) ![]const u8 {
    const since_us = board.now_us - window.days() * DAY_US;

    var order: std.ArrayList(u32) = .empty;
    for (board.authors, 0..) |a, i| {
        if (a.first_us < since_us) continue;
        if (view == .readers and a.recommenders + a.subscribers == 0) continue;
        try order.append(alloc, @intCast(i));
    }

    const Ctx = struct {
        authors: []const Author,
        view: View,

        fn before(ctx: @This(), ia: u32, ib: u32) bool {
            const a = ctx.authors[ia];
            const b = ctx.authors[ib];
            switch (ctx.view) {
                .readers => {
                    const sa = a.score();
                    const sb = b.score();
                    if (sa != sb) return sa > sb;
                },
                .posts => if (a.posts != b.posts) return a.posts > b.posts,
            }
            if (a.first_us != b.first_us) return a.first_us > b.first_us;
            return std.mem.lessThan(u8, a.did, b.did);
        }
    };
    std.mem.sort(u32, order.items, Ctx{ .authors = board.authors, .view = view }, Ctx.before);

    var output: std.Io.Writer.Allocating = .init(alloc);
    errdefer output.deinit();
    var jw: json.Stringify = .{ .writer = &output.writer };
    try jw.beginArray();
    var written: usize = 0;
    for (order.items) |i| {
        if (written == MAX_ROWS) break;
        const a = &board.authors[i];
        if (excluded(a.did)) continue;
        if (a.samples == null) a.samples = try samplesFor(alloc, local, a.*);
        const samples = a.samples.?;
        // nothing of theirs is showable (dead links, opted out of discovery)
        if (samples.len == 0) continue;
        try jw.write(JsonRow{
            .did = a.did,
            .firstAt = try isoFromMicros(alloc, a.first_us),
            .posts = a.posts,
            .recommenders = a.recommenders,
            .subscribers = a.subscribers,
            .samples = samples,
        });
        written += 1;
    }
    try jw.endArray();
    return try output.toOwnedSlice();
}

// A refresh owns one 90-day board. Only the six finished JSON bodies
// outlive it, and readers see either the entire old set or the new one.
const Bodies = [std.enums.values(View).len][std.enums.values(Window).len][]const u8;

const Generation = struct {
    storage: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    bodies: Bodies = undefined,

    fn deinit(self: *Generation) void {
        self.storage.deinit();
    }
};

fn build(local: *db.LocalDb) !Generation {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    // Keep the pool checkout alive across the entire build so an adoption
    // cannot retire this replica between the scan and sample lookups.
    var clock = try local.query("SELECT CAST(strftime('%s', 'now') AS INTEGER)", .{});
    defer clock.deinit();
    const row = try clock.next() orelse return error.NoClock;
    const board = blk: {
        const span = logfire.span("new_publishers.compute", .{});
        defer span.end();
        break :blk try compute(scratch.allocator(), local, row.int(0) * 1_000_000);
    };

    var next: Generation = .{};
    errdefer next.deinit();
    const span = logfire.span("new_publishers.render", .{});
    defer span.end();
    for (std.enums.values(View), 0..) |view, v| {
        for (std.enums.values(Window), 0..) |window, w| {
            const body = try render(scratch.allocator(), local, board, view, window);
            next.bodies[v][w] = try next.storage.allocator().dupe(u8, body);
        }
    }
    return next;
}

fn buildCurrent() !Generation {
    const span = logfire.span("new_publishers.refresh", .{});
    defer span.end();
    const local = db.getLocalDb() orelse return error.NotInitialized;
    return build(local);
}

const Cache = struct {
    mu: Io.Mutex = .init,
    ready: Io.Condition = .init,
    refreshing: bool = false,
    current: ?Generation = null,

    fn snapshot(self: *Cache, io: Io, view: View, window: Window, alloc: Allocator) !?[]u8 {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const current = self.current orelse return null;
        return try alloc.dupe(u8, current.bodies[@backingInt(view)][@backingInt(window)]);
    }

    fn refresh(self: *Cache, io: Io, force: bool, comptime produce: fn () anyerror!Generation) !void {
        self.mu.lockUncancelable(io);
        if (self.refreshing) {
            defer self.mu.unlock(io);
            while (self.refreshing) self.ready.waitUncancelable(io, &self.mu);
            if (self.current == null) return error.RefreshFailed;
            return;
        }
        if (!force and self.current != null) {
            self.mu.unlock(io);
            return;
        }
        self.refreshing = true;
        self.mu.unlock(io);

        defer {
            self.mu.lockUncancelable(io);
            self.refreshing = false;
            self.ready.broadcast(io);
            self.mu.unlock(io);
        }
        const next = try produce();
        self.mu.lockUncancelable(io);
        var old = self.current;
        self.current = next;
        self.mu.unlock(io);
        if (old) |*generation| generation.deinit();
    }
};

var cache: Cache = .{};
var retry_worker: std.atomic.Value(bool) = .init(false);

pub fn snapshot(io: Io, view: View, window: Window, alloc: Allocator) !?[]u8 {
    if (retry_worker.swap(false, .acq_rel)) init(io);
    return cache.snapshot(io, view, window, alloc);
}

pub fn fill(io: Io, view: View, window: Window, alloc: Allocator) ![]u8 {
    try cache.refresh(io, false, buildCurrent);
    return try cache.snapshot(io, view, window, alloc) orelse error.RefreshFailed;
}

fn refreshLoop(io: Io) void {
    defer retry_worker.store(true, .release);
    var first = true;
    while (true) {
        cache.refresh(io, !first, buildCurrent) catch |err| {
            logfire.warn("new_publishers cache: refresh failed: {}", .{err});
        };
        first = false;
        io.sleep(Io.Duration.fromSeconds(1800), .awake) catch return;
    }
}

pub fn init(io: Io) void {
    const thread = std.Thread.spawn(.{}, refreshLoop, .{io}) catch |err| {
        retry_worker.store(true, .release);
        logfire.warn("new_publishers cache: refresh thread failed: {}", .{err});
        return;
    };
    thread.detach();
}

pub const sliceJson = recommended.sliceJson;

// --- tests ---

fn tidFromMicros(buf: *[13]u8, us: i64) []const u8 {
    var v: u64 = @as(u64, @intCast(us)) << 10;
    var i: usize = 13;
    while (i > 0) {
        i -= 1;
        buf[i] = TID_ALPHABET[@intCast(v & 31)];
        v >>= 5;
    }
    return buf[0..];
}

test "tidMicros decodes TIDs and rejects other keys" {
    const t = std.testing;
    var buf: [13]u8 = undefined;
    const us: i64 = 1_790_000_000 * 1_000_000 + 123_456;
    try t.expectEqual(us, tidMicros(tidFromMicros(&buf, us)).?);
    // a real key from the corpus: 2026-06
    const real = tidMicros("3mo3rtat4p32d").?;
    try t.expect(real > 1_780_000_000 * 1_000_000 and real < 1_790_000_000 * 1_000_000);
    try t.expectEqual(@as(?i64, null), tidMicros("my-first-post"));
    try t.expectEqual(@as(?i64, null), tidMicros("hello-world-1"));
    try t.expectEqual(@as(?i64, null), tidMicros("zzzzzzzzzzzzz"));
    try t.expectEqual(@as(?i64, null), tidMicros("3mo3rtat4p32"));
}

test "Window and View parse their slugs and default sensibly" {
    const t = std.testing;
    inline for (.{ Window.two_weeks, Window.month, Window.quarter }) |w| {
        try t.expectEqual(w, Window.fromString(w.slug()));
    }
    try t.expectEqual(Window.month, Window.fromString(null));
    try t.expectEqual(Window.month, Window.fromString("forever"));
    try t.expectEqual(View.readers, View.fromString(null));
    try t.expectEqual(View.posts, View.fromString("posts"));
}

test "new publishers: who counts as new, how they rank, what is hidden" {
    const zqlite = @import("zqlite");
    const t = std.testing;
    var threaded = std.Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const tio = threaded.io();

    var path_buf: [64]u8 = undefined;
    const zpath = std.mem.printSentinel(&path_buf, "/tmp/new-publishers-{d}.db", .{std.c.getpid()}, 0) catch unreachable;
    const cleanup = struct {
        fn rm(p: []const u8) void {
            var b: [80]u8 = undefined;
            inline for (.{ "", "-wal", "-shm" }) |sfx| {
                const z = std.mem.printSentinel(&b, "{s}{s}", .{ p, sfx }, 0) catch return;
                _ = std.c.unlink(z.ptr);
            }
        }
    };
    cleanup.rm(zpath);
    defer cleanup.rm(zpath);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const now_us: i64 = @intCast(@divFloor(std.Io.Timestamp.now(tio, .real).nanoseconds, 1000));

    {
        const w = try zqlite.open(zpath.ptr, zqlite.OpenFlags.Create | zqlite.OpenFlags.ReadWrite);
        defer w.close();
        try w.exec(
            \\CREATE TABLE documents (
            \\  uri TEXT PRIMARY KEY, did TEXT, rkey TEXT, title TEXT,
            \\  created_at TEXT, publication_uri TEXT, platform TEXT,
            \\  path TEXT, base_path TEXT, has_publication INTEGER,
            \\  is_bridgyfed INTEGER, url_dead INTEGER, content TEXT
            \\)
        , .{});
        try w.exec("CREATE INDEX idx_documents_did ON documents(did)", .{});
        try w.exec("CREATE TABLE publications (uri TEXT PRIMARY KEY, did TEXT, rkey TEXT, name TEXT, base_path TEXT)", .{});
        try w.exec("CREATE TABLE recommends (uri TEXT PRIMARY KEY, did TEXT, rkey TEXT, document_uri TEXT, created_at TEXT, indexed_at TEXT)", .{});
        try w.exec("CREATE TABLE subscriptions (uri TEXT PRIMARY KEY, did TEXT, rkey TEXT, publication_uri TEXT, publication_did TEXT, publication_rkey TEXT)", .{});

        const Doc = struct { did: []const u8, days_ago: i64, n: u32 = 1, rkey: ?[]const u8 = null, created_days_ago: ?i64 = null, dead: bool = false, title: []const u8 = "post" };
        const docs = [_]Doc{
            // endorsed newcomer: 2 posts, first 10 days ago
            .{ .did = "did:plc:endorsed", .days_ago = 10 },
            .{ .did = "did:plc:endorsed", .days_ago = 3, .title = "newest endorsed" },
            // prolific newcomer nobody has endorsed
            .{ .did = "did:plc:prolific", .days_ago = 20, .n = 40 },
            // lightly endorsed newcomer, first post 60 days ago
            .{ .did = "did:plc:quarter", .days_ago = 60, .n = 3 },
            // old author who also posted yesterday: not new
            .{ .did = "did:plc:veteran", .days_ago = 400 },
            .{ .did = "did:plc:veteran", .days_ago = 1 },
            // slug keys, dated by created_at
            .{ .did = "did:plc:slugnew", .days_ago = 0, .rkey = "hello-world", .created_days_ago = 5 },
            .{ .did = "did:plc:slugold", .days_ago = 0, .rkey = "hello-world", .created_days_ago = 900 },
            // only self-endorsed
            .{ .did = "did:plc:selfie", .days_ago = 8 },
            // every document is a dead link
            .{ .did = "did:plc:deadlink", .days_ago = 6, .dead = true },
        };
        var serial: i64 = 0;
        for (docs) |d| {
            var k: u32 = 0;
            while (k < d.n) : (k += 1) {
                serial += 1;
                var tid_buf: [13]u8 = undefined;
                const rkey = d.rkey orelse tidFromMicros(&tid_buf, now_us - d.days_ago * DAY_US + serial);
                const created_days = d.created_days_ago orelse d.days_ago;
                const sql = try std.fmt.allocPrintSentinel(alloc, "INSERT INTO documents (uri, did, rkey, title, created_at, publication_uri, platform, path, base_path, has_publication, is_bridgyfed, url_dead, content) " ++
                    "VALUES ('at://{s}/site.standard.document/{s}', '{s}', '{s}', '{s}', datetime('now', '-{d} days'), '', 'other', '', '', 0, 0, {d}, '')", .{ d.did, rkey, d.did, rkey, d.title, created_days, @intFromBool(d.dead) }, 0);
                try w.execDynamic(sql, .{});
            }
        }

        // recommends: endorsed gets 3 distinct fans (one twice); quarter gets 1;
        // selfie and endorsed each recommend themselves, which must not count.
        var rec: u32 = 0;
        var rows = try w.rows("SELECT uri, did FROM documents WHERE did IN ('did:plc:endorsed', 'did:plc:quarter', 'did:plc:selfie') ORDER BY uri", .{});
        var targets: std.ArrayList([2][]const u8) = .empty;
        while (try rows.next()) |row| try targets.append(alloc, .{ try alloc.dupe(u8, row.text(0)), try alloc.dupe(u8, row.text(1)) });
        rows.deinit();
        for (targets.items) |target| {
            const fans: []const []const u8 = if (std.mem.eql(u8, target[1], "did:plc:endorsed"))
                &.{ "did:plc:fan1", "did:plc:fan2", "did:plc:fan3", "did:plc:fan1", "did:plc:endorsed" }
            else if (std.mem.eql(u8, target[1], "did:plc:quarter"))
                &.{"did:plc:fan1"}
            else
                &.{"did:plc:selfie"};
            for (fans) |fan| {
                rec += 1;
                const sql = try std.fmt.allocPrintSentinel(alloc, "INSERT INTO recommends VALUES ('at://{s}/site.standard.graph.recommend/r{d}', '{s}', 'r{d}', '{s}', '', '')", .{ fan, rec, fan, rec, target[0] }, 0);
                try w.execDynamic(sql, .{});
            }
        }
        try w.exec(
            \\INSERT INTO subscriptions VALUES
            \\ ('at://did:plc:fan1/s/1', 'did:plc:fan1', '1', 'at://did:plc:endorsed/site.standard.publication/p', 'did:plc:endorsed', 'p'),
            \\ ('at://did:plc:fan9/s/1', 'did:plc:fan9', '1', 'at://did:plc:endorsed/pub.leaflet.publication/p', 'did:plc:endorsed', 'p'),
            \\ ('at://did:plc:endorsed/s/1', 'did:plc:endorsed', '1', 'at://did:plc:endorsed/site.standard.publication/p', 'did:plc:endorsed', 'p')
        , .{});
    }

    var ldb = db.LocalDb.init(t.allocator, tio);
    for (&ldb.read_pool) |*slot| slot.* = try zqlite.open(zpath.ptr, zqlite.OpenFlags.ReadOnly);
    defer for (&ldb.read_pool) |*slot| {
        if (slot.*) |c| c.close();
        slot.* = null;
    };

    try visibility.installForTest(&.{});
    defer visibility.resetForTest();

    var generation = try build(&ldb);
    defer generation.deinit();
    const Parsed = []const struct { did: []const u8, firstAt: []const u8, posts: u32, recommenders: u32, subscribers: u32, samples: []const Sample };

    // readers, 30 days: only newcomers someone else endorsed, inside the window
    {
        const body = generation.bodies[@backingInt(View.readers)][@backingInt(Window.month)];
        const rows = (try json.parseFromSliceLeaky(Parsed, alloc, body, .{}));
        try t.expectEqual(@as(usize, 1), rows.len);
        try t.expectEqualStrings("did:plc:endorsed", rows[0].did);
        try t.expectEqual(@as(u32, 2), rows[0].posts);
        try t.expectEqual(@as(u32, 3), rows[0].recommenders);
        try t.expectEqual(@as(u32, 2), rows[0].subscribers);
        try t.expectEqual(@as(usize, 2), rows[0].samples.len);
        try t.expectEqualStrings("newest endorsed", rows[0].samples[0].title);
        try t.expect(std.mem.startsWith(u8, rows[0].samples[0].url, "https://"));
        try t.expectEqual(@as(usize, 20), rows[0].firstAt.len);
    }

    // readers, 90 days: the 60-day-old newcomer joins, ranked below
    {
        const body = generation.bodies[@backingInt(View.readers)][@backingInt(Window.quarter)];
        const rows = (try json.parseFromSliceLeaky(Parsed, alloc, body, .{}));
        try t.expectEqual(@as(usize, 2), rows.len);
        try t.expectEqualStrings("did:plc:endorsed", rows[0].did);
        try t.expectEqualStrings("did:plc:quarter", rows[1].did);
    }

    // posts, 30 days: everyone new by volume; veterans, undatable-old slugs and
    // dead-link-only authors are absent
    {
        const body = generation.bodies[@backingInt(View.posts)][@backingInt(Window.month)];
        const rows = (try json.parseFromSliceLeaky(Parsed, alloc, body, .{}));
        try t.expectEqual(@as(usize, 4), rows.len);
        try t.expectEqualStrings("did:plc:prolific", rows[0].did);
        try t.expectEqual(@as(u32, 40), rows[0].posts);
        try t.expectEqualStrings("did:plc:endorsed", rows[1].did);
        var saw_slug = false;
        for (rows) |r| {
            try t.expect(!std.mem.eql(u8, r.did, "did:plc:veteran"));
            try t.expect(!std.mem.eql(u8, r.did, "did:plc:slugold"));
            try t.expect(!std.mem.eql(u8, r.did, "did:plc:deadlink"));
            if (std.mem.eql(u8, r.did, "did:plc:slugnew")) saw_slug = true;
            if (std.mem.eql(u8, r.did, "did:plc:selfie")) try t.expectEqual(@as(u32, 0), r.recommenders);
        }
        try t.expect(saw_slug);
    }

    // the corpus pass must stay on the primary-key index: reading document
    // rows would pull every article body through the page cache.
    {
        var plan = try ldb.query("EXPLAIN QUERY PLAN " ++ SCAN_SQL, .{});
        defer plan.deinit();
        const detail = (try plan.next()).?.text(3);
        try t.expect(std.mem.indexOf(u8, detail, "COVERING INDEX") != null);
    }
}

test "shared board keeps the previous generation on failure and owns every response" {
    const Fake = struct {
        fn fail() !Generation {
            return error.RefreshBoom;
        }
        fn good() !Generation {
            var g: Generation = .{};
            errdefer g.deinit();
            for (std.enums.values(View), 0..) |view, v| {
                for (std.enums.values(Window), 0..) |window, w| {
                    g.bodies[v][w] = try std.fmt.allocPrint(g.storage.allocator(), "{s}/{s}", .{ view.slug(), window.slug() });
                }
            }
            return g;
        }
    };
    const t = std.testing;
    var threaded = Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var c: Cache = .{};
    defer if (c.current) |*g| g.deinit();
    try t.expectError(error.RefreshBoom, c.refresh(io, false, Fake.fail));
    try t.expect(try c.snapshot(io, .posts, .month, t.allocator) == null);
    try c.refresh(io, false, Fake.good);
    try c.refresh(io, false, Fake.fail);
    try t.expectError(error.RefreshBoom, c.refresh(io, true, Fake.fail));
    for (std.enums.values(View)) |view| {
        for (std.enums.values(Window)) |window| {
            const bytes = (try c.snapshot(io, view, window, t.allocator)).?;
            defer t.allocator.free(bytes);
            try c.refresh(io, true, Fake.good);
            var buf: [40]u8 = undefined;
            try t.expectEqualStrings(try std.fmt.bufPrint(&buf, "{s}/{s}", .{ view.slug(), window.slug() }), bytes);
        }
    }
}

test "shared board coalesces cold readers and serves the previous generation while rebuilding" {
    const Fixture = struct {
        var calls: std.atomic.Value(u32) = .init(0);
        var entered: Io.Event = .unset;
        var release: Io.Event = .unset;
        var io: Io = undefined;

        fn produce() !Generation {
            const n = calls.fetchAdd(1, .monotonic);
            entered.set(io);
            release.waitUncancelable(io);
            const value: []const u8 = if (n == 0) "first" else "second";
            return .{ .bodies = @splat(@splat(value)) };
        }

        fn load(c: *Cache, force: bool) void {
            c.refresh(io, force, produce) catch unreachable;
        }
    };
    const t = std.testing;
    var threaded = Io.Threaded.init(t.allocator, .{});
    defer threaded.deinit();
    Fixture.io = threaded.io();
    var c: Cache = .{};
    defer if (c.current) |*g| g.deinit();
    {
        const first = try std.Thread.spawn(.{}, Fixture.load, .{ &c, false });
        defer first.join();
        Fixture.entered.waitUncancelable(Fixture.io);
        const second = std.Thread.spawn(.{}, Fixture.load, .{ &c, false }) catch |err| {
            Fixture.release.set(Fixture.io);
            return err;
        };
        Fixture.release.set(Fixture.io);
        second.join();
    }
    try t.expectEqual(@as(u32, 1), Fixture.calls.load(.monotonic));
    Fixture.entered = .unset;
    Fixture.release = .unset;
    {
        const thread = try std.Thread.spawn(.{}, Fixture.load, .{ &c, true });
        defer thread.join();
        defer Fixture.release.set(Fixture.io);
        Fixture.entered.waitUncancelable(Fixture.io);
        const body = (try c.snapshot(Fixture.io, .readers, .quarter, t.allocator)).?;
        defer t.allocator.free(body);
        try t.expectEqualStrings("first", body);
    }
    const body = (try c.snapshot(Fixture.io, .posts, .month, t.allocator)).?;
    defer t.allocator.free(body);
    try t.expectEqualStrings("second", body);
}
