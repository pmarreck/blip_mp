//! Fast Montgomery multiplication/squaring and symmetric basecase squaring
//! over canonical little-endian magnitude byte buffers.
//! Uses 4-row sliding-window REDC (`redc_4`) with 256-bit Newton-lifted
//! `-m^-1 mod 2^256`, 4-row upper-triangular squaring, and `mul_basecase`.
//! Storage audit invariant: all buffers are `[]u8` / `[N]u8`; multi-byte reads
//! and writes go exclusively through `std.mem.readInt` / `std.mem.writeInt`.

const std = @import("std");
const mul_basecase = @import("mul_basecase.zig");

inline fn readU64(buf: [*]const u8, idx: usize) u64 {
	return std.mem.readInt(u64, (buf + idx * 8)[0..8], .little);
}

inline fn writeU64(buf: [*]u8, idx: usize, v: u64) void {
	std.mem.writeInt(u64, (buf + idx * 8)[0..8], v, .little);
}

/// 4-row sliding-window REDC step at outer word index `i` (requires i + 4 <= k).
/// Zeroes t[i..i+4] by adding (u0 + u1*B + u2*B^2 + u3*B^3) * m * B^i into t.
inline fn redc4Step(
	noalias t: [*]u8,
	noalias m: [*]const u8,
	k: usize,
	i: usize,
	neg_inv256: u256,
) void {
	const t_lo256 = std.mem.readInt(u256, (t + i * 8)[0..32], .little);
	const u256_val = t_lo256 *% neg_inv256;
	const k0: u64 = @truncate(u256_val);
	const k1: u64 = @truncate(u256_val >> 64);
	const k2: u64 = @truncate(u256_val >> 128);
	const k3: u64 = @truncate(u256_val >> 192);

	var c0: u64 = 0;
	var c1: u64 = 0;
	var c2: u64 = 0;
	var c3: u64 = 0;
	var w0: u64 = readU64(t, i);
	var w1: u64 = readU64(t, i + 1);
	var w2: u64 = readU64(t, i + 2);
	var w3: u64 = readU64(t, i + 3);

	var j: usize = 0;
	while (j < k) : (j += 1) {
		const mj: u128 = readU64(m, j);
		const p0: u128 = @as(u128, k0) * mj + @as(u128, w0) + @as(u128, c0);
		writeU64(t, i + j, @truncate(p0));
		c0 = @intCast(p0 >> 64);

		const p1: u128 = @as(u128, k1) * mj + @as(u128, w1) + @as(u128, c1);
		w0 = @truncate(p1);
		c1 = @intCast(p1 >> 64);

		const p2: u128 = @as(u128, k2) * mj + @as(u128, w2) + @as(u128, c2);
		w1 = @truncate(p2);
		c2 = @intCast(p2 >> 64);

		const p3: u128 = @as(u128, k3) * mj + @as(u128, w3) + @as(u128, c3);
		w2 = @truncate(p3);
		c3 = @intCast(p3 >> 64);

		w3 = readU64(t, i + j + 4);
	}

	const s0: u128 = @as(u128, w0) + @as(u128, c0);
	writeU64(t, i + k, @truncate(s0));
	const s1: u128 = @as(u128, w1) + @as(u128, c1) + (s0 >> 64);
	writeU64(t, i + k + 1, @truncate(s1));
	const s2: u128 = @as(u128, w2) + @as(u128, c2) + (s1 >> 64);
	writeU64(t, i + k + 2, @truncate(s2));
	const s3: u128 = @as(u128, w3) + @as(u128, c3) + (s2 >> 64);
	writeU64(t, i + k + 3, @truncate(s3));
	var carry: u64 = @intCast(s3 >> 64);
	var pos: usize = i + k + 4;
	while (carry != 0) : (pos += 1) {
		const sum: u128 = @as(u128, readU64(t, pos)) + @as(u128, carry);
		writeU64(t, pos, @truncate(sum));
		carry = @intCast(sum >> 64);
	}
}

