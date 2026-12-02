#ifndef FST_H
#define FST_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* libfst v2 C ABI
 *
 * Ownership & Concurrency:
 *   - All heap objects are opaque typed pointers freed with their matching
 *     `*_free` function (`NULL` is a safe no-op).
 *   - Constructive functions initialize `*out = NULL` on error and return a
 *     non-zero `FstStatus`.
 *   - `const Fst*` (frozen graph + load-time derived `TransduceIndex`) is
 *     immutable and safe for concurrent calls across threads (including
 *     `fst_transduce`, `fst_compose_frozen`, and queries).
 *   - `FstScratch*` is NOT thread-safe; allocate one per worker thread or reuse
 *     from a pool. Passing `scratch == NULL` to `fst_transduce` uses a temporary
 *     per-call scratch buffer and frees it before returning.
 *   - `FstMutable*` is single-writer (external synchronization required if
 *     shared across threads). Self-aliasing (`a == b`) in `fst_union` and
 *     `fst_concat` is safe.
 */

#define FST_ABI_VERSION 2
#define FST_NO_STATE UINT32_MAX
#define FST_EPSILON 0

typedef struct Fst Fst;
typedef struct FstMutable FstMutable;
typedef struct FstScratch FstScratch;

typedef enum {
    FST_OK = 0,
    FST_ERR_OOM = 1,
    FST_ERR_INVALID_ARG = 2,
    FST_ERR_INVALID_STATE = 3,
    FST_ERR_IO = 4,
    FST_ERR_INVALID_FORMAT = 5,
    FST_ERR_UNSUPPORTED_VERSION = 6,
    FST_ERR_NO_PATH = 7,
    FST_ERR_BUFFER_TOO_SMALL = 8,
    FST_ERR_UNBOUNDED = 9,
    FST_ERR_NOT_LINEAR = 10,
    FST_ERR_CYCLE = 11,
    FST_ERR_LIMIT_EXCEEDED = 12,
} FstStatus;

typedef enum {
    FST_CLOSURE_STAR = 0,
    FST_CLOSURE_PLUS = 1,
    FST_CLOSURE_QUES = 2,
} FstClosureType;

typedef enum {
    FST_PROJECT_INPUT = 0,
    FST_PROJECT_OUTPUT = 1,
} FstProjectSide;

typedef struct {
    uint32_t ilabel;
    uint32_t olabel;
    double weight;
    uint32_t nextstate;
} FstArc;

/* --- ABI & Diagnostics --- */
uint32_t fst_abi_version(void);
const char* fst_status_str(FstStatus status);

/* --- MutableFst lifecycle & construction --- */
FstMutable* fst_mutable_new(void);
FstStatus fst_mutable_clone(const FstMutable* fst, FstMutable** out);
void fst_mutable_free(FstMutable* fst);

FstStatus fst_mutable_add_state(FstMutable* fst, uint32_t* out_state);
FstStatus fst_mutable_set_start(FstMutable* fst, uint32_t state);
FstStatus fst_mutable_set_final(FstMutable* fst, uint32_t state, double weight);
FstStatus fst_mutable_add_arc(FstMutable* fst,
                              uint32_t src,
                              uint32_t ilabel,
                              uint32_t olabel,
                              double weight,
                              uint32_t nextstate);

/* --- MutableFst queries --- */
uint32_t fst_mutable_start(const FstMutable* fst);
uint32_t fst_mutable_num_states(const FstMutable* fst);
size_t fst_mutable_total_arcs(const FstMutable* fst);
uint32_t fst_mutable_num_arcs(const FstMutable* fst, uint32_t state);
double fst_mutable_final_weight(const FstMutable* fst, uint32_t state);
FstStatus fst_mutable_get_arcs(const FstMutable* fst,
                               uint32_t state,
                               FstArc* buf,
                               size_t cap,
                               size_t* out_len);

/* --- Frozen Fst lifecycle, I/O & queries --- */
FstStatus fst_freeze(const FstMutable* src, Fst** out);
void fst_free(Fst* fst);

