//! Verified small signed i64-fitting and promoted-product benchmark against GMP.
//! Uses CLOCK_PROCESS_CPUTIME_ID, alternates call order across 8 rounds, poisons
//! outputs before each batch, and checks every result against independent i128 math.
const std = @import("std");
const blip = @import("blip_mp");
const Mp = blip.Mp;
const gmp = @import("gmp.zig");
const now = @import("immediate_add.zig").now;

const Op = enum { add, sub, mul, mul_promoted };
const Pool = enum { many, single };
const rounds: usize = 8;

fn groupName(op: Op, id: usize) ![]const u8 {
    if (op == .mul_promoted) {
        return switch (id) {
            1 => "signed40",
            2 => "signed48",
            3 => "wide63",
            4 => "edges_promoted",
            else => error.InvalidArguments,
        };
    }
    return switch (id) {
        1 => "immediate_1_127",
        2 => "l2_128_32k",
        3 => "l3_100k_8m",
        4 => "l4_10m_1b",
        5 => "signed32",
        6 => "wide63",
        7 => "edges_i64",
        else => error.InvalidArguments,
    };
}

fn setGmpI128(z: *gmp.Z, value: i128) void {
    const neg = value < 0;
    const mag: u128 = if (neg) @intCast(-value) else @intCast(value);
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u128, &bytes, mag, .little);
    gmp.__gmpz_import(z, 16, -1, 1, -1, 0, &bytes);
    if (neg) gmp.__gmpz_neg(z, z);
}

fn mpEqualsI128(mp: *const Mp, value: i128) bool {
    if (value >= std.math.minInt(i64) and value <= std.math.maxInt(i64)) {
        const got = mp.getI64() catch return false;
        return got == @as(i64, @intCast(value));
    }
    var buf: [17]u8 = undefined;
    std.mem.writeInt(u128, buf[0..16], @bitCast(value), .little);
    buf[16] = if (value < 0) 0xFF else 0x00;
    const canon = blip.tier3.canonicalLen(&buf);
    return std.mem.eql(u8, mp.payload(), buf[0..canon]);
}

const Item = struct {
    a: Mp,
    b: Mp,
    r: Mp,
    x: gmp.Z,
    y: gmp.Z,
    z: gmp.Z,
    want_z: gmp.Z,
    expected: i128,

    fn deinit(it: *Item) void {
        it.a.deinit();
        it.b.deinit();
        it.r.deinit();
        gmp.__gmpz_clear(&it.x);
        gmp.__gmpz_clear(&it.y);
        gmp.__gmpz_clear(&it.z);
        gmp.__gmpz_clear(&it.want_z);
    }
};

