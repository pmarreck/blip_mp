# Resident arithmetic and BLIP interchange

Paused December 21, 2026 at the owner's request to wrap up nonessential work.
Resume only when that hold is lifted.

## Verified and published

Commit `111b76e` corrected the [demo chart](https://pmarreck.github.io/blip_mp/README.html#benchmarks/public/0).
The old flat GMP line was a normalized denominator. The chart now plots
both measured CPU times against actual byte sizes on logarithmic axes.
It shows selected-process means and separately labels the median of paired
ratios across processes. The two statistics need not divide out exactly.
The deployed HTML matched the build, and the public browser checks passed.

- [October division](performance-follow-up.md#gmp-refresh-after-bounded-quotient-selection)
  used twice-width positive dividends. For 8-byte divisors the selected
  process took 67.56 ns for blip_mp and 31.89 ns for GMP. For 16,384-byte
  divisors the figures were 6.27 ms and 567.71 µs. Paired ratios were
  2.17× and 11.17×. Both inputs were resident and verification was timed.
  Public division still uses Knuth at the larger sizes shown, below the
  99,999-byte recursive threshold.
- [Holding BLIP storage fixed](performance-follow-up.md#selected-signed-division-results),
  selected Burnikel–Ziegler division at 16,384 divisor bytes used about
  52% less CPU than the public path with a twice-width dividend and 26%
  more with a dividend eight bytes longer than the divisor. These are
  comparisons between two signed BLIP paths.
- [October multiplication](performance-follow-up.md#goldilocks-crossover-results)
  forced a Goldilocks FFT, including below its production threshold.
  At 16,384 bytes it took 6.41× GMP's CPU time. Forced Toom-3 took 4.18×.
  This test excluded GMP import and included export and output checks.
  It cannot isolate the cost of BLIP encoding or predict every public call.
- [Short-divisor results](performance-follow-up.md#variable-small-divisor-results)
  include a 0.67× paired ratio for an 8-byte dividend and a one-byte divisor.
  This is an unsigned kernel comparison. These historical results establish
  neither constant-time GMP nor a general speed advantage for either format.

## Work in progress

Commit `92b2e80` added the [resident probe](../../tests/benchmark/resident.zig),
[C caller](../../tests/benchmark/resident_gmp.c), [configuration](../../profiling-resident.json)
and checks. Full local tests and all-system flake evaluation passed.
No production arithmetic changed. The campaign stopped during multiplication
before the engine wrote its report. There are no new timing results to cite.

The probe measures public division with remainder and multiplication using
identical nonnegative input pairs. Resident CPU timers run inside Zig for
blip_mp and inside C for GMP. A separate Zig loop calls GMP on the same
resident objects. Differences include loop and compiler effects, so do not
subtract a universal ABI penalty. Conversion-only batches load two BLIP
inputs and expose precomputed results as BLIP. Round-trip batches include
the arithmetic. blip_mp borrows result bytes. GMP imports magnitudes, exports
results and restores canonical positive BLIP. Each batch reuses storage,
poisons outputs beforehand and verifies the final full output per fixture
after timing. Internal representation work remains part of each public API.

## Resume procedure

Use a clean checkout and a writable history directory outside the repository.
Keep the source tree unchanged throughout the run, including this plan.
The engine writes records after its final source check. Use a fresh run ID.

```bash
history_dir="$HOME/.local/state/performance-history"
mkdir -p "$history_dir"
run="blip-resident-$(date -u +%Y%m%dT%H%M%SZ)"
./bm --verified-resident --history-url "file://$history_dir" --seed 1 \
  --run-id "$run" > "$history_dir/$run.json"
```

Inspect all four verdicts, both affinity cohorts, component variability,
correctness and source digests. Status 3 can mean unbaselined or inconclusive.
Do not approve a baseline automatically. Compare CPU time only. Preserve
native, conversion-only and round-trip figures separately. Publish a sanitized
summary with provenance after review. The draft chart modes and summary
generator have no verified data yet. Preserve existing chart links, test
mode switches and verify both published lines against the underlying records.

## Follow-up hypothesis

The [fixture generator](../../tests/benchmark/division_competitors.zig) sets
the first magnitude's top bit and cycles the second through eight positions.
Seven of eight positions therefore give equal magnitude widths but signed
payload lengths differing by one zero sign byte. At large widths,
[the dispatcher](../../src/tier3.zig) checks exact payload-length equality for
Karatsuba, Toom-3 and FFT. Blocked multiplication requires at least 2:1.
This can leave schoolbook multiplication as the fallback. Code inspection
establishes the branch condition. Its CPU contribution remains unmeasured.
Compare equal and unequal sign-padding cases at fixed magnitude widths
before attributing the gap to storage or changing dispatch.
