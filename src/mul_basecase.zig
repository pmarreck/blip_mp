//! Fast portable byte-buffer multiplication basecase and unsigned carry loops.
//! Uses 4-row sliding-window addmul_4 over LE byte buffers (no stored limb
//! arrays) and widens carries to avoid Zig 0.16 @addWithOverflow stack spills.
const std = @import("std");

inline fn readU64Ptr(ptr: [*]const u8, word_idx: usize) u64 {
	return std.mem.readInt(u64, ptr[word_idx * 8 ..][0..8], .little);
}

inline fn writeU64Ptr(ptr: [*]u8, word_idx: usize, val: u64) void {
	std.mem.writeInt(u64, ptr[word_idx * 8 ..][0..8], val, .little);
}

fn mulU64NoAlias(
	noalias a_ptr: [*]const u8,
	a_n: usize,
	noalias b_ptr: [*]const u8,
	b_n: usize,
	noalias r_ptr: [*]u8,
) void {
	// Row 0: mul_1 initializes r[0 .. b_n + 1] without any prior memset.
	const a0_init = readU64Ptr(a_ptr, 0);
	if (a0_init == 0) {
		@memset(r_ptr[0 .. (b_n + 1) * 8], 0);
	} else {
		var carry: u64 = 0;
		for (0..b_n) |j| {
			const p: u128 = @as(u128, a0_init) * @as(u128, readU64Ptr(b_ptr, j)) + @as(u128, carry);
			writeU64Ptr(r_ptr, j, @truncate(p));
			carry = @truncate(p >> 64);
		}
		writeU64Ptr(r_ptr, b_n, carry);
	}

	var i: usize = 1;

	// 4-row sliding-window addmul_4: 4 multiplies per b[j] load and r[i+j] load/store.
	// Max term: (B-1)^2 + (B-1) + (B-1) = B^2 - 1 <= maxInt(u128), overflow-free.
	while (i + 4 <= a_n) : (i += 4) {
		const a0: u128 = readU64Ptr(a_ptr, i);
		const a1: u128 = readU64Ptr(a_ptr, i + 1);
		const a2: u128 = readU64Ptr(a_ptr, i + 2);
		const a3: u128 = readU64Ptr(a_ptr, i + 3);
		var c0: u64 = 0;
		var c1: u64 = 0;
		var c2: u64 = 0;
		var c3: u64 = 0;
		const r_row = r_ptr + i * 8;
		for (0..b_n) |j| {
			const bj: u128 = readU64Ptr(b_ptr, j);
			const p0: u128 = a0 * bj + @as(u128, readU64Ptr(r_row, j)) + @as(u128, c0);
			writeU64Ptr(r_row, j, @truncate(p0));
			const p1: u128 = a1 * bj + @as(u128, c1) + (p0 >> 64);
			c0 = @truncate(p1);
			const p2: u128 = a2 * bj + @as(u128, c2) + (p1 >> 64);
			c1 = @truncate(p2);
			const p3: u128 = a3 * bj + @as(u128, c3) + (p2 >> 64);
			c2 = @truncate(p3);
			c3 = @truncate(p3 >> 64);
		}
		writeU64Ptr(r_row, b_n, c0);
		writeU64Ptr(r_row, b_n + 1, c1);
		writeU64Ptr(r_row, b_n + 2, c2);
		writeU64Ptr(r_row, b_n + 3, c3);
	}

	// 2-row sliding-window addmul_2.
	if (i + 2 <= a_n) {
		const a0: u128 = readU64Ptr(a_ptr, i);
		const a1: u128 = readU64Ptr(a_ptr, i + 1);
		var c0: u64 = 0;
		var c1: u64 = 0;
		const r_row = r_ptr + i * 8;
		for (0..b_n) |j| {
			const bj: u128 = readU64Ptr(b_ptr, j);
			const p0: u128 = a0 * bj + @as(u128, readU64Ptr(r_row, j)) + @as(u128, c0);
			writeU64Ptr(r_row, j, @truncate(p0));
			const p1: u128 = a1 * bj + @as(u128, c1) + (p0 >> 64);
			c0 = @truncate(p1);
			c1 = @truncate(p1 >> 64);
		}
		writeU64Ptr(r_row, b_n, c0);
		writeU64Ptr(r_row, b_n + 1, c1);
		i += 2;
	}

	// Final odd row: addmul_1.
	if (i < a_n) {
		const a0: u128 = readU64Ptr(a_ptr, i);
		var carry: u64 = 0;
		const r_row = r_ptr + i * 8;
		if (a0 != 0) {
			for (0..b_n) |j| {
				const p: u128 = a0 * @as(u128, readU64Ptr(b_ptr, j)) + @as(u128, readU64Ptr(r_row, j)) + @as(u128, carry);
				writeU64Ptr(r_row, j, @truncate(p));
				carry = @truncate(p >> 64);
			}
		}
		writeU64Ptr(r_row, b_n, carry);
	}
}

