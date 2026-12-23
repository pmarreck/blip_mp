# Resident arithmetic and BLIP interchange

Owner resumed optimization and verification on December 22–23, 2026.

## Verified December 2026 results (`de80dec` vs `b10c691` baseline)

Clean verified runs (`./bm --verified-resident --seed 1`, `CLOCK_PROCESS_CPUTIME_ID`, Linux x86-64, Zig 0.16.0 `ReleaseFast`, GMP 6.3.0) completed across all four affinity cohorts (`resident_mul_1core`, `resident_mul_12core`, `resident_div_1core`, `resident_div_12core`). All four cohorts at `de80dec` passed every quality gate (`UNBASELINED`, zero `INCONCLUSIVE`). The sanitized public summary lives in [resident-summary.json](../benchmarks/resident/resident-summary.json).

### Optimizations landed between `b10c691` and `de80dec`

- `e00ae22`: Trimmed trailing `0x00` positive sign-padding bytes before multiplication dispatch and replaced unequal-width schoolbook fallbacks with padded/blocked Karatsuba and Toom-3 ([mul_dispatch.zig](../../src/mul_dispatch.zig)), plus `u64`/`u128` and small-stack fast paths.
- `95c2c3b`: Replaced software `__udivti3` calls with Moller-Granlund reciprocal division ([div_fast.zig](../../src/div_fast.zig)), removed dead `setb` stack spills in `divModKnuthU64`, added `u128` fast path, and wired guarded Burnikel-Ziegler with pre-arena gap checks into public `Mp.divMod`.
- `c8efb46`: Added 4-row sliding-window `addmul_4` multiplication and unaligned core+tail kernels ([mul_basecase.zig](../../src/mul_basecase.zig)), branchless `ShiftedGold` 24-bit Goldilocks FFT with cached twiddles ([fft_residue.zig](../../src/fft_residue.zig), [fft.zig](../../src/fft.zig)), and widened carry chains.
- `6c2e68d`: Added byte-buffer Lehmer `invMod` (124-bit window, `u64` 2x2 matrix, division-free `q=1,2,3`, Jebelean test, register-resident `u128` fast path in [inv_fast.zig](../../src/inv_fast.zig)), 4-row Montgomery REDC, 4-row symmetric squaring, and fast `R^2 mod m` ([mont_fast.zig](../../src/mont_fast.zig)), plus widened `addPayloads`/`subPayloads` carry chains.
- `de80dec`: Added register-resident Moller-Granlund `invert3by2`/`div3by2`/`divModU256` ([div_fast.zig](../../src/div_fast.zig)) and 4-wide `@Vector(4, u64)` AVX2 Goldilocks FFT butterflies with folded `N^-1` scaling and a 48 KB crossover ([fft.zig](../../src/fft.zig), [mul_dispatch.zig](../../src/mul_dispatch.zig)).

### Verified 1-core summary at `de80dec` (all cohorts `UNBASELINED`)

Native resident, transfer-only, and BLIP round-trip (`wire`) timings are kept separate:

#### Public multiplication (`resident_mul_1core`, equal-width positive inputs)

