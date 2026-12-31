// This file is part of the kwatcher project.
//
// Copyright (C) 2025-2026 Borislav Atanasov
//
// This program is free software: you can redistribute it and/or modify it
// under the terms of the GNU General Public License as published by the Free
// Software Foundation, version 3 of the License only.
//
// This program is distributed in the hope that it will be useful, but WITHOUT
// ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
// FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
// more details.
//
// You should have received a copy of the GNU General Public License along
// with this program. If not, see <https://www.gnu.org/licenses/>.

//! The verification records of a spec package (KWSPEC design §13.5):
//! kwspec.verified, in its directory, which `--record` writes. A line is
//!
//!   NAME<TAB>CONTRACT-ID<TAB>PROVIDER-ID<TAB>passed<TAB>YYYY-MM-DD
//!
//! NAME the contract's, its module's path included, and the day the one (UTC)
//! on which the line was new. The lines are sorted by their bytes, and end in
//! LF on every platform; one that ends in CR LF, as a checkout may make it, is
//! read too.
//!
//! `contractId` and `providerId` say what the two identities are. Both take of
//! pkgdfl.lock what DFL does: a CR counts for nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Blake3 = std.crypto.hash.Blake3;
const Io = std.Io;

pub const file_name = "kwspec.verified";
pub const lock_name = "pkgdfl.lock";

/// How what keeps a record from being written is said.
const refused = "harness error: --record: ";

const Hex = [2 * Blake3.digest_length]u8;

fn hexOf(hash: *const Blake3) Hex {
    var digest: [Blake3.digest_length]u8 = undefined;
    hash.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// What `text`, a pkgdfl.lock, has of the packages of a program.
pub const Lock = struct {
    /// Without its CRs.
    text: []const u8,
    /// The package it is of.
    package: []const u8,

    /// Null when `text` is no pkgdfl.lock.
    pub fn read(a: Allocator, text: []const u8) error{OutOfMemory}!?Lock {
        const own = try std.mem.replaceOwned(u8, a, text, "\r", "");
        var lines = std.mem.splitScalar(u8, own, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "(lockfile ")) continue;
            const after = std.mem.cut(u8, line, " :package ") orelse return null;
            return .{ .text = own, .package = std.mem.cutSuffix(u8, after[1], ")") orelse return null };
        }
        return null;
    }

    /// Whether the package this is of has the module `module`: a package's
    /// name is what the names of its modules start with.
    pub fn owns(lock: Lock, module: []const u8) bool {
        return isIn(module, lock.package);
    }

    fn isIn(module: []const u8, package: []const u8) bool {
        const rest = std.mem.cutPrefix(u8, module, package) orelse return false;
        return rest.len == 0 or rest[0] == ':';
    }

    const Package = struct { name: []const u8, hash: []const u8 };

    /// The package that has `module`, with its tree hash; null when the lock
    /// pins none: of one at a path it has no hash, and one that a `:lazy`
    /// dependency brings is not in it. Nor is one of DFL's own packages a pin.
    fn pinned(lock: Lock, module: []const u8) ?Package {
        var lines = std.mem.splitScalar(u8, lock.text, '\n');
        while (lines.next()) |line| {
            const rest = std.mem.cutPrefix(u8, line, "(package ") orelse continue;
            const name = std.mem.cutScalar(u8, rest, ' ') orelse continue;
            if (!isIn(module, name[0]) or std.mem.startsWith(u8, name[1], ":registry builtin ")) continue;
            // The last: `:args`, before it, are strings of any text.
            const start = std.mem.cutLast(u8, name[1], ":hash \"") orelse return null;
            const hash = std.mem.cutScalar(u8, start[1], '"') orelse return null;
            return .{ .name = name[0], .hash = hash[0] };
        }
        return null;
    }
};

