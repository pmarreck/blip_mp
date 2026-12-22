//! Fast modular inverse over canonical little-endian magnitude byte buffers.
//! Uses register-resident Lehmer for <= 128-bit moduli and a 124-bit window
//! with u64 2x2 matrices + single-pass linear combinations for larger moduli.
//! Storage audit invariant: all buffers are `[]u8` / `[N]u8`; multi-byte reads
//! and writes go exclusively through `std.mem.readInt` / `std.mem.writeInt`.

const std = @import("std");
const div_fast = @import("div_fast.zig");
const tier3 = @import("tier3.zig");

const STACK_MAX_WORDS: usize = 64; // 512 bytes = 4096 bits stack-only
const STACK_STRIDE: usize = STACK_MAX_WORDS * 8;

inline fn readU64(buf: [*]const u8, idx: usize) u64 {
	return std.mem.readInt(u64, (buf + idx * 8)[0..8], .little);
}

inline fn writeU64(buf: [*]u8, idx: usize, v: u64) void {
	std.mem.writeInt(u64, (buf + idx * 8)[0..8], v, .little);
}

const LehmerMatrix = struct {
	a: u64,
	b: u64,
	c: u64,
	d: u64,
	parity_even: bool,
	steps: usize,
};

/// 62-bit Knuth-Lehmer inner loop with Jebelean's division-free stopping test
/// and zero-division fast paths for quotients q = 1, 2, 3 (~68% of EEA steps).
inline fn lehmerStep62(u_init: u64, v_init: u64) LehmerMatrix {
	var u = u_init;
	var v = v_init;
	var aa: u64 = 1;
	var bb: u64 = 0;
	var cc: u64 = 0;
	var dd: u64 = 1;
	var parity_even = true;
	var steps: usize = 0;
	const cap: u64 = @as(u64, 1) << 62;

	while (v != 0) {
		var q: u64 = undefined;
		var new_v: u64 = undefined;
		const d1 = u - v;
		if (d1 < v) {
			q = 1;
			new_v = d1;
		} else {
			const d2 = d1 - v;
			if (d2 < v) {
				q = 2;
				new_v = d2;
			} else {
				const d3 = d2 - v;
				if (d3 < v) {
					q = 3;
					new_v = d3;
				} else {
					q = u / v;
					new_v = u - q * v;
				}
			}
		}

		// Compute next row of matrix in u128 to avoid overflow.
		const nc_wide: u128 = @as(u128, aa) + @as(u128, q) * @as(u128, cc);
		const nd_wide: u128 = @as(u128, bb) + @as(u128, q) * @as(u128, dd);
		if (nc_wide >= cap or nd_wide >= cap) break;
		const new_c: u64 = @intCast(nc_wide);
		const new_d: u64 = @intCast(nd_wide);

		// Jebelean exactness condition (eliminates second division):
		//   even: new_v >= new_d  and  new_v + new_c + cc < v
		//   odd:  new_v >= new_c  and  new_v + new_d + dd < v
		if (parity_even) {
			if (new_v < new_d) break;
			if (@as(u128, new_v) + @as(u128, new_c) + @as(u128, cc) >= v) break;
		} else {
			if (new_v < new_c) break;
			if (@as(u128, new_v) + @as(u128, new_d) + @as(u128, dd) >= v) break;
		}

		aa = cc;
		bb = dd;
		cc = new_c;
		dd = new_d;
		u = v;
		v = new_v;
		parity_even = !parity_even;
		steps += 1;
	}

	return .{ .a = aa, .b = bb, .c = cc, .d = dd, .parity_even = parity_even, .steps = steps };
}

/// Exact u128 quotient and remainder (u >= v > 0) without calling __udivti3
/// on the common path. Uses a single hardware u64/u64 top-shift estimate when
/// q < 2^32 (99.99999998% of EEA steps) and falls back to divModU128ByU64 or
/// exact u128 division for rare huge quotients.
inline fn divModU128Fast(u: u128, v: u128) struct { q: u128, r: u128 } {
	if (u <= std.math.maxInt(u64)) {
		const u64v: u64 = @truncate(u);
		const v64v: u64 = @truncate(v);
		const q64 = u64v / v64v;
		return .{ .q = q64, .r = u64v - q64 * v64v };
	}
	const u_bits: u8 = 128 - @as(u8, @clz(u));
	const shift: u7 = @intCast(u_bits - 64);
	const u_top: u64 = @truncate(u >> shift);
	const v_top: u64 = @truncate(v >> shift);
	if (v_top >= (@as(u64, 1) << 32)) {
		// Guaranteed q_true <= q_est <= q_true + 1.
		var q_est: u64 = u_top / v_top;
		const prod_ov = @mulWithOverflow(@as(u128, q_est), v);
		if (prod_ov[1] != 0 or prod_ov[0] > u) {
			q_est -= 1;
		}
		return .{ .q = q_est, .r = u - @as(u128, q_est) * v };
	}
	if (v <= std.math.maxInt(u64)) {
		const res = div_fast.divModU128ByU64(u, @truncate(v));
		return .{ .q = res.q, .r = res.r };
	} else {
		// Ultra-rare: v > 2^64 and q >= 2^32.
		@branchHint(.cold);
		const q = u / v;
		return .{ .q = q, .r = u - q * v };
	}
}

