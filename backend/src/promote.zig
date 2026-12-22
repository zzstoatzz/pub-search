//! Promote watcher: adopt verified snapshots from R2.
//!
//! Behind ENABLE_SNAPSHOT_PROMOTE (absent = inert). Polls the channel's
//! latest pointer, and when a new build appears: downloads to a `.part`
//! file on the volume, verifies EVERYTHING the manifest claims (size,
//! sha256, doc count) plus semantic
//! sentinels the manifest can't claim (no banned DIDs, no bridgy rows,
//! FTS answers, platforms present), stages it as `local.db.new` +
//! manifest sidecar, and adopts it IN-PROCESS: db.swapLocalDb opens a
//! fresh instance (whose openAt runs the same LocalDb.adoptPending rename
//! the boot path uses) and swaps the serving pointer with no restart.
//! Deploy boots still adopt any staged .new via adoptPending, and a
//! failed swap falls back to exit(0)+restart. The previous snapshot is
//! kept as `local.db.prev` for one-command rollback.
//!
//! Staging shares a ~16MB/s volume and a 1GB page cache with live search,
//! so the download (downloadBwlimit) and the sha256 read (verifyBytesPerSec)
//! are paced to a fraction of the volume, and the candidate's pages are
//! dropped as it goes (CacheShedder, sha256FilePaced).
//!
//! Promotion REJECTS, it never best-effort attaches: any gate failure
//! deletes the .part and logs; serving continues on the current snapshot.
//!
//! Channel discipline (Codex review, 2026-06-11): the watcher is pinned to
//! PROMOTE_CHANNEL (default staging) and refuses a manifest whose channel
//! field disagrees — a staging build can never be adopted by a prod
//! watcher, even if someone uploads it to the wrong key.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zqlite = @import("zqlite");
const logfire = @import("logfire");
const r2 = @import("r2.zig");
const policy = @import("policy.zig");
const db = @import("db.zig");
const LocalDb = @import("db/LocalDb.zig");

pub const MANIFEST_VERSION = 1;

pub const Manifest = struct {
    manifest_version: u32,
    schema_version: u32 = 0, // 0 = legacy manifest from before the field existed
    build_id: []const u8,
    channel: []const u8,
    snapshot_key: []const u8,
    byte_size: u64,
    sha256: []const u8,
    source_watermark: []const u8 = "",
    doc_count: u64 = 0,
    pub_count: u64 = 0,
    tag_count: u64 = 0,
    rec_count: u64 = 0,
    created_at: i64 = 0,
    builder_version: []const u8 = "dev",
};

fn getenv(name: [*:0]const u8) ?[]const u8 {
    return if (std.c.getenv(name)) |v| std.mem.span(v) else null;
}

pub fn enabled() bool {
    return std.c.getenv("ENABLE_SNAPSHOT_PROMOTE") != null;
}

pub fn channelName() []const u8 {
    return getenv("PROMOTE_CHANNEL") orelse "staging";
}

pub fn latestKeyForChannel(channel: []const u8) []const u8 {
    return if (std.mem.eql(u8, channel, "prod")) "latest.json" else "latest.staging.json";
}

fn pollIntervalSecs() u64 {
    const raw = getenv("PROMOTE_POLL_SECS") orelse return 300;
    return std.fmt.parseInt(u64, raw, 10) catch 300;
}

/// Spawn the watcher thread if the flag is set. Call from initServices once
/// the local db is open (the watcher compares against the live manifest).
pub fn start(allocator: Allocator, io: Io) void {
    if (!enabled()) return;
    const thread = std.Thread.spawn(.{}, watchLoop, .{ allocator, io }) catch |err| {
        logfire.err("promote: failed to spawn watcher: {}", .{err});
        return;
    };
    thread.detach();
    logfire.info("promote: watcher started (channel={s}, poll={d}s)", .{ channelName(), pollIntervalSecs() });
}

fn watchLoop(allocator: Allocator, io: Io) void {
    const interval = pollIntervalSecs();
    while (true) {
        // sleep FIRST: at boot we just (possibly) adopted; no point
        // re-checking R2 before the world has moved
        io.sleep(Io.Duration.fromSeconds(@intCast(interval)), .awake) catch return;
        checkOnce(allocator, io) catch |err| {
            logfire.warn("promote: check failed: {s} (will retry)", .{@errorName(err)});
        };
    }
}

fn localDbPath() []const u8 {
    return getenv("LOCAL_DB_PATH") orelse "/data/local.db";
}

fn readFileAlloc(allocator: Allocator, io: Io, path: []const u8, max: usize) ![]u8 {
    const file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [16 * 1024]u8 = undefined;
    while (out.items.len < max) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

fn writeFile(io: Io, path: []const u8, content: []const u8) !void {
    const file = try Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer file.close(io);
    var wbuf: [4096]u8 = undefined;
    var fw = Io.File.Writer.init(file, io, &wbuf);
    try fw.interface.writeAll(content);
    try fw.interface.flush();
}

fn unlinkZ(allocator: Allocator, path: []const u8) void {
    const z = std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0) catch return;
    defer allocator.free(z);
    _ = std.c.unlink(z.ptr);
}