fn makePair(op: Op, group_id: usize, i: usize, count: usize, r: std.Random) ![2]i64 {
    if (op == .mul_promoted) {
        const promo_edges = [_][2]i64{
            .{ std.math.maxInt(i64), std.math.maxInt(i64) },
            .{ std.math.minInt(i64), std.math.minInt(i64) },
            .{ std.math.maxInt(i64), std.math.minInt(i64) },
            .{ std.math.maxInt(i64), 2 },
            .{ std.math.minInt(i64), -2 },
            .{ std.math.maxInt(i64), -3 },
            .{ std.math.minInt(i64), 3 },
            .{ (1 << 40) - 1, -((1 << 40) - 1) },
        };
        return switch (group_id) {
            1 => .{ @as(i64, r.int(i40)) | (@as(i64, 1) << 34), @as(i64, r.int(i40)) | (@as(i64, 1) << 34) },
            2 => .{ @as(i64, r.int(i48)) | (@as(i64, 1) << 40), @as(i64, r.int(i48)) | (@as(i64, 1) << 40) },
            3 => .{ @as(i64, r.int(i63)) | (@as(i64, 1) << 48), @as(i64, r.int(i63)) | (@as(i64, 1) << 48) },
            4 => promo_edges[i % promo_edges.len],
            else => error.InvalidArguments,
        };
    }
    const edges = [_]i64{ std.math.minInt(i64), std.math.maxInt(i64), 0, -1, 1, 127, 128, -128 };
    const denom: i64 = @intCast(@max(count, 2) - 1);
    return switch (group_id) {
        1 => .{
            1 + @divTrunc(126 * @as(i64, @intCast(i)), denom),
            1 + @divTrunc(126 * @as(i64, @intCast((i + 1) % @max(count, 2))), denom),
        },
        2 => .{
            128 + @divTrunc((32000 - 128) * @as(i64, @intCast(i)), denom),
            128 + @divTrunc((32000 - 128) * @as(i64, @intCast((i + 1) % @max(count, 2))), denom),
        },
        3 => .{
            100000 + @divTrunc((8000000 - 100000) * @as(i64, @intCast(i)), denom),
            100000 + @divTrunc((8000000 - 100000) * @as(i64, @intCast((i + 1) % @max(count, 2))), denom),
        },
        4 => .{
            10000000 + @divTrunc((1000000000 - 10000000) * @as(i64, @intCast(i)), denom),
            10000000 + @divTrunc((1000000000 - 10000000) * @as(i64, @intCast((i + 1) % @max(count, 2))), denom),
        },
        5 => .{ r.int(i32), r.int(i32) },
        6 => .{
            r.int(i63),
            if (op == .mul) (if (i % 2 == 0) @as(i64, 2) else -1) else r.int(i63),
        },
        7 => .{
            edges[i % edges.len],
            if (op == .mul) @as(i64, 1) else if (i % edges.len == 0) (if (op == .add) @as(i64, 1) else -1) else (if (op == .add) @as(i64, -1) else 1),
        },
        else => error.InvalidArguments,
    };
}

const Fixture = struct {
    allocator: std.mem.Allocator,
    items: []Item,
    op: Op,

    fn init(allocator: std.mem.Allocator, op: Op, group_id: usize, count: usize) !Fixture {
        const items = try allocator.alloc(Item, count);
        var ready: usize = 0;
        errdefer {
            for (items[0..ready]) |*it| it.deinit();
            allocator.free(items);
        }
        var rng = std.Random.DefaultPrng.init(503311 +% @as(u64, group_id) *% 997 +% @as(u64, @intFromEnum(op)) *% 31);
        const r = rng.random();
        for (items, 0..) |*it, i| {
            const pair = try makePair(op, group_id, i, count, r);
            const x: i128 = pair[0];
            const y: i128 = pair[1];
            const expected: i128 = switch (op) {
                .add => x + y,
                .sub => x - y,
                .mul, .mul_promoted => x * y,
            };
            if (op != .mul_promoted and (expected < std.math.minInt(i64) or expected > std.math.maxInt(i64))) {
                return error.Overflow;
            }
            if (op == .mul_promoted and expected >= std.math.minInt(i64) and expected <= std.math.maxInt(i64)) {
                return error.ExpectedPromotion;
            }
            it.* = .{
                .a = Mp.init(allocator),
                .b = Mp.init(allocator),
                .r = Mp.init(allocator),
                .x = undefined,
                .y = undefined,
                .z = undefined,
                .want_z = undefined,
                .expected = expected,
            };
            gmp.__gmpz_init_set_si(&it.x, pair[0]);
            gmp.__gmpz_init_set_si(&it.y, pair[1]);
            gmp.__gmpz_init(&it.z);
            gmp.__gmpz_init(&it.want_z);
            setGmpI128(&it.want_z, expected);
            ready += 1;
            try it.a.setI64(pair[0]);
            try it.b.setI64(pair[1]);
        }
        return .{ .allocator = allocator, .items = items, .op = op };
    }

    fn deinit(f: *Fixture) void {
        for (f.items) |*it| it.deinit();
        f.allocator.free(f.items);
    }

    fn poison(f: *Fixture, is_blip: bool) void {
        for (f.items) |*it| {
            const wrong: i64 = if (it.expected == 0) 1 else 0;
            if (is_blip) it.r.setI64(wrong) catch unreachable else gmp.__gmpz_set_si(&it.z, wrong);
        }
    }

    fn verify(f: *Fixture, is_blip: bool) !void {
        for (f.items) |*it| {
            if (is_blip) {
                if (!mpEqualsI128(&it.r, it.expected)) return error.IncorrectWork;
            } else {
                if (gmp.__gmpz_cmp(&it.z, &it.want_z) != 0) return error.IncorrectWork;
            }
        }
    }

    fn runBatch(f: *Fixture, comptime is_blip: bool, repeats: usize) !struct { cpu: u64, wall: u64 } {
        const w0 = try now(.MONOTONIC);
        const c0 = try now(.PROCESS_CPUTIME_ID);
        for (0..repeats) |_| {
            for (f.items) |*it| {
                if (is_blip) switch (f.op) {
                    .add => try it.r.add(&it.a, &it.b),
                    .sub => try it.r.sub(&it.a, &it.b),
                    .mul, .mul_promoted => try it.r.mul(&it.a, &it.b),
                } else switch (f.op) {
                    .add => gmp.__gmpz_add(&it.z, &it.x, &it.y),
                    .sub => gmp.__gmpz_sub(&it.z, &it.x, &it.y),
                    .mul, .mul_promoted => gmp.__gmpz_mul(&it.z, &it.x, &it.y),
                }
            }
            std.mem.doNotOptimizeAway(f.items.ptr);
        }
        const c1 = try now(.PROCESS_CPUTIME_ID);
        const w1 = try now(.MONOTONIC);
        if (c1 <= c0 or w1 <= w0) return error.ClockFailure;
        return .{ .cpu = c1 - c0, .wall = w1 - w0 };
    }
};