/// Single-row REDC step at outer word index `i`.
inline fn redc1Step(
	noalias t: [*]u8,
	noalias m: [*]const u8,
	k: usize,
	i: usize,
	m_inv_neg: u64,
) void {
	const u: u128 = readU64(t, i) *% m_inv_neg;
	var carry: u64 = 0;
	var j: usize = 0;
	while (j < k) : (j += 1) {
		const prod: u128 = u * @as(u128, readU64(m, j)) + @as(u128, readU64(t, i + j)) + @as(u128, carry);
		writeU64(t, i + j, @truncate(prod));
		carry = @intCast(prod >> 64);
	}
	var pos: usize = i + k;
	while (carry != 0) : (pos += 1) {
		const sum: u128 = @as(u128, readU64(t, pos)) + @as(u128, carry);
		writeU64(t, pos, @truncate(sum));
		carry = @intCast(sum >> 64);
	}
}

inline fn chunksGE(noalias a: [*]const u8, noalias b: [*]const u8, k: usize) bool {
	var i = k;
	while (i > 0) {
		i -= 1;
		const av = readU64(a, i);
		const bv = readU64(b, i);
		if (av != bv) return av > bv;
	}
	return true;
}

/// Subtract `out = src - m` in one pass with widened u257/u128 borrows (zero setb spills).
/// `out` may alias `src`; `m` must be disjoint from `out`.
inline fn subToOut(src: [*]const u8, noalias m: [*]const u8, out: [*]u8, byte_len: usize) void {
	var borrow: u64 = 0;
	var i: usize = 0;
	const end32 = byte_len & ~@as(usize, 31);
	while (i < end32) : (i += 32) {
		const av: u256 = std.mem.readInt(u256, (src + i)[0..32], .little);
		const bv: u256 = std.mem.readInt(u256, (m + i)[0..32], .little);
		const sub: u257 = (@as(u257, 1) << 256) + @as(u257, av) - @as(u257, bv) - @as(u257, borrow);
		std.mem.writeInt(u256, (out + i)[0..32], @truncate(sub), .little);
		borrow = 1 - @as(u64, @intCast(sub >> 256));
	}
	while (i < byte_len) : (i += 8) {
		const av: u64 = std.mem.readInt(u64, (src + i)[0..8], .little);
		const bv: u64 = std.mem.readInt(u64, (m + i)[0..8], .little);
		const sub: u128 = @as(u128, av) -% @as(u128, bv) -% @as(u128, borrow);
		std.mem.writeInt(u64, (out + i)[0..8], @truncate(sub), .little);
		borrow = @intCast(sub >> 127);
	}
}

/// Fast Montgomery reduction: `out = t * R^-1 mod m`, where `t` holds a 2k-word
/// product plus 1 high carry word (2*m.len + 8 bytes total). `t` is overwritten.
pub fn montReduceFast(t: []u8, m: []const u8, m_inv_neg: u64, out: []u8) void {
	const k = m.len / 8;
	std.debug.assert(m.len % 8 == 0 and k >= 1);
	std.debug.assert(t.len >= (2 * k + 1) * 8 and out.len == m.len);

	var i: usize = 0;
	if (k >= 4) {
		// Lift m_inv_neg (mod 2^64) to -m^-1 mod 2^256 in 2 Newton steps.
		const pos_inv64: u64 = 0 -% m_inv_neg;
		const m256: u256 = std.mem.readInt(u256, m[0..32], .little);
		const inv128: u128 = @as(u128, pos_inv64) *% (2 -% @as(u128, @truncate(m256)) *% @as(u128, pos_inv64));
		const inv256: u256 = @as(u256, inv128) *% (2 -% m256 *% @as(u256, inv128));
		const neg_inv256: u256 = 0 -% inv256;

		while (i + 4 <= k) : (i += 4) {
			redc4Step(t.ptr, m.ptr, k, i, neg_inv256);
		}
	}
	while (i < k) : (i += 1) {
		redc1Step(t.ptr, m.ptr, k, i, m_inv_neg);
	}

	const hi = t.ptr + k * 8;
	const high_carry = readU64(t.ptr, 2 * k);
	if (high_carry != 0 or chunksGE(hi, m.ptr, k)) {
		subToOut(hi, m.ptr, out.ptr, m.len);
	} else {
		@memcpy(out, t[k * 8 .. 2 * k * 8]);
	}
}