/// Multiply 8-byte-aligned LE byte buffers `a` and `b` into non-overlapping `r`.
// @big_o {"function":"mulMagnitudesU64Fast","id":"mul_u64","n":"operand bytes","work":"64-bit word multiplies","model":"O(a*b)"}
pub fn mulMagnitudesU64Fast(a: []const u8, b: []const u8, r: []u8) void {
	std.debug.assert(a.len % 8 == 0 and b.len % 8 == 0);
	std.debug.assert(r.len >= a.len + b.len);
	if (a.len == 0 or b.len == 0) {
		@memset(r[0 .. a.len + b.len], 0);
		return;
	}
	// Make the inner loop the longer operand for fewer outer passes.
	if (a.len <= b.len) {
		mulU64NoAlias(a.ptr, a.len / 8, b.ptr, b.len / 8, r.ptr);
	} else {
		mulU64NoAlias(b.ptr, b.len / 8, a.ptr, a.len / 8, r.ptr);
	}
}

inline fn readSmallTailU64(bytes: []const u8) u64 {
	std.debug.assert(bytes.len <= 8);
	var tmp: [8]u8 = .{0} ** 8;
	@memcpy(tmp[0..bytes.len], bytes);
	return std.mem.readInt(u64, &tmp, .little);
}

/// Multiply-add `r[0..r_len] += factor * x[0..x.len]` where `factor` fits in u64.
fn addMulScalarBytes(r: []u8, x: []const u8, factor: u64) void {
	if (factor == 0 or x.len == 0) return;
	const x_aligned = x.len & ~@as(usize, 7);
	var carry: u64 = 0;
	var i: usize = 0;
	while (i < x_aligned) : (i += 8) {
		const xv = std.mem.readInt(u64, x[i..][0..8], .little);
		const rv = std.mem.readInt(u64, r[i..][0..8], .little);
		const p: u128 = @as(u128, xv) * @as(u128, factor) + @as(u128, rv) + @as(u128, carry);
		std.mem.writeInt(u64, r[i..][0..8], @truncate(p), .little);
		carry = @truncate(p >> 64);
	}
	if (i < x.len) {
		const x_tail = readSmallTailU64(x[i..]);
		const rem = r.len - i;
		if (rem >= 8) {
			const rv = std.mem.readInt(u64, r[i..][0..8], .little);
			const p: u128 = @as(u128, x_tail) * @as(u128, factor) + @as(u128, rv) + @as(u128, carry);
			std.mem.writeInt(u64, r[i..][0..8], @truncate(p), .little);
			carry = @truncate(p >> 64);
			i += 8;
		} else {
			const rv = readSmallTailU64(r[i..]);
			const p: u128 = @as(u128, x_tail) * @as(u128, factor) + @as(u128, rv) + @as(u128, carry);
			var tmp: [8]u8 = undefined;
			std.mem.writeInt(u64, &tmp, @truncate(p), .little);
			@memcpy(r[i..], tmp[0..rem]);
			return;
		}
	}
	while (carry != 0 and i + 8 <= r.len) : (i += 8) {
		const rv = std.mem.readInt(u64, r[i..][0..8], .little);
		const s: u128 = @as(u128, rv) + @as(u128, carry);
		std.mem.writeInt(u64, r[i..][0..8], @truncate(s), .little);
		carry = @truncate(s >> 64);
	}
	if (carry != 0 and i < r.len) {
		const rem = r.len - i;
		const rv = readSmallTailU64(r[i..]);
		const s: u128 = @as(u128, rv) + @as(u128, carry);
		var tmp: [8]u8 = undefined;
		std.mem.writeInt(u64, &tmp, @truncate(s), .little);
		@memcpy(r[i..], tmp[0..rem]);
	}
}

