//! Multiplication dispatch and unequal-length adapters for byte magnitudes.
//! Keeps all intermediate storage in byte slices without typed limb arrays.
const std = @import("std");
const tier3 = @import("tier3.zig");
const fft = @import("fft.zig");

pub const MulStrategy = enum {
	schoolbook,
	karatsuba,
	toom3,
	padded_karatsuba,
	padded_toom3,
	blocked_karatsuba,
	blocked_toom3,
	fft_single,
	fft_crt,
	fft_gold,
};

/// Crossover for 4-wide SIMD ShiftedGold 24-bit FFT over Toom-3.
pub const GOLD_SHIFTED24_THRESHOLD: usize = 49152;

/// Select the multiplication kernel from trimmed unsigned magnitude lengths.
// @big_o {"function":"selectStrategy","id":"dispatch","n":"operand lengths","work":"threshold comparisons","model":"O(1)"}
pub fn selectStrategy(a_len: usize, b_len: usize, has_fft_alloc: bool) MulStrategy {
	if (a_len == 0 or b_len == 0) return .schoolbook;
	const shorter = @min(a_len, b_len);
	const longer = @max(a_len, b_len);
	if (has_fft_alloc and shorter >= GOLD_SHIFTED24_THRESHOLD and shorter <= fft.GOLD_24BIT_MAX_SHORTER_BYTES and a_len + b_len <= fft.GOLD_MAX_FFT_COMBINED_LEN) {
		return .fft_gold;
	}
	if (has_fft_alloc and a_len == b_len and a_len >= tier3.FFT_CRT_THRESHOLD and a_len + b_len <= fft.MAX_FFT_CRT_COMBINED_LEN) {
		return .fft_crt;
	}
	if (has_fft_alloc and a_len == b_len and a_len >= tier3.FFT_THRESHOLD and a_len + b_len <= fft.MAX_FFT_COMBINED_LEN) {
		return .fft_single;
	}
	if (a_len == b_len) {
		if (a_len >= tier3.TOOM3_THRESHOLD) return .toom3;
		if (a_len >= tier3.KARATSUBA_THRESHOLD) return .karatsuba;
		return .schoolbook;
	}
	if (shorter < tier3.KARATSUBA_THRESHOLD) return .schoolbook;
	if (longer / shorter >= 2) {
		return if (shorter >= tier3.TOOM3_THRESHOLD) .blocked_toom3 else .blocked_karatsuba;
	}
	return if (longer >= tier3.TOOM3_THRESHOLD) .padded_toom3 else .padded_karatsuba;
}

pub fn blockedKaratsubaScratchNeed(short_len: usize) usize {
	return 3 * short_len + tier3.karatsubaScratchNeed(short_len);
}

pub fn paddedScratchNeed(long_len: usize, use_toom3: bool) usize {
	const sub = if (use_toom3) tier3.toom3ScratchNeed(long_len) else tier3.karatsubaScratchNeed(long_len);
	return 3 * long_len + sub;
}

/// Scratch bytes required by `mulRawBlip` for the selected strategy.
pub fn scratchNeed(a_len: usize, b_len: usize, has_fft_alloc: bool) usize {
	const shorter = @min(a_len, b_len);
	const longer = @max(a_len, b_len);
	return switch (selectStrategy(a_len, b_len, has_fft_alloc)) {
		.schoolbook, .fft_single, .fft_crt, .fft_gold => 0,
		.karatsuba => tier3.karatsubaScratchNeed(longer),
		.toom3 => tier3.toom3ScratchNeed(longer),
		.blocked_toom3 => tier3.blockedScratchNeed(shorter),
		.blocked_karatsuba => blockedKaratsubaScratchNeed(shorter),
		.padded_karatsuba => paddedScratchNeed(longer, false),
		.padded_toom3 => paddedScratchNeed(longer, true),
	};
}

/// Conservative upper bound on scratch when signed operands may shrink by 1 byte
/// after sign-padding or two's-complement negation.
pub fn conservativeScratchNeed(a_pay_len: usize, b_pay_len: usize, a_neg: bool, b_neg: bool, has_fft_alloc: bool) usize {
	var need = scratchNeed(a_pay_len, b_pay_len, has_fft_alloc);
	if (a_neg and a_pay_len > 1) {
		need = @max(need, scratchNeed(a_pay_len - 1, b_pay_len, has_fft_alloc));
	}
	if (b_neg and b_pay_len > 1) {
		need = @max(need, scratchNeed(a_pay_len, b_pay_len - 1, has_fft_alloc));
	}
	if (a_neg and b_neg and a_pay_len > 1 and b_pay_len > 1) {
		need = @max(need, scratchNeed(a_pay_len - 1, b_pay_len - 1, has_fft_alloc));
	}
	return need;
}