/// Fast symmetric squaring `r = a^2` over 8-byte-aligned LE magnitude buffers.
/// Uses 4-row sliding-window accumulation on the strict upper triangle, then
/// a single left-shift-by-1 and diagonal square pass.
pub fn squareMagnitudesU64Fast(a: []const u8, r: []u8) void {
	std.debug.assert(a.len % 8 == 0 and r.len >= 2 * a.len);
	if (a.len == 0) return;
	const n = a.len / 8;
	const ap: [*]const u8 = a.ptr;
	const rp: [*]u8 = r.ptr;

	if (n == 1) {
		const a0: u128 = readU64(ap, 0);
		std.mem.writeInt(u128, r[0..16], a0 * a0, .little);
		return;
	}

	@memset(r[0 .. 2 * a.len], 0);

	// Step 1: strict upper triangle (i < j), 4 rows at a time.
	var i: usize = 0;
	while (i + 4 < n) : (i += 4) {
		const a0: u64 = readU64(ap, i);
		const a1: u64 = readU64(ap, i + 1);
		const a2: u64 = readU64(ap, i + 2);
		const a3: u64 = readU64(ap, i + 3);

		// Tiny 4x4 strict upper triangle (6 cross products) into r[2i+1 .. 2i+6]:
		// (0,1) at 2i+1, (0,2) at 2i+2, (0,3)+(1,2) at 2i+3, (1,3) at 2i+4, (2,3) at 2i+5.
		const p01: u128 = @as(u128, a0) * @as(u128, a1);
		const p02: u128 = @as(u128, a0) * @as(u128, a2);
		const p03: u128 = @as(u128, a0) * @as(u128, a3);
		const p12: u128 = @as(u128, a1) * @as(u128, a2);
		const p13: u128 = @as(u128, a1) * @as(u128, a3);
		const p23: u128 = @as(u128, a2) * @as(u128, a3);

		const s1: u128 = @as(u128, readU64(rp, 2 * i + 1)) + @as(u64, @truncate(p01));
		writeU64(rp, 2 * i + 1, @truncate(s1));
		const s2: u128 = @as(u128, readU64(rp, 2 * i + 2)) + (p01 >> 64) + @as(u64, @truncate(p02)) + (s1 >> 64);
		writeU64(rp, 2 * i + 2, @truncate(s2));
		const s3_lo: u128 = @as(u128, readU64(rp, 2 * i + 3)) + (p02 >> 64) + @as(u64, @truncate(p03)) + @as(u64, @truncate(p12)) + (s2 >> 64);
		writeU64(rp, 2 * i + 3, @truncate(s3_lo));
		const s4_lo: u128 = @as(u128, readU64(rp, 2 * i + 4)) + (p03 >> 64) + (p12 >> 64) + @as(u64, @truncate(p13)) + (s3_lo >> 64);
		writeU64(rp, 2 * i + 4, @truncate(s4_lo));
		const s5_lo: u128 = @as(u128, readU64(rp, 2 * i + 5)) + (p13 >> 64) + @as(u64, @truncate(p23)) + (s4_lo >> 64);
		writeU64(rp, 2 * i + 5, @truncate(s5_lo));
		const s6: u128 = @as(u128, readU64(rp, 2 * i + 6)) + (p23 >> 64) + (s5_lo >> 64);
		writeU64(rp, 2 * i + 6, @truncate(s6));
		var tc: u64 = @intCast(s6 >> 64);
		var tpos: usize = 2 * i + 7;
		while (tc != 0) : (tpos += 1) {
			const ts: u128 = @as(u128, readU64(rp, tpos)) + tc;
			writeU64(rp, tpos, @truncate(ts));
			tc = @intCast(ts >> 64);
		}

		// Sliding-window 4-row accumulation for j = i+4 .. n-1.
		var c0: u64 = 0;
		var c1: u64 = 0;
		var c2: u64 = 0;
		var c3: u64 = 0;
		var j: usize = i + 4;
		var w0: u64 = readU64(rp, i + j);
		var w1: u64 = readU64(rp, i + j + 1);
		var w2: u64 = readU64(rp, i + j + 2);
		var w3: u64 = readU64(rp, i + j + 3);
		while (j < n) : (j += 1) {
			const aj: u128 = readU64(ap, j);
			const q0: u128 = @as(u128, a0) * aj + @as(u128, w0) + @as(u128, c0);
			writeU64(rp, i + j, @truncate(q0));
			c0 = @intCast(q0 >> 64);

			const q1: u128 = @as(u128, a1) * aj + @as(u128, w1) + @as(u128, c1);
			w0 = @truncate(q1);
			c1 = @intCast(q1 >> 64);

			const q2: u128 = @as(u128, a2) * aj + @as(u128, w2) + @as(u128, c2);
			w1 = @truncate(q2);
			c2 = @intCast(q2 >> 64);

			const q3: u128 = @as(u128, a3) * aj + @as(u128, w3) + @as(u128, c3);
			w2 = @truncate(q3);
			c3 = @intCast(q3 >> 64);

			w3 = if (i + j + 4 < 2 * n) readU64(rp, i + j + 4) else 0;
		}
		const f0: u128 = @as(u128, w0) + @as(u128, c0);
		writeU64(rp, i + n, @truncate(f0));
		const f1: u128 = @as(u128, w1) + @as(u128, c1) + (f0 >> 64);
		writeU64(rp, i + n + 1, @truncate(f1));
		const f2: u128 = @as(u128, w2) + @as(u128, c2) + (f1 >> 64);
		writeU64(rp, i + n + 2, @truncate(f2));
		const f3: u128 = @as(u128, w3) + @as(u128, c3) + (f2 >> 64);
		writeU64(rp, i + n + 3, @truncate(f3));
		var fc: u64 = @intCast(f3 >> 64);
		var fpos: usize = i + n + 4;
		while (fc != 0) : (fpos += 1) {
			const fs: u128 = @as(u128, readU64(rp, fpos)) + fc;
			writeU64(rp, fpos, @truncate(fs));
			fc = @intCast(fs >> 64);
		}
	}

	// Remaining < 4 rows of the strict upper triangle.
	while (i + 1 < n) : (i += 1) {
		const ai: u128 = readU64(ap, i);
		var carry: u64 = 0;
		var j: usize = i + 1;
		while (j < n) : (j += 1) {
			const prod: u128 = ai * @as(u128, readU64(ap, j)) + @as(u128, readU64(rp, i + j)) + @as(u128, carry);
			writeU64(rp, i + j, @truncate(prod));
			carry = @intCast(prod >> 64);
		}
		var pos = i + n;
		while (carry != 0) : (pos += 1) {
			const sum: u128 = @as(u128, readU64(rp, pos)) + @as(u128, carry);
			writeU64(rp, pos, @truncate(sum));
			carry = @intCast(sum >> 64);
		}
	}

	// Step 2 + Step 3 fused: double cross-products AND add diagonal squares a[i]^2
	// in a SINGLE linear pass over r[0..2*n]!
	var shift_bit: u64 = 0;
	var sq_carry: u64 = 0;
	var k_idx: usize = 0;
	while (k_idx < n) : (k_idx += 1) {
		const ak: u128 = readU64(ap, k_idx);
		const sq: u128 = ak * ak;
		const r0 = readU64(rp, 2 * k_idx);
		const r1 = readU64(rp, 2 * k_idx + 1);
		const d0 = (r0 << 1) | shift_bit;
		const d1 = (r1 << 1) | (r0 >> 63);
		shift_bit = r1 >> 63;

		const s0: u128 = @as(u128, d0) + @as(u128, @as(u64, @truncate(sq))) + @as(u128, sq_carry);
		writeU64(rp, 2 * k_idx, @truncate(s0));
		const s1: u128 = @as(u128, d1) + (sq >> 64) + (s0 >> 64);
		writeU64(rp, 2 * k_idx + 1, @truncate(s1));
		sq_carry = @intCast(s1 >> 64);
	}
	std.debug.assert(shift_bit == 0 and sq_carry == 0);
}

