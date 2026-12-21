# Freestanding Wasm: compile findings

The supported scope in [INTENT.md](../../INTENT.md) remains native 64-bit
platforms. Freestanding Wasm is an exploratory consumer request from `llvm_pi`,
not an implemented or qualified target.

Hulk reproduced the consumer's compile probe on December 20, 2026 against
`1dcd4f50189c75e37823b27390fd253e3a3ba83d` with Zig 0.16.0. The probe imports
the Zig core directly, supplies a `FixedBufferAllocator`, and exports calls to
`Mp.mul`, `Mp.div` and `roots.isqrt`. It does not use the C API.

| Target | Compiler finding at that revision |
| --- | --- |
| `wasm64-freestanding` | `VnScratch.ensureCapacity` in `src/tier3.zig:311` references `std.heap.c_allocator`; Zig rejects the missing libc dependency. |
| `wasm32-freestanding` | The same libc dependency, plus `u6` shift counts applied to `usize` in `src/bignum.zig:3239` and `src/tier3.zig:378`, and the unrepresentable `usize` constant `1 << 32` in `src/fft.zig:2751`. |

The expanded wasm64 reference trace reaches the C allocator through
`roots.isqrt`, public division, `divModSignedLarge` and `divModKnuthU64`.
The normalized-divisor scratch cache allocates and frees independently of the
allocator supplied to `Mp.init`. Supplying a fixed-buffer allocator therefore
does not make all arithmetic independent of libc.

These are compile findings. No Wasm arithmetic executed, and the probe does
not establish a native correctness regression, allocator-failure behavior,
runtime cost or complete enumeration of porting work. This project reviewed
the logs and matching source; it did not rerun the probe or change targets.
The original probe and compiler logs are retained privately with the intake
evidence rather than embedding machine paths in this document.

## Conditions for a port

Promote the PLAN idea when a consumer needs this backend and the project selects
the Wasm target and allocator contract. First decide how the divisor cache
obtains its allocator, releases owned memory and reports allocation failure.
That decision affects native callers too. Then remove the word-width
assumptions with checked length handling and an explicit transform-size limit.

Verification would need isolated compile probes, executed arithmetic compared
with independent results, caller-allocator and allocation-failure checks,
boundary lengths and the existing native suite. A successful compile alone
would not qualify a target. This work does not call for changing BLIP's wire
format, adding stored limbs or upgrading Zig.
