//! Benchmark native arithmetic and BLIP interchange independently.
const std = @import("std");
const blip = @import("blip_mp");
const Mp = blip.Mp;
const gmp = @import("gmp.zig");
const now = @import("immediate_add.zig").now;

const Op = enum(c_int) { div = 0, mul = 1, inv = 2 };

test "resident: each mode computes and validates its own outputs including zero remainders" {
    for ([_]Op{ .div, .mul, .inv }) |op| for ([_]usize{ 8, 16, 23, 128 }) |n| {
        if (op == .inv and n < 16) continue;
        var f = try Fixture.init(std.testing.allocator, n, op, 8);
        defer f.deinit();
        for (methods) |method| {
            f.poison();
            _ = try f.batch(method, 2);
            try f.verify(method);
            f.poison();
            try std.testing.expectError(error.IncorrectWork, f.verify(method));
        }
    };
}

test "resident: limb adapter matches importBlip and exportBlip across 1..1025 bytes" {
    var x: gmp.Z = undefined;
    var y: gmp.Z = undefined;
    gmp.__gmpz_init(&x);
    defer gmp.__gmpz_clear(&x);
    gmp.__gmpz_init(&y);
    defer gmp.__gmpz_clear(&y);
    var bytes: [1030]u8 = undefined;
    var encoded: [1060]u8 = undefined;
    var b1: [1060]u8 = undefined;
    var b2: [1060]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(7531);
    for (1..1026) |n| {
        rng.random().bytes(bytes[0..n]);
        for ([_]u8{ 1, 127, 128, 255, 0 }) |high| {
            if (high == 0 and n != 1) continue;
            bytes[n - 1] = high;
            bytes[n] = 0;
            const payload = bytes[0 .. n + @as(usize, @intFromBool(high >= 128))];
            const input = encoded[0..try blip.tier3.writeBlip(payload, &encoded)];
            try importBlipLimbs(&x, input);
            try importBlip(&y, input);
            try std.testing.expectEqual(@as(c_int, 0), gmp.__gmpz_cmp(&x, &y));
            const e1 = try exportBlipLimbs(&x, &b1);
            const e2 = try exportBlip(&y, &b2);
            try std.testing.expectEqualSlices(u8, e2, e1);
            try std.testing.expectEqualSlices(u8, input, e1);
        }
    }
}

test "resident: conversion handles zero, immediate, sign padding and long headers" {
    var z: gmp.Z = undefined;
    gmp.__gmpz_init(&z);
    defer gmp.__gmpz_clear(&z);
    var buf: [300]u8 = undefined;
    var encoded: [300]u8 = undefined;
    var bytes: [257]u8 = undefined;
    @memset(&bytes, 0xff);
    for ([_]usize{ 1, 2, 8, 32, 256 }) |n| for ([_]u8{ 0, 1, 127, 128, 255 }) |high| {
        bytes[n - 1] = high;
        bytes[n] = 0;
        const payload = bytes[0 .. n + @as(usize, @intFromBool(high >= 128))];
        const value = encoded[0..try blip.tier3.writeBlip(payload, &encoded)];
        try importBlip(&z, value);
        try std.testing.expectEqualSlices(u8, value, try exportBlip(&z, &buf));
        bytes[n - 1] = 255;
        bytes[n] = 255;
    };
}

const Method = enum {
    blip_native,
    gmp_native,
    gmp_zig,
    blip_transfer,
    gmp_transfer,
    blip_wire,
    gmp_wire,
    gmp_limbs_transfer,
    gmp_limbs_wire,
};
const methods = std.enums.values(Method);
const Args = extern struct { out: *gmp.Z, rem: *gmp.Z, a: *const gmp.Z, b: *const gmp.Z };
extern fn resident_gmp(args: [*]const Args, count: usize, repeats: usize, op: c_int) i64;
extern fn resident_gmp_limbs_compat() c_int;

// Only trusted canonical nonnegative BLIP values enter this benchmark.
// @big_o {"function":"importBlip","id":"load","n":"encoded bytes","work":"bytes imported","model":"O(n)"}
fn importBlip(z: *gmp.Z, bytes: []const u8) !void {
    const p = try blip.tier3.payloadOf(bytes);
    if (p.len == 0 or p[p.len - 1] >= 128) return error.InvalidInput;
    const n = p.len - @as(usize, @intFromBool(p[p.len - 1] == 0));
    const word: usize = if (n % 8 == 0) 8 else 1;
    gmp.__gmpz_import(z, n / word, -1, word, -1, 0, p.ptr);
}