/// Multiply arbitrary-length LE byte buffers by running the branchless 4-row
/// aligned core on `floor(a/8)*8 x floor(b/8)*8` and folding at most two
/// single-u64 tail stripes.
// @big_o {"function":"mulMagnitudesUnalignedFast","id":"mul_unaligned","n":"operand bytes","work":"64-bit word multiplies","model":"O(a*b)"}
pub fn mulMagnitudesUnalignedFast(a: []const u8, b: []const u8, r: []u8) void {
	std.debug.assert(r.len >= a.len + b.len);
	const out_len = a.len + b.len;
	if (a.len == 0 or b.len == 0) {
		@memset(r[0..out_len], 0);
		return;
	}
	const a_al = a.len & ~@as(usize, 7);
	const b_al = b.len & ~@as(usize, 7);
	if (a_al > 0 and b_al > 0) {
		mulMagnitudesU64Fast(a[0..a_al], b[0..b_al], r[0 .. a_al + b_al]);
		@memset(r[a_al + b_al .. out_len], 0);
	} else {
		@memset(r[0..out_len], 0);
	}
	if (a.len > a_al) {
		const a_tail = readSmallTailU64(a[a_al..]);
		addMulScalarBytes(r[a_al..out_len], b, a_tail);
	}
	if (b.len > b_al and a_al > 0) {
		const b_tail = readSmallTailU64(b[b_al..]);
		addMulScalarBytes(r[b_al..out_len], a[0..a_al], b_tail);
	}
}

/// target += add (unsigned LE bytes) using widened u256/u64 carry chains
/// without @addWithOverflow stack spills.
// @big_o {"function":"addUnsignedInPlaceFast","id":"add_inplace","n":"operand bytes","work":"chunks added","model":"O(n)"}
pub fn addUnsignedInPlaceFast(target: []u8, add: []const u8) void {
	std.debug.assert(add.len <= target.len);
	var carry: u64 = 0;
	var i: usize = 0;
	const end32 = add.len & ~@as(usize, 31);
	while (i < end32) : (i += 32) {
		const tv: u256 = std.mem.readInt(u256, target[i..][0..32], .little);
		const av: u256 = std.mem.readInt(u256, add[i..][0..32], .little);
		const s: u257 = @as(u257, tv) + @as(u257, av) + @as(u257, carry);
		std.mem.writeInt(u256, target[i..][0..32], @truncate(s), .little);
		carry = @intCast(s >> 256);
	}
	const end8 = add.len & ~@as(usize, 7);
	while (i < end8) : (i += 8) {
		const tv: u64 = std.mem.readInt(u64, target[i..][0..8], .little);
		const av: u64 = std.mem.readInt(u64, add[i..][0..8], .little);
		const s: u128 = @as(u128, tv) + @as(u128, av) + @as(u128, carry);
		std.mem.writeInt(u64, target[i..][0..8], @truncate(s), .little);
		carry = @truncate(s >> 64);
	}
	while (i < add.len) : (i += 1) {
		const sum: u16 = @as(u16, target[i]) + @as(u16, add[i]) + @as(u16, @intCast(carry));
		target[i] = @truncate(sum);
		carry = sum >> 8;
	}
	while (i + 8 <= target.len and carry != 0) : (i += 8) {
		const tv: u64 = std.mem.readInt(u64, target[i..][0..8], .little);
		const s: u128 = @as(u128, tv) + @as(u128, carry);
		std.mem.writeInt(u64, target[i..][0..8], @truncate(s), .little);
		carry = @truncate(s >> 64);
	}
	while (i < target.len and carry != 0) : (i += 1) {
		const sum: u16 = @as(u16, target[i]) + @as(u16, @intCast(carry));
		target[i] = @truncate(sum);
		carry = sum >> 8;
	}
}

