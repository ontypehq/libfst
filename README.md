# libfst

Zig implementation of Weighted Finite State Transducers, semantically aligned
with [OpenFst](https://www.openfst.org/)/[Pynini](https://www.openfst.org/twiki/bin/view/GRM/Pynini).
Clean v2 Binary SoA CSR format, derived runtime `TransduceIndex`, and lock-free C ABI (`FST_ABI_VERSION == 2`).

## Quick Start (Zig)

```zig
const libfst = @import("libfst");
const W = libfst.TropicalWeight;
const MutableFst = libfst.MutableFst(W);
const Fst = libfst.Fst(W);
const TransduceIndex = libfst.TransduceIndex(W);
const TransduceScratch = libfst.TransduceScratch(W);
const A = libfst.Arc(W);

var mfst = MutableFst.init(allocator);
defer mfst.deinit();

const s0 = try mfst.addState();
const s1 = try mfst.addState();
mfst.setStart(s0);
mfst.setFinal(s1, W.one);
try mfst.addArc(s0, A.init('a' + 1, 'b' + 1, W.one, s1));

// Freeze into v2 SoA CSR and build runtime transduction index
var frozen = try Fst.fromMutable(allocator, &mfst);
defer frozen.deinit();
var index = try TransduceIndex.build(allocator, &frozen);
defer index.deinit();

var scratch = TransduceScratch.init(allocator);
defer scratch.deinit();
var out_buf: [64]u8 = undefined;
var req_len: usize = 0;
const res = try libfst.transduce.transduceIntoBuffer(W, &frozen, &index, "a", &out_buf, &req_len, &scratch);
// out_buf[0..res.len] == "b"
```

## Quick Start (C)

```c
#include <fst.h>

_Static_assert(FST_ABI_VERSION == 2, "ABI mismatch");

FstMutable* m = fst_mutable_new();
uint32_t s0 = 0, s1 = 0;
fst_mutable_add_state(m, &s0);
fst_mutable_add_state(m, &s1);
fst_mutable_set_start(m, s0);
fst_mutable_set_final(m, s1, 0.0);
fst_mutable_add_arc(m, s0, 'a' + 1, 'b' + 1, 0.0, s1);

Fst* frozen = NULL;
fst_freeze(m, &frozen);
fst_mutable_free(m);

FstScratch* scratch = fst_scratch_new();
uint8_t out[64];
size_t out_len = 0;
FstStatus st = fst_transduce(frozen, (const uint8_t*)"a", 1, out, sizeof(out), &out_len, scratch);

fst_scratch_free(scratch);
fst_free(frozen);
```

## Operations

| Operation | Description |
|-----------|-------------|
| `transduce` / `fst_transduce` | Byte-string Layered Viterbi DP on `Fst` + `TransduceIndex` with canonical tie-breaking |
| `compose` | Combine two FSTs (supports mutable or frozen RHS via CSR lookup) |
| `compose_shortest_path` | Lazy shortest path on implicit compose graph (Zig API) |
| `determinize` | Weighted subset construction on epsilon-free acceptors |
| `minimize` | Weighted Hopcroft `O(V + E log V)` partition refinement |
| `rm_epsilon` | Epsilon removal (Tarjan SCC + SPFA for Tropical, DAG / `E*` solver for Log) |
| `shortest_path` | Single best path (`O(E log V)` Dijkstra for non-negative, cycle-checked SPFA for negative weights) |
| `connect` | Trim non-accessible and non-coaccessible states in `O(V + E)` |
| `union` / `concat` | L(a) ∪ L(b), L(a) · L(b) (self-aliasing `a == b` safe) |
| `closure` | L* (star), L+ (plus), L? (optional) |
| `invert` | Swap input/output tapes |
| `project` / `erase_output` | Project to input/output tape, or set all `olabel = epsilon` |
| `difference` | L(a) - L(b), with deterministic epsilon-free unweighted RHS |
| `replace` | Recursive subroutine substitution with cycle detection |
| `cdrewrite` | Context-dependent obligatory rewrite (unit-weight grammars) |
| `reverse` | Reverse all paths |
| `optimize` | Pipeline: rmEpsilon → determinize → minimize → connect (encode/decode for transducers) |

## Concurrency & Safety Model

- **`const Fst*`**: Immutable v2 SoA CSR graph + load-time `TransduceIndex`. Zero global mutexes; safe for concurrent `fst_transduce`, `fst_compose_frozen`, and queries across threads.
- **`FstScratch*`**: Reusable DP workspace owned by the caller (not thread-safe). Passing `NULL` to `fst_transduce` allocates a temporary per-call workspace and frees it on return (no thread-local state).
- **`FstMutable*`**: Single-writer opaque pointer. Self-aliasing (`a == b`) in `fst_union` and `fst_concat` is safe.
- **Magic checks**: `Debug` and `ReleaseSafe` builds assert type magic tags on opaque pointers and poison freed wrappers (`MAGIC_FREED`).
- **Explicit errors**: All fallible C API entry points return `FstStatus` (`fst_status_str` formats any status), initialize `*out = NULL` on failure, and leave `out_buf` untouched on `FST_ERR_BUFFER_TOO_SMALL` while writing required bytes to `*out_len`.

## Build & Test

```bash
zig build                                    # static library + include/fst.h
zig build -Dlinkage=dynamic -Doptimize=ReleaseFast
zig build test                               # unit tests + C ABI tests
zig build prop                               # property-based tests
zig build fuzz                               # fuzz test harness
zig build diff                               # diff tests vs Pynini golden outputs
zig build att2lfst                           # build CLI tool at zig-out/bin/att2lfst
zig build bench                              # run benchmark scenarios
```

Verify a compiled Binary v2 asset and measure `TransduceIndex` build time:

```bash
./zig-out/bin/att2lfst --verify path/to/model.v2.libfst.fst
```

Example benchmark run:

```bash
zig build bench -Doptimize=ReleaseFast -- \
  --scenario transduce_frozen_epsilon_dense \
  --len 64 --transducer-len 2048 --branches 12 \
  --iters 40 --warmup 5 \
  --format json
```

To regenerate golden corpus for diff tests:

```bash
uv pip install pynini
python tests/gen_golden.py
zig build diff
```

## Architecture

Two-phase model:
- **`MutableFst(W)`** — build-time mutable FST, all construction/offline algorithms operate here
- **`Fst(W)`** — frozen Binary v2 Structure-of-Arrays CSR graph (`32B` header `"FST!"`, version `2`, independently 8-byte aligned sections, atomic file saves, aligned owned loads without `mmap`)
- **`TransduceIndex(W)`** — load-time derived epsilon-SCC summary, zero-weight degree-1 pure-epsilon contraction, 256-bit lookahead masks, and 256-entry hub lookup tables

Weight types: `TropicalWeight` (min/+), `LogWeight` (log-add/+) — both validated `f64` semirings (`+inf` is exact `zero`; `NaN`/`-inf` rejected).

Labels: `u32` (`0` = epsilon; byte `b` encoded as `b + 1`). `StateId`: `u32` (`maxInt` = `no_state`).

## Zig Version

**Zig 0.17.1**, pinned in `mise.toml` — uses `std.lang.LinkMode`, `builtin.target.os.tag`, `std.PriorityQueue` (`push`/`pop`), and `std.Io`.

## Rewrite Semantics Notes

- `cdrewrite` implements obligatory behavior by composing with the produced rule, then taking `shortestPath` on projected output.
- To avoid ambiguous weighted preference inversions, `cdrewrite` rejects weighted rule/context FSTs (`tau`, `lambda`, `rho` must be unit-weight).

## WeTextProcessing Conversion

`fst_load` loads native Binary v2 files (`v1` binaries return `FST_ERR_UNSUPPORTED_VERSION`). Convert OpenFst assets via AT&T text offline:

```bash
fstprint zh_itn_tagger.fst > /tmp/zh_itn_tagger.att
zig build att2lfst -Doptimize=ReleaseFast
./zig-out/bin/att2lfst --input /tmp/zh_itn_tagger.att --output zh_itn_tagger.libfst.fst
./zig-out/bin/att2lfst --verify zh_itn_tagger.libfst.fst
```

Or use `tools/convert_wetext_fst.sh` / `tools/convert_wetext_dir.py`.

## License

MIT
