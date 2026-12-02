# libfst

Finite State Transducer library in Zig, inspired by
[OpenFST](https://www.openfst.org/) and
[WeTextProcessing](https://github.com/wenet-e2e/WeTextProcessing).

## Skills First

- This repository is configured with `$zig` and `$zigdoc`.
- For Zig syntax, standard-library APIs, build-system details, migration
  questions, or code-review checks, load the relevant skill instead of copying
  guidance into this file.
- Use `zigdoc` for exact signatures before changing Zig std APIs. Zig changes
  too fast for memory-based edits to be acceptable.
- Keep this file limited to libfst-specific architecture, commands, and known
  project constraints.

## Build & Test

```bash
zig build              # build static library, C header, tools, benchmark
zig build test         # unit tests + C ABI v2 tests
zig build prop         # property tests
zig build fuzz         # fuzz harness
zig build diff         # differential tests vs corpus
zig build att2lfst     # build converter/verifier at zig-out/bin/att2lfst
zig build bench        # run benchmark
```

## Project Map

```text
src/
  weight.zig            # TropicalWeight, LogWeight (strict +inf zero, isValid/timesChecked)
  arc.zig               # Arc(W), Label, StateId
  sym.zig               # SymbolTable
  mutable-fst.zig       # build-time mutable graph
  fst.zig               # frozen Binary v2 SoA CSR graph
  transduce-index.zig   # load-time epsilon-SCC, lookahead masks, hub 256-LUT index
  transduce.zig         # Layered Viterbi DP byte transduction + TransduceScratch
  string.zig            # compileString / compileStringTransducer / printString / printOutputString
  char-class.zig        # byte and UTF-8 character classes
  c-api.zig             # C ABI v2 (opaque pointers, FstStatus, fst_transduce, fst_abi_version=2)
  lib.zig               # pure Zig module root
  io/
    text.zig            # OpenFst AT&T text format
    binary.zig          # Binary v2 atomic writeBinary & aligned readBinary (no mmap)
  ops/
    compose.zig
    compose-shortest-path.zig
    connect.zig
    determinize.zig
    minimize.zig
    rm-epsilon.zig
    shortest-path.zig
    union.zig
    concat.zig
    closure.zig
    invert.zig
    project.zig
    difference.zig
    replace.zig
    reverse.zig
    rewrite.zig
    optimize.zig
  tools/
    att2lfst.zig        # --input/--output converter and --verify validator
include/
  fst.h                 # FST_ABI_VERSION 2 header
tests/
  prop/
  fuzz/
  diff/
  corpus/
```

## Architecture Rules

- Keep the core algorithms pure with explicit allocator/data inputs. File I/O,
  process spawning, environment reads, and clocks belong at the edge.
- Validate external data at the boundary (payload, semiring weights, bounds)
  before running algorithms.
- Prefer small transformation functions over long flows that mix parsing,
  mutation, and algorithmic decisions.
- Make expected failures explicit in return errors. Do not silently coerce an
  unsupported operation (e.g., epsilon inputs to `determinize`, invalid
  weights, cycles in `printString`) into a partial result.

## Memory & Thread Safety

- Operations use an arena for temporaries and return results allocated by the
  caller's allocator.
- `MutableFst` / `FstMutable*` is single-writer. Self-aliasing (`a == b`) in
  `union` / `concat` is safe.
- `Fst` / `const Fst*` is immutable Binary v2 SoA CSR paired with load-time
  `TransduceIndex`, fully reentrant and lock-free for concurrent reads and
  `fst_transduce`.
- `FstScratch*` is caller-owned DP scratch (not thread-safe across threads).
  Passing `NULL` to `fst_transduce` uses a temporary per-call workspace freed
  before return (no thread-local cache).
- Binary I/O uses `createFileAtomic` + `replace` on write and aligned owned
  reads on load (no `mmap`).

## Conventions

- File names are `kebab-case`.
- Test blocks stay near the code they cover unless they need a separate corpus.
- Comments should explain non-obvious trade-offs or invariants, not restate the
  line of code.
- If a workaround or unsupported case remains, add it to `.agents/backlog.md`
  with a short note before finishing the change.
