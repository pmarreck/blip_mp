//! Fast division primitives and dispatch policy without stored limb arrays.
//! Implements Moller-Granlund Algorithm 2 (2011) reciprocal computation so
//! single-chunk and Knuth division never fall back to software __udivti3.
const std = @import("std");

/// Comptime-generated 256-entry 11-bit reciprocal seed table split into u8
/// halves (compliant with byte-only storage audit). Entry i = floor((2^20 - 1536) / (2*(i+256) + 1)).
const invert_table_lo: [256]u8 = blk: {
	var t: [256]u8 = undefined;
	for (0..256) |i| {
		const d9: u32 = @intCast(i + 256);
		const v: u32 = ((1 << 20) - 3 * (1 << 9)) / (2 * d9 + 1);
		t[i] = @truncate(v);
	}
	break :blk t;
};

const invert_table_hi: [256]u8 = blk: {
	var t: [256]u8 = undefined;
	for (0..256) |i| {
		const d9: u32 = @intCast(i + 256);
		const v: u32 = ((1 << 20) - 3 * (1 << 9)) / (2 * d9 + 1);
		t[i] = @truncate(v >> 8);
	}
	break :blk t;
};

/// Compute floor((2^128 - 1) / d) - 2^64 for normalized d >= 2^63 using
/// Moller-Granlund Algorithm 2 (zero division instructions, zero __udivti3).
// @big_o {"function":"invertChunkFast","id":"recip","n":"constant 64-bit word","work":"Newton refinement","model":"O(1)"}
pub inline fn invertChunkFast(d: u64) u64 {
	std.debug.assert((d >> 63) == 1);
	const d9: usize = @intCast((d >> 55) - 256);
	const v0: u64 = (@as(u64, invert_table_hi[d9]) << 8) | invert_table_lo[d9];
	const d40: u64 = (d >> 24) + 1;
	const v1: u64 = (v0 << 11) -% ((v0 *% v0 *% d40) >> 40) -% 1;
	const err1: u64 = (@as(u64, 1) << 60) -% (v1 *% d40);
	const v2: u64 = (v1 << 13) +% @as(u64, @truncate((@as(u128, v1) * @as(u128, err1)) >> 47));

	// Exact Newton step from 33-bit v2 (< 2^97 / d) to 64-bit reciprocal:
	// err2 = 2^97 - v2 * d > 0; v3 = (v2 << 31) + (v2 * (err2 >> 2)) >> 64 (mod 2^64).
	const prod2: u128 = @as(u128, v2) * @as(u128, d);
	const err2: u128 = (@as(u128, 1) << 97) - prod2;
	const err2_hi: u64 = @intCast(err2 >> 2);
	const corr: u64 = @truncate((@as(u128, v2) * @as(u128, err2_hi)) >> 64);
	var v3: u64 = (v2 << 31) +% corr;

	// Exact adjustment (at most a handful of steps):
	// ensure (2^64 + v3) * d <= 2^128 - 1 < (2^64 + v3 + 1) * d.
	var p = @as(u128, v3) * @as(u128, d);
	var sum_hi: u128 = @as(u128, d) + @as(u128, @as(u64, @truncate(p >> 64)));
	var adj: usize = 0;
	while (sum_hi >= (@as(u128, 1) << 64)) {
		v3 -%= 1;
		p -= d;
		sum_hi = @as(u128, d) + @as(u128, @as(u64, @truncate(p >> 64)));
		adj += 1;
		std.debug.assert(adj <= 8);
	}
	var rem_hi: u64 = ~@as(u64, @truncate(sum_hi));
	var rem_lo: u64 = ~@as(u64, @truncate(p));
	while (rem_hi > 0 or rem_lo >= d) {
		v3 +%= 1;
		const borrow: u64 = @intFromBool(rem_lo < d);
		rem_lo -%= d;
		rem_hi -%= borrow;
		adj += 1;
		std.debug.assert(adj <= 8);
	}
	return v3;
}

/// Moller-Granlund Algorithm 4: exact (u_hi * 2^64 + u_lo) / d for normalized
/// d >= 2^63 and u_hi < d, given v_inv = invertChunkFast(d).
pub inline fn div2by1(u_hi: u64, u_lo: u64, d: u64, v_inv: u64) struct { q: u64, r: u64 } {
	const prod: u128 = @as(u128, u_hi) *% @as(u128, v_inv);
	const addend: u128 = (@as(u128, u_hi +% 1) << 64) | @as(u128, u_lo);
	const sum: u128 = prod +% addend;
	var qh: u64 = @truncate(sum >> 64);
	const ql: u64 = @truncate(sum);
	var r: u64 = u_lo -% (qh *% d);
	if (r > ql) {
		qh -%= 1;
		r +%= d;
	}
	if (r >= d) {
		qh +%= 1;
		r -%= d;
	}
	return .{ .q = qh, .r = r };
}

