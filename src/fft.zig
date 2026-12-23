// FFT-based multiplication for very large bignums via Number-Theoretic
// Transform (NTT) over a prime field.
//
// Byte-digit convolution uses radix-2/radix-4 NTTs. Every stored coefficient,
// twiddle and transformed residue is a canonical positive signed-BLIP encoding
// in a fixed-capacity slot (see fft_residue.zig). Arithmetic scalars and SIMD
// lanes exist only temporarily between reads and encoded writes.
// Single-prime, two-prime CRT and Goldilocks implementations are provided.
// Their applicability depends on transform length and coefficient bounds.
// References: Cooley & Tukey (1965), Schönhage & Strassen (1971).

const std = @import("std");
pub const residue = @import("fft_residue.zig").Small;
pub const gold_residue = @import("fft_residue.zig").Gold;
pub const gold_shifted_residue = @import("fft_residue.zig").ShiftedGold;
pub const gold_centered_residue = @import("fft_residue.zig").CenteredGold;
pub const gold_centered_fast_residue = @import("fft_residue.zig").CenteredGoldFast;
pub const shifted_residue = @import("fft_residue.zig").Shifted(P);

// ── Field parameters (single-prime variant) ──────────────────────────────────

/// Prime modulus. 998244353 = 119 * 2^23 + 1. Supports NTT lengths up to 2^23.
pub const P: u64 = 998244353;

/// A primitive root of P (i.e., its order in (Z/pZ)* is p-1).
/// 3 is a primitive root of 998244353.
pub const PRIMITIVE_ROOT: u64 = 3;

/// Largest NTT length our prime can support.
pub const MAX_NTT_LEN: usize = 1 << 23;

// ── Modular arithmetic ──────────────────────────────────────────────────────

/// (a + b) mod P. Both inputs assumed to be in [0, P).
pub inline fn addModP(a: u64, b: u64) u64 {
	const sum = a + b;
	return if (sum >= P) sum - P else sum;
}

/// (a - b) mod P. Both inputs assumed to be in [0, P).
pub inline fn subModP(a: u64, b: u64) u64 {
	return if (a >= b) a - b else a + P - b;
}

/// (a * b) mod P. Inputs in [0, P). Result in [0, P).
/// P fits in 30 bits, so a*b fits in 60 bits — well within u64 — then we
/// reduce by `% P`. Since P is comptime, the compiler lowers `% P` to a
/// magic-number multiply (Granlund-Möller) on aarch64 — ~5 cycles vs ~10
/// for hardware udiv.
///
/// **Hand-rolled Barrett experiment (2026-05-02):** Tried Barrett with
/// M = floor(2^64 / P) = 18479187002 and a single conditional subtract.
/// Provably correct (passes 100K random tests + 8240 GMP cross-checks),
/// but **measurably SLOWER** than `% P` in the FFT benchmarks: 202386 ns
/// vs 191583 ns at 32K-bit Mp.mul (~5% regression). Asm inspection
/// shows why: the compiler's `% P` lowering produces a 3-instruction
/// inner loop body (`mul, umulh, msub`) with the magic-constant load
/// hoisted out, while Barrett needs `mul, umulh, madd, add, cmp, csel`
/// (6 instructions) for the conditional subtract that the compiler's
/// tighter precision avoids. Conclusion: LLVM's magic-number lowering
/// for a 30-bit comptime divisor is essentially optimal — no Barrett
/// formulation in u64 arithmetic can beat it without losing the
/// correction step. Left here as a documented null-result so future
/// agents don't re-explore the same dead end.
///
/// **Prior bug (2026-05 abandoned attempt):** used M = floor(2^60 / P)
/// with shift k = 60. The Barrett bound `q - q_hat <= 2` requires
/// `k >= bitlen(P) + bitlen(x_max)`, NOT just `k = bitlen(P)`.
/// With k = 60, q_hat can undershoot by ~2^30, leaving r many P's
/// above the modulus.
pub inline fn mulModP(a: u64, b: u64) u64 {
	return (a * b) % P;
}

/// b^e mod P. Standard square-and-multiply.
pub fn powMod(b: u64, e: u64, m: u64) u64 {
	var base = b % m;
	var exp = e;
	var result: u64 = 1;
	while (exp > 0) {
		if (exp & 1 == 1) result = (result * base) % m;
		base = (base * base) % m;
		exp >>= 1;
	}
	return result;
}

// ── Primitive Nth root of unity ─────────────────────────────────────────────

/// Returns ω such that ω^N ≡ 1 (mod P) and no smaller positive power. N must
/// be a power of 2 dividing (P - 1) = 119 * 2^23. So N ≤ 2^23.
pub fn nthRootOfUnity(N: usize) u64 {
	std.debug.assert(N > 0 and N <= MAX_NTT_LEN);
	std.debug.assert(N & (N - 1) == 0); // power of 2
	// ω = g^((P-1)/N) mod P
	const exponent: u64 = (P - 1) / @as(u64, @intCast(N));
	return powMod(PRIMITIVE_ROOT, exponent, P);
}

/// Modular inverse of x mod P, via Fermat's little theorem: x^(P-2) ≡ x⁻¹.
pub inline fn invModP(x: u64) u64 {
	return powMod(x, P - 2, P);
}

/// All modes store canonical BLIP integers. Shifted modes encode r+p;
/// boundary mode subtracts p on reads, arithmetic mode keeps [p,2p) operands.
pub const SmallResidueMode = enum { canonical, shifted_boundary, shifted_arithmetic };
fn SmallField(comptime mode: SmallResidueMode) type {
	return struct {
		const shifted = shifted_residue;
		const direct = mode == .shifted_arithmetic;
		pub const slot_bytes = residue.slot_bytes;
		pub const encoded = if (mode == .canonical) residue.encoded else shifted.encoded;
		pub const clear = if (mode == .canonical) residue.clear else shifted.clear;
		pub fn read(bytes: []const u8, index: usize) u64 {
			if (mode == .canonical) return residue.read(bytes, index);
			const value = shifted.read(bytes, index);
			return if (direct) value else value - P;
		}
		pub fn write(bytes: []u8, index: usize, value: u64) void {
			if (mode == .canonical) return residue.write(bytes, index, value);
			shifted.write(bytes, index, if (direct) value else value + P);
		}
		pub fn fromReduced(value: u64) u64 {
			std.debug.assert(value < P);
			return if (direct) value + P else value;
		}
		pub fn toReduced(value: u64) u64 {
			if (direct) std.debug.assert(value >= P and value < 2 * P);
			return if (direct) value - P else value;
		}
		pub inline fn add(a: u64, b: u64) u64 {
			if (!direct) return addModP(a, b);
			const sum = a + b - P;
			return if (sum >= 2 * P) sum - P else sum;
		}
		pub inline fn sub(a: u64, b: u64) u64 {
			if (!direct) return subModP(a, b);
			const diff = a + P - b;
			return if (diff < P) diff + P else diff;
		}
		pub inline fn mul(a: u64, b: u64) u64 {
			return (a * b) % P + if (direct) P else @as(u64, 0);
		}
		pub inline fn add2(a: @Vector(2, u64), b: @Vector(2, u64)) @Vector(2, u64) {
			if (!direct) return addModP_x2(a, b);
			const p: @Vector(2, u64) = @splat(P);
			const sum = a + b - p;
			return @select(u64, sum >= p + p, sum - p, sum);
		}
		pub inline fn sub2(a: @Vector(2, u64), b: @Vector(2, u64)) @Vector(2, u64) {
			if (!direct) return subModP_x2(a, b);
			const p: @Vector(2, u64) = @splat(P);
			const diff = a + p - b;
			return @select(u64, diff < p, diff + p, diff);
		}
		pub inline fn mul2(a: @Vector(2, u64), b: @Vector(2, u64)) @Vector(2, u64) {
			return .{ mul(a[0], b[0]), mul(a[1], b[1]) };
		}
	};
}

// ── Bit-reversal permutation ────────────────────────────────────────────────

/// In-place bit-reversal permutation. For each index i, swap a[i] with
/// a[bitreverse(i, log2(n))]. Used by iterative Cooley-Tukey NTT to put
/// inputs in the order the radix-2 butterfly expects.
pub fn bitReversePermute(a: []u8) void {
	bitReversePermuteScoped(.canonical, a);
}
fn bitReversePermuteScoped(comptime mode: SmallResidueMode, a: []u8) void {
	const codec = SmallField(mode);
	const n = (a.len / codec.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0); // power of 2
	var j: usize = 0;
	var i: usize = 1;
	while (i < n) : (i += 1) {
		// Compute next bit-reversed counter j.
		var bit = n >> 1;
		while (j & bit != 0) {
			j ^= bit;
			bit >>= 1;
		}
		j ^= bit;
		if (i < j) {
			const swap_value = codec.read(a, i);
			codec.write(a, i, codec.read(a, j));
			codec.write(a, j, swap_value);
		}
	}
}

// ── Forward / inverse NTT ───────────────────────────────────────────────────

/// Iterative radix-2 Cooley-Tukey NTT using precomputed twiddles.
/// `twiddles[j] = omega_n^j` for j in 0..n/2, where omega_n is the chosen
/// (forward = ω; inverse = ω⁻¹) primitive nth root of unity. Caller is
/// responsible for the inverse-transform 1/N scaling pass; this routine
/// performs only the butterflies.
///
/// At level `len`, butterfly k uses twiddle omega_n^(k * (n/len)) — i.e., we
/// stride into the same precomputed table rather than recomputing per-level.
/// This collapses 1 mulModP per butterfly vs. the naive
/// "running w = w * w_len" form.
pub fn nttWithTwiddles(a: []u8, twiddles: []const u8) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((twiddles.len / residue.slot_bytes) >= n / 2);

	bitReversePermute(a);

	var len: usize = 2;
	while (len <= n) : (len <<= 1) {
		const stride = n / len;
		const half = len >> 1;
		var i: usize = 0;
		while (i < n) : (i += len) {
			var k: usize = 0;
			while (k < half) : (k += 1) {
				const w = residue.read(twiddles, k * stride);
				const u = residue.read(a, i + k);
				const t = mulModP(residue.read(a, i + k + half), w);
				residue.write(a, i + k, addModP(u, t));
				residue.write(a, i + k + half, subModP(u, t));
			}
		}
	}
}

/// Convenience wrapper that builds the twiddle table on the stack and runs
/// `nttWithTwiddles`, then scales by N⁻¹ on inverse. For test/use up to
/// n = 8192 (twiddle table = 64 KB on the stack). Production path
/// (`mulMagnitudes`) computes twiddles once on the heap and shares them
/// across the three NTT calls (forward A, forward B, inverse).
pub fn ntt(a: []u8, invert: bool) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert(n <= 8192); // stack twiddles cap

	var tw_buf: [4096 * residue.slot_bytes]u8 = undefined;
	const tw = tw_buf[(0) * residue.slot_bytes .. (n / 2) * residue.slot_bytes];
	const omega_n = blk: {
		const root = nthRootOfUnity(n);
		break :blk if (invert) invModP(root) else root;
	};
	residue.write(tw, 0, 1);
	var j: usize = 1;
	while (j < n / 2) : (j += 1) residue.write(tw, j, mulModP(residue.read(tw, j - 1), omega_n));

	nttWithTwiddles(a, tw);

	if (invert) {
		const n_inv = invModP(@intCast(n));
		for (0..(a.len / residue.slot_bytes)) |element| residue.write(a, element, mulModP(residue.read(a, element), n_inv));
	}
}

// ── Byte-magnitude FFT multiplication ───────────────────────────────────────

/// Maximum combined operand length (a.len + b.len) supportable by the
/// single-prime variant. Constraint: at NTT length N (next pow2 ≥ a.len+b.len),
/// each pointwise convolution sum is ≤ N · 255² and must fit in one residue
/// mod P. Worst case: a_len = b_len, max_sum = min(a_len, b_len) · 255² < P.
/// Empirically: at a_len = b_len = 4096, max_sum ≈ 2.66·10⁸ < P ≈ 9.98·10⁸.
/// Add a comfortable margin: cap at a_len + b_len ≤ 14000.
pub const MAX_FFT_COMBINED_LEN: usize = 14000;

/// Multiply two unsigned magnitudes (little-endian byte arrays) via NTT.
/// Returns the byte length of the product (trailing zeros trimmed).
///
/// Preconditions:
///   - a.len + b.len ≤ MAX_FFT_COMBINED_LEN
///   - out.len ≥ a.len + b.len
///
/// Algorithm: zero-pad both operands to power-of-2 length N, forward-NTT,
/// pointwise-multiply mod P, inverse-NTT, then byte-carry-propagate the
/// resulting digit-sum array back to bytes.
pub fn mulMagnitudes(allocator: std.mem.Allocator, a: []const u8, b: []const u8, out: []u8) !usize {
	if (a.len == 0 or b.len == 0) return 0;
	const need_len = a.len + b.len;
	std.debug.assert(out.len >= need_len);
	std.debug.assert(need_len <= MAX_FFT_COMBINED_LEN);

	var N: usize = 1;
	while (N < need_len) N <<= 1;

	const pa = try allocator.alloc(u8, (N) * residue.slot_bytes);
	defer allocator.free(pa);
	const pb = try allocator.alloc(u8, (N) * residue.slot_bytes);
	defer allocator.free(pb);
	const tw_fwd = try allocator.alloc(u8, (N / 2) * residue.slot_bytes);
	defer allocator.free(tw_fwd);
	const tw_inv = try allocator.alloc(u8, (N / 2) * residue.slot_bytes);
	defer allocator.free(tw_inv);
	const stockham_scratch = try allocator.alloc(u8, (N) * residue.slot_bytes);
	defer allocator.free(stockham_scratch);

	return mulMagnitudesWithScratch(a, b, out, pa, pb, tw_fwd, tw_inv, stockham_scratch);
}

/// E.1 + E.2 — caller-supplied scratch variant of `mulMagnitudes`. The
/// caller owns five buffers covering all internal state:
///   pa, pb            : N BLIP slots each (digit buffers)
///   tw_fwd, tw_inv    : N/2 BLIP slots each (precomputed twiddle tables)
///   stockham_scratch  : N BLIP slots (workspace for alternate Stockham kernels)
/// where N = next_pow2(a.len + b.len).
///
/// Eliminates the 4-5 per-call alloc/free pairs that previously dominated
/// the wall-clock budget for FFT-path multiplies (each ~1-2 K ns on libc
/// malloc; ~5-10 K ns total at N=8192). With this entry point the only
/// per-call cost is the actual transform work.
///
/// Uses fused radix-4 stages to reduce BLIP decode/encode round trips.
/// The final inverse scaling feeds the carry loop directly in registers.
/// Scratch values are canonical BLIP representatives in [P,2P), including
/// zero stored as P. Inspect them with shifted_residue, not the reduced codec.
/// Stockham scratch remains accepted for alternate kernels.
pub fn mulMagnitudesWithScratch(
	a: []const u8,
	b: []const u8,
	out: []u8,
	pa: []u8,
	pb: []u8,
	tw_fwd: []u8,
	tw_inv: []u8,
	stockham_scratch: []u8,
) usize {
	return mulMagnitudesScoped(.shifted_arithmetic, a, b, out, pa, pb, tw_fwd, tw_inv, stockham_scratch);
}

/// Compare canonical encodings and shifted representatives within one kernel.
pub fn mulMagnitudesScoped(
	comptime mode: SmallResidueMode,
	a: []const u8,
	b: []const u8,
	out: []u8,
	pa: []u8,
	pb: []u8,
	tw_fwd: []u8,
	tw_inv: []u8,
	stockham_scratch: []u8,
) usize {
	const codec = SmallField(mode);
	if (a.len == 0 or b.len == 0) return 0;
	const need_len = a.len + b.len;
	std.debug.assert(out.len >= need_len);
	std.debug.assert(need_len <= MAX_FFT_COMBINED_LEN);

	var N: usize = 1;
	while (N < need_len) N <<= 1;
	std.debug.assert((pa.len / codec.slot_bytes) >= N);
	std.debug.assert((pb.len / codec.slot_bytes) >= N);
	std.debug.assert((tw_fwd.len / codec.slot_bytes) >= N / 2);
	std.debug.assert((tw_inv.len / codec.slot_bytes) >= N / 2);
	std.debug.assert((stockham_scratch.len / codec.slot_bytes) >= N);

	const pa_n = pa[(0) * codec.slot_bytes .. (N) * codec.slot_bytes];
	const pb_n = pb[(0) * codec.slot_bytes .. (N) * codec.slot_bytes];
	const tw_fwd_n = tw_fwd[(0) * codec.slot_bytes .. (N / 2) * codec.slot_bytes];
	const tw_inv_n = tw_inv[(0) * codec.slot_bytes .. (N / 2) * codec.slot_bytes];

	// Precompute twiddles once, reuse across 3 NTT calls (forward A,
	// forward B, inverse). Cuts per-call mulModP count nearly in half.
	const root = nthRootOfUnity(N);
	const omega_n = codec.fromReduced(root);
	const omega_n_inv = codec.fromReduced(invModP(root));
	codec.write(tw_fwd_n, 0, codec.fromReduced(1));
	codec.write(tw_inv_n, 0, codec.fromReduced(1));
	{
		var j: usize = 1;
		while (j < N / 2) : (j += 1) {
			codec.write(tw_fwd_n, j, codec.mul(codec.read(tw_fwd_n, j - 1), omega_n));
			codec.write(tw_inv_n, j, codec.mul(codec.read(tw_inv_n, j - 1), omega_n_inv));
		}
	}

	codec.clear(pa_n);
	codec.clear(pb_n);
	for (a, 0..) |byte, i| codec.write(pa_n, i, codec.fromReduced(byte));
	for (b, 0..) |byte, i| codec.write(pb_n, i, codec.fromReduced(byte));

	nttRadix4Scoped(mode, pa_n, tw_fwd_n);
	nttRadix4Scoped(mode, pb_n, tw_fwd_n);
	for (0..N) |i| codec.write(pa_n, i, codec.mul(codec.read(pa_n, i), codec.read(pb_n, i)));
	nttRadix4Scoped(mode, pa_n, tw_inv_n);
	const n_inv = codec.fromReduced(invModP(@intCast(N)));

	// Carry propagation through the byte-output buffer.
	var carry: u64 = 0;
	var i: usize = 0;
	while (i < need_len) : (i += 1) {
		const val = codec.toReduced(codec.mul(codec.read(pa_n, i), n_inv)) + carry;
		out[i] = @truncate(val & 0xFF);
		carry = val >> 8;
	}
	std.debug.assert(carry == 0);

	var len = need_len;
	while (len > 0 and out[len - 1] == 0) len -= 1;
	return len;
}

// ── Two-prime CRT NTT (extended-range variant) ──────────────────────────────
//
// The single-prime path above caps min(a,b) * 65025 < P ≈ 9.98e8, i.e. ~7K
// bytes per operand for equal sizes. To extend the range we run the entire
// pointwise convolution under TWO different NTT-friendly primes and combine
// the per-digit residues via the Chinese Remainder Theorem (CRT). Each digit
// is then known exactly modulo p1 * p2 ≈ 2^59, big enough to hold sums up to
// ~32K bytes per operand (max digit sum = 32768 * 65025 ≈ 2.13e9 << 2^59).
//
// Architecture: the NTT primitives are parameterized over a `Field` struct
// (the prime, primitive root, and supported transform length). The original
// single-prime API (`mulMagnitudes`, `mulModP`, `nttWithTwiddles`, etc.)
// stays untouched so all existing tests and callers keep working.

/// Compile-time description of an NTT-friendly prime field.
pub const Field = struct {
	p: u64,
	primitive_root: u64,
	max_ntt_len: usize,

	/// (a + b) mod self.p. Inputs assumed in [0, self.p).
	pub inline fn addMod(comptime self: Field, a: u64, b: u64) u64 {
		const sum = a + b;
		return if (sum >= self.p) sum - self.p else sum;
	}

	/// (a - b) mod self.p. Inputs in [0, self.p).
	pub inline fn subMod(comptime self: Field, a: u64, b: u64) u64 {
		return if (a >= b) a - b else a + self.p - b;
	}

	/// (a * b) mod self.p. Each prime fits in 30 bits so a*b fits in 60 bits;
	/// the Zig compiler lowers `% self.p` to a magic-number multiply (constant
	/// divisor known at comptime).
	pub inline fn mulMod(comptime self: Field, a: u64, b: u64) u64 {
		return (a * b) % self.p;
	}

	/// b^e mod self.p via square-and-multiply.
	pub fn powMod(comptime self: Field, b: u64, e: u64) u64 {
		var base = b % self.p;
		var exp = e;
		var result: u64 = 1;
		while (exp > 0) {
			if (exp & 1 == 1) result = self.mulMod(result, base);
			base = self.mulMod(base, base);
			exp >>= 1;
		}
		return result;
	}

	/// Modular inverse via Fermat's little theorem.
	pub inline fn invMod(comptime self: Field, x: u64) u64 {
		return self.powMod(x, self.p - 2);
	}

	/// Primitive Nth root of unity, N a power of 2 ≤ self.max_ntt_len.
	pub fn nthRootOfUnity(comptime self: Field, N: usize) u64 {
		std.debug.assert(N > 0 and N <= self.max_ntt_len);
		std.debug.assert(N & (N - 1) == 0);
		const exp: u64 = (self.p - 1) / @as(u64, @intCast(N));
		return self.powMod(self.primitive_root, exp);
	}
};

/// Field 1: the same prime used by the single-prime path.
/// 998244353 = 119 * 2^23 + 1, primitive root 3. NTT lengths up to 2^23.
pub const F1: Field = .{ .p = 998244353, .primitive_root = 3, .max_ntt_len = 1 << 23 };

/// Field 2: a second NTT-friendly prime, coprime with F1.
/// 985661441 = 235 * 2^22 + 1, primitive root 3. NTT lengths up to 2^22.
/// Combined modulus p1 * p2 ≈ 9.84 × 10^17 ≈ 2^59.77 — comfortably within
/// u64 and far above any per-digit convolution sum we will generate.
pub const F2: Field = .{ .p = 985661441, .primitive_root = 3, .max_ntt_len = 1 << 22 };

/// Modular inverse of F1.p (mod F2.p), precomputed at comptime for the
/// CRT (Garner) reconstruction. Computing it inside `mulMagnitudesCRT`
/// would needlessly recompute on every call.
pub const F1_INV_MOD_F2: u64 = F2.invMod(F1.p % F2.p);

/// Generic iterative radix-2 Cooley-Tukey NTT. Same algorithm as
/// `nttWithTwiddles` but parameterized by a comptime field.
pub fn nttGeneric(comptime field: Field, a: []u8, twiddles: []const u8) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((twiddles.len / residue.slot_bytes) >= n / 2);

	bitReversePermute(a);

	var len: usize = 2;
	while (len <= n) : (len <<= 1) {
		const stride = n / len;
		const half = len >> 1;
		var i: usize = 0;
		while (i < n) : (i += len) {
			var k: usize = 0;
			while (k < half) : (k += 1) {
				const w = residue.read(twiddles, k * stride);
				const u = residue.read(a, i + k);
				const t = field.mulMod(residue.read(a, i + k + half), w);
				residue.write(a, i + k, field.addMod(u, t));
				residue.write(a, i + k + half, field.subMod(u, t));
			}
		}
	}
}

/// Run the full convolution (forward A, forward B, pointwise mul, inverse,
/// 1/N scale) under one field. Output is the per-digit residue mod field.p.
fn convolveOnce(
	comptime field: Field,
	allocator: std.mem.Allocator,
	a: []const u8,
	b: []const u8,
	N: usize,
	out: []u8,
) !void {
	std.debug.assert((out.len / residue.slot_bytes) == N);
	std.debug.assert(N <= field.max_ntt_len);

	const pa = try allocator.alloc(u8, (N) * residue.slot_bytes);
	defer allocator.free(pa);
	const pb = try allocator.alloc(u8, (N) * residue.slot_bytes);
	defer allocator.free(pb);
	const tw_fwd = try allocator.alloc(u8, (N / 2) * residue.slot_bytes);
	defer allocator.free(tw_fwd);
	const tw_inv = try allocator.alloc(u8, (N / 2) * residue.slot_bytes);
	defer allocator.free(tw_inv);

	const omega_n = field.nthRootOfUnity(N);
	const omega_n_inv = field.invMod(omega_n);
	residue.write(tw_fwd, 0, 1);
	residue.write(tw_inv, 0, 1);
	{
		var j: usize = 1;
		while (j < N / 2) : (j += 1) {
			residue.write(tw_fwd, j, field.mulMod(residue.read(tw_fwd, j - 1), omega_n));
			residue.write(tw_inv, j, field.mulMod(residue.read(tw_inv, j - 1), omega_n_inv));
		}
	}

	@memset(pa, 0);
	@memset(pb, 0);
	for (a, 0..) |byte, i| residue.write(pa, i, byte);
	for (b, 0..) |byte, i| residue.write(pb, i, byte);

	nttGeneric(field, pa, tw_fwd);
	nttGeneric(field, pb, tw_fwd);
	for (0..N) |i| residue.write(pa, i, field.mulMod(residue.read(pa, i), residue.read(pb, i)));
	nttGeneric(field, pa, tw_inv);
	const n_inv = field.invMod(@intCast(N));
	for (0..(pa.len / residue.slot_bytes)) |i| residue.write(out, i, field.mulMod(residue.read(pa, i), n_inv));
}