/// target -= sub (unsigned LE bytes, caller guarantees target >= sub) using
/// widened u256/u64 borrow chains without @subWithOverflow stack spills.
// @big_o {"function":"subUnsignedInPlaceFast","id":"sub_inplace","n":"operand bytes","work":"chunks subtracted","model":"O(n)"}
pub fn subUnsignedInPlaceFast(target: []u8, sub: []const u8) void {
	std.debug.assert(sub.len <= target.len);
	var borrow: u64 = 0;
	var i: usize = 0;
	const end32 = sub.len & ~@as(usize, 31);
	while (i < end32) : (i += 32) {
		const tv: u256 = std.mem.readInt(u256, target[i..][0..32], .little);
		const sv: u256 = std.mem.readInt(u256, sub[i..][0..32], .little);
		const sub_total: u257 = @as(u257, sv) + @as(u257, borrow);
		const diff: u257 = (@as(u257, 1) << 256) + @as(u257, tv) - sub_total;
		std.mem.writeInt(u256, target[i..][0..32], @truncate(diff), .little);
		borrow = 1 - @as(u64, @intCast(diff >> 256));
	}
	const end8 = sub.len & ~@as(usize, 7);
	while (i < end8) : (i += 8) {
		const tv: u64 = std.mem.readInt(u64, target[i..][0..8], .little);
		const sv: u64 = std.mem.readInt(u64, sub[i..][0..8], .little);
		const sub_total: u128 = @as(u128, sv) + @as(u128, borrow);
		const diff: u128 = (@as(u128, 1) << 64) + @as(u128, tv) - sub_total;
		std.mem.writeInt(u64, target[i..][0..8], @truncate(diff), .little);
		borrow = 1 - @as(u64, @truncate(diff >> 64));
	}
	while (i < sub.len) : (i += 1) {
		const diff: i32 = @as(i32, target[i]) - @as(i32, sub[i]) - @as(i32, @intCast(borrow));
		target[i] = @truncate(@as(u32, @bitCast(diff)) & 0xFF);
		borrow = if (diff < 0) 1 else 0;
	}
	while (i + 8 <= target.len and borrow != 0) : (i += 8) {
		const tv: u64 = std.mem.readInt(u64, target[i..][0..8], .little);
		const next_b: u64 = @intFromBool(tv < borrow);
		std.mem.writeInt(u64, target[i..][0..8], tv -% borrow, .little);
		borrow = next_b;
	}
	while (i < target.len and borrow != 0) : (i += 1) {
		const diff: i32 = @as(i32, target[i]) - @as(i32, @intCast(borrow));
		target[i] = @truncate(@as(u32, @bitCast(diff)) & 0xFF);
		borrow = if (diff < 0) 1 else 0;
	}
}

/// Fixed-length unsigned sum `out = a + b`, returning carry-out bit (0 or 1).
// @big_o {"function":"addUnsignedFixedLenFast","id":"add_fixed","n":"operand bytes","work":"chunks added","model":"O(n)"}
pub fn addUnsignedFixedLenFast(a: []const u8, b: []const u8, out: []u8) u8 {
	std.debug.assert(out.len >= a.len and out.len >= b.len);
	const longer = if (a.len >= b.len) a else b;
	const shorter = if (a.len >= b.len) b else a;
	var carry: u64 = 0;
	var i: usize = 0;
	const end32 = shorter.len & ~@as(usize, 31);
	while (i < end32) : (i += 32) {
		const av: u256 = std.mem.readInt(u256, longer[i..][0..32], .little);
		const bv: u256 = std.mem.readInt(u256, shorter[i..][0..32], .little);
		const s: u257 = @as(u257, av) + @as(u257, bv) + @as(u257, carry);
		std.mem.writeInt(u256, out[i..][0..32], @truncate(s), .little);
		carry = @intCast(s >> 256);
	}
	const end8 = shorter.len & ~@as(usize, 7);
	while (i < end8) : (i += 8) {
		const av: u64 = std.mem.readInt(u64, longer[i..][0..8], .little);
		const bv: u64 = std.mem.readInt(u64, shorter[i..][0..8], .little);
		const s: u128 = @as(u128, av) + @as(u128, bv) + @as(u128, carry);
		std.mem.writeInt(u64, out[i..][0..8], @truncate(s), .little);
		carry = @truncate(s >> 64);
	}
	while (i < shorter.len) : (i += 1) {
		const sum: u16 = @as(u16, longer[i]) + @as(u16, shorter[i]) + @as(u16, @intCast(carry));
		out[i] = @truncate(sum);
		carry = sum >> 8;
	}
	while (i + 8 <= longer.len) : (i += 8) {
		const av: u64 = std.mem.readInt(u64, longer[i..][0..8], .little);
		const s: u128 = @as(u128, av) + @as(u128, carry);
		std.mem.writeInt(u64, out[i..][0..8], @truncate(s), .little);
		carry = @truncate(s >> 64);
	}
	while (i < longer.len) : (i += 1) {
		const sum: u16 = @as(u16, longer[i]) + @as(u16, @intCast(carry));
		out[i] = @truncate(sum);
		carry = sum >> 8;
	}
	@memset(out[i..], 0);
	return @intCast(carry);
}

