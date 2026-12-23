# Documentation and format review

Reviewed December 21, 2026 from revision `1dcd4f5`. GitHub reported one star
and no published documentation homepage. Existing consumers therefore remain
part of the compatibility contract.

## Repository documentation

The README opening identifies the library, its representation and the absence
of a GMP runtime dependency. The revision adds a copyable Nix build and exact
decimal example, replaces the repeated benchmark narrative with links to its
source reports, and describes `Fp` as finite decimals rather than unrestricted
rationals. The platform section links the freestanding compile findings.

Existing reports and plans retain Markdown and their existing anchors. They
are maintained references with links from other documents. No bulk HTML
conversion, duplicate report, new frontend or hosting change is needed for this
bounded review. The README's evidence table is readable without JavaScript.
HTML conversion and terminal rendering checks do not apply to this change.

## GitHub About

Reviewed independently through the repository API. The published description
still advertises Apple Silicon speed ratios and an older test count. Those
claims should not be read as results for the current revision. Remote metadata
was left unchanged within this repository-only review.

Proposed replacement when metadata editing is in scope:

> Exact arbitrary-precision arithmetic in Zig with BLIP bytes as storage and
> wire form, a C API, and the bp decimal calculator. GMP-checked benchmarks
> document gains and limits by operation and integer size.

## Data formats

- The library's BLIP bytes and C API remain existing consumer contracts.
  This review changes neither their interpretation nor their output.
- `bp` has no persistent preferences or session-state files to split. Adding
  configuration files or a PB JSON codec would add an unused interface.
- `profiling/profiling*.json` implements the shared engine's versioned
  `performance-project/v1` contract. Probes serialize ordinary JSON snapshots
  with `performance-measurement/v1`. Preserve those external formats.
- Committed `.json` result summaries are snapshots. `.jsonl` summaries already
  store one JSON record per line. Historical text and TSV evidence remains
  readable at its original paths.
- `.dirtree-state` is a third-party annotation format. It remains unchanged.
- There is no PB-aware consumer requirement. Plain JSON remains the format;
  no input migration, output version change or rollback procedure is needed.

Future incompatible changes need explicit versions or opt-in entry points,
legacy fixtures and output compatibility checks. A new preference or state
file would need its own portability and secrecy review before introduction.