const Samples = struct { cpu_ns: [rounds]f64, wall_ns: [rounds]f64 };
const Component = struct { method: []const u8, calls: usize, cpu_ns: [rounds]f64, wall_ns: [rounds]f64 };
const Row = struct {
    size: usize,
    group: []const u8,
    pool: []const u8,
    fixture_count: usize,
    iterations: usize,
    samples: Samples,
    components: [2]Component,
};

fn measure(op: Op, pool: Pool, group_id: usize) !Row {
    const gname = try groupName(op, group_id);
    const count: usize = if (pool == .many) 256 else 1;
    const warmup_repeats: usize = if (pool == .many) 8 else 2048;
    const repeats: usize = if (pool == .many) 4096 else 524288;
    var f = try Fixture.init(std.heap.c_allocator, op, group_id, count);
    defer f.deinit();

    // Warmup + sanity verify
    f.poison(true);
    _ = try f.runBatch(true, warmup_repeats);
    try f.verify(true);
    f.poison(false);
    _ = try f.runBatch(false, warmup_repeats);
    try f.verify(false);

    const total_calls = count * repeats;
    const denom: f64 = @floatFromInt(total_calls);
    var row: Row = .{
        .size = group_id,
        .group = gname,
        .pool = @tagName(pool),
        .fixture_count = count,
        .iterations = total_calls,
        .samples = .{ .cpu_ns = undefined, .wall_ns = undefined },
        .components = .{
            .{ .method = "blip", .calls = total_calls, .cpu_ns = undefined, .wall_ns = undefined },
            .{ .method = "gmp", .calls = total_calls, .cpu_ns = undefined, .wall_ns = undefined },
        },
    };

    for (0..rounds) |r_idx| {
        var bc: u64 = 0;
        var bw: u64 = 0;
        var gc: u64 = 0;
        var gw: u64 = 0;
        if (r_idx % 2 == 0) {
            f.poison(true);
            const b = try f.runBatch(true, repeats);
            try f.verify(true);
            bc = b.cpu;
            bw = b.wall;
            f.poison(false);
            const g = try f.runBatch(false, repeats);
            try f.verify(false);
            gc = g.cpu;
            gw = g.wall;
        } else {
            f.poison(false);
            const g = try f.runBatch(false, repeats);
            try f.verify(false);
            gc = g.cpu;
            gw = g.wall;
            f.poison(true);
            const b = try f.runBatch(true, repeats);
            try f.verify(true);
            bc = b.cpu;
            bw = b.wall;
        }
        row.components[0].cpu_ns[r_idx] = @as(f64, @floatFromInt(bc)) / denom;
        row.components[0].wall_ns[r_idx] = @as(f64, @floatFromInt(bw)) / denom;
        row.components[1].cpu_ns[r_idx] = @as(f64, @floatFromInt(gc)) / denom;
        row.components[1].wall_ns[r_idx] = @as(f64, @floatFromInt(gw)) / denom;
        row.samples.cpu_ns[r_idx] = (row.components[0].cpu_ns[r_idx] + row.components[1].cpu_ns[r_idx]) / 2.0;
        row.samples.wall_ns[r_idx] = (row.components[0].wall_ns[r_idx] + row.components[1].wall_ns[r_idx]) / 2.0;
    }
    return row;
}