pub inline fn remU128(u: u128, v: u128) u128 {
	if (u < v) return u;
	return divModU128Fast(u, v).r;
}

/// 124-bit window Lehmer inner loop producing a u64 2x2 matrix (entries < 2^62).
/// Eliminates ~61 bits per outer matrix-apply while keeping outer multiplies
/// purely 64-bit and avoiding software 128-bit division.
inline fn lehmerStep124(u_init: u128, v_init: u128) LehmerMatrix {
	var u = u_init;
	var v = v_init;
	var aa: u64 = 1;
	var bb: u64 = 0;
	var cc: u64 = 0;
	var dd: u64 = 1;
	var parity_even = true;
	var steps: usize = 0;
	const cap: u128 = @as(u128, 1) << 62;
	const v_stop: u128 = @as(u128, 1) << 62;

	while (v >= v_stop) {
		var q: u64 = undefined;
		var new_v: u128 = undefined;
		const d1 = u - v;
		if (d1 < v) {
			q = 1;
			new_v = d1;
		} else {
			const d2 = d1 - v;
			if (d2 < v) {
				q = 2;
				new_v = d2;
			} else {
				const d3 = d2 - v;
				if (d3 < v) {
					q = 3;
					new_v = d3;
				} else {
					const dm = divModU128Fast(u, v);
					if (dm.q >= cap) break;
					q = @intCast(dm.q);
					new_v = dm.r;
				}
			}
		}

		const nc_wide: u128 = @as(u128, aa) + @as(u128, q) * @as(u128, cc);
		const nd_wide: u128 = @as(u128, bb) + @as(u128, q) * @as(u128, dd);
		if (nc_wide >= cap or nd_wide >= cap) break;
		const new_c: u64 = @intCast(nc_wide);
		const new_d: u64 = @intCast(nd_wide);

		// Jebelean exactness condition in u128 (u, v < 2^124; cc, dd < 2^62 -> no overflow):
		if (parity_even) {
			if (new_v < new_d) break;
			if (new_v + new_c + cc >= v) break;
		} else {
			if (new_v < new_c) break;
			if (new_v + new_d + dd >= v) break;
		}

		aa = cc;
		bb = dd;
		cc = new_c;
		dd = new_d;
		u = v;
		v = new_v;
		parity_even = !parity_even;
		steps += 1;
	}

	return .{ .a = aa, .b = bb, .c = cc, .d = dd, .parity_even = parity_even, .steps = steps };
}

/// Finish EEA when both r0 and r1 fit in u64 (r0 >= r1 > 0).
/// Returns gcd (final r0), the first row (a, b) of the exact 2x2 matrix such
/// that u0_final = a * u0 + b * u1, and parity_even.
/// Because r0_init < 2^64, all matrix entries stay <= r0_init < 2^64 (no overflow).
inline fn finishU64Eea(r0_init: u64, r1_init: u64) struct { gcd: u64, a: u64, b: u64, parity_even: bool } {
	var u = r0_init;
	var v = r1_init;
	var aa: u64 = 1;
	var bb: u64 = 0;
	var cc: u64 = 0;
	var dd: u64 = 1;
	var parity_even = true;

	while (v != 0) {
		var q: u64 = undefined;
		var rem: u64 = undefined;
		const d1 = u - v;
		if (d1 < v) {
			q = 1;
			rem = d1;
		} else {
			const d2 = d1 - v;
			if (d2 < v) {
				q = 2;
				rem = d2;
			} else {
				const d3 = d2 - v;
				if (d3 < v) {
					q = 3;
					rem = d3;
				} else {
					q = u / v;
					rem = u - q * v;
				}
			}
		}
		const new_c = aa +% q *% cc;
		const new_d = bb +% q *% dd;
		aa = cc;
		bb = dd;
		cc = new_c;
		dd = new_d;
		u = v;
		v = rem;
		parity_even = !parity_even;
	}

	return .{ .gcd = u, .a = aa, .b = bb, .parity_even = parity_even };
}