/// The identity of a contract: the BLAKE3 hash, in hexadecimal, of the lines
///
///   kwspec contract 1
///   FORM                 the hash of its form
///   TYPES                the hash of the definitions it names
///   PACKAGE TREE-HASH    for each package that pkgdfl.lock pins and that has
///                        one of these, by name
///
/// each with an LF. `types` is what ext/kwspec/identity.zig gives: TYPES, then
/// a line for each module that has one of the definitions.
///
/// TYPES tells when a type of a package at a path changes, of which the lock
/// has no hash, and is that of what the harness was built with: with a lock
/// that was changed since, it makes an identity no consumer has.
pub fn contractId(a: Allocator, lock: Lock, form: []const u8, types: []const u8) error{OutOfMemory}!Hex {
    var modules = std.mem.splitScalar(u8, types, '\n');
    const hash_of_types = modules.first();
    var packages: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer packages.deinit(a);
    var texts: std.heap.ArenaAllocator = .init(a);
    defer texts.deinit();
    while (modules.next()) |module| {
        const package = lock.pinned(module) orelse continue;
        try packages.put(a, try texts.allocator().print("{s} {s}\n", .{ package.name, package.hash }), {});
    }
    std.mem.sort([]const u8, packages.keys(), {}, before);
    var hash: Blake3 = .init(.{});
    for ([_][]const u8{ "kwspec contract 1", form, hash_of_types }) |line| {
        hash.update(line);
        hash.update("\n");
    }
    for (packages.keys()) |line| hash.update(line);
    return hexOf(&hash);
}

/// The identity of a provider: the BLAKE3 hash, in hexadecimal, of the lines
///
///   kwspec provider 1
///   SUT                  the BLAKE3 hash of the SUT's executable
///   PACKAGE              the name of the spec package
///   LOCK                 the BLAKE3 hash of its pkgdfl.lock
///
/// each with an LF.
pub fn providerId(lock: Lock, sut: Hex) Hex {
    var of_lock: Blake3 = .init(.{});
    of_lock.update(lock.text);
    var hash: Blake3 = .init(.{});
    for ([_][]const u8{ "kwspec provider 1", &sut, lock.package, &hexOf(&of_lock) }) |line| {
        hash.update(line);
        hash.update("\n");
    }
    return hexOf(&hash);
}

fn before(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// A contract that a run has verified.
pub const Verified = struct { name: []const u8, id: Hex };

/// A line of the file.
const Record = struct {
    name: []const u8,
    contract: []const u8,
    provider: []const u8,
    day: []const u8,

    fn read(line: []const u8) ?Record {
        var parts = std.mem.splitScalar(u8, line, '\t');
        var fields: [5][]const u8 = undefined;
        for (&fields) |*field| field.* = parts.next() orelse return null;
        if (parts.next() != null or fields[0].len == 0 or !std.mem.eql(u8, fields[3], "passed")) return null;
        for (fields[1..3]) |id| if (id.len != @typeInfo(Hex).array.len or std.mem.findNone(u8, id, "0123456789abcdef") != null) return null;
        const like_day = "0000-00-00";
        if (fields[4].len != like_day.len) return null;
        for (fields[4], like_day) |c, like| {
            if (if (like == '-') c != '-' else !std.ascii.isDigit(c)) return null;
        }
        return .{ .name = fields[0], .contract = fields[1], .provider = fields[2], .day = fields[4] };
    }
};

/// What the file is with the records of `verified` by `provider`, made on
/// `day`, when it was `old`: the same bytes when all are there, or none is.
/// They take the place of what it has of these contracts by this provider; a
/// record that is there already keeps its day. `wrong` is the number of a line
/// that is no record.
pub fn merged(a: Allocator, old: []const u8, verified: []const Verified, provider: *const Hex, day: []const u8, wrong: *usize) error{ OutOfMemory, NotARecord }![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(a);
    var texts: std.heap.ArenaAllocator = .init(a);
    defer texts.deinit();
    const kept = try a.alloc(?[]const u8, verified.len);
    defer a.free(kept);
    @memset(kept, null);
    var changed = false;

    var old_lines = std.mem.splitScalar(u8, old, '\n');
    var number: usize = 1;
    while (old_lines.next()) |ended| : (number += 1) {
        // What follows the last line's end.
        if (ended.len == 0 and old_lines.peek() == null) break;
        const line = std.mem.cutSuffix(u8, ended, "\r") orelse ended;
        const record = Record.read(line) orelse {
            wrong.* = number;
            return error.NotARecord;
        };
        if (std.mem.eql(u8, record.provider, provider)) if (for (verified, 0..) |v, i| {
            if (std.mem.eql(u8, v.name, record.name)) break i;
        } else null) |i| {
            if (std.mem.eql(u8, &verified[i].id, record.contract) and kept[i] == null) {
                kept[i] = record.day;
            } else {
                changed = true;
                continue;
            }
        };
        if (lines.items.len > 0 and !before({}, lines.getLast(), line)) changed = true;
        try lines.append(a, line);
    }
    for (verified, kept) |v, there| if (there == null) {
        changed = true;
        try lines.append(a, try texts.allocator().print("{s}\t{s}\t{s}\tpassed\t{s}", .{ v.name, v.id, provider, day }));
    };
    if (!changed or verified.len == 0) return a.dupe(u8, old);

    std.mem.sort([]const u8, lines.items, {}, before);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (lines.items, 0..) |line, i| {
        if (i > 0 and std.mem.eql(u8, lines.items[i - 1], line)) continue;
        try out.print(a, "{s}\n", .{line});
    }
    return out.toOwnedSlice(a);
}

/// The day of `seconds` since 1970, `YYYY-MM-DD`.
pub fn dayOf(seconds: u64) [10]u8 {
    const year_day = (std.time.epoch.EpochSeconds{ .secs = seconds }).getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    var out: [10]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1 }) catch unreachable;
    return out;
}