/// CRT combine using Garner's form. Given r1 ≡ x (mod p1) and r2 ≡ x (mod p2)
/// with 0 ≤ x < p1*p2, returns x. All in u64 since p1*p2 < 2^60.
inline fn crtCombine(r1: u64, r2: u64) u64 {
	// diff = (r2 - r1) mod p2
	const diff = if (r2 >= r1) r2 - r1 else r2 + F2.p - r1;
	// k = diff * F1_INV_MOD_F2 mod p2
	const k = (diff * F1_INV_MOD_F2) % F2.p;
	// x = r1 + p1 * k  (fits in u64 since r1 < p1, k < p2, p1*p2 < 2^60)
	return r1 + F1.p * k;
}

/// Maximum combined operand length supported by the two-prime CRT variant.
/// Constraint: NTT length must be ≤ min(F1.max_ntt_len, F2.max_ntt_len) = 2^22.
/// And per-digit sum must fit in p1*p2 (~2^60); for byte digits this is
/// min(a,b) * 65025 < 2^60, far beyond what NTT length restricts.
/// Practical cap: a.len + b.len ≤ 2^22 = 4194304 bytes. We cap at 65536 to
/// keep allocations sane (the four u64 arrays at N=2^17 already cost 4 MB).
pub const MAX_FFT_CRT_COMBINED_LEN: usize = 65536;

/// Multiply two unsigned magnitudes via two-prime NTT + CRT reconstruction.
/// Same I/O contract as `mulMagnitudes` but supports operands up to ~32K bytes
/// each (256K bits combined). Internally runs the convolution twice — once
/// under F1, once under F2 — then merges via Garner's CRT to recover each
/// per-digit sum exactly, before the byte carry-propagation pass.
pub fn mulMagnitudesCRT(
	allocator: std.mem.Allocator,
	a: []const u8,
	b: []const u8,
	out: []u8,
) !usize {
	if (a.len == 0 or b.len == 0) return 0;
	const need_len = a.len + b.len;
	std.debug.assert(out.len >= need_len);
	std.debug.assert(need_len <= MAX_FFT_CRT_COMBINED_LEN);

	var N: usize = 1;
	while (N < need_len) N <<= 1;
	std.debug.assert(N <= F1.max_ntt_len);
	std.debug.assert(N <= F2.max_ntt_len);

	const c1 = try allocator.alloc(u8, (N) * residue.slot_bytes);
	defer allocator.free(c1);
	const c2 = try allocator.alloc(u8, (N) * residue.slot_bytes);
	defer allocator.free(c2);

	try convolveOnce(F1, allocator, a, b, N, c1);
	try convolveOnce(F2, allocator, a, b, N, c2);

	// Reconstructed coefficients exceed a field residue; carry directly in registers.

	var carry: u64 = 0;
	var i: usize = 0;
	while (i < need_len) : (i += 1) {
		const val = crtCombine(residue.read(c1, i), residue.read(c2, i)) + carry;
		out[i] = @truncate(val & 0xFF);
		carry = val >> 8;
	}
	std.debug.assert(carry == 0);

	var len = need_len;
	while (len > 0 and out[len - 1] == 0) len -= 1;
	return len;
}

// ── NEON SIMD vectorized modular arithmetic (M6-4-A) ────────────────────────
//
// On aarch64, @Vector(2, u64) lowers to a 128-bit NEON register. Lane-wise
// arithmetic ops compile to NEON `add.2d`, `sub.2d`, etc. The conditional
// "subtract P if sum >= P" pattern lowers via @select to `cmhs.2d` + `bsl`.
//
// The 30-bit prime P = 998244353 means inputs fit in 32 bits, but we keep
// the lane width at u64 because (a) NEON has no 64x64 high-half multiply for
// the scalar Granlund-Möller magic-number reduction we want to vectorize in
// A.3, and (b) staying in u64 avoids any narrow/widen ceremony at boundaries.

/// Lane-wise (a + b) mod P. Each lane independent. Inputs assumed in [0, P).
/// Lowers to NEON add.2d + cmhs.2d + bsl on aarch64. ~1.5–2× scalar throughput
/// expected once both lanes are useful work.
///
/// Note: `corrected` uses wrapping `-%` because the un-selected lane (where
/// sum < P) would otherwise underflow and trip Debug-mode integer safety
/// checks. ReleaseFast discards the wrapped value via @select, but Debug
/// fires the panic before the select runs.
pub inline fn addModP_x2(a: @Vector(2, u64), b: @Vector(2, u64)) @Vector(2, u64) {
	const sum = a + b;
	const p_vec: @Vector(2, u64) = @splat(P);
	const ge_mask = sum >= p_vec; // @Vector(2, bool)
	const corrected = sum -% p_vec;
	return @select(u64, ge_mask, corrected, sum);
}

/// Lane-wise (a - b) mod P. Each lane independent. Inputs in [0, P).
/// `direct` uses wrapping `-%` for the same Debug-safety reason as addModP_x2.
pub inline fn subModP_x2(a: @Vector(2, u64), b: @Vector(2, u64)) @Vector(2, u64) {
	const p_vec: @Vector(2, u64) = @splat(P);
	const lt_mask = a < b; // @Vector(2, bool)
	const wrapped = a + p_vec -% b;
	const direct = a -% b;
	return @select(u64, lt_mask, wrapped, direct);
}

/// Lane-wise (a * b) mod P. Each lane independent. Inputs in [0, P), result in [0, P).
/// Approach: extract scalar, run scalar mulModP, recombine. The compiler MAY
/// auto-vectorize the magic-number `% P` lowering across the two lanes; if so
/// we get the win for free. Empirically (see microbench output) we measure
/// whether this beats two scalar calls or whether a more elaborate hand
/// vectorization is needed.
///
/// Why not a hand-rolled NEON umulh? aarch64 NEON has no `umulh.2d`; you'd
/// compose it from four umull2 (u32×u32→u64) and adds, which is more work
/// than the scalar pipeline already does. This implementation deliberately
/// goes through scalar so we can compare against that lower bound.
///
/// **2026-05-02 (M6-4-A.6):** This wrapper is preserved for callers that need
/// strict normal-form `(a*b)%P` semantics. The actual FFT path now goes
/// through `montMul_x2` (Montgomery form) — see `mulMagnitudes` and
/// `nttWithTwiddlesMontVec`. Montgomery multiplication has no `umulh`
/// dependency: it uses two 64x64→64 multiplies + one add + one shift +
/// vectorized conditional subtract, which IS NEON-friendly.
pub inline fn mulModP_x2(a: @Vector(2, u64), b: @Vector(2, u64)) @Vector(2, u64) {
	// Pull lanes into scalars, reduce, repack. The scalar `% P` lowering is
	// essentially optimal (mul + umulh + msub) and the compiler may even
	// schedule both lanes' reductions in parallel — measure to find out.
	const r0 = (a[0] * b[0]) % P;
	const r1 = (a[1] * b[1]) % P;
	return .{ r0, r1 };
}

// ── Montgomery arithmetic mod P (M6-4-A.6 / M6-4-B) ────────────────────────
//
// Montgomery form: x_m = x * R mod P where R = 2^32 (chosen so that division
// by R is a free 32-bit shift and that mod-R is a free 32-bit truncation).
// All arithmetic stays in Mont form throughout the NTT; we convert in/out at
// the boundaries (inputs once, outputs once). The big win is that Montgomery
// multiplication has no `umulh` dependency — only 64x64→64 mul + add + shift +
// conditional subtract — all of which vectorize on NEON `@Vector(2, u64)`.
//
// Algorithm (Mont reduction of T < P*R = P*2^32 < 2^62):
//   m = (T mod 2^32) * P_NEG_INV mod 2^32   // low 32-bit mul, low 32 bits
//   t = (T + m * P) >> 32                   // m*P fits in u64 (< 2^62)
//   if t >= P: t -= P                       // single conditional subtract
//
// For inputs a_m, b_m < P < 2^30: T = a_m * b_m < 2^60, satisfying T < P*R.
//
// Constants:
//   R = 2^32
//   P_NEG_INV = (-P)^(-1) mod R = R - P^(-1) mod R = 998244351
//   R2_MOD_P  = R^2 mod P = 932051910  (used to convert into Mont form)
//   ONE_MOD_P = R mod P    = 301989884  (Mont form of 1, useful as identity)
//
// To convert: x_m = mont_mul(x, R2_MOD_P).
// From Mont:  x   = mont_mul(x_m, 1).

/// (-P)^(-1) mod 2^32. Constant input to every Montgomery reduction.
pub const P_NEG_INV: u64 = 998244351;

/// R^2 mod P where R = 2^32. Used to enter Montgomery form: `toMont(x) = montMul(x, R2_MOD_P)`.
pub const R2_MOD_P: u64 = 932051910;

/// R mod P where R = 2^32. The Mont-form representation of 1 (multiplicative
/// identity in Montgomery space).
pub const ONE_MOD_P: u64 = 301989884;

/// Scalar Montgomery multiplication: returns `(a_m * b_m * R^(-1)) mod P`.
/// Both inputs and output are in Montgomery form. T = a_m * b_m must satisfy
/// T < P*R ≈ 2^62; for inputs < P < 2^30 this gives T < 2^60, well within bounds.
pub inline fn montMul(a_m: u64, b_m: u64) u64 {
	const T: u64 = a_m *% b_m;
	const m: u64 = (T & 0xFFFFFFFF) *% P_NEG_INV & 0xFFFFFFFF;
	const t: u64 = (T +% m *% P) >> 32;
	return if (t >= P) t - P else t;
}

/// Convert a normal-form residue x ∈ [0, P) into Montgomery form: x_m = x * R mod P.
pub inline fn toMont(x: u64) u64 {
	return montMul(x, R2_MOD_P);
}

/// Convert a Montgomery-form residue x_m back to normal form: x = x_m * R^(-1) mod P.
/// Implemented as `montMul(x_m, 1)` since `montMul(a, 1) = a * R^(-1) mod P`.
pub inline fn fromMont(x_m: u64) u64 {
	return montMul(x_m, 1);
}

/// Vectorized Montgomery multiplication on `@Vector(2, u64)`. Both inputs and
/// output are in Montgomery form.
///
/// **Hybrid scheduling for Apple M4:** the M4 has dual scalar mul pipes (≤2
/// 64×64 muls per cycle) but only 1–2 NEON pipes that ALSO service vector
/// add/sub/load/store. Pure-NEON Mont (using umull.2d for T=a*b) saturates
/// the NEON pipe and crowds out the surrounding butterfly ops. So we instead
/// compute `T = a*b` via two scalar 32×32→64 muls (free use of scalar pipes
/// while NEON handles the surrounding adds), then do the rest of the
/// Montgomery reduction in vector registers (mul.2s + umlal.2d + cmhs.2d).
///
/// Per-butterfly: 2 scalar muls + 3 NEON ops (vs `% P` path: 2 scalar muls +
/// 2 scalar umulh + 2 scalar msub = 6 scalar ops, no NEON math). The big
/// difference is umulh elimination — umulh has higher latency than mul on M4
/// and only one umulh-capable pipe (per Apple optimization guides).
pub inline fn montMul_x2(a_m: @Vector(2, u64), b_m: @Vector(2, u64)) @Vector(2, u64) {
	const p_neg_inv_v32: @Vector(2, u32) = @splat(@as(u32, @intCast(P_NEG_INV)));
	const p_v32: @Vector(2, u32) = @splat(@as(u32, @intCast(P)));
	const p_v: @Vector(2, u64) = @splat(P);
	const shift32: @Vector(2, u6) = @splat(32);

	// T = a*b via scalar 32×32→64 muls (use scalar pipes; cheap because
	// inputs are u32-bounded). Then pack into a vector for the reduction.
	const t0: u64 = (a_m[0] & 0xFFFFFFFF) * (b_m[0] & 0xFFFFFFFF);
	const t1: u64 = (a_m[1] & 0xFFFFFFFF) * (b_m[1] & 0xFFFFFFFF);
	const T: @Vector(2, u64) = .{ t0, t1 };

	// T_lo32 (just the low 32 bits, as u32 vector).
	const T_lo32: @Vector(2, u32) = .{ @truncate(t0), @truncate(t1) };

	// m = (T_lo32 * P_NEG_INV) low 32 bits — single mul.2s, two lanes.
	const m32: @Vector(2, u32) = T_lo32 *% p_neg_inv_v32;

	// t = (T + m * P) >> 32. m*P fits in u64; expressed via umlal.2d
	// (multiply-accumulate) the compiler will fuse into a single instruction.
	const mp: @Vector(2, u64) = @as(@Vector(2, u64), m32) *% @as(@Vector(2, u64), p_v32);
	const t = (T +% mp) >> shift32;

	// Conditional subtract: vectorized cmhs.2d + select. Wrapping `-%` so
	// the un-selected lane (t < P) doesn't trip Debug-mode integer safety.
	const ge_mask = t >= p_v;
	const corrected = t -% p_v;
	return @select(u64, ge_mask, corrected, t);
}

// ── Mont-form NTT helpers ──────────────────────────────────────────────────

/// Same iterative radix-2 Cooley-Tukey NTT as `nttWithTwiddlesVec`, but
/// operates on Montgomery-form data with Montgomery-form twiddles. The add/sub
/// operations are unchanged (Mont form is linear: `Mont(a+b) = Mont(a)+Mont(b)`),
/// only the multiplication switches to `montMul_x2`. This is the routine that
/// gives the FFT path its real win — Mp.mul drops materially at 32K+ bit.
pub fn nttWithTwiddlesMontVec(a: []u8, twiddles_m: []const u8) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((twiddles_m.len / residue.slot_bytes) >= n / 2);

	bitReversePermute(a);

	var len: usize = 2;
	while (len <= n) : (len <<= 1) {
		const stride = n / len;
		const half = len >> 1;
		var i: usize = 0;
		if (half == 1) {
			// Scalar fallback for the smallest level (no pair to vectorize).
			while (i < n) : (i += len) {
				const w = residue.read(twiddles_m, 0); // Mont(1) = ONE_MOD_P
				const u = residue.read(a, i);
				const t = montMul(residue.read(a, i + 1), w);
				residue.write(a, i, addModP(u, t));
				residue.write(a, i + 1, subModP(u, t));
			}
		} else {
			while (i < n) : (i += len) {
				var k: usize = 0;
				while (k < half) : (k += 2) {
					const w_pair: @Vector(2, u64) = .{
						residue.read(twiddles_m, k * stride),
						residue.read(twiddles_m, (k + 1) * stride),
					};
					const a_lo: @Vector(2, u64) = .{ residue.read(a, i + k), residue.read(a, i + k + 1) };
					const a_hi: @Vector(2, u64) = .{ residue.read(a, i + k + half), residue.read(a, i + k + 1 + half) };
					const t_pair = montMul_x2(a_hi, w_pair);
					const new_lo = addModP_x2(a_lo, t_pair);
					const new_hi = subModP_x2(a_lo, t_pair);
					residue.write(a, i + k, new_lo[0]);
					residue.write(a, i + k + 1, new_lo[1]);
					residue.write(a, i + k + half, new_hi[0]);
					residue.write(a, i + k + 1 + half, new_hi[1]);
				}
			}
		}
	}
}

// ── Vectorized NTT inner loop (M6-4-A.4) ────────────────────────────────────
//
// Same algorithm as `nttWithTwiddles`, but for level `len >= 4` (i.e.,
// `half >= 2`) the inner butterfly loop is unrolled by 2 and run through the
// `@Vector(2, u64)` modular primitives. At level `len = 2` (`half = 1`) there
// is no pair to vectorize, so we fall back to scalar for that one level.
//
// Memory layout is unchanged: lanes (k, k+1) within one block (i, len) are
// adjacent in `a[]` for both the lo (`a[i+k]`) and hi (`a[i+k+half]`) halves,
// so the loads/stores compress to two contiguous u64 pairs per butterfly pair.
// Twiddle indices `k*stride` and `(k+1)*stride` are NOT adjacent (they're
// stride apart), so we materialize the twiddle pair via two scalar reads.
pub fn nttWithTwiddlesVec(a: []u8, twiddles: []const u8) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((twiddles.len / residue.slot_bytes) >= n / 2);

	bitReversePermute(a);

	var len: usize = 2;
	while (len <= n) : (len <<= 1) {
		const stride = n / len;
		const half = len >> 1;
		var i: usize = 0;
		if (half == 1) {
			// Scalar fallback for the smallest level — no pair to vectorize.
			while (i < n) : (i += len) {
				const w = residue.read(twiddles, 0); // == 1, but we read for symmetry
				const u = residue.read(a, i);
				const t = mulModP(residue.read(a, i + 1), w);
				residue.write(a, i, addModP(u, t));
				residue.write(a, i + 1, subModP(u, t));
			}
		} else {
			// half >= 2 and is even (always — half = len/2, len pow2 >= 4).
			while (i < n) : (i += len) {
				var k: usize = 0;
				while (k < half) : (k += 2) {
					const w_pair: @Vector(2, u64) = .{
						residue.read(twiddles, k * stride),
						residue.read(twiddles, (k + 1) * stride),
					};
					const a_lo: @Vector(2, u64) = .{ residue.read(a, i + k), residue.read(a, i + k + 1) };
					const a_hi: @Vector(2, u64) = .{ residue.read(a, i + k + half), residue.read(a, i + k + 1 + half) };
					const t_pair = mulModP_x2(a_hi, w_pair);
					const new_lo = addModP_x2(a_lo, t_pair);
					const new_hi = subModP_x2(a_lo, t_pair);
					residue.write(a, i + k, new_lo[0]);
					residue.write(a, i + k + 1, new_lo[1]);
					residue.write(a, i + k + half, new_hi[0]);
					residue.write(a, i + k + 1 + half, new_hi[1]);
				}
			}
		}
	}
}

// ── Stockham auto-sort NTT (M6-4-C) ─────────────────────────────────────────
//
// Cooley-Tukey requires a separate bit-reversal permutation pass before the
// butterflies. Stockham's variant interleaves the permutation INTO the
// butterflies by reading from one buffer and writing to another, with output
// indices computed so that the result lands in natural order. After log2(N)
// passes (ping-ponging buffers each pass), the data is naturally ordered. No
// explicit permutation pass.
//
// Trade-off: requires a second N-element scratch buffer (in-place is impossible
// with this index pattern). The cost-saving is the bit-reversal pass at N=8192
// is ~8K memory swaps; eliminating it across 3 NTT calls per multiply saves
// real time at large N.
//
// Buffer plumbing: pass `s` reads from `src` and writes to `dst`, then we swap
// pointers. After log2(N) passes, the natural-order output lives in:
//   - `a` if log2(N) is even (after even number of swaps)
//   - `scratch` if log2(N) is odd (we memcpy back to `a` so the output is
//     always in `a`).
//
// Index pattern (decimation-in-time, radix-2):
//   At pass s with m = 2^(s+1), m2 = m/2, L = N/m groups:
//     for q in 0..L, j in 0..m2:
//       w = twiddles[j * (N/m)]
//       x = src[q*m2 + j]              (lower half of group, source-side)
//       y = src[q*m2 + j + N/2]        (partner is N/2 away in source)
//       dst[q*m + j]      = x + w*y
//       dst[q*m + j + m2] = x - w*y
//
// We linearize the (q, j) pairs as p = 0..N/2 with q = p / m2, j = p % m2.

/// Scalar Stockham auto-sort NTT. `a` and `scratch` must be the same length
/// (a power of 2). `twiddles[j] = omega_n^j` for j in 0..n/2 (same convention
/// as `nttWithTwiddles`). On return, the natural-order transform lives in `a`;
/// `scratch` is clobbered.
pub fn nttStockham(a: []u8, scratch: []u8, twiddles: []const u8) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((scratch.len / residue.slot_bytes) == n);
	std.debug.assert((twiddles.len / residue.slot_bytes) >= n / 2);

	const half_n = n >> 1;
	var src: []u8 = a;
	var dst: []u8 = scratch;

	var m: usize = 2;
	while (m <= n) : (m <<= 1) {
		const m2 = m >> 1;
		const stride = n / m; // twiddle stride at this pass
		// L = n / m groups. Each group consumes m2 source pairs (lo at
		// q*m2+j, hi at q*m2+j+half_n) and writes m destinations.
		var q: usize = 0;
		while (q < n) : (q += m) {
			// q here is the destination block start (q*m in the formula
			// above maps to this loop's q because we iterate q_idx by m).
			const q_idx = q / m; // 0..L-1
			const src_base = q_idx * m2;
			var j: usize = 0;
			while (j < m2) : (j += 1) {
				const w = residue.read(twiddles, j * stride);
				const x = residue.read(src, src_base + j);
				const y = residue.read(src, src_base + j + half_n);
				const t = mulModP(y, w);
				residue.write(dst, q + j, addModP(x, t));
				residue.write(dst, q + j + m2, subModP(x, t));
			}
		}
		// Ping-pong.
		const tmp = src;
		src = dst;
		dst = tmp;
	}

	// After log2(n) swaps, `src` holds the result. If log2(n) is even,
	// `src == a` already (last swap put it back). If odd, `src == scratch`
	// and we must copy into `a` so callers find the result in `a`.
	if (src.ptr != a.ptr) {
		@memcpy(a, src);
	}
}

/// Vectorized Stockham auto-sort NTT. Same algorithm as `nttStockham`, but the
/// inner butterfly loop is unrolled by 2 and run through `@Vector(2, u64)` SIMD
/// modular primitives — exactly mirroring the relationship between
/// `nttWithTwiddles` and `nttWithTwiddlesVec`.
///
/// At pass `m == 2` (m2 == 1), there is no pair to vectorize; we fall back to
/// scalar for that one level.
///
/// Note: `dst[q + j]` and `dst[q + j + m2]` are stored to two destination lanes
/// that are `m2` apart. For `m2 >= 2` we can vectorize across `j` and
/// `j+1` (which are adjacent in `dst` for both halves), exactly as the
/// Cooley-Tukey vec form does. Source loads at `src_base + j` and
/// `src_base + j + 1` are also adjacent.
pub fn nttStockhamVec(a: []u8, scratch: []u8, twiddles: []const u8) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((scratch.len / residue.slot_bytes) == n);
	std.debug.assert((twiddles.len / residue.slot_bytes) >= n / 2);

	const half_n = n >> 1;
	var src: []u8 = a;
	var dst: []u8 = scratch;

	var m: usize = 2;
	while (m <= n) : (m <<= 1) {
		const m2 = m >> 1;
		const stride = n / m;
		if (m2 == 1) {
			// Scalar fallback at the smallest level.
			var q: usize = 0;
			while (q < n) : (q += m) {
				const q_idx = q / m;
				const src_base = q_idx * m2;
				const w = residue.read(twiddles, 0); // == 1
				const x = residue.read(src, src_base);
				const y = residue.read(src, src_base + half_n);
				const t = mulModP(y, w);
				residue.write(dst, q, addModP(x, t));
				residue.write(dst, q + 1, subModP(x, t));
			}
		} else {
			// m2 >= 2 (and is a power of 2) so we can step j by 2.
			var q: usize = 0;
			while (q < n) : (q += m) {
				const q_idx = q / m;
				const src_base = q_idx * m2;
				var j: usize = 0;
				while (j < m2) : (j += 2) {
					const w_pair: @Vector(2, u64) = .{
						residue.read(twiddles, j * stride),
						residue.read(twiddles, (j + 1) * stride),
					};
					const x_pair: @Vector(2, u64) = .{
						residue.read(src, src_base + j),
						residue.read(src, src_base + j + 1),
					};
					const y_pair: @Vector(2, u64) = .{
						residue.read(src, src_base + j + half_n),
						residue.read(src, src_base + j + 1 + half_n),
					};
					const t_pair = mulModP_x2(y_pair, w_pair);
					const new_lo = addModP_x2(x_pair, t_pair);
					const new_hi = subModP_x2(x_pair, t_pair);
					residue.write(dst, q + j, new_lo[0]);
					residue.write(dst, q + j + 1, new_lo[1]);
					residue.write(dst, q + j + m2, new_hi[0]);
					residue.write(dst, q + j + 1 + m2, new_hi[1]);
				}
			}
		}
		// Ping-pong.
		const tmp = src;
		src = dst;
		dst = tmp;
	}

	if (src.ptr != a.ptr) {
		@memcpy(a, src);
	}
}