// @big_o {"function":"exportBlip","id":"store","n":"output bytes","work":"bytes exported","model":"O(n)"}
fn exportBlip(z: *const gmp.Z, buf: []u8) ![]const u8 {
    const p = buf[16..];
    var n: usize = 0;
    _ = gmp.__gmpz_export(p.ptr, &n, -1, 8, -1, 0, z);
    n *= 8;
    if (n == 0) {
        p[0] = 0;
        return p[0..1];
    }
    while (n > 1 and p[n - 1] == 0) n -= 1;
    if (n == 1 and p[0] < 128) return p[0..1];
    if (p[n - 1] >= 128) {
        p[n] = 0;
        n += 1;
    }
    var header: [16]u8 = undefined;
    const len = try blip.tier3.writeHeader(&header, n);
    @memcpy(buf[16 - len .. 16], header[0..len]);
    return buf[16 - len .. 16 + n];
}

// Fast public limb-copy adapter (little-endian 64-bit GMP limbs, zero nails).
// @big_o {"function":"importBlipLimbs","id":"load_limbs","n":"encoded bytes","work":"bytes copied","model":"O(n)"}
fn importBlipLimbs(z: *gmp.Z, bytes: []const u8) !void {
    if (@import("builtin").cpu.arch.endian() != .little or resident_gmp_limbs_compat() == 0) {
        return importBlip(z, bytes);
    }
    const p = try blip.tier3.payloadOf(bytes);
    if (p.len == 0 or p[p.len - 1] >= 128) return error.InvalidInput;
    const n = p.len - @as(usize, @intFromBool(p[p.len - 1] == 0));
    const limbs = @max(1, (n + 7) / 8);
    const dest = gmp.__gmpz_limbs_write(z, @intCast(limbs));
    dest[limbs - 1] = 0;
    @memcpy(std.mem.sliceAsBytes(dest[0..limbs])[0..n], p[0..n]);
    gmp.__gmpz_limbs_finish(z, @intCast(limbs));
}

// @big_o {"function":"exportBlipLimbs","id":"store_limbs","n":"output bytes","work":"bytes copied","model":"O(n)"}
fn exportBlipLimbs(z: *const gmp.Z, buf: []u8) ![]const u8 {
    if (@import("builtin").cpu.arch.endian() != .little or resident_gmp_limbs_compat() == 0) {
        return exportBlip(z, buf);
    }
    const p = buf[16..];
    var n: usize = gmp.__gmpz_size(z) * 8;
    if (n != 0) @memcpy(p[0..n], std.mem.sliceAsBytes(gmp.__gmpz_limbs_read(z)[0 .. n / 8]));
    if (n == 0) {
        p[0] = 0;
        return p[0..1];
    }
    while (n > 1 and p[n - 1] == 0) n -= 1;
    if (n == 1 and p[0] < 128) return p[0..1];
    if (p[n - 1] >= 128) {
        p[n] = 0;
        n += 1;
    }
    var header: [16]u8 = undefined;
    const len = try blip.tier3.writeHeader(&header, n);
    @memcpy(buf[16 - len .. 16], header[0..len]);
    return buf[16 - len .. 16 + n];
}