/// Sidecar manifest fields the watcher compares against (copied out so the
/// parse can be freed). Zero-valued when the sidecar is absent/unparseable.
const SidecarInfo = struct {
    build_id_buf: [64]u8 = undefined,
    build_id_len: usize = 0,
    doc_count: u64 = 0,
    schema_version: u32 = 0,

    fn buildId(self: *const SidecarInfo) []const u8 {
        return self.build_id_buf[0..self.build_id_len];
    }
};

fn readSidecar(allocator: Allocator, io: Io, path: []const u8) SidecarInfo {
    var info = SidecarInfo{};
    const bytes = readFileAlloc(allocator, io, path, 64 * 1024) catch return info;
    defer allocator.free(bytes);
    const parsed = std.json.parseFromSlice(Manifest, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return info;
    defer parsed.deinit();
    const id = parsed.value.build_id;
    if (id.len <= info.build_id_buf.len) {
        @memcpy(info.build_id_buf[0..id.len], id);
        info.build_id_len = id.len;
    }
    info.doc_count = parsed.value.doc_count;
    info.schema_version = parsed.value.schema_version;
    return info;
}

/// Shrink floor: refuse a candidate whose doc_count is less than half the
/// currently-served build's. Every gate downstream checks the snapshot
/// against ITS OWN manifest — internally consistent but drastically smaller
/// (stale pointer, wrong-channel copy, a builder bug the build-side gates
/// missed) would still pass. Legitimate mass shrinks (a ban-wave purge) set
/// PROMOTE_ALLOW_SHRINK=1 for one adoption. (typeahead's "stale-but-correct
/// over fresh-but-suspect" count floor, docs/scale-300k-plan.md §4.)
fn passesShrinkFloor(candidate_docs: u64, live_docs: u64) bool {
    if (live_docs == 0) return true; // nothing served yet / legacy sidecar
    if (std.c.getenv("PROMOTE_ALLOW_SHRINK") != null) return true;
    return candidate_docs >= live_docs / 2;
}

/// Adoption window: PROMOTE_ADOPT_UTC_HOURS ("8" or "8,9") restricts adoption
/// of NEW builds to those UTC hours. Every adoption starts serving from a file
/// with zero warm pages — on the 1GB app machine that meant a 10s+ cold
/// common-word search after every 2h build (2026-08-16). The overlay carries
/// live freshness between adoptions, so once a day off-peak is enough. Unset
/// or empty = adopt on discovery (dev, boot, and pre-window behavior).
fn adoptWindowOpen(hour_utc: u64) bool {
    return hoursListContains(getenv("PROMOTE_ADOPT_UTC_HOURS"), hour_utc);
}

pub fn hoursListContains(raw_opt: ?[]const u8, hour_utc: u64) bool {
    const raw = raw_opt orelse return true;
    if (raw.len == 0) return true;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |tok| {
        const h = std.fmt.parseInt(u64, std.mem.trim(u8, tok, " "), 10) catch continue;
        if (h == hour_utc) return true;
    }
    return false;
}

/// Room the volume keeps beyond the snapshot itself: the read-only verify
/// writes -wal/-shm beside the .part, and the overlay and cursor keep
/// writing to the same filesystem during the download.
const DISK_HEADROOM_BYTES: u64 = 64 << 20;

fn fitsOnDisk(byte_size: u64, free_bytes: u64) bool {
    return free_bytes >= byte_size +| DISK_HEADROOM_BYTES;
}

// std has no statvfs binding; the trailing pad absorbs any libc fields
// this declaration does not name.
const Statvfs = switch (builtin.os.tag) {
    .linux => extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: c_ulong,
        bfree: c_ulong,
        bavail: c_ulong,
        files: c_ulong,
        ffree: c_ulong,
        favail: c_ulong,
        fsid: c_ulong,
        flag: c_ulong,
        namemax: c_ulong,
        pad: [128]u8,
    },
    .macos => extern struct {
        bsize: c_ulong,
        frsize: c_ulong,
        blocks: c_uint,
        bfree: c_uint,
        bavail: c_uint,
        files: c_uint,
        ffree: c_uint,
        favail: c_uint,
        fsid: c_ulong,
        flag: c_ulong,
        namemax: c_ulong,
        pad: [128]u8,
    },
    else => void,
};

extern "c" fn statvfs(path: [*:0]const u8, buf: *Statvfs) c_int;

/// Bytes an unprivileged writer can still use on the filesystem holding
/// `path`; null when the platform or the call cannot say.
fn freeBytes(path: [*:0]const u8) ?u64 {
    if (Statvfs == void) return null;
    var st = std.mem.zeroes(Statvfs);
    if (statvfs(path, &st) != 0) return null;
    return @as(u64, st.bavail) *| @as(u64, st.frsize);
}