/// Register-resident modular inverse for any modulus m_val >= 2 (even or odd)
/// and 0 <= a_val < m_val. Zero heap allocations and zero __udivti3 on common paths.
pub fn invModU128(a_val: u128, m_val: u128) struct { ok: bool, r: u128 } {
	std.debug.assert(m_val >= 2);
	std.debug.assert(a_val < m_val);
	if (a_val == 0) return .{ .ok = false, .r = 0 };
	if (a_val == 1) return .{ .ok = true, .r = 1 };

	var r0: u128 = m_val;
	var r1: u128 = a_val;
	var b0: u128 = 0;
	var b1: u128 = 1;
	var s0_neg = true;

	while (r0 > std.math.maxInt(u64) and r1 != 0) {
		const r0_bits: u8 = 128 - @as(u8, @clz(r0));
		const shift: u7 = @intCast(r0_bits - 62);
		const u_top: u64 = @truncate(r0 >> shift);
		const v_top: u64 = @truncate(r1 >> shift);

		if (v_top != 0) {
			const m = lehmerStep62(u_top, v_top);
			if (m.steps > 0) {
				// Wrapping u128 is exact because 0 <= new_r0, new_r1 < r0 < 2^128
				// and 0 <= new_b0, new_b1 <= m_val < 2^128.
				const ar0 = @as(u128, m.a) *% r0;
				const br1 = @as(u128, m.b) *% r1;
				const cr0 = @as(u128, m.c) *% r0;
				const dr1 = @as(u128, m.d) *% r1;
				if (m.parity_even) {
					r0 = ar0 -% br1;
					r1 = dr1 -% cr0;
				} else {
					r0 = br1 -% ar0;
					r1 = cr0 -% dr1;
					s0_neg = !s0_neg;
				}
				const nb0 = @as(u128, m.a) *% b0 +% @as(u128, m.b) *% b1;
				const nb1 = @as(u128, m.c) *% b0 +% @as(u128, m.d) *% b1;
				b0 = nb0;
				b1 = nb1;
				continue;
			}
		}

		const dm = divModU128Fast(r0, r1);
		r0 = r1;
		r1 = dm.r;
		const nb1 = b0 +% dm.q *% b1;
		b0 = b1;
		b1 = nb1;
		s0_neg = !s0_neg;
	}

	if (r1 != 0) {
		const fin = finishU64Eea(@truncate(r0), @truncate(r1));
		if (fin.gcd != 1) return .{ .ok = false, .r = 0 };
		b0 = @as(u128, fin.a) *% b0 +% @as(u128, fin.b) *% b1;
		if (!fin.parity_even) s0_neg = !s0_neg;
	} else {
		if (r0 != 1) return .{ .ok = false, .r = 0 };
	}

	return .{ .ok = true, .r = if (s0_neg and b0 != 0) m_val - b0 else b0 };
}

inline fn trimWords(buf: [*]const u8, len: usize) usize {
	var n = len;
	while (n > 0 and readU64(buf, n - 1) == 0) n -= 1;
	return n;
}