/// The contracts of the run that a `verify` held the SUT to, and who the
/// provider is: for one harness.
pub const Records = struct {
    gpa: Allocator,
    tried: std.ArrayList(Tried) = .empty,
    /// Set by `begin`: the lock, and the SUT's hash.
    lock: ?Lock = null,
    provider: Hex = undefined,

    const Tried = struct {
        name: []const u8,
        form: []const u8,
        types: []const u8,
        /// How many of its `verify`s sent their request, and how many of them
        /// had the response of the contract.
        sent: u64 = 0,
        held: u64 = 0,
        /// Whether one did in the spec that runs, and in one that passed.
        now: bool = false,
        passed: bool = false,

        /// A spec that passed held the SUT to it, and no `verify` of it
        /// failed, in a spec that is to fail either.
        fn isVerified(t: *const Tried) bool {
            return t.passed and t.sent == t.held;
        }
    };

    /// A `verify` of the contract `name` sends its request; `held` with what
    /// this returns when the response is the contract's.
    pub fn sending(r: *Records, name: []const u8, form: []const u8, types: []const u8) error{OutOfMemory}!usize {
        const at = for (r.tried.items, 0..) |t, i| {
            if (std.mem.eql(u8, t.name, name)) break i;
        } else new: {
            try r.tried.append(r.gpa, .{ .name = try r.gpa.dupe(u8, name), .form = try r.gpa.dupe(u8, form), .types = try r.gpa.dupe(u8, types) });
            break :new r.tried.items.len - 1;
        };
        r.tried.items[at].sent += 1;
        return at;
    }

    pub fn held(r: *Records, at: usize) void {
        r.tried.items[at].held += 1;
        r.tried.items[at].now = true;
    }

    /// The spec that ran has ended.
    pub fn ended(r: *Records, passed: bool) void {
        for (r.tried.items) |*t| {
            if (t.now and passed) t.passed = true;
            t.now = false;
        }
    }

    /// How many contracts the run has verified.
    pub fn count(r: *const Records) u64 {
        var n: u64 = 0;
        for (r.tried.items) |*t| n += @intFromBool(t.isVerified());
        return n;
    }

    /// Who the provider is, before the first spec runs: `dir` must be the
    /// directory of the package that has `module`. Null, or why no record can
    /// be written, in `a`: a line for the standard error.
    pub fn begin(r: *Records, a: Allocator, io: Io, dir: Io.Dir, sut: []const u8, module: []const u8) error{OutOfMemory}!?[]const u8 {
        const where = "run the harness in the directory of its package";
        const text = dir.readFileAlloc(io, lock_name, r.gpa, .unlimited) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => try a.print(refused ++ lock_name ++ " cannot be read, {t}: " ++ where, .{err}),
        };
        const lock = try Lock.read(r.gpa, text) orelse return refused ++ "the " ++ lock_name ++ " here is none that dfl wrote";
        if (!lock.owns(module)) return try a.print(refused ++ "the " ++ lock_name ++ " here is that of the package {s}, and the suite is in the module {s}: " ++ where, .{ lock.package, module });
        const hash = hashOfFile(io, sut) catch |err| return try a.print("environment: the SUT {s} cannot be read, {t}", .{ sut, err });
        r.provider = providerId(lock, hash);
        r.lock = lock;
        // Now, not after the run, what cannot be added to.
        _, const why = try r.next(a, io, dir);
        return if (why) |said| try a.print(refused ++ "{s}", .{said}) else null;
    }

    /// Write the records of the run, which has passed, to the file in `dir`;
    /// nothing when it has them all. Null, or why they cannot be written, in
    /// `a`, a line too.
    pub fn write(r: *Records, a: Allocator, io: Io, dir: Io.Dir, sut: []const u8) error{OutOfMemory}!?[]const u8 {
        // What ran is what is recorded.
        const same = same: {
            const text = dir.readFileAlloc(io, lock_name, a, .unlimited) catch break :same false;
            const lock = try Lock.read(a, text) orelse break :same false;
            const hash = hashOfFile(io, sut) catch break :same false;
            break :same std.mem.eql(u8, &providerId(lock, hash), &r.provider);
        };
        if (!same) return refused ++ "the SUT or " ++ lock_name ++ " was changed while the specs ran";
        const texts, const why = try r.next(a, io, dir);
        if (why) |said| return try a.print(refused ++ "{s}", .{said});
        if (std.mem.eql(u8, texts.old, texts.new)) return null;
        replace(io, dir, texts.new) catch |err| return try a.print(refused ++ file_name ++ " cannot be written, {t}", .{err});
        return null;
    }

    const Texts = struct { old: []const u8 = "", new: []const u8 = "" };

    /// What the file in `dir` has and is to have, or why it cannot.
    fn next(r: *Records, a: Allocator, io: Io, dir: Io.Dir) error{OutOfMemory}!struct { Texts, ?[]const u8 } {
        const old = dir.readFileAlloc(io, file_name, a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => "",
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .{}, try a.print(file_name ++ " cannot be read, {t}", .{err}) },
        };
        var verified: std.ArrayList(Verified) = .empty;
        for (r.tried.items) |*t| if (t.isVerified()) try verified.append(a, .{ .name = t.name, .id = try contractId(a, r.lock.?, t.form, t.types) });
        const now = std.Io.Timestamp.now(io, .real).toSeconds();
        var line: usize = 0;
        const new = merged(a, old, verified.items, &r.provider, &dayOf(@intCast(@max(now, 0))), &line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotARecord => return .{ .{}, try a.print("line {d} of " ++ file_name ++ " is no record", .{line}) },
        };
        return .{ .{ .old = old, .new = new }, null };
    }
};