const Case = @import("division_competitors.zig").Case;
const Item = struct {
    input: Case,
    a: Mp,
    b: Mp,
    q: Mp,
    r: Mp,
    ga: gmp.Z,
    gb: gmp.Z,
    gq: gmp.Z,
    gr: gmp.Z,
    buf_q: []u8,
    buf_r: []u8,
    wire_q: []const u8 = &.{},
    wire_r: []const u8 = &.{},

    fn deinit(it: *Item) void {
        it.input.deinit();
        inline for (.{ &it.ga, &it.gb, &it.gq, &it.gr }) |z| gmp.__gmpz_clear(z);
        inline for (.{ &it.a, &it.b, &it.q, &it.r }) |mp| mp.deinit();
    }

    fn loadGmp(it: *Item) !void {
        try importBlip(&it.ga, it.input.a.bytes());
        try importBlip(&it.gb, it.input.b.bytes());
    }
    fn loadGmpLimbs(it: *Item) !void {
        try importBlipLimbs(&it.ga, it.input.a.bytes());
        try importBlipLimbs(&it.gb, it.input.b.bytes());
    }
    fn loadBlip(it: *Item) !void {
        try it.a.setBytes(it.input.a.bytes());
        try it.b.setBytes(it.input.b.bytes());
    }

    fn apply(it: *Item, comptime method: Method, op: Op) !void {
        const has_rem = (op == .div);
        switch (method) {
            .blip_native, .blip_transfer, .blip_wire => {
                if (method != .blip_native) try it.loadBlip();
                if (method != .blip_transfer) {
                    switch (op) {
                        .mul => try it.q.mul(&it.a, &it.b),
                        .div => try Mp.divMod(&it.q, &it.r, &it.a, &it.b),
                        .inv => _ = try Mp.invMod(&it.q, &it.a, &it.b),
                    }
                }
                if (method != .blip_native) {
                    it.wire_q = if (method == .blip_transfer) it.input.mq.bytes() else it.q.bytes();
                    if (has_rem) it.wire_r = if (method == .blip_transfer) it.input.mr.bytes() else it.r.bytes();
                }
            },
            .gmp_transfer, .gmp_wire => {
                try it.loadGmp();
                if (method != .gmp_transfer) {
                    switch (op) {
                        .mul => gmp.__gmpz_mul(&it.gq, &it.ga, &it.gb),
                        .div => gmp.__gmpz_tdiv_qr(&it.gq, &it.gr, &it.ga, &it.gb),
                        .inv => _ = gmp.__gmpz_invert(&it.gq, &it.ga, &it.gb),
                    }
                }
                it.wire_q = try exportBlip(if (method == .gmp_transfer) &it.input.gq else &it.gq, it.buf_q);
                if (has_rem) it.wire_r = try exportBlip(if (method == .gmp_transfer) &it.input.gr else &it.gr, it.buf_r);
            },
            .gmp_limbs_transfer, .gmp_limbs_wire => {
                try it.loadGmpLimbs();
                if (method != .gmp_limbs_transfer) {
                    switch (op) {
                        .mul => gmp.__gmpz_mul(&it.gq, &it.ga, &it.gb),
                        .div => gmp.__gmpz_tdiv_qr(&it.gq, &it.gr, &it.ga, &it.gb),
                        .inv => _ = gmp.__gmpz_invert(&it.gq, &it.ga, &it.gb),
                    }
                }
                it.wire_q = try exportBlipLimbs(if (method == .gmp_limbs_transfer) &it.input.gq else &it.gq, it.buf_q);
                if (has_rem) it.wire_r = try exportBlipLimbs(if (method == .gmp_limbs_transfer) &it.input.gr else &it.gr, it.buf_r);
            },
            .gmp_native, .gmp_zig => unreachable,
        }
        std.mem.doNotOptimizeAway(it);
    }
};