/// **M6-4-E.3 (2026-05-14) — NEGATIVE EMPIRICAL RESULT.** Stockham +
/// Montgomery hybrid. The HYPOTHESIS was that combining Stockham (which
/// eliminates the bit-reversal pass) with Montgomery (which avoids the
/// `umulh` dependency in the inner mul) would compound to a 13–15% net
/// speedup over `nttStockhamVec`, hitting the M6-4-E.3 PLAN.md target
/// without writing inline asm.
///
/// Microbench reality on M-series:
///   N=8192:    nttStockhamMontVec 37050 ns vs nttStockhamVec 33235 ns → 0.90× (10% SLOWER)
///   N=32768:   nttStockhamMontVec 180515 ns vs nttStockhamVec 167765 ns → 0.93× (7% SLOWER)
///
/// Why the hybrid fails: although `montMul_x2` is ~10% faster per-call
/// than `mulModP_x2` (microbench: 0.720 vs 0.799 ns/op), the full-NTT-pass
/// inner loop is bound by L1 load/store traffic at these working sizes —
/// not mul throughput. The per-mul advantage is invisible against the
/// memory-bandwidth ceiling. AND the lane-extract / scalar-mul / lane-reinsert
/// pattern in `mulModP_x2` pairs better with the surrounding NEON adds than
/// `montMul_x2`'s mostly-vector reduction (which competes with addModP_x2 /
/// subModP_x2 for NEON pipe issue slots).
///
/// Conclusion: kept as a building block + correctness-validated reference
/// for future architectures (e.g., x86_64 Zen 4 where the Apple-specific
/// "dual scalar pipe + crowded NEON" analysis doesn't apply). NOT routed
/// into `mulMagnitudes` production path — `nttStockhamVec` remains the
/// winner on M-series.
///
/// Inputs MUST be in Montgomery form (caller converts via `toMont` before
/// the NTT and `fromMont` after the inverse). Twiddles must also be Mont-form.
///
/// Algorithm and memory layout are identical to `nttStockhamVec` — only the
/// inner mul switches from scalar `% P` to `montMul_x2`. add/sub are linear
/// under Montgomery (Mont(a+b) = Mont(a) + Mont(b)) so addModP_x2 / subModP_x2
/// are unchanged.
pub fn nttStockhamMontVec(a: []u8, scratch: []u8, twiddles_m: []const u8) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((scratch.len / residue.slot_bytes) == n);
	std.debug.assert((twiddles_m.len / residue.slot_bytes) >= n / 2);

	const half_n = n >> 1;
	var src: []u8 = a;
	var dst: []u8 = scratch;

	var m: usize = 2;
	while (m <= n) : (m <<= 1) {
		const m2 = m >> 1;
		const stride = n / m;
		if (m2 == 1) {
			// Scalar fallback at the smallest level.
			var q: usize = 0;
			while (q < n) : (q += m) {
				const q_idx = q / m;
				const src_base = q_idx * m2;
				const w = residue.read(twiddles_m, 0); // Mont(1) = ONE_MOD_P
				const x = residue.read(src, src_base);
				const y = residue.read(src, src_base + half_n);
				const t = montMul(y, w);
				residue.write(dst, q, addModP(x, t));
				residue.write(dst, q + 1, subModP(x, t));
			}
		} else {
			var q: usize = 0;
			while (q < n) : (q += m) {
				const q_idx = q / m;
				const src_base = q_idx * m2;
				var j: usize = 0;
				while (j < m2) : (j += 2) {
					const w_pair: @Vector(2, u64) = .{
						residue.read(twiddles_m, j * stride),
						residue.read(twiddles_m, (j + 1) * stride),
					};
					const x_pair: @Vector(2, u64) = .{
						residue.read(src, src_base + j),
						residue.read(src, src_base + j + 1),
					};
					const y_pair: @Vector(2, u64) = .{
						residue.read(src, src_base + j + half_n),
						residue.read(src, src_base + j + 1 + half_n),
					};
					const t_pair = montMul_x2(y_pair, w_pair);
					const new_lo = addModP_x2(x_pair, t_pair);
					const new_hi = subModP_x2(x_pair, t_pair);
					residue.write(dst, q + j, new_lo[0]);
					residue.write(dst, q + j + 1, new_lo[1]);
					residue.write(dst, q + j + m2, new_hi[0]);
					residue.write(dst, q + j + 1 + m2, new_hi[1]);
				}
			}
		}
		const tmp = src;
		src = dst;
		dst = tmp;
	}

	if (src.ptr != a.ptr) {
		@memcpy(a, src);
	}
}

/// **M6-4-E.3 (2026-05-14) attempt B**: Stockham vec NTT, manually
/// unrolled by 2 (so each iteration processes 4 butterflies = 2 NEON
/// pairs instead of 1). Hypothesis: more independent work in flight gives
/// the scheduler more room to hide the mul → umulh → msub critical-path
/// latency in the per-lane scalar reduction.
///
/// At m2 == 2 the unroll exactly fills the level (one iteration per group);
/// at m2 == 1 we fall back to the existing scalar path. For m2 ≥ 4 we run
/// the unrolled body, then a tail-fixup for any odd remainder pair (since
/// m2 is always a power of 2 ≥ 2, m2 % 4 ∈ {0, 2}; the tail handles m2=2).
pub fn nttStockhamVecU4(a: []u8, scratch: []u8, twiddles: []const u8) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((scratch.len / residue.slot_bytes) == n);
	std.debug.assert((twiddles.len / residue.slot_bytes) >= n / 2);

	const half_n = n >> 1;
	var src: []u8 = a;
	var dst: []u8 = scratch;

	var m: usize = 2;
	while (m <= n) : (m <<= 1) {
		const m2 = m >> 1;
		const stride = n / m;
		if (m2 == 1) {
			// Scalar fallback at the smallest level.
			var q: usize = 0;
			while (q < n) : (q += m) {
				const q_idx = q / m;
				const src_base = q_idx * m2;
				const w = residue.read(twiddles, 0);
				const x = residue.read(src, src_base);
				const y = residue.read(src, src_base + half_n);
				const t = mulModP(y, w);
				residue.write(dst, q, addModP(x, t));
				residue.write(dst, q + 1, subModP(x, t));
			}
		} else if (m2 == 2) {
			// Single pair per group (no unroll possible — m2 == 2 means j ∈ {0}).
			var q: usize = 0;
			while (q < n) : (q += m) {
				const q_idx = q / m;
				const src_base = q_idx * m2;
				const w_pair: @Vector(2, u64) = .{ residue.read(twiddles, 0), residue.read(twiddles, stride) };
				const x_pair: @Vector(2, u64) = .{ residue.read(src, src_base), residue.read(src, src_base + 1) };
				const y_pair: @Vector(2, u64) = .{ residue.read(src, src_base + half_n), residue.read(src, src_base + 1 + half_n) };
				const t_pair = mulModP_x2(y_pair, w_pair);
				const new_lo = addModP_x2(x_pair, t_pair);
				const new_hi = subModP_x2(x_pair, t_pair);
				residue.write(dst, q, new_lo[0]);
				residue.write(dst, q + 1, new_lo[1]);
				residue.write(dst, q + m2, new_hi[0]);
				residue.write(dst, q + m2 + 1, new_hi[1]);
			}
		} else {
			// m2 ≥ 4 — unroll body by 2 (= 4 butterflies per iteration).
			var q: usize = 0;
			while (q < n) : (q += m) {
				const q_idx = q / m;
				const src_base = q_idx * m2;
				var j: usize = 0;
				while (j < m2) : (j += 4) {
					// Pair 0: butterflies j, j+1.
					const w0: @Vector(2, u64) = .{
						residue.read(twiddles, j * stride),
						residue.read(twiddles, (j + 1) * stride),
					};
					const x0: @Vector(2, u64) = .{
						residue.read(src, src_base + j),
						residue.read(src, src_base + j + 1),
					};
					const y0: @Vector(2, u64) = .{
						residue.read(src, src_base + j + half_n),
						residue.read(src, src_base + j + 1 + half_n),
					};
					// Pair 1: butterflies j+2, j+3.
					const w1: @Vector(2, u64) = .{
						residue.read(twiddles, (j + 2) * stride),
						residue.read(twiddles, (j + 3) * stride),
					};
					const x1: @Vector(2, u64) = .{
						residue.read(src, src_base + j + 2),
						residue.read(src, src_base + j + 3),
					};
					const y1: @Vector(2, u64) = .{
						residue.read(src, src_base + j + 2 + half_n),
						residue.read(src, src_base + j + 3 + half_n),
					};
					// Compute both pairs' mods in immediate succession so the
					// scheduler can interleave the dependency chains.
					const t0 = mulModP_x2(y0, w0);
					const t1 = mulModP_x2(y1, w1);
					const lo0 = addModP_x2(x0, t0);
					const lo1 = addModP_x2(x1, t1);
					const hi0 = subModP_x2(x0, t0);
					const hi1 = subModP_x2(x1, t1);
					residue.write(dst, q + j, lo0[0]);
					residue.write(dst, q + j + 1, lo0[1]);
					residue.write(dst, q + j + 2, lo1[0]);
					residue.write(dst, q + j + 3, lo1[1]);
					residue.write(dst, q + j + m2, hi0[0]);
					residue.write(dst, q + j + m2 + 1, hi0[1]);
					residue.write(dst, q + j + m2 + 2, hi1[0]);
					residue.write(dst, q + j + m2 + 3, hi1[1]);
				}
			}
		}
		const tmp = src;
		src = dst;
		dst = tmp;
	}

	if (src.ptr != a.ptr) {
		@memcpy(a, src);
	}
}

