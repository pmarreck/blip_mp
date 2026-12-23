# blip_mp

[**Explore the interactive demo**](https://pmarreck.github.io/blip_mp/README.html) · Compare CPU time with GMP and try the BLIP byte calculator.

[![Mechatron Prime CI](https://img.shields.io/endpoint?url=https%3A%2F%2Fthelio-nixos.tail66c90.ts.net%2Fbadges%2Fblip_mp.json&style=for-the-badge)](https://thelio-nixos.tail66c90.ts.net/mechatron-prime/)

A pure-Zig arbitrary-precision arithmetic library built on SCS (Senior Construct Swarmlord)'s
[BLIP encoding](https://github.com/pmarreck/BLIP). Values use canonical,
variable-length signed BLIP bytes with **zero stored limb arrays**. Small values
stay inline; larger values use heap storage. GMP is used for testing and
benchmarks, with no runtime dependency in the library.

## Performance bottom line vs GMP (`cd7de1b`)

Verified 1-core `CLOCK_PROCESS_CPUTIME_ID` medians across 5 processes on Linux
x86-64 (AMD Ryzen Threadripper 3990X, Zig 0.16.0 `ReleaseFast`, GMP 6.3.0;
[full audit](docs/plan_context/resident-arithmetic.md#verified-december-23-2026-audit-cd7de1b),
[interactive charts](https://pmarreck.github.io/blip_mp/README.html)). Ratios
are `blip_mp / GMP` (lower favors `blip_mp`):

| Workload | Comparator | Result (`blip / GMP`) | Summary |
| --- | --- | --- | --- |
| Small signed `i64`-fitting arithmetic (`add`, `sub`, `mul`) | Assembly GMP | **0.51×–0.98×** | **1.69×–1.98× faster** on `add`, **1.71×–1.80×** on `mul`, **1.02×–1.27×** on `sub` (5/5 wins on all 21 groups; GMP leads `1.07×–1.34×` when products promote past `i64` into `i128`) |
| Native multiply (`16 B–16 KiB`) & `invMod` (`128–2048b`) | Portable C GMP (`--disable-assembly`) | **0.34×–0.75×** | **Up to 2.92× faster** natively at 128 B mul (`0.34×`); native div wins 16 B and `128 B–16 KiB` (`0.58×–0.94×`) |
| Short BLIP wire multiply (`8–33 B`) & div (`8–16 B`) | Assembly GMP (`__gmpz_limbs_*` copy) | **0.61×–0.98×** (mul), **0.70×–0.89×** (div) | **1.49× faster** at 16 B mul even against direct GMP limb copies (vs standard `mpz_import`/`export`, wins `8–257 B` mul at `0.25×–0.75×` and `8–64 B` div at `0.48×–0.93×`); GMP leads at `48 B+` mul / `32 B+` div with limb copies |
| 128-bit modular inverse (`invMod`) | Assembly GMP | **0.56×** (32×32 pool), **0.68×** (1,024×1 pool) | **1.80× faster** on reused pool, **1.46× faster** on fresh 1,024-pair pool (larger moduli 192–2048b are CPU/build-sensitive: `0.95×–1.06×` here, `1.04×–1.49×` on Zen 4 tuned GMP) |
| Native multi-byte multiply (`8 B–128 KiB`) & div (`8 B–16 KiB`) | Assembly GMP | **1.39×–3.37×** (mul), **1.36×–3.33×** (div) | Hand-written x86-64 assembly GMP still leads large resident arithmetic |

Build with [Nix](https://nixos.org/) and use the included `bp` calculator for
exact decimal arithmetic:

```bash
git clone https://github.com/pmarreck/blip_mp
cd blip_mp
nix build
./result/bin/bp '0.1 0.2 + 0.3 -'
# 0
```

Nix supplies the pinned Zig 0.16.0 toolchain. Run `./test` for the complete
correctness suite. `./build --debug` builds the debug package; its calculator
prints `DEBUG BUILD!` on stderr.

BLIP supplies length framing and byte-order metadata while leaving payload type
and sign representation to its consumer. This library chooses signed integer
semantics; that choice does not require a sign field in BLIP's base framing.

Project purpose and constraints: [INTENT.md](INTENT.md).

## What this experiment establishes

Arithmetic operates on byte payloads without stored integer limb arrays or
integer-array casts. Division and Montgomery scratch use magnitude bytes with
temporary register-sized reads. Every stored FFT coefficient, twiddle and
residue has its own canonical BLIP encoding. FFT slots reserve five bytes
for small-prime residues and ten for Goldilocks; unused capacity is not part of
the value.

BLIP's encoded length and an integer object's resident size are different
measurements. `Mp` is a 72-byte object in the current 64-bit build and contains
metadata and inline capacity. Compact wire encodings alone do not prove lower
resident memory than GMP.

## Measurements

Performance depends on the operation, integer size, platform and revision.
Some measured workloads beat ordinary GMP; many large operations remain slower.
The reports below retain CPU measurements, operand sizes, compiler versions,
comparison baselines and inconclusive results. Historical Apple Silicon and
Zen 4 results do not describe the current revision.

| Question | Evidence and reproduction commands |
| --- | --- |
| Where does current `blip_mp` (`cd7de1b`) beat or trail portable and assembly GMP? | [December 2026 verified audit](docs/plan_context/resident-arithmetic.md#verified-december-23-2026-audit-cd7de1b) and [sanitized summary](docs/benchmarks/resident/resident-audit-summary.json) |
| How did BLIP storage affect the original implementation? | [September migration results](RESULTS.md) and [per-run history](BENCHMARK_RESULTS.md) |
| How do current multiplication and division candidates compare with GMP? | [Matched comparisons and dispatch decisions](docs/plan_context/performance-follow-up.md) |
| Do isolated reciprocal entry points avoid small-input regressions? | [November 2 results and limitations](docs/benchmarks/storage-aware/DISPATCH_ISOLATION.md#results-and-decision) |
| Can algorithm-scoped residue lengths help FFT arithmetic? | [Scoped-residue experiment](docs/benchmarks/shifted-residues/README.md) |
| Which multiplication and allocation changes help? | [Storage-aware research](docs/benchmarks/storage-aware/RESEARCH.md) |
| Which encoded FFT layouts help? | [Storage-aware baselines](docs/benchmarks/storage-aware/README.md), [Goldilocks stages](docs/benchmarks/goldilocks/README.md) and [truncated transforms](docs/benchmarks/goldilocks/TRUNCATED.md) |
| Does specialized squaring help modular exponentiation? | [Montgomery experiment](docs/benchmarks/storage-aware/MONTGOMERY.md) |

A speedup over an earlier BLIP kernel does not establish a speedup over GMP.
Kernel timings also differ from signed public calls. Use the report's stated
scope and cohort verdicts when interpreting a result. `./bm --help` lists the
retained benchmark commands.

## `bp` — RPN exact-arithmetic calculator

`bp` is a Forth-style RPN calculator that ships in `./result/bin/bp` after `./build`. It dogfoods the C FFI — same headers any downstream Rust/Lua/Python binding would use — so every shipped fix to the FFI surface gets exercised by the calculator itself.

Values are exact finite decimals backed by arbitrary-precision `Fp` arithmetic.
Division uses `divExact` and errors when the quotient has no terminating decimal
expansion, such as `22 / 7`.

```bash
# Three ergonomic input forms — pick whichever's least painful:
bp 35 factorial 24 factorial '*'      # separate args (escape * for shell)
bp '35 factorial 24 factorial *'      # ONE quoted arg (no escaping needed)
echo '35 factorial 24 factorial *' | bp   # stdin pipe

# Headline IEEE754 disruption demos:
bp 0.1 0.2 +                          # → "0.3"  (the disruption)
bp '0.1 0.2 + 0.3 -'                  # → "0"    (the proof)
bp 1 4 /                              # → "0.25" (terminates exactly)
bp 22 7 /                             # → ERROR: non-terminating expansion
bp 100 fib                            # → 354224848179261915075
bp '50 25 binomial'                   # → 126410606437752
bp 48 18 gcd                          # → 6

# Forth-style ":" definitions — Phase 2 (threaded code, classical semantics):
bp ': square dup * ; 5 square'        # → 25
bp ': tau 6.28 ; tau 2 *'             # → 12.56

# Heredoc form (multi-line):
bp <<'EOF'
: square dup * ;
: cube dup square * ;
3 cube
EOF
# → 27

# Re-defining a builtin shadows it for FUTURE lookups but doesn't
# retroactively rebind earlier compiled bodies (classic Forth):
bp ': real-fact ! ;
    : ! drop 999 ;
    5 real-fact'                      # → still 120
```

**Operators** (`bp --help` for full list with stack-effect comments):
`+ - * / % ^ neg abs dup drop swap factorial ! fibonacci fib binomial isqrt sqrt gcd lcm`

**Definitions**: `:` enters compile mode and consumes the next token as the new word's name. `;` is "immediate" — it executes even in compile mode and finalizes the definition. The body is a list of *resolved* instruction pointers (builtin / user-word / literal-Fp), not text — so re-defining a builtin shadows it for *future* lookups but does NOT retroactively rebind any earlier compiled body. Classic Forth threaded code.

## Use as a library

In your own Zig code:

```zig
const std = @import("std");
const blip_mp = @import("blip_mp");
const Mp = blip_mp.Mp;

pub fn main() !void {
    const allocator = std.heap.c_allocator;

    var a = Mp.init(allocator);
    defer a.deinit();
    var b = Mp.init(allocator);
    defer b.deinit();
    var r = Mp.init(allocator);
    defer r.deinit();

    try a.setI64(123_456_789);
    try b.setI64(987_654_321);
    try r.mul(&a, &b);

    // r.bytes() is the canonical signed-BLIP encoding — also the wire form.
    // No mpz_export round-trip needed.
    std.debug.print("Product encoded as {d} bytes\n", .{r.bytes().len});

    const value = try r.getI64(); // works because product fits in i64
    std.debug.print("Value: {d}\n", .{value});
}
```

---

## Architecture

The Zig core handles in-memory arithmetic. The C FFI and `bp` calculator are
consumers. Inline values use native scalar arithmetic; large add/sub operations
read chunks directly from the payload. Multiplication includes schoolbook,
Karatsuba, Toom-3 and three NTT backends. Division and modular exponentiation
also keep scratch in byte buffers. FFT arithmetic decodes BLIP residues into
registers and encodes every stored result.

The single-prime and CRT FFT thresholds currently exclude their entire supported
ranges. Goldilocks remains reachable at sufficiently large equal-length inputs.
Backend-specific correctness tests run independently of production dispatch.
See [CODE_MINIMAP.md](CODE_MINIMAP.md) for source locations.

## Scope and next experiments

The library includes exact binary/decimal fixed-point arithmetic, but does not
provide full GMP API compatibility, unrestricted rationals or MPFR semantics.
Portable behavior is intended across macOS ARM64, Linux ARM64/x86_64 and Windows
ARM64/x86_64. The current migration was executed and measured on Linux x86_64;
historical runs do not establish current cross-platform verification.

The core currently needs libc for cached division scratch even when a caller
supplies another allocator. The browser demo compiles only the byte kernels for
addition, subtraction and multiplication. Full freestanding Wasm and
32-bit builds are outside the
current target set; the [porting findings](docs/plan_context/freestanding-wasm.md)
record the allocator and width barriers.

[Optimization research](docs/OPTIMIZATION_RESEARCH.md) compares the current
algorithm set with GMP and examines SIMD, recursive Toom, asymmetric products,
truncated Montgomery work and BLIP-aware FFT layouts. Candidate experiments are
marked as untested. Execution status lives in [PLAN.md](PLAN.md).

## License

[MIT](LICENSE).

---

## Acknowledgments

- The [BLIP encoding spec](https://github.com/pmarreck/BLIP) by SCS.
- GMP team for the reference implementation we cross-validate against.
- Marco Bodrato and Alberto Zanoni for the Toom-3 interpolation formulas.

---

*See [SPEC.md](SPEC.md) for the original design hypothesis, [RESULTS.md](RESULTS.md) for the comprehensive technical writeup, [BENCHMARK_RESULTS.md](BENCHMARK_RESULTS.md) for per-run history, [PLAN.md](PLAN.md) for the milestone checklist, and [CODE_MINIMAP.md](CODE_MINIMAP.md) for the per-file index.*

## Build the interactive demo

Run `nix build .#pages -o result-pages` and open `result-pages/README.html`.
The page embeds the optimized Elm app, the Zig WebAssembly kernels and data
from the checked-in CPU benchmarks. Both Pages entry points use the same HTML.
The calculator accepts signed integers of up to 300 decimal digits per operand.

GitHub Pages serves `docs/` on `yolo`. To refresh it on Linux x86-64, run
`cp -R --no-preserve=mode result-pages/. docs/`
after building. Run `./test` before committing. Linux checks use pinned
Chromium and Playwright to exercise the optimized page in a browser.