fn currentUtcHour(io: Io) u64 {
    const secs: u64 = @intCast(@divFloor(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
    return (secs / 3600) % 24;
}

fn checkOnce(allocator: Allocator, io: Io) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cfg = try r2.configure(arena, io);
    const channel = channelName();
    const latest_key = latestKeyForChannel(channel);

    // 1. fetch the pointer (tiny — safe to re-pull every poll)
    const latest_path = "/tmp/promote-latest.json";
    try r2.download(arena, io, cfg, latest_key, latest_path);
    const manifest_bytes = try readFileAlloc(arena, io, latest_path, 64 * 1024);

    const parsed = std.json.parseFromSlice(Manifest, arena, manifest_bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| {
        logfire.warn("promote: latest manifest unparseable: {}", .{err});
        return error.BadManifest;
    };
    const m = parsed.value;

    // 2. gates that need no download
    if (m.manifest_version != MANIFEST_VERSION) {
        logfire.warn("promote: unsupported manifest_version {d}", .{m.manifest_version});
        return error.UnsupportedManifestVersion;
    }
    if (!std.mem.eql(u8, m.channel, channel)) {
        logfire.warn("promote: channel mismatch: manifest={s} watcher={s} — refusing", .{ m.channel, channel });
        return error.ChannelMismatch;
    }
    // schema compatibility: a snapshot from an out-of-date builder image must
    // stall freshness, never break serving. 0 = legacy manifest (pre-field),
    // accepted with a warning until those age out of the channel.
    if (m.schema_version != 0 and m.schema_version != LocalDb.SCHEMA_VERSION) {
        logfire.warn("promote: schema mismatch: manifest v{d}, serving v{d} — refusing (recreate the builder machine)", .{ m.schema_version, LocalDb.SCHEMA_VERSION });
        return error.SchemaMismatch;
    }
    if (m.schema_version == 0) {
        logfire.warn("promote: legacy manifest without schema_version — accepting (build {s})", .{m.build_id});
    }

    // 3. already current or already staged?
    const live = localDbPath();
    const live_sidecar = try std.fmt.allocPrint(arena, "{s}.manifest.json", .{live});
    const staged_sidecar = try std.fmt.allocPrint(arena, "{s}.new.manifest.json", .{live});
    const live_info = readSidecar(arena, io, live_sidecar);
    if (std.mem.eql(u8, live_info.buildId(), m.build_id)) return;
    const staged_info = readSidecar(arena, io, staged_sidecar);
    if (std.mem.eql(u8, staged_info.buildId(), m.build_id)) {
        logfire.info("promote: build {s} already staged, awaiting restart", .{m.build_id});
        return;
    }

    if (!passesShrinkFloor(m.doc_count, live_info.doc_count)) {
        logfire.err("promote: GATE FAIL shrink floor: candidate {s} has {d} docs, serving {d} — refusing (set PROMOTE_ALLOW_SHRINK=1 if intentional)", .{ m.build_id, m.doc_count, live_info.doc_count });
        return error.ShrinkFloorGate;
    }

    // a schema upgrade never waits for the window: the freshly deployed
    // binary refuses old-schema builds, so until this adoption lands the
    // serving snapshot is a schema behind the code it runs under
    const schema_upgrade = live_info.schema_version != LocalDb.SCHEMA_VERSION;
    if (!schema_upgrade and !adoptWindowOpen(currentUtcHour(io))) {
        logfire.info("promote: build {s} available; holding for the PROMOTE_ADOPT_UTC_HOURS window", .{m.build_id});
        return;
    }

    logfire.info("promote: new build {s} on {s} channel ({d} docs, watermark {s})", .{
        m.build_id, channel, m.doc_count, m.source_watermark,
    });

    // 4. download to .part on the volume (same filesystem as live — the
    //    final rename must be atomic)
    const part_path = try std.fmt.allocPrint(arena, "{s}.part", .{live});
    unlinkZ(arena, part_path); // stale partials from prior failed attempts

    // the volume holds live + .prev + .part at peak; a download that cannot
    // fit fails inside rclone, whose stderr never reaches logfire
    const volume_dir = try std.fmt.allocPrintSentinel(arena, "{s}", .{std.fs.path.dirname(live) orelse "."}, 0);
    if (freeBytes(volume_dir.ptr)) |free| {
        if (!fitsOnDisk(m.byte_size, free)) {
            logfire.err("promote: GATE FAIL disk space: build {s} needs {d}MB plus {d}MB headroom in {s}, {d}MB free — extend the volume", .{
                m.build_id, m.byte_size >> 20, DISK_HEADROOM_BYTES >> 20, volume_dir, free >> 20,
            });
            return error.DiskSpaceGate;
        }
    } else {
        logfire.warn("promote: free space in {s} unreadable — downloading without the disk gate", .{volume_dir});
    }

    // staging is paced so it never saturates the volume (~16MB/s on the app
    // machine) and keeps the candidate out of the page cache, so serving keeps
    // both its IO and its working set: see CacheShedder and sha256FilePaced
    const part_z = try std.fmt.allocPrintSentinel(arena, "{s}", .{part_path}, 0);
    const download_started_ms = nowMs(io);
    {
        var shedder: CacheShedder = .{ .io = io, .path_z = part_z };
        shedder.start();
        defer shedder.finish();
        try r2.downloadPaced(arena, io, cfg, m.snapshot_key, part_path, downloadBwlimit());
    }
    errdefer unlinkZ(arena, part_path);
    const download_ms = nowMs(io) - download_started_ms;

    // 5. verify bytes: exact size + sha256 against the manifest
    var sha_hex: [64]u8 = undefined;
    const sha_started_ms = nowMs(io);
    const actual_size = try sha256FilePaced(io, part_path, &sha_hex, verifyBytesPerSec());
    const sha_ms = nowMs(io) - sha_started_ms;
    if (actual_size != m.byte_size) {
        logfire.err("promote: GATE FAIL size: got {d}, manifest says {d}", .{ actual_size, m.byte_size });
        return error.SizeGate;
    }
    if (!std.mem.eql(u8, &sha_hex, m.sha256)) {
        logfire.err("promote: GATE FAIL sha256: got {s}, manifest says {s}", .{ &sha_hex, m.sha256 });
        return error.Sha256Gate;
    }

    // 6. verify contents: open read-only, run the semantic sentinels. No
    //    shedding while they run (they revisit index pages), one drop after.
    const verify_started_ms = nowMs(io);
    try verifySnapshot(arena, part_path, m);
    dropFileCache(part_z.ptr);
    const verify_ms = nowMs(io) - verify_started_ms;
    logfire.info("promote: staged phases download={d}ms sha256={d}ms verify={d}ms ({d}MB)", .{
        download_ms, sha_ms, verify_ms, actual_size >> 20,
    });

    // 7. stage atomically: sidecar first, then the rename that makes it real
    try writeFile(io, staged_sidecar, manifest_bytes);
    {
        const new_z = try std.fmt.allocPrintSentinel(arena, "{s}.new", .{live}, 0);
        if (std.c.rename(part_z.ptr, new_z.ptr) != 0) return error.StageRenameFailed;
    }
    // the read-only verify left .part-wal/-shm behind; the .part is renamed
    // away, so they're pure litter
    inline for (.{ "-wal", "-shm" }) |suffix| {
        const aux = try std.fmt.allocPrint(arena, "{s}{s}", .{ part_path, suffix });
        unlinkZ(arena, aux);
    }

    // 8. adopt in-process: open a fresh LocalDb (its openAt runs the same
    //    adoptPending rename the boot path uses), swap the serving pointer,
    //    and let the displaced instance drain. Serving never stops — the
    //    scheduled exit(0) reboot was a ~25s outage plus minutes of
    //    staging-contention brownout, every 2 hours (2026-08-05).
    //    Fallback: if the swap fails the staged .new is intact, so the old
    //    restart path still adopts it correctly.
    logfire.info("promote: staged build {s}; hot-swapping replica", .{m.build_id});
    const fresh = db.openStagedLocalDb(io) catch |err| {
        logfire.err("promote: hot swap failed ({s}); exiting to adopt via boot path", .{@errorName(err)});
        std.process.exit(0);
    };
    // warm BEFORE the pointer swap: the displaced instance keeps serving off
    // its own file handle meanwhile, so the first search on the new file
    // already finds its index pages in RAM — a cold common-word FTS query
    // reads thousands of scattered pages from the volume (measured 14s vs
    // 0.2s warm, 2026-08-16)
    warmHotSet(io, live);
    db.publishLocalDb(fresh);
    logfire.info("promote: adopted build {s} in-process", .{m.build_id});

    // cache hygiene: the rollback copy (.prev) must not compete with the
    // serving file for page cache. only after the swap — until then it was
    // the serving file.
    dropPrevFromCache(arena, io, live);

    // adopt-then-compact (crash-safe order): everything at or below the new
    // snapshot's watermark is now baked into the serving file, so the overlay
    // can drop it. A crash before this leaves shadowed-but-correct overlay
    // rows; the next adoption prunes them.
    if (db.getOverlay()) |o| {
        o.compact(m.source_watermark) catch |err| {
            logfire.warn("promote: overlay compact failed ({s}) — stale rows shadow until next adoption", .{@errorName(err)});
        };
        const s = o.stats();
        logfire.info("promote: overlay compacted to watermark {s}; {d} rows remain", .{ m.source_watermark, s.rows });
    }
}

/// Boot-time warm of the live replica, in a background thread so readiness
/// isn't delayed. Same rationale as the post-adoption warmHotSet call.
pub fn startBootWarm(io: Io) void {
    const thread = std.Thread.spawn(.{}, warmHotSet, .{ io, localDbPath() }) catch return;
    thread.detach();
}

/// Evict the rollback copy from the page cache. Best-effort and linux-only:
/// the file stays on disk for `mv .prev .new` rollback, it just stops
/// squatting on RAM the serving snapshot needs.
fn dropPrevFromCache(arena: Allocator, io: Io, live: []const u8) void {
    if (builtin.os.tag != .linux) return;
    const prev_path = std.fmt.allocPrint(arena, "{s}.prev", .{live}) catch return;
    const file = Io.Dir.openFileAbsolute(io, prev_path, .{}) catch return;
    defer file.close(io);
    _ = std.os.linux.fadvise(file.handle, 0, 0, std.os.linux.POSIX_FADV.DONTNEED);
}

const SYNC_FILE_RANGE_WAIT_BEFORE = 1;
const SYNC_FILE_RANGE_WRITE = 2;
const SYNC_FILE_RANGE_WAIT_AFTER = 4;

/// Drop a file's clean pages from the page cache and start async writeback of
/// its dirty ones (they drop on a later call, once written). Never a blocking
/// flush: an fdatasync every second turned the download's writes into a sync
/// writeback storm that starved search reads (test swap, 2026-12-04 09:46Z).
fn dropFileCache(path_z: [*:0]const u8) void {
    dropFileCacheFlags(path_z, SYNC_FILE_RANGE_WRITE);
}

fn dropFileCacheFlags(path_z: [*:0]const u8, sync_flags: usize) void {
    if (builtin.os.tag != .linux) return;
    const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    syncFileRange(fd, sync_flags);
    _ = std.os.linux.fadvise(fd, 0, 0, std.os.linux.POSIX_FADV.DONTNEED);
}

fn syncFileRange(fd: std.c.fd_t, flags: usize) void {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) return;
    _ = std.os.linux.syscall4(.sync_file_range, @as(usize, @bitCast(@as(isize, fd))), 0, 0, flags);
}

/// rclone's writes would otherwise park the whole candidate (bigger than the
/// 1GB app machine's RAM) in the page cache, evicting every page the serving
/// snapshot's searches need (08:00Z adoption, 2026-12-04: keyword search
/// 20-140s while staging ran). The candidate needs no cache residency until
/// it is adopted, so while the download runs this starts writeback and drops
/// its pages every second. It runs for the download only: the sha256 pass
/// drops its own pages inline, and shedding under the SQLite verify made it
/// re-read the file five times over (7.9GB for a 1.5GB file, 2026-12-04).
const CacheShedder = struct {
    io: Io,
    path_z: [:0]const u8,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    const TICK_MS = 1000;

    fn start(self: *CacheShedder) void {
        if (builtin.os.tag != .linux) return;
        self.thread = std.Thread.spawn(.{}, loop, .{self}) catch null;
    }

    /// Idempotent: stops the thread (if running) and makes a final pass.
    fn finish(self: *CacheShedder) void {
        self.stop.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
            // the ticks already started writeback of nearly everything, so
            // waiting for the remainder here is short; then nothing is dirty
            // and the drop takes every page
            dropFileCacheFlags(self.path_z.ptr, SYNC_FILE_RANGE_WAIT_BEFORE | SYNC_FILE_RANGE_WRITE | SYNC_FILE_RANGE_WAIT_AFTER);
        }
    }

    fn loop(self: *CacheShedder) void {
        while (!self.stop.load(.acquire)) {
            dropFileCache(self.path_z.ptr);
            self.io.sleep(Io.Duration.fromMilliseconds(TICK_MS), .awake) catch return;
        }
    }
};