/// **M6-4-E.3 attempt C — RESULT: no improvement over U4.** Stockham
/// vec NTT unrolled by 4 (= 8 butterflies per iteration). Tested whether
/// more ILP would keep paying off after the U4 win.
///
/// Microbench (3 runs, M-series, N=8192):
///   nttStockhamVecU4: 32045 / 30365 / 33125 ns
///   nttStockhamVecU8: 33035 / 30950 / 31620 ns
///   speedup U8/U4:    0.970× / 0.981× / 1.048× — at the noise floor
///
/// Conclusion: at U4 we appear to hit the L1 load/store-bandwidth ceiling
/// for this NTT-pass working set (~64KB at N=8192). Each butterfly moves
/// ~80 bytes (3 loads + 2 stores × 16B); 4 butterflies × 5 NEON-equiv
/// memory ops = 20 loads/cycle pressure on the LSU. More butterflies in
/// flight don't help because compute isn't the bottleneck.
///
/// Kept as a measured data point (and as the place to plug in any future
/// cache-tile-blocked variant that operates on 8 butterflies' worth of
/// data with explicit prefetch / re-use patterns). NOT wired into the
/// mulMagnitudes production path — U4 remains the winner.
pub fn nttStockhamVecU8(a: []u8, scratch: []u8, twiddles: []const u8) void {
	const n = (a.len / residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((scratch.len / residue.slot_bytes) == n);
	std.debug.assert((twiddles.len / residue.slot_bytes) >= n / 2);

	const half_n = n >> 1;
	var src: []u8 = a;
	var dst: []u8 = scratch;

	var m: usize = 2;
	while (m <= n) : (m <<= 1) {
		const m2 = m >> 1;
		const stride = n / m;
		if (m2 < 8) {
			// Fall back to U4 (which itself falls back further for m2<4).
			// Avoids duplicating all the small-m2 paths here.
			nttStockhamVecU4Body(src, dst, twiddles, m, m2, stride, half_n, n);
		} else {
			// m2 ≥ 8 — unroll by 4 (= 8 butterflies per iter).
			var q: usize = 0;
			while (q < n) : (q += m) {
				const q_idx = q / m;
				const src_base = q_idx * m2;
				var j: usize = 0;
				while (j < m2) : (j += 8) {
					const w0: @Vector(2, u64) = .{ residue.read(twiddles, (j + 0) * stride), residue.read(twiddles, (j + 1) * stride) };
					const w1: @Vector(2, u64) = .{ residue.read(twiddles, (j + 2) * stride), residue.read(twiddles, (j + 3) * stride) };
					const w2: @Vector(2, u64) = .{ residue.read(twiddles, (j + 4) * stride), residue.read(twiddles, (j + 5) * stride) };
					const w3: @Vector(2, u64) = .{ residue.read(twiddles, (j + 6) * stride), residue.read(twiddles, (j + 7) * stride) };
					const x0: @Vector(2, u64) = .{ residue.read(src, src_base + j + 0), residue.read(src, src_base + j + 1) };
					const x1: @Vector(2, u64) = .{ residue.read(src, src_base + j + 2), residue.read(src, src_base + j + 3) };
					const x2: @Vector(2, u64) = .{ residue.read(src, src_base + j + 4), residue.read(src, src_base + j + 5) };
					const x3: @Vector(2, u64) = .{ residue.read(src, src_base + j + 6), residue.read(src, src_base + j + 7) };
					const y0: @Vector(2, u64) = .{ residue.read(src, src_base + j + 0 + half_n), residue.read(src, src_base + j + 1 + half_n) };
					const y1: @Vector(2, u64) = .{ residue.read(src, src_base + j + 2 + half_n), residue.read(src, src_base + j + 3 + half_n) };
					const y2: @Vector(2, u64) = .{ residue.read(src, src_base + j + 4 + half_n), residue.read(src, src_base + j + 5 + half_n) };
					const y3: @Vector(2, u64) = .{ residue.read(src, src_base + j + 6 + half_n), residue.read(src, src_base + j + 7 + half_n) };
					const t0 = mulModP_x2(y0, w0);
					const t1 = mulModP_x2(y1, w1);
					const t2 = mulModP_x2(y2, w2);
					const t3 = mulModP_x2(y3, w3);
					const lo0 = addModP_x2(x0, t0);
					const lo1 = addModP_x2(x1, t1);
					const lo2 = addModP_x2(x2, t2);
					const lo3 = addModP_x2(x3, t3);
					const hi0 = subModP_x2(x0, t0);
					const hi1 = subModP_x2(x1, t1);
					const hi2 = subModP_x2(x2, t2);
					const hi3 = subModP_x2(x3, t3);
					residue.write(dst, q + j + 0, lo0[0]);
					residue.write(dst, q + j + 1, lo0[1]);
					residue.write(dst, q + j + 2, lo1[0]);
					residue.write(dst, q + j + 3, lo1[1]);
					residue.write(dst, q + j + 4, lo2[0]);
					residue.write(dst, q + j + 5, lo2[1]);
					residue.write(dst, q + j + 6, lo3[0]);
					residue.write(dst, q + j + 7, lo3[1]);
					residue.write(dst, q + j + m2 + 0, hi0[0]);
					residue.write(dst, q + j + m2 + 1, hi0[1]);
					residue.write(dst, q + j + m2 + 2, hi1[0]);
					residue.write(dst, q + j + m2 + 3, hi1[1]);
					residue.write(dst, q + j + m2 + 4, hi2[0]);
					residue.write(dst, q + j + m2 + 5, hi2[1]);
					residue.write(dst, q + j + m2 + 6, hi3[0]);
					residue.write(dst, q + j + m2 + 7, hi3[1]);
				}
			}
		}
		const tmp = src;
		src = dst;
		dst = tmp;
	}

	if (src.ptr != a.ptr) {
		@memcpy(a, src);
	}
}

/// Helper used by nttStockhamVecU8 for small-m2 levels — runs ONE level
/// of the U4 algorithm. Exists so the U8 path can delegate without
/// re-implementing the small-m2 branches.
fn nttStockhamVecU4Body(
	src: []u8,
	dst: []u8,
	twiddles: []const u8,
	m: usize,
	m2: usize,
	stride: usize,
	half_n: usize,
	n: usize,
) void {
	if (m2 == 1) {
		var q: usize = 0;
		while (q < n) : (q += m) {
			const q_idx = q / m;
			const src_base = q_idx * m2;
			const w = residue.read(twiddles, 0);
			const x = residue.read(src, src_base);
			const y = residue.read(src, src_base + half_n);
			const t = mulModP(y, w);
			residue.write(dst, q, addModP(x, t));
			residue.write(dst, q + 1, subModP(x, t));
		}
	} else if (m2 == 2) {
		var q: usize = 0;
		while (q < n) : (q += m) {
			const q_idx = q / m;
			const src_base = q_idx * m2;
			const w_pair: @Vector(2, u64) = .{ residue.read(twiddles, 0), residue.read(twiddles, stride) };
			const x_pair: @Vector(2, u64) = .{ residue.read(src, src_base), residue.read(src, src_base + 1) };
			const y_pair: @Vector(2, u64) = .{ residue.read(src, src_base + half_n), residue.read(src, src_base + 1 + half_n) };
			const t_pair = mulModP_x2(y_pair, w_pair);
			const new_lo = addModP_x2(x_pair, t_pair);
			const new_hi = subModP_x2(x_pair, t_pair);
			residue.write(dst, q, new_lo[0]);
			residue.write(dst, q + 1, new_lo[1]);
			residue.write(dst, q + m2, new_hi[0]);
			residue.write(dst, q + m2 + 1, new_hi[1]);
		}
	} else {
		// m2 == 4 — single U4 pass per group.
		var q: usize = 0;
		while (q < n) : (q += m) {
			const q_idx = q / m;
			const src_base = q_idx * m2;
			const w0: @Vector(2, u64) = .{ residue.read(twiddles, 0), residue.read(twiddles, stride) };
			const w1: @Vector(2, u64) = .{ residue.read(twiddles, 2 * stride), residue.read(twiddles, 3 * stride) };
			const x0: @Vector(2, u64) = .{ residue.read(src, src_base + 0), residue.read(src, src_base + 1) };
			const x1: @Vector(2, u64) = .{ residue.read(src, src_base + 2), residue.read(src, src_base + 3) };
			const y0: @Vector(2, u64) = .{ residue.read(src, src_base + 0 + half_n), residue.read(src, src_base + 1 + half_n) };
			const y1: @Vector(2, u64) = .{ residue.read(src, src_base + 2 + half_n), residue.read(src, src_base + 3 + half_n) };
			const t0 = mulModP_x2(y0, w0);
			const t1 = mulModP_x2(y1, w1);
			const lo0 = addModP_x2(x0, t0);
			const lo1 = addModP_x2(x1, t1);
			const hi0 = subModP_x2(x0, t0);
			const hi1 = subModP_x2(x1, t1);
			residue.write(dst, q + 0, lo0[0]);
			residue.write(dst, q + 1, lo0[1]);
			residue.write(dst, q + 2, lo1[0]);
			residue.write(dst, q + 3, lo1[1]);
			residue.write(dst, q + m2 + 0, hi0[0]);
			residue.write(dst, q + m2 + 1, hi0[1]);
			residue.write(dst, q + m2 + 2, hi1[0]);
			residue.write(dst, q + m2 + 3, hi1[1]);
		}
	}
}

// ── Radix-4 NTT (M6-4-D) ───────────────────────────────────────────────────
//
// Cooley-Tukey radix-4 in-place NTT, expressed as a *fused pair of radix-2
// stages*. After bit-reversal, two consecutive radix-2 levels (call them
// inner=2M and outer=L=4M) operate on the same 4-element stride pattern:
//   indices (i+k, i+k+M, i+k+2M, i+k+3M)  — call them (a, b, c, d)
//
// The two-stage radix-2 sequence is:
//   Stage 2M (twiddle w2k = ω_L^(2k)):
//     A = a + w2k·b      B = a - w2k·b
//     C = c + w2k·d      D = c - w2k·d
//   Stage L (twiddles w_k = ω_L^k for the (A,C) pair,
//                     w_kM = ω_L^(k+M) = ω_L^k · ω_4 for the (B,D) pair):
//     a' = A + w_k·C     c' = A - w_k·C
//     b' = B + w_kM·D    d' = B - w_kM·D
//
// Mul count vs naive radix-2 two-stage (no k=0 skip): both = 4 muls per
// 4-element group.  Memory I/O per group: 4 reads + 4 writes vs 8 reads +
// 8 writes for the two separate radix-2 passes — i.e. ~2× reduction in
// L1/L2 traffic at outer levels, which is where wall-clock time lives at
// N≈8192 (working set ~64KB exceeds L1).
//
// Mixed-radix handling for log2(N) ODD (e.g. N=8192 → log2=13):
//   - bit-reverse
//   - one initial radix-2 pass at len=2  (consumes 1 stage)
//   - log4(N/2) radix-4 fused passes from L=8 up to L=N  (consumes the rest)
//
// Twiddle table convention is unchanged: twiddles[j] = ω_N^j for j ∈ [0, N/2).
// Twiddle reads at the radix-4 stage:
//   w_k   = twiddles[k     · (N/L)]
//   w_2k  = twiddles[(2k)  · (N/L)]
//   w_kM  = twiddles[(k+M) · (N/L)]   ; note (k+M)·(N/L) = k·(N/L) + N/4
// For (k+M)·(N/L) we precompute the additive constant `i_off = N/4` once.
//
// SIMD layout: process two groups (k and k+1) per inner-loop iteration via
// `@Vector(2, u64)` lanes, exactly mirroring `nttWithTwiddlesVec`. At
// `M == 1` (the smallest radix-4 stage, only present when log2(N) is even),
// adjacent groups are NOT contiguous in memory — index pattern is
// (i, i+1, i+2, i+3) per group with i stepping by 4 — so we vectorize
// across pairs of groups within an L-block, falling back to scalar when
// only 1 group fits.
pub fn nttRadix4Vec(a: []u8, twiddles: []const u8) void {
	nttRadix4Scoped(.canonical, a, twiddles);
}
fn nttRadix4Scoped(comptime mode: SmallResidueMode, a: []u8, twiddles: []const u8) void {
	const codec = SmallField(mode);
	const n = (a.len / codec.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((twiddles.len / codec.slot_bytes) >= n / 2);

	bitReversePermuteScoped(mode, a);

	const log2_n = std.math.log2_int(usize, n);
	var cur_L: usize = 1;

	// If log2(N) is odd, do one radix-2 stage at len=2 first so the
	// remaining stages fit a clean log4 ladder.
	if (log2_n & 1 == 1) {
		var i: usize = 0;
		while (i < n) : (i += 2) {
			const u = codec.read(a, i);
			const t = codec.read(a, i + 1); // twiddle = 1
			codec.write(a, i, codec.add(u, t));
			codec.write(a, i + 1, codec.sub(u, t));
		}
		cur_L = 2;
	}

	// Radix-4 fused stages: L = 4·cur_L each pass.
	while (cur_L < n) {
		const L = cur_L * 4;
		const M = L / 4;
		const stride = n / L;
		// (k+M)·stride = k·stride + M·stride = k·stride + N/4. Since the
		// twiddle table indexes ω_N^j, the offset for w_{k+M} is N/4.
		const i_off: usize = n / 4;

		var i: usize = 0;
		while (i < n) : (i += L) {
			// Per group at offset k: we touch (i+k, i+k+M, i+k+2M, i+k+3M).
			// Two consecutive groups (k, k+1) use the same stride pattern
			// shifted by 1, so their loads/stores compress to vector pairs.
			if (M == 1) {
				// Only one group per L-block — no pair to vectorize.
				const a_v = codec.read(a, i);
				const b_v = codec.read(a, i + 1);
				const c_v = codec.read(a, i + 2);
				const d_v = codec.read(a, i + 3);
				const w_k = codec.read(twiddles, 0); // = 1
				const w_2k = codec.read(twiddles, 0); // = 1
				const w_kM = codec.read(twiddles, i_off); // ω_4
				// Stage 2M butterflies (twiddle = 1, so multiply skipped here
				// by virtue of identity — but we keep the form for clarity).
				const tb = codec.mul(b_v, w_2k);
				const A = codec.add(a_v, tb);
				const B = codec.sub(a_v, tb);
				const td0 = codec.mul(d_v, w_2k);
				const C = codec.add(c_v, td0);
				const D = codec.sub(c_v, td0);
				// Stage L butterflies.
				const tC = codec.mul(C, w_k);
				const out_a = codec.add(A, tC);
				const out_c = codec.sub(A, tC);
				const tD = codec.mul(D, w_kM);
				const out_b = codec.add(B, tD);
				const out_d = codec.sub(B, tD);
				codec.write(a, i, out_a);
				codec.write(a, i + 1, out_b);
				codec.write(a, i + 2, out_c);
				codec.write(a, i + 3, out_d);
			} else {
				// M >= 2 (and a power of 2): vectorize two adjacent groups.
				var k: usize = 0;
				while (k < M) : (k += 2) {
					// Twiddle pairs: w_k for (k, k+1); w_2k for (2k, 2k+2);
					// w_kM for (k+M, k+1+M).
					const w_k_pair: @Vector(2, u64) = .{
						codec.read(twiddles, k * stride),
						codec.read(twiddles, (k + 1) * stride),
					};
					const w_2k_pair: @Vector(2, u64) = .{
						codec.read(twiddles, (2 * k) * stride),
						codec.read(twiddles, (2 * (k + 1)) * stride),
					};
					const w_kM_pair: @Vector(2, u64) = .{
						codec.read(twiddles, k * stride + i_off),
						codec.read(twiddles, (k + 1) * stride + i_off),
					};

					// Load 4-element group for k and k+1, packed into pairs.
					const av: @Vector(2, u64) = .{ codec.read(a, i + k), codec.read(a, i + k + 1) };
					const bv: @Vector(2, u64) = .{ codec.read(a, i + k + M), codec.read(a, i + k + 1 + M) };
					const cv: @Vector(2, u64) = .{ codec.read(a, i + k + 2 * M), codec.read(a, i + k + 1 + 2 * M) };
					const dv: @Vector(2, u64) = .{ codec.read(a, i + k + 3 * M), codec.read(a, i + k + 1 + 3 * M) };

					// Stage 2M butterflies (twiddle w_2k for both (a,b) and (c,d)).
					const tb = codec.mul2(bv, w_2k_pair);
					const A = codec.add2(av, tb);
					const B = codec.sub2(av, tb);
					const td0 = codec.mul2(dv, w_2k_pair);
					const C = codec.add2(cv, td0);
					const D = codec.sub2(cv, td0);

					// Stage L butterflies.
					const tC = codec.mul2(C, w_k_pair);
					const out_a = codec.add2(A, tC);
					const out_c = codec.sub2(A, tC);
					const tD = codec.mul2(D, w_kM_pair);
					const out_b = codec.add2(B, tD);
					const out_d = codec.sub2(B, tD);

					// Store back into the same 4-element-per-group layout.
					codec.write(a, i + k, out_a[0]);
					codec.write(a, i + k + 1, out_a[1]);
					codec.write(a, i + k + M, out_b[0]);
					codec.write(a, i + k + 1 + M, out_b[1]);
					codec.write(a, i + k + 2 * M, out_c[0]);
					codec.write(a, i + k + 1 + 2 * M, out_c[1]);
					codec.write(a, i + k + 3 * M, out_d[0]);
					codec.write(a, i + k + 1 + 3 * M, out_d[1]);
				}
			}
		}
		cur_L = L;
	}
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "addModP / subModP basic" {
	try testing.expectEqual(@as(u64, 5), addModP(2, 3));
	try testing.expectEqual(@as(u64, 0), addModP(P - 1, 1));
	try testing.expectEqual(@as(u64, 1), addModP(P - 1, 2));
	try testing.expectEqual(@as(u64, 1), subModP(3, 2));
	try testing.expectEqual(@as(u64, P - 1), subModP(0, 1));
}

test "mulModP basic" {
	try testing.expectEqual(@as(u64, 6), mulModP(2, 3));
	try testing.expectEqual(@as(u64, 0), mulModP(0, 12345));
	// (P-1) * (P-1) mod P = 1 (since (P-1) ≡ -1, (-1)*(-1) = 1)
	try testing.expectEqual(@as(u64, 1), mulModP(P - 1, P - 1));
}

test "mulModP edge cases" {
	try testing.expectEqual(@as(u64, 0), mulModP(0, 0));
	try testing.expectEqual(@as(u64, 1), mulModP(1, 1));
	try testing.expectEqual(@as(u64, 1), mulModP(P - 1, P - 1));
	try testing.expectEqual(@as(u64, P - 1), mulModP(P - 1, 1));
	try testing.expectEqual(@as(u64, P - 1), mulModP(1, P - 1));
	try testing.expectEqual(@as(u64, ((P / 2) * (P / 2)) % P), mulModP(P / 2, P / 2));
	try testing.expectEqual(@as(u64, ((P - 2) * (P - 2)) % P), mulModP(P - 2, P - 2));
}

test "Barrett mulModP matches (a*b)%P on 100K random inputs" {
	var prng = std.Random.DefaultPrng.init(0xBEEF_CAFE);
	const rand = prng.random();
	var i: usize = 0;
	while (i < 100_000) : (i += 1) {
		const a = rand.uintLessThan(u64, P);
		const b = rand.uintLessThan(u64, P);
		const expected = (a * b) % P;
		const got = mulModP(a, b);
		if (got != expected) {
			std.debug.print("MISMATCH a={d} b={d} expected={d} got={d}\n", .{ a, b, expected, got });
			return error.TestFailed;
		}
	}
}

test "powMod identities" {
	// g^(P-1) ≡ 1 mod P (Fermat's little theorem, since g is a primitive root)
	try testing.expectEqual(@as(u64, 1), powMod(PRIMITIVE_ROOT, P - 1, P));
	// 0^anything (positive) = 0
	try testing.expectEqual(@as(u64, 0), powMod(0, 5, P));
	// anything^0 = 1
	try testing.expectEqual(@as(u64, 1), powMod(12345, 0, P));
}

test "nthRootOfUnity: ω^N = 1 and ω^(N/2) = -1 = P-1" {
	const sizes = [_]usize{ 2, 4, 8, 16, 256, 4096, 8192 };
	for (sizes) |N| {
		const omega = nthRootOfUnity(N);
		try testing.expectEqual(@as(u64, 1), powMod(omega, @intCast(N), P));
		try testing.expectEqual(@as(u64, P - 1), powMod(omega, @intCast(N / 2), P));
	}
}

test "invModP: x * x⁻¹ ≡ 1 (mod P)" {
	const cases = [_]u64{ 2, 3, 7, 12345, 998244352 };
	for (cases) |x| {
		const inv = invModP(x);
		try testing.expectEqual(@as(u64, 1), mulModP(x, inv));
	}
}

test "bitReversePermute: involution (applying twice = identity)" {
	const sizes = [_]usize{ 2, 4, 8, 16, 64, 256 };
	for (sizes) |n| {
		const a = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a);
		for (a, 0..) |*x, i| x.* = @intCast(i * 7 + 3);
		const orig = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(orig);
		@memcpy(orig, a);
		try @import("fft_test_support.zig").permute(bitReversePermute, a);
		try @import("fft_test_support.zig").permute(bitReversePermute, a);
		try testing.expectEqualSlices(u64, orig, a);
	}
}

test "bitReversePermute: known small case" {
	// n=8: bit-reverse of {0,1,2,3,4,5,6,7} = {0,4,2,6,1,5,3,7}.
	var a = [_]u64{ 0, 1, 2, 3, 4, 5, 6, 7 };
	try @import("fft_test_support.zig").permute(bitReversePermute, &a);
	try testing.expectEqualSlices(u64, &.{ 0, 4, 2, 6, 1, 5, 3, 7 }, &a);
}

test "ntt round-trip: invNtt(ntt(a)) == a" {
	const sizes = [_]usize{ 2, 4, 8, 16, 64, 256, 1024 };
	for (sizes) |n| {
		const a = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a);
		const orig = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(orig);
		var prng = std.Random.DefaultPrng.init(0xBADCAB);
		const rand = prng.random();
		for (a) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(orig, a);
		try @import("fft_test_support.zig").roundTrip(ntt, a, false);
		try @import("fft_test_support.zig").roundTrip(ntt, a, true);
		try testing.expectEqualSlices(u64, orig, a);
	}
}

// Schoolbook unsigned multiply: little-endian byte arrays. Returns out length.
fn schoolbookMul(a: []const u8, b: []const u8, out: []u8) usize {
	@memset(out[0 .. a.len + b.len], 0);
	for (a, 0..) |av, i| {
		var carry: u32 = 0;
		for (b, 0..) |bv, j| {
			const cur: u32 = @as(u32, out[i + j]) + @as(u32, av) * @as(u32, bv) + carry;
			out[i + j] = @truncate(cur & 0xFF);
			carry = cur >> 8;
		}
		out[i + b.len] = @truncate(carry);
	}
	var len = a.len + b.len;
	while (len > 0 and out[len - 1] == 0) len -= 1;
	return len;
}

test "mulMagnitudesWithScratch: caller-supplied scratch matches schoolbook" {
	// E.1 — verify the scratch-supplied form produces identical output
	// to the allocator-using wrapper, with caller owning all 5 buffers
	// (pa, pb, tw_fwd, tw_inv, stockham_scratch).
	const cases = [_]struct {
		a: []const u8,
		b: []const u8,
	}{
		.{ .a = &.{1}, .b = &.{1} },
		.{ .a = &.{0xFF}, .b = &.{0xFF} },
		.{ .a = &.{ 0x12, 0x34 }, .b = &.{ 0x56, 0x78 } },
		.{ .a = &.{ 0xFF, 0xFF, 0xFF, 0xFF }, .b = &.{ 0xFF, 0xFF, 0xFF, 0xFF } },
	};
	for (cases) |c| {
		var ref_buf: [16]u8 = undefined;
		var fft_buf: [16]u8 = undefined;
		const need_len = c.a.len + c.b.len;
		var N: usize = 1;
		while (N < need_len) N <<= 1;
		const pa = try testing.allocator.alloc(u8, (N) * residue.slot_bytes);
		defer testing.allocator.free(pa);
		const pb = try testing.allocator.alloc(u8, (N) * residue.slot_bytes);
		defer testing.allocator.free(pb);
		const tw_fwd = try testing.allocator.alloc(u8, (N / 2) * residue.slot_bytes);
		defer testing.allocator.free(tw_fwd);
		const tw_inv = try testing.allocator.alloc(u8, (N / 2) * residue.slot_bytes);
		defer testing.allocator.free(tw_inv);
		const stockham_scratch = try testing.allocator.alloc(u8, (N) * residue.slot_bytes);
		defer testing.allocator.free(stockham_scratch);

		const ref_len = schoolbookMul(c.a, c.b, &ref_buf);
		const fft_len = mulMagnitudesWithScratch(c.a, c.b, &fft_buf, pa, pb, tw_fwd, tw_inv, stockham_scratch);
		try testing.expectEqual(ref_len, fft_len);
		try testing.expectEqualSlices(u8, ref_buf[0..ref_len], fft_buf[0..fft_len]);
	}
}

test "mulMagnitudes: matches schoolbook on small known cases" {
	const cases = [_]struct {
		a: []const u8,
		b: []const u8,
	}{
		.{ .a = &.{1}, .b = &.{1} },
		.{ .a = &.{0xFF}, .b = &.{0xFF} },
		.{ .a = &.{ 0x12, 0x34 }, .b = &.{ 0x56, 0x78 } },
		.{ .a = &.{ 0xFF, 0xFF, 0xFF, 0xFF }, .b = &.{ 0xFF, 0xFF, 0xFF, 0xFF } },
	};
	for (cases) |c| {
		var ref_buf: [16]u8 = undefined;
		var fft_buf: [16]u8 = undefined;
		const ref_len = schoolbookMul(c.a, c.b, &ref_buf);
		const fft_len = try mulMagnitudes(testing.allocator, c.a, c.b, &fft_buf);
		try testing.expectEqual(ref_len, fft_len);
		try testing.expectEqualSlices(u8, ref_buf[0..ref_len], fft_buf[0..fft_len]);
	}
}

test "mulMagnitudes: matches schoolbook on random sizes 64..2048 bytes" {
	var prng = std.Random.DefaultPrng.init(0xCAFEBABEDEADBEEF);
	const rand = prng.random();
	const sizes = [_]usize{ 64, 128, 256, 512, 1024, 2048 };
	for (sizes) |sz| {
		const a = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(a);
		const b = try testing.allocator.alloc(u8, sz);
		defer testing.allocator.free(b);
		const ref = try testing.allocator.alloc(u8, 2 * sz);
		defer testing.allocator.free(ref);
		const got = try testing.allocator.alloc(u8, 2 * sz);
		defer testing.allocator.free(got);

		for (a) |*x| x.* = rand.int(u8);
		for (b) |*x| x.* = rand.int(u8);
		// Ensure top bytes are non-zero so neither operand is "shorter than declared".
		a[sz - 1] = (a[sz - 1] | 0x80);
		b[sz - 1] = (b[sz - 1] | 0x80);

		const ref_len = schoolbookMul(a, b, ref);
		const got_len = try mulMagnitudes(testing.allocator, a, b, got);
		try testing.expectEqual(ref_len, got_len);
		try testing.expectEqualSlices(u8, ref[0..ref_len], got[0..got_len]);
	}
}

test "mulMagnitudes: unequal operand lengths" {
	var prng = std.Random.DefaultPrng.init(0x1234567890ABCDEF);
	const rand = prng.random();
	const pairs = [_]struct { a: usize, b: usize }{
		.{ .a = 100, .b = 50 },
		.{ .a = 1, .b = 4096 },
		.{ .a = 4096, .b = 1 },
		.{ .a = 3000, .b = 1500 },
	};
	for (pairs) |p| {
		const a = try testing.allocator.alloc(u8, p.a);
		defer testing.allocator.free(a);
		const b = try testing.allocator.alloc(u8, p.b);
		defer testing.allocator.free(b);
		const ref = try testing.allocator.alloc(u8, p.a + p.b);
		defer testing.allocator.free(ref);
		const got = try testing.allocator.alloc(u8, p.a + p.b);
		defer testing.allocator.free(got);

		for (a) |*x| x.* = rand.int(u8);
		for (b) |*x| x.* = rand.int(u8);
		a[p.a - 1] |= 0x80;
		b[p.b - 1] |= 0x80;

		const ref_len = schoolbookMul(a, b, ref);
		const got_len = try mulMagnitudes(testing.allocator, a, b, got);
		try testing.expectEqual(ref_len, got_len);
		try testing.expectEqualSlices(u8, ref[0..ref_len], got[0..got_len]);
	}
}

test "ntt convolution theorem: invNtt(ntt(a) * ntt(b)) = a ⊛ b (acyclic via zero pad)" {
	// Multiply two small "polynomials" via NTT and compare to schoolbook.
	const a_in = [_]u64{ 3, 1, 4, 1, 5, 9, 2, 6 };
	const b_in = [_]u64{ 2, 7, 1, 8, 2, 8, 1, 8 };
	const M = a_in.len + b_in.len; // 16, already power of 2.

	var a = [_]u64{0} ** M;
	var b = [_]u64{0} ** M;
	for (a_in, 0..) |v, i| a[i] = v;
	for (b_in, 0..) |v, i| b[i] = v;

	try @import("fft_test_support.zig").roundTrip(ntt, &a, false);
	try @import("fft_test_support.zig").roundTrip(ntt, &b, false);
	var c: [M]u64 = undefined;
	for (0..M) |i| c[i] = mulModP(a[i], b[i]);
	try @import("fft_test_support.zig").roundTrip(ntt, &c, true);

	// Schoolbook reference.
	var ref = [_]u64{0} ** M;
	for (a_in, 0..) |av, i| {
		for (b_in, 0..) |bv, j| {
			ref[i + j] += av * bv;
		}
	}
	for (0..M) |i| {
		try testing.expectEqual(ref[i], c[i]);
	}
}

// ── Two-prime CRT NTT tests ─────────────────────────────────────────────────

test "mulMagnitudesCRT: matches schoolbook on small known cases" {
	const cases = [_]struct {
		a: []const u8,
		b: []const u8,
	}{
		.{ .a = &.{1}, .b = &.{1} },
		.{ .a = &.{0xFF}, .b = &.{0xFF} },
		.{ .a = &.{ 0x12, 0x34 }, .b = &.{ 0x56, 0x78 } },
		.{ .a = &.{ 0xFF, 0xFF, 0xFF, 0xFF }, .b = &.{ 0xFF, 0xFF, 0xFF, 0xFF } },
	};
	for (cases) |c| {
		var ref_buf: [16]u8 = undefined;
		var fft_buf: [16]u8 = undefined;
		const ref_len = schoolbookMul(c.a, c.b, &ref_buf);
		const fft_len = try mulMagnitudesCRT(testing.allocator, c.a, c.b, &fft_buf);
		try testing.expectEqual(ref_len, fft_len);
		try testing.expectEqualSlices(u8, ref_buf[0..ref_len], fft_buf[0..fft_len]);
	}
}

test "mulMagnitudesCRT: matches schoolbook at 1024 bytes (within single-prime range)" {
	const sz: usize = 1024;
	var prng = std.Random.DefaultPrng.init(0xDEADBEEFCAFEBABE);
	const rand = prng.random();
	const a = try testing.allocator.alloc(u8, sz);
	defer testing.allocator.free(a);
	const b = try testing.allocator.alloc(u8, sz);
	defer testing.allocator.free(b);
	const ref = try testing.allocator.alloc(u8, 2 * sz);
	defer testing.allocator.free(ref);
	const got = try testing.allocator.alloc(u8, 2 * sz);
	defer testing.allocator.free(got);

	for (a) |*x| x.* = rand.int(u8);
	for (b) |*x| x.* = rand.int(u8);
	a[sz - 1] |= 0x80;
	b[sz - 1] |= 0x80;

	const ref_len = schoolbookMul(a, b, ref);
	const got_len = try mulMagnitudesCRT(testing.allocator, a, b, got);
	try testing.expectEqual(ref_len, got_len);
	try testing.expectEqualSlices(u8, ref[0..ref_len], got[0..got_len]);
}

test "mulMagnitudesCRT: matches schoolbook at 16384 bytes per operand (beyond single-prime)" {
	const sz: usize = 16384;
	var prng = std.Random.DefaultPrng.init(0xABCDEF0123456789);
	const rand = prng.random();
	const a = try testing.allocator.alloc(u8, sz);
	defer testing.allocator.free(a);
	const b = try testing.allocator.alloc(u8, sz);
	defer testing.allocator.free(b);
	const ref = try testing.allocator.alloc(u8, 2 * sz);
	defer testing.allocator.free(ref);
	const got = try testing.allocator.alloc(u8, 2 * sz);
	defer testing.allocator.free(got);

	for (a) |*x| x.* = rand.int(u8);
	for (b) |*x| x.* = rand.int(u8);
	a[sz - 1] |= 0x80;
	b[sz - 1] |= 0x80;

	const ref_len = schoolbookMul(a, b, ref);
	const got_len = try mulMagnitudesCRT(testing.allocator, a, b, got);
	try testing.expectEqual(ref_len, got_len);
	try testing.expectEqualSlices(u8, ref[0..ref_len], got[0..got_len]);
}

test "mulMagnitudesCRT: 100 seeded products at 4096..16384 bytes match GMP" {
	var prng = std.Random.DefaultPrng.init(0x0F0E0D0C0B0A0908);
	const rand = prng.random();
	var iter: usize = 0;
	while (iter < 100) : (iter += 1) {
		// Random sizes in [4096, 16384].
		const sa = 4096 + rand.uintLessThan(usize, 16384 - 4096 + 1);
		const sb = 4096 + rand.uintLessThan(usize, 16384 - 4096 + 1);
		const a = try testing.allocator.alloc(u8, sa);
		defer testing.allocator.free(a);
		const b = try testing.allocator.alloc(u8, sb);
		defer testing.allocator.free(b);
		const ref = try testing.allocator.alloc(u8, sa + sb);
		defer testing.allocator.free(ref);
		const got = try testing.allocator.alloc(u8, sa + sb);
		defer testing.allocator.free(got);

		for (a) |*x| x.* = rand.int(u8);
		for (b) |*x| x.* = rand.int(u8);
		a[sa - 1] |= 0x80;
		b[sb - 1] |= 0x80;

		const ref_len = try @import("gmp_test_support").product(a, b, ref);
		const got_len = try mulMagnitudesCRT(testing.allocator, a, b, got);
		try testing.expectEqual(ref_len, got_len);
		try testing.expectEqualSlices(u8, ref[0..ref_len], got[0..got_len]);
	}
}

// ── M6-4-A SIMD lane-equivalence tests ──────────────────────────────────────

test "addModP_x2 / subModP_x2: edge cases (0, P-1, mid)" {
	// Hand-picked corners that exercise wrap (sum>=P, a<b) on both lanes.
	const corners = [_]struct { a0: u64, a1: u64, b0: u64, b1: u64 }{
		.{ .a0 = 0, .a1 = P - 1, .b0 = 0, .b1 = 1 }, // lane1 wraps add
		.{ .a0 = P - 1, .a1 = 5, .b0 = P - 1, .b1 = 7 }, // lane0 wraps add
		.{ .a0 = 0, .a1 = 0, .b0 = 1, .b1 = P - 1 }, // both wrap sub
		.{ .a0 = 5, .a1 = P / 2, .b0 = 7, .b1 = P / 2 }, // mixed
	};
	for (corners) |c| {
		const av: @Vector(2, u64) = .{ c.a0, c.a1 };
		const bv: @Vector(2, u64) = .{ c.b0, c.b1 };
		const got_add = addModP_x2(av, bv);
		const got_sub = subModP_x2(av, bv);
		try testing.expectEqual(addModP(c.a0, c.b0), got_add[0]);
		try testing.expectEqual(addModP(c.a1, c.b1), got_add[1]);
		try testing.expectEqual(subModP(c.a0, c.b0), got_sub[0]);
		try testing.expectEqual(subModP(c.a1, c.b1), got_sub[1]);
	}
}

test "addModP_x2 / subModP_x2: lane-equivalent to scalar on 100K random pairs" {
	var prng = std.Random.DefaultPrng.init(0x5EED1);
	const rand = prng.random();
	var i: usize = 0;
	while (i < 100_000) : (i += 1) {
		const a0 = rand.uintLessThan(u64, P);
		const a1 = rand.uintLessThan(u64, P);
		const b0 = rand.uintLessThan(u64, P);
		const b1 = rand.uintLessThan(u64, P);
		const av: @Vector(2, u64) = .{ a0, a1 };
		const bv: @Vector(2, u64) = .{ b0, b1 };
		const got_add = addModP_x2(av, bv);
		const got_sub = subModP_x2(av, bv);
		try testing.expectEqual(addModP(a0, b0), got_add[0]);
		try testing.expectEqual(addModP(a1, b1), got_add[1]);
		try testing.expectEqual(subModP(a0, b0), got_sub[0]);
		try testing.expectEqual(subModP(a1, b1), got_sub[1]);
	}
}

test "mulModP_x2: edge cases" {
	const corners = [_]struct { a0: u64, a1: u64, b0: u64, b1: u64 }{
		.{ .a0 = 0, .a1 = 0, .b0 = 0, .b1 = 0 },
		.{ .a0 = 1, .a1 = 1, .b0 = P - 1, .b1 = P - 1 },
		.{ .a0 = P - 1, .a1 = P / 2, .b0 = P - 1, .b1 = P / 2 },
		.{ .a0 = 12345, .a1 = 67890, .b0 = 11111, .b1 = 22222 },
	};
	for (corners) |c| {
		const av: @Vector(2, u64) = .{ c.a0, c.a1 };
		const bv: @Vector(2, u64) = .{ c.b0, c.b1 };
		const got = mulModP_x2(av, bv);
		try testing.expectEqual(mulModP(c.a0, c.b0), got[0]);
		try testing.expectEqual(mulModP(c.a1, c.b1), got[1]);
	}
}

test "nttWithTwiddlesVec: matches nttWithTwiddles on random inputs across sizes" {
	const sizes = [_]usize{ 2, 4, 8, 16, 64, 256, 1024, 4096, 8192 };
	for (sizes) |n| {
		const a_scalar = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_scalar);
		const a_vec = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_vec);
		const tw = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw);

		var prng = std.Random.DefaultPrng.init(0xA1B2_C3D4_E5F6 ^ n);
		const rand = prng.random();
		for (a_scalar) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(a_vec, a_scalar);

		// Build forward twiddle table.
		const omega_n = nthRootOfUnity(n);
		if (tw.len > 0) tw[0] = 1;
		var j: usize = 1;
		while (j < tw.len) : (j += 1) tw[j] = mulModP(tw[j - 1], omega_n);

		try @import("fft_test_support.zig").transform(nttWithTwiddles, a_scalar, tw);
		try @import("fft_test_support.zig").transform(nttWithTwiddlesVec, a_vec, tw);

		try testing.expectEqualSlices(u64, a_scalar, a_vec);
	}
}