| Operand | `blip_native` | `gmp_native` | Native ratio | `blip_wire` | `gmp_wire` | Wire ratio | `blip_transfer` | `gmp_transfer` |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 8 B | 14.18 ns | 7.44 ns | **1.93×** | 27.99 ns | 61.81 ns | **0.45×** | 12.69 ns | 62.66 ns |
| 16 B | 15.20 ns | 8.54 ns | **1.78×** | 28.46 ns | 80.91 ns | **0.35×** | 12.31 ns | 74.16 ns |
| 32 B | 35.94 ns | 18.09 ns | **1.98×** | 49.21 ns | 125.90 ns | **0.39×** | 13.78 ns | 109.76 ns |
| 64 B | 78.85 ns | 39.74 ns | **1.99×** | 89.88 ns | 201.70 ns | **0.44×** | 14.27 ns | 164.08 ns |
| 128 B | 203.81 ns | 144.26 ns | **1.42×** | 222.53 ns | 438.30 ns | **0.51×** | 14.48 ns | 296.05 ns |
| 256 B | 719.79 ns | 463.01 ns | **1.56×** | 738.12 ns | 984.42 ns | **0.75×** | 14.70 ns | 523.79 ns |
| 512 B | 2.52 µs | 1.45 µs | **1.74×** | 2.56 µs | 2.42 µs | **1.06×** | 15.86 ns | 967.07 ns |
| 1,024 B | 7.47 µs | 4.08 µs | **1.83×** | 7.48 µs | 6.03 µs | **1.25×** | 17.61 ns | 1.94 µs |
| 2,048 B | 26.48 µs | 12.10 µs | **2.19×** | 26.59 µs | 15.84 µs | **1.68×** | 19.65 ns | 3.74 µs |
| 4,096 B | 74.84 µs | 33.97 µs | **2.19×** | 74.93 µs | 41.32 µs | **1.81×** | 24.33 ns | 7.40 µs |
| 8,192 B | 213.03 µs | 84.15 µs | **2.53×** | 213.46 µs | 99.04 µs | **2.16×** | 34.48 ns | 14.87 µs |
| 16,384 B | 621.94 µs | 260.21 µs | **2.39×** | 623.30 µs | 289.65 µs | **2.15×** | 51.09 ns | 29.46 µs |
| 32,768 B | 1.69 ms | 562.19 µs | **3.01×** | 1.69 ms | 622.89 µs | **2.71×** | 84.56 ns | 60.41 µs |
| 65,536 B | 4.07 ms | 1.29 ms | **3.14×** | 4.07 ms | 1.42 ms | **2.87×** | 155.14 ns | 122.40 µs |
| 131,072 B | 9.11 ms | 2.65 ms | **3.44×** | 9.34 ms | 2.88 ms | **3.17×** | 293.08 ns | 247.34 µs |

Compared to the `b10c691` verified 12-core baseline (`256.55 ms` / `90.78×` at 131,072 B), `de80dec` is **2.17×–26.18× faster** on 12-core (and **29.00× faster** at 131,072 B on 1-core), and BLIP wire multiplication now beats GMP across **8 B–256 B** (`0.35×–0.75×`).

#### Public division with remainder (`resident_div_1core`, twice-width positive dividends)

| Divisor | `blip_native` | `gmp_native` | Native ratio | `blip_wire` | `gmp_wire` | Wire ratio |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 8 B | 44.40 ns | 21.34 ns | **2.11×** | 56.76 ns | 118.77 ns | **0.48×** |
| 16 B | 56.40 ns | 35.54 ns | **1.59×** | 80.26 ns | 165.51 ns | **0.48×** |
| 32 B | 187.46 ns | 82.92 ns | **2.26×** | 215.79 ns | 263.46 ns | **0.82×** |
| 64 B | 353.99 ns | 139.61 ns | **2.53×** | 382.60 ns | 405.06 ns | **0.94×** |
| 128 B | 719.03 ns | 304.60 ns | **2.36×** | 757.53 ns | 737.60 ns | **1.03×** |
| 256 B | 1.77 µs | 900.99 ns | **1.97×** | 1.80 µs | 1.70 µs | **1.05×** |
| 512 B | 5.28 µs | 2.73 µs | **1.93×** | 5.30 µs | 4.22 µs | **1.25×** |
| 1,024 B | 17.76 µs | 8.47 µs | **2.10×** | 17.82 µs | 11.27 µs | **1.59×** |
| 2,048 B | 65.23 µs | 25.30 µs | **2.58×** | 65.34 µs | 30.82 µs | **2.12×** |
| 4,096 B | 250.02 µs | 74.89 µs | **3.34×** | 250.15 µs | 85.76 µs | **2.91×** |
| 8,192 B | 680.06 µs | 220.03 µs | **3.09×** | 679.44 µs | 242.42 µs | **2.80×** |
| 16,384 B | 1.78 ms | 554.23 µs | **3.22×** | 1.78 ms | 601.42 µs | **2.97×** |

Compared to the `b10c691` verified 12-core baseline (`7.02 ms` / `10.65×` at 16,384 B), `de80dec` is **1.59×–3.95× faster**, and BLIP wire division beats GMP across **8 B–64 B** (`0.48×–0.94×`) and ties at **128 B** (`1.03×`).