/// What a search touches on the snapshot: the FTS index b-trees (term
/// index, segment data, per-doc sizes for bm25) and the small publications
/// side. `documents` rows themselves are read only for the handful of hits
/// a query returns. Order is cheapest-and-hottest first, so a budget cut
/// lands on the tail of documents_fts_data.
const HOT_SET = [_][]const u8{
    "SELECT uri, base_path FROM publications",
    "SELECT block FROM publications_fts_data",
    "SELECT term FROM publications_fts_idx",
    "SELECT c0, c1, c2, c3 FROM publications_fts_content",
    "SELECT term FROM documents_fts_idx",
    "SELECT sz FROM documents_fts_docsize",
    "SELECT block FROM documents_fts_data",
};

/// Warm budget: the snapshot (~1.4GB) is bigger than the app machine's page
/// cache (~500MB free), so reading the whole file — the old warm — just
/// evicted its own first half and anything search had hot. Read only the
/// hot set, capped so the warm never pushes out what it just loaded.
fn warmBudgetBytes() u64 {
    const mb = std.fmt.parseInt(u64, getenv("PROMOTE_WARM_MB") orelse "", 10) catch 320;
    return mb << 20;
}

/// Pull the snapshot's search hot set into the page cache through SQLite, so
/// exactly the b-tree pages search walks get loaded (fetching each column
/// value forces its overflow pages too). Best-effort: a missing table (older
/// snapshot) is skipped, not fatal.
fn warmHotSet(io: Io, path: []const u8) void {
    const started_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    var path_buf: [256]u8 = undefined;
    const path_z = std.mem.printSentinel(&path_buf, "{s}", .{path}, 0) catch return;
    const conn = zqlite.open(path_z.ptr, zqlite.OpenFlags.ReadOnly) catch return;
    defer conn.close();

    const budget = warmBudgetBytes();
    var total: u64 = 0;
    inline for (HOT_SET) |sql| {
        if (total < budget) warmQuery(conn, sql, &total, budget);
    }
    const elapsed_ms = @divFloor(Io.Timestamp.now(io, .awake).nanoseconds - started_ns, std.time.ns_per_ms);
    logfire.info("promote: warmed {d}MB of search index pages in {d}ms (budget {d}MB)", .{ total >> 20, elapsed_ms, budget >> 20 });
}