test "nttWithTwiddlesVec: round-trip with inverse equals identity" {
	// Sanity check — uses both forward + inverse via vectorized path.
	const sizes = [_]usize{ 4, 16, 256, 1024, 4096 };
	for (sizes) |n| {
		const a = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a);
		const orig = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(orig);
		const tw_fwd = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw_fwd);
		const tw_inv = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw_inv);

		var prng = std.Random.DefaultPrng.init(0xDEAD_BEEF ^ n);
		const rand = prng.random();
		for (a) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(orig, a);

		const omega_n = nthRootOfUnity(n);
		const omega_n_inv = invModP(omega_n);
		tw_fwd[0] = 1;
		tw_inv[0] = 1;
		var j: usize = 1;
		while (j < n / 2) : (j += 1) {
			tw_fwd[j] = mulModP(tw_fwd[j - 1], omega_n);
			tw_inv[j] = mulModP(tw_inv[j - 1], omega_n_inv);
		}

		try @import("fft_test_support.zig").transform(nttWithTwiddlesVec, a, tw_fwd);
		try @import("fft_test_support.zig").transform(nttWithTwiddlesVec, a, tw_inv);
		const n_inv = invModP(@intCast(n));
		for (a) |*x| x.* = mulModP(x.*, n_inv);

		try testing.expectEqualSlices(u64, orig, a);
	}
}

test "mulModP_x2: lane-equivalent to scalar on 100K random pairs" {
	var prng = std.Random.DefaultPrng.init(0x5EED2);
	const rand = prng.random();
	var i: usize = 0;
	while (i < 100_000) : (i += 1) {
		const a0 = rand.uintLessThan(u64, P);
		const a1 = rand.uintLessThan(u64, P);
		const b0 = rand.uintLessThan(u64, P);
		const b1 = rand.uintLessThan(u64, P);
		const av: @Vector(2, u64) = .{ a0, a1 };
		const bv: @Vector(2, u64) = .{ b0, b1 };
		const got = mulModP_x2(av, bv);
		try testing.expectEqual(mulModP(a0, b0), got[0]);
		try testing.expectEqual(mulModP(a1, b1), got[1]);
	}
}

// ── M6-4-A.6 / M6-4-B Montgomery tests ──────────────────────────────────────

test "Montgomery constants: math identities" {
	// Constants must satisfy:
	//   ONE_MOD_P = 2^32 mod P
	//   R2_MOD_P  = (2^32)^2 mod P
	//   P * P_NEG_INV ≡ -1 (mod 2^32)
	const R: u64 = 1 << 32;
	try testing.expectEqual(@as(u64, R % P), ONE_MOD_P);
	// Compute (R * R) mod P in u128 to avoid u64 overflow.
	const R2: u128 = @as(u128, R) * @as(u128, R);
	try testing.expectEqual(@as(u64, @intCast(R2 % P)), R2_MOD_P);
	const prod_low32: u64 = (P *% P_NEG_INV) & 0xFFFFFFFF;
	try testing.expectEqual(@as(u64, 0xFFFFFFFF), prod_low32); // P*P_NEG_INV ≡ -1 mod 2^32
}

test "montMul / toMont / fromMont: round-trip and identity" {
	// fromMont(toMont(x)) == x for any x in [0, P).
	const xs = [_]u64{ 0, 1, 2, 12345, 67890, P / 2, P - 2, P - 1 };
	for (xs) |x| {
		try testing.expectEqual(x, fromMont(toMont(x)));
	}
	// toMont(1) == ONE_MOD_P (Montgomery identity).
	try testing.expectEqual(ONE_MOD_P, toMont(1));
	// toMont(0) == 0.
	try testing.expectEqual(@as(u64, 0), toMont(0));
}

test "montMul: equivalent to (a*b)%P after toMont/fromMont wrap on 100K random pairs" {
	var prng = std.Random.DefaultPrng.init(0xCAFE_B0DE);
	const rand = prng.random();
	var i: usize = 0;
	while (i < 100_000) : (i += 1) {
		const a = rand.uintLessThan(u64, P);
		const b = rand.uintLessThan(u64, P);
		const expected = (a * b) % P;
		const got = fromMont(montMul(toMont(a), toMont(b)));
		if (got != expected) {
			std.debug.print("MISMATCH a={d} b={d} expected={d} got={d}\n", .{ a, b, expected, got });
			return error.TestFailed;
		}
	}
}

test "montMul_x2: lane-equivalent to scalar montMul on 100K random pairs (Mont-form inputs)" {
	var prng = std.Random.DefaultPrng.init(0xBEEF_B0DE);
	const rand = prng.random();
	var i: usize = 0;
	while (i < 100_000) : (i += 1) {
		const a0 = rand.uintLessThan(u64, P);
		const a1 = rand.uintLessThan(u64, P);
		const b0 = rand.uintLessThan(u64, P);
		const b1 = rand.uintLessThan(u64, P);
		// Mont-form inputs (any value in [0, P) is also a valid Mont representative).
		const av: @Vector(2, u64) = .{ a0, a1 };
		const bv: @Vector(2, u64) = .{ b0, b1 };
		const got = montMul_x2(av, bv);
		try testing.expectEqual(montMul(a0, b0), got[0]);
		try testing.expectEqual(montMul(a1, b1), got[1]);
	}
}

test "montMul_x2: edge cases (0, 1, P-1, mid)" {
	const corners = [_]struct { a0: u64, a1: u64, b0: u64, b1: u64 }{
		.{ .a0 = 0, .a1 = 0, .b0 = 0, .b1 = 0 },
		.{ .a0 = 1, .a1 = 1, .b0 = 1, .b1 = 1 },
		.{ .a0 = P - 1, .a1 = P - 1, .b0 = P - 1, .b1 = P - 1 },
		.{ .a0 = 0, .a1 = P - 1, .b0 = P - 1, .b1 = 0 },
		.{ .a0 = P / 2, .a1 = 12345, .b0 = P / 3, .b1 = 67890 },
	};
	for (corners) |c| {
		const av: @Vector(2, u64) = .{ c.a0, c.a1 };
		const bv: @Vector(2, u64) = .{ c.b0, c.b1 };
		const got = montMul_x2(av, bv);
		try testing.expectEqual(montMul(c.a0, c.b0), got[0]);
		try testing.expectEqual(montMul(c.a1, c.b1), got[1]);
	}
}

test "nttWithTwiddlesMontVec: matches nttWithTwiddles after Mont conversion across sizes" {
	// Strategy: build normal-form input + scalar twiddles. Run the scalar NTT.
	// Build Mont-form input + Mont-form twiddles. Run nttWithTwiddlesMontVec.
	// Convert vec output back from Mont. Compare to scalar output.
	const sizes = [_]usize{ 2, 4, 8, 16, 64, 256, 1024, 4096, 8192 };
	for (sizes) |n| {
		const a_scalar = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_scalar);
		const a_vec = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_vec);
		const tw = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw);
		const tw_m = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw_m);

		var prng = std.Random.DefaultPrng.init(0xA1B2_C3D4_E5F6_B0DE ^ n);
		const rand = prng.random();
		for (a_scalar) |*x| x.* = rand.uintLessThan(u64, P);
		// Build Mont-form copy of input.
		for (a_vec, a_scalar) |*xm, x| xm.* = toMont(x);

		// Twiddles in normal form (for scalar NTT) and Mont form (for vec NTT).
		const omega_n = nthRootOfUnity(n);
		if (tw.len > 0) {
			tw[0] = 1;
			tw_m[0] = ONE_MOD_P;
		}
		var j: usize = 1;
		while (j < tw.len) : (j += 1) {
			tw[j] = mulModP(tw[j - 1], omega_n);
			tw_m[j] = toMont(tw[j]);
		}

		try @import("fft_test_support.zig").transform(nttWithTwiddles, a_scalar, tw);
		try @import("fft_test_support.zig").transform(nttWithTwiddlesMontVec, a_vec, tw_m);

		// Convert vec output back from Mont and compare lanewise.
		for (a_vec, a_scalar) |xm, x_expected| {
			try testing.expectEqual(x_expected, fromMont(xm));
		}
	}
}

test "nttStockhamVecU8: bit-exact match vs nttStockhamVec across sizes" {
	const sizes = [_]usize{ 2, 4, 8, 16, 32, 64, 256, 1024, 4096, 8192 };
	for (sizes) |n| {
		const a_ref = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_ref);
		const sc_ref = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(sc_ref);
		const a_u8 = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_u8);
		const sc_u8 = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(sc_u8);
		const tw = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw);
		var prng = std.Random.DefaultPrng.init(0xBADC0DE_F00D_CAFE ^ n);
		const rand = prng.random();
		for (a_ref) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(a_u8, a_ref);
		const omega_n = nthRootOfUnity(n);
		if (tw.len > 0) tw[0] = 1;
		var j: usize = 1;
		while (j < tw.len) : (j += 1) tw[j] = mulModP(tw[j - 1], omega_n);
		try @import("fft_test_support.zig").stockham(nttStockhamVec, a_ref, sc_ref, tw);
		try @import("fft_test_support.zig").stockham(nttStockhamVecU8, a_u8, sc_u8, tw);
		try testing.expectEqualSlices(u64, a_ref, a_u8);
	}
}

test "nttStockhamVecU4: bit-exact match vs nttStockhamVec across sizes" {
	// U4 must produce IDENTICAL output to the by-2 vec form. Tests the
	// unrolled-by-4 inner loop covers all sizes including small m2.
	const sizes = [_]usize{ 2, 4, 8, 16, 32, 64, 256, 1024, 4096, 8192 };
	for (sizes) |n| {
		const a_ref = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_ref);
		const sc_ref = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(sc_ref);
		const a_u4 = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_u4);
		const sc_u4 = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(sc_u4);
		const tw = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw);
		var prng = std.Random.DefaultPrng.init(0xBADC0DE_FACE_F00D ^ n);
		const rand = prng.random();
		for (a_ref) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(a_u4, a_ref);
		const omega_n = nthRootOfUnity(n);
		if (tw.len > 0) tw[0] = 1;
		var j: usize = 1;
		while (j < tw.len) : (j += 1) tw[j] = mulModP(tw[j - 1], omega_n);
		try @import("fft_test_support.zig").stockham(nttStockhamVec, a_ref, sc_ref, tw);
		try @import("fft_test_support.zig").stockham(nttStockhamVecU4, a_u4, sc_u4, tw);
		try testing.expectEqualSlices(u64, a_ref, a_u4);
	}
}

test "nttStockhamMontVec: matches nttStockham after Mont conversion across sizes" {
	// Mont+Stockham hybrid (M6-4-E.3). Bit-exact equivalent of nttStockham
	// after Mont round-trip. If this passes, the hybrid is safe to wire into
	// mulMagnitudes' production path (with toMont/fromMont at the boundaries).
	const sizes = [_]usize{ 2, 4, 8, 16, 64, 256, 1024, 4096, 8192 };
	for (sizes) |n| {
		const a_scalar = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_scalar);
		const sc_scalar = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(sc_scalar);
		const a_vec = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_vec);
		const sc_vec = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(sc_vec);
		const tw = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw);
		const tw_m = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw_m);

		var prng = std.Random.DefaultPrng.init(0xC0FFEE_FACE_BEEF ^ n);
		const rand = prng.random();
		for (a_scalar) |*x| x.* = rand.uintLessThan(u64, P);
		for (a_vec, a_scalar) |*xm, x| xm.* = toMont(x);

		const omega_n = nthRootOfUnity(n);
		if (tw.len > 0) {
			tw[0] = 1;
			tw_m[0] = ONE_MOD_P;
		}
		var j: usize = 1;
		while (j < tw.len) : (j += 1) {
			tw[j] = mulModP(tw[j - 1], omega_n);
			tw_m[j] = toMont(tw[j]);
		}

		try @import("fft_test_support.zig").stockham(nttStockham, a_scalar, sc_scalar, tw);
		try @import("fft_test_support.zig").stockham(nttStockhamMontVec, a_vec, sc_vec, tw_m);

		for (a_vec, a_scalar) |xm, x_expected| {
			try testing.expectEqual(x_expected, fromMont(xm));
		}
	}
}

// ── M6-4-C Stockham auto-sort NTT tests ────────────────────────────────────

test "nttStockham: bit-exact match vs nttWithTwiddles across sizes" {
	// Stockham must produce IDENTICAL output to Cooley-Tukey for the same
	// input + twiddles. (Both compute the natural-order forward NTT.)
	const sizes = [_]usize{ 2, 4, 8, 16, 32, 64, 256, 1024, 4096, 8192 };
	for (sizes) |n| {
		const a_ref = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_ref);
		const a_st = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_st);
		const scratch = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(scratch);
		const tw = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw);

		var prng = std.Random.DefaultPrng.init(0x5704C7A4 ^ n);
		const rand = prng.random();
		for (a_ref) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(a_st, a_ref);

		// Build forward twiddle table.
		const omega_n = nthRootOfUnity(n);
		if (tw.len > 0) tw[0] = 1;
		var j: usize = 1;
		while (j < tw.len) : (j += 1) tw[j] = mulModP(tw[j - 1], omega_n);

		try @import("fft_test_support.zig").transform(nttWithTwiddles, a_ref, tw);
		try @import("fft_test_support.zig").stockham(nttStockham, a_st, scratch, tw);

		try testing.expectEqualSlices(u64, a_ref, a_st);
	}
}

test "nttStockhamVec: bit-exact match vs nttWithTwiddlesVec across sizes" {
	const sizes = [_]usize{ 2, 4, 8, 16, 32, 64, 256, 1024, 4096, 8192 };
	for (sizes) |n| {
		const a_ref = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_ref);
		const a_st = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_st);
		const scratch = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(scratch);
		const tw = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw);

		var prng = std.Random.DefaultPrng.init(0x57C7A4_BEEF ^ n);
		const rand = prng.random();
		for (a_ref) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(a_st, a_ref);

		const omega_n = nthRootOfUnity(n);
		if (tw.len > 0) tw[0] = 1;
		var j: usize = 1;
		while (j < tw.len) : (j += 1) tw[j] = mulModP(tw[j - 1], omega_n);

		try @import("fft_test_support.zig").transform(nttWithTwiddlesVec, a_ref, tw);
		try @import("fft_test_support.zig").stockham(nttStockhamVec, a_st, scratch, tw);

		try testing.expectEqualSlices(u64, a_ref, a_st);
	}
}

test "nttStockham[Vec]: round-trip with inverse equals identity" {
	const sizes = [_]usize{ 2, 4, 16, 256, 1024, 4096 };
	for (sizes) |n| {
		const a = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a);
		const a_v = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_v);
		const orig = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(orig);
		const scratch = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(scratch);
		const tw_fwd = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw_fwd);
		const tw_inv = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw_inv);

		var prng = std.Random.DefaultPrng.init(0xCAFE_57C7 ^ n);
		const rand = prng.random();
		for (a) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(orig, a);
		@memcpy(a_v, a);

		const omega_n = nthRootOfUnity(n);
		const omega_n_inv = invModP(omega_n);
		tw_fwd[0] = 1;
		tw_inv[0] = 1;
		var j: usize = 1;
		while (j < n / 2) : (j += 1) {
			tw_fwd[j] = mulModP(tw_fwd[j - 1], omega_n);
			tw_inv[j] = mulModP(tw_inv[j - 1], omega_n_inv);
		}

		// Scalar Stockham round-trip.
		try @import("fft_test_support.zig").stockham(nttStockham, a, scratch, tw_fwd);
		try @import("fft_test_support.zig").stockham(nttStockham, a, scratch, tw_inv);
		const n_inv = invModP(@intCast(n));
		for (a) |*x| x.* = mulModP(x.*, n_inv);
		try testing.expectEqualSlices(u64, orig, a);

		// Vec Stockham round-trip.
		try @import("fft_test_support.zig").stockham(nttStockhamVec, a_v, scratch, tw_fwd);
		try @import("fft_test_support.zig").stockham(nttStockhamVec, a_v, scratch, tw_inv);
		for (a_v) |*x| x.* = mulModP(x.*, n_inv);
		try testing.expectEqualSlices(u64, orig, a_v);
	}
}

test "nttStockham convolution theorem: invStockham(stockham(a) * stockham(b)) = a ⊛ b" {
	const a_in = [_]u64{ 3, 1, 4, 1, 5, 9, 2, 6 };
	const b_in = [_]u64{ 2, 7, 1, 8, 2, 8, 1, 8 };
	const M = a_in.len + b_in.len; // 16

	var a = [_]u64{0} ** M;
	var b = [_]u64{0} ** M;
	var scratch = [_]u64{0} ** M;
	for (a_in, 0..) |v, i| a[i] = v;
	for (b_in, 0..) |v, i| b[i] = v;

	// Build twiddles.
	var tw_fwd: [M / 2]u64 = undefined;
	var tw_inv: [M / 2]u64 = undefined;
	const omega = nthRootOfUnity(M);
	const omega_inv = invModP(omega);
	tw_fwd[0] = 1;
	tw_inv[0] = 1;
	var j: usize = 1;
	while (j < M / 2) : (j += 1) {
		tw_fwd[j] = mulModP(tw_fwd[j - 1], omega);
		tw_inv[j] = mulModP(tw_inv[j - 1], omega_inv);
	}

	try @import("fft_test_support.zig").stockham(nttStockham, &a, &scratch, &tw_fwd);
	try @import("fft_test_support.zig").stockham(nttStockham, &b, &scratch, &tw_fwd);
	var c: [M]u64 = undefined;
	for (0..M) |i| c[i] = mulModP(a[i], b[i]);
	try @import("fft_test_support.zig").stockham(nttStockham, &c, &scratch, &tw_inv);
	const n_inv = invModP(@intCast(M));
	for (&c) |*x| x.* = mulModP(x.*, n_inv);

	// Schoolbook reference.
	var ref = [_]u64{0} ** M;
	for (a_in, 0..) |av, i| {
		for (b_in, 0..) |bv, k| {
			ref[i + k] += av * bv;
		}
	}
	for (0..M) |i| try testing.expectEqual(ref[i], c[i]);
}

// ── Radix-4 NTT tests (M6-4-D) ──────────────────────────────────────────────

test "nttRadix4Vec: bit-exact match vs nttWithTwiddlesVec across pure-radix-4 sizes" {
	// Pure radix-4 (log2(N) even): no initial radix-2 stage needed.
	const sizes = [_]usize{ 4, 16, 64, 256, 1024, 4096 };
	for (sizes) |n| {
		const a_ref = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_ref);
		const a_r4 = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_r4);
		const tw = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw);

		var prng = std.Random.DefaultPrng.init(0xAAAA_BBBB_CCCC ^ n);
		const rand = prng.random();
		for (a_ref) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(a_r4, a_ref);

		const omega_n = nthRootOfUnity(n);
		if (tw.len > 0) tw[0] = 1;
		var j: usize = 1;
		while (j < tw.len) : (j += 1) tw[j] = mulModP(tw[j - 1], omega_n);

		try @import("fft_test_support.zig").transform(nttWithTwiddlesVec, a_ref, tw);
		try @import("fft_test_support.zig").transform(nttRadix4Vec, a_r4, tw);

		try testing.expectEqualSlices(u64, a_ref, a_r4);
	}
}

test "nttRadix4Vec: bit-exact match vs nttWithTwiddlesVec across mixed-radix sizes" {
	// log2(N) odd → mixed radix: one initial radix-2 + log4(N/2) radix-4 passes.
	const sizes = [_]usize{ 2, 8, 32, 128, 512, 2048, 8192 };
	for (sizes) |n| {
		const a_ref = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_ref);
		const a_r4 = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a_r4);
		const tw = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw);

		var prng = std.Random.DefaultPrng.init(0xCCCC_DDDD_EEEE ^ n);
		const rand = prng.random();
		for (a_ref) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(a_r4, a_ref);

		const omega_n = nthRootOfUnity(n);
		if (tw.len > 0) tw[0] = 1;
		var j: usize = 1;
		while (j < tw.len) : (j += 1) tw[j] = mulModP(tw[j - 1], omega_n);

		try @import("fft_test_support.zig").transform(nttWithTwiddlesVec, a_ref, tw);
		try @import("fft_test_support.zig").transform(nttRadix4Vec, a_r4, tw);

		try testing.expectEqualSlices(u64, a_ref, a_r4);
	}
}

test "nttRadix4Vec: round-trip with inverse equals identity" {
	const sizes = [_]usize{ 4, 8, 16, 64, 256, 1024, 2048, 4096, 8192 };
	for (sizes) |n| {
		const a = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(a);
		const orig = try testing.allocator.alloc(u64, n);
		defer testing.allocator.free(orig);
		const tw_fwd = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw_fwd);
		const tw_inv = try testing.allocator.alloc(u64, n / 2);
		defer testing.allocator.free(tw_inv);

		var prng = std.Random.DefaultPrng.init(0xEEEE_FFFF_1111 ^ n);
		const rand = prng.random();
		for (a) |*x| x.* = rand.uintLessThan(u64, P);
		@memcpy(orig, a);

		const omega_n = nthRootOfUnity(n);
		const omega_n_inv = invModP(omega_n);
		tw_fwd[0] = 1;
		tw_inv[0] = 1;
		var j: usize = 1;
		while (j < n / 2) : (j += 1) {
			tw_fwd[j] = mulModP(tw_fwd[j - 1], omega_n);
			tw_inv[j] = mulModP(tw_inv[j - 1], omega_n_inv);
		}

		try @import("fft_test_support.zig").transform(nttRadix4Vec, a, tw_fwd);
		try @import("fft_test_support.zig").transform(nttRadix4Vec, a, tw_inv);
		const n_inv = invModP(@intCast(n));
		for (a) |*x| x.* = mulModP(x.*, n_inv);

		try testing.expectEqualSlices(u64, orig, a);
	}
}

test "nttRadix4Vec convolution theorem: invR4(R4(a) * R4(b)) = a ⊛ b" {
	const a_in = [_]u64{ 3, 1, 4, 1, 5, 9, 2, 6 };
	const b_in = [_]u64{ 2, 7, 1, 8, 2, 8, 1, 8 };
	const M = a_in.len + b_in.len; // 16, log2=4 (pure radix-4)

	var a = [_]u64{0} ** M;
	var b = [_]u64{0} ** M;
	for (a_in, 0..) |v, i| a[i] = v;
	for (b_in, 0..) |v, i| b[i] = v;

	var tw_fwd: [M / 2]u64 = undefined;
	var tw_inv: [M / 2]u64 = undefined;
	const omega = nthRootOfUnity(M);
	const omega_inv = invModP(omega);
	tw_fwd[0] = 1;
	tw_inv[0] = 1;
	var j: usize = 1;
	while (j < M / 2) : (j += 1) {
		tw_fwd[j] = mulModP(tw_fwd[j - 1], omega);
		tw_inv[j] = mulModP(tw_inv[j - 1], omega_inv);
	}

	try @import("fft_test_support.zig").transform(nttRadix4Vec, &a, &tw_fwd);
	try @import("fft_test_support.zig").transform(nttRadix4Vec, &b, &tw_fwd);
	var c: [M]u64 = undefined;
	for (0..M) |i| c[i] = mulModP(a[i], b[i]);
	try @import("fft_test_support.zig").transform(nttRadix4Vec, &c, &tw_inv);
	const n_inv = invModP(@intCast(M));
	for (&c) |*x| x.* = mulModP(x.*, n_inv);

	// Schoolbook reference.
	var ref = [_]u64{0} ** M;
	for (a_in, 0..) |av, i| {
		for (b_in, 0..) |bv, k| {
			ref[i + k] += av * bv;
		}
	}
	for (0..M) |i| try testing.expectEqual(ref[i], c[i]);
}

// ────────────────────────────────────────────────────────────────────────────
// Phase 1 (2026-05-18): Goldilocks-prime modular arithmetic for the larger-
// prime NTT experiment. The bandwidth-bound finding from M6-4-E.3 suggests
// reducing N (via larger digit packing under a bigger prime) attacks the
// real bottleneck — total LSU traffic = bytes/iter × N. Goldilocks lets us
// pack 16-bit digits (vs current 8-bit) → halves N, halves bandwidth.
//
// Prime: p = 2^64 - 2^32 + 1 = 0xFFFFFFFF00000001.
// p-1 = 2^32 · (2^32 - 1), so 2^32 | (p-1) — NTT lengths up to 2^32 supported.
// Special form enables Solinas reduction (subs/adds, no division).
// Used by plonky2 etc. for SNARK arithmetic.
// ────────────────────────────────────────────────────────────────────────────

pub const GOLDILOCKS_P: u64 = 0xFFFFFFFF00000001;
const GOLDILOCKS_EPSILON: u64 = 0xFFFFFFFF; // 2^32 - 1 = -p mod 2^64