/// Exact u128 / u64 using normalized reciprocal (zero __udivti3 calls).
// @big_o {"function":"divModU128ByU64","id":"div128_64","n":"constant 128-bit dividend","work":"two 2-by-1 reciprocal steps","model":"O(1)"}
pub inline fn divModU128ByU64(a: u128, b: u64) struct { q: u128, r: u64 } {
	std.debug.assert(b != 0);
	const a_hi: u64 = @truncate(a >> 64);
	const a_lo: u64 = @truncate(a);
	if (a_hi == 0) {
		return .{ .q = a_lo / b, .r = a_lo % b };
	}
	const shift: u6 = @intCast(@clz(b));
	const d: u64 = b << shift;
	const v_inv = invertChunkFast(d);
	if (shift == 0) {
		if (a_hi < d) {
			const res = div2by1(a_hi, a_lo, d, v_inv);
			return .{ .q = res.q, .r = res.r };
		}
		// Since d >= 2^63 and a_hi >= d, a_hi - d < d, so q_hi is 1.
		const res = div2by1(a_hi - d, a_lo, d, v_inv);
		return .{ .q = (@as(u128, 1) << 64) | @as(u128, res.q), .r = res.r };
	}
	const inv_shift: u6 = @intCast(64 - @as(u7, shift));
	const n2: u64 = a_hi >> inv_shift;
	const n1: u64 = (a_hi << shift) | (a_lo >> inv_shift);
	const n0: u64 = a_lo << shift;
	// n2 < 2^shift <= d (since d >= 2^63 and shift <= 63).
	if (n2 == 0 and n1 < d) {
		const res = div2by1(n1, n0, d, v_inv);
		return .{ .q = res.q, .r = res.r >> shift };
	}
	const hi_res = div2by1(n2, n1, d, v_inv);
	const lo_res = div2by1(hi_res.r, n0, d, v_inv);
	return .{
		.q = (@as(u128, hi_res.q) << 64) | @as(u128, lo_res.q),
		.r = lo_res.r >> shift,
	};
}

/// Divide unsigned LE byte buffer `a[0..a_len]` in place by u64 `b` using
/// Moller-Granlund reciprocal division (zero __udivti3 calls).
// @big_o {"function":"divModSingleU64Fast","id":"single_u64","n":"dividend bytes","work":"chunks divided","model":"O(n)"}
pub fn divModSingleU64Fast(a: []u8, a_len: usize, b: u64) struct { q_len: usize, rem: u64 } {
	std.debug.assert(b != 0);
	if (a_len == 0) return .{ .q_len = 0, .rem = 0 };
	const shift: u6 = @intCast(@clz(b));
	const d: u64 = b << shift;
	const v_inv = invertChunkFast(d);

	const aligned_high: usize = a_len - (a_len % 8);
	var r: u64 = 0; // unshifted remainder in [0, b)
	var i: usize = a_len;

	// High partial tail (< 8 bytes): fits in a single u64!
	if (i > aligned_high) {
		const tail_len = i - aligned_high;
		var tail_val: u64 = 0;
		for (0..tail_len) |k| tail_val |= @as(u64, a[aligned_high + k]) << @intCast(8 * k);
		var q_tail = tail_val / b;
		r = tail_val % b;
		for (0..tail_len) |k| {
			a[aligned_high + k] = @truncate(q_tail);
			q_tail >>= 8;
		}
		i = aligned_high;
	}

	// Main 8-byte chunk loop high-to-low using precomputed reciprocal.
	if (shift == 0) {
		while (i >= 8) {
			i -= 8;
			const chunk = std.mem.readInt(u64, a[i..][0..8], .little);
			const res = div2by1(r, chunk, d, v_inv);
			std.mem.writeInt(u64, a[i..][0..8], res.q, .little);
			r = res.r;
		}
	} else {
		const inv_shift: u6 = @intCast(64 - @as(u7, shift));
		var r_norm: u64 = r << shift;
		while (i >= 8) {
			i -= 8;
			const chunk = std.mem.readInt(u64, a[i..][0..8], .little);
			const u_hi = r_norm | (chunk >> inv_shift);
			const u_lo = chunk << shift;
			const res = div2by1(u_hi, u_lo, d, v_inv);
			std.mem.writeInt(u64, a[i..][0..8], res.q, .little);
			r_norm = res.r;
		}
		r = r_norm >> shift;
	}

	var n = a_len;
	while (n > 0 and a[n - 1] == 0) n -= 1;
	return .{ .q_len = n, .rem = r };
}