/// Single-pass 2x2 subtraction linear combination for (r0, r1).
/// Computes:
///   even: t0 = a*r0 - b*r1,  t1 = d*r1 - c*r0
///   odd:  t0 = b*r1 - a*r0,  t1 = c*r0 - d*r1
/// All intermediate terms fit in i128 because a,b,c,d < 2^62.
fn linearCombSub(
	noalias r0: [*]const u8,
	r0_n: usize,
	noalias r1: [*]const u8,
	r1_n: usize,
	m: LehmerMatrix,
	noalias t0: [*]u8,
	noalias t1: [*]u8,
) struct { n0: usize, n1: usize } {
	const a128: u128 = m.a;
	const b128: u128 = m.b;
	const c128: u128 = m.c;
	const d128: u128 = m.d;
	var c0: i64 = 0;
	var c1: i64 = 0;

	if (m.parity_even) {
		var j: usize = 0;
		while (j < r1_n) : (j += 1) {
			const x: u128 = readU64(r0, j);
			const y: u128 = readU64(r1, j);
			const d0: i128 = @as(i128, @intCast(a128 * x)) - @as(i128, @intCast(b128 * y)) + c0;
			writeU64(t0, j, @truncate(@as(u128, @bitCast(d0))));
			c0 = @intCast(d0 >> 64);
			const d1: i128 = @as(i128, @intCast(d128 * y)) - @as(i128, @intCast(c128 * x)) + c1;
			writeU64(t1, j, @truncate(@as(u128, @bitCast(d1))));
			c1 = @intCast(d1 >> 64);
		}
		while (j < r0_n) : (j += 1) {
			const x: u128 = readU64(r0, j);
			const d0: i128 = @as(i128, @intCast(a128 * x)) + c0;
			writeU64(t0, j, @truncate(@as(u128, @bitCast(d0))));
			c0 = @intCast(d0 >> 64);
			const d1: i128 = -@as(i128, @intCast(c128 * x)) + c1;
			writeU64(t1, j, @truncate(@as(u128, @bitCast(d1))));
			c1 = @intCast(d1 >> 64);
		}
	} else {
		var j: usize = 0;
		while (j < r1_n) : (j += 1) {
			const x: u128 = readU64(r0, j);
			const y: u128 = readU64(r1, j);
			const d0: i128 = @as(i128, @intCast(b128 * y)) - @as(i128, @intCast(a128 * x)) + c0;
			writeU64(t0, j, @truncate(@as(u128, @bitCast(d0))));
			c0 = @intCast(d0 >> 64);
			const d1: i128 = @as(i128, @intCast(c128 * x)) - @as(i128, @intCast(d128 * y)) + c1;
			writeU64(t1, j, @truncate(@as(u128, @bitCast(d1))));
			c1 = @intCast(d1 >> 64);
		}
		while (j < r0_n) : (j += 1) {
			const x: u128 = readU64(r0, j);
			const d0: i128 = -@as(i128, @intCast(a128 * x)) + c0;
			writeU64(t0, j, @truncate(@as(u128, @bitCast(d0))));
			c0 = @intCast(d0 >> 64);
			const d1: i128 = @as(i128, @intCast(c128 * x)) + c1;
			writeU64(t1, j, @truncate(@as(u128, @bitCast(d1))));
			c1 = @intCast(d1 >> 64);
		}
	}
	std.debug.assert(c0 == 0 and c1 == 0);
	return .{ .n0 = trimWords(t0, r0_n), .n1 = trimWords(t1, r0_n) };
}

/// Single-pass 2x2 unsigned addition linear combination for Bezout magnitudes:
///   w0 = a*u0 + b*u1,  w1 = c*u0 + d*u1.
/// All intermediate sums fit in u128 because a,b,c,d < 2^62.
fn linearCombAdd(
	noalias b0: [*]const u8,
	b0_n: usize,
	noalias b1: [*]const u8,
	b1_n: usize,
	m: LehmerMatrix,
	noalias w0: [*]u8,
	noalias w1: [*]u8,
	max_words: usize,
) struct { n0: usize, n1: usize } {
	const a128: u128 = m.a;
	const b128: u128 = m.b;
	const c128: u128 = m.c;
	const d128: u128 = m.d;
	const common = @min(b0_n, b1_n);
	const limit = @max(b0_n, b1_n);
	var c0: u64 = 0;
	var c1: u64 = 0;
	var j: usize = 0;
	while (j < common) : (j += 1) {
		const x: u128 = readU64(b0, j);
		const y: u128 = readU64(b1, j);
		const s0: u128 = a128 * x + b128 * y + c0;
		writeU64(w0, j, @truncate(s0));
		c0 = @intCast(s0 >> 64);
		const s1: u128 = c128 * x + d128 * y + c1;
		writeU64(w1, j, @truncate(s1));
		c1 = @intCast(s1 >> 64);
	}
	if (b1_n > b0_n) {
		while (j < limit) : (j += 1) {
			const y: u128 = readU64(b1, j);
			const s0: u128 = b128 * y + c0;
			writeU64(w0, j, @truncate(s0));
			c0 = @intCast(s0 >> 64);
			const s1: u128 = d128 * y + c1;
			writeU64(w1, j, @truncate(s1));
			c1 = @intCast(s1 >> 64);
		}
	} else {
		while (j < limit) : (j += 1) {
			const x: u128 = readU64(b0, j);
			const s0: u128 = a128 * x + c0;
			writeU64(w0, j, @truncate(s0));
			c0 = @intCast(s0 >> 64);
			const s1: u128 = c128 * x + c1;
			writeU64(w1, j, @truncate(s1));
			c1 = @intCast(s1 >> 64);
		}
	}
	var n0 = limit;
	var n1 = limit;
	if (c0 != 0) {
		std.debug.assert(limit < max_words);
		writeU64(w0, limit, c0);
		n0 = limit + 1;
	}
	if (c1 != 0) {
		std.debug.assert(limit < max_words);
		writeU64(w1, limit, c1);
		n1 = limit + 1;
	}
	return .{ .n0 = trimWords(w0, n0), .n1 = trimWords(w1, n1) };
}