/// (a + b) mod GOLDILOCKS_P. Inputs in [0, p). Strictly branchless (no jb/cmov).
pub inline fn goldAddMod(a: u64, b: u64) u64 {
	const sum: u128 = @as(u128, a) + @as(u128, b);
	const lo: u64 = @truncate(sum);
	const carry: u64 = @truncate(sum >> 64);
	const r0: u64 = lo +% ((0 -% carry) & GOLDILOCKS_EPSILON);
	// r0 >= GOLDILOCKS_P iff r0 + EPSILON >= 2^64; subtracting p mod 2^64 == adding EPSILON.
	const over: u128 = @as(u128, r0) + @as(u128, GOLDILOCKS_EPSILON);
	const ge_p: u64 = @truncate(over >> 64);
	return r0 +% ((0 -% ge_p) & GOLDILOCKS_EPSILON);
}

/// (a - b) mod GOLDILOCKS_P. Strictly branchless (no jb/cmov).
pub inline fn goldSubMod(a: u64, b: u64) u64 {
	const diff: u128 = (@as(u128, 1) << 64) + @as(u128, a) - @as(u128, b);
	const borrow: u64 = 1 - @as(u64, @truncate(diff >> 64));
	return @as(u64, @truncate(diff)) -% ((0 -% borrow) & GOLDILOCKS_EPSILON);
}

/// 128-bit → mod-p reduction via Solinas form. Strictly branchless (no jb/cmov).
///   p = 2^64 - 2^32 + 1  →  2^64 ≡ 2^32 - 1 ≡ EPSILON (mod p)
///   x = x_hi · 2^64 + x_lo ≡ x_hi · EPSILON + x_lo (mod p)
pub inline fn goldReduce128(x: u128) u64 {
	const x_lo: u64 = @truncate(x);
	const x_hi: u64 = @truncate(x >> 64);
	const x_hi_hi: u64 = x_hi >> 32;
	const x_hi_lo: u64 = x_hi & 0xFFFFFFFF;
	const d0: u128 = (@as(u128, 1) << 64) + @as(u128, x_lo) - @as(u128, x_hi_hi);
	const underflow: u64 = 1 - @as(u64, @truncate(d0 >> 64));
	const t0: u64 = @as(u64, @truncate(d0)) -% ((0 -% underflow) & GOLDILOCKS_EPSILON);
	const t1: u64 = (x_hi_lo << 32) - x_hi_lo;
	const sum: u128 = @as(u128, t0) + @as(u128, t1);
	const carry: u64 = @truncate(sum >> 64);
	const r0: u64 = @as(u64, @truncate(sum)) +% ((0 -% carry) & GOLDILOCKS_EPSILON);
	const over: u128 = @as(u128, r0) + @as(u128, GOLDILOCKS_EPSILON);
	const ge_p: u64 = @truncate(over >> 64);
	return r0 +% ((0 -% ge_p) & GOLDILOCKS_EPSILON);
}

/// (a * b) mod GOLDILOCKS_P.
pub inline fn goldMulMod(a: u64, b: u64) u64 {
	const prod: u128 = @as(u128, a) *% @as(u128, b);
	return goldReduce128(prod);
}

pub inline fn goldAddMod_x2(a: @Vector(2, u64), b: @Vector(2, u64)) @Vector(2, u64) {
	return .{ goldAddMod(a[0], b[0]), goldAddMod(a[1], b[1]) };
}

pub inline fn goldSubMod_x2(a: @Vector(2, u64), b: @Vector(2, u64)) @Vector(2, u64) {
	return .{ goldSubMod(a[0], b[0]), goldSubMod(a[1], b[1]) };
}

pub inline fn goldMulMod_x2(a: @Vector(2, u64), b: @Vector(2, u64)) @Vector(2, u64) {
	return .{ goldMulMod(a[0], b[0]), goldMulMod(a[1], b[1]) };
}

const V4 = @Vector(4, u64);
const V4Sh = @Vector(4, u6);
const V4_P: V4 = @splat(GOLDILOCKS_P);
const V4_EPS: V4 = @splat(GOLDILOCKS_EPSILON);
const V4_MASK32: V4 = @splat(0xFFFF_FFFF);
const V4_ZERO: V4 = @splat(0);
const V4_SH32: V4Sh = @splat(32);

/// 4-wide SIMD Goldilocks addition (a + b) mod p for lanes in [0, p).
pub inline fn goldAddMod_x4(a: V4, b: V4) V4 {
	const sum = a +% b;
	const r0 = sum +% @select(u64, sum < a, V4_EPS, V4_ZERO);
	return r0 +% @select(u64, r0 >= V4_P, V4_EPS, V4_ZERO);
}

/// 4-wide SIMD Goldilocks subtraction (a - b) mod p for lanes in [0, p).
pub inline fn goldSubMod_x4(a: V4, b: V4) V4 {
	const diff = a -% b;
	return diff -% @select(u64, a < b, V4_EPS, V4_ZERO);
}

/// 4-wide SIMD Goldilocks multiplication (a * b) mod p via 32x32->64 lanes
/// (maps to vpmuludq on AVX2) + branchless Solinas reduction.
pub inline fn goldMulMod_x4(a: V4, b: V4) V4 {
	const a_lo = a & V4_MASK32;
	const a_hi = a >> V4_SH32;
	const b_lo = b & V4_MASK32;
	const b_hi = b >> V4_SH32;

	const ll = a_lo *% b_lo;
	const lh = a_lo *% b_hi;
	const hl = a_hi *% b_lo;
	const hh = a_hi *% b_hi;

	const mid = (ll >> V4_SH32) +% (lh & V4_MASK32) +% (hl & V4_MASK32);
	const x_lo = (ll & V4_MASK32) | (mid << V4_SH32);
	const x_hi = hh +% (lh >> V4_SH32) +% (hl >> V4_SH32) +% (mid >> V4_SH32);

	const x_hi_hi = x_hi >> V4_SH32;
	const x_hi_lo = x_hi & V4_MASK32;
	const d0 = x_lo -% x_hi_hi;
	const t0 = d0 -% @select(u64, x_lo < x_hi_hi, V4_EPS, V4_ZERO);
	const t1 = (x_hi_lo << V4_SH32) -% x_hi_lo;
	const s0 = t0 +% t1;
	const r0 = s0 +% @select(u64, s0 < t0, V4_EPS, V4_ZERO);
	return r0 +% @select(u64, r0 >= V4_P, V4_EPS, V4_ZERO);
}

inline fn readV4(comptime Codec: type, buf: []const u8, idx: usize) V4 {
	return .{
		Codec.read(buf, idx),
		Codec.read(buf, idx + 1),
		Codec.read(buf, idx + 2),
		Codec.read(buf, idx + 3),
	};
}

inline fn readV4Strided(comptime Codec: type, buf: []const u8, base: usize, step: usize) V4 {
	return .{
		Codec.read(buf, base),
		Codec.read(buf, base + step),
		Codec.read(buf, base + 2 * step),
		Codec.read(buf, base + 3 * step),
	};
}

inline fn writeV4(comptime Codec: type, buf: []u8, idx: usize, v: V4) void {
	Codec.write(buf, idx, v[0]);
	Codec.write(buf, idx + 1, v[1]);
	Codec.write(buf, idx + 2, v[2]);
	Codec.write(buf, idx + 3, v[3]);
}

// ── Goldilocks correctness tests ────────────────────────────────────────────

test "goldilocks: addMod identity laws" {
	try testing.expectEqual(@as(u64, 0), goldAddMod(0, 0));
	try testing.expectEqual(@as(u64, 5), goldAddMod(5, 0));
	try testing.expectEqual(@as(u64, 5), goldAddMod(0, 5));
	try testing.expectEqual(@as(u64, 0), goldAddMod(GOLDILOCKS_P - 1, 1));
	try testing.expectEqual(GOLDILOCKS_P - 2, goldAddMod(GOLDILOCKS_P - 1, GOLDILOCKS_P - 1));
}

test "goldilocks: 4-wide SIMD add/sub/mul match scalar across boundaries and random inputs" {
	const edges = [_]u64{ 0, 1, 2, 0xFFFF_FFFF, 0x1_0000_0000, GOLDILOCKS_P - 2, GOLDILOCKS_P - 1 };
	var rng = std.Random.DefaultPrng.init(0x51D4_601D);
	for (0..256) |i| {
		var av: V4 = undefined;
		var bv: V4 = undefined;
		inline for (0..4) |lane| {
			if (i < edges.len * edges.len) {
				av[lane] = edges[(i + lane) % edges.len];
				bv[lane] = edges[((i / edges.len) + lane) % edges.len];
			} else {
				av[lane] = rng.random().uintLessThan(u64, GOLDILOCKS_P);
				bv[lane] = rng.random().uintLessThan(u64, GOLDILOCKS_P);
			}
		}
		const add_v = goldAddMod_x4(av, bv);
		const sub_v = goldSubMod_x4(av, bv);
		const mul_v = goldMulMod_x4(av, bv);
		inline for (0..4) |lane| {
			try testing.expectEqual(goldAddMod(av[lane], bv[lane]), add_v[lane]);
			try testing.expectEqual(goldSubMod(av[lane], bv[lane]), sub_v[lane]);
			try testing.expectEqual(goldMulMod(av[lane], bv[lane]), mul_v[lane]);
		}
	}
}

test "goldilocks: subMod identity laws" {
	try testing.expectEqual(@as(u64, 0), goldSubMod(0, 0));
	try testing.expectEqual(@as(u64, 5), goldSubMod(5, 0));
	try testing.expectEqual(GOLDILOCKS_P - 1, goldSubMod(0, 1));
	try testing.expectEqual(@as(u64, 3), goldSubMod(8, 5));
}

test "goldilocks: mulMod matches naive % p across 100K random inputs" {
	var prng = std.Random.DefaultPrng.init(0xD01D_10C5_DEAD_BEEF);
	const r = prng.random();
	var i: usize = 0;
	while (i < 100_000) : (i += 1) {
		const a = r.uintLessThan(u64, GOLDILOCKS_P);
		const b = r.uintLessThan(u64, GOLDILOCKS_P);
		const expected: u64 = @intCast((@as(u128, a) *% @as(u128, b)) % @as(u128, GOLDILOCKS_P));
		const got = goldMulMod(a, b);
		try testing.expectEqual(expected, got);
	}
}

test "goldilocks: mulMod edge cases" {
	// (p-1) * (p-1) = 1 mod p  (since p-1 ≡ -1)
	try testing.expectEqual(@as(u64, 1), goldMulMod(GOLDILOCKS_P - 1, GOLDILOCKS_P - 1));
	try testing.expectEqual(@as(u64, 0), goldMulMod(0, 0xDEADBEEF));
	try testing.expectEqual(@as(u64, 0x123456789ABCDEF0), goldMulMod(1, 0x123456789ABCDEF0));
	// 2^32 * 2^32 = 2^64 ≡ EPSILON = 2^32 - 1 (mod p)
	try testing.expectEqual(GOLDILOCKS_EPSILON, goldMulMod(0x100000000, 0x100000000));
}

// ── Goldilocks helper: powMod and primitive roots ──────────────────────────

/// Goldilocks: 7 is a multiplicative generator of (Z/pZ)*.
pub const GOLDILOCKS_PRIMITIVE_ROOT: u64 = 7;

/// Goldilocks supports NTT lengths up to 2^32 (since p-1 = 2^32 · (2^32-1)).
pub const GOLDILOCKS_MAX_NTT_LEN: usize = 1 << 32;

/// b^e mod GOLDILOCKS_P via square-and-multiply.
pub fn goldPowMod(b: u64, e: u64) u64 {
	var base = b;
	if (base >= GOLDILOCKS_P) base -= GOLDILOCKS_P;
	var exp = e;
	var result: u64 = 1;
	while (exp > 0) {
		if (exp & 1 == 1) result = goldMulMod(result, base);
		base = goldMulMod(base, base);
		exp >>= 1;
	}
	return result;
}

/// Modular inverse via Fermat's little theorem.
pub inline fn goldInvMod(x: u64) u64 {
	return goldPowMod(x, GOLDILOCKS_P - 2);
}

/// Primitive Nth root of unity in GF(GOLDILOCKS_P).
pub fn goldNthRootOfUnity(N: usize) u64 {
	std.debug.assert(N > 0 and N <= GOLDILOCKS_MAX_NTT_LEN);
	std.debug.assert(N & (N - 1) == 0);
	const exp: u64 = (GOLDILOCKS_P - 1) / @as(u64, @intCast(N));
	return goldPowMod(GOLDILOCKS_PRIMITIVE_ROOT, exp);
}

// ── Goldilocks NTT (Cooley-Tukey radix-2, in-place, bit-reversed input) ────

/// Bit-reverse permutation of a length-N array (N a power of 2).
fn goldBitReverse(a: []u8) void {
	const N = (a.len / gold_residue.slot_bytes);
	var j: usize = 0;
	var i: usize = 1;
	while (i < N) : (i += 1) {
		var bit: usize = N >> 1;
		while (j & bit != 0) {
			j ^= bit;
			bit >>= 1;
		}
		j ^= bit;
		if (i < j) {
			const swap_value = gold_residue.read(a, i);
			gold_residue.write(a, i, gold_residue.read(a, j));
			gold_residue.write(a, j, swap_value);
		}
	}
}

/// Forward NTT with caller-supplied precomputed twiddles. `twiddles[j]` =
/// omega_N^j for j in 0..N/2. Output is bit-reversed-naturally-ordered.
pub fn goldNttWithTwiddles(a: []u8, twiddles: []const u8) void {
	goldBitReverse(a);
	const N = (a.len / gold_residue.slot_bytes);
	var half: usize = 1;
	while (half < N) : (half *= 2) {
		const step = N / (half * 2);
		var k: usize = 0;
		while (k < N) : (k += 2 * half) {
			var j: usize = 0;
			while (j < half) : (j += 1) {
				const t = goldMulMod(gold_residue.read(a, k + j + half), gold_residue.read(twiddles, j * step));
				const u = gold_residue.read(a, k + j);
				gold_residue.write(a, k + j, goldAddMod(u, t));
				gold_residue.write(a, k + j + half, goldSubMod(u, t));
			}
		}
	}
}

/// Inverse NTT — same as forward with inverse twiddles, then scale by N^-1.
pub fn goldInttWithTwiddles(a: []u8, twiddles_inv: []const u8) void {
	goldNttWithTwiddles(a, twiddles_inv);
	const n_inv = goldInvMod(@intCast((a.len / gold_residue.slot_bytes)));
	for (0..(a.len / gold_residue.slot_bytes)) |element| gold_residue.write(a, element, goldMulMod(gold_residue.read(a, element), n_inv));
}

/// Stockham auto-sort NTT for Goldilocks. Avoids the bit-reverse permutation
/// by ping-ponging between `a` and `scratch` buffers. Same algorithm as the
/// 30-bit-prime `nttStockham`, just using `goldMulMod` / `goldAddMod` /
/// `goldSubMod`. After log2(n) passes, result is in `a`.
pub fn goldNttStockham(a: []u8, scratch: []u8, twiddles: []const u8) void {
	const n = (a.len / gold_residue.slot_bytes);
	if (n <= 1) return;
	std.debug.assert(n & (n - 1) == 0);
	std.debug.assert((scratch.len / gold_residue.slot_bytes) == n);
	std.debug.assert((twiddles.len / gold_residue.slot_bytes) >= n / 2);

	const half_n = n >> 1;
	var src: []u8 = a;
	var dst: []u8 = scratch;

	var m: usize = 2;
	while (m <= n) : (m <<= 1) {
		const m2 = m >> 1;
		const stride = n / m;
		var q: usize = 0;
		while (q < n) : (q += m) {
			const q_idx = q / m;
			const src_base = q_idx * m2;
			var j: usize = 0;
			while (j < m2) : (j += 1) {
				const w = gold_residue.read(twiddles, j * stride);
				const x = gold_residue.read(src, src_base + j);
				const y = gold_residue.read(src, src_base + j + half_n);
				const t = goldMulMod(y, w);
				gold_residue.write(dst, q + j, goldAddMod(x, t));
				gold_residue.write(dst, q + j + m2, goldSubMod(x, t));
			}
		}
		const tmp = src;
		src = dst;
		dst = tmp;
	}

	if (src.ptr != a.ptr) {
		@memcpy(a, src);
	}
}

/// Natural-order input to bit-reversed output. Pair with the unscaled inverse.
pub fn goldNttForwardWithCodec(comptime Codec: type, comptime fused: bool, a: []u8, twiddles: []const u8) void {
	const n = a.len / Codec.slot_bytes;
	std.debug.assert(n != 0 and n & (n - 1) == 0 and a.len % Codec.slot_bytes == 0);
	std.debug.assert(twiddles.len / Codec.slot_bytes >= n / 2);
	goldNttForwardPairedInner(Codec, fused, false, a, twiddles, 1);
}

/// Bit-reversed input to natural-order output, without the final N^-1 scale.
pub fn goldNttInverseWithCodec(comptime Codec: type, comptime fused: bool, a: []u8, twiddles: []const u8) void {
	const n = a.len / Codec.slot_bytes;
	std.debug.assert(n != 0 and n & (n - 1) == 0 and a.len % Codec.slot_bytes == 0);
	std.debug.assert(twiddles.len / Codec.slot_bytes >= n / 2);
	goldNttInversePairedInner(Codec, fused, false, a, twiddles, 1);
}

pub fn goldNttForwardPaired(comptime fused: bool, a: []u8, twiddles: []const u8) void {
	goldNttForwardWithCodec(gold_residue, fused, a, twiddles);
}

fn goldNttForwardPairedInner(comptime Codec: type, comptime fused: bool, comptime strided: bool, a: []u8, twiddles: []const u8, stride: usize) void {
	const n = a.len / Codec.slot_bytes;
	var m = n;
	while (m > 1) : (m >>= 1) {
		if (fused and m >= 4) {
			const quarter = m >> 2;
			const step = (n / m) * (if (strided) stride else 1);
			var base: usize = 0;
			if (quarter >= 4) {
				while (base < n) : (base += m) {
					var j: usize = 0;
					while (j < quarter) : (j += 4) {
						const x0 = readV4(Codec, a, base + j);
						const x1 = readV4(Codec, a, base + j + quarter);
						const x2 = readV4(Codec, a, base + j + 2 * quarter);
						const x3 = readV4(Codec, a, base + j + 3 * quarter);
						const w1 = readV4Strided(Codec, twiddles, j * step, step);
						const w1q = readV4Strided(Codec, twiddles, (j + quarter) * step, step);
						const w2 = readV4Strided(Codec, twiddles, 2 * j * step, 2 * step);
						const sum0 = goldAddMod_x4(x0, x2);
						const sum1 = goldAddMod_x4(x1, x3);
						const diff0 = goldMulMod_x4(goldSubMod_x4(x0, x2), w1);
						const diff1 = goldMulMod_x4(goldSubMod_x4(x1, x3), w1q);
						writeV4(Codec, a, base + j, goldAddMod_x4(sum0, sum1));
						writeV4(Codec, a, base + j + quarter, goldMulMod_x4(goldSubMod_x4(sum0, sum1), w2));
						writeV4(Codec, a, base + j + 2 * quarter, goldAddMod_x4(diff0, diff1));
						writeV4(Codec, a, base + j + 3 * quarter, goldMulMod_x4(goldSubMod_x4(diff0, diff1), w2));
					}
				}
			} else {
				while (base < n) : (base += m) {
					for (0..quarter) |j| {
						const x0 = Codec.read(a, base + j);
						const x1 = Codec.read(a, base + j + quarter);
						const x2 = Codec.read(a, base + j + 2 * quarter);
						const x3 = Codec.read(a, base + j + 3 * quarter);
						const sum0 = goldAddMod(x0, x2);
						const sum1 = goldAddMod(x1, x3);
						const diff0 = goldMulMod(goldSubMod(x0, x2), Codec.read(twiddles, j * step));
						const diff1 = goldMulMod(goldSubMod(x1, x3), Codec.read(twiddles, (j + quarter) * step));
						const w2 = Codec.read(twiddles, 2 * j * step);
						Codec.write(a, base + j, goldAddMod(sum0, sum1));
						Codec.write(a, base + j + quarter, goldMulMod(goldSubMod(sum0, sum1), w2));
						Codec.write(a, base + j + 2 * quarter, goldAddMod(diff0, diff1));
						Codec.write(a, base + j + 3 * quarter, goldMulMod(goldSubMod(diff0, diff1), w2));
					}
				}
			}
			m >>= 1; // The loop update completes the two-stage advance.
			continue;
		}
		const half = m >> 1;
		const step = (n / m) * (if (strided) stride else 1);
		var base: usize = 0;
		while (base < n) : (base += m) {
			for (0..half) |j| {
				const x = Codec.read(a, base + j);
				const y = Codec.read(a, base + j + half);
				const w = Codec.read(twiddles, j * step);
				Codec.write(a, base + j, goldAddMod(x, y));
				Codec.write(a, base + j + half, goldMulMod(goldSubMod(x, y), w));
			}
		}
	}
}

/// Bit-reversed input to natural-order output, without the final N^-1 scale.
pub fn goldNttInversePaired(comptime fused: bool, a: []u8, twiddles: []const u8) void {
	goldNttInverseWithCodec(gold_residue, fused, a, twiddles);
}

fn goldNttInversePairedInner(comptime Codec: type, comptime fused: bool, comptime strided: bool, a: []u8, twiddles: []const u8, stride: usize) void {
	const n = a.len / Codec.slot_bytes;
	var m: usize = 2;
	while (m <= n) : (m <<= 1) {
		if (fused and m <= n / 2) {
			const quarter = m >> 1;
			const width = m * 2;
			const step = (n / width) * (if (strided) stride else 1);
			var base: usize = 0;
			if (quarter >= 4) {
				while (base < n) : (base += width) {
					var j: usize = 0;
					while (j < quarter) : (j += 4) {
						const w2 = readV4Strided(Codec, twiddles, 2 * j * step, 2 * step);
						const w1 = readV4Strided(Codec, twiddles, j * step, step);
						const w1q = readV4Strided(Codec, twiddles, (j + quarter) * step, step);
						const x0 = readV4(Codec, a, base + j);
						const x1 = goldMulMod_x4(readV4(Codec, a, base + j + quarter), w2);
						const x2 = readV4(Codec, a, base + j + 2 * quarter);
						const x3 = goldMulMod_x4(readV4(Codec, a, base + j + 3 * quarter), w2);
						const sum0 = goldAddMod_x4(x0, x1);
						const diff0 = goldSubMod_x4(x0, x1);
						const sum1 = goldMulMod_x4(goldAddMod_x4(x2, x3), w1);
						const diff1 = goldMulMod_x4(goldSubMod_x4(x2, x3), w1q);
						writeV4(Codec, a, base + j, goldAddMod_x4(sum0, sum1));
						writeV4(Codec, a, base + j + 2 * quarter, goldSubMod_x4(sum0, sum1));
						writeV4(Codec, a, base + j + quarter, goldAddMod_x4(diff0, diff1));
						writeV4(Codec, a, base + j + 3 * quarter, goldSubMod_x4(diff0, diff1));
					}
				}
			} else {
				while (base < n) : (base += width) {
					for (0..quarter) |j| {
						const w2 = Codec.read(twiddles, 2 * j * step);
						const x0 = Codec.read(a, base + j);
						const x1 = goldMulMod(Codec.read(a, base + j + quarter), w2);
						const x2 = Codec.read(a, base + j + 2 * quarter);
						const x3 = goldMulMod(Codec.read(a, base + j + 3 * quarter), w2);
						const sum0 = goldAddMod(x0, x1);
						const diff0 = goldSubMod(x0, x1);
						const sum1 = goldMulMod(goldAddMod(x2, x3), Codec.read(twiddles, j * step));
						const diff1 = goldMulMod(goldSubMod(x2, x3), Codec.read(twiddles, (j + quarter) * step));
						Codec.write(a, base + j, goldAddMod(sum0, sum1));
						Codec.write(a, base + j + 2 * quarter, goldSubMod(sum0, sum1));
						Codec.write(a, base + j + quarter, goldAddMod(diff0, diff1));
						Codec.write(a, base + j + 3 * quarter, goldSubMod(diff0, diff1));
					}
				}
			}
			m <<= 1;
			continue;
		}
		const half = m >> 1;
		const step = (n / m) * (if (strided) stride else 1);
		var base: usize = 0;
		while (base < n) : (base += m) {
			for (0..half) |j| {
				const x = Codec.read(a, base + j);
				const y = goldMulMod(Codec.read(a, base + j + half), Codec.read(twiddles, j * step));
				Codec.write(a, base + j, goldAddMod(x, y));
				Codec.write(a, base + j + half, goldSubMod(x, y));
			}
		}
	}
}