/* Loads native Binary v2 format and derives runtime TransduceIndex. */
FstStatus fst_load(const char* path, Fst** out);
/* Loads native Binary v2 format from raw bytes (copies into aligned buffer). */
FstStatus fst_from_bytes(const uint8_t* bytes, size_t len, Fst** out);
/* Atomically writes native Binary v2 format to path. */
FstStatus fst_save(const Fst* fst, const char* path);
/* Reads AT&T text format into a MutableFst. */
FstStatus fst_read_text(const char* path, FstMutable** out);

uint32_t fst_start(const Fst* fst);
uint32_t fst_num_states(const Fst* fst);
size_t fst_total_arcs(const Fst* fst);
uint32_t fst_num_arcs(const Fst* fst, uint32_t state);
double fst_final_weight(const Fst* fst, uint32_t state);
FstStatus fst_get_arcs(const Fst* fst,
                       uint32_t state,
                       FstArc* buf,
                       size_t cap,
                       size_t* out_len);

/* --- High-speed byte transduction --- */
FstScratch* fst_scratch_new(void);
void fst_scratch_free(FstScratch* scratch);

/* Transduces `input[0..input_len]` (supports `(NULL, 0)` for empty input).
 * Writes required byte count to `*out_len`. If `out_cap < *out_len`, leaves
 * `out_buf` untouched and returns `FST_ERR_BUFFER_TOO_SMALL`.
 * Output is raw UTF-8/byte sequence (no NUL terminator appended). */
FstStatus fst_transduce(const Fst* fst,
                        const uint8_t* input,
                        size_t input_len,
                        uint8_t* out_buf,
                        size_t out_cap,
                        size_t* out_len,
                        FstScratch* scratch);

/* --- In-place mutating operations --- */
FstStatus fst_union(FstMutable* a, const FstMutable* b);
FstStatus fst_concat(FstMutable* a, const FstMutable* b);
FstStatus fst_closure(FstMutable* fst, FstClosureType type);
FstStatus fst_invert(FstMutable* fst);
FstStatus fst_project(FstMutable* fst, FstProjectSide side);
FstStatus fst_erase_output(FstMutable* fst);
FstStatus fst_minimize(FstMutable* fst);

/* --- Constructive operations --- */
FstStatus fst_compose(const FstMutable* a, const FstMutable* b, FstMutable** out);
FstStatus fst_compose_frozen(const FstMutable* a, const Fst* b, FstMutable** out);
/* Acceptors only. For transducers, use fst_optimize. */
FstStatus fst_determinize(const FstMutable* fst, FstMutable** out);
FstStatus fst_rm_epsilon(const FstMutable* fst, FstMutable** out);
FstStatus fst_shortest_path(const FstMutable* fst, FstMutable** out);
FstStatus fst_connect(const FstMutable* fst, FstMutable** out);
FstStatus fst_reverse(const FstMutable* fst, FstMutable** out);
FstStatus fst_optimize(const FstMutable* fst, FstMutable** out);
/* Requires acceptors a,b where b is deterministic, epsilon-free and unweighted. */
FstStatus fst_difference(const FstMutable* a, const FstMutable* b, FstMutable** out);
FstStatus fst_cdrewrite(const FstMutable* tau,
                        const FstMutable* lambda,
                        const FstMutable* rho,
                        const FstMutable* sigma,
                        FstMutable** out);
FstStatus fst_replace(const FstMutable* root,
                      const uint32_t* labels,
                      const FstMutable* const* fsts,
                      size_t num_pairs,
                      FstMutable** out);

/* --- String utilities --- */
FstStatus fst_compile_string(const uint8_t* input, size_t len, FstMutable** out);
FstStatus fst_compile_string_pair(const uint8_t* input,
                                  size_t input_len,
                                  const uint8_t* output,
                                  size_t output_len,
                                  FstMutable** out);
FstStatus fst_print_string(const FstMutable* fst,
                           uint8_t* out_buf,
                           size_t out_cap,
                           size_t* out_len);
FstStatus fst_print_output_string(const FstMutable* fst,
                                  uint8_t* out_buf,
                                  size_t out_cap,
                                  size_t* out_len);

#ifdef __cplusplus
}
#endif

#endif /* FST_H */