/// Final single-row combination w0 = a*b0 + b*b1 (where a, b can be full u64
/// from finishU64Eea, so use u129-safe carry splitting).
fn linearCombFinal(
	noalias b0: [*]const u8,
	b0_n: usize,
	noalias b1: [*]const u8,
	b1_n: usize,
	a: u64,
	b: u64,
	noalias out: [*]u8,
	max_words: usize,
) usize {
	const limit = @max(b0_n, b1_n);
	var carry: u128 = 0;
	var j: usize = 0;
	while (j < limit) : (j += 1) {
		const x: u128 = if (j < b0_n) readU64(b0, j) else 0;
		const y: u128 = if (j < b1_n) readU64(b1, j) else 0;
		// Sum two u128 products + carry (carry <= 2^65) safely using u128 split.
		const p0: u128 = @as(u128, a) * x;
		const p1: u128 = @as(u128, b) * y;
		const lo_sum: u128 = @as(u128, @as(u64, @truncate(p0))) + @as(u128, @as(u64, @truncate(p1))) + @as(u128, @as(u64, @truncate(carry)));
		writeU64(out, j, @truncate(lo_sum));
		carry = (p0 >> 64) + (p1 >> 64) + (carry >> 64) + (lo_sum >> 64);
	}
	var n = limit;
	while (carry != 0) {
		std.debug.assert(n < max_words);
		writeU64(out, n, @truncate(carry));
		carry >>= 64;
		n += 1;
	}
	return trimWords(out, n);
}

/// Multi-precision fallback step when Lehmer takes 0 steps:
///   (r0, r1) <- (r1, r0 mod r1),  (b0, b1) <- (b1, b0 + q * b1).
fn divModFallbackStep(
	r0: []u8,
	r0_n: usize,
	r1: []u8,
	r1_n: usize,
	q_buf: []u8,
	rem_buf: []u8,
	b0: []const u8,
	b0_n: usize,
	b1: []const u8,
	b1_n: usize,
	w1: []u8,
	k: usize,
) struct { rem_n: usize, b1_new_n: usize } {
	@memset(q_buf[0 .. k * 8], 0);
	@memset(rem_buf[0 .. k * 8], 0);
	var q_n: usize = 0;
	var rem_n: usize = 0;

	if (r1_n == 1) {
		const d = readU64(r1.ptr, 0);
		@memcpy(q_buf[0 .. r0_n * 8], r0[0 .. r0_n * 8]);
		const res = div_fast.divModSingleU64Fast(q_buf, r0_n * 8, d);
		q_n = trimWords(q_buf.ptr, (res.q_len + 7) / 8);
		if (res.rem != 0) {
			writeU64(rem_buf.ptr, 0, res.rem);
			rem_n = 1;
		}
	} else {
		const res = tier3.divModKnuthU64(r0, r0_n, r1, r1_n, q_buf, rem_buf);
		q_n = res.q_len;
		rem_n = res.r_len;
	}

	// w1 = b0 + q * b1 (mathematically <= m < 2^(64*k)).
	@memset(w1[0 .. k * 8], 0);
	if (b0_n > 0) @memcpy(w1[0 .. b0_n * 8], b0[0 .. b0_n * 8]);
	for (0..q_n) |i| {
		const qi: u128 = readU64(q_buf.ptr, i);
		if (qi == 0) continue;
		var carry: u64 = 0;
		for (0..b1_n) |j| {
			const pos = i + j;
			const prod: u128 = qi * @as(u128, readU64(b1.ptr, j)) + @as(u128, readU64(w1.ptr, pos)) + carry;
			writeU64(w1.ptr, pos, @truncate(prod));
			carry = @intCast(prod >> 64);
		}
		var pos = i + b1_n;
		while (carry != 0) {
			const s: u128 = @as(u128, readU64(w1.ptr, pos)) + carry;
			writeU64(w1.ptr, pos, @truncate(s));
			carry = @intCast(s >> 64);
			pos += 1;
		}
	}
	return .{ .rem_n = rem_n, .b1_new_n = trimWords(w1.ptr, k) };
}