/// Multiply unequal magnitudes in balanced Karatsuba blocks of `shorter.len`.
// @big_o {"function":"mulBlockedKaratsuba","id":"blocked_k","n":"operand bytes","work":"karatsuba blocks","model":"O(longer * shorter^0.585)"}
pub fn mulBlockedKaratsuba(a: []const u8, b: []const u8, out: []u8, scratch: []u8) void {
	const longer = if (a.len >= b.len) a else b;
	const shorter = if (a.len >= b.len) b else a;
	const n = shorter.len;
	std.debug.assert(out.len >= a.len + b.len);
	@memset(out[0 .. a.len + b.len], 0);
	if (n == 0) return;
	std.debug.assert(scratch.len >= blockedKaratsubaScratchNeed(n));
	const padded = scratch[0..n];
	const product = scratch[n .. 3 * n];
	const work = scratch[3 * n ..];
	var offset: usize = 0;
	while (offset < longer.len) : (offset += n) {
		const count = @min(n, longer.len - offset);
		const block = longer[offset..][0..count];
		if (count < n and count <= @sizeOf(u64) and n >= @sizeOf(u64)) {
			var factor: u64 = 0;
			for (block, 0..) |byte, index| factor |= @as(u64, byte) << @as(u6, @intCast(8 * index));
			const length = tier3.mulMagnitudeByU64(shorter, n, factor, product);
			tier3.addUnsignedInPlace(out[offset .. a.len + b.len], product[0..length]);
			continue;
		}
		const balanced = if (count == n) block else blk: {
			@memcpy(padded[0..count], block);
			@memset(padded[count..], 0);
			break :blk padded;
		};
		@memset(product, 0);
		tier3.mulKaratsuba(balanced, shorter, product, work);
		tier3.addUnsignedInPlace(out[offset .. a.len + b.len], product[0 .. count + n]);
	}
}

/// Multiply near-equal magnitudes (`shorter >= KARATSUBA_THRESHOLD`, ratio < 2:1)
/// by zero-padding the shorter operand to `longer.len`.
// @big_o {"function":"mulPaddedSubquadratic","id":"padded","n":"longer operand bytes","work":"sub-quadratic multiply","model":"O(n^1.585)"}
pub fn mulPaddedSubquadratic(comptime use_toom3: bool, a: []const u8, b: []const u8, out: []u8, scratch: []u8) void {
	const longer = if (a.len >= b.len) a else b;
	const shorter = if (a.len >= b.len) b else a;
	const n = longer.len;
	std.debug.assert(out.len >= a.len + b.len);
	std.debug.assert(scratch.len >= paddedScratchNeed(n, use_toom3));
	const padded = scratch[0..n];
	@memcpy(padded[0..shorter.len], shorter);
	@memset(padded[shorter.len..n], 0);
	const prod = scratch[n .. 3 * n];
	const work = scratch[3 * n ..];
	@memset(prod, 0);
	if (use_toom3) {
		tier3.mulToom3(longer, padded, prod, work);
	} else {
		tier3.mulKaratsuba(longer, padded, prod, work);
	}
	@memcpy(out[0 .. a.len + b.len], prod[0 .. a.len + b.len]);
}

const testing = std.testing;