fn initCoprimeInvCase(allocator: std.mem.Allocator, n: usize, index: usize, c: *Case, scratch: []u8) !void {
    // Generate odd modulus m (b) with MSB set and a < m coprime to m.
    var rng = std.Random.DefaultPrng.init(0x1470_90D5 +% @as(u64, n) *% 257 +% @as(u64, index));
    const m_buf = try allocator.alloc(u8, n + 1);
    defer allocator.free(m_buf);
    const a_buf = try allocator.alloc(u8, n + 1);
    defer allocator.free(a_buf);
    const enc = try allocator.alloc(u8, n + 20);
    defer allocator.free(enc);

    rng.random().bytes(m_buf[0..n]);
    m_buf[0] |= 1;
    m_buf[n - 1] |= 0x80;
    m_buf[n] = 0;

    rng.random().bytes(a_buf[0..n]);
    a_buf[n - 1] &= 0x7F;
    if (a_buf[0] == 0) a_buf[0] = 3;

    gmp.__gmpz_import(&c.gb, n, -1, 1, -1, 0, m_buf.ptr);
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        gmp.__gmpz_import(&c.ga, n, -1, 1, -1, 0, a_buf.ptr);
        if (gmp.__gmpz_invert(&c.gq, &c.ga, &c.gb) != 0) break;
        // Increment a_buf by 1 (wrapping low byte) until coprime.
        var k: usize = 0;
        while (k < n) : (k += 1) {
            a_buf[k] +%= 1;
            if (a_buf[k] != 0) break;
        }
        if (attempts > 1000) return error.IncorrectWork;
    }

    const m_enc = enc[0..try blip.tier3.writeBlip(m_buf[0 .. n + 1], enc)];
    try c.b.setBytes(m_enc);
    var a_len: usize = n;
    while (a_len > 1 and a_buf[a_len - 1] == 0) a_len -= 1;
    const a_pad: usize = @intFromBool(a_buf[a_len - 1] >= 128);
    if (a_pad == 1) a_buf[a_len] = 0;
    const a_enc = enc[0..try blip.tier3.writeBlip(a_buf[0 .. a_len + a_pad], enc)];
    try c.a.setBytes(a_enc);

    const ok = try Mp.invMod(&c.mq, &c.a, &c.b);
    if (!ok) return error.IncorrectWork;
    var len: usize = 0;
    _ = gmp.__gmpz_export(scratch.ptr, &len, -1, 1, 0, 0, &c.gq);
    if (!std.mem.eql(u8, scratch[0..len], std.mem.trimEnd(u8, c.mq.payload(), &.{0}))) return error.IncorrectWork;
}