/// Multi-precision modular inverse on trimmed LE magnitude byte slices.
/// Precondition: 0 < a_mag < m_mag, m_mag >= 2, out.len >= m_mag.len.
/// Writes the inverse (zero-padded to m_mag.len) into `out` and returns true
/// iff gcd(a, m) == 1.
pub fn invModBytes(
	a_mag: []const u8,
	m_mag: []const u8,
	out: []u8,
	allocator: std.mem.Allocator,
) std.mem.Allocator.Error!bool {
	std.debug.assert(m_mag.len > 0 and m_mag[m_mag.len - 1] != 0);
	std.debug.assert(a_mag.len > 0 and a_mag[a_mag.len - 1] != 0);
	std.debug.assert(out.len >= m_mag.len);

	const k: usize = (m_mag.len + 7) / 8;
	const stride: usize = k * 8;
	// 8 work buffers (each k+1 words so linearCombFinal / Knuth never overruns).
	const slot_words: usize = k + 1;
	const slot_bytes: usize = slot_words * 8;

	var stack_ws: [8 * (STACK_STRIDE + 8)]u8 = undefined;
	var heap_ws: ?[]u8 = null;
	defer if (heap_ws) |buf| allocator.free(buf);
	const ws: []u8 = if (slot_words <= STACK_MAX_WORDS + 1)
		stack_ws[0 .. 8 * slot_bytes]
	else blk: {
		const buf = try allocator.alloc(u8, 8 * slot_bytes);
		heap_ws = buf;
		break :blk buf;
	};

	var r0 = ws[0 * slot_bytes .. 1 * slot_bytes];
	var r1 = ws[1 * slot_bytes .. 2 * slot_bytes];
	var t0 = ws[2 * slot_bytes .. 3 * slot_bytes];
	var t1 = ws[3 * slot_bytes .. 4 * slot_bytes];
	var b0 = ws[4 * slot_bytes .. 5 * slot_bytes];
	var b1 = ws[5 * slot_bytes .. 6 * slot_bytes];
	var w0 = ws[6 * slot_bytes .. 7 * slot_bytes];
	var w1 = ws[7 * slot_bytes .. 8 * slot_bytes];

	// Initialize r0 = m, r1 = a, b0 = 0, b1 = 1, s0_neg = true.
	@memcpy(r0[0..m_mag.len], m_mag);
	@memset(r0[m_mag.len..slot_bytes], 0);
	@memcpy(r1[0..a_mag.len], a_mag);
	@memset(r1[a_mag.len..slot_bytes], 0);
	writeU64(b1.ptr, 0, 1);

	var r0_n: usize = k;
	var r1_n: usize = (a_mag.len + 7) / 8;
	var b0_n: usize = 0;
	var b1_n: usize = 1;
	var s0_neg = true;

	while (r1_n > 0) {
		if (r0_n == 1) {
			const fin = finishU64Eea(readU64(r0.ptr, 0), readU64(r1.ptr, 0));
			if (fin.gcd != 1) return false;
			b0_n = linearCombFinal(b0.ptr, b0_n, b1.ptr, b1_n, fin.a, fin.b, w0.ptr, slot_words);
			std.mem.swap([]u8, &b0, &w0);
			if (!fin.parity_even) s0_neg = !s0_neg;
			writeU64(r0.ptr, 0, 1);
			r1_n = 0;
			break;
		}

		var mat: LehmerMatrix = undefined;
		if (r0_n >= 3) {
			// Extract top 124 bits of r0 and r1 (MSB of r0 at bit 123).
			const w_hi = readU64(r0.ptr, r0_n - 1);
			const w_mid = readU64(r0.ptr, r0_n - 2);
			const w_lo = readU64(r0.ptr, r0_n - 3);
			const lz: u6 = @intCast(@clz(w_hi));
			const u128_top: u128 = if (lz == 0)
				(@as(u128, w_hi) << 64) | w_mid
			else
				(((@as(u128, w_hi) << 64) | w_mid) << lz) | (w_lo >> @intCast(64 - @as(u7, lz)));

			const v_hi: u64 = if (r1_n == r0_n) readU64(r1.ptr, r0_n - 1) else 0;
			const v_mid: u64 = if (r1_n >= r0_n - 1) readU64(r1.ptr, r0_n - 2) else 0;
			const v_lo: u64 = if (r1_n >= r0_n - 2) readU64(r1.ptr, r0_n - 3) else 0;
			const v128_top: u128 = if (lz == 0)
				(@as(u128, v_hi) << 64) | v_mid
			else
				(((@as(u128, v_hi) << 64) | v_mid) << lz) | (v_lo >> @intCast(64 - @as(u7, lz)));

			mat = lehmerStep124(u128_top >> 4, v128_top >> 4);
		} else {
			// r0_n == 2 (65..128 bits): 62-bit window.
			const w_hi = readU64(r0.ptr, 1);
			const w_lo = readU64(r0.ptr, 0);
			const lz: u6 = @intCast(@clz(w_hi));
			const u64_top: u64 = if (lz == 0) w_hi else (w_hi << lz) | (w_lo >> @intCast(64 - @as(u7, lz)));
			const v_hi: u64 = if (r1_n == 2) readU64(r1.ptr, 1) else 0;
			const v_lo: u64 = readU64(r1.ptr, 0);
			const v64_top: u64 = if (lz == 0) v_hi else (v_hi << lz) | (v_lo >> @intCast(64 - @as(u7, lz)));
			mat = lehmerStep62(u64_top >> 2, v64_top >> 2);
		}

		if (mat.steps == 0) {
			const fb = divModFallbackStep(r0, r0_n, r1, r1_n, t0, t1, b0, b0_n, b1, b1_n, w1, k);
			std.mem.swap([]u8, &r0, &r1);
			std.mem.swap([]u8, &r1, &t1);
			r0_n = r1_n;
			r1_n = fb.rem_n;
			std.mem.swap([]u8, &b0, &b1);
			std.mem.swap([]u8, &b1, &w1);
			b0_n = b1_n;
			b1_n = fb.b1_new_n;
			s0_neg = !s0_neg;
			continue;
		}

		const rn = linearCombSub(r0.ptr, r0_n, r1.ptr, r1_n, mat, t0.ptr, t1.ptr);
		std.mem.swap([]u8, &r0, &t0);
		std.mem.swap([]u8, &r1, &t1);
		r0_n = rn.n0;
		r1_n = rn.n1;

		const bn = linearCombAdd(b0.ptr, b0_n, b1.ptr, b1_n, mat, w0.ptr, w1.ptr, slot_words);
		std.mem.swap([]u8, &b0, &w0);
		std.mem.swap([]u8, &b1, &w1);
		b0_n = bn.n0;
		b1_n = bn.n1;

		if (!mat.parity_even) s0_neg = !s0_neg;
	}

	if (r0_n != 1 or readU64(r0.ptr, 0) != 1) return false;

	// Zero-pad b0 to stride, then output b0 or (m - b0).
	if (b0_n * 8 < stride) @memset(b0[b0_n * 8 .. stride], 0);
	if (s0_neg and b0_n > 0) {
		// out = m_mag - b0[0..m_mag.len]
		@memcpy(out[0..m_mag.len], m_mag);
		var borrow: i32 = 0;
		var i: usize = 0;
		while (i + 8 <= m_mag.len) : (i += 8) {
			const mv: u64 = std.mem.readInt(u64, out[i..][0..8], .little);
			const bv: u64 = std.mem.readInt(u64, b0[i..][0..8], .little);
			const sub128: u128 = @as(u128, mv) -% @as(u128, bv) -% @as(u128, @intCast(borrow));
			std.mem.writeInt(u64, out[i..][0..8], @truncate(sub128), .little);
			borrow = @intCast(sub128 >> 127);
		}
		while (i < m_mag.len) : (i += 1) {
			const diff: i32 = @as(i32, out[i]) - @as(i32, b0[i]) - borrow;
			out[i] = @truncate(@as(u32, @bitCast(diff)) & 0xFF);
			borrow = if (diff < 0) 1 else 0;
		}
	} else {
		@memcpy(out[0..m_mag.len], b0[0..m_mag.len]);
	}
	return true;
}