/// Of a run that is cut short the file is as it was.
fn replace(io: Io, dir: Io.Dir, text: []const u8) !void {
    var file = try dir.createFileAtomic(io, file_name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

fn hashOfFile(io: Io, path: []const u8) !Hex {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 << 10]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var hash: Blake3 = .init(.{});
    while (true) {
        const some = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return reader.err orelse err,
        };
        hash.update(some);
        reader.interface.toss(some.len);
    }
    return hexOf(&hash);
}

// ---------------------------------------------------------------------------

const testing = std.testing;

const lock_text =
    \\;;; pkgdfl.lock: the packages the package orders-specs depends on.
    \\(lockfile 4 :package orders-specs)
    \\(package orders :registry reg :version "1.1.0" :fetcher (copy "1" "e0") :args ("a :hash \"no\"") :hash "1ad1")
    \\(package orders-other :registry reg :version "1.0.0" :fetcher (copy "1" "e0") :args ("b") :hash "77a2")
    \\(package shared :registry local :path "shared")
    \\(package std:json :registry builtin :version "0.1.0" :hash "ceb3")
    \\(lazy kwspec :registry local :path "../kwspec")
    \\(extension kwspec :package kwspec :module "ext/extension.zig" :api 2 :hash "f580")
    \\
;

fn idOf(text: []const u8, form: []const u8, types: []const u8) !Hex {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    return contractId(arena.allocator(), (try Lock.read(arena.allocator(), text)).?, form, types);
}