test "paired Goldilocks transforms match a direct field DFT and canonical bytes" {
	const Oracle = struct {
		fn mul(a: u64, b: u64) u64 { return @intCast((@as(u128, a) * b) % GOLDILOCKS_P); }
		fn pow(a: u64, exponent: u64) u64 {
			var base = a;
			var e = exponent;
			var value: u64 = 1;
			while (e != 0) : (e >>= 1) {
				if (e & 1 != 0) value = mul(value, base);
				base = mul(base, base);
			}
			return value;
		}
		fn reverse(index: usize, n: usize) usize {
			var bit = n >> 1;
			var input = index;
			var output: usize = 0;
			while (bit != 0) : (bit >>= 1) {
				if (input & 1 != 0) output |= bit;
				input >>= 1;
			}
			return output;
		}
	};
	const Mp = @import("bignum.zig").Mp;
	var expected = Mp.init(testing.allocator);
	defer expected.deinit();
	var zero = Mp.init(testing.allocator);
	defer zero.deinit();
	try zero.setI64(0);
	var rng = std.Random.DefaultPrng.init(0x601D_F053);
	inline for (.{ gold_residue, gold_centered_residue, gold_centered_fast_residue }) |Codec| for ([_]usize{ 1, 2, 4, 8, 16, 32, 64 }) |n| {
		const backing = try testing.allocator.alloc(u8, n * Codec.slot_bytes + 2);
		defer testing.allocator.free(backing);
		const actual = backing[1 .. backing.len - 1];
		const input = try testing.allocator.alloc(u8, actual.len);
		defer testing.allocator.free(input);
		const tw = try testing.allocator.alloc(u8, n / 2 * Codec.slot_bytes);
		defer testing.allocator.free(tw);
		for (0..4) |pattern| {
			for (0..n) |i| Codec.write(input, i, switch (pattern) {
				0 => 0, 1 => @intFromBool(i == n - 1), 2 => GOLDILOCKS_P - 1,
				else => rng.random().uintLessThan(u64, GOLDILOCKS_P),
			});
			inline for (.{ false, true }) |inverse| {
				const root = Oracle.pow(7, (GOLDILOCKS_P - 1) / n);
				const omega = if (inverse) Oracle.pow(root, GOLDILOCKS_P - 2) else root;
				for (0..n / 2) |i| Codec.write(tw, i, Oracle.pow(omega, i));
				inline for (.{ false, true }) |fused| {
					@memset(backing, 0xa5);
					for (0..n) |i| Codec.write(actual, if (inverse) Oracle.reverse(i, n) else i, Codec.read(input, i));
					if (inverse) goldNttInverseWithCodec(Codec, fused, actual, tw) else goldNttForwardWithCodec(Codec, fused, actual, tw);
					for (0..n) |k| {
						var sum: u64 = 0;
						for (0..n) |j| {
							const term = Oracle.mul(Codec.read(input, j), Oracle.pow(omega, j * k));
							sum = @intCast((@as(u128, sum) + term) % GOLDILOCKS_P);
						}
						const index = if (inverse) k else Oracle.reverse(k, n);
						try testing.expectEqual(sum, Codec.read(actual, index));
						if (Codec == gold_residue) try expected.addU64(&zero, sum) else {
							const centered: i128 = if (sum <= GOLDILOCKS_P / 2) sum else @as(i128, sum) - GOLDILOCKS_P;
							try expected.setI64(@intCast(centered));
						}
						try testing.expectEqualSlices(u8, expected.bytes(), Codec.encoded(actual, index));
					}
					try testing.expectEqual(@as(u8, 0xa5), backing[0]);
					try testing.expectEqual(@as(u8, 0xa5), backing[backing.len - 1]);
				}
			}
		}
	};
}

/// Truncate partial regions and fuse complete transform subtrees.
pub fn goldTftFused(a: []u8, twiddles: []const u8, active: usize, count: usize) void {
	goldTftDispatch(true, a, twiddles, active, count);
}

pub fn goldItftFused(a: []u8, tw_fwd: []const u8, tw_inv: []const u8, count: usize) void {
	goldItftDispatch(true, a, tw_fwd, tw_inv, count);
}

/// Zero suffix begins at `active`; produce the first `count` bit-reversed outputs.
pub fn goldTft(a: []u8, twiddles: []const u8, active: usize, count: usize) void {
	goldTftDispatch(false, a, twiddles, active, count);
}

fn goldTftDispatch(comptime fused: bool, a: []u8, twiddles: []const u8, active: usize, count: usize) void {
	goldTftDispatchWithCodec(gold_residue, fused, a, twiddles, active, count);
}

fn goldTftDispatchWithCodec(comptime Codec: type, comptime fused: bool, a: []u8, twiddles: []const u8, active: usize, count: usize) void {
	const n = a.len / Codec.slot_bytes;
	std.debug.assert(n != 0 and n & (n - 1) == 0 and a.len % Codec.slot_bytes == 0);
	std.debug.assert(active <= n and count <= n and twiddles.len / Codec.slot_bytes >= n / 2);
	goldTftInnerWithCodec(Codec, fused, a, twiddles, active, count, 1);
}

fn goldTftInnerWithCodec(comptime Codec: type, comptime fused: bool, a: []u8, twiddles: []const u8, active: usize, count: usize, stride: usize) void {
	const n = a.len / Codec.slot_bytes;
	if (n == 1 or active == 0 or count == 0) return;
	if (fused and active == n and count == n) {
		goldNttForwardPairedInner(Codec, true, true, a, twiddles, stride);
		return;
	}
	const half = n >> 1;
	const child_active = @min(active, half);
	for (0..child_active) |j| {
		const x = Codec.read(a, j);
		const y = if (j + half < active) Codec.read(a, j + half) else 0;
		if (count > half) Codec.write(a, j + half, goldMulMod(goldSubMod(x, y), Codec.read(twiddles, j * stride)));
		Codec.write(a, j, goldAddMod(x, y));
	}
	const split = half * Codec.slot_bytes;
	goldTftInnerWithCodec(Codec, fused, a[0..split], twiddles, child_active, @min(count, half), 2 * stride);
	if (count > half) goldTftInnerWithCodec(Codec, fused, a[split..], twiddles, child_active, count - half, 2 * stride);
}

/// First `count` entries are frequencies; the suffix contains known N*x values.
/// Recover N*x throughout, preserving the known suffix.
pub fn goldItft(a: []u8, tw_fwd: []const u8, tw_inv: []const u8, count: usize) void {
	goldItftDispatch(false, a, tw_fwd, tw_inv, count);
}

fn goldItftDispatch(comptime fused: bool, a: []u8, tw_fwd: []const u8, tw_inv: []const u8, count: usize) void {
	goldItftDispatchWithCodec(gold_residue, fused, a, tw_fwd, tw_inv, count);
}

fn goldItftDispatchWithCodec(comptime Codec: type, comptime fused: bool, a: []u8, tw_fwd: []const u8, tw_inv: []const u8, count: usize) void {
	const n = a.len / Codec.slot_bytes;
	std.debug.assert(n != 0 and n & (n - 1) == 0 and a.len % Codec.slot_bytes == 0);
	std.debug.assert(count <= n and tw_fwd.len / Codec.slot_bytes >= n / 2 and tw_inv.len / Codec.slot_bytes >= n / 2);
	goldItftInnerWithCodec(Codec, fused, a, tw_fwd, tw_inv, count, 1);
}

fn goldItftInnerWithCodec(comptime Codec: type, comptime fused: bool, a: []u8, tw_fwd: []const u8, tw_inv: []const u8, count: usize, stride: usize) void {
	const n = a.len / Codec.slot_bytes;
	if (n == 1 or count == 0) return;
	if (fused and count == n) {
		goldNttInversePairedInner(Codec, true, true, a, tw_inv, stride);
		return;
	}
	const half = n >> 1;
	const split = half * Codec.slot_bytes;
	if (count <= half) {
		// Known N*x tails become the child's (N/2)*(x+y) tails.
		for (count..half) |j| {
			const sum = goldAddMod(Codec.read(a, j), Codec.read(a, j + half));
			const halved = (sum >> 1) + (if (sum & 1 != 0) (GOLDILOCKS_P + 1) / 2 else @as(u64, 0));
			Codec.write(a, j, halved);
		}
		goldItftInnerWithCodec(Codec, fused, a[0..split], tw_fwd, tw_inv, count, 2 * stride);
		for (0..half) |j| {
			const x = Codec.read(a, j);
			Codec.write(a, j, goldSubMod(goldAddMod(x, x), Codec.read(a, j + half)));
		}
	} else {
		goldItftInnerWithCodec(Codec, fused, a[0..split], tw_fwd, tw_inv, half, 2 * stride);
		const right_count = count - half;
		for (right_count..half) |j| {
			const difference = goldSubMod(Codec.read(a, j), Codec.read(a, j + half));
			Codec.write(a, j + half, goldMulMod(difference, Codec.read(tw_fwd, j * stride)));
		}
		goldItftInnerWithCodec(Codec, fused, a[split..], tw_fwd, tw_inv, right_count, 2 * stride);
		for (0..half) |j| {
			const x = Codec.read(a, j);
			const y = goldMulMod(Codec.read(a, j + half), Codec.read(tw_inv, j * stride));
			Codec.write(a, j, goldAddMod(x, y));
			Codec.write(a, j + half, goldSubMod(x, y));
		}
	}
}

test "truncated Goldilocks transforms cover all input output prefixes and mixed inverse tails" {
	const Oracle = struct {
		fn mul(a: u64, b: u64) u64 { return @intCast((@as(u128, a) * b) % GOLDILOCKS_P); }
		fn pow(a: u64, exponent: u64) u64 {
			var base = a; var e = exponent; var value: u64 = 1;
			while (e != 0) : (e >>= 1) {
				if (e & 1 != 0) value = mul(value, base);
				base = mul(base, base);
			}
			return value;
		}
		fn reverse(index: usize, n: usize) usize {
			var bit = n >> 1; var input = index; var output: usize = 0;
			while (bit != 0) : (bit >>= 1) {
				if (input & 1 != 0) output |= bit;
				input >>= 1;
			}
			return output;
		}
		fn dft(input: []const u8, output: []u8, active: usize, root: u64) void {
			const n = input.len / gold_residue.slot_bytes;
			for (0..n) |k| {
				var sum: u64 = 0;
				var power: u64 = 1;
				const step = pow(root, k);
				for (0..active) |j| {
					sum = @intCast((@as(u128, sum) + mul(gold_residue.read(input, j), power)) % GOLDILOCKS_P);
					power = mul(power, step);
				}
				gold_residue.write(output, reverse(k, n), sum);
			}
		}
	};
	var rng = std.Random.DefaultPrng.init(0x7F7_601D);
	for ([_]usize{1, 2, 4, 8, 16, 32}) |n| {
		const bytes = n * gold_residue.slot_bytes;
		const input = try testing.allocator.alloc(u8, bytes);
		defer testing.allocator.free(input);
		const expected = try testing.allocator.alloc(u8, bytes);
		defer testing.allocator.free(expected);
		const scaled = try testing.allocator.alloc(u8, bytes);
		defer testing.allocator.free(scaled);
		const guard = try testing.allocator.alloc(u8, bytes + 2);
		defer testing.allocator.free(guard);
		const actual = guard[1 .. guard.len - 1];
		const tw_fwd = try testing.allocator.alloc(u8, n / 2 * gold_residue.slot_bytes);
		defer testing.allocator.free(tw_fwd);
		const tw_inv = try testing.allocator.alloc(u8, tw_fwd.len);
		defer testing.allocator.free(tw_inv);
		@memset(input, 0xa5); @memset(expected, 0xa5); @memset(scaled, 0xa5);
		@memset(tw_fwd, 0xa5); @memset(tw_inv, 0xa5);
		const root = Oracle.pow(7, (GOLDILOCKS_P - 1) / n);
		const inverse_root = Oracle.pow(root, GOLDILOCKS_P - 2);
		for (0..n / 2) |i| {
			gold_residue.write(tw_fwd, i, Oracle.pow(root, i));
			gold_residue.write(tw_inv, i, Oracle.pow(inverse_root, i));
		}
		for (0..n + 3) |pattern| {
			for (0..n) |i| {
				const value = switch (pattern) { 0 => 0, 1 => GOLDILOCKS_P - 1, 2 => rng.random().uintLessThan(u64, GOLDILOCKS_P), else => @as(u64, @intFromBool(i == pattern - 3)) };
				gold_residue.write(input, i, value);
				gold_residue.write(scaled, i, Oracle.mul(n, value));
			}
			for (0..n + 1) |active| {
				Oracle.dft(input, expected, active, root);
				for (0..n + 1) |count| {
					inline for (.{ false, true }) |fused| {
						errdefer std.debug.print("TFT n={d} active={d} count={d} pattern={d} fused={any}\n", .{ n, active, count, pattern, fused });
						@memset(guard, 0xa5);
						for (0..n) |i| gold_residue.write(actual, i, if (i < active) gold_residue.read(input, i) else 0);
						if (fused) goldTftFused(actual, tw_fwd, active, count) else goldTft(actual, tw_fwd, active, count);
						for (0..count) |i| try testing.expectEqualSlices(u8, gold_residue.encoded(expected, i), gold_residue.encoded(actual, i));
						try testing.expectEqual(@as(u8, 0xa5), guard[0]);
						try testing.expectEqual(@as(u8, 0xa5), guard[guard.len - 1]);
					}
				}
			}
			Oracle.dft(input, expected, n, root);
			for (0..n + 1) |count| {
				inline for (.{ false, true }) |fused| {
					errdefer std.debug.print("ITFT n={d} count={d} pattern={d} fused={any}\n", .{ n, count, pattern, fused });
					@memset(guard, 0xa5);
					for (0..n) |i| gold_residue.write(actual, i, gold_residue.read(if (i < count) expected else scaled, i));
					if (fused) goldItftFused(actual, tw_fwd, tw_inv, count) else goldItft(actual, tw_fwd, tw_inv, count);
					for (0..n) |i| try testing.expectEqualSlices(u8, gold_residue.encoded(scaled, i), gold_residue.encoded(actual, i));
					try testing.expectEqual(@as(u8, 0xa5), guard[0]);
					try testing.expectEqual(@as(u8, 0xa5), guard[guard.len - 1]);
				}
			}
		}
	}
}

// ── Goldilocks 16-bit-digit multiplication ─────────────────────────────────

/// Maximum combined byte length (a.len + b.len) supportable by the Goldilocks
/// 16-bit-digit variant. Constraint: convolution sum at any position is
///   ≤ min(digit_count_a, digit_count_b) · 65535²
/// where digit_count = ceil(byte_count / 2). For combined byte count L,
/// digit_count_each ≈ L/4 (worst case both operands equal size). Max sum
/// ≤ (L/4) · 65535² < GOLDILOCKS_P ≈ 1.84e19. Solving: L ≤ 4·p/65535²
/// ≈ 4·1.84e19/4.29e9 ≈ 1.71e10 — astronomical; the practical cap is
/// instead set by twiddle-table size and N being ≤ GOLDILOCKS_MAX_NTT_LEN.
/// Conservatively cap at half a megabyte combined.
pub const GOLD_MAX_FFT_COMBINED_LEN: usize = 524288;

pub const GoldLayout = enum { stockham, paired, fused };

/// Experimental full fused transform with nine-byte centered BLIP slots.
pub fn goldMulMagnitudesCentered(a: []const u8, b: []const u8, out: []u8, pa: []u8, pb: []u8, tw_fwd: []u8, tw_inv: []u8) usize {
	return goldMulMagnitudesImpl(@import("fft_residue.zig").CenteredGold, .fused, false, false, a, b, out, pa, pb, tw_fwd, tw_inv, &.{});
}

pub fn goldMulMagnitudesCenteredFast(a: []const u8, b: []const u8, out: []u8, pa: []u8, pb: []u8, tw_fwd: []u8, tw_inv: []u8) usize {
	return goldMulMagnitudesImpl(gold_centered_fast_residue, .fused, false, false, a, b, out, pa, pb, tw_fwd, tw_inv, &.{});
}

/// Experimental input/output-truncated product with no Stockham scratch.
/// N is the next power of two at least ceil(a.len/2)+ceil(b.len/2)-1.
/// Data buffers need N encoded slots; each twiddle table needs N/2 slots.
pub fn goldMulMagnitudesTruncated(a: []const u8, b: []const u8, out: []u8, pa: []u8, pb: []u8, tw_fwd: []u8, tw_inv: []u8) usize {
	return goldMulMagnitudesImpl(gold_residue, .paired, true, false, a, b, out, pa, pb, tw_fwd, tw_inv, &.{});
}

pub fn goldMulMagnitudesTruncatedFused(a: []const u8, b: []const u8, out: []u8, pa: []u8, pb: []u8, tw_fwd: []u8, tw_inv: []u8) usize {
	return goldMulMagnitudesImpl(gold_residue, .paired, true, true, a, b, out, pa, pb, tw_fwd, tw_inv, &.{});
}

/// Populate forward and inverse Goldilocks twiddle tables for length N in
/// `Codec`'s canonical BLIP representation, keeping running powers in registers.
pub fn goldPrepareTwiddles(comptime Codec: type, N: usize, tw_fwd: []u8, tw_inv: []u8) void {
	if (N <= 1) return;
	const half = N / 2;
	std.debug.assert(tw_fwd.len / Codec.slot_bytes >= half);
	std.debug.assert(tw_inv.len / Codec.slot_bytes >= half);
	const omega_n = goldNthRootOfUnity(N);
	const omega_n_inv = goldInvMod(omega_n);
	var wf: u64 = 1;
	var wi: u64 = 1;
	for (0..half) |j| {
		Codec.write(tw_fwd, j, wf);
		Codec.write(tw_inv, j, wi);
		wf = goldMulMod(wf, omega_n);
		wi = goldMulMod(wi, omega_n_inv);
	}
}

/// Maximum shorter-operand byte length for 24-bit Goldilocks digit packing:
/// 65536 digits * (2^24 - 1)^2 = 2^64 - 2^41 + 2^16 < GOLDILOCKS_P.
pub const GOLD_24BIT_MAX_SHORTER_BYTES: usize = 65536 * 3;

/// Branchless shifted-BLIP Goldilocks multiplication with 24-bit digit packing,
/// truncated fused transforms, optional cached twiddles, and squaring shortcut.
// @big_o {"function":"goldMulMagnitudesShifted24","id":"gold_shifted24","n":"combined bytes","work":"NTT butterflies","model":"O(n log n)"}
pub fn goldMulMagnitudesShifted24(
	a: []const u8,
	b: []const u8,
	out: []u8,
	pa: []u8,
	pb: []u8,
	tw_fwd: []u8,
	tw_inv: []u8,
	twiddles_ready: bool,
	squaring: bool,
) usize {
	const Codec = gold_shifted_residue;
	if (a.len == 0 or b.len == 0) return 0;
	const need_byte_len = a.len + b.len;
	std.debug.assert(out.len >= need_byte_len);

	const da = (a.len + 2) / 3;
	const db = (b.len + 2) / 3;
	std.debug.assert(@min(da, db) <= 65536);
	const coefficients = da + db - 1;
	var N: usize = 1;
	while (N < coefficients) N <<= 1;

	const pa_n = pa[0 .. N * Codec.slot_bytes];
	const pb_n = pb[0 .. N * Codec.slot_bytes];
	const tw_fwd_n = tw_fwd[0 .. (N / 2) * Codec.slot_bytes];
	const tw_inv_n = tw_inv[0 .. (N / 2) * Codec.slot_bytes];
	if (!twiddles_ready) {
		goldPrepareTwiddles(Codec, N, tw_fwd_n, tw_inv_n);
	}

	// Pack operands as 24-bit LE digits (3 bytes per NTT point).
	{
		var i: usize = 0;
		const full_a = a.len / 3;
		while (i < full_a) : (i += 1) {
			const off = i * 3;
			const digit: u64 = @as(u64, a[off]) | (@as(u64, a[off + 1]) << 8) | (@as(u64, a[off + 2]) << 16);
			Codec.write(pa_n, i, digit);
		}
		if (full_a < da) {
			const off = full_a * 3;
			var digit: u64 = a[off];
			if (off + 1 < a.len) digit |= @as(u64, a[off + 1]) << 8;
			Codec.write(pa_n, full_a, digit);
		}
	}
	if (!squaring) {
		var i: usize = 0;
		const full_b = b.len / 3;
		while (i < full_b) : (i += 1) {
			const off = i * 3;
			const digit: u64 = @as(u64, b[off]) | (@as(u64, b[off + 1]) << 8) | (@as(u64, b[off + 2]) << 16);
			Codec.write(pb_n, i, digit);
		}
		if (full_b < db) {
			const off = full_b * 3;
			var digit: u64 = b[off];
			if (off + 1 < b.len) digit |= @as(u64, b[off + 1]) << 8;
			Codec.write(pb_n, full_b, digit);
		}
	}

	// Use full fused radix-4 NTT (every pair of stages fused in registers);
	// TFT's unfused radix-2 top levels and extra inverse pass cost more than
	// full radix-4 when occupancy exceeds ~60%.
	const use_tft = false;
	if (use_tft) {
		goldTftDispatchWithCodec(Codec, true, pa_n, tw_fwd_n, da, coefficients);
		if (squaring) {
			for (0..coefficients) |k| {
				const v = Codec.read(pa_n, k);
				Codec.write(pa_n, k, goldMulMod(v, v));
			}
		} else {
			goldTftDispatchWithCodec(Codec, true, pb_n, tw_fwd_n, db, coefficients);
			for (0..coefficients) |k| {
				Codec.write(pa_n, k, goldMulMod(Codec.read(pa_n, k), Codec.read(pb_n, k)));
			}
		}
		Codec.clear(pa_n[coefficients * Codec.slot_bytes ..]);
		goldItftDispatchWithCodec(Codec, true, pa_n, tw_fwd_n, tw_inv_n, coefficients);
	} else {
		Codec.clear(pa_n[da * Codec.slot_bytes ..]);
		goldNttForwardWithCodec(Codec, true, pa_n, tw_fwd_n);
		const n_inv = goldInvMod(@intCast(N));
		const n_inv_v4: V4 = @splat(n_inv);
		if (squaring) {
			if (N >= 4) {
				var k: usize = 0;
				while (k < N) : (k += 4) {
					const v = readV4(Codec, pa_n, k);
					writeV4(Codec, pa_n, k, goldMulMod_x4(goldMulMod_x4(v, v), n_inv_v4));
				}
			} else {
				for (0..N) |k| {
					const v = Codec.read(pa_n, k);
					Codec.write(pa_n, k, goldMulMod(goldMulMod(v, v), n_inv));
				}
			}
		} else {
			Codec.clear(pb_n[db * Codec.slot_bytes ..]);
			goldNttForwardWithCodec(Codec, true, pb_n, tw_fwd_n);
			if (N >= 4) {
				var k: usize = 0;
				while (k < N) : (k += 4) {
					const prod = goldMulMod_x4(readV4(Codec, pa_n, k), readV4(Codec, pb_n, k));
					writeV4(Codec, pa_n, k, goldMulMod_x4(prod, n_inv_v4));
				}
			} else {
				for (0..N) |k| {
					Codec.write(pa_n, k, goldMulMod(goldMulMod(Codec.read(pa_n, k), Codec.read(pb_n, k)), n_inv));
				}
			}
		}
		goldNttInverseWithCodec(Codec, true, pa_n, tw_inv_n);
	}

	// Carry-propagate 24-bit digits into out[0..need_byte_len].
	// (N^-1 scaling was already folded into the AVX2 pointwise loop when !use_tft.)
	const n_inv_final = if (use_tft) goldInvMod(@intCast(N)) else @as(u64, 1);
	var carry: u128 = 0;
	var pos: usize = 0;
	for (0..coefficients) |k| {
		const raw = Codec.read(pa_n, k);
		const coeff = if (use_tft) goldMulMod(raw, n_inv_final) else raw;
		carry += coeff;
		if (pos < need_byte_len) {
			out[pos] = @truncate(carry);
			pos += 1;
		}
		if (pos < need_byte_len) {
			out[pos] = @truncate(carry >> 8);
			pos += 1;
		}
		if (pos < need_byte_len) {
			out[pos] = @truncate(carry >> 16);
			pos += 1;
		}
		carry >>= 24;
	}
	while (pos < need_byte_len) : (pos += 1) {
		out[pos] = @truncate(carry);
		carry >>= 8;
	}
	std.debug.assert(carry == 0);
	var canon = need_byte_len;
	while (canon > 0 and out[canon - 1] == 0) canon -= 1;
	return canon;
}