const testing = std.testing;

test "invModU128 matches GMP across odd, even, non-coprime, and boundary values" {
	const gmp = @import("gmp_test_support");
	var ga: gmp.Z = undefined;
	var gm: gmp.Z = undefined;
	var gr: gmp.Z = undefined;
	gmp.__gmpz_init(&ga);
	defer gmp.__gmpz_clear(&ga);
	gmp.__gmpz_init(&gm);
	defer gmp.__gmpz_clear(&gm);
	gmp.__gmpz_init(&gr);
	defer gmp.__gmpz_clear(&gr);

	var rng = std.Random.DefaultPrng.init(0x1234_5678_9ABC_DEF0);
	// Fixed edge cases including Fibonacci worst-case pairs and 128-bit max.
	const fixed = [_][2]u128{
		.{ 0, 2 },
		.{ 1, 2 },
		.{ 1, 3 },
		.{ 2, 4 },
		.{ 3, 4 },
		.{ 5, 13 },
		.{ 12, 13 },
		.{ 0xFFFF_FFFF_FFFF_FFFF, (@as(u128, 1) << 127) | 1 },
		.{ (@as(u128, 1) << 64) + 1, (@as(u128, 1) << 127) - 1 },
		.{ 0x7FFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFE, 0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF },
		.{ 12586269025, 20365011074 }, // F50, F51
	};
	for (fixed) |pair| {
		const a_val = pair[0];
		const m_val = pair[1];
		var a_le: [16]u8 = undefined;
		var m_le: [16]u8 = undefined;
		std.mem.writeInt(u128, &a_le, a_val, .little);
		std.mem.writeInt(u128, &m_le, m_val, .little);
		gmp.__gmpz_import(&ga, 16, -1, 1, 0, 0, &a_le);
		gmp.__gmpz_import(&gm, 16, -1, 1, 0, 0, &m_le);
		const exp_ok = gmp.__gmpz_invert(&gr, &ga, &gm) != 0;
		const got = invModU128(a_val, m_val);
		try testing.expectEqual(exp_ok, got.ok);
		if (exp_ok) {
			var exp_le = [_]u8{0} ** 16;
			var cnt: usize = 0;
			_ = gmp.__gmpz_export(&exp_le, &cnt, -1, 1, 0, 0, &gr);
			try testing.expectEqual(std.mem.readInt(u128, &exp_le, .little), got.r);
		}
	}

	// 2000 random pairs across bit widths 8..128 (both even and odd moduli).
	for (0..2000) |iter| {
		const bits: u8 = @intCast(8 + (iter % 121));
		const mask: u128 = if (bits == 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(bits)) - 1;
		var m_val = rng.random().int(u128) & mask;
		if (m_val < 2) m_val = 2;
		const a_val = rng.random().int(u128) % m_val;
		var a_le: [16]u8 = undefined;
		var m_le: [16]u8 = undefined;
		std.mem.writeInt(u128, &a_le, a_val, .little);
		std.mem.writeInt(u128, &m_le, m_val, .little);
		gmp.__gmpz_import(&ga, 16, -1, 1, 0, 0, &a_le);
		gmp.__gmpz_import(&gm, 16, -1, 1, 0, 0, &m_le);
		const exp_ok = gmp.__gmpz_invert(&gr, &ga, &gm) != 0;
		const got = invModU128(a_val, m_val);
		try testing.expectEqual(exp_ok, got.ok);
		if (exp_ok) {
			var exp_le = [_]u8{0} ** 16;
			var cnt: usize = 0;
			_ = gmp.__gmpz_export(&exp_le, &cnt, -1, 1, 0, 0, &gr);
			try testing.expectEqual(std.mem.readInt(u128, &exp_le, .little), got.r);
		}
	}
}