/// Fast Montgomery multiplication: `out = a * b * R^-1 mod m`.
pub fn montMulFast(
	a: []const u8,
	b: []const u8,
	m: []const u8,
	m_inv_neg: u64,
	out: []u8,
	scratch: []u8,
) void {
	const m_len = m.len;
	std.debug.assert(m_len >= 8 and m_len % 8 == 0);
	std.debug.assert(a.len == m_len and b.len == m_len and out.len == m_len);
	std.debug.assert(scratch.len >= 2 * m_len + 8);
	mul_basecase.mulMagnitudesU64Fast(a, b, scratch[0 .. 2 * m_len]);
	@memset(scratch[2 * m_len .. 2 * m_len + 8], 0);
	montReduceFast(scratch, m, m_inv_neg, out);
}

/// Fast Montgomery squaring: `out = a^2 * R^-1 mod m`.
pub fn montSquareFast(
	a: []const u8,
	m: []const u8,
	m_inv_neg: u64,
	out: []u8,
	scratch: []u8,
) void {
	const m_len = m.len;
	std.debug.assert(m_len >= 8 and m_len % 8 == 0);
	std.debug.assert(a.len == m_len and out.len == m_len);
	std.debug.assert(scratch.len >= 2 * m_len + 8);
	squareMagnitudesU64Fast(a, scratch[0 .. 2 * m_len]);
	@memset(scratch[2 * m_len .. 2 * m_len + 8], 0);
	montReduceFast(scratch, m, m_inv_neg, out);
}