const Fixture = struct {
    pool: std.heap.ArenaAllocator,
    items: []Item,
    args: []Args,
    op: Op,

    // @big_o {"function":"Fixture.init","id":"prepare","n":"operand bytes at fixed count","work":"reference arithmetic","model":"O(n^2)"}
    fn init(allocator: std.mem.Allocator, n: usize, op: Op, count: usize) !Fixture {
        var pool = std.heap.ArenaAllocator.init(allocator);
        errdefer pool.deinit();
        const mem = pool.allocator();
        const items = try mem.alloc(Item, count);
        const args = try mem.alloc(Args, count);
        var ready: usize = 0;
        errdefer for (items[0..ready]) |*it| it.deinit();
        for (items, args, 0..) |*it, *arg, i| {
            const buf_q = try mem.alloc(u8, 2 * n + 32);
            const buf_r = try mem.alloc(u8, n + 32);
            const a_width: usize = if (op == .div) 2 * n else n;
            it.* = .{ .input = try Case.initSized(mem, allocator, n, i, a_width), .a = Mp.init(allocator), .b = Mp.init(allocator), .q = Mp.init(allocator), .r = Mp.init(allocator), .ga = undefined, .gb = undefined, .gq = undefined, .gr = undefined, .buf_q = buf_q, .buf_r = buf_r };
            inline for (.{ &it.ga, &it.gb, &it.gq, &it.gr }) |z| gmp.__gmpz_init(z);
            ready += 1;
            if (op == .inv) {
                try initCoprimeInvCase(allocator, n, i, &it.input, buf_q);
            }
            try it.loadGmp();
            try it.loadBlip();
            if (op == .mul) {
                const c = &it.input;
                gmp.__gmpz_mul(&c.gq, &c.ga, &c.gb);
                try c.mq.mul(&c.a, &c.b);
                var len: usize = 0;
                _ = gmp.__gmpz_export(buf_q.ptr, &len, -1, 1, 0, 0, &c.gq);
                if (!std.mem.eql(u8, buf_q[0..len], std.mem.trimEnd(u8, c.mq.payload(), &.{0}))) return error.IncorrectWork;
            }
            arg.* = .{ .a = &it.ga, .b = &it.gb, .out = &it.gq, .rem = &it.gr };
        }
        return .{ .pool = pool, .items = items, .args = args, .op = op };
    }

    fn deinit(f: *Fixture) void {
        for (f.items) |*it| it.deinit();
        f.pool.deinit();
    }

    fn poison(f: *Fixture) void {
        for (f.items) |*it| {
            it.q.setI64(-1) catch unreachable;
            it.r.setI64(-1) catch unreachable;
            gmp.__gmpz_import(&it.gq, 1, -1, 1, 0, 0, "\x01");
            gmp.__gmpz_neg(&it.gq, &it.gq);
            gmp.__gmpz_import(&it.gr, 1, -1, 1, 0, 0, "\x01");
            gmp.__gmpz_neg(&it.gr, &it.gr);
            it.wire_q = &.{};
            it.wire_r = &.{};
            @memset(it.buf_q, 0xa5);
            @memset(it.buf_r, 0xa5);
        }
    }

    // @big_o {"function":"Fixture.batch","id":"timed","n":"calls at fixed width","work":"public operations or conversions","model":"O(n)"}
    fn batch(f: *Fixture, method: Method, repeats: usize) !u64 {
        if (method == .gmp_native) {
            const ns = resident_gmp(f.args.ptr, f.args.len, repeats, @intFromEnum(f.op));
            if (ns < 0) return error.ClockFailure;
            return @intCast(ns);
        }
        const t0 = try now(.PROCESS_CPUTIME_ID);
        switch (method) {
            .gmp_native => unreachable,
            .gmp_zig => for (0..repeats) |_| {
                for (f.args) |p| {
                    switch (f.op) {
                        .mul => gmp.__gmpz_mul(p.out, p.a, p.b),
                        .div => gmp.__gmpz_tdiv_qr(p.out, p.rem, p.a, p.b),
                        .inv => _ = gmp.__gmpz_invert(p.out, p.a, p.b),
                    }
                }
            },
            inline else => |m| for (0..repeats) |_| {
                for (f.items) |*it| try it.apply(m, f.op);
            },
        }
        const t1 = try now(.PROCESS_CPUTIME_ID);
        if (t1 < t0) return error.ClockFailure;
        return t1 - t0;
    }

    // @big_o {"function":"Fixture.verify","id":"check","n":"output bytes","work":"comparison bytes","model":"O(n)"}
    fn verify(f: *Fixture, method: Method) !void {
        const has_rem = (f.op == .div);
        for (f.items) |*it| {
            const c = &it.input;
            const valid = switch (method) {
                .blip_native => std.mem.eql(u8, it.q.bytes(), c.mq.bytes()) and (!has_rem or std.mem.eql(u8, it.r.bytes(), c.mr.bytes())),
                .gmp_native, .gmp_zig => gmp.__gmpz_cmp(&it.gq, &c.gq) == 0 and (!has_rem or gmp.__gmpz_cmp(&it.gr, &c.gr) == 0),
                else => std.mem.eql(u8, it.wire_q, c.mq.bytes()) and (!has_rem or std.mem.eql(u8, it.wire_r, c.mr.bytes())),
            };
            if (!valid or !std.mem.eql(u8, it.a.bytes(), c.a.bytes()) or !std.mem.eql(u8, it.b.bytes(), c.b.bytes()) or
                gmp.__gmpz_cmp(&it.ga, &c.ga) != 0 or gmp.__gmpz_cmp(&it.gb, &c.gb) != 0) return error.IncorrectWork;
        }
    }
};

const rounds = methods.len;
const Samples = struct { cpu_ns: [rounds]f64, wall_ns: [rounds]f64 };
const Component = struct { method: []const u8, calls: usize = 0, cpu_ns: [rounds]f64, wall_ns: [rounds]f64 };
const Row = struct {
    size: usize,
    fixture_count: usize,
    iterations: usize,
    samples: Samples,
    components: [methods.len]Component,
};