#### Verified 1-core `invMod` vs GMP-asm and portable C GMP (`--disable-assembly`) at `bfc3082`

Sanitized summary: [resident-wins-summary.json](../benchmarks/resident/resident-wins-summary.json) (all four cohorts `UNBASELINED`, `CLOCK_PROCESS_CPUTIME_ID`):

- **`resident_inv_1core` (`invMod` vs hand-written x86-64 assembly GMP)**: 16 B (128-bit) **320.08 ns vs 562.04 ns (`0.57×` native, `0.48×` wire)**; 24 B (192-bit) **`0.98×` native / `0.80×` wire**; beats GMP-asm on BLIP wire through **96 B (768-bit: `0.48×–0.98×`)**; stays within **`1.03×–1.09×` natively (`1.02×–1.04×` wire)** through 256 B (2048-bit).
- **`resident_mul_noasm_1core` (multiply vs portable C GMP `--disable-assembly`)**: **`0.34×–0.69×` natively** across 16 B–16,384 B (up to **2.94× faster** natively at 128 B: `251.47 ns vs 659.38 ns`), **`0.25×–0.65×` on BLIP wire** across 8 B–16,384 B (up to **4.0× faster**), and `0.98×–1.10×` at 32 KB–128 KB.
- **`resident_div_noasm_1core` (division vs portable C GMP `--disable-assembly`)**: **`0.58×–0.95×` natively** across 16 B and 128 B–16,384 B, and **`0.47×–0.91×` on BLIP wire across every tested size (8 B–16,384 B)**.
- **`resident_inv_noasm_1core` (`invMod` vs portable C GMP `--disable-assembly`)**: **`0.44×–0.75×` natively** and **`0.42×–0.72×` on BLIP wire** across every tested size (128-bit to 2048-bit).

## Verified December 23, 2026 audit (`cd7de1b`)

Following an independent review of `2696ee17`, commits `aeda05d` and `cd7de1b` fixed the non-multiple-of-8 multiplication cliff (`loadMagU128FromPay` overlapping 8-byte loads, stack zero-padding in `smallStackTier3Mul`, and word-granular `addMulScalarBytes` in [mul_basecase.zig](../../src/mul_basecase.zig)), added a side-by-side GMP public limb-copy adapter (`__gmpz_limbs_write`/`__gmpz_limbs_finish`/`__gmpz_limbs_read`, verified across 4,101 equivalence cases), added off-grid widths and a 1,024-pair single-use `inv_fresh` pool to [resident.zig](../../tests/benchmark/resident.zig), and added a checked small signed `i64` + promoted `i128` probe in [small_signed.zig](../../tests/benchmark/small_signed.zig).

All 14 single-core `CLOCK_PROCESS_CPUTIME_ID` cohorts were re-measured on Linux x86-64 (AMD Ryzen Threadripper 3990X, Zig 0.16.0 `ReleaseFast`, GMP 6.3.0) at exact commit `cd7de1b`. Sanitized summary: [resident-audit-summary.json](../benchmarks/resident/resident-audit-summary.json). Ratios below 1.0 favor `blip_mp`; process ranges report `[min..max]` across 5 independent processes, with a predeclared ±3% practical tie band (`0.97×–1.03×`).

### Small signed `i64` arithmetic vs promoted `i128` products (`cd7de1b`, assembly GMP)

Reused `Mp` vs `mpz_t` objects called via public APIs from Zig (`256` prepared pairs × `4,096` repeats across 8 alternating rounds; outputs poisoned beforehand and checked against independent `i128` arithmetic after every round). All cohorts `UNBASELINED`, 5/5 process wins on all 21 `i64`-fitting groups and 0/5 on promoted products:

| Input group | Add (`blip/gmp`) | Sub (`blip/gmp`) | Mul `i64`-fitting (`blip/gmp`) |
| --- | ---: | ---: | ---: |
| `immediate_1_127` | **0.555×** `[0.514..0.557]` | **0.976×** `[0.974..0.978]` | **0.585×** `[0.584..0.586]` |
| `l2_128_32k` | **0.592×** `[0.548..0.593]` | **0.874×** `[0.873..0.875]` | **0.557×** `[0.556..0.559]` |
| `l3_100k_8m` | **0.593×** `[0.551..0.593]` | **0.875×** `[0.873..0.876]` | **0.557×** `[0.556..0.558]` |
| `l4_10m_1b` | **0.593×** `[0.551..0.594]` | **0.876×** `[0.874..0.878]` | **0.558×** `[0.557..0.558]` |
| `signed32` | **0.508×** `[0.469..0.517]` | **0.803×** `[0.799..0.808]` | **0.557×** `[0.555..0.558]` |
| `wide63` | **0.505×** `[0.449..0.514]` | **0.785×** `[0.779..0.789]` | **0.565×** `[0.564..0.566]` |
| `edges_i64` | **0.565×** `[0.526..0.568]` | **0.927×** `[0.924..0.932]` | **0.558×** `[0.557..0.559]` |

- **Single-item pool (`1` pair × `524,288` repeats)**: `add` `0.649×–0.667×` (`1.50×–1.54×` faster); `mul` `0.471×–0.560×` (`1.79×–2.12×` faster), 5/5 process wins on every group.
- **Promoted `i64 × i64 -> i128` products (`mul_promoted`, inputs fit `i64`, product exceeds `i64`)**: `signed40` **1.072×** `[1.065..1.082]`, `signed48` **1.076×** `[1.065..1.083]`, `wide63` **1.342×** `[1.341..1.346]`, `edges_promoted` **1.156×** `[1.153..1.170]` (GMP wins 5/5 processes when the result promotes past `i64`).

### Side-by-side wire adapters and off-grid widths (`cd7de1b`, assembly GMP)

`blip_wire` returns a borrowed canonical slice of the reused `Mp` result; `gmp_wire` (`mpz_import`/`mpz_export`) and `gmp_limbs_wire` (`__gmpz_limbs_*`, little-endian 64-bit limbs, zero nails) copy into a caller-supplied output buffer.

- **Off-grid cliff fixed (`resident_mul_edge_1core`, `UNBASELINED`)**: `9–15 B` dropped to `15.3–15.8 ns` (`1.74×–1.80×` native), `23 B` dropped from `67.6 ns` (`5.27×`) to `35.7 ns` (`2.34× [2.29..2.38]`), and `31 B` dropped from `72.1 ns` (`4.06×`) to `39.2 ns` (`2.12× [2.10..2.16]`).
- **Multiply wire crossover**: vs standard `mpz_import`/`mpz_export`, `blip_wire` wins `8–257 B` (`0.249×–0.750×`). vs the fast `__gmpz_limbs_*` adapter, `blip_wire` wins every tested width from `8 B` through `33 B` (`0.614×–0.981×`, including `0.669× [0.65..0.68]` at `16 B` and `0.940× [0.93..0.96]` at `32 B`), while GMP with limb copies leads from `48 B` upward (`1.050×` at `48 B`, `1.146×` at `128 B`, `1.489×` at `256 B`).
- **Division wire crossover (`resident_div_1core`, `UNBASELINED`)**: vs `mpz_import`/`mpz_export`, `blip_wire` wins `8–64 B` (`0.484×–0.931×`) and ties at `128 B` (`1.004×`). vs `__gmpz_limbs_*`, `blip_wire` wins `8 B` (`0.704× [0.66..0.71]`) and `16 B` (`0.889× [0.88..0.90]`), while GMP leads from `32 B` upward (`1.463×–3.311×`).

### Modular inverse pool sensitivity (`cd7de1b`, assembly GMP)

| Modulus | `32 pairs × 32` native (`resident_inv_1core`) | `1,024 pairs × 1` native (`resident_inv_fresh_1core`) | `1,024 pairs × 1` limb-wire |
| ---: | ---: | ---: | ---: |
| 128-bit (`16 B`) | **0.555×** `[0.55..0.56]` (`274.4` vs `495.3 ns`) | **0.684×** `[0.68..0.69]` (`606.1` vs `888.3 ns`) | **0.672×** `[0.67..0.68]` |
| 192-bit (`24 B`) | **0.949×** `[0.94..0.96]` (`708.0` vs `747.8 ns`) | **0.918×** `[0.92..0.92]` (`1209.3` vs `1311.8 ns`) | **0.906×** `[0.90..0.91]` |
| 256-bit (`32 B`) | **1.000×** `[0.98..1.02]` (near parity) | **0.948×** `[0.94..0.95]` (`1652.7` vs `1752.9 ns`) | **0.933×** `[0.93..0.94]` |