/// Fast `R^2 mod m` where `R = 2^(64*k)` and `m` is odd of length `k*8` bytes.
/// Replaces `2*64*k` bit-by-bit doublings with `2^m_bits - m` + at most 63
/// doublings to get `R mod m`, then a short ~log2(64*k) Montgomery squaring chain.
pub fn computeR2ModMFast(m: []const u8, m_inv_neg: u64, out: []u8, scratch: []u8) void {
	const k = m.len / 8;
	std.debug.assert(m.len % 8 == 0 and k >= 1 and out.len == m.len and scratch.len >= 2 * m.len + 8);
	var top_idx = k;
	while (top_idx > 0 and readU64(m.ptr, top_idx - 1) == 0) top_idx -= 1;
	std.debug.assert(top_idx > 0);
	const top_word = readU64(m.ptr, top_idx - 1);
	const lz: u6 = @intCast(@clz(top_word));
	const m_bits: usize = (top_idx - 1) * 64 + (64 - @as(usize, lz));
	const total_bits: usize = 64 * k;

	if (m_bits <= 1) {
		@memset(out, 0);
		return;
	}

	// Step 1: out = 2^m_bits - m (strictly in (0, m) since m is odd > 2^(m_bits - 1)).
	@memset(out, 0);
	var borrow: u64 = 0;
	for (0..top_idx) |idx| {
		const mv = readU64(m.ptr, idx);
		const d: u128 = @as(u128, 0) -% @as(u128, mv) -% @as(u128, borrow);
		writeU64(out.ptr, idx, @truncate(d));
		borrow = @intCast(d >> 127);
	}
	if (lz != 0) {
		const mask: u64 = (@as(u64, 1) << @intCast(64 - @as(u7, lz))) - 1;
		writeU64(out.ptr, top_idx - 1, readU64(out.ptr, top_idx - 1) & mask);
	}

	const doubleMod = struct {
		inline fn run(buf: []u8, mod_buf: []const u8, words: usize) void {
			var c: u64 = 0;
			for (0..words) |idx| {
				const v = readU64(buf.ptr, idx);
				writeU64(buf.ptr, idx, (v << 1) | c);
				c = v >> 63;
			}
			if (c != 0 or chunksGE(buf.ptr, mod_buf.ptr, words)) {
				subToOut(buf.ptr, mod_buf.ptr, buf.ptr, words * 8);
			}
		}
	}.run;

	// Step 2: Double (total_bits - m_bits) times to reach R mod m.
	var rem_shifts = total_bits - m_bits;
	while (rem_shifts > 0) : (rem_shifts -= 1) {
		doubleMod(out, m, k);
	}

	// Step 3: Double once to 2^1 * R mod m, then binary-square-and-double to 2^(64*k) * R = R^2 mod m.
	doubleMod(out, m, k);
	const e_bits: usize = @bitSizeOf(usize) - @clz(total_bits);
	var bit_idx: usize = e_bits - 1;
	while (bit_idx > 0) {
		bit_idx -= 1;
		montSquareFast(out, m, m_inv_neg, out, scratch);
		if (((total_bits >> @intCast(bit_idx)) & 1) != 0) {
			doubleMod(out, m, k);
		}
	}
}