test "mul strategy classifies equal, near-equal, blocked and FFT shapes" {
	const Case = struct { a: usize, b: usize, fft_ok: bool, want: MulStrategy };
	const cases = [_]Case{
		.{ .a = 0, .b = 1000, .fft_ok = true, .want = .schoolbook },
		.{ .a = 383, .b = 383, .fft_ok = true, .want = .schoolbook },
		.{ .a = 384, .b = 384, .fft_ok = true, .want = .karatsuba },
		.{ .a = 2047, .b = 2047, .fft_ok = true, .want = .karatsuba },
		.{ .a = 2048, .b = 2048, .fft_ok = true, .want = .toom3 },
		.{ .a = 384, .b = 385, .fft_ok = true, .want = .padded_karatsuba },
		.{ .a = 600, .b = 500, .fft_ok = true, .want = .padded_karatsuba },
		.{ .a = 2048, .b = 2049, .fft_ok = true, .want = .padded_toom3 },
		.{ .a = 4096, .b = 3000, .fft_ok = true, .want = .padded_toom3 },
		.{ .a = 4096, .b = 600, .fft_ok = true, .want = .blocked_karatsuba },
		.{ .a = 600, .b = 4096, .fft_ok = true, .want = .blocked_karatsuba },
		.{ .a = 8192, .b = 2048, .fft_ok = true, .want = .blocked_toom3 },
		.{ .a = 100, .b = 4096, .fft_ok = true, .want = .schoolbook },
		.{ .a = 65536, .b = 65536, .fft_ok = true, .want = .fft_gold },
		.{ .a = 131072, .b = 131072, .fft_ok = true, .want = .fft_gold },
		.{ .a = 131072, .b = 131073, .fft_ok = true, .want = .fft_gold },
		.{ .a = 131072, .b = 131072, .fft_ok = false, .want = .toom3 },
	};
	for (cases) |c| {
		try testing.expectEqual(c.want, selectStrategy(c.a, c.b, c.fft_ok));
	}
}

test "padded and blocked Karatsuba adapters match GMP across unequal widths" {
	const gmp = @import("gmp_test_support");
	var rng = std.Random.DefaultPrng.init(0xD15A_7C41);
	const pairs = [_][2]usize{
		.{ 384, 385 },
		.{ 400, 500 },
		.{ 2047, 2048 },
		.{ 2048, 2049 },
		.{ 2100, 3000 },
		.{ 384, 768 },
		.{ 384, 769 },
		.{ 500, 1200 },
		.{ 500, 1007 },
	};
	for (pairs) |pair| {
		const a = try testing.allocator.alloc(u8, pair[0]);
		defer testing.allocator.free(a);
		const b = try testing.allocator.alloc(u8, pair[1]);
		defer testing.allocator.free(b);
		const expected = try testing.allocator.alloc(u8, a.len + b.len);
		defer testing.allocator.free(expected);
		const actual = try testing.allocator.alloc(u8, a.len + b.len + 2);
		defer testing.allocator.free(actual);
		const need = scratchNeed(a.len, b.len, false);
		const work = try testing.allocator.alloc(u8, need + 2);
		defer testing.allocator.free(work);
		for (0..3) |pattern| {
			if (pattern == 0) {
				rng.random().bytes(a);
				rng.random().bytes(b);
			} else if (pattern == 1) {
				@memset(a, 0xFF);
				@memset(b, 0xFF);
			} else {
				@memset(a, 0);
				@memset(b, 0);
				a[0] = 0x80;
				a[a.len - 1] = 0xFF;
				b[0] = 0x01;
				b[b.len - 1] = 0x7F;
			}
			const exp_len = try gmp.product(a, b, expected);
			for (0..2) |rev| {
				const lhs = if (rev == 0) a else b;
				const rhs = if (rev == 0) b else a;
				@memset(actual, 0xa5);
				@memset(work, 0xa5);
				const strat = selectStrategy(lhs.len, rhs.len, false);
				switch (strat) {
					.padded_karatsuba => mulPaddedSubquadratic(false, lhs, rhs, actual[1 .. actual.len - 1], work[1 .. work.len - 1]),
					.padded_toom3 => mulPaddedSubquadratic(true, lhs, rhs, actual[1 .. actual.len - 1], work[1 .. work.len - 1]),
					.blocked_karatsuba => mulBlockedKaratsuba(lhs, rhs, actual[1 .. actual.len - 1], work[1 .. work.len - 1]),
					else => unreachable,
				}
				var got_len: usize = a.len + b.len;
				while (got_len > 0 and actual[1 + got_len - 1] == 0) got_len -= 1;
				try testing.expectEqualSlices(u8, expected[0..exp_len], actual[1..][0..got_len]);
				try testing.expectEqual(@as(u8, 0xa5), actual[0]);
				try testing.expectEqual(@as(u8, 0xa5), actual[actual.len - 1]);
				try testing.expectEqual(@as(u8, 0xa5), work[0]);
				try testing.expectEqual(@as(u8, 0xa5), work[work.len - 1]);
			}
		}
	}
}