fn warmQuery(conn: zqlite.Conn, comptime sql: []const u8, total: *u64, budget: u64) void {
    var rows = conn.rows(sql, .{}) catch return; // table absent in this snapshot
    defer rows.deinit();
    while (rows.next()) |row| {
        inline for (0..comptime columnCount(sql)) |i| total.* += row.blob(i).len;
        if (total.* >= budget) return;
    }
}

fn columnCount(comptime sql: []const u8) usize {
    const from = std.mem.indexOf(u8, sql, " FROM ").?;
    return std.mem.count(u8, sql[0..from], ",") + 1;
}

/// Cap for the snapshot pull (rclone --bwlimit units). The app machine's
/// volume tops out around 16MB/s, so the default keeps the download's writes
/// to about a quarter of it (~6 min for 1.5GB) and search keeps the rest.
fn downloadBwlimit() []const u8 {
    return getenv("PROMOTE_BWLIMIT") orelse "4M";
}

/// Read rate for the staging sha256 pass, in MB/s (PROMOTE_VERIFY_MBPS).
/// Same budget reasoning as downloadBwlimit.
fn verifyBytesPerSec() u64 {
    const mbps = std.fmt.parseInt(u64, getenv("PROMOTE_VERIFY_MBPS") orelse "", 10) catch 6;
    return @max(mbps, 1) << 20;
}