const testing = std.testing;

test "mulMagnitudesU64Fast and UnalignedFast match GMP across row counts and carry chains" {
	const gmp = @import("gmp_test_support");
	var rng = std.Random.DefaultPrng.init(0xA444_1234);
	// Cover every a_n mod 4 (1,2,3,4,5,6,7,8,9,16,32 words) and unaligned tails (1..7 bytes),
	// including off-grid widths around 8-byte and dispatch boundaries.
	const sizes = [_]usize{ 1, 2, 7, 8, 9, 12, 15, 16, 17, 23, 24, 25, 31, 32, 33, 40, 48, 56, 64, 72, 73, 96, 127, 128, 129, 192, 255, 256, 257 };
	for (sizes) |sa| {
		for ([_]usize{ sa, 8, 16, 24, 33, 64 }) |sb| {
			const a = try testing.allocator.alloc(u8, sa);
			defer testing.allocator.free(a);
			const b = try testing.allocator.alloc(u8, sb);
			defer testing.allocator.free(b);
			const expected = try testing.allocator.alloc(u8, sa + sb);
			defer testing.allocator.free(expected);
			const actual = try testing.allocator.alloc(u8, sa + sb + 2);
			defer testing.allocator.free(actual);
			for (0..3) |pat| {
				if (pat == 0) {
					rng.random().bytes(a);
					rng.random().bytes(b);
				} else if (pat == 1) {
					@memset(a, 0xFF);
					@memset(b, 0xFF);
				} else {
					@memset(a, 0);
					@memset(b, 0xFF);
					a[0] = 0x00;
					a[a.len - 1] = 0x80;
				}
				const exp_len = try gmp.product(a, b, expected);
				@memset(actual, 0xa5);
				if (sa % 8 == 0 and sb % 8 == 0) {
					mulMagnitudesU64Fast(a, b, actual[1 .. actual.len - 1]);
				} else {
					mulMagnitudesUnalignedFast(a, b, actual[1 .. actual.len - 1]);
				}
				var got_len = sa + sb;
				while (got_len > 0 and actual[1 + got_len - 1] == 0) got_len -= 1;
				try testing.expectEqualSlices(u8, expected[0..exp_len], actual[1..][0..got_len]);
				try testing.expectEqual(@as(u8, 0xa5), actual[0]);
				try testing.expectEqual(@as(u8, 0xa5), actual[actual.len - 1]);
			}
		}
	}
}

test "addUnsignedInPlaceFast and subUnsignedInPlaceFast round-trip across 32-byte boundaries" {
	var rng = std.Random.DefaultPrng.init(0xADD5_0B51);
	for ([_]usize{ 1, 7, 8, 9, 31, 32, 33, 64, 65, 128, 257 }) |n| {
		const target = try testing.allocator.alloc(u8, n + 16);
		defer testing.allocator.free(target);
		const orig = try testing.allocator.alloc(u8, n + 16);
		defer testing.allocator.free(orig);
		const delta = try testing.allocator.alloc(u8, n);
		defer testing.allocator.free(delta);
		for (0..2) |pat| {
			if (pat == 0) {
				rng.random().bytes(orig[0..n]);
				@memset(orig[n..], 0);
				rng.random().bytes(delta);
			} else {
				@memset(orig[0..n], 0xFF);
				@memset(orig[n..], 0);
				@memset(delta, 0xFF);
			}
			@memcpy(target, orig);
			addUnsignedInPlaceFast(target, delta);
			subUnsignedInPlaceFast(target, delta);
			try testing.expectEqualSlices(u8, orig, target);
		}
	}
}