fn blake3(text: []const u8) Hex {
    var hash: Blake3 = .init(.{});
    hash.update(text);
    return hexOf(&hash);
}

test "a contract's identity is of its form, of what it names, and of the packages that are pinned" {
    const types = "aa\nshared:types\norders:v1\norders\nstd:json\nordersx";
    const id = try idOf(lock_text, "ff", types);
    try testing.expectEqualStrings(&blake3("kwspec contract 1\nff\naa\norders 1ad1\n"), &id);
    // The order of the modules, and the line ends of the lock, are nothing.
    try testing.expectEqualStrings(&id, &try idOf(lock_text, "ff", "aa\norders\norders:v1"));
    const crlf = try std.mem.replaceOwned(u8, testing.allocator, lock_text, "\n", "\r\n");
    defer testing.allocator.free(crlf);
    try testing.expectEqualStrings(&id, &try idOf(crlf, "ff", types));

    const other = try std.mem.replaceOwned(u8, testing.allocator, lock_text, "77a2", "77a3");
    defer testing.allocator.free(other);
    try testing.expectEqualStrings(&id, &try idOf(other, "ff", types));
    const pin = try std.mem.replaceOwned(u8, testing.allocator, lock_text, "1ad1", "1ad2");
    defer testing.allocator.free(pin);
    for ([_]Hex{ try idOf(pin, "ff", types), try idOf(lock_text, "fe", types), try idOf(lock_text, "ff", "ab\norders"), try idOf(lock_text, "ff", "aa") }) |changed|
        try testing.expect(!std.mem.eql(u8, &id, &changed));
}

test "a provider's identity is of the SUT, of the spec package's name and of its lock" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lock = (try Lock.read(a, lock_text)).?;
    const id = providerId(lock, blake3("sut"));
    try testing.expectEqualStrings(&blake3(try a.print("kwspec provider 1\n{s}\norders-specs\n{s}\n", .{ blake3("sut"), blake3(lock_text) })), &id);
    const crlf = (try Lock.read(a, try std.mem.replaceOwned(u8, a, lock_text, "\n", "\r\n"))).?;
    try testing.expectEqualStrings(&id, &providerId(crlf, blake3("sut")));
    const pin = (try Lock.read(a, try std.mem.replaceOwned(u8, a, lock_text, "1ad1", "1ad2"))).?;
    const name = (try Lock.read(a, try std.mem.replaceOwned(u8, a, lock_text, "orders-specs", "other-specs"))).?;
    for ([_]Hex{ providerId(lock, blake3("sut2")), providerId(pin, blake3("sut")), providerId(name, blake3("sut")) }) |changed|
        try testing.expect(!std.mem.eql(u8, &id, &changed));

    try testing.expect(lock.owns("orders-specs"));
    try testing.expect(lock.owns("orders-specs:suite"));
    try testing.expect(!lock.owns("orders-specsx"));
    try testing.expect(!lock.owns("orders"));
    for ([_][]const u8{ "", "<<<<<<< ours\n", "(package a :hash \"b\")\n", "(lockfile 4)\n" }) |none| try testing.expectEqual(null, try Lock.read(a, none));
}