fn measure(width: usize, op: Op, fresh_inv: bool) !Row {
    const count: usize = if (op == .inv)
        (if (fresh_inv) (if (width <= 32) @as(usize, 1024) else if (width <= 128) @as(usize, 256) else 64) else 32)
    else if (width <= 256) 64 else if (width <= 2048) 16 else 8;
    var f = try Fixture.init(std.heap.c_allocator, width, op, count);
    defer f.deinit();
    var row: Row = .{ .size = width, .fixture_count = count, .iterations = undefined, .samples = .{ .cpu_ns = @splat(0), .wall_ns = @splat(0) }, .components = undefined };
    for (methods, &row.components) |m, *c| {
        c.* = .{ .method = @tagName(m), .cpu_ns = undefined, .wall_ns = undefined };
        f.poison();
        _ = try f.batch(m, 1);
        try f.verify(m);
    }
    const repeats: usize = if (op == .inv)
        (if (fresh_inv) 1 else if (width <= 32) @as(usize, 32) else if (width <= 128) @as(usize, 8) else 4)
    else if (width <= 64) 256 else if (width <= 256) 32 else if (width <= 2048) 8 else 1;
    row.iterations = count * repeats;
    for (0..rounds) |round| {
        for (0..methods.len) |offset| {
            const i = (round + offset) % methods.len;
            const m = methods[i];
            const c = &row.components[i];
            const loops = switch (m) {
                .blip_transfer, .gmp_transfer, .gmp_limbs_transfer => @max(repeats, 262144 / (count * width), 8),
                else => repeats,
            };
            c.calls = count * loops;
            const calls: f64 = @floatFromInt(c.calls);
            f.poison();
            const w0 = try now(.MONOTONIC);
            const cpu = try f.batch(m, loops);
            const w1 = try now(.MONOTONIC);
            if (cpu == 0 or w1 <= w0) return error.ClockFailure;
            try f.verify(m);
            c.cpu_ns[round] = @as(f64, @floatFromInt(cpu)) / calls;
            c.wall_ns[round] = @as(f64, @floatFromInt(w1 - w0)) / calls;
            row.samples.cpu_ns[round] += c.cpu_ns[round] / methods.len;
            row.samples.wall_ns[round] += c.wall_ns[round] / methods.len;
        }
    }
    return row;
}

pub fn main(init: std.process.Init) !void {
    if (@import("builtin").mode != .ReleaseFast) return error.UnoptimizedBuild;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.InvalidArguments;
    var fresh_inv = false;
    const op: Op = if (std.mem.eql(u8, args[1], "mul"))
        .mul
    else if (std.mem.eql(u8, args[1], "div"))
        .div
    else if (std.mem.eql(u8, args[1], "inv"))
        .inv
    else if (std.mem.eql(u8, args[1], "inv_fresh")) blk: {
        fresh_inv = true;
        break :blk .inv;
    } else return error.InvalidArguments;
    var sizes = std.mem.splitScalar(u8, args[2], ',');
    var rows: [32]Row = undefined;
    var count: usize = 0;
    while (sizes.next()) |arg| {
        const n = std.fmt.parseInt(usize, arg, 10) catch return error.InvalidArguments;
        const ok_size = switch (op) {
            .mul => n >= 8 and n <= 131072,
            .div => n >= 8 and n <= 16384,
            .inv => n >= 16 and n <= 512,
        };
        if (count >= rows.len or !ok_size or (count > 0 and n <= rows[count - 1].size)) return error.InvalidArguments;
        rows[count] = try measure(n, op, fresh_inv);
        count += 1;
    }
    const report = .{
        .schema = "performance-measurement/v1",
        .correct = true,
        .build_mode = "ReleaseFast",
        .compiler = @import("builtin").zig_version_string,
        .gmp_version = std.mem.span(gmp.__gmp_version),
        .method = switch (op) {
            .mul => @as([]const u8, "resident-mul-v2"),
            .div => "resident-div-v2",
            .inv => if (fresh_inv) "resident-inv-fresh-v2" else "resident-inv-v2",
        },
        .cpu_clock = "CLOCK_PROCESS_CPUTIME_ID",
        .wall_clock = "CLOCK_MONOTONIC",
        .operation = switch (op) {
            .mul => @as([]const u8, "positive equal-byte multiplication"),
            .div => "positive 2:1 division with remainder",
            .inv => if (fresh_inv) "positive coprime modular inverse (1024-pair single-use pool)" else "positive coprime modular inverse",
        },
        .wire_contract = "blip_wire returns a borrowed canonical slice of the reused Mp result; gmp_wire (mpz_import/export) and gmp_limbs_wire (__gmpz_limbs_*) copy into a caller-supplied output buffer",
        .seed_usage = "fixed deterministic PRNG seed per width and index; fixed independently of engine seed",
        .normalization = "per operation, nine rotating orders, primary averages nine methods for orchestration only",
        .verification = "full output per fixture after each timed batch; outputs poisoned beforehand; prepared native references",
        .allocator_coverage = "reused destinations; includes internal API scratch costs; cold allocation unmeasured",
        .rows = rows[0..count],
    };
    const json = try std.json.Stringify.valueAlloc(init.arena.allocator(), report, .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, json);
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}