At 128 bits, the native advantage survives across both pools (`1.80×` faster on `32×32`, `1.46×` faster on `1,024×1` on Threadripper 3990X; independent Zen 4 replication with `-march=native` tuned GMP saw `1.60×` shrink to `1.13×` while still winning 5/5 processes). Larger moduli (192–2048 bits) are sensitive to CPU and GMP build: `0.95×–1.06×` on Threadripper 3990X with nixpkgs GMP, vs `1.04×–1.49×` on Zen 4 with `-march=native` GMP.

### Portable C GMP (`--disable-assembly`, `cd7de1b`)

All three cohorts `UNBASELINED`:
- **Native multiply**: **0.343×** `[0.34..0.35]` at 128 B (`202.5` vs `592.2 ns`, **2.92× faster**); wins `16 B–16 KiB` (`0.343×–0.719×`), near parity at `64 KiB` (`0.999×`).
- **Native division**: wins `16 B` (`0.860×`) and `128 B–16 KiB` (`0.583×–0.936×`); `8 B` `1.055×`, `32–64 B` `1.287×–1.461×`.
- **Native modular inverse**: wins every width `128–2048` bits (`0.423×–0.745×`, up to `2.36×` faster at 128-bit).

**Scope limitation**: Disabling GMP assembly changes arithmetic kernels and potentially tuning tables as well as assembly usage. It establishes competitiveness against GMP's portable C kernels, not a controlled isolation of limb storage as the sole causal variable.

## Architectural finding: limbs vs BLIP byte storage

- **Storage does not need limbs.** [storage_audit.zig](../../src/storage_audit.zig) enforces zero stored limb arrays (`[]u64`, `[N]u64`, `bytesAsSlice`) across every production arithmetic module. Every integer remains a contiguous signed BLIP byte sequence.
- **CPU registers still operate on fixed machine widths.** Arithmetic loops read 8 bytes at a time via `std.mem.readInt(u64, ...)` (or 24-bit digits into 64-bit Goldilocks SIMD lanes) because CPU ALUs are fixed-width.
- **Resident size vs wire size.** `Mp` is a 72-byte struct in 64-bit builds (inline capacity plus metadata). Compact wire encodings do not by themselves prove lower resident memory usage than GMP; measure allocation and RSS separately for memory claims.
- **Where the remaining native gap vs assembly GMP comes from.** Against portable C GMP (`--disable-assembly`), `blip_mp` wins across most tested widths on `mul`, `div`, and `invMod`, though disabling assembly changes kernels and tuning rather than isolating limb storage alone. Against hand-written x86-64 assembly GMP, `blip_mp` wins small signed `i64`-fitting arithmetic (`1.02×–1.98×`), 128-bit `invMod`, and short wire round-trips (`8–33 B` even against `__gmpz_limbs_*`), while native large `mul`/`div` remain `1.39×–3.37×` slower due to hand-tuned `mulx`/`adcx`/`adox` assembly, Schönhage-Strassen FFT, and 10-byte canonical BLIP NTT slots.

## Earlier historical baselines (preserved)

- [October division](performance-follow-up.md#gmp-refresh-after-bounded-quotient-selection): 8 B `67.56 ns` vs `31.89 ns` (`2.17×`); 16,384 B `6.27 ms` vs `567.71 µs` (`11.17×`).
- [October forced Goldilocks FFT](performance-follow-up.md#goldilocks-crossover-results): 16,384 B `2.02 ms` vs `316.46 µs` (`6.41×`); 262,144 B `5.83×`.
- [Short-divisor unsigned kernel](performance-follow-up.md#variable-small-divisor-results): 8 B dividend / 1 B divisor `0.67×` (`25.38 ns` vs `30.22 ns`).