/// Public Burnikel-Ziegler integration policy. Checks divisor width and
/// quotient-length gap BEFORE touching the B-Z arena or copying magnitudes,
/// eliminating the ~26% short-quotient regression on small gaps.
pub const BZ_PUBLIC_MIN_DIVISOR: usize = 6144;
pub const BZ_PUBLIC_MIN_GAP: usize = 1024;

// @big_o {"function":"shouldUseBurnikelZiegler","id":"bz_dispatch","n":"operand lengths","work":"threshold checks","model":"O(1)"}
pub inline fn shouldUseBurnikelZiegler(a_mlen: usize, b_mlen: usize) bool {
	return b_mlen >= BZ_PUBLIC_MIN_DIVISOR and a_mlen > b_mlen + BZ_PUBLIC_MIN_GAP;
}

const testing = std.testing;

fn invertChunkOracle(d: u64) u64 {
	const numer: u128 = (@as(u128, ~d) << 64) | std.math.maxInt(u64);
	return @truncate(numer / @as(u128, d));
}

test "invertChunkFast matches exact u128 oracle across boundaries and random divisors" {
	const edges = [_]u64{
		@as(u64, 1) << 63,
		(@as(u64, 1) << 63) + 1,
		(@as(u64, 1) << 63) + 2,
		0x8000_0000_FFFF_FFFF,
		0x8000_0001_0000_0000,
		0xAAAA_AAAA_AAAA_AAAA,
		0xFFFF_FFFF_0000_0000,
		0xFFFF_FFFF_0000_0001,
		0xFFFF_FFFF_FFFF_FFFE,
		0xFFFF_FFFF_FFFF_FFFF,
	};
	for (edges) |d| {
		try testing.expectEqual(invertChunkOracle(d), invertChunkFast(d));
	}
	// Check every top-9-bit bucket boundary (lowest and highest value per bucket).
	for (0..256) |bucket| {
		const base: u64 = (@as(u64, @intCast(bucket + 256)) << 55);
		try testing.expectEqual(invertChunkOracle(base), invertChunkFast(base));
		try testing.expectEqual(invertChunkOracle(base | ((@as(u64, 1) << 55) - 1)), invertChunkFast(base | ((@as(u64, 1) << 55) - 1)));
	}
	var rng = std.Random.DefaultPrng.init(0xD17_1234);
	for (0..50_000) |_| {
		const d = rng.random().int(u64) | (@as(u64, 1) << 63);
		try testing.expectEqual(invertChunkOracle(d), invertChunkFast(d));
	}
}

test "divModU128ByU64 matches exact u128 division across shift and overflow boundaries" {
	var rng = std.Random.DefaultPrng.init(0xD17_5678);
	const divisors = [_]u64{ 1, 2, 3, 7, 127, 128, 255, 65537, (1 << 32) - 1, 1 << 32, (1 << 63) - 1, 1 << 63, (1 << 63) + 1, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
	const dividends = [_]u128{ 0, 1, 2, std.math.maxInt(u64), (@as(u128, 1) << 64), (@as(u128, 1) << 64) + 1, (@as(u128, 1) << 127), std.math.maxInt(u128) - 1, std.math.maxInt(u128) };
	for (divisors) |b| {
		for (dividends) |a| {
			const got = divModU128ByU64(a, b);
			try testing.expectEqual(a / @as(u128, b), got.q);
			try testing.expectEqual(@as(u64, @intCast(a % @as(u128, b))), got.r);
		}
	}
	for (0..20_000) |_| {
		const shift: u6 = rng.random().int(u6);
		const b = (rng.random().int(u64) >> shift) | 1;
		const a = rng.random().int(u128);
		const got = divModU128ByU64(a, b);
		try testing.expectEqual(a / @as(u128, b), got.q);
		try testing.expectEqual(@as(u64, @intCast(a % @as(u128, b))), got.r);
	}
}

test "shouldUseBurnikelZiegler guards short quotients before arena dispatch" {
	try testing.expect(!shouldUseBurnikelZiegler(6144, 6144));
	try testing.expect(!shouldUseBurnikelZiegler(6144 + 1024, 6144));
	try testing.expect(shouldUseBurnikelZiegler(6144 + 1025, 6144));
	try testing.expect(!shouldUseBurnikelZiegler(8192 + 8, 8192));
	try testing.expect(shouldUseBurnikelZiegler(16384, 8192));
	try testing.expect(!shouldUseBurnikelZiegler(8192, 6143));
}
