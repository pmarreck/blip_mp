// blip_mp — BLIP-native multi-precision integers.
//
// Public Zig API. Re-exports the encoding primitives and the bignum type.
// Tests live in this file and in src/encoding.zig.

const std = @import("std");

pub const encoding = @import("encoding.zig");
pub const bignum = @import("bignum.zig");
pub const tier3 = @import("tier3.zig");
pub const mul_basecase = @import("mul_basecase.zig");
pub const mul_dispatch = @import("mul_dispatch.zig");
pub const div_fast = @import("div_fast.zig");
pub const inv_fast = @import("inv_fast.zig");
pub const mont_fast = @import("mont_fast.zig");
pub const fft = @import("fft.zig");
pub const bitwise = @import("bitwise.zig");
pub const sign = @import("sign.zig");
pub const combinatorial = @import("combinatorial.zig");
pub const roots = @import("roots.zig");
pub const symbols = @import("symbols.zig");
pub const primes = @import("primes.zig");
pub const scan = @import("scan.zig");
pub const gcd = @import("gcd.zig");
pub const random_mp = @import("random_mp.zig");
pub const string_io = @import("string_io.zig");
pub const fp = @import("fp.zig");
pub const Mp = bignum.Mp;
pub const Fp = fp.Fp;

test {
	_ = @import("storage_audit.zig");
	std.testing.refAllDecls(@This());
}