test "goldMulMagnitudesShifted24 matches GMP across packing, TFT, squaring and carry boundaries" {
	const gmp = @import("gmp_test_support");
	var rng = std.Random.DefaultPrng.init(0x24B1_601D);
	const pairs = [_][2]usize{
		.{ 1, 1 }, .{ 2, 3 }, .{ 3, 3 }, .{ 4, 5 }, .{ 7, 13 },
		.{ 32, 32 }, .{ 96, 96 }, .{ 257, 511 }, .{ 4095, 4097 }, .{ 8192, 8192 },
	};
	for (pairs) |sizes| {
		const a = try testing.allocator.alloc(u8, sizes[0]);
		defer testing.allocator.free(a);
		const b = try testing.allocator.alloc(u8, sizes[1]);
		defer testing.allocator.free(b);
		const expected = try testing.allocator.alloc(u8, a.len + b.len);
		defer testing.allocator.free(expected);
		const result = try testing.allocator.alloc(u8, expected.len + 2);
		defer testing.allocator.free(result);
		const coeffs = (a.len + 2) / 3 + (b.len + 2) / 3 - 1;
		var n: usize = 1;
		while (n < coeffs) n <<= 1;
		const slot = gold_shifted_residue.slot_bytes;
		const pa = try testing.allocator.alloc(u8, n * slot);
		defer testing.allocator.free(pa);
		const pb = try testing.allocator.alloc(u8, n * slot);
		defer testing.allocator.free(pb);
		const tw_f = try testing.allocator.alloc(u8, (n / 2) * slot);
		defer testing.allocator.free(tw_f);
		const tw_i = try testing.allocator.alloc(u8, (n / 2) * slot);
		defer testing.allocator.free(tw_i);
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
				a[a.len - 1] = 0x80;
			}
			const exp_len = try gmp.product(a, b, expected);
			@memset(result, 0xa5);
			const len = goldMulMagnitudesShifted24(a, b, result[1 .. result.len - 1], pa, pb, tw_f, tw_i, pat > 0, false);
			try testing.expectEqualSlices(u8, expected[0..exp_len], result[1..][0..len]);
			try testing.expectEqual(@as(u8, 0xa5), result[0]);
			try testing.expectEqual(@as(u8, 0xa5), result[result.len - 1]);
			if (sizes[0] == sizes[1]) {
				const sq_exp_len = try gmp.product(a, a, expected);
				@memset(result, 0xa5);
				const sq_len = goldMulMagnitudesShifted24(a, a, result[1 .. result.len - 1], pa, pb, tw_f, tw_i, true, true);
				try testing.expectEqualSlices(u8, expected[0..sq_exp_len], result[1..][0..sq_len]);
			}
		}
	}
}

/// Experimental layout selection; paired layouts require no Stockham scratch.
pub fn goldMulMagnitudesWithLayout(comptime layout: GoldLayout, a: []const u8, b: []const u8, out: []u8, pa: []u8, pb: []u8, tw_fwd: []u8, tw_inv: []u8, stockham_scratch: []u8) usize {
	return goldMulMagnitudesImpl(gold_residue, layout, false, false, a, b, out, pa, pb, tw_fwd, tw_inv, stockham_scratch);
}

test "truncated Goldilocks products match GMP across packing and carry boundaries" {
	var rng = std.Random.DefaultPrng.init(0x601D_1234);
	for ([_][2]usize{ .{1, 1}, .{1, 2}, .{2, 2}, .{2, 3}, .{7, 13}, .{32, 32}, .{32, 34}, .{33, 33}, .{257, 511}, .{4097, 4095} }) |sizes| {
		const a = try testing.allocator.alloc(u8, sizes[0]);
		defer testing.allocator.free(a);
		const b = try testing.allocator.alloc(u8, sizes[1]);
		defer testing.allocator.free(b);
		const expected = try testing.allocator.alloc(u8, a.len + b.len);
		defer testing.allocator.free(expected);
		const result = try testing.allocator.alloc(u8, expected.len + 2);
		defer testing.allocator.free(result);
		var n: usize = 1;
		while (n < (a.len + b.len + 1) / 2) n <<= 1;
		const bytes = n * gold_residue.slot_bytes;
		const tw_bytes = n / 2 * gold_residue.slot_bytes;
		const storage = try testing.allocator.alloc(u8, 4 * bytes + 2);
		defer testing.allocator.free(storage);
		const work = storage[1 .. storage.len - 1];
		for (0..4) |pattern| {
			if (pattern == 0) {
				rng.random().bytes(a); rng.random().bytes(b);
			} else {
				@memset(a, if (pattern == 1) 255 else 0);
				@memset(b, 255);
				if (pattern == 2) a[a.len - 1] = 1;
			}
			const expected_len = try @import("gmp_test_support").product(a, b, expected);
			inline for (0..7) |method| {
				@memset(result, 0xa5); @memset(storage, 0xa5);
				const centered_bytes = n * @import("fft_residue.zig").CenteredGold.slot_bytes;
				const centered_tw_bytes = n / 2 * @import("fft_residue.zig").CenteredGold.slot_bytes;
				const len = if (method == 6)
					goldMulMagnitudesCenteredFast(a, b, result[1 .. result.len - 1], work[0..centered_bytes], work[centered_bytes .. 2 * centered_bytes], work[2 * centered_bytes ..][0..centered_tw_bytes], work[2 * centered_bytes + centered_tw_bytes ..][0..centered_tw_bytes])
				else if (method == 5)
					goldMulMagnitudesCentered(a, b, result[1 .. result.len - 1], work[0..centered_bytes], work[centered_bytes .. 2 * centered_bytes], work[2 * centered_bytes ..][0..centered_tw_bytes], work[2 * centered_bytes + centered_tw_bytes ..][0..centered_tw_bytes])
				else if (method == 4)
					goldMulMagnitudesTruncatedFused(a, b, result[1 .. result.len - 1], work[0..bytes], work[bytes .. 2 * bytes], work[2 * bytes ..][0..tw_bytes], work[2 * bytes + tw_bytes ..][0..tw_bytes])
				else if (method == 3)
					goldMulMagnitudesTruncated(a, b, result[1 .. result.len - 1], work[0..bytes], work[bytes .. 2 * bytes], work[2 * bytes ..][0..tw_bytes], work[2 * bytes + tw_bytes ..][0..tw_bytes])
				else goldMulMagnitudesWithLayout(@enumFromInt(method), a, b, result[1 .. result.len - 1], work[0..bytes], work[bytes .. 2 * bytes], work[2 * bytes ..][0..tw_bytes], work[2 * bytes + tw_bytes ..][0..tw_bytes], if (method == 0) work[3 * bytes ..] else &.{});
				try testing.expectEqualSlices(u8, expected[0..expected_len], result[1..][0..len]);
				try testing.expectEqual(@as(u8, 0xa5), result[0]);
				try testing.expectEqual(@as(u8, 0xa5), result[result.len - 1]);
				try testing.expectEqual(@as(u8, 0xa5), storage[0]);
				try testing.expectEqual(@as(u8, 0xa5), storage[storage.len - 1]);
			}
		}
	}
	inline for (std.enums.values(GoldLayout)) |layout| {
		var out: [1]u8 = .{0xa5};
		try testing.expectEqual(@as(usize, 0), goldMulMagnitudesWithLayout(layout, &.{}, &.{1}, &out, &.{}, &.{}, &.{}, &.{}, &.{}));
		try testing.expectEqual(@as(u8, 0xa5), out[0]);
	}
	var empty_out: [1]u8 = .{0xa5};
	try testing.expectEqual(@as(usize, 0), goldMulMagnitudesTruncated(&.{}, &.{1}, &empty_out, &.{}, &.{}, &.{}, &.{}));
	try testing.expectEqual(@as(usize, 0), goldMulMagnitudesTruncated(&.{1}, &.{}, &empty_out, &.{}, &.{}, &.{}, &.{}));
	try testing.expectEqual(@as(u8, 0xa5), empty_out[0]);
	try testing.expectEqual(@as(usize, 0), goldMulMagnitudesTruncatedFused(&.{}, &.{1}, &empty_out, &.{}, &.{}, &.{}, &.{}));
	try testing.expectEqual(@as(usize, 0), goldMulMagnitudesTruncatedFused(&.{1}, &.{}, &empty_out, &.{}, &.{}, &.{}, &.{}));
	try testing.expectEqual(@as(usize, 0), goldMulMagnitudesCentered(&.{}, &.{1}, &empty_out, &.{}, &.{}, &.{}, &.{}));
	try testing.expectEqual(@as(usize, 0), goldMulMagnitudesCentered(&.{1}, &.{}, &empty_out, &.{}, &.{}, &.{}, &.{}));
	try testing.expectEqual(@as(usize, 0), goldMulMagnitudesCenteredFast(&.{}, &.{1}, &empty_out, &.{}, &.{}, &.{}, &.{}));
	try testing.expectEqual(@as(usize, 0), goldMulMagnitudesCenteredFast(&.{1}, &.{}, &empty_out, &.{}, &.{}, &.{}, &.{}));
	try testing.expectEqual(@as(u8, 0xa5), empty_out[0]);
}

/// Multiply two unsigned magnitudes via Goldilocks-prime NTT with 16-bit
/// digit packing. Caller supplies preallocated scratch (same convention as
/// `mulMagnitudesWithScratch`). Returns canonical byte length of result.
///
/// Preconditions:
///   - a.len + b.len ≤ GOLD_MAX_FFT_COMBINED_LEN
///   - out.len ≥ a.len + b.len
///   - scratch sizes ≥ N where N = next pow 2 ≥ ceil((a.len + b.len) / 2)
pub fn goldMulMagnitudesWithScratch(
	a: []const u8,
	b: []const u8,
	out: []u8,
	pa: []u8,
	pb: []u8,
	tw_fwd: []u8,
	tw_inv: []u8,
	stockham_scratch: []u8,
) usize {
	return goldMulMagnitudesImpl(gold_residue, .stockham, false, false, a, b, out, pa, pb, tw_fwd, tw_inv, stockham_scratch);
}

fn goldMulMagnitudesImpl(
	comptime Codec: type,
	comptime layout: GoldLayout,
	comptime truncated: bool,
	comptime fused_truncated: bool,
	a: []const u8,
	b: []const u8,
	out: []u8,
	pa: []u8,
	pb: []u8,
	tw_fwd: []u8,
	tw_inv: []u8,
	stockham_scratch: []u8,
) usize {
	if ((truncated or layout == .stockham) and Codec != gold_residue) @compileError("centered experiment requires a full paired transform");
	if (a.len == 0 or b.len == 0) return 0;
	const need_byte_len = a.len + b.len;
	std.debug.assert(out.len >= need_byte_len);
	std.debug.assert(need_byte_len <= GOLD_MAX_FFT_COMBINED_LEN);

	// Combined digit count (each operand packed as 16-bit digits → 2 bytes each).
	const da = (a.len + 1) / 2;
	const db = (b.len + 1) / 2;
	const coefficients = da + db - 1;
	const need_digit_len = if (truncated) coefficients else (need_byte_len + 1) / 2;
	// The shorter transform may emit fewer bytes than the result capacity.
	if (truncated) @memset(out[0..need_byte_len], 0);
	var N: usize = 1;
	while (N < need_digit_len) N <<= 1;
	std.debug.assert((pa.len / Codec.slot_bytes) >= N);
	std.debug.assert((pb.len / Codec.slot_bytes) >= N);
	std.debug.assert((tw_fwd.len / Codec.slot_bytes) >= N / 2);
	std.debug.assert((tw_inv.len / Codec.slot_bytes) >= N / 2);

	if (layout == .stockham) std.debug.assert((stockham_scratch.len / Codec.slot_bytes) >= N);

	const pa_n = pa[(0) * Codec.slot_bytes .. (N) * Codec.slot_bytes];
	const pb_n = pb[(0) * Codec.slot_bytes .. (N) * Codec.slot_bytes];
	const tw_fwd_n = tw_fwd[(0) * Codec.slot_bytes .. (N / 2) * Codec.slot_bytes];
	const tw_inv_n = tw_inv[(0) * Codec.slot_bytes .. (N / 2) * Codec.slot_bytes];
	const sc_n = if (layout == .stockham) stockham_scratch[0 .. N * Codec.slot_bytes] else &.{};

	// Precompute twiddles.
	const omega_n = goldNthRootOfUnity(N);
	const omega_n_inv = goldInvMod(omega_n);
	if (N > 1) {
		Codec.write(tw_fwd_n, 0, 1);
		Codec.write(tw_inv_n, 0, 1);
	}
	var j: usize = 1;
	while (j < N / 2) : (j += 1) {
		Codec.write(tw_fwd_n, j, goldMulMod(Codec.read(tw_fwd_n, j - 1), omega_n));
		Codec.write(tw_inv_n, j, goldMulMod(Codec.read(tw_inv_n, j - 1), omega_n_inv));
	}

	// Pack bytes into 16-bit digits (LE within each digit).
	Codec.clear(pa_n);
	Codec.clear(pb_n);
	{
		var i: usize = 0;
		while (i * 2 < a.len) : (i += 1) {
			const lo: u64 = a[i * 2];
			const hi: u64 = if (i * 2 + 1 < a.len) @as(u64, a[i * 2 + 1]) else 0;
			Codec.write(pa_n, i, lo | (hi << 8));
		}
	}
	{
		var i: usize = 0;
		while (i * 2 < b.len) : (i += 1) {
			const lo: u64 = b[i * 2];
			const hi: u64 = if (i * 2 + 1 < b.len) @as(u64, b[i * 2 + 1]) else 0;
			Codec.write(pb_n, i, lo | (hi << 8));
		}
	}

	// Forward NTT both; pointwise mul; inverse NTT; scale.
	if (truncated) {
		goldTftDispatch(fused_truncated, pa_n, tw_fwd_n, da, coefficients);
		goldTftDispatch(fused_truncated, pb_n, tw_fwd_n, db, coefficients);
	} else if (layout == .stockham) {
		goldNttStockham(pa_n, sc_n, tw_fwd_n);
		goldNttStockham(pb_n, sc_n, tw_fwd_n);
	} else {
		goldNttForwardWithCodec(Codec, layout == .fused, pa_n, tw_fwd_n);
		goldNttForwardWithCodec(Codec, layout == .fused, pb_n, tw_fwd_n);
	}
	for (0..if (truncated) coefficients else N) |i| Codec.write(pa_n, i, goldMulMod(Codec.read(pa_n, i), Codec.read(pb_n, i)));
	if (truncated) {
		// The inverse's remaining entries are known scaled coefficients, all zero.
		Codec.clear(pa_n[coefficients * Codec.slot_bytes ..]);
		goldItftDispatch(fused_truncated, pa_n, tw_fwd_n, tw_inv_n, coefficients);
	} else if (layout == .stockham) goldNttStockham(pa_n, sc_n, tw_inv_n) else goldNttInverseWithCodec(Codec, layout == .fused, pa_n, tw_inv_n);
	const n_inv = goldInvMod(@intCast(N));

	// Carry propagation: each digit holds a value up to ~2^43; emit 16 bits
	// per digit, carry the rest. Output bytes are LE.
	var carry: u64 = 0;
	var out_pos: usize = 0;
	for (0..N) |i| {
		const val = goldMulMod(Codec.read(pa_n, i), n_inv) +% carry; // u64 add (carry adds < 2^48, val fits)
		// Emit low 16 bits as 2 bytes (LE).
		if (out_pos < out.len) out[out_pos] = @truncate(val & 0xFF);
		if (out_pos + 1 < out.len) out[out_pos + 1] = @truncate((val >> 8) & 0xFF);
		out_pos += 2;
		carry = val >> 16;
	}
	// Any remaining carry → emit bytes until done.
	while (carry != 0 and out_pos < out.len) {
		out[out_pos] = @truncate(carry & 0xFF);
		out_pos += 1;
		carry >>= 8;
	}
	std.debug.assert(carry == 0);

	// Trim trailing zeros to canonical length.
	var len = need_byte_len;
	while (len > 0 and out[len - 1] == 0) len -= 1;
	return len;
}

// ── Goldilocks NTT correctness tests ───────────────────────────────────────

test "goldMulMagnitudes: cross-check vs schoolbook (small)" {
	const allocator = testing.allocator;
	var prng = std.Random.DefaultPrng.init(0x60_1D_C5_F00D);
	const r = prng.random();
	const sizes = [_]usize{ 4, 8, 16, 32, 64, 128, 256, 512 };
	for (sizes) |n_bytes| {
		const a = try allocator.alloc(u8, n_bytes);
		defer allocator.free(a);
		const b = try allocator.alloc(u8, n_bytes);
		defer allocator.free(b);
		for (a) |*x| x.* = r.int(u8);
		for (b) |*x| x.* = r.int(u8);

		const out = try allocator.alloc(u8, a.len + b.len);
		defer allocator.free(out);
		const ref = try allocator.alloc(u8, a.len + b.len);
		defer allocator.free(ref);

		// Schoolbook reference (byte-by-byte O(n²)).
		@memset(ref, 0);
		for (a, 0..) |av, i| {
			var carry: u32 = 0;
			for (b, 0..) |bv, k| {
				const p: u32 = @as(u32, av) * @as(u32, bv) + ref[i + k] + carry;
				ref[i + k] = @truncate(p & 0xFF);
				carry = p >> 8;
			}
			var pos = i + b.len;
			while (carry != 0) : (pos += 1) {
				const sum: u32 = ref[pos] + carry;
				ref[pos] = @truncate(sum & 0xFF);
				carry = sum >> 8;
			}
		}

		// Goldilocks-NTT path.
		const need_digit_len = (a.len + b.len + 1) / 2;
		var N: usize = 1;
		while (N < need_digit_len) N <<= 1;
		const pa = try allocator.alloc(u8, (N) * gold_residue.slot_bytes);
		defer allocator.free(pa);
		const pb = try allocator.alloc(u8, (N) * gold_residue.slot_bytes);
		defer allocator.free(pb);
		const tw_fwd = try allocator.alloc(u8, (N / 2) * gold_residue.slot_bytes);
		defer allocator.free(tw_fwd);
		const tw_inv = try allocator.alloc(u8, (N / 2) * gold_residue.slot_bytes);
		defer allocator.free(tw_inv);
		const sc = try allocator.alloc(u8, (N) * gold_residue.slot_bytes);
		defer allocator.free(sc);

		const got = goldMulMagnitudesWithScratch(a, b, out, pa, pb, tw_fwd, tw_inv, sc);

		// Trim ref to canonical length.
		var ref_len: usize = ref.len;
		while (ref_len > 0 and ref[ref_len - 1] == 0) ref_len -= 1;

		try testing.expectEqual(ref_len, got);
		try testing.expectEqualSlices(u8, ref[0..ref_len], out[0..got]);
	}
}

test "scoped field scalar and SIMD arithmetic matches u128 modular oracle" {
	const cases = [_]u64{ 0, 1, 2, 127, 128, P / 2, P / 2 + 1, P - 2, P - 1 };
	inline for (.{ SmallResidueMode.shifted_boundary, SmallResidueMode.shifted_arithmetic }) |mode| {
		const Scoped = SmallField(mode);
		var rng = std.Random.DefaultPrng.init(0x5c0bed);
		for (0..1000 + cases.len * cases.len) |i| {
			const a = if (i < cases.len * cases.len) cases[i / cases.len] else rng.random().uintLessThan(u64, P);
			const b = if (i < cases.len * cases.len) cases[i % cases.len] else rng.random().uintLessThan(u64, P);
			const x = Scoped.fromReduced(a);
			const y = Scoped.fromReduced(b);
			try testing.expectEqual(@as(u64, @intCast((@as(u128, a) + b) % P)), Scoped.toReduced(Scoped.add(x, y)));
			try testing.expectEqual(@as(u64, @intCast((@as(u128, a) + P - b) % P)), Scoped.toReduced(Scoped.sub(x, y)));
			try testing.expectEqual(@as(u64, @intCast((@as(u128, a) * b) % P)), Scoped.toReduced(Scoped.mul(x, y)));
			const vx: @Vector(2, u64) = .{ x, y };
			const vy: @Vector(2, u64) = .{ y, x };
			const sums = Scoped.add2(vx, vy);
			const diffs = Scoped.sub2(vx, vy);
			const products = Scoped.mul2(vx, vy);
			try testing.expectEqual(Scoped.add(x, y), sums[0]);
			try testing.expectEqual(Scoped.add(y, x), sums[1]);
			try testing.expectEqual(Scoped.sub(x, y), diffs[0]);
			try testing.expectEqual(Scoped.sub(y, x), diffs[1]);
			try testing.expectEqual(Scoped.mul(x, y), products[0]);
			try testing.expectEqual(Scoped.mul(y, x), products[1]);
		}
	}
}

test "scoped FFT products match schoolbook and keep canonical shifted scratch" {
	const allocator = testing.allocator;
	var rng = std.Random.DefaultPrng.init(0x5348494654);
	const Mp = @import("bignum.zig").Mp;
	var expected_integer = Mp.init(allocator);
	defer expected_integer.deinit();
	var zero = Mp.init(allocator);
	defer zero.deinit();
	try zero.setI64(0);
	for ([_][2]usize{ .{ 1, 1 }, .{ 7, 3 }, .{ 128, 128 }, .{ 255, 257 }, .{ 4095, 4097 }, .{ 7000, 7000 } }) |shape| {
		const a = try allocator.alloc(u8, shape[0]);
		defer allocator.free(a);
		const b = try allocator.alloc(u8, shape[1]);
		defer allocator.free(b);
		const expected = try allocator.alloc(u8, a.len + b.len);
		defer allocator.free(expected);
		const actual = try allocator.alloc(u8, expected.len + 2);
		defer allocator.free(actual);
		var n: usize = 1;
		while (n < expected.len) n *= 2;
		const size = n * residue.slot_bytes;
		const work = try allocator.alloc(u8, 4 * size + 2);
		defer allocator.free(work);
		const pa = work[1..][0..size];
		const pb = work[1 + size ..][0..size];
		const fwd = work[1 + 2 * size ..][0 .. size / 2];
		const inv = work[1 + 5 * size / 2 ..][0 .. size / 2];
		const sc = work[1 + 3 * size ..][0..size];
		for (0..4) |pattern| {
			rng.random().bytes(a);
			rng.random().bytes(b);
			if (pattern == 1) { @memset(a, 255); @memset(b, 255); }
			if (pattern == 2) @memset(a, 0);
			if (pattern == 3) { @memset(a, 0); a[0] = 1; a[a.len - 1] = 128; }
			@import("tier3.zig").mulMagnitudes(a, b, expected);
			var expected_len = expected.len;
			while (expected_len > 0 and expected[expected_len - 1] == 0) expected_len -= 1;
			inline for (.{ SmallResidueMode.shifted_boundary, SmallResidueMode.shifted_arithmetic }) |mode| {
				@memset(work, 0xa5);
				@memset(actual, 0xa5);
				const got = mulMagnitudesScoped(mode, a, b, actual[1..][0..expected.len], pa, pb, fwd, inv, sc);
				try testing.expectEqual(expected_len, got);
				try testing.expectEqualSlices(u8, expected, actual[1..][0..expected.len]);
				try testing.expectEqual(@as(u8, 0xa5), actual[0]);
				try testing.expectEqual(@as(u8, 0xa5), actual[actual.len - 1]);
				try testing.expectEqual(@as(u8, 0xa5), work[0]);
				try testing.expectEqual(@as(u8, 0xa5), work[work.len - 1]);
				for ([_][]u8{ pa, pb, fwd, inv }) |buffer| {
					for (0..buffer.len / residue.slot_bytes) |i| {
						const encoded_value = @import("fft_residue.zig").Shifted(P).read(buffer, i);
						try expected_integer.addU64(&zero, encoded_value);
						try testing.expectEqualSlices(u8, expected_integer.bytes(), SmallField(mode).encoded(buffer, i));
					}
				}
			}
		}
	}
}

test "scoped FFT empty inputs need no scratch and leave output untouched" {
	inline for (.{ SmallResidueMode.canonical, SmallResidueMode.shifted_boundary, SmallResidueMode.shifted_arithmetic }) |mode| {
		var out = [_]u8{ 0xa5, 0xa5 };
		try testing.expectEqual(@as(usize, 0), mulMagnitudesScoped(mode, &.{}, &.{1}, &out, &.{}, &.{}, &.{}, &.{}, &.{}));
		try testing.expectEqual(@as(usize, 0), mulMagnitudesScoped(mode, &.{1}, &.{}, &out, &.{}, &.{}, &.{}, &.{}, &.{}));
		try testing.expectEqualSlices(u8, &.{ 0xa5, 0xa5 }, &out);
	}
}