test "invModBytes matches GMP across sizes 8B to 600B (stack and heap paths)" {
	const gmp = @import("gmp_test_support");
	var ga: gmp.Z = undefined;
	var gm: gmp.Z = undefined;
	var gr: gmp.Z = undefined;
	gmp.__gmpz_init(&ga);
	defer gmp.__gmpz_clear(&ga);
	gmp.__gmpz_init(&gm);
	defer gmp.__gmpz_clear(&gm);
	gmp.__gmpz_init(&gr);
	defer gmp.__gmpz_clear(&gr);

	var rng = std.Random.DefaultPrng.init(0xBEEF_CAFE_0512);
	const byte_sizes = [_]usize{ 8, 16, 17, 24, 32, 48, 64, 96, 128, 192, 256, 384, 512, 600 };
	for (byte_sizes) |sz| {
		const m_buf = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(m_buf);
		const a_buf = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(a_buf);
		const out_buf = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(out_buf);
		const exp_buf = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(exp_buf);

		for (0..6) |case_idx| {
			rng.random().bytes(m_buf);
			m_buf[sz - 1] |= 0x80;
			if (case_idx % 2 == 0) m_buf[0] |= 1 else m_buf[0] &= 0xFE; // odd & even moduli

			var a_len = sz;
			if (case_idx == 2) {
				// Tiny a vs huge m (triggers huge-quotient fallback step).
				@memset(a_buf, 0);
				a_buf[0] = 0x13;
				a_len = 1;
			} else if (case_idx == 3) {
				// Guaranteed non-coprime (both even).
				m_buf[0] &= 0xFE;
				rng.random().bytes(a_buf);
				a_buf[0] &= 0xFE;
				a_buf[sz - 1] = m_buf[sz - 1] >> 1;
			} else {
				rng.random().bytes(a_buf);
				a_buf[sz - 1] = m_buf[sz - 1] >> 1;
			}
			while (a_len > 0 and a_buf[a_len - 1] == 0) a_len -= 1;
			if (a_len == 0) {
				a_buf[0] = 1;
				a_len = 1;
			}

			gmp.__gmpz_import(&ga, a_len, -1, 1, 0, 0, a_buf.ptr);
			gmp.__gmpz_import(&gm, sz, -1, 1, 0, 0, m_buf.ptr);
			const exp_ok = gmp.__gmpz_invert(&gr, &ga, &gm) != 0;

			@memset(out_buf, 0xa5);
			const got_ok = try invModBytes(a_buf[0..a_len], m_buf, out_buf, testing.allocator);
			try testing.expectEqual(exp_ok, got_ok);
			if (exp_ok) {
				@memset(exp_buf, 0);
				var cnt: usize = 0;
				_ = gmp.__gmpz_export(exp_buf.ptr, &cnt, -1, 1, 0, 0, &gr);
				try testing.expectEqualSlices(u8, exp_buf, out_buf);
			}
		}
	}
}