test "a record takes the place of its contract's by its provider, and keeps its day when it is there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = blake3("x");
    const y = blake3("y");
    const p = blake3("p");
    const q = blake3("q");
    const line = struct {
        fn line(of: Allocator, name: []const u8, contract: Hex, provider: Hex, day: []const u8) ![]const u8 {
            return of.print("{s}\t{s}\t{s}\tpassed\t{s}\n", .{ name, contract, provider, day });
        }
    }.line;
    const verified = [_]Verified{ .{ .name = "m:b", .id = y }, .{ .name = "m:a", .id = x } };
    var wrong: usize = 0;

    // Sorted, whatever the order they were verified in.
    const both = try merged(a, "", &verified, &p, "2026-12-30", &wrong);
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ try line(a, "m:a", x, p, "2026-12-30"), try line(a, "m:b", y, p, "2026-12-30") }), both);
    try testing.expectEqualStrings(both, try merged(a, both, &verified, &p, "2027-01-01", &wrong));
    // Not even its line ends change, when nothing else does.
    const crlf = try std.mem.replaceOwned(u8, a, both, "\n", "\r\n");
    try testing.expectEqualStrings(crlf, try merged(a, crlf, &verified, &p, "2027-01-01", &wrong));

    // Of another provider: beside it. A new form: in its place.
    const of_both = try merged(a, crlf, verified[1..], &q, "2027-01-01", &wrong);
    try testing.expectEqual(3, std.mem.countScalar(u8, of_both, '\n'));
    try testing.expectEqual(null, std.mem.findScalar(u8, of_both, '\r'));
    try testing.expectStringStartsWith(of_both, "m:a\t");
    const changed = try merged(a, of_both, &.{.{ .name = "m:a", .id = y }}, &p, "2027-01-02", &wrong);
    var lines = [_][]const u8{ try line(a, "m:a", x, q, "2027-01-01"), try line(a, "m:a", y, p, "2027-01-02"), try line(a, "m:b", y, p, "2026-12-30") };
    std.mem.sort([]const u8, &lines, {}, before);
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &lines), changed);

    // Nothing was verified: nothing changes, not even the order. A merge of
    // two branches may have made another, and a record twice.
    const backwards = try std.mem.concat(a, u8, &.{ try line(a, "m:b", y, p, "2026-12-30"), try line(a, "m:a", x, p, "2026-12-30") });
    try testing.expectEqualStrings(backwards, try merged(a, backwards, &.{}, &p, "2027-01-01", &wrong));
    try testing.expectEqualStrings(both, try merged(a, backwards, &verified, &p, "2027-01-01", &wrong));
    const twice = try std.mem.concat(a, u8, &.{ try line(a, "m:a", x, p, "2026-12-29"), both });
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ try line(a, "m:a", x, p, "2026-12-29"), try line(a, "m:b", y, p, "2026-12-30") }), try merged(a, twice, &verified, &p, "2027-01-01", &wrong));

    // What is no record is not dropped.
    for ([_][]const u8{ "<<<<<<< ours\n", "\n", "m:a\tx\ty\tpassed\t2026-12-30\n", both[0 .. both.len - 4] }, [_]usize{ 1, 1, 1, 2 }) |bad, number| {
        try testing.expectError(error.NotARecord, merged(a, bad, &verified, &p, "2027-01-01", &wrong));
        try testing.expectEqual(number, wrong);
    }
}

test "the day of a time" {
    try testing.expectEqualStrings("1970-01-01", &dayOf(0));
    try testing.expectEqualStrings("2024-02-29", &dayOf(1709251199));
    try testing.expectEqualStrings("2026-12-30", &dayOf(1798655619));
}