const testing = std.testing;

test "computeR2ModMFast matches GMP across sizes and leading-zero patterns" {
	const gmp = @import("gmp_test_support");
	const tier3 = @import("tier3.zig");
	var gm: gmp.Z = undefined;
	var gr2: gmp.Z = undefined;
	var gq: gmp.Z = undefined;
	var gr: gmp.Z = undefined;
	gmp.__gmpz_init(&gm);
	defer gmp.__gmpz_clear(&gm);
	gmp.__gmpz_init(&gr2);
	defer gmp.__gmpz_clear(&gr2);
	gmp.__gmpz_init(&gq);
	defer gmp.__gmpz_clear(&gq);
	gmp.__gmpz_init(&gr);
	defer gmp.__gmpz_clear(&gr);

	var rng = std.Random.DefaultPrng.init(0x2222_5555);
	for ([_]usize{ 8, 16, 24, 32, 64, 128, 256, 384 }) |sz| {
		const m = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(m);
		const out = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(out);
		const expected = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(expected);
		const scratch = try testing.allocator.alloc(u8, 2 * sz + 8);
		defer testing.allocator.free(scratch);
		const radix2 = try testing.allocator.alloc(u8, 2 * sz + 1);
		defer testing.allocator.free(radix2);
		@memset(radix2, 0);
		radix2[2 * sz] = 1;
		gmp.__gmpz_import(&gr2, radix2.len, -1, 1, 0, 0, radix2.ptr);
		for (0..4) |pat| {
			rng.random().bytes(m);
			m[0] |= 1;
			if (pat == 0) m[sz - 1] |= 0x80
			else if (pat == 1) m[sz - 1] = 0x01
			else if (pat == 2) {
				@memset(m, 0);
				m[0] = 3;
			} else {
				@memset(m, 0xFF);
			}
			gmp.__gmpz_import(&gm, sz, -1, 1, 0, 0, m.ptr);
			gmp.__gmpz_tdiv_qr(&gq, &gr, &gr2, &gm);
			@memset(expected, 0);
			var cnt: usize = 0;
			_ = gmp.__gmpz_export(expected.ptr, &cnt, -1, 1, 0, 0, &gr);

			const m_inv_neg = tier3.modInvNeg64(std.mem.readInt(u64, m[0..8], .little));
			computeR2ModMFast(m, m_inv_neg, out, scratch);
			try testing.expectEqualSlices(u8, expected, out);
		}
	}
}

test "squareMagnitudesU64Fast matches GMP across all word counts mod 4" {
	const gmp = @import("gmp_test_support");
	var rng = std.Random.DefaultPrng.init(0x50A2_4444);
	for ([_]usize{ 8, 16, 24, 32, 40, 48, 56, 64, 72, 96, 128, 256, 384 }) |sz| {
		const a = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(a);
		const expected = try testing.allocator.alloc(u8, 2 * sz);
		defer testing.allocator.free(expected);
		const actual = try testing.allocator.alloc(u8, 2 * sz + 2);
		defer testing.allocator.free(actual);
		for (0..3) |pat| {
			if (pat == 0) rng.random().bytes(a)
			else if (pat == 1) @memset(a, 0xFF)
			else {
				@memset(a, 0);
				a[0] = 1;
				a[sz - 1] = 0x80;
			}
			const exp_len = try gmp.product(a, a, expected);
			@memset(actual, 0xa5);
			squareMagnitudesU64Fast(a, actual[1 .. 1 + 2 * sz]);
			var got_len = 2 * sz;
			while (got_len > 0 and actual[1 + got_len - 1] == 0) got_len -= 1;
			try testing.expectEqualSlices(u8, expected[0..exp_len], actual[1..][0..got_len]);
			try testing.expectEqual(@as(u8, 0xa5), actual[0]);
			try testing.expectEqual(@as(u8, 0xa5), actual[actual.len - 1]);
		}
	}
}