fn nowMs(io: Io) i64 {
    return @intCast(@divFloor(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

/// Semantic sentinels on the downloaded snapshot. The manifest is the
/// builder's claim; these gates (banned/bridgy zero, platforms present, FTS
/// answers) catch what byte equality can't: a faithfully-delivered bad build.
/// Page-structure integrity is not rechecked here: the builder runs PRAGMA
/// quick_check on the final file and then hashes those exact bytes, so a
/// matching sha256 already proves this file is the one that passed. Running
/// it again read the whole candidate on a volume search shares.
fn verifySnapshot(arena: Allocator, path: []const u8, m: Manifest) !void {
    const path_z = try std.fmt.allocPrintSentinel(arena, "{s}", .{path}, 0);
    const conn = zqlite.open(path_z.ptr, zqlite.OpenFlags.ReadOnly) catch return error.OpenGate;
    defer conn.close();

    // doc count must match the manifest exactly — the build is pinned to its
    // watermark, so there is no race to tolerate here
    {
        const row = conn.row("SELECT COUNT(*) FROM documents", .{}) catch return error.CountGate;
        if (row) |r| {
            defer r.deinit();
            const got: u64 = @intCast(r.int(0));
            if (got != m.doc_count) {
                logfire.err("promote: GATE FAIL doc count: snapshot has {d}, manifest says {d}", .{ got, m.doc_count });
                return error.CountGate;
            }
        } else return error.CountGate;
    }

    // recommends count must match when the manifest claims one (v2+ builds;
    // 0 = pre-recommends manifest, nothing to check)
    if (m.rec_count > 0) {
        const row = conn.row("SELECT COUNT(*) FROM recommends", .{}) catch return error.CountGate;
        if (row) |r| {
            defer r.deinit();
            const got: u64 = @intCast(r.int(0));
            if (got != m.rec_count) {
                logfire.err("promote: GATE FAIL rec count: snapshot has {d}, manifest says {d}", .{ got, m.rec_count });
                return error.CountGate;
            }
        } else return error.CountGate;
    }

    // policy: zero banned-DID rows, zero bridgy rows — a snapshot that
    // resurrects either is rejected no matter how valid its bytes are
    inline for (policy.BANNED_DIDS) |banned| {
        const row = conn.row("SELECT COUNT(*) FROM documents WHERE did = ?", .{banned}) catch return error.PolicyGate;
        if (row) |r| {
            defer r.deinit();
            if (r.int(0) != 0) {
                logfire.err("promote: GATE FAIL banned DID present: {s} ({d} rows)", .{ banned, r.int(0) });
                return error.PolicyGate;
            }
        } else return error.PolicyGate;
    }
    {
        const row = conn.row("SELECT COUNT(*) FROM documents WHERE COALESCE(is_bridgyfed, 0) IN (1, '1')", .{}) catch return error.PolicyGate;
        if (row) |r| {
            defer r.deinit();
            if (r.int(0) != 0) {
                logfire.err("promote: GATE FAIL bridgy rows present: {d}", .{r.int(0)});
                return error.PolicyGate;
            }
        } else return error.PolicyGate;
    }

    // semantic sentinels: FTS answers a real query, and the corpus spans the
    // platforms we index (an FTS table that is non-empty but missing whole
    // platforms is a bad build, not a valid snapshot)
    {
        const row = conn.row("SELECT COUNT(*) FROM documents_fts WHERE documents_fts MATCH 'leaflet'", .{}) catch return error.FtsGate;
        if (row) |r| {
            defer r.deinit();
            if (r.int(0) == 0) {
                logfire.err("promote: GATE FAIL fts sentinel returned 0 rows", .{});
                return error.FtsGate;
            }
        } else return error.FtsGate;
    }
    inline for (.{ "leaflet", "whitewind" }) |platform| {
        const row = conn.row("SELECT COUNT(*) FROM documents WHERE platform = ?", .{platform}) catch return error.PlatformGate;
        if (row) |r| {
            defer r.deinit();
            if (r.int(0) == 0) {
                logfire.err("promote: GATE FAIL platform {s} has 0 docs", .{platform});
                return error.PlatformGate;
            }
        } else return error.PlatformGate;
    }

    // the snapshot must carry its sync watermark so incremental tooling
    // (and the future overlay) knows where it stands
    {
        const row = conn.row("SELECT value FROM sync_meta WHERE key = 'last_sync'", .{}) catch return error.MetaGate;
        if (row) |r| {
            defer r.deinit();
            if (r.text(0).len == 0) return error.MetaGate;
        } else return error.MetaGate;
    }
}

/// Streaming sha256; returns byte count, writes lowercase hex into out_hex.
pub fn sha256File(io: Io, path: []const u8, out_hex: *[64]u8) !u64 {
    return sha256FilePaced(io, path, out_hex, 0);
}

/// sha256File, read at no more than `bytes_per_sec` (0 = unpaced), dropping
/// each chunk from the page cache right after hashing it so the candidate
/// never displaces the serving snapshot's pages.
pub fn sha256FilePaced(io: Io, path: []const u8, out_hex: *[64]u8, bytes_per_sec: u64) !u64 {
    const file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var total: u64 = 0;
    var buf: [256 * 1024]u8 = undefined;
    const started_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        hasher.update(buf[0..n]);
        if (builtin.os.tag == .linux) {
            _ = std.os.linux.fadvise(file.handle, @intCast(total), @intCast(n), std.os.linux.POSIX_FADV.DONTNEED);
        }
        total += n;
        if (bytes_per_sec > 0) {
            const due_ns: i96 = @intCast(@divFloor(@as(u128, total) * std.time.ns_per_s, bytes_per_sec));
            const ahead_ns = due_ns - (Io.Timestamp.now(io, .awake).nanoseconds - started_ns);
            if (ahead_ns > 0) io.sleep(Io.Duration.fromNanoseconds(ahead_ns), .awake) catch {};
        }
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    @memcpy(out_hex, &hex);
    return total;
}

test "hot set column counts" {
    try std.testing.expectEqual(@as(usize, 2), columnCount(HOT_SET[0]));
    try std.testing.expectEqual(@as(usize, 4), columnCount(HOT_SET[3]));
    try std.testing.expectEqual(@as(usize, 1), columnCount(HOT_SET[6]));
}

fn testDbPath(buf: *[96]u8, comptime name: []const u8) [:0]const u8 {
    return std.mem.printSentinel(buf, "/tmp/" ++ name ++ "-{d}.db", .{std.c.getpid()}, 0) catch unreachable;
}
test "warm hot set reads fts shadow tables and tolerates missing ones" {
    var path_buf: [96]u8 = undefined;
    const path = testDbPath(&path_buf, "promote-warm-test");
    _ = std.c.unlink(path);
    defer _ = std.c.unlink(path);
    {
        const c = try zqlite.open(path, zqlite.OpenFlags.Create | zqlite.OpenFlags.ReadWrite);
        defer c.close();
        try c.exec("CREATE TABLE documents (uri TEXT, title TEXT, content TEXT)", .{});
        try c.exec("CREATE VIRTUAL TABLE documents_fts USING fts5(uri UNINDEXED, title, content, content='documents', content_rowid='rowid')", .{});
        try c.exec("INSERT INTO documents VALUES ('at://a', 'hello', 'world of gardens')", .{});
        try c.exec("INSERT INTO documents_fts (rowid, uri, title, content) SELECT rowid, uri, title, content FROM documents", .{});
        // no publications tables: the warm must skip them, not stop
    }
    warmHotSet(std.testing.io, path);
}

test "shrink floor: refuses <50% of serving count, tolerates growth and empty live" {
    try std.testing.expect(passesShrinkFloor(60_000, 60_000)); // steady
    try std.testing.expect(passesShrinkFloor(300_000, 60_000)); // influx growth
    try std.testing.expect(passesShrinkFloor(30_000, 60_000)); // exactly half: allowed
    try std.testing.expect(!passesShrinkFloor(29_999, 60_000)); // below half: refused
    try std.testing.expect(!passesShrinkFloor(0, 60_000)); // empty candidate: refused
    try std.testing.expect(passesShrinkFloor(10, 0)); // no live sidecar: allowed
}

test "disk gate: snapshot must fit with headroom to spare" {
    const gb: u64 = 1 << 30;
    try std.testing.expect(fitsOnDisk(gb, 3 * gb));
    try std.testing.expect(fitsOnDisk(gb, gb + DISK_HEADROOM_BYTES));
    try std.testing.expect(!fitsOnDisk(gb, gb + DISK_HEADROOM_BYTES - 1));
    try std.testing.expect(!fitsOnDisk(gb, gb)); // 2026-11-13: 3GB volume, no room for the .part
    try std.testing.expect(!fitsOnDisk(std.math.maxInt(u64), std.math.maxInt(u64) - 1));
}

test "free space reads a plausible figure from the real filesystem" {
    if (Statvfs == void) return error.SkipZigTest;
    const free = freeBytes("/tmp") orelse return error.TestUnexpectedResult;
    try std.testing.expect(free > 1 << 20); // a wrong struct layout reads 0 or garbage
    try std.testing.expect(free < 1 << 50);
    try std.testing.expect(freeBytes("/no/such/dir/anywhere") == null);
}

test "adoption window: unset/empty always open, hours list gates by UTC hour" {
    try std.testing.expect(hoursListContains(null, 0)); // unset: pre-window behavior
    try std.testing.expect(hoursListContains("", 13)); // empty: same
    try std.testing.expect(hoursListContains("8", 8));
    try std.testing.expect(!hoursListContains("8", 9));
    try std.testing.expect(hoursListContains("8, 9", 9)); // spaces tolerated
    try std.testing.expect(!hoursListContains("garbage", 4)); // unparseable tokens skipped
    try std.testing.expect(hoursListContains("garbage,4", 4));
}

test "latestKeyForChannel maps channels to pointer keys" {
    try std.testing.expectEqualStrings("latest.json", latestKeyForChannel("prod"));
    try std.testing.expectEqualStrings("latest.staging.json", latestKeyForChannel("staging"));
    try std.testing.expectEqualStrings("latest.staging.json", latestKeyForChannel("anything-else"));
}

test "manifest parses builder output and ignores unknown fields" {
    const json =
        \\{
        \\  "manifest_version": 1,
        \\  "schema_version": 1,
        \\  "build_id": "b1781159205-d85f",
        \\  "channel": "staging",
        \\  "snapshot_key": "staging/builds/b1781159205-d85f/replica.db",
        \\  "byte_size": 344346624,
        \\  "sha256": "eb62104b653ee7673d592db3d981cd9e6a28f144218b4a3eaddc5e874d5af6e4",
        \\  "source_watermark": "2026-06-11T06:26:20",
        \\  "doc_count": 25394,
        \\  "pub_count": 5731,
        \\  "tag_count": 89026,
        \\  "created_at": 1781159205,
        \\  "builder_version": "dev",
        \\  "some_future_field": true
        \\}
    ;
    const parsed = try std.json.parseFromSlice(Manifest, std.testing.allocator, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("b1781159205-d85f", parsed.value.build_id);
    try std.testing.expectEqual(@as(u64, 344346624), parsed.value.byte_size);
    try std.testing.expectEqualStrings("staging", parsed.value.channel);
}

test "paced sha256 hashes the same bytes as the unpaced pass, at the paced rate" {
    const io = std.testing.io;
    const path = "/tmp/promote-sha-paced-test.bin";
    _ = std.c.unlink(path);
    defer _ = std.c.unlink(path);
    {
        const f = try Io.Dir.createFileAbsolute(io, path, .{});
        defer f.close(io);
        var chunk: [300 * 1024]u8 = undefined;
        for (&chunk, 0..) |*b, i| b.* = @truncate(i *% 31);
        try f.writeStreamingAll(io, &chunk);
        try f.writeStreamingAll(io, &chunk);
    }

    var plain: [64]u8 = undefined;
    const plain_n = try sha256File(io, path, &plain);

    var paced: [64]u8 = undefined;
    const started = nowMs(io);
    const paced_n = try sha256FilePaced(io, path, &paced, 2 << 20);
    const elapsed = nowMs(io) - started;

    try std.testing.expectEqual(@as(u64, 600 * 1024), plain_n);
    try std.testing.expectEqual(plain_n, paced_n);
    try std.testing.expectEqualStrings(&plain, &paced);
    // 600KB at 2MB/s is ~293ms; the pacing must actually hold the rate back
    try std.testing.expect(elapsed >= 250);
}

test "verify rate defaults to 6MB/s" {
    try std.testing.expectEqual(@as(u64, 6 << 20), verifyBytesPerSec());
}