test "a contract is verified when a spec that passed held the SUT to it and no verify of it failed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var r: Records = .{ .gpa = arena.allocator() };
    r.held(try r.sending("m:a", "f", "t"));
    try testing.expectEqual(0, r.count());
    r.ended(false);
    try testing.expectEqual(0, r.count());
    r.held(try r.sending("m:a", "f", "t"));
    r.held(try r.sending("m:b", "f", "t"));
    r.ended(true);
    try testing.expectEqual(2, r.count());
    // In a spec that is to fail.
    _ = try r.sending("m:a", "f", "t");
    r.ended(false);
    try testing.expectEqual(1, r.count());
    r.held(try r.sending("m:a", "f", "t"));
    r.ended(true);
    try testing.expectEqual(1, r.count());
}

test "what is recorded is what ran, and a file that cannot be added to stays" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sut = try a.print(".zig-cache/tmp/{s}/sut", .{&tmp.sub_path});
    const module = "orders-specs:suite";
    const Case = struct {
        fn begun(of: Allocator, dir: Io.Dir, path: []const u8) !Records {
            var r: Records = .{ .gpa = of };
            try testing.expectEqual(null, try r.begin(of, io, dir, path, module));
            r.held(try r.sending("m:a", "f", "t"));
            r.ended(true);
            return r;
        }
    };

    var none: Records = .{ .gpa = a };
    try testing.expectStringStartsWith((try none.begin(a, io, tmp.dir, sut, module)).?, "harness error: --record: pkgdfl.lock cannot be read, FileNotFound: ");
    try tmp.dir.writeFile(io, .{ .sub_path = lock_name, .data = lock_text });
    try testing.expectStringStartsWith((try none.begin(a, io, tmp.dir, sut, "orders:suite")).?, "harness error: --record: the pkgdfl.lock here is that of the package orders-specs, ");
    try testing.expectStringEndsWith((try none.begin(a, io, tmp.dir, sut, module)).?, "/sut cannot be read, FileNotFound");
    try tmp.dir.writeFile(io, .{ .sub_path = "sut", .data = "one" });

    var r = try Case.begun(a, tmp.dir, sut);
    try testing.expectEqual(null, try r.write(a, io, tmp.dir, sut));
    const first = try tmp.dir.readFileAlloc(io, file_name, a, .unlimited);
    try testing.expect(Record.read(std.mem.trimEnd(u8, first, "\n")) != null);

    const changed = "harness error: --record: the SUT or pkgdfl.lock was changed while the specs ran";
    r = try Case.begun(a, tmp.dir, sut);
    try tmp.dir.writeFile(io, .{ .sub_path = "sut", .data = "two" });
    try testing.expectEqualStrings(changed, (try r.write(a, io, tmp.dir, sut)).?);
    r = try Case.begun(a, tmp.dir, sut);
    try tmp.dir.writeFile(io, .{ .sub_path = lock_name, .data = lock_text ++ "(package z :registry local :path \"z\")\n" });
    try testing.expectEqualStrings(changed, (try r.write(a, io, tmp.dir, sut)).?);
    try testing.expectEqualStrings(first, try tmp.dir.readFileAlloc(io, file_name, a, .unlimited));

    // Another provider, beside the first.
    r = try Case.begun(a, tmp.dir, sut);
    try testing.expectEqual(null, try r.write(a, io, tmp.dir, sut));
    try testing.expectEqual(2, std.mem.countScalar(u8, try tmp.dir.readFileAlloc(io, file_name, a, .unlimited), '\n'));

    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "=======\n" });
    const no_record = "harness error: --record: line 1 of kwspec.verified is no record";
    try testing.expectEqualStrings(no_record, (try none.begin(a, io, tmp.dir, sut, module)).?);
    try testing.expectEqualStrings(no_record, (try r.write(a, io, tmp.dir, sut)).?);
    try testing.expectEqualStrings("=======\n", try tmp.dir.readFileAlloc(io, file_name, a, .unlimited));
}