pub fn main(init: std.process.Init) !void {
    if (@import("builtin").mode != .ReleaseFast) return error.UnoptimizedBuild;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.InvalidArguments;
    const op: Op = std.meta.stringToEnum(Op, args[1]) orelse return error.InvalidArguments;
    const pool: Pool = std.meta.stringToEnum(Pool, args[2]) orelse return error.InvalidArguments;
    var parts = std.mem.splitScalar(u8, args[3], ',');
    var rows: [8]Row = undefined;
    var count: usize = 0;
    while (parts.next()) |arg| {
        const gid = std.fmt.parseInt(usize, arg, 10) catch return error.InvalidArguments;
        _ = try groupName(op, gid);
        if (count >= rows.len or (count > 0 and gid <= rows[count - 1].size)) return error.InvalidArguments;
        rows[count] = try measure(op, pool, gid);
        count += 1;
    }
    if (count == 0) return error.InvalidArguments;
    const report = .{
        .schema = "performance-measurement/v1",
        .correct = true,
        .build_mode = "ReleaseFast",
        .compiler = @import("builtin").zig_version_string,
        .gmp_version = std.mem.span(gmp.__gmp_version),
        .method = switch (op) {
            .add => @as([]const u8, "small-signed-add-v1"),
            .sub => "small-signed-sub-v1",
            .mul => "small-signed-mul-v1",
            .mul_promoted => "small-signed-mul-promoted-v1",
        },
        .cpu_clock = "CLOCK_PROCESS_CPUTIME_ID",
        .wall_clock = "CLOCK_MONOTONIC",
        .pool = @tagName(pool),
        .verification = "every destination poisoned beforehand and verified against independent i128 arithmetic after each timed batch",
        .rows = rows[0..count],
    };
    const json = try std.json.Stringify.valueAlloc(init.arena.allocator(), report, .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, json);
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}

test "small-signed: all ops, groups, promoted i128 products, and poison controls verify" {
    for (std.enums.values(Op)) |op| {
        const max_g: usize = if (op == .mul_promoted) 4 else 7;
        for (1..max_g + 1) |gid| {
            for ([_]usize{ 1, 16 }) |cnt| {
                var f = try Fixture.init(std.testing.allocator, op, gid, cnt);
                defer f.deinit();
                const reps: usize = if (cnt == 1) 512 else 2;
                for ([_]bool{ true, false }) |is_blip| {
                    f.poison(is_blip);
                    try std.testing.expectError(error.IncorrectWork, f.verify(is_blip));
                    if (is_blip) {
                        _ = try f.runBatch(true, reps);
                    } else {
                        _ = try f.runBatch(false, reps);
                    }
                    try f.verify(is_blip);
                }
            }
        }
    }
}