fn mpFromSignedMag(dst: *@import("bignum.zig").Mp, mag: []const u8, neg: bool) !void {
	var len = mag.len;
	while (len > 0 and mag[len - 1] == 0) len -= 1;
	if (len == 0) {
		try dst.setI64(0);
		return;
	}
	const buf = try testing.allocator.alloc(u8, len + 16);
	defer testing.allocator.free(buf);
	const pay = buf[12 .. 12 + len + 1];
	@memcpy(pay[0..len], mag[0..len]);
	var pay_len = len;
	if (neg) {
		tier3.negateInPlace(pay[0..len]);
		if ((pay[len - 1] & 0x80) == 0) {
			pay[len] = 0xFF;
			pay_len = len + 1;
		}
	} else if ((pay[len - 1] & 0x80) != 0) {
		pay[len] = 0x00;
		pay_len = len + 1;
	}
	const canon = tier3.canonicalLen(pay[0..pay_len]);
	var hdr: [12]u8 = undefined;
	const hlen = try tier3.writeHeader(&hdr, canon);
	@memcpy(buf[12 - hlen .. 12], hdr[0..hlen]);
	try dst.setBytes(buf[12 - hlen .. 12 + canon]);
}

test "Mp.mul matches GMP across sign-padding boundaries, unequal widths and aliasing" {
	const Mp = @import("bignum.zig").Mp;
	const gmp = @import("gmp_test_support");
	var rng = std.Random.DefaultPrng.init(0x5164_F00D);
	const shapes = [_][2]usize{
		.{ 8, 8 }, .{ 9, 9 }, .{ 12, 12 }, .{ 15, 15 }, .{ 8, 16 }, .{ 8, 64 },
		.{ 16, 16 }, .{ 17, 17 }, .{ 23, 23 }, .{ 24, 24 }, .{ 25, 25 },
		.{ 31, 31 }, .{ 16, 32 }, .{ 32, 32 }, .{ 33, 33 }, .{ 48, 48 },
		.{ 64, 64 }, .{ 96, 96 }, .{ 127, 127 }, .{ 128, 128 }, .{ 129, 129 },
		.{ 128, 256 }, .{ 192, 192 }, .{ 257, 257 },
		.{ 384, 384 }, .{ 384, 500 }, .{ 512, 512 }, .{ 2048, 2048 }, .{ 2048, 2500 },
	};
	var a = Mp.init(testing.allocator);
	defer a.deinit();
	var b = Mp.init(testing.allocator);
	defer b.deinit();
	var r = Mp.init(testing.allocator);
	defer r.deinit();
	var want = Mp.init(testing.allocator);
	defer want.deinit();
	defer tier3.releaseMulScratch();

	for (shapes) |shape| {
		const am = try testing.allocator.alloc(u8, shape[0]);
		defer testing.allocator.free(am);
		const bm = try testing.allocator.alloc(u8, shape[1]);
		defer testing.allocator.free(bm);
		const exp_mag = try testing.allocator.alloc(u8, shape[0] + shape[1]);
		defer testing.allocator.free(exp_mag);
		rng.random().bytes(am);
		rng.random().bytes(bm);
		// Force MSB=1 on a and MSB=0 on b to trigger the 1-byte sign-padding mismatch.
		am[am.len - 1] |= 0x80;
		bm[bm.len - 1] = (bm[bm.len - 1] & 0x7F) | 0x40;
		const exp_len = try gmp.product(am, bm, exp_mag);
		for ([_]bool{ false, true }) |a_neg| {
			for ([_]bool{ false, true }) |b_neg| {
				try mpFromSignedMag(&a, am, a_neg);
				try mpFromSignedMag(&b, bm, b_neg);
				try mpFromSignedMag(&want, exp_mag[0..exp_len], a_neg != b_neg);
				try r.mul(&a, &b);
				try testing.expectEqualSlices(u8, want.bytes(), r.bytes());
				// Test r == a aliasing.
				var aliased = Mp.init(testing.allocator);
				defer aliased.deinit();
				try aliased.setBytes(a.bytes());
				try aliased.mul(&aliased, &b);
				try testing.expectEqualSlices(u8, want.bytes(), aliased.bytes());
			}
		}
		// Test squaring aliasing (r == a == b).
		const sq_mag = try testing.allocator.alloc(u8, 2 * shape[0]);
		defer testing.allocator.free(sq_mag);
		const sq_len = try gmp.product(am, am, sq_mag);
		try mpFromSignedMag(&want, sq_mag[0..sq_len], false);
		try mpFromSignedMag(&a, am, true);
		try a.mul(&a, &a);
		try testing.expectEqualSlices(u8, want.bytes(), a.bytes());
	}
}
