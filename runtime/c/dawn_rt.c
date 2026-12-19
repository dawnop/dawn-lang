/* See dawn_rt.h. */

/* stat/opendir/readdir are POSIX, and -std=c11 hides them without this. */
#define _POSIX_C_SOURCE 200809L
/* madvise is not in that set. This is the wider one, so it has to be asked
 * for by name; it is file-wide and only widens what is declared. */
#define _DEFAULT_SOURCE 1

#include "dawn_rt.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#ifndef __wasi__
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/statvfs.h>
#endif
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifndef __wasi__
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unwind.h>
#endif
#if defined(__linux__) && !defined(__wasi__)
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/epoll.h>
#include <sys/un.h>
#endif

#ifdef __wasi__
/* ---- wasm32-wasi ------------------------------------------------------
 *
 * The same translation unit, minus what the target does not have: threads,
 * processes, signals, setjmp and a platform unwinder (wasi-libc leaves all
 * five out). RC, strings, collections and file io through WASI preopens are
 * the untouched code above and below; what follows is the honest spelling
 * of each absence, not an emulation.
 *
 * Failure *recovery* is real here since the A1 shadow-stack landing (see
 * "landing at a handler on wasm32-wasi" further down): raise runs the
 * discarded frames' drops off a shadow stack the frames registered on, and
 * the trip to the handler is a wasm exception a small C++ shim catches
 * (runtime/c/dawn_rt_wasi_eh.cc -- clang will not lower C landing pads for
 * this target, so the two catch sites live in the one C++ TU). */

/* wasi-libc cuts these out of its headers on purpose ("WASI has no temp
 * directories", "WASI has no chmod"). The temp makers report failure and
 * the callers' existing faults say the rest; chmod succeeds vacuously --
 * a target without file modes has nothing to copy and nothing to fail. */
static char *dawn_wasi_mkdtemp(char *tmpl) {
  (void)tmpl;
  errno = ENOTSUP;
  return NULL;
}
static int dawn_wasi_mkstemp(char *tmpl) {
  (void)tmpl;
  errno = ENOTSUP;
  return -1;
}
static int dawn_wasi_chmod(const char *path, mode_t mode) {
  (void)path;
  (void)mode;
  return 0;
}
#define mkdtemp dawn_wasi_mkdtemp
#define mkstemp dawn_wasi_mkstemp
#define chmod dawn_wasi_chmod
#endif

/* Raw libc allocator wrappers, defined before the slab macros below redirect
 * `malloc`/`realloc`/`free` for runtime heap objects. Used for domain structs,
 * the cold domain registry, and per-domain network handle tables. */
static inline void *dawn_sys_calloc(size_t count, size_t n) { return calloc(count, n); }
#ifndef __wasi__
static inline void *dawn_sys_realloc(void *p, size_t n) { return realloc(p, n); }
#endif
static inline void dawn_sys_free(void *p) { free(p); }

#ifdef __wasi__
#define DAWN_ATOMIC_LOAD_RELAXED(p) (*(p))
#define DAWN_ATOMIC_ADD_RELAXED(p, v) (*(p) += (v))
#else
#define DAWN_ATOMIC_LOAD_RELAXED(p) __atomic_load_n((p), __ATOMIC_RELAXED)
#define DAWN_ATOMIC_ADD_RELAXED(p, v) __atomic_fetch_add((p), (v), __ATOMIC_RELAXED)
#endif

/* Sanitizer & fiber-engine feature flags, placed ahead of `struct dawn_domain`
 * so per-domain stack/fiber storage matches the active backend. Under TSan,
 * fall back to portable pthread carriers unless DAWN_CTL_FIBER is explicitly
 * forced, so TSan tracks every carrier stack cleanly. */
#if defined(__SANITIZE_THREAD__)
#define DAWN_TSAN 1
#elif defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define DAWN_TSAN 1
#endif
#endif
#ifndef DAWN_TSAN
#define DAWN_TSAN 0
#endif

#ifdef __wasi__
#define DAWN_STACK_LOCAL
#undef DAWN_CTL_FIBER
#define DAWN_CTL_FIBER 0
#elif defined(__x86_64__) && (defined(__linux__) || defined(__unix__)) && !DAWN_TSAN
#ifndef DAWN_CTL_FIBER
#define DAWN_CTL_FIBER 1
#endif
#if DAWN_CTL_FIBER
#define DAWN_STACK_LOCAL
#else
#define DAWN_STACK_LOCAL _Thread_local
#endif
#else
#define DAWN_STACK_LOCAL _Thread_local
#ifndef DAWN_CTL_FIBER
#define DAWN_CTL_FIBER 0
#endif
#endif

#if defined(__SANITIZE_ADDRESS__)
#define DAWN_FIBER_ASAN 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define DAWN_FIBER_ASAN 1
#endif
#endif
#ifndef DAWN_FIBER_ASAN
#define DAWN_FIBER_ASAN 0
#endif

/* Forward declarations for types referenced by `struct dawn_domain`. */
typedef struct dawn_dict_entry dawn_dict_entry;
typedef struct dawn_handler dawn_handler;
typedef struct dawn_ctl dawn_ctl;
typedef struct dawn_carrier dawn_carrier;
typedef struct dawn_net_slot dawn_net_slot;

typedef struct dawn_failure {
  dawn_str *msg;
  const char *kind;
  bool is_panic;
} dawn_failure;

#if DAWN_CTL_FIBER
/* Saved SysV AMD64 ABI callee-saved context for user-space fiber switches. */
typedef struct dawn_fiber_ctx {
  uint64_t rbx;   /* 0 */
  uint64_t rbp;   /* 8 */
  uint64_t r12;   /* 16 */
  uint64_t r13;   /* 24 */
  uint64_t r14;   /* 32 */
  uint64_t r15;   /* 40 */
  uint64_t rsp;   /* 48 */
  uint64_t rip;   /* 56 */
  uint32_t mxcsr; /* 64 */
  uint16_t fcw;   /* 68 */
  uint16_t _pad;  /* 70 */
} dawn_fiber_ctx;

/* Per-stack failure and discard state for user-space fibers. Switching
 * `dawn_stack_cur` on every fiber switch gives each suspended stack the exact
 * same isolation `_Thread_local` previously gave each carrier thread, with
 * zero OS thread creation and zero impact on Perceus RC hot paths. */
typedef struct dawn_stack_state {
  dawn_handler *handlers;
  dawn_failure inflight;
  struct _Unwind_Exception uexc;
  dawn_handler *unwind_target;
  bool ctl_discard_walking;
  bool ctl_discarding;
  dawn_failure ctl_discard_owed;
  dawn_handler *ctl_discard_target;
} dawn_stack_state;

struct dawn_carrier {
  dawn_fiber_ctx ctx;
  dawn_carrier *caller;
  dawn_carrier *live_prev;
  dawn_carrier *live_next;
  void *stack_map;
  size_t stack_map_size;
  const void *stack_bottom;
  size_t stack_size;
  void *asan_fake_stack;
  dawn_stack_state st;
  bool finished;
  bool die;
  /* `die` says the stack is going away; this says whether the brackets on it
   * get to release what they hold. False for a bare drop, true for `discard`. */
  bool run_releases;
  dawn_ctl *act;
};

#if !DAWN_FIBER_ASAN
#define DAWN_FIBER_POOL_MAX 64
typedef struct {
  void *map;
  size_t map_size;
} dawn_fiber_pool_slot;
#endif
#endif /* DAWN_CTL_FIBER */

typedef struct dawn_sl_slab dawn_sl_slab;

/* ---- share-nothing domain state (docs/domain-tls-design.md) -------------
 *
 * Every mutable per-domain runtime table sits in one `dawn_domain` owned by a
 * single OS thread, with `dawn_domain_head` at offset 0. Single-threaded
 * programs bind to `dawn_root_domain` automatically at thread startup without
 * any runtime call; worker threads call `dawn_domain_init` and release all
 * owned mappings and tables in `dawn_domain_destroy`. */
struct dawn_domain {
  dawn_domain_head head;
  /* Hot per-domain scalar pointers packed tightly right after `head` so slab,
   * ctl fiber switching, and epoll handle lookup share the same L1 cache lines
   * and 4 KiB page rather than straddling the 4 KiB slab-class arrays below. */
#if DAWN_SLAB_ACTIVE
  dawn_sl_slab *sl_grid;
#endif
#ifndef __wasi__
  dawn_ctl *ctl_top;
  dawn_ctl *ctl_pending;
  dawn_carrier *ctl_cur;
#if DAWN_CTL_FIBER
  dawn_stack_state *stack_cur;
#endif
  int64_t ctl_live;
  int64_t ctl_discard_depth;
#endif
  bool ctl_dying;
#if defined(__linux__) && !defined(__wasi__)
  dawn_net_slot *net_table;
  int32_t *net_free_stack;
  uint32_t net_cap;
  uint32_t net_next_gen;
  uint32_t net_free_top;
  uint32_t net_high;
#endif
  dawn_dict_entry *dict_tab;
  size_t dict_cap;
  size_t dict_used;
  uint64_t scope_serial;
  void *reactor_state;
#ifdef __wasi__
  int64_t wasi_live_objs;
  void ***wasi_owns;
  size_t wasi_own_len;
  size_t wasi_own_cap;
#endif
  /* Slab-class arrays and cold fiber pool follow the hot scalar block. */
#if DAWN_SLAB_ACTIVE
  dawn_sl_slab *sl_cur[DAWN_SLAB_CLASSES];
  dawn_sl_slab *sl_partial[DAWN_SLAB_CLASSES];
  dawn_sl_slab *sl_empty[DAWN_SLAB_CLASSES];
  uint32_t sl_empty_n[DAWN_SLAB_CLASSES];
  uint32_t sl_empty_low[DAWN_SLAB_CLASSES];
  dawn_sl_slab *sl_spare;
  uint32_t sl_next;
  uint32_t sl_pulse;
  int64_t sl_sweep_ms;
  uint64_t sl_live;
  uint64_t sl_retired;
#endif
#if !defined(__wasi__) && DAWN_CTL_FIBER
  dawn_stack_state root_stack_state;
  dawn_carrier root_carrier;
  dawn_carrier *ctl_live_head;
#if !DAWN_FIBER_ASAN
  dawn_fiber_pool_slot fiber_pool[DAWN_FIBER_POOL_MAX];
  size_t fiber_pool_len;
#endif
#endif
};

_Static_assert(offsetof(dawn_domain, head) == 0,
               "dawn_domain_head must sit at offset 0 of dawn_domain");
_Static_assert(offsetof(dawn_domain, head.sl_head) == 0,
               "sl_head must sit at offset 0 for zero-displacement slab fast path");

static dawn_domain dawn_root_domain = {
  .head = { .domain_id = 0 },
#if !defined(__wasi__) && DAWN_CTL_FIBER
  .stack_cur = &dawn_root_domain.root_stack_state,
#endif
#if defined(__linux__) && !defined(__wasi__)
  .net_next_gen = 1,
#endif
};

#ifdef __wasi__
dawn_domain_head *dawn_dom = &dawn_root_domain.head;
#elif defined(__linux__) && !defined(DAWN_RT_SHARED)
_Thread_local dawn_domain_head *dawn_dom
    __attribute__((tls_model("initial-exec"))) = &dawn_root_domain.head;
#else
_Thread_local dawn_domain_head *dawn_dom = &dawn_root_domain.head;
#endif

#define DAWN_DOM() ((dawn_domain *)dawn_dom)

static uint32_t dawn_domain_id_next = 1;
#if DAWN_SLAB_ACTIVE
static uint32_t dawn_active_domains = 1;
#endif

typedef struct {
  uint64_t adt0_hits;
  uint64_t adt0_missed;
  uint64_t adt_reuse_taken;
  uint64_t adt_reuse_missed;
  uint64_t adt_steal_unique;
  uint64_t adt_steal_shared;
  uint64_t array_with_inplace;
  uint64_t array_with_copied;
  uint64_t array_steal_taken;
  uint64_t array_steal_dup;
#ifdef DAWN_RC_CONTRACT
  uint64_t adt_allocs;
#endif
} dawn_rc_stats_totals;

static dawn_rc_stats_totals dawn_rc_stats_retired;

/* Per-domain state redirection macros. Preserving existing symbol names keeps
 * call sites concise and keeps contract mutation anchors intact. */
#if DAWN_SLAB_ACTIVE
#define dawn_sl_grid      (DAWN_DOM()->sl_grid)
#define dawn_sl_spare     (DAWN_DOM()->sl_spare)
#define dawn_sl_next      (DAWN_DOM()->sl_next)
#define dawn_sl_lo        (dawn_dom->sl_lo)
#define dawn_sl_span      (dawn_dom->sl_span)
#define dawn_sl_refused   (dawn_dom->sl_refused)
#define dawn_sl_head      (dawn_dom->sl_head)
#define dawn_sl_cur       (DAWN_DOM()->sl_cur)
#define dawn_sl_partial   (DAWN_DOM()->sl_partial)
#define dawn_sl_empty     (DAWN_DOM()->sl_empty)
#define dawn_sl_empty_n   (DAWN_DOM()->sl_empty_n)
#define dawn_sl_empty_low (DAWN_DOM()->sl_empty_low)
#define dawn_sl_pulse     (DAWN_DOM()->sl_pulse)
#define dawn_sl_sweep_ms  (DAWN_DOM()->sl_sweep_ms)
#define dawn_sl_live      (DAWN_DOM()->sl_live)
#define dawn_sl_retired   (DAWN_DOM()->sl_retired)
#endif

#define dawn_reactor_state (DAWN_DOM()->reactor_state)
#define dawn_dict_tab      (DAWN_DOM()->dict_tab)
#define dawn_dict_cap      (DAWN_DOM()->dict_cap)
#define dawn_dict_used     (DAWN_DOM()->dict_used)
#define dawn_scope_serial  (DAWN_DOM()->scope_serial)
#define dawn_ctl_dying     (DAWN_DOM()->ctl_dying)

#ifdef __wasi__
#define dawn_wasi_live_objs (DAWN_DOM()->wasi_live_objs)
#define dawn_wasi_owns      (DAWN_DOM()->wasi_owns)
#define dawn_wasi_own_len   (DAWN_DOM()->wasi_own_len)
#define dawn_wasi_own_cap   (DAWN_DOM()->wasi_own_cap)
#else
#define dawn_ctl_top           (DAWN_DOM()->ctl_top)
#define dawn_ctl_pending       (DAWN_DOM()->ctl_pending)
#define dawn_ctl_cur           (DAWN_DOM()->ctl_cur)
#define dawn_ctl_live          (DAWN_DOM()->ctl_live)
#define dawn_ctl_discard_depth (DAWN_DOM()->ctl_discard_depth)
#if DAWN_CTL_FIBER
#define dawn_root_stack_state  (DAWN_DOM()->root_stack_state)
#define dawn_stack_cur         (DAWN_DOM()->stack_cur)
#define dawn_root_carrier      (DAWN_DOM()->root_carrier)
#define dawn_ctl_live_head     (DAWN_DOM()->ctl_live_head)
#if !DAWN_FIBER_ASAN
#define dawn_fiber_pool        (DAWN_DOM()->fiber_pool)
#define dawn_fiber_pool_len    (DAWN_DOM()->fiber_pool_len)
#endif
#endif
#endif

#if defined(__linux__) && !defined(__wasi__)
#define dawn_net_table      (DAWN_DOM()->net_table)
#define dawn_net_free_stack (DAWN_DOM()->net_free_stack)
#define dawn_net_cap        (DAWN_DOM()->net_cap)
#define dawn_net_next_gen   (DAWN_DOM()->net_next_gen)
#define dawn_net_free_top   (DAWN_DOM()->net_free_top)
#define dawn_net_high       (DAWN_DOM()->net_high)
#endif

/* ---- the small-object allocator -----------------------------------------
 *
 * Reference counting frees eagerly, so a Dawn program's allocator traffic is
 * a torrent of short-lived blocks in a handful of sizes: the self-hosted
 * compiler compiling itself makes 2.06e8 of them, over half of those 32
 * bytes. Two things about glibc's malloc cost real money on that shape. The
 * pair costs about 8.7ns, which is 1.8s of a 10.3s compile; and it never
 * gives the pages back, because small chunks sit under an arena's top chunk
 * and the resident set is therefore the historical high-water mark.
 *
 * So blocks are carved from 64KiB size-class slabs inside one reserved
 * range. Three consequences, in the order they matter:
 *
 *   * A block carries no header of ours. Which slab a pointer belongs to is
 *     a subtraction and a shift from the base of the reserve, and the slab's
 *     bookkeeping lives in a side array indexed by that number. This is what
 *     keeps the resident set from growing rather than shrinking: a per-block
 *     size word pushes the dominant 32-byte object into the next chunk size,
 *     and a cache of free blocks with headers measured +18% to +37% resident
 *     against plain malloc on every load tried.
 *   * Allocation is a pop from the current slab's free list, freeing a push
 *     onto the owning slab's. There is no bump pointer on the hot path beside
 *     the free list: mimalloc measured that second branch "consistently about
 *     2% worse" (free-list sharding in action, 2.2). The slow path links one
 *     DAWN_SL_BATCH tranche at a time instead. A class with a one-object live
 *     set therefore keeps the one-load, one-branch pop without first writing
 *     through all 64KiB of its logical slab.
 *   * A slab whose last block is freed is retired into its class's cache of
 *     empty slabs, and the cache decays rather than being capped: every
 *     DAWN_SL_DECAY_MS the allocator gives back the empty slabs a class did
 *     not dip below since the previous sweep, down to DAWN_SL_KEEP, with
 *     madvise(MADV_DONTNEED) while the address range returns to the spare
 *     list. A fixed cap of four was the shape tried first and it faulted
 *     595,164 pages in a 2.4s binary-trees run, every one of them a page it
 *     had just returned. Retiring at the container is still where every
 *     allocator that gives memory back does it (mimalloc pages, jemalloc
 *     slabs, tcmalloc spans), and the interval minimum is the same idea as
 *     their decay: what a loop keeps taking back is not surplus. A bound on
 *     how many free *blocks* are cached, which is the shape tried before
 *     that, gives nothing back at all: what it bounds is how much sits idle,
 *     and that was never the resident set.
 *
 * The one slab a class is currently allocating from is not retired when it
 * empties. Without that, a class holding one object at a time would take the
 * slow path on every single allocation; mimalloc says the same thing as a
 * tick count ("important to not retire too quickly"), and one pinned logical
 * slab per live class is the cheapest deterministic version of it. Only its
 * materialized prefix is resident under the incremental policy above.
 *
 * Requests over DAWN_SL_MAX go to malloc, which is why no size class has to
 * cover them and why one range comparison answers "is this block mine".
 *
 * The reserve is address space, not memory: MAP_NORESERVE, and a page is
 * only resident once something is written to it. It does count against
 * RLIMIT_AS, though, so a program run under `ulimit -v` has 1GiB less of it
 * than before. That is the one visible cost, and it is why running out of
 * reserve falls back to malloc instead of failing.
 *
 * Single-threaded on purpose: only the thread `dawn_rt_main` starts ever
 * runs Dawn code, so there is no lock here and none is needed.
 *
 * Which builds do not get any of this, and why, is in dawn_rt.h beside
 * DAWN_SLAB_ACTIVE. */

#if DAWN_SLAB_ACTIVE

#include <sys/mman.h>

/* ---- manual poisoning ---------------------------------------------------
 *
 * A block that is not malloc's is a block AddressSanitizer knows nothing
 * about, so on a -DDAWN_SLAB_FORCE build the allocator has to say what is
 * live itself: a free block is poisoned, an issued one is not. That is the
 * whole protocol, and it is what mimalloc's MI_TRACK_ASAN and LLVM's
 * BumpPtrAllocator do too. The two macros come from the sanitizer's own
 * header with their own feature guard, so on a build without -fsanitize
 * they expand to `((void)(addr), (void)(size))` and cost nothing. The
 * include sits inside DAWN_SLAB_ACTIVE rather than at the top of the file
 * because wasi-sdk need not ship the header, and wasi is one of the builds
 * that never reaches here.
 *
 * The order matters, and it is the reason the free list may stay inside the
 * blocks. Freeing writes the link first and poisons the whole block after;
 * allocating unpoisons the whole block first and reads the link after. So a
 * free block is poisoned *including its first eight bytes* everywhere
 * outside these functions, and a use-after-free that reads an object header
 * at offset zero -- the commonest shape there is under reference counting --
 * is reported rather than served. The window where the link is readable is
 * straight-line code inside the allocator, which no program can observe
 * because only the thread dawn_rt_main starts runs Dawn code (see the
 * heading). Two changes would break that argument and force a block-number
 * side table instead: making the runtime multi-threaded, or poisoning from
 * p + 8 to leave the link addressable. scripts/rc-contract's
 * `slab-leaves-the-link-live` mutant is what holds the second one shut.
 *
 * Poisoning is per slab, never over the reserve as a whole: poisoning all
 * 1GiB up front costs 131MiB of shadow, while per-slab shadow is
 * proportional to the slabs a program actually carves.
 *
 * Deliberately not done, so none of it reads as an oversight:
 *
 *   * No red zones, so an overflow into a *live* neighbour is not caught
 *     (an overflow into a free one is). Two reasons, either alone enough.
 *     A red zone changes the block layout, and the layout is the free
 *     variable behind every number the allocator was written for. And LLVM
 *     states the other one in code, at SpecificBumpPtrAllocator's
 *     setRedZoneSize(0): an allocator that walks its own arena cannot have
 *     red zones between allocations. dawn_sl_extend eventually walks every
 *     block a logical slab issues.
 *   * No quarantine. Reuse is already not "the same address back at once",
 *     and a quarantine would have to be a side table anyway.
 *   * No leak detection on this leg, and no __lsan_register_root_region.
 *     LSan reports leaks by iterating its own allocator's chunks, so an
 *     object it never allocated cannot be reported however it is annotated;
 *     root regions only add places to scan *from*, which cures the false
 *     positive of a malloc block reachable only through a slab block at the
 *     price of hiding real leaks behind stale pointer-shaped bytes. False
 *     red traded for false green is not a trade worth making. If a leak
 *     oracle is ever wanted here, the shape that fits is the births-minus-
 *     deaths ledger further down (DAWN_RC_BALANCE), which exists for the
 *     other target LSan cannot reach.
 */
#include <sanitizer/asan_interface.h>

/* The four the header states, under shorter names for the code that uses
 * them on every line. */
#define DAWN_SL_GRAIN DAWN_SLAB_GRAIN
#define DAWN_SL_MAX DAWN_SLAB_MAX
#define DAWN_SL_CLASSES DAWN_SLAB_CLASSES
#define DAWN_SL_KEEP DAWN_SLAB_KEEP
#define DAWN_SL_PULSE 256u /* a power of two */
#ifndef DAWN_SL_DECAY_MS
#define DAWN_SL_DECAY_MS 1000
#endif

/* Materialize a fresh logical slab one measurement-selected tranche at a
 * time. Kept overrideable for the batch-tail contract and for repeating the
 * lexer/compiler/rbtree extent curve without editing the state machine. */
#ifndef DAWN_SL_BATCH
#define DAWN_SL_BATCH ((size_t)32768)
#endif

#define DAWN_SL_BITS 16 /* one slab is 64KiB */
#define DAWN_SL_SIZE ((size_t)1 << DAWN_SL_BITS)
#define DAWN_SL_SLOTS 16384u /* so the reserve is 1GiB of address space */
#define DAWN_SL_BATCHES (DAWN_SL_SIZE / DAWN_SL_BATCH)

/* The largest block has to fit, or a class would have no slab to live in.
 * The smallest has to hold the free list's link. The second one also buys
 * the poisoning above its exactness: the sanitizer's shadow has an eight
 * byte grain and rounds poison right-down and unpoison left-down, so a
 * partial grain would silently under-poison. A block is a multiple of
 * DAWN_SL_GRAIN from a 64KiB-aligned base, so with GRAIN >= 8 every start
 * and every end is already on a grain and neither rounding can bite. */
_Static_assert(DAWN_SL_MAX <= DAWN_SL_SIZE, "a block must fit inside a slab");
_Static_assert(DAWN_SL_GRAIN >= sizeof(void *), "a free block holds one pointer");
_Static_assert(DAWN_SL_BATCH > 0, "a batch must contain bytes");
_Static_assert(DAWN_SL_BATCH <= DAWN_SL_SIZE, "a batch fits inside a slab");
_Static_assert(DAWN_SL_SIZE % DAWN_SL_BATCH == 0, "batches cover a slab exactly");
_Static_assert(DAWN_SL_BATCHES <= UINT8_MAX, "the batch count fits in one byte");

/* Where a slab is, beyond current-or-not: on its class's list of slabs with
 * free blocks, on its class's list of empty ones, or on neither (full, or
 * the class's current slab). */
#define DAWN_SL_OFF 0
#define DAWN_SL_PARTIAL 1
#define DAWN_SL_EMPTY 2

/* One row per 64KiB of the reserve, indexed by the slab's number. Kept out
 * of the slab itself so a block has nothing but the program's bytes in it. */
typedef struct dawn_sl_slab {
  void *freelist;
  struct dawn_sl_slab *next;
  struct dawn_sl_slab *prev;
  uint32_t used;
  uint16_t cls; /* 0 while the slot holds no slab */
  uint8_t list;
  uint8_t batches; /* prefix whose complete blocks have joined a free list */
} dawn_sl_slab;

/* `batches` occupies the byte that used to be tail padding. The side table is
 * 512KiB on a 64-bit target either way; growing every one of its 16384 rows to
 * carry the incremental state would spend more resident memory than the
 * policy is meant to recover on the small-live-set shape.
 *
 * The 32 is a literal rather than a sum over the fields on purpose. A sum
 * follows the struct wherever it goes: add a field and both sides move
 * together, and the assertion that is supposed to hold the row size fixed
 * agrees with the new one. What is being claimed here is the 512KiB in the
 * sentence above -- 16384 rows of 32 bytes -- so the number that appears in
 * the claim is the number written down. Every target this allocator is
 * active on has 8-byte pointers (wasm32 and the bypassed sanitized builds
 * are excluded in dawn_rt.h); one where the row is not 32 bytes has never
 * run it, and should stop here rather than quietly carry a bigger table. */
_Static_assert(sizeof(dawn_sl_slab) == 32,
               "incremental layout must not grow a slab metadata row");

/* Cold process-wide registry of active domain slab reserves, used only on the
 * slow path of `dawn_free` / `dawn_sl_realloc` when more than one domain is
 * active so freeing a foreign domain's slab pointer aborts loudly instead of
 * handing a slab address to libc `free`. Single-domain programs bypass this
 * with one relaxed atomic load (predicted not taken). */
typedef struct {
  uintptr_t lo;
  size_t span;
  uint32_t domain_id;
} dawn_domain_reg_entry;

static pthread_mutex_t dawn_domain_reg_mu = PTHREAD_MUTEX_INITIALIZER;
static dawn_domain_reg_entry *dawn_domain_reg;
static size_t dawn_domain_reg_len;
static size_t dawn_domain_reg_cap;

static void dawn_domain_reg_add(uintptr_t lo, size_t span, uint32_t domain_id) {
  pthread_mutex_lock(&dawn_domain_reg_mu);
  if (dawn_domain_reg_len == dawn_domain_reg_cap) {
    size_t next_cap = dawn_domain_reg_cap == 0 ? 8 : dawn_domain_reg_cap * 2;
    dawn_domain_reg_entry *grown = (dawn_domain_reg_entry *)dawn_sys_realloc(
        dawn_domain_reg, next_cap * sizeof *grown);
    if (grown != NULL) {
      dawn_domain_reg = grown;
      dawn_domain_reg_cap = next_cap;
    }
  }
  if (dawn_domain_reg_len < dawn_domain_reg_cap) {
    dawn_domain_reg[dawn_domain_reg_len].lo = lo;
    dawn_domain_reg[dawn_domain_reg_len].span = span;
    dawn_domain_reg[dawn_domain_reg_len].domain_id = domain_id;
    dawn_domain_reg_len++;
  }
  pthread_mutex_unlock(&dawn_domain_reg_mu);
}

static void dawn_domain_reg_remove(uintptr_t lo) {
  pthread_mutex_lock(&dawn_domain_reg_mu);
  for (size_t i = 0; i < dawn_domain_reg_len; i++) {
    if (dawn_domain_reg[i].lo == lo) {
      dawn_domain_reg[i] = dawn_domain_reg[dawn_domain_reg_len - 1];
      dawn_domain_reg_len--;
      break;
    }
  }
  pthread_mutex_unlock(&dawn_domain_reg_mu);
}

__attribute__((noinline, cold))
static void dawn_domain_check_foreign_free(const void *p) {
  uintptr_t addr = (uintptr_t)p;
  uint32_t self_id = dawn_dom->domain_id;
  uint32_t owner_id = UINT32_MAX;
  pthread_mutex_lock(&dawn_domain_reg_mu);
  for (size_t i = 0; i < dawn_domain_reg_len; i++) {
    if (addr - dawn_domain_reg[i].lo < dawn_domain_reg[i].span) {
      owner_id = dawn_domain_reg[i].domain_id;
      break;
    }
  }
  pthread_mutex_unlock(&dawn_domain_reg_mu);
  if (owner_id != UINT32_MAX) {
    fflush(stdout);
    fprintf(stderr,
            "dawn: cross-domain free of slab pointer %p owned by domain %u "
            "from domain %u\n",
            p, (unsigned)owner_id, (unsigned)self_id);
    abort();
  }
}

/* The reserve, as one subtraction and one unsigned compare. Zero span before
 * the first allocation and after a failed reservation, so the test is false
 * of every pointer and the allocator is simply absent. All slab metadata
 * lives in `struct dawn_domain` via the `dawn_sl_*` macros above. */
#define DAWN_SL_MINE(p) (((uintptr_t)(p) - dawn_sl_lo) < dawn_sl_span)

static char *dawn_sl_addr(const dawn_sl_slab *s) {
  return (char *)dawn_sl_lo + (size_t)(s - dawn_sl_grid) * DAWN_SL_SIZE;
}

static void dawn_sl_link(dawn_sl_slab **list, dawn_sl_slab *s, uint8_t which) {
  s->prev = NULL;
  s->next = *list;
  if (*list != NULL) {
    (*list)->prev = s;
  }
  *list = s;
  s->list = which;
}

static void dawn_sl_unlink(dawn_sl_slab **list, dawn_sl_slab *s) {
  if (s->prev != NULL) {
    s->prev->next = s->next;
  } else {
    *list = s->next;
  }
  if (s->next != NULL) {
    s->next->prev = s->prev;
  }
  s->prev = NULL;
  s->next = NULL;
  s->list = DAWN_SL_OFF;
}

/* Add the next tranche's complete blocks to an empty free list. A block that
 * crosses a tranche boundary joins the later tranche: after the last call the
 * count is therefore still exactly floor(64KiB / bsize), including for sizes
 * that do not divide the tranche. This is only called when `s->freelist` (and, for a
 * current slab, dawn_sl_head[cls]) is empty, so no chain has to be spliced.
 *
 * The whole-block unpoison/write/poison order is the same one the old whole-
 * slab layout used. In particular the first link may begin before this
 * tranche's byte boundary when its block crosses that boundary; unpoisoning
 * from the block's true start before writing the link is what keeps forced
 * ASAN builds exact in that case. */
static int dawn_sl_extend(dawn_sl_slab *s, size_t cls) {
  size_t bsize = cls * DAWN_SL_GRAIN;
  char *start = dawn_sl_addr(s);
  size_t old_blocks = (size_t)s->batches * DAWN_SL_BATCH / bsize;
  size_t capacity = DAWN_SL_SIZE / bsize;
  if (old_blocks == capacity) {
    /* A block wider than a batch can leave a tail of batches that contains no
     * further complete block. Consume that tail logically instead of walking
     * the next extension past this 64KiB slot. */
    s->batches = (uint8_t)DAWN_SL_BATCHES;
    return 0;
  }
  size_t new_batches = (size_t)s->batches;
  size_t new_blocks = old_blocks;
  /* Normally this advances once. Keeping the loop makes the allocator remain
   * a working allocator if a configured block is wider than a batch: the
   * slow path advances to the first boundary that contains a whole block
   * instead of installing a NULL free list. */
  while (new_blocks == old_blocks && new_batches < DAWN_SL_BATCHES) {
    new_batches++;
    new_blocks = new_batches * DAWN_SL_BATCH / bsize;
  }
  if (new_blocks == old_blocks) {
    s->batches = (uint8_t)DAWN_SL_BATCHES;
    return 0;
  }
  char *first = start + old_blocks * bsize;
  size_t bytes = (new_blocks - old_blocks) * bsize;
  ASAN_UNPOISON_MEMORY_REGION(first, bytes);
  void *fl = NULL;
  /* Backwards, so this tranche's list comes out in address order. */
  for (size_t i = new_blocks; i-- > old_blocks;) {
    void *b = start + i * bsize;
    *(void **)b = fl;
    fl = b;
  }
  ASAN_POISON_MEMORY_REGION(first, bytes);
  s->freelist = fl;
  s->batches = (uint8_t)new_batches;
  return 1;
}

/* Initialise a newly carved (or previously madvised) slot without touching
 * its data pages. Poisoning writes ASAN shadow, not the mapped data; the first
 * dawn_sl_extend in the slow path is what materializes the first free list. */
static void dawn_sl_init(dawn_sl_slab *s, size_t cls) {
  char *start = dawn_sl_addr(s);
  ASAN_POISON_MEMORY_REGION(start, DAWN_SL_SIZE);
  s->freelist = NULL;
  s->used = 0;
  s->cls = (uint16_t)cls;
  s->batches = 0;
}

/* Relayout a non-current slab after its last live block is freed. Such a slab
 * could only stop being current after every batch had been issued, so all of
 * its pages have already participated in the workload. Preserve the existing
 * empty-cache contract: rebuild the complete address-ordered free list, keep
 * it fully materialized for burst reuse, and leave madvise to the over-bound
 * branch in dawn_sl_retire. Incremental first touch is only for a fresh slot. */
static void dawn_sl_layout(dawn_sl_slab *s, size_t cls) {
  size_t bsize = cls * DAWN_SL_GRAIN;
  char *start = dawn_sl_addr(s);
  ASAN_UNPOISON_MEMORY_REGION(start, DAWN_SL_SIZE);
  void *fl = NULL;
  for (size_t i = DAWN_SL_SIZE / bsize; i-- > 0;) {
    void *b = start + i * bsize;
    *(void **)b = fl;
    fl = b;
  }
  ASAN_POISON_MEMORY_REGION(start, DAWN_SL_SIZE);
  s->freelist = fl;
  s->used = 0;
  s->cls = (uint16_t)cls;
  s->batches = (uint8_t)DAWN_SL_BATCHES;
}

/* Take a slot and initialise it for one class. NULL when the reserve is
 * used up, which is a caller's cue to fall back to malloc rather than a
 * fatal condition: a program whose shape the 1GiB reserve does not fit
 * should get slower, not stop. */
static dawn_sl_slab *dawn_sl_carve(size_t cls) {
  dawn_sl_slab *s;
  if (dawn_sl_spare != NULL) {
    s = dawn_sl_spare;
    dawn_sl_spare = s->next;
  } else if (dawn_sl_next < DAWN_SL_SLOTS) {
    s = &dawn_sl_grid[dawn_sl_next++];
  } else {
    return NULL;
  }
  dawn_sl_init(s, cls);
  s->next = NULL;
  s->prev = NULL;
  s->list = DAWN_SL_OFF;
  dawn_sl_live++;
  return s;
}

static void dawn_sl_reserve(void) {
  size_t grid_bytes = (size_t)DAWN_SL_SLOTS * sizeof(dawn_sl_slab);
  dawn_sl_slab *grid = (dawn_sl_slab *)mmap(
      NULL, grid_bytes, PROT_READ | PROT_WRITE,
      MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (grid == MAP_FAILED) {
    dawn_sl_refused = 1;
    return;
  }
  size_t span = (size_t)DAWN_SL_SLOTS * DAWN_SL_SIZE;
  void *p = mmap(NULL, span, PROT_READ | PROT_WRITE,
                 MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
  if (p == MAP_FAILED) {
    munmap(grid, grid_bytes);
    dawn_sl_refused = 1;
    return;
  }
#ifdef MADV_NOHUGEPAGE
  /* Incremental first touch is a page-retention policy. Do not let an
   * anonymous-THP=always host turn a small set of faults into a resident 2MiB extent
   * and make both the policy and its mincore contract host-mode dependent. */
  (void)madvise(p, span, MADV_NOHUGEPAGE);
#endif
  dawn_sl_grid = grid;
  dawn_sl_lo = (uintptr_t)p;
  dawn_sl_span = span;
  dawn_domain_reg_add((uintptr_t)p, span, dawn_dom->domain_id);
}

__attribute__((noinline)) static void dawn_sl_tick(void);

/* The class's free list is empty: find or make a slab, make it current, and
 * hand out its first block. Reached on the first allocation of every class
 * too, which is where the reserve gets made. */
static void *dawn_sl_slow(size_t cls, size_t n) {
  dawn_sl_tick();
  if (dawn_sl_span == 0) {
    if (dawn_sl_refused) {
      return malloc(n);
    }
    dawn_sl_reserve();
    if (dawn_sl_span == 0) {
      return malloc(n);
    }
  }
  dawn_sl_slab *s = dawn_sl_cur[cls];
  if (s != NULL && s->batches < DAWN_SL_BATCHES) {
    /* The current tranche is fully issued -- a free would have made the hot
     * head non-NULL -- but the logical slab is not full yet. Refill that same
     * current slab before any list/state transition. */
    if (dawn_sl_extend(s, cls)) {
      void *b = s->freelist;
      ASAN_UNPOISON_MEMORY_REGION(b, cls * DAWN_SL_GRAIN);
      dawn_sl_head[cls] = *(void **)b;
      s->freelist = NULL;
      s->used++;
      return b;
    }
  }
  s = dawn_sl_partial[cls];
  if (s != NULL) {
    dawn_sl_unlink(&dawn_sl_partial[cls], s);
  } else if ((s = dawn_sl_empty[cls]) != NULL) {
    dawn_sl_unlink(&dawn_sl_empty[cls], s);
    dawn_sl_empty_n[cls]--;
    if (dawn_sl_empty_n[cls] < dawn_sl_empty_low[cls]) {
      dawn_sl_empty_low[cls] = dawn_sl_empty_n[cls];
    }
  } else if ((s = dawn_sl_carve(cls)) == NULL) {
    return malloc(n);
  }
  /* The class's previous current slab, if there was one, has materialized all
   * its batches and has an empty free list -- that is why the growth case
   * above did not return. It is now logically full and on no list; a free into
   * it will link it onto the partial list. */
  dawn_sl_cur[cls] = s;
  if (s->freelist == NULL) {
    /* A fresh/spare slot is metadata-only until it becomes current. Partial
     * and cached-empty slabs already carry their existing complete lists. */
    if (!dawn_sl_extend(s, cls)) {
      /* Every supported class fits at least once, so only a broken internal
       * configuration can make a fresh logical slab have no complete block. */
      return malloc(n);
    }
  }
  void *b = s->freelist;
  ASAN_UNPOISON_MEMORY_REGION(b, cls * DAWN_SL_GRAIN);
  dawn_sl_head[cls] = *(void **)b;
  s->freelist = NULL;
  s->used++;
  return b;
}

static void *dawn_sl_get(size_t n) {
  size_t cls = (n + (DAWN_SL_GRAIN - 1)) / DAWN_SL_GRAIN;
  if (cls == 0) {
    cls = 1; /* a zero-byte request still answers a distinct address */
  }
  if (cls >= DAWN_SL_CLASSES) {
    return malloc(n);
  }
  void *b = dawn_sl_head[cls];
  if (b == NULL) {
    return dawn_sl_slow(cls, n);
  }
  ASAN_UNPOISON_MEMORY_REGION(b, cls * DAWN_SL_GRAIN);
  dawn_sl_head[cls] = *(void **)b;
  dawn_sl_cur[cls]->used++;
  return b;
}

/* The three functions below are out of line on purpose: inlined into
 * dawn_sl_put they grew the frame of every recursive caller of free, and
 * 2MiB of stack ended up resident in the sanitized residency case. Give one
 * empty slab's pages back. The address range does not go: the slot
 * joins the spare list, so a program that churns slabs does not eat the
 * reserve. */
__attribute__((noinline)) static void dawn_sl_release(dawn_sl_slab *s) {
  madvise(dawn_sl_addr(s), DAWN_SL_SIZE, MADV_DONTNEED);
  /* The pages are gone but the address range is not, and a retired slot is
   * carved again later; poisoned is the right state for it in between. */
  ASAN_POISON_MEMORY_REGION(dawn_sl_addr(s), DAWN_SL_SIZE);
  s->freelist = NULL;
  s->prev = NULL;
  s->cls = 0;
  s->list = DAWN_SL_OFF;
  s->batches = 0;
  s->next = dawn_sl_spare;
  dawn_sl_spare = s;
  dawn_sl_live--;
  dawn_sl_retired++;
}

static int64_t dawn_sl_now_ms(void) {
  struct timespec ts;
#ifdef CLOCK_MONOTONIC_COARSE
  clockid_t clk = CLOCK_MONOTONIC_COARSE;
#else
  clockid_t clk = CLOCK_MONOTONIC;
#endif
  if (clock_gettime(clk, &ts) != 0) {
    return 0;
  }
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000 + 1;
}

/* The decay sweep. A class's cache of empty slabs shrinks by the number it
 * did not dip below since the previous sweep, down to DAWN_SL_KEEP: a class
 * that empties and refills its cache inside an interval (every allocation
 * loop that builds and drops a structure) never loses anything, and one that
 * stopped using it loses all of the surplus in one batch. */
__attribute__((noinline)) static void dawn_sl_sweep(void) {
  for (size_t c = 1; c < DAWN_SL_CLASSES; c++) {
    uint32_t low = dawn_sl_empty_low[c];
    while (low > DAWN_SL_KEEP && dawn_sl_empty[c] != NULL) {
      dawn_sl_slab *s = dawn_sl_empty[c];
      dawn_sl_unlink(&dawn_sl_empty[c], s);
      dawn_sl_empty_n[c]--;
      dawn_sl_release(s);
      low--;
    }
    dawn_sl_empty_low[c] = dawn_sl_empty_n[c];
  }
}

/* Called where the allocator already left the fast path, which is the only
 * place time is read. A program that neither takes nor retires a slab for a
 * whole interval is not asking the allocator for anything, and is not given
 * back anything either until it does; see the design for the blocking-read
 * hook that would close that. */
__attribute__((noinline)) static void dawn_sl_tick(void) {
  int64_t now = dawn_sl_now_ms();
  if (dawn_sl_sweep_ms == 0) {
    dawn_sl_sweep_ms = now;
  } else if (now - dawn_sl_sweep_ms >= DAWN_SL_DECAY_MS) {
    dawn_sl_sweep_ms = now;
    dawn_sl_sweep();
  }
}

static void dawn_sl_retire(dawn_sl_slab *s, size_t cls) {
  if (s->list == DAWN_SL_PARTIAL) {
    dawn_sl_unlink(&dawn_sl_partial[cls], s);
  }
  dawn_sl_layout(s, cls);
  dawn_sl_link(&dawn_sl_empty[cls], s, DAWN_SL_EMPTY);
  dawn_sl_empty_n[cls]++;
  dawn_sl_tick();
}

static void dawn_sl_put(void *p) {
  dawn_sl_slab *s = &dawn_sl_grid[((uintptr_t)p - dawn_sl_lo) >> DAWN_SL_BITS];
  size_t cls = s->cls;
  if (s == dawn_sl_cur[cls]) {
    *(void **)p = dawn_sl_head[cls];
    dawn_sl_head[cls] = p;
    ASAN_POISON_MEMORY_REGION(p, cls * DAWN_SL_GRAIN);
    /* The current slab is kept even at zero; see the heading. Reaching zero
     * is also the one moment a steady loop that recycles a single slab gives
     * the allocator, so it is where the decay clock is looked at, one time in
     * DAWN_SL_PULSE so that a class holding one object at a time does not
     * pay for a clock read per free. */
    if (--s->used == 0 && (++dawn_sl_pulse & (DAWN_SL_PULSE - 1)) == 0) {
      dawn_sl_tick();
    }
    return;
  }
  *(void **)p = s->freelist;
  s->freelist = p;
  ASAN_POISON_MEMORY_REGION(p, cls * DAWN_SL_GRAIN);
  if (s->list == DAWN_SL_OFF) {
    dawn_sl_link(&dawn_sl_partial[cls], s, DAWN_SL_PARTIAL);
  }
  if (--s->used == 0) {
    dawn_sl_retire(s, cls);
  }
}

static void *dawn_sl_realloc(void *p, size_t n) {
  if (p == NULL) {
    return dawn_sl_get(n);
  }
  if (!DAWN_SL_MINE(p)) {
    if (__builtin_expect(
            __atomic_load_n(&dawn_active_domains, __ATOMIC_RELAXED) > 1u ||
                dawn_dom->domain_id != 0u,
            0)) {
      dawn_domain_check_foreign_free(p);
    }
    /* A block malloc made stays with malloc, in both directions: its size is
     * not written down anywhere this code can read. */
    return realloc(p, n);
  }
  size_t old = (size_t)dawn_sl_grid[((uintptr_t)p - dawn_sl_lo) >> DAWN_SL_BITS].cls *
               DAWN_SL_GRAIN;
  size_t cls = (n + (DAWN_SL_GRAIN - 1)) / DAWN_SL_GRAIN;
  if (cls != 0 && cls < DAWN_SL_CLASSES && cls * DAWN_SL_GRAIN == old) {
    return p;
  }
  void *q = dawn_sl_get(n);
  if (q == NULL) {
    return NULL;
  }
  memcpy(q, p, n < old ? n : old);
  dawn_sl_put(p);
  return q;
}

void dawn_free(void *p) {
  if (DAWN_SL_MINE(p)) {
    dawn_sl_put(p);
    return;
  }
  if (p != NULL &&
      __builtin_expect(
          __atomic_load_n(&dawn_active_domains, __ATOMIC_RELAXED) > 1u ||
              dawn_dom->domain_id != 0u,
          0)) {
    dawn_domain_check_foreign_free(p);
  }
  free(p);
}

bool dawn_slab_owns(const void *p) { return DAWN_SL_MINE(p); }

void dawn_slab_before_block(void) {
  /* A blocked process cannot sweep twice, so it gives the whole surplus back
   * now: every class down to DAWN_SL_KEEP, whatever the interval says. */
  for (size_t c = 1; c < DAWN_SL_CLASSES; c++) {
    while (dawn_sl_empty_n[c] > DAWN_SL_KEEP) {
      dawn_sl_slab *s = dawn_sl_empty[c];
      dawn_sl_unlink(&dawn_sl_empty[c], s);
      dawn_sl_empty_n[c]--;
      dawn_sl_release(s);
    }
    dawn_sl_empty_low[c] = dawn_sl_empty_n[c];
  }
}

void dawn_slab_stats(uint64_t *live, uint64_t *cached, uint64_t *retired) {
  uint64_t held = 0;
  for (size_t c = 0; c < DAWN_SL_CLASSES; c++) {
    held += dawn_sl_empty_n[c];
  }
  *live = dawn_sl_live;
  *cached = held;
  *retired = dawn_sl_retired;
}

#ifdef DAWN_RC_CONTRACT
void dawn_slab_quiesce(void) {
  dawn_sl_sweep();
  dawn_sl_sweep();
}

size_t dawn_slab_materialized_bytes(const void *p) {
  if (!DAWN_SL_MINE(p)) return 0;
  const dawn_sl_slab *s =
      &dawn_sl_grid[((uintptr_t)p - dawn_sl_lo) >> DAWN_SL_BITS];
  if (s->cls == 0) return 0;
  return (size_t)s->batches * DAWN_SL_BATCH;
}
#endif

/* From here down the runtime's allocation is the allocator's, everywhere and
 * without a call site having to remember. The macros reach this translation
 * unit only, which is why `dawn_free` is exported for the one caller that is
 * not in it. */
#define malloc(n) dawn_sl_get(n)
#define realloc(p, n) dawn_sl_realloc((p), (n))
#define free(p) dawn_free(p)

#else

void dawn_free(void *p) { free(p); }

void dawn_slab_before_block(void) {}

bool dawn_slab_owns(const void *p) {
  (void)p;
  return false;
}

void dawn_slab_stats(uint64_t *live, uint64_t *cached, uint64_t *retired) {
  *live = 0;
  *cached = 0;
  *retired = 0;
}

#ifdef DAWN_RC_CONTRACT
void dawn_slab_quiesce(void) {}

size_t dawn_slab_materialized_bytes(const void *p) {
  (void)p;
  return 0;
}
#endif

#endif /* DAWN_SLAB_ACTIVE */

static int dawn_argc;
static char **dawn_argv;
/* A process is one native/JVM session; a wasm module instance is one browser
 * session. Unlike a Dawn local this root therefore survives the reactor shim
 * calling main again for the next `dawn_turn`. `dawn_reactor_state` itself
 * lives in `struct dawn_domain`. */
#ifdef __wasi__
static int dawn_reactor_cleanup_registered;
static int dawn_rc_stats_registered;
static int dawn_wasi_balance_registered;
#else
static pthread_once_t dawn_rt_atexit_once = PTHREAD_ONCE_INIT;
#endif

static void dawn_reactor_state_clear(void) {
  dawn_drop(dawn_reactor_state);
  dawn_reactor_state = NULL;
}

#ifdef __wasi__
/* Births minus deaths minus immortal marks: the LeakSanitizer stand-in for a
 * target LSan cannot reach. Zero at a clean exit means every counted object
 * the program made was released -- the same claim lsan's "0 leaks" makes for
 * the native corpus. Printed at exit under DAWN_RC_BALANCE (stderr, so a
 * stdout-byte differential stays clean); meaningless under DAWN_RC_LEAK,
 * which turns the deaths off. `dawn_wasi_live_objs` lives in `dawn_domain`. */

static void dawn_wasi_balance_dump(void) {
  fprintf(stderr, "rc-balance: %lld\n", (long long)dawn_wasi_live_objs);
}
#define DAWN_LEDGER_BIRTH() (dawn_wasi_live_objs++)
#define DAWN_LEDGER_DEATH() (dawn_wasi_live_objs--)
#else
#define DAWN_LEDGER_BIRTH() ((void)0)
#define DAWN_LEDGER_DEATH() ((void)0)
#endif

/* Stderr, so a differential run comparing stdout byte for byte stays clean
 * even with the stats on. Sums the root domain with retired worker domains. */
static void dawn_rc_stats_dump(void) {
  uint64_t awi = dawn_root_domain.head.array_with_inplace +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.array_with_inplace);
  uint64_t awc = dawn_root_domain.head.array_with_copied +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.array_with_copied);
  uint64_t ast = dawn_root_domain.head.array_steal_taken +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.array_steal_taken);
  uint64_t asd = dawn_root_domain.head.array_steal_dup +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.array_steal_dup);
  uint64_t a0h = dawn_root_domain.head.adt0_hits +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.adt0_hits);
  uint64_t a0m = dawn_root_domain.head.adt0_missed +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.adt0_missed);
  uint64_t art = dawn_root_domain.head.adt_reuse_taken +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.adt_reuse_taken);
  uint64_t arm = dawn_root_domain.head.adt_reuse_missed +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.adt_reuse_missed);
  uint64_t asu = dawn_root_domain.head.adt_steal_unique +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.adt_steal_unique);
  uint64_t ass = dawn_root_domain.head.adt_steal_shared +
                 DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.adt_steal_shared);
  fprintf(stderr,
          "rc-stats: array_with in-place %llu, copied %llu, "
          "array_steal taken %llu, dup %llu, "
          "adt0 singleton hits %llu, missed %llu, "
          "adt reuse taken %llu, missed %llu\n",
          (unsigned long long)awi,
          (unsigned long long)awc,
          (unsigned long long)ast,
          (unsigned long long)asd,
          (unsigned long long)a0h,
          (unsigned long long)a0m,
          (unsigned long long)art,
          (unsigned long long)arm);
  fprintf(stderr, "rc-stats: adt steal unique %llu, shared %llu\n",
          (unsigned long long)asu,
          (unsigned long long)ass);
#ifdef DAWN_RC_CONTRACT
  uint64_t aa = dawn_root_domain.head.adt_allocs +
                DAWN_ATOMIC_LOAD_RELAXED(&dawn_rc_stats_retired.adt_allocs);
  fprintf(stderr, "rc-contract: adt allocs %llu\n", (unsigned long long)aa);
#endif
}

#ifndef __wasi__
static void dawn_rt_register_atexit_once(void) {
  if (getenv("DAWN_RC_STATS") != NULL) {
    atexit(dawn_rc_stats_dump);
  }
  /* Register after the stats reporter so LIFO exit order releases the
   * intentional process-lifetime root before the reporter runs. */
  atexit(dawn_reactor_state_clear);
}
#endif

#ifndef __wasi__
/* See the SIGPIPE note in dawn_rt_init. */
static void dawn_on_sigpipe(int sig) { (void)sig; }
#endif

void dawn_rt_init(int argc, char **argv) {
  dawn_argc = argc;
  dawn_argv = argv;
  /* stdout is compared byte for byte against the JVM backend by the
   * differential harness, so it must not be reordered by buffering
   * when stdout is a pipe and stderr is not. */
  setvbuf(stdout, NULL, _IOFBF, 1 << 16);
#ifndef __wasi__
  /* A closed stdout is not the end of the program. On the JVM backend
   * `print` and `println` go through System.out, a PrintStream, which catches
   * the IOException a write to a closed pipe raises, records it for
   * `checkError` (which nothing calls) and carries on; HotSpot handles SIGPIPE
   * itself so the signal never ends the process. So `prog | head -1` runs the
   * JVM program to its end and exits 0. Native used to die of SIGPIPE at the
   * first flush after `head` left (exit 141), skipping whatever came next.
   *
   * With the signal handled, the write fails with EPIPE, stdio sets the
   * stream's error flag, and that is all: the print functions below never
   * look at the flag, the same way PrintStream never throws it. Every later
   * flush fails the same way and costs one syscall.
   *
   * A do-nothing handler rather than SIG_IGN, because the two differ for a
   * child: an ignored signal stays ignored across exec, a caught one goes
   * back to the default. `io.run`'s children (posix_spawn below) must get the
   * default, as children of the JVM do, or `yes | head` run from a Dawn
   * program would never end. SA_RESTART keeps the handler from turning an
   * unrelated blocking call into EINTR. */
  {
    struct sigaction pipe_sa;
    memset(&pipe_sa, 0, sizeof pipe_sa);
    pipe_sa.sa_handler = dawn_on_sigpipe;
    sigemptyset(&pipe_sa.sa_mask);
    pipe_sa.sa_flags = SA_RESTART;
    sigaction(SIGPIPE, &pipe_sa, NULL);
  }
#endif
  /* Read at run time rather than compiled in, so one binary can be run both
   * ways. Rebuilding to switch would change the layout, which is the variable
   * the mode exists to hold still (plan 6 R3). */
  dawn_rc_leak = getenv("DAWN_RC_LEAK") != NULL;
  /* A reactor enters this function once per turn. Register each process-exit
   * observer once, both to bound the atexit table and to keep the retained
   * root's cleanup later (therefore earlier in LIFO order) than every report. */
#ifdef __wasi__
  if (getenv("DAWN_RC_STATS") != NULL && !dawn_rc_stats_registered) {
    atexit(dawn_rc_stats_dump);
    dawn_rc_stats_registered = 1;
  }
  if (getenv("DAWN_RC_BALANCE") != NULL && !dawn_wasi_balance_registered) {
    atexit(dawn_wasi_balance_dump);
    dawn_wasi_balance_registered = 1;
  }
  if (!dawn_reactor_cleanup_registered) {
    atexit(dawn_reactor_state_clear);
    dawn_reactor_cleanup_registered = 1;
  }
#else
  pthread_once(&dawn_rt_atexit_once, dawn_rt_register_atexit_once);
#endif
}

#ifdef __wasi__
int dawn_rt_main(int argc, char **argv, void (*entry)(void)) {
  /* No pthread here, and no substitute either: the wasm call stack belongs
   * to the engine, so a DAWN_STACK_BYTES thread has no equivalent. Deep
   * recursion on this target is a recorded limit (the native fallback below
   * would print its warning on every run, which is noise, not a message --
   * the warning exists for a big stack that unexpectedly failed to appear,
   * and here one was never on offer). */
  dawn_rt_init(argc, argv);
  entry();
  return 0;
}
#else
/* See dawn_rt.h: the entry point runs on a DAWN_STACK_BYTES stack, not on
 * whatever the OS gave the main thread. Held in a static because casting an
 * object pointer to a function pointer is not conforming C, only POSIX. */
static void (*dawn_entry_fn)(void);

static void *dawn_stack_thread(void *unused) {
  (void)unused;
  dawn_entry_fn();
  return NULL;
}

int dawn_rt_main(int argc, char **argv, void (*entry)(void)) {
  pthread_attr_t at;
  pthread_t th;
  dawn_rt_init(argc, argv);
  dawn_entry_fn = entry;
  if (pthread_attr_init(&at) == 0) {
    int ok = pthread_attr_setstacksize(&at, DAWN_STACK_BYTES) == 0 &&
             pthread_create(&th, &at, dawn_stack_thread, NULL) == 0;
    pthread_attr_destroy(&at);
    if (ok) {
      pthread_join(th, NULL);
      return 0;
    }
  }
  /* Run anyway rather than refuse to start -- but say so, because the whole
   * point of the big stack is that the failure it prevents is silent. */
  fputs("dawn: no big stack; deep recursion may crash without a message\n",
        stderr);
  entry();
  return 0;
}
#endif

static void *dawn_alloc(size_t n) {
  void *p = malloc(n);
  if (p == NULL) {
    fputs("dawn: out of memory\n", stderr);
    exit(1);
  }
  return p;
}

/* Every heap object is born with one reference: the one the caller is holding
 * when the constructor returns. */
static void dawn_hdr_init(dawn_hdr *h, int32_t kind) {
  h->rc = 1;
  h->kind = kind;
  DAWN_LEDGER_BIRTH();
}

dawn_str dawn_str_empty_obj = {{DAWN_IMMORTAL, DAWN_K_STR}, 0, ""};

dawn_str *dawn_str_new(int64_t len) {
  dawn_str *s = (dawn_str *)dawn_alloc(sizeof(dawn_str) + (size_t)len + 1);
  dawn_hdr_init(&s->h, DAWN_K_STR);
  s->len = len;
  s->p = (const char *)(s + 1);
  /* not part of the value (len is authoritative), but an ABI promise: the
   * seams that hand `p` to a C library, dawn_ffi.h's dawn_ffi_cstr first */
  ((char *)(s + 1))[len] = '\0';
  return s;
}

dawn_str *dawn_str_copy(const char *p, int64_t n) {
  dawn_str *s = dawn_str_new(n);
  if (n > 0) memcpy(dawn_str_data(s), p, (size_t)n);
  return s;
}

/* Trim a just-built string to its measured length, for the producers whose
 * worst case is known but whose exact size is not worth a second pass. The
 * block may move, so only the builder's own reference may exist yet. */
static dawn_str *dawn_str_shrink(dawn_str *s, int64_t len) {
  dawn_str *r = (dawn_str *)realloc(s, sizeof(dawn_str) + (size_t)len + 1);
  if (r == NULL) {
    fputs("dawn: out of memory\n", stderr);
    exit(1);
  }
  r->len = len;
  r->p = (const char *)(r + 1);
  ((char *)(r + 1))[len] = '\0';
  return r;
}

/* `dawn_adt_allocs` lives in `dawn_domain_head` under DAWN_RC_CONTRACT. */

dawn_adt *dawn_adt_new(int32_t tag, int32_t nfields, uint64_t mask) {
#ifdef DAWN_RC_CONTRACT
  dawn_adt_allocs++;
#endif
  dawn_adt *a =
      (dawn_adt *)dawn_alloc(sizeof(dawn_adt) + (size_t)nfields * sizeof(dawn_slot));
  dawn_hdr_init(&a->h, DAWN_K_ADT);
  a->tag = tag;
  a->nfields = nfields;
  a->ptrmask.narrow = mask;
  return a;
}

/* See dawn_rt.h: one immortal object per tag for the field-less
 * constructors. The initialiser is written by doubling because 256 rows
 * differing only in a constant are not worth 256 lines, and the `+ n` inside
 * each row is what makes a row know its own tag. */
_Static_assert(sizeof(dawn_adt0_cell) == sizeof(dawn_adt),
               "dawn_adt0_cell must be a dawn_adt with the tail cut off");
_Static_assert(offsetof(dawn_adt0_cell, tag) == offsetof(dawn_adt, tag),
               "dawn_adt0_cell.tag must sit where dawn_adt.tag sits");
_Static_assert(offsetof(dawn_adt0_cell, nfields) == offsetof(dawn_adt, nfields),
               "dawn_adt0_cell.nfields must sit where dawn_adt.nfields sits");
_Static_assert(offsetof(dawn_adt0_cell, ptrmask) == offsetof(dawn_adt, ptrmask),
               "dawn_adt0_cell.ptrmask must sit where dawn_adt.ptrmask sits");

#define DAWN_ADT0_ROW(t) {{DAWN_IMMORTAL, DAWN_K_ADT}, (t), 0, {0}}
#define DAWN_ADT0_2(t) DAWN_ADT0_ROW(t), DAWN_ADT0_ROW((t) + 1)
#define DAWN_ADT0_4(t) DAWN_ADT0_2(t), DAWN_ADT0_2((t) + 2)
#define DAWN_ADT0_8(t) DAWN_ADT0_4(t), DAWN_ADT0_4((t) + 4)
#define DAWN_ADT0_16(t) DAWN_ADT0_8(t), DAWN_ADT0_8((t) + 8)
#define DAWN_ADT0_32(t) DAWN_ADT0_16(t), DAWN_ADT0_16((t) + 16)
#define DAWN_ADT0_64(t) DAWN_ADT0_32(t), DAWN_ADT0_32((t) + 32)
#define DAWN_ADT0_128(t) DAWN_ADT0_64(t), DAWN_ADT0_64((t) + 64)
#define DAWN_ADT0_256(t) DAWN_ADT0_128(t), DAWN_ADT0_128((t) + 128)

_Static_assert(DAWN_ADT0_TAGS == 256, "the doubling initialiser below writes 256 rows");
dawn_adt0_cell dawn_adt0_table[DAWN_ADT0_TAGS] = {DAWN_ADT0_256(0)};
/* `dawn_adt0_hits` and `dawn_adt0_missed` live in `dawn_domain_head`. */

dawn_adt *dawn_adt_new_wide(int32_t tag, int32_t nfields, const uint64_t *mask) {
#ifdef DAWN_RC_CONTRACT
  dawn_adt_allocs++;
#endif
  dawn_adt *a =
      (dawn_adt *)dawn_alloc(sizeof(dawn_adt) + (size_t)nfields * sizeof(dawn_slot));
  dawn_hdr_init(&a->h, DAWN_K_ADT);
  a->tag = tag;
  a->nfields = nfields;
  a->ptrmask.wide = mask;
  return a;
}

/* ---- reset and reuse for ADT nodes (docs/perceus-reuse-design.md 4.2) ----
 *
 * `reset` is `drop` that keeps the block. A node the program is done with and
 * is about to rebuild at the same size does not have to go back to the
 * allocator and come out again: if nobody else holds it, release its children
 * and hand the block over as a token for the constructor that follows.
 *
 * The token is a legal, field-less ADT: the mask is cleared before the
 * children are released, so at any instant from here to the `reuse`, dropping
 * it (a panic caught by `catch_fault` unwinds the frame that holds it) frees
 * the shell and nothing twice. That one property is why the token needs no
 * special case in drop, in LeakSanitizer, or in the effect-handler frames.
 *
 * Why these refusals fall back to a plain drop, answering NULL:
 *   rc != 1      shared, or immortal (the field-less singletons, whose count
 *                is DAWN_IMMORTAL): writing into it would be visible to
 *                another holder, or would rewrite a static;
 *   dawn_rc_leak counts only grow under --rc=leak, so rc == 1 proves nothing
 *                about uniqueness (the same guard `dawn_array_with` has);
 *   nfields > 64 the mask is a pointer into static data, and reuse would have
 *                to swap it; wide nodes do not take part.
 *
 * Counted on the DAWN_RC_STATS line, because the win is an allocation that
 * did not happen and an absence needs a number. A reset that finds no
 * constructor to give its token to is not counted: only `reuse` knows, and it
 * counts a token of the wrong field count as a miss. */
/* `dawn_adt_reuse_*` and `dawn_adt_steal_*` live in `dawn_domain_head`. */

#ifdef DAWN_REUSE_POISON
/* Test builds only. Every slot of a reset node is overwritten with a word no
 * valid pointer or count can be (non-canonical on x86-64 and AArch64), so a
 * read of a field after the reset that should have preceded it faults at once.
 * AddressSanitizer cannot say it: the block stays allocated, which is the
 * whole point of reuse. */
#define DAWN_REUSE_POISON_WORD ((void *)UINT64_C(0xdeaddeaddeaddead))
#endif

static bool dawn_mask_bit(const dawn_mask *m, int32_t n, int32_t i);

/* One body for both entry points, so a refusal added to one cannot be missing
 * from the other. `stolen` is the set of pointer fields (bit i is field i) the
 * caller read out WITHOUT a count just before the call
 * (docs/perceus-reuse-design.md 10), which is the dup the generated code used
 * to make and the release of the same field that this function used to make,
 * both gone: when the node is unique those references already belong to the
 * caller, so they are the one set of fields the release below skips. Every
 * other pointer field is released as it always was, and the mask is cleared
 * first for the same reason.
 *
 * When the node is not unique the caller's read was a loan from a node that
 * stays alive, so it takes the count it skipped: the stolen fields are dup'd
 * (a slot the mask does not call a pointer was never counted by the dup this
 * replaces either) and the node is dropped like any other, answering NULL.
 * With nothing stolen that path is the plain drop it always was. Nothing in
 * either path calls out but `dawn_drop` and `dawn_dup`, which do not panic, so
 * no unwind can see a reference both in a caller's slot and in the node. */
static inline dawn_adt *dawn_adt_reset_masked(dawn_adt *a, uint64_t stolen) {
  if (a == NULL) {
    /* a slot that was declared but never assigned on this path; the plain
     * drop of the same slot is a no-op too */
    return NULL;
  }
  if (!dawn_rc_leak && a->h.rc == 1 && a->h.kind == DAWN_K_ADT && a->nfields <= 64) {
    uint64_t mask = a->ptrmask.narrow;
    a->ptrmask.narrow = 0;
    mask &= ~stolen;
    for (int32_t i = 0; i < a->nfields; i++) {
      if (((mask >> (unsigned)i) & UINT64_C(1)) != 0) {
        dawn_drop(a->fields[i].p);
      }
#ifdef DAWN_REUSE_POISON
      a->fields[i].p = DAWN_REUSE_POISON_WORD;
#endif
    }
    if (stolen != 0) { dawn_adt_steal_unique++; }
    return a;
  }
  if (stolen != 0) {
    for (int32_t i = 0; i < a->nfields && i < 64; i++) {
      if (((stolen >> (unsigned)i) & UINT64_C(1)) != 0 && dawn_mask_bit(&a->ptrmask, a->nfields, i)) {
        dawn_dup(a->fields[i].p);
      }
    }
    dawn_adt_steal_shared++;
  }
  dawn_drop(a);
  return NULL;
}

dawn_adt *dawn_adt_reset(dawn_adt *a) { return dawn_adt_reset_masked(a, 0); }

dawn_adt *dawn_adt_reset_steal(dawn_adt *a, uint64_t stolen) {
  return dawn_adt_reset_masked(a, stolen);
}

dawn_adt *dawn_adt_reuse(dawn_adt *tok, int32_t tag, int32_t nfields, uint64_t mask) {
  /* A token of another field count is not an error: the compiler pairs by
   * type, and a type with constructors of several widths hands a token from
   * one to a build of another. The block is the wrong size for it (the slab
   * class may differ), so it goes back and the build allocates. */
  if (tok == NULL || tok->nfields != nfields) {
    dawn_drop(tok);
    dawn_adt_reuse_missed++;
    return dawn_adt_new(tag, nfields, mask);
  }
  dawn_adt_reuse_taken++;
  tok->tag = tag;
  tok->nfields = nfields;
  tok->ptrmask.narrow = mask;
  return tok;
}

dawn_clo *dawn_clo_new(void *fn, int32_t ncap, uint64_t mask) {
  dawn_clo *c =
      (dawn_clo *)dawn_alloc(sizeof(dawn_clo) + (size_t)ncap * sizeof(dawn_slot));
  dawn_hdr_init(&c->h, DAWN_K_CLO);
  c->fn = fn;
  c->ncap = ncap;
  c->capmask.narrow = mask;
  return c;
}

dawn_clo *dawn_clo_new_wide(void *fn, int32_t ncap, const uint64_t *mask) {
  dawn_clo *c =
      (dawn_clo *)dawn_alloc(sizeof(dawn_clo) + (size_t)ncap * sizeof(dawn_slot));
  dawn_hdr_init(&c->h, DAWN_K_CLO);
  c->fn = fn;
  c->ncap = ncap;
  c->capmask.wide = mask;
  return c;
}

/* Dictionaries are outside reference counting by design (perceus-design.md
 * 3): no header, never freed. An argument-carrying dictionary is built here
 * at run time and lives forever, so LeakSanitizer is told it is owned --
 * without this, leak detection on the corpus (the whole point of counting
 * strings) would drown in reports about a decided design. The interning
 * table below is owned for the same reason and in the same sense: reachable
 * for the life of the process, not lost. */
#if DAWN_ASAN
#include <sanitizer/lsan_interface.h>
#define DAWN_LSAN_OWN(p) __lsan_ignore_object(p)
#else
#define DAWN_LSAN_OWN(p) ((void)0)
#endif

/* One dictionary per (template, arguments), not one per call.
 *
 * Never freed and one per call is a leak in any program that does not exit:
 * a reactor turn over a `Node[Msg]` builds 28 of them, so a page clicked ten
 * thousand times holds ten thousand copies of the same 28 relations
 * (4KB/turn, measured on tea-dom's counter). Sharing them is sound because a
 * dictionary is a pure function of its inputs: nothing writes `slots` or
 * `args` after this function returns -- the assignment below is the only one
 * in the runtime or in emitted code -- and no caller compares dictionary
 * pointers for identity, so handing back the same address changes no answer.
 *
 * The key is the template's address plus the argument dictionaries'
 * addresses. Addresses rather than contents: two distinct templates with
 * identical slots stay distinct, which costs a duplicate and cannot make two
 * different relations collide. All the arguments are in the key, not just
 * the template, because a template with a type-variable body is a *family*;
 * that no program in this tree instantiates one twice with different
 * arguments is a fact about today's emitter rather than a contract, so
 * scripts/rc-contract holds the key to the family shape directly.
 *
 * The table is open addressed, never deletes, and doubles. It is bounded by
 * the instantiations a program has, which is a property of its types, so
 * what it holds plateaus where the old behaviour rose forever. Single
 * threaded for the reason the slab allocator is: only the thread
 * dawn_rt_main starts runs Dawn code. */
struct dawn_dict_entry {
  const dawn_dict *tmpl;
  dawn_dict *d;
};
/* `dawn_dict_tab`, `dawn_dict_cap`, and `dawn_dict_used` live in `dawn_domain`. */

static size_t dawn_dict_mix(size_t h, size_t x) {
  h ^= x + (size_t)0x9e3779b9u + (h << 6) + (h >> 2);
  return h;
}

static size_t dawn_dict_hash(const dawn_dict *tmpl, int32_t nargs,
                             dawn_dict *const *args) {
  size_t h = dawn_dict_mix((size_t)0, (size_t)(uintptr_t)tmpl);
  h = dawn_dict_mix(h, (size_t)nargs);
  for (int32_t i = 0; i < nargs; i++) {
    h = dawn_dict_mix(h, (size_t)(uintptr_t)args[i]);
  }
  return h;
}

static bool dawn_dict_same(const dawn_dict_entry *e, const dawn_dict *tmpl,
                           int32_t nargs, dawn_dict *const *args) {
  if (e->tmpl != tmpl || e->d->nargs != nargs) return false;
  for (int32_t i = 0; i < nargs; i++) {
    if (e->d->args[i] != args[i]) return false;
  }
  return true;
}

static void dawn_dict_grow(void) {
  size_t cap = dawn_dict_cap == 0 ? 64 : dawn_dict_cap * 2;
  dawn_dict_entry *tab = (dawn_dict_entry *)dawn_alloc(cap * sizeof *tab);
  memset(tab, 0, cap * sizeof *tab);
  if (dawn_dom->domain_id == 0) {
    DAWN_LSAN_OWN(tab);
  }
  for (size_t i = 0; i < dawn_dict_cap; i++) {
    dawn_dict_entry e = dawn_dict_tab[i];
    if (e.d == NULL) continue;
    size_t j = dawn_dict_hash(e.tmpl, e.d->nargs, e.d->args) & (cap - 1);
    while (tab[j].d != NULL) j = (j + 1) & (cap - 1);
    tab[j] = e;
  }
  free(dawn_dict_tab);
  dawn_dict_tab = tab;
  dawn_dict_cap = cap;
}

dawn_dict *dawn_dict_new(const dawn_dict *tmpl, int32_t nargs, ...) {
  dawn_dict *args[DAWN_DICT_MAX];
  va_list ap;
  va_start(ap, nargs);
  for (int32_t i = 0; i < nargs; i++) {
    args[i] = va_arg(ap, dawn_dict *);
  }
  va_end(ap);

  if ((dawn_dict_used + 1) * 2 > dawn_dict_cap) dawn_dict_grow();
  size_t mask = dawn_dict_cap - 1;
  size_t j = dawn_dict_hash(tmpl, nargs, args) & mask;
  while (dawn_dict_tab[j].d != NULL) {
    if (dawn_dict_same(&dawn_dict_tab[j], tmpl, nargs, args)) {
      return dawn_dict_tab[j].d;
    }
    j = (j + 1) & mask;
  }

  dawn_dict *d = (dawn_dict *)dawn_alloc(sizeof(dawn_dict));
  if (dawn_dom->domain_id == 0) {
    DAWN_LSAN_OWN(d);
  }
  *d = *tmpl;
  d->nargs = nargs;
  for (int32_t i = 0; i < nargs; i++) {
    d->args[i] = args[i];
  }
  dawn_dict_tab[j].tmpl = tmpl;
  dawn_dict_tab[j].d = d;
  dawn_dict_used++;
  return d;
}

static dawn_box *dawn_box_new(void) {
  dawn_box *b = (dawn_box *)dawn_alloc(sizeof(dawn_box));
  dawn_hdr_init(&b->h, DAWN_K_BOX);
  return b;
}

dawn_box *dawn_box_int_heap(int64_t v) {
  dawn_box *s = dawn_box_new();
  s->val.i = v;
  return s;
}

dawn_box *dawn_box_float(double v) {
  dawn_box *s = dawn_box_new();
  s->val.f = v;
  return s;
}

/* See the header: one immortal object for every boxed Unit. */
dawn_box dawn_unit_box_obj = {{DAWN_IMMORTAL, DAWN_K_BOX}, {.u = DAWN_UNIT}};

dawn_box *dawn_box_unit(dawn_unit v) {
  /* Unit has one value, so `v` carries nothing the shared object does not
   * already say. Taken by parameter anyway because a call site may have
   * computed it (an adapter boxes the result of the body it just called), and
   * C evaluates that argument whether this reads it or not. */
  (void)v;
  return dawn_unit_box;
}


/* Read a box out and release it in one move. These are for the one place a
 * box exists that no Core node owns: the erased call boundary. A dynamic
 * call's adapter boxes its scalar result for the caller, and the caller boxes
 * scalar arguments for the adapter -- in both directions the box is invisible
 * to the RC pass (it sees a call typed Int, not the void* underneath), so the
 * reader is the only party who can free it. Slot reads the pass CAN see
 * (CUnbox of an ADT field) borrow instead and must not come through here. */
int64_t dawn_unbox_int_heap(void *b) {
  int64_t v = ((dawn_box *)b)->val.i;
  dawn_drop(b);
  return v;
}

double dawn_unbox_float(void *b) {
  double v = ((dawn_box *)b)->val.f;
  dawn_drop(b);
  return v;
}

dawn_unit dawn_unbox_unit(void *b) {
  dawn_unit v = ((dawn_box *)b)->val.u;
  dawn_drop(b);
  return v;
}


/* ---- reference counting (docs/perceus-design.md) ---- */

bool dawn_rc_leak = false;

#ifndef DAWN_RT_INLINE_RC
void *dawn_dup(void *p) {
  if ((p == NULL) | dawn_is_imm(p)) {
    return p;
  }
  dawn_hdr *h = (dawn_hdr *)p;
  if (h->rc != DAWN_IMMORTAL) {
    h->rc++;
  }
  return p;
}
#endif

bool dawn_is_unique(const void *p) {
  return p != NULL && !dawn_is_imm(p) && ((const dawn_hdr *)p)->rc == 1;
}

/* Bit i of a field mask. Narrow masks live in the object; wider ones point at
 * a static array the emitter wrote, and 64 is the discriminator. */
static bool dawn_mask_bit(const dawn_mask *m, int32_t n, int32_t i) {
  if (n <= 64) {
    return ((m->narrow >> (unsigned)i) & UINT64_C(1)) != 0;
  }
  return ((m->wide[i >> 6] >> (unsigned)(i & 63)) & UINT64_C(1)) != 0;
}

/* The work list `dawn_drop` walks instead of recursing. It starts on the C
 * stack and only reaches the heap for structures deeper than 32 -- which a
 * persistent vector or a HAMT certainly is, and which C recursion certainly
 * cannot take at the sizes std reaches. */
#define DAWN_WS_INLINE 32

typedef struct {
  void **items;
  size_t len;
  size_t cap;
  void *inline_items[DAWN_WS_INLINE];
} dawn_ws;

static void dawn_ws_init(dawn_ws *s) {
  s->items = s->inline_items;
  s->len = 0;
  s->cap = DAWN_WS_INLINE;
}

static void dawn_ws_push(dawn_ws *s, void *p) {
  if ((p == NULL) | dawn_is_imm(p)) {
    return;
  }
  if (s->len == s->cap) {
    size_t cap = s->cap * 2;
    void **grown = (void **)dawn_alloc(cap * sizeof(void *));
    memcpy(grown, s->items, s->len * sizeof(void *));
    if (s->items != s->inline_items) {
      free(s->items);
    }
    s->items = grown;
    s->cap = cap;
  }
  s->items[s->len++] = p;
}

static void dawn_ws_free(dawn_ws *s) {
  if (s->items != s->inline_items) {
    free(s->items);
  }
}

/* See dawn_rt.h. The same traversal `dawn_drop` does, minus the freeing: one
 * work list, the same per-kind child rules, so a kind that gains children has
 * one place to gain them in both walks. `dawn_rc_leak` is not consulted --
 * that mode turns releases off, and this is not a release; the constant has to
 * be immortal in both modes or `dawn_is_unique` answers differently in one of
 * them. */
void dawn_immortal(void *p) {
  dawn_ws s;
  dawn_ws_init(&s);
  dawn_ws_push(&s, p);
  while (s.len > 0) {
    void *q = s.items[--s.len];
    dawn_hdr *h = (dawn_hdr *)q;
    if (h->rc == DAWN_IMMORTAL) {
      continue; /* already out of the ledger; string literals end here */
    }
    h->rc = DAWN_IMMORTAL;
    DAWN_LEDGER_DEATH(); /* out of the ledger for good, not a leak */
    switch (h->kind) {
      case DAWN_K_ADT: {
        dawn_adt *a = (dawn_adt *)q;
        for (int32_t i = 0; i < a->nfields; i++) {
          if (dawn_mask_bit(&a->ptrmask, a->nfields, i)) {
            dawn_ws_push(&s, a->fields[i].p);
          }
        }
        break;
      }
      case DAWN_K_CLO: {
        dawn_clo *c = (dawn_clo *)q;
        for (int32_t i = 0; i < c->ncap; i++) {
          if (dawn_mask_bit(&c->capmask, c->ncap, i)) {
            dawn_ws_push(&s, c->caps[i].p);
          }
        }
        break;
      }
      case DAWN_K_ARRAY:
        dawn_ws_push(&s, ((dawn_array *)q)->buf);
        break;
      case DAWN_K_ARRAY_BUF: {
        dawn_array_buf *b = (dawn_array_buf *)q;
        for (int32_t i = 0; i < b->high; i++) {
          dawn_ws_push(&s, b->data[i]);
        }
        break;
      }
      case DAWN_K_BOX:
      case DAWN_K_BYTES:
      case DAWN_K_STR:
      case DAWN_K_I64BUF:
      case DAWN_K_F64BUF:
        break; /* no counted children */
      default:
        fprintf(stderr, "dawn: immortal of an unheaded pointer (kind %d)\n", h->kind);
        exit(1);
    }
  }
  dawn_ws_free(&s);
}

/* An activation of a control handler releases the frames it is holding
 * suspended before its own struct goes, and that runs on another stack; see
 * "one-shot resumption" below. Declared here because the walk is above it. */
#ifndef __wasi__
static void dawn_ctl_dispose(void *p);
#endif

/* With -DDAWN_RT_INLINE_RC this is the cold half of `dawn_drop` (dawn_rt.h
 * holds the inline fast path); without it, the whole of it. Either way it
 * keeps the original body, fast-path test included, so a caller that reaches
 * it directly behaves the same. */
#ifdef DAWN_RT_INLINE_RC
void dawn_drop_slow(void *p) {
#else
void dawn_drop(void *p) {
#endif
  if (dawn_rc_leak | (p == NULL) | dawn_is_imm(p)) {
    return;
  }
  /* Fast path: on scan-shaped code nearly every drop is decrement-only (the
   * lexer corpus measured 12M drops to 28 frees), and the work-list setup is
   * most of what those drops cost. rc > 1 means nothing dies and no child is
   * visited, so decrement and return. Immortal headers return here too --
   * DAWN_IMMORTAL reads as a large rc, so the guard keeps them unwritten.
   * rc <= 0 and rc == 1 fall through to the walk below, which already owns
   * the misuse diagnostic and the release. */
  {
    dawn_hdr *h0 = (dawn_hdr *)p;
    if (h0->rc > 1) {
      if (h0->rc != DAWN_IMMORTAL) {
        h0->rc--;
      }
      return;
    }
  }
  dawn_ws s;
  dawn_ws_init(&s);
  dawn_ws_push(&s, p);
  while (s.len > 0) {
    void *q = s.items[--s.len];
    dawn_hdr *h = (dawn_hdr *)q;
    if (h->rc == DAWN_IMMORTAL) {
      continue;
    }
    if (h->rc <= 0) {
      fprintf(stderr, "dawn: drop of a value with rc=%d (kind %d)\n", h->rc, h->kind);
      exit(1);
    }
    if (--h->rc > 0) {
      continue;
    }
    switch (h->kind) {
      case DAWN_K_ADT: {
        dawn_adt *a = (dawn_adt *)q;
        for (int32_t i = 0; i < a->nfields; i++) {
          if (dawn_mask_bit(&a->ptrmask, a->nfields, i)) {
            dawn_ws_push(&s, a->fields[i].p);
          }
        }
        break;
      }
      case DAWN_K_CLO: {
        dawn_clo *c = (dawn_clo *)q;
        for (int32_t i = 0; i < c->ncap; i++) {
          if (dawn_mask_bit(&c->capmask, c->ncap, i)) {
            dawn_ws_push(&s, c->caps[i].p);
          }
        }
        break;
      }
      case DAWN_K_ARRAY:
        dawn_ws_push(&s, ((dawn_array *)q)->buf);
        break;
      case DAWN_K_ARRAY_BUF: {
        /* to `high`, not `len`: `len` is one version's length, `high` is every
         * slot this buffer ever handed out, which is what it actually holds */
        dawn_array_buf *b = (dawn_array_buf *)q;
        for (int32_t i = 0; i < b->high; i++) {
          dawn_ws_push(&s, b->data[i]);
        }
        free(b->data);
        break;
      }
      case DAWN_K_BOX:
        break; /* a scalar; a reference never went through a box */
      case DAWN_K_BYTES:
        /* every constructor allocates the buffer fresh, so it goes with the
         * struct -- the leaked-by-contract era ended with counted strings */
        free((void *)((dawn_bytes *)q)->p);
        break;
      case DAWN_K_STR:
        break; /* one block: the bytes sit right after the header */
      case DAWN_K_I64BUF:
      case DAWN_K_F64BUF:
        break; /* one block, and the elements are plain numbers */
#ifndef __wasi__
      case DAWN_K_CTL:
        /* Not pushed onto the work list like every other child: the frames
         * this holds have to be unwound on their own stack, and their drops
         * run there rather than here. */
        dawn_ctl_dispose(q);
        break;
#endif
      default:
        fprintf(stderr, "dawn: drop of an unheaded pointer (kind %d)\n", h->kind);
        exit(1);
    }
    DAWN_LEDGER_DEATH();
    free(q);
  }
  dawn_ws_free(&s);
}

dawn_adt *dawn_some(void *boxed) {
  dawn_adt *a = dawn_adt_new(DAWN_TAG_SOME, 1, DAWN_MASK_ONE_BOXED);
  a->fields[0].p = boxed;
  return a;
}

/* The runtime's own `None`, through the same shared object emitted code
 * takes: field-less is field-less whoever builds it. */
dawn_adt *dawn_none(void) { return dawn_adt0(DAWN_TAG_NONE); }

static dawn_adt *dawn_ok(void *boxed) {
  dawn_adt *a = dawn_adt_new(DAWN_TAG_OK, 1, DAWN_MASK_ONE_BOXED);
  a->fields[0].p = boxed;
  return a;
}

static dawn_adt *dawn_err(void *boxed) {
  dawn_adt *a = dawn_adt_new(DAWN_TAG_ERR, 1, DAWN_MASK_ONE_BOXED);
  a->fields[0].p = boxed;
  return a;
}

/* System.out is a PrintStream with autoFlush on, and its rule is exactly
 * this: `print` flushes when what it wrote contains a newline, `println`
 * always does. Copying the rule rather than the buffering mode is what makes
 * a native program that talks a line-framed protocol -- an LSP server over
 * stdio, a REPL prompting before a read -- answer its peer instead of sitting
 * on a 64 KiB buffer until exit. Measured, 200k println into a pipe: 0.040 s
 * before, 0.11 s after -- 0.35 us a line, and it buys `dawnc lsp` answering
 * an editor at all rather than at exit. It is also the price the JVM backend
 * has always paid, which is the point: this is a contract, not a tuning
 * knob. Bulk output is unaffected: one `print` of a whole C translation unit
 * still flushes once. */
dawn_unit dawn_io_print(dawn_str *s) {
  if (s->len > 0) {
    fwrite(s->p, 1, (size_t)s->len, stdout);
    if (memchr(s->p, '\n', (size_t)s->len) != NULL) {
      fflush(stdout);
    }
  }
  return DAWN_UNIT;
}

dawn_unit dawn_io_println(dawn_str *s) {
  if (s->len > 0) {
    fwrite(s->p, 1, (size_t)s->len, stdout);
  }
  fputc('\n', stdout);
  fflush(stdout);
  return DAWN_UNIT;
}

/* stdout is block-buffered here (dawn_rt_init) and stderr is not, so the two
 * would interleave in the wrong order if a program used both. Flushing stdout
 * before writing stderr is what System.err's autoflush gets for free. */
dawn_unit dawn_io_eprint(dawn_str *s) {
  fflush(stdout);
  if (s->len > 0) {
    fwrite(s->p, 1, (size_t)s->len, stderr);
  }
  return DAWN_UNIT;
}

dawn_unit dawn_io_eprintln(dawn_str *s) {
  dawn_io_eprint(s);
  fputc('\n', stderr);
  return DAWN_UNIT;
}

/* Raw bytes on stdout, for a response that is not text (an HTTP exchange's
 * wire, an image). They go through the same stdio buffer `print` uses, so a
 * program mixing the two keeps its order; no newline is inspected, so nothing
 * flushes here -- `dawn_io_flush_stdout` is the one that does, and the normal
 * end of the process (exit flushes stdio) is the last. A write error is not
 * reported, as for `print` (the SIGPIPE note in dawn_rt_init). */
dawn_unit dawn_io_write_stdout(const dawn_bytes *b) {
  if (b->len > 0) {
    fwrite(b->p, 1, (size_t)b->len, stdout);
  }
  return DAWN_UNIT;
}

dawn_unit dawn_io_flush_stdout(void) {
  fflush(stdout);
  return DAWN_UNIT;
}

/* Set by the three places the process ends on purpose: an uncaught panic, an
 * uncaught fault, and `io.exit` just below. It suppresses the
 * live-continuation report at exit (dawn_ctl_report, see "one-shot
 * resumption"): a program that has already said why it is ending, or that
 * asked for a status, must not have that overridden by a second line about
 * what it was holding on the way out. Defined here rather than beside the
 * report because `dawn_io_exit` is the earliest of the three writers. */
/* `dawn_ctl_dying` lives in `struct dawn_domain`. */

dawn_unit dawn_io_exit(int64_t code) {
  /* the arm that calls this may be a `ctl` handler arm holding a suspended
   * continuation; the report at exit must not turn a requested status into 70 */
  dawn_ctl_dying = true;
  /* exit() flushes stdio, which the block buffering above makes load-bearing */
  exit((int)code);
}

dawn_str *dawn_str_concat(dawn_str *a, dawn_str *b) {
  /* the shortcut hands back a value the caller will own; its own reference
   * to the operand still stands, so the result needs one of its own */
  if (a->len == 0) return (dawn_str *)dawn_dup(b);
  if (b->len == 0) return (dawn_str *)dawn_dup(a);
  dawn_str *r = dawn_str_new(a->len + b->len);
  char *buf = dawn_str_data(r);
  memcpy(buf, a->p, (size_t)a->len);
  memcpy(buf + a->len, b->p, (size_t)b->len);
  return r;
}

bool dawn_str_eq(dawn_str *a, dawn_str *b) {
  if (a->len != b->len) return false;
  if (a->len == 0) return true;
  return memcmp(a->p, b->p, (size_t)a->len) == 0;
}

dawn_str *dawn_str_of_int(int64_t v) {
  char buf[32];
  int n = snprintf(buf, sizeof buf, "%lld", (long long)v);
  return dawn_str_copy(buf, (size_t)n);
}

dawn_str *dawn_str_of_bytes(const dawn_bytes *b) {
  /* A summary, not the contents: `Bytes` is one of the show scalars
   * (types.dawn's `show_scalars`) and the language renders it as `<N bytes>`.
   * That is what `dawn/rt/Show` answers for a `byte[]` on the JVM, and this
   * is the same rendering compiled for the other backend rather than a second
   * opinion about what a Bytes looks like. */
  char buf[32];
  int n = snprintf(buf, sizeof buf, "<%lld bytes>", (long long)b->len);
  return dawn_str_copy(buf, (size_t)n);
}

/* Static, not `dawn_str_lit`: the macro's storage is the enclosing block,
 * and a return hands the pointer out of it. */
static dawn_str dawn_true_str = {{DAWN_IMMORTAL, DAWN_K_STR}, 4, "true"};
static dawn_str dawn_false_str = {{DAWN_IMMORTAL, DAWN_K_STR}, 5, "false"};

dawn_str *dawn_str_of_bool(bool v) {
  return v ? &dawn_true_str : &dawn_false_str;
}

dawn_str *dawn_str_quote(dawn_str *s) {
  /* Worst case every byte doubles, plus the two quotes. Bytes above 0x7f are
   * copied through: the escapes are the five the JVM backend applies, and a
   * multi-byte code point has no continuation byte in that set. */
  dawn_str *r = dawn_str_new(2 * s->len + 2);
  char *buf = dawn_str_data(r);
  int64_t n = 0;
  buf[n++] = '"';
  for (int64_t i = 0; i < s->len; i++) {
    char c = s->p[i];
    switch (c) {
      case '\\': buf[n++] = '\\'; buf[n++] = '\\'; break;
      case '"': buf[n++] = '\\'; buf[n++] = '"'; break;
      case '\n': buf[n++] = '\\'; buf[n++] = 'n'; break;
      case '\t': buf[n++] = '\\'; buf[n++] = 't'; break;
      case '\r': buf[n++] = '\\'; buf[n++] = 'r'; break;
      default: buf[n++] = c; break;
    }
  }
  buf[n++] = '"';
  return dawn_str_shrink(r, n);
}

/* ---- hashing and ordering ------------------------------------------------
 *
 * Two currencies, on purpose (spec 3.5). `hash(String)` is Java's
 * String.hashCode, defined over UTF-16 code units, so native walks a string
 * the way the JVM sees it rather than the way it holds it. Everything in the
 * BMP -- CJK included -- is one unit either way; only astral code points
 * split into a surrogate pair, and that is the only case where the walks
 * differ. `cmp(String)` is *code point* order (RP-06), which for UTF-8 bytes
 * is plain memcmp -- hash deliberately did not follow the order's currency
 * change, since a hash only has to agree with `==`. */

/* Next UTF-16 code unit, or -1 at the end. `*i` is the byte cursor and
 * `*pending` carries the low surrogate a previous step left behind. */
static int32_t dawn_utf16_next(dawn_str *s, int64_t *i, int32_t *pending) {
  if (*pending >= 0) {
    int32_t u = *pending;
    *pending = -1;
    return u;
  }
  if (*i >= s->len) return -1;
  unsigned char c = (unsigned char)s->p[*i];
  uint32_t cp;
  int64_t n;
  if (c < 0x80) {
    cp = c;
    n = 1;
  } else if ((c & 0xE0) == 0xC0) {
    cp = c & 0x1Fu;
    n = 2;
  } else if ((c & 0xF0) == 0xE0) {
    cp = c & 0x0Fu;
    n = 3;
  } else {
    cp = c & 0x07u;
    n = 4;
  }
  /* a truncated sequence cannot come from a Dawn string; the clamp is only
   * so a malformed one reads no further than the buffer */
  if (*i + n > s->len) n = s->len - *i;
  for (int64_t k = 1; k < n; k++) {
    cp = (cp << 6) | ((unsigned char)s->p[*i + k] & 0x3Fu);
  }
  *i += n;
  if (cp >= 0x10000u) {
    cp -= 0x10000u;
    *pending = (int32_t)(0xDC00u + (cp & 0x3FFu));
    return (int32_t)(0xD800u + (cp >> 10));
  }
  return (int32_t)cp;
}

int64_t dawn_hash_int(int64_t v) {
  return (int32_t)((uint32_t)((uint64_t)v ^ ((uint64_t)v >> 32)));
}

int64_t dawn_hash_bool(bool v) { return v ? 1231 : 1237; }

int64_t dawn_hash_str(dawn_str *s) {
  int32_t h = 0;
  int64_t i = 0;
  int32_t pending = -1;
  for (;;) {
    int32_t u = dawn_utf16_next(s, &i, &pending);
    if (u < 0) break;
    h = (int32_t)((uint32_t)h * 31u + (uint32_t)u);
  }
  return h;
}

int64_t dawn_hash_bytes(const dawn_bytes *b) {
  /* java.util.Arrays.hashCode(byte[]): seed 1, h = 31*h + element, and the
   * element is a *signed* byte there. The same fold the structural hash of a
   * tuple or a union runs, so the one Dawn spells out and the one the runtime
   * owns are the same shape. */
  int32_t h = 1;
  for (int64_t i = 0; i < b->len; i++) {
    h = (int32_t)((uint32_t)h * 31u + (uint32_t)(int32_t)(int8_t)b->p[i]);
  }
  return h;
}

int64_t dawn_cmp_int(int64_t a, int64_t b) { return a < b ? -1 : (a > b ? 1 : 0); }

int64_t dawn_cmp_str(dawn_str *a, dawn_str *b) {
  /* Code point order, and only the sign: `cmp` contracts -1/0/1 (spec 3.5),
   * the magnitude is not a value a program may rely on. Comparing UTF-8
   * bytewise *is* comparing by code point -- the encoding was designed so --
   * and when one string is a prefix of the other the shorter one is smaller
   * in either currency, so the byte lengths settle it. */
  int64_t n = a->len < b->len ? a->len : b->len;
  int c = memcmp(a->p, b->p, (size_t)n);
  if (c != 0) return c < 0 ? -1 : 1;
  return a->len < b->len ? -1 : (a->len > b->len ? 1 : 0);
}

/* false < true (spec 3.5), the declaration order `derive Ord` gives any
 * two-constructor enum. */
int64_t dawn_cmp_bool(bool a, bool b) { return a == b ? 0 : (a ? 1 : -1); }

int64_t dawn_cmp_bytes(const dawn_bytes *a, const dawn_bytes *b) {
  /* Unsigned lexicographic, sign only: `dawn_cmp_str`'s algorithm, which is
   * already a byte order -- memcmp compares as unsigned char -- and a shared
   * prefix leaves the shorter one smaller. The JVM's answer is
   * Arrays.compareUnsigned folded to its sign, the same order. */
  int64_t n = a->len < b->len ? a->len : b->len;
  int c = n > 0 ? memcmp(a->p, b->p, (size_t)n) : 0;
  if (c != 0) return c < 0 ? -1 : 1;
  return a->len < b->len ? -1 : (a->len > b->len ? 1 : 0);
}

void dawn_idiv_zero(void) {
  dawn_panic(DAWN_LIT("Int division by zero"));
  __builtin_unreachable(); /* a panic unwinds; it never returns here */
}

void dawn_imod_zero(void) {
  dawn_panic(DAWN_LIT("Int modulo by zero"));
  __builtin_unreachable(); /* a panic unwinds; it never returns here */
}

int64_t dawn_int_of_float(double v) {
  /* `to_int` is the JVM's D2L, and D2L saturates: NaN is 0, and a value past
   * either end of the range is that end (JVMS 6.5 d2l). A plain `(int64_t)v`
   * is undefined for all three (C11 6.3.1.4), and on x86-64 `cvttsd2si`
   * answers INT64_MIN for all three -- so `to_int(0.0 / 0.0)` was 0 on the
   * JVM and INT64_MIN here.
   *
   * The bounds are compared in double, and 2^63 is written out rather than
   * spelled INT64_MAX: 2^63 is exactly representable and INT64_MAX is not, so
   * `(double)INT64_MAX` rounds *up* to 2^63 and a `v > (double)INT64_MAX`
   * test would let 2^63 itself through into the undefined cast. INT64_MIN is
   * exactly -2^63, so its end is inclusive. */
  if (v != v) return 0;
  if (v >= 9223372036854775808.0) return INT64_MAX;
  if (v <= -9223372036854775808.0) return INT64_MIN;
  return (int64_t)v;
}

/* Is this a pack node? The shape test both evidence primitives make, and the
 * whole reason they are runtime calls rather than emitted C.
 *
 * Three questions, and the first one carries it. `kind` separates a pack node
 * from the boxed Unit placeholder (DAWN_K_BOX) and from a string or a closure
 * that a widened slot might be carrying; the tag and field count then
 * separate it from another record that happens to be an ADT. Only the first
 * is strictly needed today -- a walk meets nothing but pack nodes, the
 * placeholder and NULL -- and the other two are here because "the pack is a
 * scope, not a transcript of a row" means a superset can be handed over, and
 * a cheap check that cannot go wrong is worth more than an argument that it
 * never has to. */
static bool dawn_ev_is_node(const void *p) {
  if (p == NULL || dawn_is_imm(p) || ((const dawn_hdr *)p)->kind != DAWN_K_ADT) {
    return false;
  }
  const dawn_adt *node = (const dawn_adt *)p;
  return node->tag == DAWN_TAG_EV_PACK && node->nfields == DAWN_EV_PACK_FIELDS;
}

/* A region's evidence key must survive generic forwarding and recursive
 * reentry. It is a routing token, never an identity stored on a buffer.
 * Stored per domain in `dawn_domain.scope_serial` (no cross-domain sharing). */
int64_t dawn_scope_new_key(void) {
#ifdef __wasi__
  uint64_t old = dawn_scope_serial;
  if (old == INT64_MAX) dawn_panic(DAWN_LIT("scope evidence key space exhausted"));
  dawn_scope_serial = old + 1;
  return (int64_t)(old + 1);
#else
  uint64_t old = dawn_scope_serial;
  if (old == INT64_MAX) dawn_panic(DAWN_LIT("scope evidence key space exhausted"));
  dawn_scope_serial = old + 1;
  return (int64_t)(old + 1);
#endif
}

/* The evidence-pack walk; see the header, and `types.ev_pack_adt` for the
 * contract it implements. */
void *dawn_ev_get(void *pack, int64_t key) {
  return dawn_ev_get_scoped(pack, key, 0);
}

void *dawn_ev_get_scoped(void *pack, int64_t key, int64_t scope) {
  void *p = pack;
  while (dawn_ev_is_node(p)) {
    dawn_adt *node = (dawn_adt *)p;
    if (node->fields[0].i == key && node->fields[3].i == scope) return node->fields[1].p;
    p = node->fields[2].p;
  }
  /* One unbroken literal on purpose: emitc's test reads this file out of
   * `rtsrc` and looks for `types.EV_MISS_MSG` in it, and C's adjacent-literal
   * concatenation would hide the text from that search. */
  dawn_panic(DAWN_LIT(
      "effect evidence missing: no pack entry for the atom this call site asked for"));
  return NULL; /* unreachable: dawn_panic does not return */
}

/* The evidence-pack join: `front`'s nodes rebuilt onto `back`, front's order
 * kept, and `front`'s own terminator dropped rather than copied so that the
 * result is one flat chain. No miss to have -- an empty `front` is an
 * ordinary answer (`back` itself), which is why only the lookup panics.
 *
 * Written forward with a running `prev`: a node's `outer` is an ordinary
 * field here, so the loop can fill it in after the fact. Neither of the other
 * two can, and each pays differently for it -- the JVM's fields are final, so
 * it reverses `front` and rebuilds, and the interpreter's values are
 * immutable, so it recurses.
 *
 * OWNERSHIP. Both arguments are BORROWED, like `dawn_ev_get`'s pack; the
 * result is OWNED, because it is freshly allocated and `rc.dawn` wraps no
 * intrinsic result -- so the emitter must not dup it, and does not. Every
 * reference the result reaches is counted for: each copied `ev` payload gets
 * a dup, the tail gets a dup of `back`, and the fresh nodes are born at rc 1
 * owned by the node in front of them. Dropping the head therefore releases
 * exactly what this function retained and nothing that it borrowed. */
void *dawn_ev_append(void *front, void *back) {
  if (!dawn_ev_is_node(front)) {
    return dawn_dup(back);
  }
  dawn_adt *head = NULL;
  dawn_adt *prev = NULL;
  void *p = front;
  while (dawn_ev_is_node(p)) {
    dawn_adt *src = (dawn_adt *)p;
    dawn_adt *node = dawn_adt_new(DAWN_TAG_EV_PACK, DAWN_EV_PACK_FIELDS, DAWN_EV_PACK_MASK);
    node->fields[0].i = src->fields[0].i;
    node->fields[3].i = src->fields[3].i;
    node->fields[1].p = dawn_dup(src->fields[1].p);
    node->fields[2].p = NULL;
    if (prev == NULL) {
      head = node;
    } else {
      prev->fields[2].p = node;
    }
    prev = node;
    p = src->fields[2].p;
  }
  prev->fields[2].p = dawn_dup(back);
  return head;
}

/* ---- handler-local cells ------------------------------------------------
 *
 * The one mutable slot in the language, and the header says why it is not a
 * hole in the cycle argument. Four functions, each of them the shortest thing
 * that can be written, because the whole content here is the counting: a
 * missed drop leaks the superseded value and a missed transfer double-frees
 * the current one, and neither shows up as a wrong answer.
 *
 * `dawn_adt` with one boxed field, so `dawn_dup` and `dawn_drop` already
 * cover a cell -- see the note at the declarations. */

/* OWNERSHIP. `x` is OWNED: the slot keeps the reference the caller hands
 * over, so nothing is dup'd here. The RESULT IS OWNED, by whoever installed
 * the handler -- it is a fresh allocation, and the emitter does not dup it. */
void *dawn_cell_new(void *x) {
  dawn_adt *c = dawn_adt_new(DAWN_TAG_CELL, DAWN_CELL_FIELDS, DAWN_CELL_MASK);
  c->fields[0].p = x;
  return c;
}

/* OWNERSHIP. `c` is BORROWED and the result is BORROWED out of the slot,
 * exactly like an ADT field read: the slot keeps its reference. The emitter
 * dups, because a Core expression hands back an owned value and `rc.dawn`
 * wraps no intrinsic result -- the same split `dawn_ev_get` has against
 * `dawn_ev_append` above. */
void *dawn_cell_get(void *c) {
  return ((dawn_adt *)c)->fields[0].p;
}

/* OWNERSHIP. `c` is BORROWED, `x` is OWNED. The reference the slot held is
 * released here, and this is the only overwrite in the runtime: everywhere
 * else a value is built once and never superseded, so there is nowhere else a
 * release could be forgotten.
 *
 * The store happens before the release, which costs nothing and removes the
 * question of what happens when `x` is the value already in the slot. Under
 * the contract that case is safe either way -- the caller's owned reference is
 * a second count -- but the order that needs no argument is the better one to
 * write down. `dawn_drop(NULL)` returns immediately, so an emptied slot (see
 * `dawn_cell_take`) is not a special case. */
void dawn_cell_set(void *c, void *x) {
  dawn_adt *cell = (dawn_adt *)c;
  void *old = cell->fields[0].p;
  cell->fields[0].p = x;
  dawn_drop(old);
}

/* OWNERSHIP. `c` is BORROWED, the RESULT IS OWNED: the slot's own reference
 * is transferred out and the slot left NULL, so the emitter does not dup and
 * the caller owes the store the header describes.
 *
 * Not `dawn_cell_get` plus a dup, and the difference is the point. A dup pins
 * a second count on the value for as long as the slot still names it, so an
 * accumulator read out of a cell is never unique and every container
 * operation on it copies instead of reusing in place. */
void *dawn_cell_take(void *c) {
  dawn_adt *cell = (dawn_adt *)c;
  void *x = cell->fields[0].p;
  cell->fields[0].p = NULL;
  return x;
}

/* ---- failures, and the two barriers that stop them ----------------------
 *
 * A failure has a kind, and the kind decides which barrier stops it:
 *
 *   panic   the language's own -- `panic`, `expect`, a bad index, division by
 *           zero. A broken invariant inside the program. Only `catch_panic`.
 *   fault   the outside world said no: an io primitive failed. Both barriers,
 *           and `catch_fault` is *for* this one -- it is how std/io turns a
 *           missing file into a `Result`.
 *
 * The JVM gets the same split from its class hierarchy for free -- `panic`
 * throws an `Error` and `catch_fault` catches `Exception` -- so this is not a
 * native invention, it is native catching up. Both intrinsics were literally
 * this same function until 2026-07-28, which made the io barrier swallow the
 * panics the JVM lets through; scripts/spike-native/catch_kinds.dawn is the
 * corpus that asked.
 *
 * A handler is a frame on this stack. A raise walks to the innermost handler
 * that will take its kind -- skipping io barriers when a panic passes through
 * them -- or reports and exits when there is none. */
struct dawn_handler {
#ifndef __wasi__
  jmp_buf jb;
#endif
  struct dawn_handler *prev;
  bool catches_panic;
  /* A bracket, as opposed to a barrier. A discard unwind (see "one-shot
   * resumption") lands at every one of these on its way to the base and runs
   * its release; it lands at no barrier, because a discard is not a failure
   * and `catch_panic`/`catch_fault` are defined not to see it. Only
   * `dawn_bracket` sets it, and the landing clears it before jumping so that
   * the walk it restarts does not meet the same frame again. */
  bool discard_lands;
#ifdef __wasi__
  /* how deep the shadow own-frame stack was when this handler was pushed:
   * the raise walk stops here (see "landing at a handler on wasm32-wasi") */
  size_t own_depth;
#endif
};

/* DAWN_STACK_LOCAL, DAWN_CTL_FIBER, DAWN_FIBER_ASAN, `dawn_failure`,
 * `dawn_stack_state`, `dawn_root_stack_state`, and `dawn_stack_cur` are
 * defined at the top of this file inside `struct dawn_domain`. */
#if DAWN_CTL_FIBER
#define dawn_handlers            (dawn_stack_cur->handlers)
#define dawn_inflight            (dawn_stack_cur->inflight)
#define dawn_uexc                (dawn_stack_cur->uexc)
#define dawn_unwind_target       (dawn_stack_cur->unwind_target)
#define dawn_ctl_discard_walking (dawn_stack_cur->ctl_discard_walking)
#define dawn_ctl_discarding      (dawn_stack_cur->ctl_discarding)
#define dawn_ctl_discard_owed    (dawn_stack_cur->ctl_discard_owed)
#define dawn_ctl_discard_target  (dawn_stack_cur->ctl_discard_target)
#else
static DAWN_STACK_LOCAL dawn_handler *dawn_handlers;
static DAWN_STACK_LOCAL dawn_failure dawn_inflight;
#endif

/* A cleanup for a frame-held payload (DAWN_CLEANUP), same NULL discipline as
 * dawn_unwind_drop: a slot whose message was handed onward is cleared by the
 * hand-over, so the cleanup only fires when the payload is being abandoned
 * -- today that is one path, a bracket release escaping (see dawn_bracket).
 * Native-only: the wasi bracket rides the shadow own-frame stack instead. */
#ifndef __wasi__
static void dawn_failure_release(dawn_failure *f) {
  if (f->msg != NULL) dawn_drop(f->msg);
}
#endif

/* The innermost handler that will take a failure of this kind, or NULL. */
static dawn_handler *dawn_find_handler(bool is_panic) {
  dawn_handler *h = dawn_handlers;
  while (h != NULL && is_panic && !h->catches_panic) h = h->prev;
  return h;
}

#ifndef __wasi__
/* ---- landing at a handler: a forced unwind, not a bare longjmp ----------
 *
 * A bare `longjmp` discards every C frame between the raise and the handler
 * without running anything in them, and with it every reference those frames
 * held (#193 ARC-05, docs/native-failure-design.md route A3). So the trip
 * down is made by the platform unwinder instead: `_Unwind_ForcedUnwind`
 * walks the frames one by one and runs each one's cleanups -- the
 * `__attribute__((cleanup))` slots the C emitter puts on owned locals, real
 * landing pads because everything here is compiled with `-fexceptions`.
 *
 * The walk ends at the handler's own frame, and the frame announces itself:
 * the handler struct carries a cleanup of its own (`dawn_handler_landing`,
 * planted by `dawn_run_caught` and `dawn_bracket`), and when the unwinder
 * reaches the frame that holds the *target* handler -- pointer identity
 * against `dawn_unwind_target`, no address arithmetic -- that cleanup
 * longjmps into the handler's setjmp branch. The design's original stop
 * function compared the unwinder's CFA against the struct's address and
 * stopped at the first frame at or above it; AddressSanitizer broke that,
 * measurably: it moves locals onto its fake stack, a heap region with no
 * ordering relation to the real stack, so the comparison stopped the walk at
 * the very first frame and every landing pad between raise and handler was
 * skipped -- exactly the leak the mechanism exists to fix, visible only
 * under the sanitizer that was supposed to prove it fixed. Identity does not
 * order anything, so the fake stack cannot confuse it, and inlining cannot
 * either -- the cleanup travels with the variable, wherever its frame is.
 * The stop function is left with one job: abort loudly if the walk runs off
 * the stack, which would mean the handler chain and the real stack disagree.
 *
 * A handler frame that is merely *skipped* -- a panic passing an io barrier
 * -- runs the same cleanup, fails the identity test, and does nothing; the
 * target's setjmp branch restores the chain to its own `prev`, which drops
 * the skipped frames' entries with it, exactly as the longjmp always had.
 *
 * The exception object is static and so is this whole arrangement's
 * single-threadedness: the program runs on the runtime's one big-stack
 * thread (dawn_rt.h, "the program's stack"), same assumption the handler
 * chain itself already makes.
 *
 * This is Itanium-ABI machinery (glibc and friends); macOS and musl are
 * recorded as unverified in the design and route A1 (a shadow cleanup
 * stack) is the fallback if one of them turns out not to carry it. */
#if !DAWN_CTL_FIBER
static DAWN_STACK_LOCAL struct _Unwind_Exception dawn_uexc;

static DAWN_STACK_LOCAL dawn_handler *dawn_unwind_target;

/* The three pieces of discard state, declared here because the landing above
 * reads one of them. All are per-stack: a discard of an inner activation
 * nested inside a discard of an outer one is two walks on two carriers.
 *
 *   `walking`  a discard unwind is between two landings on this stack. It is
 *              cleared while a release runs, so an ordinary failure raised
 *              inside a release finds its own handler by the ordinary rule.
 *   `discarding` the whole span, from the first forced unwind to the base.
 *              The carrier's base reads it to tell a discard from a failure.
 *   `owed`     the first failure a release raised during the walk. Lua's
 *              `__close` rule: the remaining releases still run, the first
 *              error is the one delivered, and it surfaces at the caller of
 *              `discard` once the unwind is over. */
static DAWN_STACK_LOCAL bool dawn_ctl_discard_walking;

static DAWN_STACK_LOCAL bool dawn_ctl_discarding;

static DAWN_STACK_LOCAL dawn_failure dawn_ctl_discard_owed;

/* Where the walk is going: the base handler at the bottom of this carrier.
 * Kept apart from `dawn_unwind_target`, which a failure raised by a release
 * overwrites and then clears at its own landing. */
static DAWN_STACK_LOCAL dawn_handler *dawn_ctl_discard_target;
#endif

static void dawn_uexc_cleanup(_Unwind_Reason_Code r, struct _Unwind_Exception *e) {
  (void)r;
  (void)e;
}

/* The cleanup on every handler struct. On a normal exit the target is NULL
 * and this is a comparison and nothing else.
 *
 * The second test is the discard unwind's, and it is why `discard_lands`
 * exists (see "one-shot resumption"): a discard walks to the carrier's base
 * but has to stop at every bracket on the way and run its release, which is
 * the one thing a bare drop does not do. Barriers are skipped by the same
 * predicate -- a discard is not a failure, so `catch_panic` and `catch_fault`
 * must not see it. The flag is cleared before the jump because the bracket
 * restarts the walk from its own frame, and a frame that still announced
 * itself would answer the restarted walk with itself, forever. */
static void dawn_handler_landing(dawn_handler *h) {
  if (dawn_unwind_target == h) {
    dawn_unwind_target = NULL;
    longjmp(h->jb, 1);
  }
  if (dawn_ctl_discard_walking && h->discard_lands) {
    h->discard_lands = false;
    longjmp(h->jb, 1);
  }
}

static _Unwind_Reason_Code dawn_unwind_stop(int version, _Unwind_Action actions,
                                            _Unwind_Exception_Class cls,
                                            struct _Unwind_Exception *exc,
                                            struct _Unwind_Context *ctx, void *arg) {
  (void)version;
  (void)cls;
  (void)exc;
  (void)ctx;
  (void)arg;
  if (actions & _UA_END_OF_STACK) {
    /* dawn_raise found a handler on the chain, so the walk running out of
     * stack means the chain and the stack disagree -- a runtime bug, and
     * answering quietly would turn it into a wrong answer somewhere else. */
    fflush(stdout);
    fputs("dawn: unwound past the failure handler\n", stderr);
    abort();
  }
  return _URC_NO_REASON;
}

static _Noreturn void dawn_unwind_to(dawn_handler *h) {
  dawn_unwind_target = h;
  memset(&dawn_uexc, 0, sizeof dawn_uexc);
  dawn_uexc.exception_class = 0x4441574e2d465031ULL; /* "DAWN-FP1" */
  dawn_uexc.exception_cleanup = dawn_uexc_cleanup;
  _Unwind_ForcedUnwind(&dawn_uexc, dawn_unwind_stop, NULL);
  /* ForcedUnwind only returns when the stop function never stopped it. */
  fflush(stdout);
  fputs("dawn: the unwinder returned without reaching its handler\n", stderr);
  abort();
}
#else
/* ---- landing at a handler on wasm32-wasi: the A1 shadow cleanup stack ---
 *
 * The native landing is forced unwind + longjmp, and this target has
 * neither: wasi-libc ships no setjmp and no unwinder, wasm SjLj
 * (`-mllvm -wasm-enable-sjlj`) comes out of apt's clang 18 and 20 as
 * structurally invalid modules (the setjmp dispatch loop needs a block
 * parameter the backend never emits), and `-fexceptions` on a C TU crashes
 * the wasm instruction selector outright (landingpad IR meets a
 * funclet-only isel; the #309 probe pinned both). So the two jobs the
 * unwinder did are split, and neither half needs it:
 *
 *   cleanups   Every emitted frame's own array registers on a shadow stack
 *              (DAWN_OWN_FRAME in dawn_rt.h): push at entry, pop by the
 *              same cleanup attribute that already runs on ordinary scope
 *              exits. A raise walks the stack top-down to the target
 *              handler's recorded depth and runs the drops itself -- same
 *              slots, same order (innermost first, slot 1 upward) as the
 *              forced unwind runs them natively. This is route A1 of
 *              docs/native-failure-design.md 4.1, whose reopening condition
 *              ("a target with no usable unwinder") is this target.
 *
 *   the trip   The raise then throws a wasm exception
 *              (`__builtin_wasm_throw`, out of line -- inlining it into a
 *              frame with cleanups is the isel crash again) and every
 *              barrier runs its closure under `dawn_wasi_try`, a C++
 *              `try { } catch (...) { }` in runtime/c/dawn_rt_wasi_eh.cc:
 *              C++ funclet lowering is the one shape today's clang compiles
 *              for wasm. catch(...) needs exactly two libc++abi entry
 *              points, stubbed below; no personality, no libunwind.
 *
 * A skipped handler -- a panic passing an io barrier -- catches first (its
 * try is innermost), fails the same pointer-identity test the native
 * landing uses, and throws again; the payload waits in `dawn_inflight`
 * either way, and the target's landing restores the chain to its own
 * `prev`, dropping the skipped frames' entries with it. The frames between
 * raise and handler are discarded by the wasm unwind without running
 * anything (no landing pads in C on this target) -- their drops already ran
 * off the shadow stack, so the cleanup attribute firing would be the double
 * release, not the fix.
 *
 * Engine traps (unreachable, call-stack exhaustion) are not wasm exceptions
 * and no catch here sees them -- the same "resource exhaustion passes every
 * barrier" answer the native runtime gives (spec 9.8). */
int dawn_wasi_try(void *(*body)(void *), void *ctx, void **out);

/* The two entry points a bare `catch (...)` references under -fno-rtti.
 * Identity is enough: the payload travels in `dawn_inflight`, not in the
 * exception object, so there is nothing to adjust or free here. */
void *__cxa_begin_catch(void *exc) { return exc; }
void __cxa_end_catch(void) {}

/* The shadow own-frame stack lives in `struct dawn_domain`. Entries are the
 * `dawn_own` arrays of live emitted frames (slot 0 the count, slots 1..n the
 * owned locals), plus the one hand-written frame in dawn_bracket. */

void dawn_wasi_own_push(void *frame) {
  if (dawn_wasi_own_len == dawn_wasi_own_cap) {
    size_t cap = dawn_wasi_own_cap == 0 ? 256 : dawn_wasi_own_cap * 2;
    void ***grown = (void ***)realloc(dawn_wasi_owns, cap * sizeof *grown);
    if (grown == NULL) {
      fputs("dawn: out of memory\n", stderr);
      exit(1);
    }
    dawn_wasi_owns = grown;
    dawn_wasi_own_cap = cap;
  }
  dawn_wasi_owns[dawn_wasi_own_len++] = (void **)frame;
}

/* LIFO by construction -- a frame pops only after everything it called has
 * returned. A mismatch means the shadow stack and the real stack disagree,
 * the same runtime bug the native stop function aborts on. */
void dawn_wasi_own_pop(void *frame) {
  if (dawn_wasi_own_len == 0 ||
      dawn_wasi_owns[dawn_wasi_own_len - 1] != (void **)frame) {
    fflush(stdout);
    fputs("dawn: own-frame shadow stack out of order\n", stderr);
    abort();
  }
  dawn_wasi_own_len--;
}

static DAWN_STACK_LOCAL dawn_handler *dawn_unwind_target;

/* Out of line and never inlined: __builtin_wasm_throw inside a frame that
 * has cleanup attributes is the isel crash from the probe. Tag 0 is the C++
 * exception tag, which is what makes catch(...) in the shim take it; the
 * token is not the payload (dawn_inflight is). */
static char dawn_wasi_exc_token;

__attribute__((noinline)) static _Noreturn void dawn_wasi_throw(void) {
  __builtin_wasm_throw(0, &dawn_wasi_exc_token);
}

static _Noreturn void dawn_unwind_to(dawn_handler *h) {
  dawn_unwind_target = h;
  while (dawn_wasi_own_len > h->own_depth) {
    void **fr = dawn_wasi_owns[--dawn_wasi_own_len];
    int64_t n = (int64_t)(intptr_t)fr[0];
    for (int64_t i = 1; i <= n; i++) {
      if (fr[i] != NULL) dawn_drop(fr[i]);
    }
  }
  dawn_wasi_throw();
}
#endif

static void dawn_raise(dawn_str *msg, bool is_panic) {
  dawn_handler *h = dawn_find_handler(is_panic);
  if (h != NULL) {
    /* The skipped frames go with it: they sit above `h`, and `h`'s own
     * setjmp branch restores the list to `h->prev`. */
    dawn_inflight.msg = dawn_str_copy(msg->p, msg->len);
    dawn_inflight.kind = is_panic ? "panic" : "fault";
    dawn_inflight.is_panic = is_panic;
    dawn_unwind_to(h);
  }
  /* Nothing stopped it, so the program is over either way -- which is why
   * both kinds report under the same word. */
  dawn_ctl_dying = true;
  fflush(stdout);
  fputs("panic: ", stderr);
  if (msg->len > 0) fwrite(msg->p, 1, (size_t)msg->len, stderr);
  fputc('\n', stderr);
  exit(1);
}

void dawn_panic(dawn_str *msg) { dawn_raise(msg, true); }

void dawn_fault(dawn_str *msg) { dawn_raise(msg, false); }

/* `ForeignError { kind, message, cause }` out of a failure payload. Three
 * reference fields, so all three mask bits: the record owns each one and a
 * drop of the whole releases them. The message *transfers* -- the payload's
 * reference becomes the record's, no copy -- which is also why every caller
 * must have moved the payload out of `dawn_inflight` first: this consumes
 * it. */
static dawn_adt *dawn_foreign_error(dawn_failure f) {
  dawn_adt *a = dawn_adt_new(DAWN_TAG_FOREIGN_ERROR, 3, DAWN_MASK_THREE_BOXED);
  a->fields[0].p = dawn_str_copy(f.kind, (int64_t)strlen(f.kind));
  a->fields[1].p = f.msg;
  a->fields[2].p = dawn_none();
  return a;
}

/* The closure returns an erased slot whatever `T` is, so one cast covers
 * every instantiation -- see the header. */
#ifndef __wasi__
/* `f` is a Dawn `fn() -> T`, which is a one-slot function value: the written
 * parameters are none and the evidence pack is one, and `ev` is what goes in
 * it. The barriers bind `!e` over the protected closure since 2026-08-25
 * (`types.builtins`), so their ABI row is `!(e|io)`, worth one evidence slot
 * at the call site -- the same arithmetic `dawn_bracket` next door has always
 * had. It was NULL until then, which was correct while the barriers declared
 * `f: fn() -> T !io` and refused anything owing evidence at the argument, and
 * that refusal was the defect rather than the guarantee.
 *
 * The pack is borrowed like every other intrinsic argument and a closure's
 * parameters arrive owned, so the call takes a reference of its own
 * (perceus-design.md 5.1, and see dawn_bracket for the same `dawn_dup`). */
static dawn_adt *dawn_run_caught(dawn_clo *f, void *ev, bool catches_panic) {
  /* designated init so the rest (the jmp_buf) is zeroed: the landing cleanup
   * may run before setjmp has ever filled it, and reads it only behind the
   * identity test -- but a zeroed struct keeps that path defined either way */
  dawn_handler h DAWN_CLEANUP(dawn_handler_landing) = {
    .prev = dawn_handlers, .catches_panic = catches_panic
  };
  dawn_handlers = &h;
  if (setjmp(h.jb) != 0) {
    /* first thing on landing: the in-flight failure becomes this frame's.
     * Nothing has run between the raise and here, so it is still ours. */
    dawn_failure mine = dawn_inflight;
    dawn_handlers = h.prev;
    return dawn_err(dawn_foreign_error(mine));
  }
  void *v = ((void *(*)(dawn_clo *, void *))f->fn)(f, dawn_dup(ev));
  dawn_handlers = h.prev;
  return dawn_ok(v);
}
#else
/* The body needs two things and `dawn_wasi_try` carries one, so they ride a
 * struct on this frame -- the same shape `dawn_bracket`'s wasi branch uses for
 * the same reason. */
struct dawn_wasi_caught_box {
  dawn_clo *f;
  void *ev;
};

static void *dawn_wasi_caught_body(void *ctx) {
  struct dawn_wasi_caught_box *b = (struct dawn_wasi_caught_box *)ctx;
  return ((void *(*)(dawn_clo *, void *))b->f->fn)(b->f, dawn_dup(b->ev));
}

/* `f` is a Dawn `fn() -> T`, which is a one-slot function value: the written
 * parameters are none and the evidence pack is one, and `ev` is what goes in
 * it. See the native branch above for why it is a pack and not a NULL. */
static dawn_adt *dawn_run_caught(dawn_clo *f, void *ev, bool catches_panic) {
  dawn_handler h = {
    .prev = dawn_handlers,
    .catches_panic = catches_panic,
    .own_depth = dawn_wasi_own_len
  };
  dawn_handlers = &h;
  struct dawn_wasi_caught_box box = { f, ev };
  void *v = NULL;
  if (dawn_wasi_try(dawn_wasi_caught_body, &box, &v) != 0) {
    if (dawn_unwind_target != &h) {
      /* caught only because this try is innermost -- a panic passing an io
       * barrier. Hand the throw onward; the chain repair happens at the
       * target, same as the native skipped frames. */
      dawn_wasi_throw();
    }
    dawn_unwind_target = NULL;
    /* first thing on landing: the in-flight failure becomes this frame's.
     * Nothing has run between the raise and here, so it is still ours. */
    dawn_failure mine = dawn_inflight;
    dawn_handlers = h.prev;
    return dawn_err(dawn_foreign_error(mine));
  }
  dawn_handlers = h.prev;
  return dawn_ok(v);
}
#endif

dawn_adt *dawn_catch_fault(dawn_clo *f, void *ev) {
  return dawn_run_caught(f, ev, false);
}

dawn_adt *dawn_catch_panic(dawn_clo *f, void *ev) {
  return dawn_run_caught(f, ev, true);
}

/* Hand a failure this frame is holding to the next handler out.
 *
 * This is what `bracket` needs and neither barrier does: the barriers stop a
 * failure and turn it into a value, so the failure is over by the time they
 * are. A bracket takes one only to run a release, and then owes the program
 * the *same* failure -- same kind, same message -- as though nothing had
 * been protected. The payload travels by value through the bracket's frame:
 * nothing a release does can touch it, and the routing runs again by the
 * saved `is_panic` rather than by the kind string.
 *
 * With no handler left, the program is over, and it reports the message
 * whole -- the payload is a real string now, so a failure that crossed a
 * bracket prints exactly what an unprotected raise would have printed. */
static _Noreturn void dawn_reraise(dawn_failure f) {
  dawn_handler *h = dawn_find_handler(f.is_panic);
  if (h != NULL) {
    dawn_inflight = f;
    dawn_unwind_to(h);
  }
  dawn_ctl_dying = true;
  fflush(stdout);
  fputs("panic: ", stderr);
  if (f.msg->len > 0) fwrite(f.msg->p, 1, (size_t)f.msg->len, stderr);
  fputc('\n', stderr);
  dawn_drop(f.msg);
  exit(1);
}

#ifndef __wasi__
/* ---- the two halves of a bracket landing during a discard ---------------
 *
 * A discard resumes an abandoned computation with a poison and lets the
 * ordinary unwinder do the work, which is what every system that runs cleanup
 * on abandonment does (OCaml `discontinue`, Python `GeneratorExit`, Wasm
 * `resume_throw`). Here the poison is the forced unwind itself, and these two
 * are what a bracket does when it meets one: run the release, then put the
 * walk back where it was.
 *
 * A failure raised by a release does not stop the walk. Lua's `__close` is
 * the precedent and the rule is its rule: the remaining releases still run,
 * the first failure is the one kept, and it is delivered to whoever called
 * `discard` after the unwind has finished. Stopping the walk instead would
 * leave the frames below this one holding everything they hold, which is the
 * leak the discard exists to close. */
static void dawn_ctl_discard_release(dawn_clo *release, void *resource,
                                     void *ev) {
  dawn_handler g DAWN_CLEANUP(dawn_handler_landing) = {
    .prev = dawn_handlers, .catches_panic = true
  };
  /* Not walking while user code runs: a failure the release raises and
   * catches inside itself must meet the ordinary landing rule, and a bracket
   * the release opens of its own is an ordinary bracket. */
  dawn_ctl_discard_walking = false;
  dawn_handlers = &g;
  if (setjmp(g.jb) == 0) {
    dawn_drop(((void *(*)(dawn_clo *, void *, void *))release->fn)(
      release, dawn_dup(resource), dawn_dup(ev)));
    dawn_handlers = g.prev;
  } else {
    dawn_failure mine = dawn_inflight;
    dawn_handlers = g.prev;
    if (dawn_ctl_discard_owed.msg == NULL) {
      dawn_ctl_discard_owed = mine;
    } else {
      dawn_drop(mine.msg);
    }
  }
}

static _Noreturn void dawn_ctl_discard_resume(void) {
  dawn_ctl_discard_walking = true;
  dawn_unwind_to(dawn_ctl_discard_target);
}
#endif

/* `bracket(resource, release, use)` -- the parameter order is the intrinsic's:
 * the resource first, and the use-closure last.
 *
 * The resource arrives already acquired rather than as a thunk to call. That
 * is not a simplification of Haskell's `bracket` but a consequence of Dawn
 * having no asynchronous failures: nothing can raise between the caller
 * evaluating the argument and this function pushing its handler, so there is
 * no window for a thunk to close. Acquisition is ordinary code at the call
 * site, where a failure needs no release because nothing was acquired.
 *
 * The handler takes everything -- `catches_panic` is true -- because a release
 * that runs for a fault and not for a panic is not a release. It does not stop
 * anything: `dawn_reraise` hands the failure straight back to the chain, and
 * the frame is already off it by then (`dawn_handlers = h.prev`), so the next
 * handler out is found exactly as if this one had never existed.
 *
 * Counting: an intrinsic borrows its arguments (perceus-design.md 5.1), so the
 * resource stays the caller's and each closure call needs a reference of its
 * own -- a closure's parameters arrive owned and it releases them (see
 * emitc.adapter_signature). Hence one `dawn_dup` per call and none for the
 * caller's.
 *
 * The trailing `ev` each call passes is the evidence pack, and it is this
 * function's fourth parameter rather than a NULL. Every Dawn function value
 * carries one erased slot for it whatever its row (types.fn_arity), and
 * `bracket` is the one primitive that can fill it honestly: its two closures
 * share the row `e`, so its own row buys one evidence slot at the call site
 * (types.nev) and the caller packs it there. `gen_bracket` loads the same slot
 * in the same three places on the JVM.
 *
 * It was NULL until 2026-08-25, on the ground that a hand-written shim has no
 * evidence and nothing reads a pack. The second half stopped being true when
 * `ev_get` landed, and a labelled closure through `bracket` then panicked with
 * "effect evidence missing" on a program that checks clean.
 *
 * The pack is borrowed like every other intrinsic argument, and a closure's
 * parameters arrive owned, so each call takes a reference of its own -- the
 * same `dawn_dup` the resource gets, and for the same reason.
 * On the unwind path `use`'s reference is released by `use`'s own
 * frame cleanups as the forced unwind walks it -- the leak that used to sit
 * here, "the documented cost of the mechanism", is what #193 ARC-05 closed,
 * and scripts/spike-native/recover_bracket.dawn is the corpus that holds it
 * shut. The Unit each release call hands back is a box the emitter made for
 * the erased return, so it is dropped here -- nobody else can see it. */
#ifndef __wasi__
void *dawn_bracket(void *resource, dawn_clo *release, dawn_clo *use, void *ev) {
  dawn_handler h DAWN_CLEANUP(dawn_handler_landing) = {
    .prev = dawn_handlers, .catches_panic = true, .discard_lands = true
  };
  dawn_handlers = &h;
  if (setjmp(h.jb) != 0) {
    /* A discard, not a failure: nothing is in flight and nothing is owed
     * onward. Run the release and hand the walk back to where it was, which
     * is the whole of "an abandoned computation still releases what it
     * held". `dawn_handler_landing` cleared the flag on the way in, so the
     * restarted walk passes this frame instead of landing on it again. */
    if (dawn_ctl_discard_walking) {
      dawn_handlers = h.prev;
      dawn_ctl_discard_release(release, resource, ev);
      dawn_ctl_discard_resume();
    }
    /* The crossing failure becomes this frame's before the release runs:
     * `release` is arbitrary user code, and a failure it raises and swallows
     * must find `dawn_inflight` free rather than the one owed onward
     * (spec 9.8.2 guarantee 2).
     *
     * The cleanup attribute is for the release *escaping* -- raising and not
     * catching. That failure replaces the crossing one (spec 9.8.2), and the
     * unwind to whatever stops it passes through this frame, where the
     * replaced message would otherwise be the one reference nothing
     * releases. On the ordinary path the slot is handed to `dawn_reraise`
     * and cleared first, so the cleanup finds nothing to do while the
     * unwinder walks this frame on the way down. */
    dawn_failure crossing DAWN_CLEANUP(dawn_failure_release) = dawn_inflight;
    dawn_handlers = h.prev;
    dawn_drop(((void *(*)(dawn_clo *, void *, void *))release->fn)(
      release, dawn_dup(resource), dawn_dup(ev)));
    dawn_failure owed = crossing;
    crossing.msg = NULL;
    dawn_reraise(owed);
  }
  void *r = ((void *(*)(dawn_clo *, void *, void *))use->fn)(use, dawn_dup(resource),
                                                          dawn_dup(ev));
  dawn_handlers = h.prev;
  dawn_drop(
    ((void *(*)(dawn_clo *, void *, void *))release->fn)(release,
                                                        dawn_dup(resource),
                                                        dawn_dup(ev)));
  return r;
}
#else
struct dawn_wasi_use_box {
  dawn_clo *use;
  void *resource;
  void *ev;
};

static void *dawn_wasi_use_body(void *ctx) {
  struct dawn_wasi_use_box *b = (struct dawn_wasi_use_box *)ctx;
  return ((void *(*)(dawn_clo *, void *, void *))b->use->fn)(
      b->use, dawn_dup(b->resource), dawn_dup(b->ev));
}

void *dawn_bracket(void *resource, dawn_clo *release, dawn_clo *use, void *ev) {
  dawn_handler h = {
    .prev = dawn_handlers, .catches_panic = true,
    .own_depth = dawn_wasi_own_len
  };
  dawn_handlers = &h;
  struct dawn_wasi_use_box box = { use, resource, ev };
  void *r = NULL;
  if (dawn_wasi_try(dawn_wasi_use_body, &box, &r) != 0) {
    if (dawn_unwind_target != &h) {
      /* a bracket takes every kind, so a failure that lands here was
       * targeted here; anything else is the chain and the stack
       * disagreeing */
      fflush(stdout);
      fputs("dawn: a bracket caught a failure it was not the target of\n",
            stderr);
      abort();
    }
    dawn_unwind_target = NULL;
    /* Same discipline as the native branch: the crossing failure becomes
     * this frame's before the release runs (spec 9.8.2 guarantee 2). The
     * native branch guards the message with a frame cleanup for the case
     * where the release *escapes*; here the unwinder that would run it does
     * not exist, so the message rides a hand-written shadow-stack frame --
     * the raise walk of the escaping failure is what drops it. */
    dawn_failure crossing = dawn_inflight;
    dawn_handlers = h.prev;
    void *cross_own[2] = { (void *)(intptr_t)1, NULL };
    dawn_wasi_own_push(cross_own);
    cross_own[1] = crossing.msg;
    dawn_drop(((void *(*)(dawn_clo *, void *, void *))release->fn)(
      release, dawn_dup(resource), dawn_dup(ev)));
    dawn_failure owed = crossing;
    owed.msg = (dawn_str *)dawn_take(&cross_own[1]);
    dawn_wasi_own_pop(cross_own);
    dawn_reraise(owed);
  }
  dawn_handlers = h.prev;
  dawn_drop(
    ((void *(*)(dawn_clo *, void *, void *))release->fn)(release,
                                                        dawn_dup(resource),
                                                        dawn_dup(ev)));
  return r;
}
#endif

/* ---- one-shot resumption (docs/oneshot-design.md 11.10) ----------------
 *
 * A control arm receives the block's remainder as a first-class function
 * value. The route is yield bubbling (design 5): the raise site hands the
 * operation to the nearest matching installation, that installation's driver
 * runs the arm, and resuming hands a value back to the raise site.
 *
 * WHAT HOLDS THE SUSPENDED FRAMES. Not a copy of them. A copied stack is off
 * the table on this backend and the reason is structural rather than a price
 * (design 3.1): the handler chain is a list of stack addresses, a `jmp_buf`
 * holds SP/FP, and every `dawn_own` slot is a `void **` into a frame. So the
 * frames are left exactly where they are and the *stack* is what gets
 * switched: each activation runs its remainder on a carrier thread of its
 * own, and a suspension is a handoff back to the thread that drove it.
 *
 * The thread is the mechanism, not a concurrency model -- the same sentence
 * dawn_rt.h already writes about the big-stack thread, and for the same
 * reason. The handoff is a mutex and a condition variable with one baton:
 * exactly one thread runs Dawn code at any instant, and the two sides of
 * every switch are ordered by that mutex. So the non-atomic reference counts,
 * the slab's lock-free free lists and the dict-intern table keep the property
 * they were written against; what changes is that "the one stack" became "one
 * stack at a time". The three things that really were per-stack moved to
 * `DAWN_STACK_LOCAL` above.
 *
 * WHY A THREAD RATHER THAN A SIDE STACK. Three measured walls, all from the
 * recon (design 3.2), and the thread walks around each rather than fixing it:
 * `_Unwind_ForcedUnwind` aborts when it crosses a hand-made stack boundary,
 * and here it never does -- every unwind runs on one thread, from a raise to
 * a handler on that same thread's stack. AddressSanitizer prints
 * "doesn't fully support makecontext/swapcontext" on every sanitized run, and
 * the sanitized run is this project's native correctness argument; it supports
 * threads outright. And a `ucontext` switch costs two `sigprocmask` syscalls,
 * which is most of its 339 ns -- a price a handoff pays too, but neither
 * number is the binding constraint on a corpus that suspends dozens of times.
 *
 * THE SECOND EXIT, AND PERCEUS. Risk R1 in the ledger is that a captured
 * continuation gives every frame a second way out, while `c/rc.dawn`'s oracle
 * insists every binding is released exactly once on every path *assuming
 * control flow returns*. Under this arrangement there is no second exit in
 * the emitted C at all: a suspension returns from nothing, it stops running.
 * A frame's owned slots stay in the frame, which stays on the carrier. So
 * `rc.dawn` is unchanged and its oracle keeps meaning what it meant.
 *
 * What the frames need instead is a way to be released when the continuation
 * is *dropped* -- the path the recon measured LeakSanitizer to be blind to,
 * 800 KB genuinely leaked and not one report. That path is the existing #193
 * machinery pointed at its own stack: the reclaim wakes the carrier with
 * `die` set, the carrier forces an unwind of its whole stack to a base
 * handler planted at the bottom, and the unwinder runs every frame's
 * `dawn_own_drop` cleanup on the way. Exactly-once, by exactly the mechanism
 * that already holds for a raise. A bracket's `release` does *not* run on
 * that path -- the identity test in `dawn_handler_landing` fails for every
 * frame but the base -- which is what the JVM does too, where dropping a
 * `Continuation` runs no finally block.
 *
 * And because LSan cannot see this class of leak (a parked thread's stack is
 * a root, so everything it holds looks reachable), the counting is explicit:
 * `dawn_ctl_live` is asserted zero at exit, loudly, on stderr.
 *
 * FAILURES CROSS BY RELAY. A fault or panic raised inside a remainder may be
 * owed to a barrier that stands *outside* the block, on the driver's stack.
 * It cannot be unwound to directly -- that is the wall above. So each carrier
 * plants a base handler that takes every kind: the raise unwinds the carrier
 * normally (running its brackets and its drops), lands at the base, and the
 * payload is carried across the handoff and re-raised by the driver, where
 * the rest of the chain is. Kind and message travel untouched, so
 * `catch_fault` still refuses a panic that crossed a suspension. */
#ifndef __wasi__

/* The widest operation a control arm can answer, and the same number the JVM
 * caps at (`rtclasses.ctl_max_op_params`): an arm takes the operation's
 * parameters, the continuation and the evidence slot. */
#define DAWN_CTL_MAX_ARGS 7

struct dawn_ctl {
  dawn_hdr h;
  int64_t hid;   /* the installation's identity; the prompt */
  /* The one-shot token. A continuation is valid exactly while it equals this,
   * and resuming bumps it -- so a second call of one continuation and a call
   * of a continuation superseded by a later suspension are the same test. */
  int64_t gen;
  struct dawn_ctl *prev; /* the prompt chain, borrowed: frames outlive it */
  dawn_carrier *carrier;
  void *rest; /* owned: the block's remainder, a `fn() -> A` value */
  void *evs;  /* owned: the pack the remainder is applied with */
  /* Set by a yield and taken by the drive that answers it, both borrowed --
   * the raise site's frame is suspended, not gone, so it still holds them. */
  void *arm;
  void *env;
  void *args[DAWN_CTL_MAX_ARGS];
  int64_t nargs;
  void *result; /* owned: what the remainder produced */
  void *resume; /* owned in, transferred out at the raise site */
  bool failed;
  /* This activation's `drive` frame is parked in the bubble loop -- a
   * suspension went past this prompt and froze the driver with it, so the
   * frame sits on the stack of whichever activation the bubble reached. That
   * is the one shape "an inner handler activation inside the frozen span" can
   * take, and discarding the outer one discards this one too. The JVM needs
   * no flag for it: the poison is thrown at a raise site *below* the inner
   * driver's frame and unwinds through it on the way out. */
  bool bubbling;
  dawn_failure fail;
};

#if DAWN_CTL_FIBER

#if DAWN_FIBER_ASAN
extern void __sanitizer_start_switch_fiber(void **fake_stack_save,
                                           const void *bottom, size_t size);
extern void __sanitizer_finish_switch_fiber(void *fake_stack_save,
                                            const void **bottom_old,
                                            size_t *size_old);
#endif

/* `dawn_fiber_ctx` and `struct dawn_carrier` are defined near `struct dawn_domain`. */

extern void dawn_fiber_swap(dawn_fiber_ctx *from, const dawn_fiber_ctx *to)
    __attribute__((visibility("hidden")));
extern void dawn_fiber_trampoline(void) __attribute__((visibility("hidden")));

__extension__ __asm__(
  ".pushsection .text\n"
  ".globl dawn_fiber_swap\n"
  ".hidden dawn_fiber_swap\n"
  ".type dawn_fiber_swap, @function\n"
  ".p2align 4\n"
  "dawn_fiber_swap:\n"
  "  .cfi_startproc\n"
  "  movq %rbx,  0(%rdi)\n"
  "  movq %rbp,  8(%rdi)\n"
  "  movq %r12, 16(%rdi)\n"
  "  movq %r13, 24(%rdi)\n"
  "  movq %r14, 32(%rdi)\n"
  "  movq %r15, 40(%rdi)\n"
  "  movq (%rsp), %rax\n"
  "  movq %rax, 56(%rdi)\n"
  "  leaq 8(%rsp), %rax\n"
  "  movq %rax, 48(%rdi)\n"
  "  stmxcsr 64(%rdi)\n"
  "  fnstcw  68(%rdi)\n"
  "  ldmxcsr 64(%rsi)\n"
  "  fldcw   68(%rsi)\n"
  "  movq  0(%rsi), %rbx\n"
  "  movq  8(%rsi), %rbp\n"
  "  movq 16(%rsi), %r12\n"
  "  movq 24(%rsi), %r13\n"
  "  movq 32(%rsi), %r14\n"
  "  movq 40(%rsi), %r15\n"
  "  movq 48(%rsi), %rsp\n"
  "  jmpq *56(%rsi)\n"
  "  .cfi_endproc\n"
  ".size dawn_fiber_swap, .-dawn_fiber_swap\n"
  ".globl dawn_fiber_trampoline\n"
  ".hidden dawn_fiber_trampoline\n"
  ".type dawn_fiber_trampoline, @function\n"
  ".p2align 4\n"
  "dawn_fiber_trampoline:\n"
  "  .cfi_startproc\n"
  "  .cfi_undefined rip\n"
  "  xorl %ebp, %ebp\n"
  "  movq %r12, %rdi\n"
  "  callq *%r13\n"
  "  ud2\n"
  "  .cfi_endproc\n"
  ".size dawn_fiber_trampoline, .-dawn_fiber_trampoline\n"
  ".popsection\n"
);

#if !DAWN_FIBER_ASAN
static void dawn_fiber_pool_drain(void) {
  while (dawn_fiber_pool_len > 0) {
    dawn_fiber_pool_len--;
    munmap(dawn_fiber_pool[dawn_fiber_pool_len].map,
           dawn_fiber_pool[dawn_fiber_pool_len].map_size);
  }
}
#endif

#else /* !DAWN_CTL_FIBER: portable POSIX pthread carrier fallback */

struct dawn_carrier {
  pthread_t th;
  pthread_mutex_t m;
  pthread_cond_t cv;
  dawn_domain_head *dom;
  /* the baton: 1 = the carrier runs, 0 = whoever drove it runs */
  int turn;
  bool spawned;
  bool finished;
  bool joined;
  bool die;
  /* `die` says the stack is going away; this says whether the brackets on it
   * get to release what they hold. False for a bare drop, true for `discard`. */
  bool run_releases;
  dawn_ctl *act;
};

#endif

/* `dawn_ctl_top`, `dawn_ctl_pending`, `dawn_ctl_cur`, `dawn_ctl_live`, and
 * `dawn_ctl_discard_depth` live in `struct dawn_domain`. */

static void dawn_ctl_report(void) {
  if (dawn_ctl_dying || dawn_ctl_live == 0) {
#if DAWN_CTL_FIBER && DAWN_ASAN
    if (dawn_ctl_dying) {
      /* Deliberate process exit (io.exit or uncaught panic/fault) while one
       * or more fibers are still suspended: register each live fiber's active
       * stack slice as an LSan root region, matching the root visibility a
       * parked pthread stack had under LSan. Never runs on normal exits. */
      for (dawn_carrier *c = dawn_ctl_live_head; c != NULL; c = c->live_next) {
        if (!c->finished && c->stack_bottom != NULL && c->ctx.rsp != 0) {
          uintptr_t lo = (uintptr_t)c->stack_bottom;
          uintptr_t hi = lo + c->stack_size;
          uintptr_t sp = (uintptr_t)c->ctx.rsp;
          if (sp >= lo && sp < hi) {
            __lsan_register_root_region((const void *)sp, hi - sp);
          }
        }
      }
    }
#endif
#if DAWN_CTL_FIBER && !DAWN_FIBER_ASAN
    dawn_fiber_pool_drain();
#endif
    return;
  }
  fflush(stdout);
  fprintf(stderr, "dawn: %lld suspended continuation(s) still live at exit\n",
          (long long)dawn_ctl_live);
  _exit(70);
}

static void dawn_ctl_register_report_once(void) {
  atexit(dawn_ctl_report);
}
static pthread_once_t dawn_ctl_report_once = PTHREAD_ONCE_INIT;

/* Abandon this carrier's stack: force an unwind of every frame down to the
 * base handler this carrier planted. `run_releases` is the difference between
 * the two ways a continuation ends without being resumed. A bare drop runs
 * nothing a program wrote -- only `dawn_own_drop`, which the unwinder runs
 * whatever anyone asked for, because reference counting is not a cleanup the
 * program can observe. An explicit `discard` also lands at every bracket on
 * the way and runs its release. */
static _Noreturn void dawn_ctl_discard(bool run_releases) {
  dawn_handler *h = dawn_handlers;
  while (h != NULL && h->prev != NULL) h = h->prev;
  if (h == NULL) {
    fflush(stdout);
    fputs("dawn: a carrier has no base handler to discard to\n", stderr);
    abort();
  }
  dawn_ctl_discarding = true;
  dawn_ctl_discard_target = h;
  dawn_ctl_discard_walking = run_releases;
  dawn_unwind_to(h);
}

/* Every stack that runs Dawn code is the same size, DAWN_STACK_BYTES, for the
 * reason dawn_rt.h gives there: general tail calls are not implemented and a
 * big stack is the substitute, matching the JVM's -Xss512m. A remainder is
 * not "a block's tail" in general: the compiler wraps its whole run in
 * `io.with_exit_real`, so the native compiler and its LSP live entirely on a
 * carrier, and on the JVM a Continuation mounts on a platform thread whose
 * stack is the same -Xss.
 *
 * It is address space, not memory: pages are touched only as the stack
 * grows, so resident size is 4 KiB per touched page. Under RLIMIT_AS
 * (`ulimit -v`), running out is refused by name below. */
#define DAWN_CTL_STACK_BYTES DAWN_STACK_BYTES

/* The process ends here on purpose, so it is "dying" in the sense the
 * report at exit reads: without the flag, exit(1) runs dawn_ctl_report, which
 * adds a second line about the continuations still held and turns the status
 * into 70. */
static _Noreturn void dawn_ctl_carrier_refused(const char *why) {
  dawn_ctl_dying = true;
  fflush(stdout);
  fprintf(stderr, "dawn: cannot make a continuation carrier%s\n", why);
  exit(1);
}

#if DAWN_CTL_FIBER

static void dawn_ctl_switch_to(dawn_carrier *c) {
  dawn_carrier *saved = dawn_ctl_cur;
  dawn_carrier *caller = saved != NULL ? saved : &dawn_root_carrier;
  dawn_stack_state *saved_st = dawn_stack_cur;
  if (c->finished) {
    fflush(stdout);
    fputs("dawn: a continuation was resumed after its stack ran out\n", stderr);
    abort();
  }
  c->caller = caller;
  dawn_stack_cur = &c->st;
  dawn_ctl_cur = c;
#if DAWN_FIBER_ASAN
  __sanitizer_start_switch_fiber(&caller->asan_fake_stack,
                                 c->stack_bottom, c->stack_size);
#endif
  dawn_fiber_swap(&caller->ctx, &c->ctx);
#if DAWN_FIBER_ASAN
  __sanitizer_finish_switch_fiber(caller->asan_fake_stack, NULL, NULL);
#endif
  dawn_stack_cur = saved_st;
  dawn_ctl_cur = saved;
}

static void dawn_ctl_hand_back(dawn_carrier *c) {
  dawn_carrier *ret_to = c->caller;
#if DAWN_FIBER_ASAN
  __sanitizer_start_switch_fiber(&c->asan_fake_stack,
                                 ret_to->stack_bottom, ret_to->stack_size);
#endif
  dawn_fiber_swap(&c->ctx, &ret_to->ctx);
#if DAWN_FIBER_ASAN
  if (c->caller->stack_bottom == NULL) {
    __sanitizer_finish_switch_fiber(c->asan_fake_stack,
                                    &c->caller->stack_bottom,
                                    &c->caller->stack_size);
  } else {
    __sanitizer_finish_switch_fiber(c->asan_fake_stack, NULL, NULL);
  }
#endif
  dawn_ctl_cur = c;
  if (c->die) dawn_ctl_discard(c->run_releases);
}

static _Noreturn void dawn_ctl_hand_back_final(dawn_carrier *c) {
  dawn_carrier *ret_to = c->caller;
  c->finished = true;
#if DAWN_FIBER_ASAN
  __sanitizer_start_switch_fiber(NULL, ret_to->stack_bottom, ret_to->stack_size);
#endif
  dawn_fiber_swap(&c->ctx, &ret_to->ctx);
  abort();
}

static void dawn_ctl_fiber_entry(dawn_carrier *c) {
  dawn_ctl *f = c->act;
#if DAWN_FIBER_ASAN
  if (c->caller->stack_bottom == NULL) {
    __sanitizer_finish_switch_fiber(NULL, &c->caller->stack_bottom,
                                    &c->caller->stack_size);
  } else {
    __sanitizer_finish_switch_fiber(NULL, NULL, NULL);
  }
#endif
  dawn_ctl_cur = c;
  if (!c->die) {
    dawn_handler base DAWN_CLEANUP(dawn_handler_landing) = {
      .prev = NULL, .catches_panic = true
    };
    dawn_handlers = &base;
    if (setjmp(base.jb) == 0) {
      dawn_clo *r = (dawn_clo *)f->rest;
      f->result = ((void *(*)(dawn_clo *, void *))r->fn)(r, dawn_dup(f->evs));
    } else if (dawn_ctl_discarding) {
      dawn_ctl_discarding = false;
      dawn_ctl_discard_walking = false;
      dawn_ctl_discard_target = NULL;
      if (dawn_ctl_discard_owed.msg != NULL) {
        f->fail = dawn_ctl_discard_owed;
        f->failed = true;
        dawn_ctl_discard_owed.msg = NULL;
      }
    } else {
      f->fail = dawn_inflight;
      f->failed = true;
    }
    dawn_handlers = NULL;
  }
  dawn_ctl_hand_back_final(c);
}

static size_t dawn_fiber_page_size(void) {
  static size_t cached;
  size_t ps_cached = __atomic_load_n(&cached, __ATOMIC_RELAXED);
  if (ps_cached == 0) {
    long ps = sysconf(_SC_PAGESIZE);
    ps_cached = ps > 0 ? (size_t)ps : 4096u;
    __atomic_store_n(&cached, ps_cached, __ATOMIC_RELAXED);
  }
  return ps_cached;
}

static dawn_carrier *dawn_ctl_carrier_new(dawn_ctl *f) {
  size_t page = dawn_fiber_page_size();
  size_t usable = DAWN_CTL_STACK_BYTES;
  size_t total = usable + page;
  void *map = NULL;
  dawn_carrier *c = (dawn_carrier *)dawn_alloc(sizeof *c);
  memset(c, 0, sizeof *c);
  c->act = f;
  pthread_once(&dawn_ctl_report_once, dawn_ctl_register_report_once);
#if !DAWN_FIBER_ASAN
  if (dawn_fiber_pool_len > 0 &&
      dawn_fiber_pool[dawn_fiber_pool_len - 1].map_size == total) {
    dawn_fiber_pool_len--;
    map = dawn_fiber_pool[dawn_fiber_pool_len].map;
  }
#endif
  if (map == NULL) {
    map = mmap(NULL, total, PROT_READ | PROT_WRITE,
               MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (map == MAP_FAILED) {
      free(c);
      dawn_ctl_carrier_refused(
          ": each live continuation reserves 512 MiB of address space "
          "(is `ulimit -v` set?)");
    }
    if (mprotect(map, page, PROT_NONE) != 0) {
      munmap(map, total);
      free(c);
      dawn_ctl_carrier_refused("");
    }
  }
  c->stack_map = map;
  c->stack_map_size = total;
  c->stack_bottom = (const char *)map + page;
  c->stack_size = usable;
  {
    uintptr_t top = ((uintptr_t)map + total) & ~(uintptr_t)15;
    void (*tramp)(void) = dawn_fiber_trampoline;
    void (*entry)(dawn_carrier *) = dawn_ctl_fiber_entry;
    c->ctx.rsp = (uint64_t)top;
    c->ctx.r12 = (uint64_t)(uintptr_t)c;
    memcpy(&c->ctx.rip, &tramp, sizeof tramp);
    memcpy(&c->ctx.r13, &entry, sizeof entry);
    c->ctx.mxcsr = 0x1F80u;
    c->ctx.fcw = 0x037Fu;
  }
  c->live_prev = NULL;
  c->live_next = dawn_ctl_live_head;
  if (dawn_ctl_live_head != NULL) dawn_ctl_live_head->live_prev = c;
  dawn_ctl_live_head = c;
  dawn_ctl_live++;
  return c;
}

static void dawn_ctl_carrier_free_resources(dawn_carrier *c) {
  if (c->live_prev != NULL) {
    c->live_prev->live_next = c->live_next;
  } else if (dawn_ctl_live_head == c) {
    dawn_ctl_live_head = c->live_next;
  }
  if (c->live_next != NULL) {
    c->live_next->live_prev = c->live_prev;
  }
  c->live_prev = NULL;
  c->live_next = NULL;
  if (c->stack_map != NULL) {
#if !DAWN_FIBER_ASAN
    if (dawn_fiber_pool_len < DAWN_FIBER_POOL_MAX) {
      dawn_fiber_pool[dawn_fiber_pool_len].map = c->stack_map;
      dawn_fiber_pool[dawn_fiber_pool_len].map_size = c->stack_map_size;
      dawn_fiber_pool_len++;
    } else {
      munmap(c->stack_map, c->stack_map_size);
    }
#else
    munmap(c->stack_map, c->stack_map_size);
#endif
    c->stack_map = NULL;
  }
}

#else /* !DAWN_CTL_FIBER: portable POSIX pthread carrier fallback */

/* One baton, two waits. `switch_to` is what a driver calls; `hand_back` is
 * what the carrier calls, and it returns when someone resumes it -- or never,
 * because a reclaim answers `die` by unwinding instead. */
static void dawn_ctl_switch_to(dawn_carrier *c) {
  dawn_carrier *saved = dawn_ctl_cur;
  if (c->finished) {
    fflush(stdout);
    fputs("dawn: a continuation was resumed after its stack ran out\n", stderr);
    abort();
  }
  pthread_mutex_lock(&c->m);
  c->turn = 1;
  pthread_cond_broadcast(&c->cv);
  while (c->turn == 1) pthread_cond_wait(&c->cv, &c->m);
  pthread_mutex_unlock(&c->m);
  dawn_ctl_cur = saved;
}

static void dawn_ctl_hand_back(dawn_carrier *c) {
  pthread_mutex_lock(&c->m);
  c->turn = 0;
  pthread_cond_broadcast(&c->cv);
  while (c->turn == 0) pthread_cond_wait(&c->cv, &c->m);
  pthread_mutex_unlock(&c->m);
  dawn_ctl_cur = c;
  if (c->die) dawn_ctl_discard(c->run_releases);
}

/* The last handoff: the carrier is done and nothing will resume it. */
static void dawn_ctl_hand_back_final(dawn_carrier *c) {
  pthread_mutex_lock(&c->m);
  c->finished = true;
  c->turn = 0;
  pthread_cond_broadcast(&c->cv);
  pthread_mutex_unlock(&c->m);
}

static void *dawn_ctl_carrier_main(void *arg) {
  dawn_carrier *c = (dawn_carrier *)arg;
  dawn_dom = c->dom;
  dawn_ctl *f = c->act;
  pthread_mutex_lock(&c->m);
  while (c->turn == 0) pthread_cond_wait(&c->cv, &c->m);
  pthread_mutex_unlock(&c->m);
  dawn_ctl_cur = c;
  if (!c->die) {
    dawn_handler base DAWN_CLEANUP(dawn_handler_landing) = {
      .prev = NULL, .catches_panic = true
    };
    dawn_handlers = &base;
    if (setjmp(base.jb) == 0) {
      dawn_clo *r = (dawn_clo *)f->rest;
      f->result = ((void *(*)(dawn_clo *, void *))r->fn)(r, dawn_dup(f->evs));
    } else if (dawn_ctl_discarding) {
      dawn_ctl_discarding = false;
      dawn_ctl_discard_walking = false;
      dawn_ctl_discard_target = NULL;
      if (dawn_ctl_discard_owed.msg != NULL) {
        f->fail = dawn_ctl_discard_owed;
        f->failed = true;
        dawn_ctl_discard_owed.msg = NULL;
      }
    } else {
      f->fail = dawn_inflight;
      f->failed = true;
    }
    dawn_handlers = NULL;
  }
  dawn_ctl_hand_back_final(c);
  return NULL;
}

static dawn_carrier *dawn_ctl_carrier_new(dawn_ctl *f) {
  pthread_attr_t at;
  dawn_carrier *c = (dawn_carrier *)dawn_alloc(sizeof *c);
  memset(c, 0, sizeof *c);
  c->act = f;
  c->dom = dawn_dom;
  if (pthread_mutex_init(&c->m, NULL) != 0 || pthread_cond_init(&c->cv, NULL) != 0) {
    dawn_ctl_carrier_refused("");
  }
  pthread_once(&dawn_ctl_report_once, dawn_ctl_register_report_once);
  if (pthread_attr_init(&at) != 0) {
    dawn_ctl_carrier_refused("");
  }
  (void)pthread_attr_setstacksize(&at, DAWN_CTL_STACK_BYTES);
  if (pthread_create(&c->th, &at, dawn_ctl_carrier_main, c) != 0) {
    pthread_attr_destroy(&at);
    dawn_ctl_carrier_refused(
        ": each live continuation reserves 512 MiB of address space "
        "(is `ulimit -v` set?)");
  }
  pthread_attr_destroy(&at);
  c->spawned = true;
  dawn_ctl_live++;
  return c;
}

static void dawn_ctl_carrier_free_resources(dawn_carrier *c) {
  if (!c->joined) {
    pthread_join(c->th, NULL);
    c->joined = true;
  }
  pthread_mutex_destroy(&c->m);
  pthread_cond_destroy(&c->cv);
}

#endif

static void dawn_ctl_carrier_reclaim(dawn_carrier *c, bool run_releases) {
  if (c == dawn_ctl_cur) {
    fflush(stdout);
    fputs("dawn: a suspended computation dropped the last reference to its "
          "own continuation\n", stderr);
    abort();
  }
  if (!c->finished) {
    c->die = true;
    c->run_releases = run_releases;
    dawn_ctl_switch_to(c);
  }
  dawn_ctl_carrier_free_resources(c);
  dawn_ctl_live--;
  free(c);
}

/* `dawn_drop` reaching a DAWN_K_CTL. The frames this activation is holding go
 * first: they own references, and the walk that releases them has to run on
 * the carrier's own stack. `dawn_drop` frees the struct itself afterwards.
 *
 * THE ONE CASE THAT INHERITS A DISCARD. Two facts decide the third parameter.
 * A drop here is a bare drop and a bare drop runs no release -- that is the
 * ruling, and it is what a JVM program does too, where an unreachable
 * `Continuation` runs no finally. But an inner activation whose driver is
 * parked in the bubble loop is *inside* the outer computation's frozen span,
 * not merely a value it holds, and on the JVM the poison thrown to discard the
 * outer one physically unwinds through the inner driver's frame and every
 * bracket below it. So the two backends agree only if that one case inherits,
 * and `bubbling` is exactly it. `walking` rather than `discarding` is the test
 * for the same reason: a continuation dropped by ordinary code inside a
 * release is a bare drop like any other. */
static void dawn_ctl_dispose(void *p) {
  dawn_ctl *f = (dawn_ctl *)p;
  dawn_ctl *saved_top = dawn_ctl_top;
  dawn_ctl *saved_pending = dawn_ctl_pending;
  if (f->carrier != NULL) {
    dawn_ctl_carrier_reclaim(f->carrier, dawn_ctl_discard_walking && f->bubbling);
    f->carrier = NULL;
  }
  /* A reclaim runs arbitrary Dawn cleanup on another stack, and a nested
   * activation inside it drives and pops the chain as it goes. Neither is
   * this walk's business, so both are put back. */
  dawn_ctl_top = saved_top;
  dawn_ctl_pending = saved_pending;
  dawn_drop(f->rest);
  dawn_drop(f->evs);
  dawn_drop(f->result);
  dawn_drop(f->resume);
  if (f->failed && f->fail.msg != NULL) dawn_drop(f->fail.msg);
}

/* The innermost activation of this prompt, or a panic.
 *
 * The miss is a panic and not a fault for `ev_get`'s reason: an operation
 * with no handler is a program the checker refuses, so arriving here means an
 * invariant broke. The one way a *correct* program gets here is the residual
 * design 11.6 H1 leaves open, and the message names it. Word for word the
 * JVM's, because the differential compares stderr. */
static dawn_ctl *dawn_ctl_lookup(int64_t hid) {
  dawn_ctl *f = dawn_ctl_top;
  while (f != NULL) {
    if (f->hid == hid) return f;
    f = f->prev;
  }
  dawn_panic(DAWN_LIT("dawn: no `ctl` handler is installed for this operation "
                      "-- a suspendable function value was called from outside "
                      "the `with handle` that answers it"));
  return NULL;
}

static void *dawn_ctl_drive(dawn_ctl *f);

/* The continuation, as an ordinary Dawn function value: `fn(R) -> A` with a
 * pure row, so one written parameter plus the evidence slot every function
 * value carries (design 11.2). Capture 0 is the activation and is counted;
 * capture 1 is the one-shot token and is a scalar, so the mask is 1. */
static void *dawn_ctl_k_apply(dawn_clo *self, void *v, void *ev) {
  dawn_ctl *f = (dawn_ctl *)self->caps[0].p;
  if (self->caps[1].i != f->gen) {
    dawn_drop(v);
    dawn_drop(ev);
    dawn_panic(DAWN_LIT("dawn: continuation resumed twice"));
  }
  /* This pack answers nothing: the one the remainder needs was built at the
   * installation and is inside the suspended frames already (design 11.2). */
  dawn_drop(ev);
  f->gen++;
  f->resume = v; /* transferred; the raise site's `yield` takes it out */
  return dawn_ctl_drive(f);
}

static dawn_clo *dawn_ctl_k_new(dawn_ctl *f) {
  dawn_clo *k = dawn_clo_new((void *)dawn_ctl_k_apply, 2, UINT64_C(1));
  k->caps[0].p = dawn_dup(f);
  k->caps[1].i = f->gen;
  return k;
}

/* Apply the arm: its parameters, then the continuation, then the pack the
 * handler was installed with. A chain on the argument count for the JVM's
 * reason -- which arm suspended is not known until it does -- and the
 * arguments are borrowed here and owned by a closure's parameters, so each
 * one is duplicated exactly like `dawn_bracket` duplicates its resource. */
static void *dawn_ctl_apply_arm(dawn_clo *arm, int64_t n, void **args,
                                dawn_clo *k, void *env) {
  void *e = dawn_dup(env);
  switch (n) {
    case 0:
      return ((void *(*)(dawn_clo *, void *, void *))arm->fn)(arm, k, e);
    case 1:
      return ((void *(*)(dawn_clo *, void *, void *, void *))arm->fn)(
        arm, dawn_dup(args[0]), k, e);
    case 2:
      return ((void *(*)(dawn_clo *, void *, void *, void *, void *))arm->fn)(
        arm, dawn_dup(args[0]), dawn_dup(args[1]), k, e);
    case 3:
      return ((void *(*)(dawn_clo *, void *, void *, void *, void *, void *))arm->fn)(
        arm, dawn_dup(args[0]), dawn_dup(args[1]), dawn_dup(args[2]), k, e);
    case 4:
      return ((void *(*)(dawn_clo *, void *, void *, void *, void *, void *,
                         void *))arm->fn)(
        arm, dawn_dup(args[0]), dawn_dup(args[1]), dawn_dup(args[2]),
        dawn_dup(args[3]), k, e);
    case 5:
      return ((void *(*)(dawn_clo *, void *, void *, void *, void *, void *,
                         void *, void *))arm->fn)(
        arm, dawn_dup(args[0]), dawn_dup(args[1]), dawn_dup(args[2]),
        dawn_dup(args[3]), dawn_dup(args[4]), k, e);
    case 6:
      return ((void *(*)(dawn_clo *, void *, void *, void *, void *, void *,
                         void *, void *, void *))arm->fn)(
        arm, dawn_dup(args[0]), dawn_dup(args[1]), dawn_dup(args[2]),
        dawn_dup(args[3]), dawn_dup(args[4]), dawn_dup(args[5]), k, e);
    case 7:
      return ((void *(*)(dawn_clo *, void *, void *, void *, void *, void *,
                         void *, void *, void *, void *))arm->fn)(
        arm, dawn_dup(args[0]), dawn_dup(args[1]), dawn_dup(args[2]),
        dawn_dup(args[3]), dawn_dup(args[4]), dawn_dup(args[5]),
        dawn_dup(args[6]), k, e);
    default:
      break;
  }
  dawn_panic(DAWN_LIT("dawn: a control arm answers an operation with more "
                      "than 7 parameters"));
  return NULL;
}

/* Run this activation until it either finishes or suspends into *this*
 * prompt, and answer the block either way.
 *
 * Finished: the block's value is what the remainder produced. Suspended here:
 * the arm gets the operation's arguments and a fresh continuation, and the
 * arm's value is the block's value (design 11.1). Suspended past here: the
 * loop parks the stack this drive is running on and the bubble carries on
 * outward, which is the whole of "a yield bubbles past handlers it is not
 * for". Nothing iterates for a resumption -- resuming is a call to `k` and
 * `k` calls this again -- so a handler that resumes ten times is ten nested
 * drives, which is what makes a dropped continuation cost nothing but its
 * carrier. */
static void *dawn_ctl_drive(dawn_ctl *f) {
  dawn_clo *arm;
  dawn_clo *k;
  void *env;
  void *args[DAWN_CTL_MAX_ARGS];
  int64_t n;
  int64_t i;
  /* Read here rather than kept from the first entry: a continuation resumed
   * somewhere else is answered by the handlers standing *there*, which is the
   * whole of "k is deep up to this prompt and no further". */
  f->prev = dawn_ctl_top;
  dawn_ctl_top = f;
  for (;;) {
    dawn_ctl_switch_to(f->carrier);
    if (f->carrier->finished) {
      dawn_ctl_top = f->prev;
      if (f->failed) {
        dawn_failure owed = f->fail;
        f->failed = false;
        f->fail.msg = NULL;
        dawn_reraise(owed);
      }
      {
        void *r = f->result;
        f->result = NULL;
        return r;
      }
    }
    if (dawn_ctl_pending == f) break;
    /* Not this prompt. This drive's own frame is part of what the suspension
     * captured, so it stops running too and the baton goes one further out;
     * it is a carrier that is running when that happens, never the big-stack
     * thread, because `lookup` already found the target on the chain. */
    if (dawn_ctl_cur == NULL) {
      fflush(stdout);
      fputs("dawn: a suspension bubbled past every prompt\n", stderr);
      abort();
    }
    f->bubbling = true;
    dawn_ctl_hand_back(dawn_ctl_cur);
    f->bubbling = false;
  }
  dawn_ctl_pending = NULL;
  dawn_ctl_top = f->prev;
  /* Take the pending operation out of the activation before the arm runs: the
   * arm may resume, and a resumed remainder may raise again into this one. */
  arm = (dawn_clo *)f->arm;
  env = f->env;
  n = f->nargs;
  for (i = 0; i < n; i++) args[i] = f->args[i];
  f->arm = NULL;
  f->env = NULL;
  f->nargs = 0;
  k = dawn_ctl_k_new(f);
  return dawn_ctl_apply_arm(arm, n, args, k, env);
}

static void dawn_ctl_slot_drop(dawn_ctl **slot) {
  if (*slot != NULL) dawn_drop(*slot);
}

void *dawn_ctl_enter(int64_t hid, void *rest, void *evs) {
  /* The activation is released by a cleanup rather than at the return, so
   * that a failure or a discard unwinding through this frame releases it too
   * -- and with it the carrier, if no continuation escaped holding one. */
  dawn_ctl *f DAWN_CLEANUP(dawn_ctl_slot_drop) = dawn_alloc(sizeof(dawn_ctl));
  memset(f, 0, sizeof *f);
  dawn_hdr_init(&f->h, DAWN_K_CTL);
  f->hid = hid;
  f->rest = dawn_dup(rest);
  f->evs = dawn_dup(evs);
  f->carrier = dawn_ctl_carrier_new(f);
  return dawn_ctl_drive(f);
}

void *dawn_ctl_yield(int64_t hid, void *arm, void *env, int64_t nargs,
                     void **args) {
  dawn_ctl *f;
  dawn_ctl *saved;
  int64_t i;
  void *v;
  /* The release-discipline ban (docs/oneshot-design.md 11.12). A discard is
   * an unwind, and an unwind that suspends is an unwind that may never
   * finish: the frames below it are already committed to going away, and
   * nothing can resume into them. Python answers the same question the same
   * way, by name -- "generator ignored GeneratorExit". A release may do io,
   * may fail, may open a bracket of its own; it may not suspend. */
  if (dawn_ctl_discard_depth > 0) {
    dawn_panic(DAWN_LIT("dawn: a `ctl` operation was raised while a "
                        "continuation was being discarded"));
  }
  f = dawn_ctl_lookup(hid);
  if (nargs > DAWN_CTL_MAX_ARGS) {
    dawn_panic(DAWN_LIT("dawn: a control arm answers an operation with more "
                        "than 7 parameters"));
  }
  f->arm = arm;
  f->env = env;
  f->nargs = nargs;
  for (i = 0; i < nargs; i++) f->args[i] = args[i];
  dawn_ctl_pending = f;
  /* The prompts between this raise and the target are saved across the
   * suspension and put back on the way in. Every drive between here and `f`
   * stops in the loop above without popping its own frame off the chain, and
   * nothing re-pushes them when the outer prompt resumes. Restoring the saved
   * head restores the right chain rather than a stale one, because the
   * activations are shared objects and `drive` rewrites `prev` on every
   * entry: the saved head still ends at `f`, and `f`'s `prev` is whatever was
   * installed where the resumption happened. That is the deep-handler rule
   * and the "resumed somewhere else" rule in one line. */
  saved = dawn_ctl_top;
  if (dawn_ctl_cur == NULL) {
    fflush(stdout);
    fputs("dawn: a `ctl` operation was raised outside every carrier\n", stderr);
    abort();
  }
  dawn_ctl_hand_back(dawn_ctl_cur);
  dawn_ctl_top = saved;
  v = f->resume;
  f->resume = NULL;
  return v;
}

/* `discard(k)` -- abandon a computation and let it release what it holds.
 *
 * WHAT IT IS. Every system in the survey that runs cleanup on abandonment
 * turns the drop into a run: an abort is injected at the suspension point and
 * the ordinary unwinder does the rest (OCaml `discontinue`, Wasm
 * `resume_throw`, Python `GeneratorExit`, Koka `k(Finalize(v))`). Here the
 * injected abort is the forced unwind of the carrier and the "ordinary
 * unwinder" is #193's, so this function is mostly bookkeeping around
 * `dawn_ctl_carrier_reclaim`.
 *
 * WHY THE CHECK IS DYNAMIC. `k` is an ordinary `fn(R) -> A` (design 11.2) and
 * nothing in the type says which function values are continuations. So this
 * asks the value: a closure whose code pointer is `dawn_ctl_k_apply` and
 * nothing else. That is the same discipline one-shot itself runs under -- the
 * type does not say "at most once" either, and the second call is a panic.
 *
 * THE TICKET. `gen` is bumped here exactly as a resumption bumps it, so
 * discard-then-resume, resume-then-discard and discard-twice are one test and
 * one family of messages.
 *
 * The argument is borrowed, like every intrinsic's (perceus-design.md 5.1).
 * `ev` is the evidence slot the `!e` binder buys and is not read: the
 * continuation carries its own pack (see the header). */
dawn_unit dawn_discard(void *kv, void *ev) {
  dawn_clo *k;
  dawn_ctl *f;
  dawn_carrier *c;
  (void)ev;
  if (kv == NULL || dawn_is_imm(kv) || ((dawn_hdr *)kv)->kind != DAWN_K_CLO ||
      ((dawn_clo *)kv)->fn != (void *)dawn_ctl_k_apply) {
    dawn_panic(DAWN_LIT("dawn: `discard` expects a continuation"));
  }
  k = (dawn_clo *)kv;
  f = (dawn_ctl *)k->caps[0].p;
  if (k->caps[1].i != f->gen) {
    dawn_panic(DAWN_LIT("dawn: continuation discarded after it was already "
                        "used"));
  }
  f->gen++;
  c = f->carrier;
  if (c != NULL) {
    dawn_ctl_discard_depth++;
    dawn_ctl_carrier_reclaim(c, true);
    f->carrier = NULL;
    dawn_ctl_discard_depth--;
    /* A release failed on the way down. The walk finished first -- every
     * other release still ran -- and the failure is delivered here, where the
     * caller of `discard` stands. */
    if (f->failed) {
      dawn_failure owed = f->fail;
      f->failed = false;
      f->fail.msg = NULL;
      dawn_reraise(owed);
    }
  }
  return DAWN_UNIT;
}

#else

/* wasm32-wasi has no threads, and the reason one-shot resumption stops here
 * is not the missing primitive: every turn re-enters `main` from scratch
 * (nmain's reactor driver), so no Dawn stack survives a turn boundary, which
 * is the only place a reactor would want to suspend one (design 3.4). The
 * refusal is at run time rather than in the emitter because the emitter is
 * shared: the same C is compiled for both targets. */
void *dawn_ctl_enter(int64_t hid, void *rest, void *evs) {
  (void)hid;
  (void)rest;
  (void)evs;
  dawn_panic(DAWN_LIT("dawn: one-shot resumption is not available on wasm"));
  return NULL;
}

void *dawn_ctl_yield(int64_t hid, void *arm, void *env, int64_t nargs,
                     void **args) {
  (void)hid;
  (void)arm;
  (void)env;
  (void)nargs;
  (void)args;
  dawn_panic(DAWN_LIT("dawn: one-shot resumption is not available on wasm"));
  return NULL;
}

dawn_unit dawn_discard(void *kv, void *ev) {
  (void)kv;
  (void)ev;
  dawn_panic(DAWN_LIT("dawn: one-shot resumption is not available on wasm"));
  return DAWN_UNIT;
}

#endif

/* ---- code-point classification (char_is_*) ---------------------------- */

/* Membership in a sorted, disjoint set of ranges (dawn_rt.h). Out-of-range and
 * negative inputs fall out as false, which is the answer: the intrinsic takes
 * an Int and nothing says it is a code point. */
static bool dawn_cp_in(int64_t c, const dawn_cp_range *rs, size_t n) {
  /* n == 0 is not an empty set -- no real table is empty. It is the emitter
   * saying nothing reachable reads this one (reach.dawn), so getting here
   * means the pruning was wrong; answer loudly rather than "false". */
  if (n == 0) dawn_panic(DAWN_LIT("unicode table pruned but reached"));
  size_t lo = 0, hi = n;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (c < rs[mid].lo) {
      hi = mid;
    } else if (c > rs[mid].hi) {
      lo = mid + 1;
    } else {
      return true;
    }
  }
  return false;
}

bool dawn_char_is_letter(int64_t c) {
  return dawn_cp_in(c, dawn_letter_ranges, (size_t)dawn_letter_ranges_n);
}

bool dawn_char_is_digit(int64_t c) {
  return dawn_cp_in(c, dawn_digit_ranges, (size_t)dawn_digit_ranges_n);
}

/* Not a table of its own: Java defines isLetterOrDigit this way, so a third
 * set would be a third thing to keep in agreement with the other two. */
bool dawn_char_is_alnum(int64_t c) {
  return dawn_char_is_letter(c) || dawn_char_is_digit(c);
}

bool dawn_char_is_upper(int64_t c) {
  return dawn_cp_in(c, dawn_upper_class_ranges, (size_t)dawn_upper_class_ranges_n);
}

bool dawn_char_is_lower(int64_t c) {
  return dawn_cp_in(c, dawn_lower_class_ranges, (size_t)dawn_lower_class_ranges_n);
}

/* Whitespace is the one set small enough that it used to be written out here
 * by hand, and the hand-written version was right -- but it was a second
 * definition, and being right is a property that has to be maintained rather
 * than one that holds. U+00A0, U+2007 and U+202F are separators and are *not*
 * whitespace, which is the part that surprises; the table says so. */
bool dawn_char_is_space(int64_t c) {
  return dawn_cp_in(c, dawn_space_ranges, (size_t)dawn_space_ranges_n);
}

/* ---- Array: the backend's one collection primitive ---- */

#define DAWN_ARRAY_MIN_CAP 8

static dawn_array_buf *dawn_array_buf_new(int32_t cap) {
  dawn_array_buf *b = (dawn_array_buf *)dawn_alloc(sizeof(dawn_array_buf));
  dawn_hdr_init(&b->h, DAWN_K_ARRAY_BUF);
  if (cap < DAWN_ARRAY_MIN_CAP) {
    cap = DAWN_ARRAY_MIN_CAP;
  }
  b->data = (void **)dawn_alloc((size_t)cap * sizeof(void *));
  b->cap = cap;
  b->high = 0;
  return b;
}

static dawn_array *dawn_array_of(dawn_array_buf *b, int32_t len) {
  dawn_array *a = (dawn_array *)dawn_alloc(sizeof(dawn_array));
  dawn_hdr_init(&a->h, DAWN_K_ARRAY);
  a->buf = b;
  a->len = len;
  return a;
}

dawn_array *dawn_array_new(void) {
  return dawn_array_of(dawn_array_buf_new(DAWN_ARRAY_MIN_CAP), 0);
}

int64_t dawn_array_len(const dawn_array *a) { return (int64_t)a->len; }

/* The bounds panic, worded exactly as the JVM's `array_bounds_panic`
 * (jvm/rtclasses.dawn) words it. A panic message is a value once
 * `catch_panic` hands it back, and a pure one since that barrier stopped
 * charging `io` (docs/effects-window-design.md 4), so the two backends must
 * not disagree on it: this used to say `Array index out of bounds` with no
 * index and no length (ARCH-N13). */
static void dawn_array_bounds_panic(int64_t i, int64_t len) {
  char buf[96];
  int n = snprintf(buf, sizeof buf, "array index %lld out of bounds for length %lld",
                   (long long)i, (long long)len);
  /* a stack string: `dawn_raise` copies the message into the payload */
  dawn_panic(dawn_str_lit(buf, n));
}

/* Bounds are the caller's business on the JVM too -- std/pvec and std/hamt
 * index within a length they just read. A check here is cheap next to what a
 * wild read costs, and native has no verifier to catch it. */
void *dawn_array_get(const dawn_array *a, int64_t i) {
  if (i < 0 || i >= (int64_t)a->len) {
    dawn_array_bounds_panic(i, (int64_t)a->len);
  }
  return a->buf->data[i];
}

/* The frontier slot has never belonged to any version, so writing it in place
 * cannot be observed. Anything else copies. */
dawn_array *dawn_array_push(dawn_array *a, void *x) {
  dawn_array_buf *b = a->buf;
  if (a->len == b->high && a->len < b->cap) {
    b->data[a->len] = dawn_dup(x);
    b->high = a->len + 1;
    return dawn_array_of(dawn_dup(b), a->len + 1);
  }
  int32_t cap = a->len + 1;
  if (cap < b->cap) {
    cap = b->cap;
  }
  if (cap < a->len * 2) {
    cap = a->len * 2;
  }
  dawn_array_buf *nb = dawn_array_buf_new(cap);
  for (int32_t k = 0; k < a->len; k++) {
    nb->data[k] = dawn_dup(a->buf->data[k]);
  }
  nb->data[a->len] = dawn_dup(x);
  nb->high = a->len + 1;
  return dawn_array_of(nb, a->len + 1);
}

/* `a = push(a, x)` with the references handled: consumes the element and the
 * old header. The borrowing push returns a fresh header, so a loop that just
 * reassigns floors one header and one element reference per iteration -- the
 * runtime's own accumulation loops did (perceus-design.md 5.5: a runtime
 * function calling a primitive owes the same references emitted code would),
 * and so did the emitter's list-literal loop, whose elements arrive owned. */
dawn_array *dawn_array_push_own(dawn_array *a, void *x) {
  dawn_array *r = dawn_array_push(a, x);
  dawn_drop(x);
  dawn_drop(a);
  return r;
}

/* `array_extend(a, b)`: `a` then every element of `b`, both borrowed. The bulk
 * form of push with push's fast path: when `a` ends at the buffer's high-water
 * mark and the buffer has room for all of `b`, the slots were never any
 * version's, so they are written in place. Each element is dup'd for the
 * buffer that now holds it, which is the one reference-count site this adds.
 * `b` may be `a`: the slots read are below `a->len`, the slots written at or
 * above it. */
dawn_array *dawn_array_extend(const dawn_array *a, const dawn_array *b) {
  int32_t n = a->len;
  int32_t m = b->len;
  if (m == 0) {
    return (dawn_array *)dawn_dup((void *)a);
  }
  dawn_array_buf *buf = a->buf;
  if (n == buf->high && (int64_t)n + m <= (int64_t)buf->cap) {
    for (int32_t k = 0; k < m; k++) {
      buf->data[n + k] = dawn_dup(b->buf->data[k]);
    }
    buf->high = n + m;
    return dawn_array_of(dawn_dup(buf), n + m);
  }
  int32_t cap = n + m;
  if (cap < n * 2) {
    cap = n * 2;
  }
  dawn_array_buf *nb = dawn_array_buf_new(cap);
  for (int32_t k = 0; k < n; k++) {
    nb->data[k] = dawn_dup(buf->data[k]);
  }
  for (int32_t k = 0; k < m; k++) {
    nb->data[n + k] = dawn_dup(b->buf->data[k]);
  }
  nb->high = n + m;
  return dawn_array_of(nb, n + m);
}

/* The slice panic, worded exactly as the JVM's `gen_array_slice`
 * (jvm/rtclasses.dawn) words it, for the reason the bounds panic above is. */
static void dawn_array_slice_panic(int64_t from, int64_t to, int64_t len) {
  char buf[128];
  int n = snprintf(buf, sizeof buf, "array slice [%lld, %lld) out of bounds for length %lld",
                   (long long)from, (long long)to, (long long)len);
  dawn_panic(dawn_str_lit(buf, n));
}

/* `array_slice(a, from, to)`: a copy of `a[from, to)`, borrowed in, owned out.
 * A range outside `[0, len]` or with `from > to` panics; clamping is the
 * caller's business (std's range functions), not this primitive's. */
dawn_array *dawn_array_slice(const dawn_array *a, int64_t from, int64_t to) {
  if (from < 0 || to > (int64_t)a->len || from > to) {
    dawn_array_slice_panic(from, to, (int64_t)a->len);
  }
  int32_t n = (int32_t)(to - from);
  dawn_array_buf *nb = dawn_array_buf_new(n);
  for (int32_t k = 0; k < n; k++) {
    nb->data[k] = dawn_dup(a->buf->data[from + k]);
  }
  nb->high = n;
  return dawn_array_of(nb, n);
}

/* `dawn_array_with_inplace` and `dawn_array_with_copied` live in `dawn_domain_head`. */

/* Consumes `a` and `x` -- see the header: no watermark can say who still
 * reads slot `i`, but the counts can. Both the array and its buffer have to
 * be unique: an array alone at rc 1 may still share its buffer with another
 * version whose slots these are too. */
dawn_array *dawn_array_with(dawn_array *a, int64_t i, void *x) {
  if (i < 0 || i >= (int64_t)a->len) {
    /* Both arguments are owned (DAWN_CONSUMES), and a panic is a failure
     * `catch_panic` can resume from: the caller's frame no longer holds them,
     * so they are released here or nobody does. The length is read first,
     * since the drop may free the array. */
    int64_t len = (int64_t)a->len;
    dawn_drop(a);
    dawn_drop(x);
    dawn_array_bounds_panic(i, len);
  }
  if (!dawn_rc_leak && dawn_is_unique(a) && dawn_is_unique(a->buf)) {
    dawn_array_with_inplace++;
    void *old = a->buf->data[i];
    a->buf->data[i] = x;
    dawn_drop(old);
    return a;
  }
  dawn_array_with_copied++;
  dawn_array_buf *nb = dawn_array_buf_new(a->len);
  for (int32_t k = 0; k < a->len; k++) {
    /* the consumed `x` lands with the reference the caller handed over */
    nb->data[k] = (k == (int32_t)i) ? x : dawn_dup(a->buf->data[k]);
  }
  nb->high = a->len;
  dawn_array *r = dawn_array_of(nb, a->len);
  dawn_drop(a);
  return r;
}

/* `dawn_array_steal_taken` and `dawn_array_steal_dup` live in `dawn_domain_head`. */

/* Borrows `a` and answers an owned reference to slot `i`. Alone -- the array
 * and its buffer both unique, the same test `dawn_array_with` runs and for
 * the same reason: an array at rc 1 may still share its buffer with another
 * version whose slot this is too -- the slot's own reference is transferred
 * out and the slot left NULL. Shared, this is get+dup: someone else may still
 * read the slot, so its reference stays put.
 *
 * The caller's obligation on the unique path: overwrite slot `i` before
 * anything reads it (std/pvec steals a child and hands the array straight to
 * `dawn_array_with` on the same slot). Dropping the array instead is safe --
 * the release walk skips NULL slots -- but a read of the emptied slot is not.
 * Under --rc=leak counts only grow, so rc==1 cannot prove uniqueness and the
 * transfer is skipped, exactly as in `dawn_array_with`. */
void *dawn_array_steal(dawn_array *a, int64_t i) {
  if (i < 0 || i >= (int64_t)a->len) {
    dawn_array_bounds_panic(i, (int64_t)a->len);
  }
  if (!dawn_rc_leak && dawn_is_unique(a) && dawn_is_unique(a->buf)) {
    dawn_array_steal_taken++;
    void *x = a->buf->data[i];
    a->buf->data[i] = NULL;
    return x;
  }
  dawn_array_steal_dup++;
  return dawn_dup(a->buf->data[i]);
}

/* std/hamt counts set bits of a 32-way bitmap. Dawn's Int is signed 64-bit,
 * so this counts all 64 and lets the caller mask. */
int64_t dawn_popcount(int64_t n) {
  uint64_t v = (uint64_t)n;
  int64_t c = 0;
  while (v != 0) {
    v &= v - 1;
    c++;
  }
  return c;
}

/* ---- UTF-8 --------------------------------------------------------------
 *
 * `dawn_utf16_next` above walks a string as the JVM sees it, because hashing
 * and ordering are defined that way. These walk it as it is stored, which is
 * what positions and code points need. */

static int64_t dawn_utf8_seq(unsigned char c) {
  if (c < 0x80) return 1;
  if ((c & 0xE0) == 0xC0) return 2;
  if ((c & 0xF0) == 0xE0) return 3;
  return 4;
}

/* A byte offset lands between characters, rather than inside one. */
static bool dawn_utf8_boundary(dawn_str *s, int64_t i) {
  return i == s->len || ((unsigned char)s->p[i] & 0xC0) != 0x80;
}

/* The code point starting at `i`; `*n` receives its length in bytes. */
static uint32_t dawn_utf8_at(dawn_str *s, int64_t i, int64_t *n) {
  unsigned char c = (unsigned char)s->p[i];
  int64_t k = dawn_utf8_seq(c);
  if (i + k > s->len) k = s->len - i;
  uint32_t cp;
  if (k == 1) {
    cp = c;
  } else if (k == 2) {
    cp = c & 0x1Fu;
  } else if (k == 3) {
    cp = c & 0x0Fu;
  } else {
    cp = c & 0x07u;
  }
  for (int64_t j = 1; j < k; j++) {
    cp = (cp << 6) | ((unsigned char)s->p[i + j] & 0x3Fu);
  }
  *n = k;
  return cp;
}

/* `dawn_utf8_seq`, `dawn_utf8_boundary` and `dawn_utf8_at` above assume what
 * they walk is well-formed, and they are entitled to: every string the runtime
 * builds is built from valid UTF-8 or from a code point, and the doors foreign
 * bytes come through -- `dawn_bytes_decode_utf8` and `dawn_str_from_os` --
 * both validate. Do not make them strict -- they are on the cursor and case
 * paths, and the cost would be paid on every character of every lexer run.
 *
 * (The io_* readers used to copy operating-system bytes into a string without
 * looking at them, which is how a `c0 af` in a filename became a `/`. They go
 * through the walker now; #113 is that half, #112 was the decoder.)
 *
 * Strict UTF-8, for the decoder below. Rejects the overlong forms, the
 * surrogate halves and anything above U+10FFFF; on malformed input it answers
 * U+FFFD and reports, in `*n`, how many bytes go with that one replacement.
 * The rules are the JVM's, byte for byte, because `bytes_decode_utf8` has to
 * answer what `new String(bytes, UTF_8)` answers and
 * scripts/spike-native/bytes_decode.dawn compares them. */

static bool dawn_utf8_cont(unsigned char b) { return (b & 0xC0u) == 0x80u; }

/* The second byte of a three-byte sequence: E0 80..9F would be an overlong
 * form, and a non-continuation ends the sequence early. */
static bool dawn_utf8_bad3_2(unsigned char b1, unsigned char b2) {
  return (b1 == 0xE0u && (b2 & 0xE0u) == 0x80u) || !dawn_utf8_cont(b2);
}

/* The second byte of a four-byte sequence: below F0 90 is overlong, above
 * F4 8F is past U+10FFFF. */
static bool dawn_utf8_bad4_2(unsigned char b1, unsigned char b2) {
  return (b1 == 0xF0u && (b2 < 0x90u || b2 > 0xBFu)) ||
         (b1 == 0xF4u && (b2 & 0xF0u) != 0x80u) || !dawn_utf8_cont(b2);
}

/* One step: the code point starting at `i`, or U+FFFD for a malformed
 * sequence. `*n` is how far to advance -- never zero, so this terminates. */
static uint32_t dawn_utf8_step(const unsigned char *p, int64_t len, int64_t i,
                               int64_t *n) {
  unsigned char b1 = p[i];
  int64_t rest = len - i - 1;
  if (b1 < 0x80u) {
    *n = 1;
    return b1;
  }
  /* C0 and C1 lead only overlong forms, so the two-byte leads start at C2 */
  if (b1 >= 0xC2u && b1 <= 0xDFu) {
    if (rest >= 1 && dawn_utf8_cont(p[i + 1])) {
      *n = 2;
      return ((uint32_t)(b1 & 0x1Fu) << 6) | (uint32_t)(p[i + 1] & 0x3Fu);
    }
    *n = 1;
    return 0xFFFDu;
  }
  if (b1 >= 0xE0u && b1 <= 0xEFu) {
    if (rest >= 2) {
      unsigned char b2 = p[i + 1], b3 = p[i + 2];
      if (dawn_utf8_bad3_2(b1, b2)) {
        *n = 1;
        return 0xFFFDu;
      }
      if (!dawn_utf8_cont(b3)) {
        *n = 2;
        return 0xFFFDu;
      }
      uint32_t cp = ((uint32_t)(b1 & 0x0Fu) << 12) |
                    ((uint32_t)(b2 & 0x3Fu) << 6) | (uint32_t)(b3 & 0x3Fu);
      *n = 3;
      /* a surrogate half is not a code point a string may hold, and unlike
       * the two checks above this one costs the whole sequence */
      return (cp >= 0xD800u && cp <= 0xDFFFu) ? 0xFFFDu : cp;
    }
    /* cut short by the end of the input */
    if (rest == 1 && dawn_utf8_bad3_2(b1, p[i + 1])) {
      *n = 1;
      return 0xFFFDu;
    }
    *n = rest + 1;
    return 0xFFFDu;
  }
  if (b1 >= 0xF0u && b1 <= 0xF7u) {
    if (rest >= 3) {
      unsigned char b2 = p[i + 1], b3 = p[i + 2], b4 = p[i + 3];
      uint32_t cp =
          ((uint32_t)(b1 & 0x07u) << 18) | ((uint32_t)(b2 & 0x3Fu) << 12) |
          ((uint32_t)(b3 & 0x3Fu) << 6) | (uint32_t)(b4 & 0x3Fu);
      if (dawn_utf8_cont(b2) && dawn_utf8_cont(b3) && dawn_utf8_cont(b4) &&
          cp >= 0x10000u && cp <= 0x10FFFFu) {
        *n = 4;
        return cp;
      }
      /* malformed, and how much of it goes with the one replacement is
       * decided by how far the sequence got before it went wrong */
      if (b1 > 0xF4u || dawn_utf8_bad4_2(b1, b2)) {
        *n = 1;
        return 0xFFFDu;
      }
      if (!dawn_utf8_cont(b3)) {
        *n = 2;
        return 0xFFFDu;
      }
      *n = 3;
      return 0xFFFDu;
    }
    if (b1 > 0xF4u || (rest >= 1 && dawn_utf8_bad4_2(b1, p[i + 1]))) {
      *n = 1;
      return 0xFFFDu;
    }
    /* the lead and its second byte go together; a third byte that is not a
     * continuation is left for the next step to answer for */
    if (rest >= 2 && !dawn_utf8_cont(p[i + 2])) {
      *n = 2;
      return 0xFFFDu;
    }
    *n = rest + 1;
    return 0xFFFDu;
  }
  /* a continuation byte with nothing to continue, or F8..FF */
  *n = 1;
  return 0xFFFDu;
}

/* Writes at most four bytes; returns how many. */
static int64_t dawn_utf8_put(char *out, uint32_t cp) {
  if (cp < 0x80u) {
    out[0] = (char)cp;
    return 1;
  }
  if (cp < 0x800u) {
    out[0] = (char)(0xC0u | (cp >> 6));
    out[1] = (char)(0x80u | (cp & 0x3Fu));
    return 2;
  }
  if (cp < 0x10000u) {
    out[0] = (char)(0xE0u | (cp >> 12));
    out[1] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
    out[2] = (char)(0x80u | (cp & 0x3Fu));
    return 3;
  }
  out[0] = (char)(0xF0u | (cp >> 18));
  out[1] = (char)(0x80u | ((cp >> 12) & 0x3Fu));
  out[2] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
  out[3] = (char)(0x80u | (cp & 0x3Fu));
  return 4;
}

/* Every byte of `p[0, len)` is part of a well-formed sequence -- the same
 * question `dawn_utf8_step` already answers, asked without building anything.
 * One walker, two answers: a second copy of the rules would be a second place
 * for them to drift from the JVM's.
 *
 * `dawn_utf8_step` reports a malformed sequence as U+FFFD, and U+FFFD is also
 * a character a well-formed input may contain, so the two are told apart by
 * what was consumed: the real one is exactly its own three bytes, EF BF BD. */
static bool dawn_utf8_valid(const unsigned char *p, int64_t len) {
  int64_t i = 0;
  while (i < len) {
    int64_t n;
    uint32_t cp = dawn_utf8_step(p, len, i, &n);
    if (cp == 0xFFFDu &&
        !(n == 3 && p[i] == 0xEFu && p[i + 1] == 0xBFu && p[i + 2] == 0xBDu)) {
      return false;
    }
    i += n;
  }
  return true;
}

/* The replacement walk itself. Three bounds at 3 bytes per input byte: a valid
 * sequence never grows, and a replacement is three bytes for at least one byte
 * consumed. */
static dawn_str *dawn_utf8_replace(const unsigned char *p, int64_t len) {
  dawn_str *r = dawn_str_new(3 * len);
  char *buf = dawn_str_data(r);
  int64_t at = 0;
  int64_t i = 0;
  while (i < len) {
    int64_t n;
    uint32_t cp = dawn_utf8_step(p, len, i, &n);
    at += dawn_utf8_put(buf + at, cp);
    i += n;
  }
  return dawn_str_shrink(r, at);
}

/* Operating-system bytes -- a filename, an environment value, a line of stdin
 * -- as a string. The other door into the set of valid strings, and the one
 * #113 put a check on: these bytes used to be copied verbatim, so a malformed
 * name reached `dawn_utf8_at`, which is entitled to assume it never would.
 *
 * Replacement rather than refusal, because that is what the JVM does with the
 * same bytes: `System.getenv`, `File.list` and the `InputStreamReader` behind
 * `io_read_line` all decode with `CodingErrorAction.REPLACE`. Only
 * `io_read_file` reports, and it is the one primitive here that does not go
 * through this function.
 *
 * Valid input -- every read, on every machine whose paths are UTF-8 -- pays a
 * scan and then the same copy as before, rather than a scan and a rebuild. */
static dawn_str *dawn_str_from_os(const char *p, int64_t len) {
  if (dawn_utf8_valid((const unsigned char *)p, len)) return dawn_str_copy(p, len);
  return dawn_utf8_replace((const unsigned char *)p, len);
}

/* ---- cursors ---- */

int64_t dawn_cursor_start(dawn_str *s) {
  (void)s;
  return 0;
}

int64_t dawn_cursor_end(dawn_str *s) { return s->len; }

bool dawn_cursor_done(dawn_str *s, int64_t c) { return c >= s->len; }

int64_t dawn_cursor_char(dawn_str *s, int64_t c) {
  if (c < 0 || c >= s->len) return -1;
  int64_t n;
  return (int64_t)dawn_utf8_at(s, c, &n);
}

int64_t dawn_cursor_next(dawn_str *s, int64_t c) {
  if (c < 0) return 0;
  if (c >= s->len) return s->len;
  int64_t k = dawn_utf8_seq((unsigned char)s->p[c]);
  return c + k > s->len ? s->len : c + k;
}

int64_t dawn_cursor_prev(dawn_str *s, int64_t c) {
  if (c <= 0) return 0;
  if (c > s->len) c = s->len;
  int64_t i = c - 1;
  while (i > 0 && ((unsigned char)s->p[i] & 0xC0) == 0x80) i--;
  return i;
}

/* A copy now, not a shared-buffer view: a counted string's header has to be
 * findable from its pointer, and a mid-buffer pointer has no header. Slices
 * are token-sized in practice (the lexer is the caller that matters). */
dawn_str *dawn_cursor_slice(dawn_str *s, int64_t from, int64_t to) {
  if (from < 0 || to > s->len || from > to ||
      !dawn_utf8_boundary(s, from) || !dawn_utf8_boundary(s, to)) {
    dawn_panic(DAWN_LIT("cursor_slice: invalid cursor range"));
  }
  return dawn_str_copy(s->p + from, to - from);
}

/* ---- the str_* primitives ---- */

/* Simple (1:1) Unicode case mapping, out of the table the generated program
 * carries (dawn_rt.h, selfhost/src/embed/unicode_case.dawn). The JVM backend decodes
 * the same rows into dawn/rt/Strings, so the two backends are two
 * implementations of one mapping rather than two mappings
 * (native-backend-plan.md 14.12). scripts/unicode-contract/run.sh checks the
 * compiled result against the table, and the table against the JDK it was
 * generated from.
 *
 * This folded ASCII only until 2026-07-28, so every cased letter above U+007F
 * came back unchanged where the JVM folded it -- the one place a program could
 * see the backends differ with no panic saying so, and a `const` folded the
 * JVM's answer into a native binary. */
static int32_t dawn_case_cp(int32_t cp, const dawn_case_range *rs, size_t n) {
  size_t lo = 0, hi = n;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    if (cp < rs[mid].lo) {
      hi = mid;
    } else if (cp > rs[mid].hi) {
      lo = mid + 1;
    } else {
      return cp + rs[mid].delta;
    }
  }
  return cp;
}

/* Two passes: a mapped code point can be wider or narrower than the one it
 * replaces (U+0131 is two bytes and maps to one-byte `I`), so the output
 * length is not the input's and is not worth over-allocating four bytes a
 * character for. */
static dawn_str *dawn_case(dawn_str *s, bool up) {
  const dawn_case_range *rs = up ? dawn_upper_ranges : dawn_lower_ranges;
  size_t rn = (size_t)(up ? dawn_upper_ranges_n : dawn_lower_ranges_n);
  /* same contract as dawn_cp_in: a zero-length table is the emitter's claim
   * that this call cannot run (reach.dawn), not a mapping with no rows */
  if (rn == 0) dawn_panic(DAWN_LIT("unicode table pruned but reached"));
  int64_t out = 0;
  for (int64_t i = 0; i < s->len;) {
    int64_t n;
    uint32_t cp = dawn_utf8_at(s, i, &n);
    char scratch[4];
    out += dawn_utf8_put(scratch, (uint32_t)dawn_case_cp((int32_t)cp, rs, rn));
    i += n;
  }
  dawn_str *r = dawn_str_new(out);
  char *buf = dawn_str_data(r);
  int64_t at = 0;
  for (int64_t i = 0; i < s->len;) {
    int64_t n;
    uint32_t cp = dawn_utf8_at(s, i, &n);
    at += dawn_utf8_put(buf + at, (uint32_t)dawn_case_cp((int32_t)cp, rs, rn));
    i += n;
  }
  return r;
}

dawn_str *dawn_str_lower(dawn_str *s) { return dawn_case(s, false); }

dawn_str *dawn_str_upper(dawn_str *s) { return dawn_case(s, true); }

/* ---- parsing ----
 *
 * The accepted language of `parse_int` (any radix) and `parse_float` is an
 * EBNF in spec 11, and the scanner that enforces it is Dawn source
 * (std/fmt, audit RP-05) -- the integer parsers never reach this runtime at
 * all. What remains here is one conversion, `float_of_decimal`: fmt.atod
 * hands over a string its scanner already validated and trimmed, and asks
 * for the IEEE 754
 * round-to-nearest-even reading of it. On that subset strtod and Java's
 * Double.parseDouble are the same function (correct rounding is required of
 * both), so delegating cannot reintroduce host grammar skew; every input the
 * two hosts ever disagreed on (hex floats, "1.5f", "inf", Unicode digits) is
 * refused by the scanner before either host can see it. */

dawn_adt *dawn_float_of_decimal(dawn_str *s) {
  if (s->len == 0) return dawn_none();
  char *buf = (char *)dawn_alloc((size_t)s->len + 1);
  memcpy(buf, s->p, (size_t)s->len);
  buf[s->len] = '\0';
  char *end = NULL;
  double v = strtod(buf, &end);
  bool whole = end != NULL && *end == '\0';
  free(buf);
  return whole ? dawn_some(dawn_box_float(v)) : dawn_none();
}

/* ---- code points, and the list primitives that cross through Array ---- */

dawn_array *dawn_code_points(dawn_str *s) {
  dawn_array *a = dawn_array_new();
  int64_t i = 0;
  while (i < s->len) {
    int64_t n;
    uint32_t cp = dawn_utf8_at(s, i, &n);
    a = dawn_array_push_own(a, dawn_box_int((int64_t)cp));
    i += n;
  }
  return a;
}

/* Consumes `cps`: the array is the emitter's list-to-Array crossing temp
 * (emitc `to_host`), a value no Core node owns -- the reader is the only
 * party who can free it. Same for `join` and `io_run` below. */
dawn_str *dawn_from_code_points(dawn_array *cps) {
  int64_t n = dawn_array_len(cps);
  dawn_str *r = dawn_str_new(4 * n);
  char *buf = dawn_str_data(r);
  int64_t at = 0;
  for (int64_t i = 0; i < n; i++) {
    int64_t cp = dawn_peek_int(dawn_array_get(cps, i));
    if (cp < 0 || cp > 0x10FFFF) {
      dawn_panic(DAWN_LIT("from_code_points: not a valid code point"));
    }
    at += dawn_utf8_put(buf + at, (uint32_t)cp);
  }
  dawn_drop(cps);
  return dawn_str_shrink(r, at);
}

/* Consumes `parts` -- the crossing temp, see `from_code_points`. */
dawn_str *dawn_join(dawn_array *parts, dawn_str *sep) {
  int64_t n = dawn_array_len(parts);
  if (n == 0) {
    dawn_drop(parts);
    return dawn_str_empty;
  }
  int64_t total = sep->len * (n - 1);
  for (int64_t i = 0; i < n; i++) {
    /* a string element rides in the erased slot as itself, not in a box */
    total += ((dawn_str *)dawn_array_get(parts, i))->len;
  }
  dawn_str *r = dawn_str_new(total);
  char *buf = dawn_str_data(r);
  int64_t at = 0;
  for (int64_t i = 0; i < n; i++) {
    if (i > 0 && sep->len > 0) {
      memcpy(buf + at, sep->p, (size_t)sep->len);
      at += sep->len;
    }
    dawn_str *part = (dawn_str *)dawn_array_get(parts, i);
    if (part->len > 0) {
      memcpy(buf + at, part->p, (size_t)part->len);
      at += part->len;
    }
  }
  dawn_drop(parts);
  return r;
}

/* ---- bytes ---- */

static dawn_bytes *dawn_bytes_of(const unsigned char *p, int64_t len) {
  dawn_bytes *b = (dawn_bytes *)dawn_alloc(sizeof(dawn_bytes));
  dawn_hdr_init(&b->h, DAWN_K_BYTES);
  b->p = p;
  b->len = len;
  return b;
}

dawn_bytes *dawn_bytes_concat(const dawn_bytes *a, const dawn_bytes *b) {
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)(a->len + b->len) + 1);
  if (a->len > 0) memcpy(buf, a->p, (size_t)a->len);
  if (b->len > 0) memcpy(buf + a->len, b->p, (size_t)b->len);
  return dawn_bytes_of(buf, a->len + b->len);
}

bool dawn_bytes_eq(const dawn_bytes *a, const dawn_bytes *b) {
  if (a->len != b->len) return false;
  if (a->len == 0) return true;
  return memcmp(a->p, b->p, (size_t)a->len) == 0;
}

/* Decode the compiler's one literal format into an owned byte payload once.
 * Reuse the ordinary constructor and immortal helper rather than exposing
 * heap-header conventions to the emitter. No byte-sized heap objects. */
dawn_bytes *dawn_bytes_literal(const char *hex, int64_t len) {
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)len + 1);
  for (int64_t i = 0; i < len; i++) {
    unsigned char hi = (unsigned char)hex[2 * i];
    unsigned char lo = (unsigned char)hex[2 * i + 1];
    hi = hi <= '9' ? hi - '0' : hi - 'a' + 10;
    lo = lo <= '9' ? lo - '0' : lo - 'a' + 10;
    buf[i] = (unsigned char)((hi << 4) | lo);
  }
  buf[len] = 0;
  dawn_bytes *b = dawn_bytes_of(buf, len);
  dawn_immortal(b);
  return b;
}

dawn_bytes *dawn_bytes_utf8(dawn_str *s) {
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)s->len + 1);
  if (s->len > 0) memcpy(buf, s->p, (size_t)s->len);
  return dawn_bytes_of(buf, s->len);
}

/* ---- I64Buf (see dawn_rt.h) ----
 *
 * The panic wording is the JVM's, word for word (`gen_mem_class` in
 * jvm/rtclasses.dawn): a panic message is a value once `catch_panic` hands it
 * back, so the two backends must not disagree on it, and a test holds the
 * strings below to the JVM's constants. */
#define DAWN_I64BUF_MAX_LEN INT64_C(2147483639) /* 2^31 - 9, the JVM's limit; native agrees */

static void dawn_i64buf_panic(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));
static void dawn_i64buf_panic(const char *fmt, ...) {
  char buf[256];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(buf, sizeof buf, fmt, ap);
  va_end(ap);
  /* a stack string: `dawn_raise` copies the message into the payload */
  dawn_panic(dawn_str_lit(buf, n));
  __builtin_unreachable(); /* a panic unwinds; it never returns here */
}

void dawn_i64buf_oob(int64_t i, int64_t len) {
  dawn_i64buf_panic("I64Buf index %lld out of bounds for length %lld", (long long)i, (long long)len);
  __builtin_unreachable(); /* a panic unwinds; it never returns here */
}

/* Zero-filled: the elements are `calloc`ed with the header, so no program can
 * read memory it did not write. */
dawn_i64buf *dawn_i64buf_new(int64_t n) {
  if (n < 0) {
    dawn_i64buf_panic("I64Buf.new: negative length %lld", (long long)n);
  }
  if (n > DAWN_I64BUF_MAX_LEN) {
    dawn_i64buf_panic("I64Buf.new: length %lld is too large", (long long)n);
  }
  dawn_i64buf *b = (dawn_i64buf *)calloc(1, sizeof(dawn_i64buf) + (size_t)n * sizeof(int64_t));
  if (b == NULL) {
    fputs("dawn: out of memory\n", stderr);
    exit(1);
  }
  dawn_hdr_init(&b->h, DAWN_K_I64BUF);
  b->len = n;
  return b;
}

/* `0 <= from <= to <= len` or a panic: a range write that clamped would turn
 * an out-of-range bug into a few elements quietly not written. */
dawn_unit dawn_i64buf_fill(dawn_i64buf *b, int64_t from, int64_t to, int64_t v) {
  if (from < 0 || to > b->len || from > to) {
    dawn_i64buf_panic("I64Buf.fill: range [%lld, %lld) out of bounds for length %lld", (long long)from,
                      (long long)to, (long long)b->len);
  }
  for (int64_t k = from; k < to; k++) b->data[k] = v;
  return DAWN_UNIT;
}

/* memmove: `dst` and `src` may be the same buffer with overlapping ranges.
 * The bound is tested as `at > len - n`, which cannot overflow once `n >= 0`
 * has been checked and `len` is below 2^31. */
dawn_unit dawn_i64buf_copy_from(dawn_i64buf *dst, int64_t dst_at, const dawn_i64buf *src,
                                int64_t src_at, int64_t n) {
  if (n < 0 || dst_at < 0 || src_at < 0 || dst_at > dst->len - n || src_at > src->len - n) {
    dawn_i64buf_panic("I64Buf.copy_from: range out of bounds (dst_at %lld, src_at %lld, "
                      "n %lld) for dst length %lld and src length %lld",
                      (long long)dst_at, (long long)src_at, (long long)n, (long long)dst->len,
                      (long long)src->len);
  }
  memmove(dst->data + dst_at, src->data + src_at, (size_t)n * sizeof(int64_t));
  return DAWN_UNIT;
}

/* ---- F64Buf (see dawn_rt.h) ----
 *
 * I64Buf's twin over doubles, with the same wording under the name `F64Buf`
 * (jvm/rtclasses.dawn builds both families from one generator). Elements are
 * stored and read as doubles and never go through arithmetic or a conversion,
 * so the bits survive. */
static void dawn_f64buf_panic(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));
static void dawn_f64buf_panic(const char *fmt, ...) {
  char buf[256];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(buf, sizeof buf, fmt, ap);
  va_end(ap);
  dawn_panic(dawn_str_lit(buf, n));
  __builtin_unreachable(); /* a panic unwinds; it never returns here */
}

void dawn_f64buf_oob(int64_t i, int64_t len) {
  dawn_f64buf_panic("F64Buf index %lld out of bounds for length %lld", (long long)i, (long long)len);
  __builtin_unreachable(); /* a panic unwinds; it never returns here */
}

/* Zero-filled by `calloc`; all-zero bits are +0.0. */
dawn_f64buf *dawn_f64buf_new(int64_t n) {
  if (n < 0) {
    dawn_f64buf_panic("F64Buf.new: negative length %lld", (long long)n);
  }
  if (n > DAWN_I64BUF_MAX_LEN) {
    dawn_f64buf_panic("F64Buf.new: length %lld is too large", (long long)n);
  }
  dawn_f64buf *b = (dawn_f64buf *)calloc(1, sizeof(dawn_f64buf) + (size_t)n * sizeof(double));
  if (b == NULL) {
    fputs("dawn: out of memory\n", stderr);
    exit(1);
  }
  dawn_hdr_init(&b->h, DAWN_K_F64BUF);
  b->len = n;
  return b;
}

dawn_unit dawn_f64buf_fill(dawn_f64buf *b, int64_t from, int64_t to, double v) {
  if (from < 0 || to > b->len || from > to) {
    dawn_f64buf_panic("F64Buf.fill: range [%lld, %lld) out of bounds for length %lld", (long long)from,
                      (long long)to, (long long)b->len);
  }
  for (int64_t k = from; k < to; k++) b->data[k] = v;
  return DAWN_UNIT;
}

dawn_unit dawn_f64buf_copy_from(dawn_f64buf *dst, int64_t dst_at, const dawn_f64buf *src,
                                int64_t src_at, int64_t n) {
  if (n < 0 || dst_at < 0 || src_at < 0 || dst_at > dst->len - n || src_at > src->len - n) {
    dawn_f64buf_panic("F64Buf.copy_from: range out of bounds (dst_at %lld, src_at %lld, "
                      "n %lld) for dst length %lld and src length %lld",
                      (long long)dst_at, (long long)src_at, (long long)n, (long long)dst->len,
                      (long long)src->len);
  }
  memmove(dst->data + dst_at, src->data + src_at, (size_t)n * sizeof(double));
  return DAWN_UNIT;
}

int64_t dawn_bytes_len(const dawn_bytes *b) { return b->len; }

int64_t dawn_bytes_at(const dawn_bytes *b, int64_t i) {
  if (i < 0 || i >= b->len) return -1;
  return (int64_t)b->p[i];
}

dawn_bytes *dawn_bytes_slice(const dawn_bytes *b, int64_t from, int64_t to) {
  /* both ends clamped into range first, as the JVM backend's bytes_clamp does */
  if (from < 0) from = 0;
  if (from > b->len) from = b->len;
  if (to < 0) to = 0;
  if (to > b->len) to = b->len;
  /* `start > end` yields empty, which is what std/bytes.slice documents and
   * what the JVM's bytes_clamp path does. This panicked instead until
   * 2026-07-28 -- under this very comment. */
  if (from > to) to = from;
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)(to - from) + 1);
  if (to > from) memcpy(buf, b->p + from, (size_t)(to - from));
  return dawn_bytes_of(buf, to - from);
}

/* ---- Int <-> bytes, one loop per call (docs/bulk-array-bytes-design.md) ----
 *
 * The panic sentences are the JVM runtime's (`int_width` and `unpack_count` in
 * jvm/rtclasses.dawn) word for word: a panic message is a value once
 * `catch_panic` hands it back, so the two backends may not disagree on it.
 * scripts/bytes-pack-contract holds them together.
 *
 * The array's slots are boxes (`dawn_box`), so the loop still reads each one;
 * what it does not do is allocate per element on the way in, or grow an array
 * one push at a time on the way out. Unpack asks for the whole buffer up
 * front and fills it once, which is the difference between 8 ms and 30 ms at
 * a million elements (the K0 measurement in the design). */
static void dawn_bytes_panic_width(const char *who, int64_t width) {
  char msg[96];
  int n = snprintf(msg, sizeof msg, "bytes.%s: width %lld is not 1, 2, 4 or 8", who,
                   (long long)width);
  dawn_panic(dawn_str_lit(msg, n));
}

/* The low `w` bytes of `x` at `p`, little or big end first. `w` is a
 * compile-time constant at every call below, so each case is a plain store
 * (and a bswap for the big end) after inlining. */
static inline void dawn_put_int(unsigned char *p, uint64_t x, int w, bool little) {
  for (int k = 0; k < w; k++) {
    p[little ? k : w - 1 - k] = (unsigned char)(x >> (8 * k));
  }
}

static inline uint64_t dawn_get_int(const unsigned char *p, int w, bool little) {
  uint64_t x = 0;
  for (int k = 0; k < w; k++) {
    x |= (uint64_t)p[little ? k : w - 1 - k] << (8 * k);
  }
  return x;
}

dawn_bytes *dawn_bytes_pack_int(const dawn_array *a, int64_t width, bool little) {
  if (width != 1 && width != 2 && width != 4 && width != 8) {
    dawn_bytes_panic_width("pack", width);
  }
  int64_t n = dawn_array_len(a);
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)(n * width) + 1);
  void **slots = a->buf->data;
#define DAWN_PACK_LOOP(W)                                                  \
  for (int64_t i = 0; i < n; i++) {                                        \
    dawn_put_int(buf + i * (W), (uint64_t)dawn_peek_int(slots[i]),           \
                 (W), little);                                             \
  }
  switch (width) {
    case 1: DAWN_PACK_LOOP(1) break;
    case 2: DAWN_PACK_LOOP(2) break;
    case 4: DAWN_PACK_LOOP(4) break;
    default: DAWN_PACK_LOOP(8) break;
  }
#undef DAWN_PACK_LOOP
  return dawn_bytes_of(buf, n * width);
}

dawn_array *dawn_bytes_unpack_int(const dawn_bytes *b, int64_t width, bool is_signed,
                                  bool little) {
  if (width != 1 && width != 2 && width != 4 && width != 8) {
    dawn_bytes_panic_width("unpack", width);
  }
  if (b->len % width != 0) {
    char msg[96];
    int m = snprintf(msg, sizeof msg, "bytes.unpack: length %lld is not a multiple of %lld",
                     (long long)b->len, (long long)width);
    dawn_panic(dawn_str_lit(msg, m));
  }
  int32_t n = (int32_t)(b->len / width);
  dawn_array_buf *nb = dawn_array_buf_new(n);
  void **slots = nb->data;
  const unsigned char *p = b->p;
  /* sign extension without a shift of a negative: flip the sign bit, then
   * subtract it back out (all in uint64_t, so nothing overflows) */
#define DAWN_UNPACK_LOOP(W)                                                \
  for (int32_t i = 0; i < n; i++) {                                        \
    uint64_t v = dawn_get_int(p + (int64_t)i * (W), (W), little);          \
    if (is_signed && (W) < 8) {                                            \
      uint64_t m = (uint64_t)1 << (8 * (W)-1);                             \
      v = (v ^ m) - m;                                                     \
    }                                                                      \
    slots[i] = dawn_box_int((int64_t)v);                                   \
  }
  switch (width) {
    case 1: DAWN_UNPACK_LOOP(1) break;
    case 2: DAWN_UNPACK_LOOP(2) break;
    case 4: DAWN_UNPACK_LOOP(4) break;
    default: DAWN_UNPACK_LOOP(8) break;
  }
#undef DAWN_UNPACK_LOOP
  nb->high = n;
  return dawn_array_of(nb, n);
}

/* ---- Float <-> bytes, the same two loops over double boxes ----
 *
 * Width 8 moves the double's bits through `memcpy` into a `uint64_t` and never
 * through arithmetic, so a NaN keeps its payload and sign and `-0.0` stays
 * `-0.0` (the JVM twin uses the raw bit conversions for the same reason).
 * Width 4 is the C conversion to `float`, IEEE round to nearest even, and its
 * bits go the same way; a NaN's payload is not promised across it. Widening a
 * `float` back is exact. */
static void dawn_bytes_panic_float_width(const char *who, int64_t width) {
  char msg[96];
  int n = snprintf(msg, sizeof msg, "bytes.%s: width %lld is not 4 or 8", who, (long long)width);
  dawn_panic(dawn_str_lit(msg, n));
}

dawn_bytes *dawn_bytes_pack_float(const dawn_array *a, int64_t width, bool little) {
  if (width != 4 && width != 8) {
    dawn_bytes_panic_float_width("pack", width);
  }
  int64_t n = dawn_array_len(a);
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)(n * width) + 1);
  void **slots = a->buf->data;
  if (width == 8) {
    for (int64_t i = 0; i < n; i++) {
      double d = ((dawn_box *)slots[i])->val.f;
      uint64_t bits;
      memcpy(&bits, &d, sizeof bits);
      dawn_put_int(buf + i * 8, bits, 8, little);
    }
  } else {
    for (int64_t i = 0; i < n; i++) {
      float f = (float)((dawn_box *)slots[i])->val.f;
      uint32_t bits;
      memcpy(&bits, &f, sizeof bits);
      dawn_put_int(buf + i * 4, bits, 4, little);
    }
  }
  return dawn_bytes_of(buf, n * width);
}

dawn_array *dawn_bytes_unpack_float(const dawn_bytes *b, int64_t width, bool little) {
  if (width != 4 && width != 8) {
    dawn_bytes_panic_float_width("unpack", width);
  }
  if (b->len % width != 0) {
    char msg[96];
    int m = snprintf(msg, sizeof msg, "bytes.unpack: length %lld is not a multiple of %lld",
                     (long long)b->len, (long long)width);
    dawn_panic(dawn_str_lit(msg, m));
  }
  int32_t n = (int32_t)(b->len / width);
  dawn_array_buf *nb = dawn_array_buf_new(n);
  void **slots = nb->data;
  const unsigned char *p = b->p;
  if (width == 8) {
    for (int32_t i = 0; i < n; i++) {
      uint64_t bits = dawn_get_int(p + (int64_t)i * 8, 8, little);
      double d;
      memcpy(&d, &bits, sizeof d);
      slots[i] = dawn_box_float(d);
    }
  } else {
    for (int32_t i = 0; i < n; i++) {
      uint32_t bits = (uint32_t)dawn_get_int(p + (int64_t)i * 4, 4, little);
      float f;
      memcpy(&f, &bits, sizeof f);
      slots[i] = dawn_box_float((double)f);
    }
  }
  nb->high = n;
  return dawn_array_of(nb, n);
}

/* ---- Buffer endpoints: I64Buf / F64Buf <-> bytes (docs/mem-buffer-design.md 7) ----
 *
 * The same loops as the Array family above with the flat elements read
 * directly, so there is no box to open on the way in and none to allocate on
 * the way out. The panic sentences are the Array family's, word for word: the
 * semantics are the batch line's, not a second set. A little-endian host
 * writing width 8 little is the identity on the bytes, and that case is one
 * `memcpy`. */
static bool dawn_host_is_little(void) {
  const uint16_t one = 1;
  unsigned char c;
  memcpy(&c, &one, 1);
  return c == 1;
}

static void dawn_bytes_panic_ragged(int64_t len, int64_t width) {
  char msg[96];
  int m = snprintf(msg, sizeof msg, "bytes.unpack: length %lld is not a multiple of %lld",
                   (long long)len, (long long)width);
  dawn_panic(dawn_str_lit(msg, m));
}

dawn_bytes *dawn_i64buf_pack(const dawn_i64buf *b, int64_t width, bool little) {
  if (width != 1 && width != 2 && width != 4 && width != 8) {
    dawn_bytes_panic_width("pack", width);
  }
  int64_t n = b->len;
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)(n * width) + 1);
  if (width == 8 && little == dawn_host_is_little()) {
    if (n > 0) memcpy(buf, b->data, (size_t)n * 8);
    return dawn_bytes_of(buf, n * 8);
  }
#define DAWN_PACK_LOOP(W)                                                  \
  for (int64_t i = 0; i < n; i++) {                                        \
    dawn_put_int(buf + i * (W), (uint64_t)b->data[i], (W), little);        \
  }
  switch (width) {
    case 1: DAWN_PACK_LOOP(1) break;
    case 2: DAWN_PACK_LOOP(2) break;
    case 4: DAWN_PACK_LOOP(4) break;
    default: DAWN_PACK_LOOP(8) break;
  }
#undef DAWN_PACK_LOOP
  return dawn_bytes_of(buf, n * width);
}

dawn_i64buf *dawn_i64buf_unpack(const dawn_bytes *bs, int64_t width, bool is_signed, bool little) {
  if (width != 1 && width != 2 && width != 4 && width != 8) {
    dawn_bytes_panic_width("unpack", width);
  }
  if (bs->len % width != 0) {
    dawn_bytes_panic_ragged(bs->len, width);
  }
  int64_t n = bs->len / width;
  dawn_i64buf *out = dawn_i64buf_new(n);
  const unsigned char *p = bs->p;
  if (width == 8 && little == dawn_host_is_little()) {
    if (n > 0) memcpy(out->data, p, (size_t)n * 8);
    return out;
  }
#define DAWN_UNPACK_LOOP(W)                                                \
  for (int64_t i = 0; i < n; i++) {                                        \
    uint64_t v = dawn_get_int(p + i * (W), (W), little);                   \
    if (is_signed && (W) < 8) {                                            \
      uint64_t m = (uint64_t)1 << (8 * (W)-1);                             \
      v = (v ^ m) - m;                                                     \
    }                                                                      \
    out->data[i] = (int64_t)v;                                             \
  }
  switch (width) {
    case 1: DAWN_UNPACK_LOOP(1) break;
    case 2: DAWN_UNPACK_LOOP(2) break;
    case 4: DAWN_UNPACK_LOOP(4) break;
    default: DAWN_UNPACK_LOOP(8) break;
  }
#undef DAWN_UNPACK_LOOP
  return out;
}

dawn_bytes *dawn_f64buf_pack(const dawn_f64buf *b, int64_t width, bool little) {
  if (width != 4 && width != 8) {
    dawn_bytes_panic_float_width("pack", width);
  }
  int64_t n = b->len;
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)(n * width) + 1);
  if (width == 8) {
    if (little == dawn_host_is_little()) {
      if (n > 0) memcpy(buf, b->data, (size_t)n * 8);
    } else {
      for (int64_t i = 0; i < n; i++) {
        uint64_t bits;
        memcpy(&bits, &b->data[i], sizeof bits);
        dawn_put_int(buf + i * 8, bits, 8, little);
      }
    }
  } else {
    for (int64_t i = 0; i < n; i++) {
      float f = (float)b->data[i];
      uint32_t bits;
      memcpy(&bits, &f, sizeof bits);
      dawn_put_int(buf + i * 4, bits, 4, little);
    }
  }
  return dawn_bytes_of(buf, n * width);
}

dawn_f64buf *dawn_f64buf_unpack(const dawn_bytes *bs, int64_t width, bool little) {
  if (width != 4 && width != 8) {
    dawn_bytes_panic_float_width("unpack", width);
  }
  if (bs->len % width != 0) {
    dawn_bytes_panic_ragged(bs->len, width);
  }
  int64_t n = bs->len / width;
  dawn_f64buf *out = dawn_f64buf_new(n);
  const unsigned char *p = bs->p;
  if (width == 8) {
    if (little == dawn_host_is_little()) {
      if (n > 0) memcpy(out->data, p, (size_t)n * 8);
    } else {
      for (int64_t i = 0; i < n; i++) {
        uint64_t bits = dawn_get_int(p + i * 8, 8, little);
        memcpy(&out->data[i], &bits, sizeof bits);
      }
    }
  } else {
    for (int64_t i = 0; i < n; i++) {
      uint32_t bits = (uint32_t)dawn_get_int(p + i * 4, 4, little);
      float f;
      memcpy(&f, &bits, sizeof f);
      out->data[i] = (double)f;
    }
  }
  return out;
}

/* Malformed input is replaced, not refused -- what `new String(bytes,
 * charset)` does. One U+FFFD per malformed sequence, not per byte: how many
 * bytes a replacement stands for is `dawn_utf8_step`'s answer, and it is the
 * JVM's answer.
 *
 * This is one of the two doors foreign bytes enter a string through -- the
 * other is `dawn_str_from_os`, which walks the same rules -- so it is one of
 * the two places validity is established, and everything downstream may assume
 * it. */
dawn_str *dawn_bytes_decode_utf8(const dawn_bytes *b) {
  return dawn_utf8_replace(b->p, b->len);
}

/* The bits of a double, by memcpy: a cast through a pointer or a union read is
 * what the strict-aliasing rules leave open, memcpy is what they allow, and
 * the compiler turns it into a register move. A NaN keeps its payload. */
int64_t dawn_float_to_bits(double x) {
  int64_t b;
  memcpy(&b, &x, sizeof b);
  return b;
}

double dawn_float_of_bits(int64_t b) {
  double x;
  memcpy(&x, &b, sizeof x);
  return x;
}

/* One code point per byte, 0..255 -- so every byte string decodes and the
 * result is never longer than two UTF-8 bytes per input byte. */
dawn_str *dawn_bytes_decode_latin1(const dawn_bytes *b) {
  dawn_str *r = dawn_str_new(2 * b->len);
  char *buf = dawn_str_data(r);
  int64_t at = 0;
  for (int64_t i = 0; i < b->len; i++) {
    at += dawn_utf8_put(buf + at, b->p[i]);
  }
  return dawn_str_shrink(r, at);
}

/* ---- io ---- */

bool dawn_reactor_state_has(void) { return dawn_reactor_state != NULL; }

void *dawn_reactor_state_get(void) {
  /* The runtime keeps its root. A Core expression owns its result, so hand a
   * second reference to the caller rather than lending the global's one. */
  return dawn_dup(dawn_reactor_state);
}

dawn_unit dawn_reactor_state_set(void *state) {
  /* Take the new root before releasing the old one: replacing a state with
   * the very same object is legal and must not free it in between. */
  void *next = dawn_dup(state);
  dawn_drop(dawn_reactor_state);
  dawn_reactor_state = next;
  return DAWN_UNIT;
}

/* Standard input is read through `read(2)` and never through stdio.
 *
 * That is an invariant of this file, not a style choice: `dawn_io_stdin_ready`
 * answers by asking the *kernel* what is queued on fd 0, and a buffer between
 * the two lies to it. Both readers below used stdio until 2026-08-05, and the
 * measurement that ended it is in docs/audit/lsp-robustness-design.md 2.2.1:
 * after `fread(1)` on a 20-byte frame, `poll` timed out and `FIONREAD` said 0
 * while 19 bytes sat in glibc's buffer. A debounced language server built on
 * that would start analysing while its next message was already in hand.
 *
 * The price is one syscall per byte in `io_read_line`, which reads until a
 * newline it cannot know the position of in advance. That is the honest cost
 * of "no buffer": a buffer fast enough to matter here would have to be
 * consulted by the readiness query too, and then the invariant is a pair of
 * things that must agree rather than a fact. `io_read_stdin` -- the one the
 * language server uses -- reads its whole frame in one call and pays nothing.
 * Neither reader may consume a byte the caller did not ask for. */

/* Set when the last line `io_read_line` returned ended at a `\r`.
 *
 * BufferedReader.readLine ends a line at `\n`, at `\r`, or at `\r\n`, and
 * the JVM backend's read_line is exactly that call. Telling a lone `\r` from
 * the first half of `\r\n` needs the next byte, and reading it now would
 * consume a byte the caller did not ask for (the rule above) and block on a
 * terminal that has sent `\r` and is waiting for an answer. So this does what
 * BufferedReader does with its own `skipLF`: end the line at the `\r`, and
 * let the *next* call drop a leading `\n`. Process-level because stdin is.
 *
 * Only `io_read_line` reads or clears it. `io_read_stdin` reads the raw
 * stream, as the JVM's does under its BufferedReader, and mixing the two is
 * already outside the contract (std/io's note on read_stdin). For the same
 * reason `io_stdin_ready` may answer `true` for a lone pending `\n` that the
 * next read_line will swallow. */
static bool dawn_stdin_skip_lf = false;
#ifndef __wasi__
static pthread_mutex_t dawn_stdio_mu = PTHREAD_MUTEX_INITIALIZER;
#endif

/* Called before a read of standard input that may wait. If nothing can be
 * read right now the process is about to block for an unknown time, and the
 * slab's cache of empty slabs is returned first (see dawn_slab_before_block).
 * A read that can be answered at once does not pay for it: a program fed from
 * a file or a full pipe keeps its cache across lines. */
static void dawn_stdin_may_block(void) {
  struct pollfd p;
  p.fd = 0;
  p.events = POLLIN;
  p.revents = 0;
  if (poll(&p, 1, 0) == 0) {
    dawn_slab_before_block();
  }
}

dawn_adt *dawn_io_read_line(void) {
  size_t cap = 128;
  size_t n = 0;
  char *buf = (char *)dawn_alloc(cap);
  bool any = false;
  dawn_stdin_may_block();
#ifndef __wasi__
  pthread_mutex_lock(&dawn_stdio_mu);
#endif
  for (;;) {
    char c;
    ssize_t k = read(0, &c, 1);
    if (k < 0) {
      if (errno == EINTR) continue;
      k = 0; /* an error the caller sees as end of input, as ferror did */
    }
    if (k == 0) break;
    if (dawn_stdin_skip_lf) {
      dawn_stdin_skip_lf = false;
      /* the second half of a `\r\n` the previous line already ended at */
      if (c == '\n') continue;
    }
    any = true;
    if (c == '\n') break;
    if (c == '\r') {
      dawn_stdin_skip_lf = true;
      break;
    }
    if (n == cap) {
      char *bigger = (char *)dawn_alloc(cap * 2);
      memcpy(bigger, buf, n);
      free(buf);
      buf = bigger;
      cap *= 2;
    }
    buf[n++] = c;
  }
#ifndef __wasi__
  pthread_mutex_unlock(&dawn_stdio_mu);
#endif
  /* end of input before a single byte is None; a last line without a
   * terminator is still a line, as BufferedReader.readLine has it. Neither
   * terminator is kept. */
  if (!any) {
    free(buf);
    return dawn_none();
  }
  /* the JVM reads this stream through an InputStreamReader built on UTF_8,
   * whose decoder replaces rather than reports -- so a malformed line is a
   * line, here too */
  dawn_str *line = dawn_str_from_os(buf, (int64_t)n);
  free(buf);
  return dawn_some(line);
}

static bool dawn_has_nul(const dawn_str *s) {
  return s->len > 0 && memchr(s->p, '\0', (size_t)s->len) != NULL;
}

/* The refusal `dawn_cpath` makes, split out so a caller that converts more
 * than one string can check every one before the first copy: the refusal is
 * a fault, a fault longjmps past the caller's frame, and a copy already made
 * for an earlier argument would be owned by nobody (the rule stated at
 * `io_read_file`). */
static void dawn_nul_fault(void) {
  dawn_fault(DAWN_LIT("path contains an embedded NUL byte"));
}

static void dawn_reject_nul(const dawn_str *s) {
  if (dawn_has_nul(s)) dawn_nul_fault();
}

/* A Dawn string is not NUL-terminated; every path, environment name, or argv
 * entry handed to the C library has to be copied to get the terminator. A C
 * string cannot represent an embedded NUL, so reject one before allocating
 * instead of silently naming a prefix. Bool path queries and getenv check
 * dawn_has_nul first because their public failure values are false and None;
 * operations with a Result/fault channel keep this fail-closed default. */
static char *dawn_cpath(dawn_str *s) {
  dawn_reject_nul(s);
  char *p = (char *)dawn_alloc((size_t)s->len + 1);
  if (s->len > 0) memcpy(p, s->p, (size_t)s->len);
  p[s->len] = '\0';
  return p;
}

/* `mkdir -p` over the *parent* of `p`. The JVM side spells this
 * getParentFile().mkdirs() inside io_write_file, and this side did not, so a
 * write into a directory that did not exist yet failed on one backend only.
 * Both write primitives go through it now. */
static void dawn_mkparents(const char *p) {
  size_t n = strlen(p);
  size_t cut = 0;
  for (size_t i = 0; i < n; i++) {
    if (p[i] == '/') cut = i;
  }
  if (cut == 0) return;
  char *dir = (char *)dawn_alloc(cut + 1);
  memcpy(dir, p, cut);
  dir[cut] = '\0';
  for (size_t i = 1; i <= cut; i++) {
    if (i != cut && dir[i] != '/') continue;
    char saved = dir[i];
    dir[i] = '\0';
    mkdir(dir, 0777); /* an existing directory is fine; fopen reports the rest */
    dir[i] = saved;
  }
  free(dir);
}

/* Read all of `f` into a fresh buffer. Shared by read_file and read_bytes,
 * which differ only in what they wrap the result in. */
static unsigned char *dawn_slurp(FILE *f, size_t *out_len, bool *out_bad) {
  size_t cap = 4096;
  size_t n = 0;
  unsigned char *buf = (unsigned char *)dawn_alloc(cap);
  for (;;) {
    if (n == cap) {
      unsigned char *bigger = (unsigned char *)dawn_alloc(cap * 2);
      memcpy(bigger, buf, n);
      free(buf);
      buf = bigger;
      cap *= 2;
    }
    size_t got = fread(buf + n, 1, cap - n, f);
    n += got;
    if (got == 0) break;
  }
  *out_bad = ferror(f) != 0;
  *out_len = n;
  return buf;
}

bool dawn_io_is_dir(dawn_str *path) {
  if (dawn_has_nul(path)) return false;
  char *p = dawn_cpath(path);
  struct stat st;
  bool yes = stat(p, &st) == 0 && S_ISDIR(st.st_mode);
  free(p);
  return yes;
}

bool dawn_io_exists(dawn_str *path) {
  if (dawn_has_nul(path)) return false;
  char *p = dawn_cpath(path);
  struct stat st;
  bool yes = stat(p, &st) == 0;
  free(p);
  return yes;
}

/* Every prefix of the path, `mkdir -p` style. An existing directory is not a
 * failure; an existing *file* is, which is what Files.createDirectories does
 * and File.mkdirs does not. */
dawn_unit dawn_io_mkdirs(dawn_str *path) {
  char *p = dawn_cpath(path);
  for (int64_t i = 1; i <= path->len; i++) {
    if (i != path->len && p[i] != '/') continue;
    char saved = p[i];
    p[i] = '\0';
    struct stat st;
    if (stat(p, &st) == 0) {
      if (!S_ISDIR(st.st_mode)) {
        free(p);
        dawn_fault(DAWN_LIT("io_mkdirs: path exists and is not a directory"));
      }
    } else if (mkdir(p, 0777) != 0) {
      free(p);
      dawn_fault(DAWN_LIT("io_mkdirs: cannot create directory"));
    }
    p[i] = saved;
  }
  free(p);
  return DAWN_UNIT;
}

dawn_str *dawn_io_read_file(dawn_str *path) {
  char *p = dawn_cpath(path);
  FILE *f = fopen(p, "rb");
  free(p);
  if (f == NULL) {
    dawn_fault(DAWN_LIT("io_read_file: cannot open file"));
  }
  size_t n = 0;
  bool bad = false;
  unsigned char *buf = dawn_slurp(f, &n, &bad);
  fclose(f);
  /* A directory opens under glibc and fails here with EISDIR; std/io's test
   * "a path that is not there is an Err, and never a panic" reads one, so
   * LeakSanitizer sees this branch on every native `test --stdlib`. */
  if (bad) {
    free(buf);
    dawn_fault(DAWN_LIT("io_read_file: read failed"));
  }
  /* The one reader that refuses. `Files.readString` decodes with
   * `CodingErrorAction.REPORT` and throws a `MalformedInputException`, so a
   * file that is not UTF-8 is a failed read on the JVM rather than a string
   * full of U+FFFD -- and a text reader that quietly answers something other
   * than what is on disk is the failure mode this whole pair of issues is
   * about. `read_bytes` is the primitive for input that is not text.
   *
   * The buffer goes back before the raise: `dawn_fault` longjmps past every
   * frame between here and the barrier, so anything still owned at the call is
   * owned by nobody. Same shape as the `free(p)` before the raises in
   * `io_mkdirs`. */
  if (!dawn_utf8_valid(buf, (int64_t)n)) {
    free(buf);
    dawn_fault(DAWN_LIT("io_read_file: malformed UTF-8"));
  }
  dawn_str *s = dawn_str_copy((const char *)buf, (int64_t)n);
  free(buf);
  return s;
}

dawn_unit dawn_io_write_file(dawn_str *path, dawn_str *content) {
  char *p = dawn_cpath(path);
  dawn_mkparents(p);
  FILE *f = fopen(p, "wb");
  free(p);
  if (f == NULL) {
    dawn_fault(DAWN_LIT("io_write_file: cannot open file"));
  }
  bool bad = content->len > 0 &&
             fwrite(content->p, 1, (size_t)content->len, f) != (size_t)content->len;
  if (fclose(f) != 0) bad = true;
  if (bad) {
    dawn_fault(DAWN_LIT("io_write_file: write failed"));
  }
  return DAWN_UNIT;
}

dawn_array *dawn_io_list_names(dawn_str *path) {
  char *p = dawn_cpath(path);
  DIR *d = opendir(p);
  free(p);
  if (d == NULL) {
    dawn_fault(DAWN_LIT("io_list_names: cannot open directory"));
  }
  /* readdir order, deliberately: the intrinsic's order is unspecified, and
   * std/io's list_dir sorts (code-point order) so every backend agrees. */
  dawn_array *a = dawn_array_new();
  struct dirent *e = readdir(d);
  while (e != NULL) {
    if (strcmp(e->d_name, ".") != 0 && strcmp(e->d_name, "..") != 0) {
      size_t n = strlen(e->d_name);
      a = dawn_array_push_own(a, dawn_str_from_os(e->d_name, (int64_t)n));
    }
    e = readdir(d);
  }
  closedir(d);
  return a;
}

dawn_str *dawn_io_cwd(void) {
  size_t cap = 1024;
  for (;;) {
    char *buf = (char *)dawn_alloc(cap);
    if (getcwd(buf, cap) != NULL) {
      dawn_str *s = dawn_str_from_os(buf, (int64_t)strlen(buf));
      free(buf);
      return s;
    }
    free(buf);
    if (errno != ERANGE) {
      dawn_fault(DAWN_LIT("io_cwd: cannot read the working directory"));
    }
    cap *= 2;
  }
}

dawn_adt *dawn_io_getenv(dawn_str *name) {
  if (dawn_has_nul(name)) return dawn_none();
  char *p = dawn_cpath(name);
  const char *v = getenv(p);
  free(p);
  if (v == NULL) return dawn_none();
  return dawn_some(dawn_str_from_os(v, (int64_t)strlen(v)));
}

dawn_bytes *dawn_io_read_bytes(dawn_str *path) {
  char *p = dawn_cpath(path);
  FILE *f = fopen(p, "rb");
  free(p);
  if (f == NULL) {
    dawn_fault(DAWN_LIT("io_read_bytes: cannot open file"));
  }
  size_t n = 0;
  bool bad = false;
  unsigned char *buf = dawn_slurp(f, &n, &bad);
  fclose(f);
  if (bad) {
    free(buf);
    dawn_fault(DAWN_LIT("io_read_bytes: read failed"));
  }
  return dawn_bytes_of(buf, (int64_t)n);
}

dawn_unit dawn_io_write_bytes(dawn_str *path, const dawn_bytes *content) {
  char *p = dawn_cpath(path);
  dawn_mkparents(p);
  FILE *f = fopen(p, "wb");
  free(p);
  if (f == NULL) {
    dawn_fault(DAWN_LIT("io_write_bytes: cannot open file"));
  }
  bool bad = content->len > 0 &&
             fwrite(content->p, 1, (size_t)content->len, f) != (size_t)content->len;
  if (fclose(f) != 0) bad = true;
  if (bad) {
    dawn_fault(DAWN_LIT("io_write_bytes: write failed"));
  }
  return DAWN_UNIT;
}

/* Open `p` for the io_* primitives below: close-on-exec, so a child that
 * io_run spawns does not inherit a descriptor a primitive is still using. */
#ifdef O_CLOEXEC
#define DAWN_O_CLOEXEC O_CLOEXEC
#else
#define DAWN_O_CLOEXEC 0
#endif

/* Append `content` to a file, creating it (and its parent directories, as
 * io_write_bytes does) when missing. O_APPEND makes every write(2) land at the
 * end of the file whatever another writer did in between, so two appenders
 * interleave whole calls and never overwrite each other (docs/io-prims-design.md).
 * One open per call is the price of having no handle type; a 512 MiB body in
 * 64 KiB pieces is 8192 opens, which measures as noise next to the writes. A
 * short write or EINTR is retried; any other failure faults, with the bytes
 * that did land staying where they are (an append has no rollback). */
dawn_unit dawn_io_append_bytes(dawn_str *path, const dawn_bytes *content) {
  char *p = dawn_cpath(path);
  dawn_mkparents(p);
  int fd = open(p, O_WRONLY | O_CREAT | O_APPEND | DAWN_O_CLOEXEC, 0666);
  free(p);
  if (fd < 0) {
    dawn_fault(DAWN_LIT("io_append_bytes: cannot open file"));
  }
  size_t done = 0;
  size_t want = content->len > 0 ? (size_t)content->len : 0;
  while (done < want) {
    ssize_t step = write(fd, content->p + done, want - done);
    if (step < 0) {
      if (errno == EINTR) continue;
      close(fd);
      dawn_fault(DAWN_LIT("io_append_bytes: write failed"));
    }
    done += (size_t)step;
  }
  if (close(fd) != 0) {
    dawn_fault(DAWN_LIT("io_append_bytes: write failed"));
  }
  return DAWN_UNIT;
}

/* Up to `n` bytes of a file starting at byte `off`: fewer when the file ends
 * first, none when `off` is at or past the end (a read past the end is not an
 * error, which is what an HTTP Range answer wants to ask the file size for
 * once and then not worry). A negative `off` or `n` is the caller's bug, a
 * panic with the JVM's wording; a range that, after clamping to the file,
 * still needs more than 2^31 - 1 bytes is refused the same way on both
 * backends because a JVM array cannot hold it. A file that shrinks under the
 * read faults instead of answering a short range that looks like the end. */
dawn_bytes *dawn_io_read_range(dawn_str *path, int64_t off, int64_t n) {
  if (off < 0 || n < 0) {
    dawn_panic(DAWN_LIT("read_range: off and n must not be negative"));
  }
  char *p = dawn_cpath(path);
  int fd = open(p, O_RDONLY | DAWN_O_CLOEXEC);
  free(p);
  if (fd < 0) {
    dawn_fault(DAWN_LIT("io_read_range: cannot open file"));
  }
  struct stat st;
  if (fstat(fd, &st) != 0 || S_ISDIR(st.st_mode)) {
    close(fd);
    dawn_fault(DAWN_LIT("io_read_range: not a readable file"));
  }
  int64_t size = (int64_t)st.st_size;
  int64_t avail = size > off ? size - off : 0;
  int64_t want = n < avail ? n : avail;
  if (want > 2147483647) {
    close(fd);
    dawn_panic(DAWN_LIT("read_range: the range is too large"));
  }
  unsigned char *buf = (unsigned char *)dawn_alloc(want > 0 ? (size_t)want : 1);
  int64_t got = 0;
  while (got < want) {
    ssize_t step = pread(fd, buf + got, (size_t)(want - got), (off_t)(off + got));
    if (step < 0) {
      if (errno == EINTR) continue;
      free(buf);
      close(fd);
      dawn_fault(DAWN_LIT("io_read_range: read failed"));
    }
    if (step == 0) {
      free(buf);
      close(fd);
      dawn_fault(DAWN_LIT("io_read_range: the file shrank during the read"));
    }
    got += (int64_t)step;
  }
  close(fd);
  return dawn_bytes_of(buf, want);
}

/* The size in bytes of a regular file, links followed. A directory, a device
 * and a missing path all fault (std/io turns each into an `Err`): a "size" for
 * a directory is whatever the filesystem keeps in its inode, and the JVM's
 * Files.size would answer it where this must not. */
int64_t dawn_io_file_size(dawn_str *path) {
  char *p = dawn_cpath(path);
  struct stat st;
  int rc = stat(p, &st);
  free(p);
  if (rc != 0) {
    dawn_fault(DAWN_LIT("io_file_size: cannot stat the path"));
  }
  if (!S_ISREG(st.st_mode)) {
    dawn_fault(DAWN_LIT("io_file_size: not a regular file"));
  }
  return (int64_t)st.st_size;
}

/* The two numbers of statvfs(3) a monitor wants: f_blocks * f_frsize and
 * f_bavail * f_frsize, which are what the JDK's getTotalSpace and
 * getUsableSpace read too (bavail, the space an unprivileged process can use,
 * not bfree). Two primitives instead of one answering a pair, because a
 * primitive returns one scalar and the pair would cost a tuple that std then
 * takes apart; the two calls are two statvfs(3), and the figure is a gauge. */
#ifdef __wasi__
int64_t dawn_io_disk_total(dawn_str *path) {
  (void)path;
  dawn_fault(DAWN_LIT("io_disk_total: no statvfs on wasi"));
  return 0;
}

int64_t dawn_io_disk_free(dawn_str *path) {
  (void)path;
  dawn_fault(DAWN_LIT("io_disk_free: no statvfs on wasi"));
  return 0;
}
#else
int64_t dawn_io_disk_total(dawn_str *path) {
  char *p = dawn_cpath(path);
  struct statvfs sv;
  int rc = statvfs(p, &sv);
  free(p);
  if (rc != 0) {
    dawn_fault(DAWN_LIT("io_disk_total: cannot statvfs the path"));
  }
  return (int64_t)sv.f_blocks * (int64_t)sv.f_frsize;
}

int64_t dawn_io_disk_free(dawn_str *path) {
  char *p = dawn_cpath(path);
  struct statvfs sv;
  int rc = statvfs(p, &sv);
  free(p);
  if (rc != 0) {
    dawn_fault(DAWN_LIT("io_disk_free: cannot statvfs the path"));
  }
  return (int64_t)sv.f_bavail * (int64_t)sv.f_frsize;
}
#endif

/* remove(3) takes both files and empty directories, matching
 * Files.deleteIfExists without recursing. ENOENT is the sole false result;
 * every other errno is a fault for std/io's catch_fault barrier. */
bool dawn_io_delete(dawn_str *path) {
  char *p = dawn_cpath(path);
  int rc = remove(p);
  int saved_errno = errno;
  free(p);
  if (rc == 0) return true;
  if (saved_errno == ENOENT) return false;
  dawn_fault(DAWN_LIT("io_delete: cannot delete path"));
  return false;
}

dawn_unit dawn_io_rename(dawn_str *src, dawn_str *dst) {
  dawn_reject_nul(src);
  dawn_reject_nul(dst);
  char *a = dawn_cpath(src);
  char *b = dawn_cpath(dst);
  bool bad = rename(a, b) != 0;
  free(a);
  free(b);
  if (bad) {
    dawn_fault(DAWN_LIT("io_rename: cannot rename (not one filesystem?)"));
  }
  return DAWN_UNIT;
}

dawn_str *dawn_io_temp_dir(dawn_str *parent, dawn_str *prefix) {
  dawn_reject_nul(parent);
  dawn_reject_nul(prefix);
  char *pbuf = NULL;
  const char *base;
  if (parent->len == 0) {
    base = getenv("TMPDIR");
    if (base == NULL || base[0] == '\0') base = "/tmp";
  } else {
    pbuf = dawn_cpath(parent);
    base = pbuf;
  }
  char *pre = dawn_cpath(prefix);
  size_t bl = strlen(base);
  size_t pl = strlen(pre);
  char *tmpl = (char *)dawn_alloc(bl + 1 + pl + 7);
  memcpy(tmpl, base, bl);
  tmpl[bl] = '/';
  memcpy(tmpl + bl + 1, pre, pl);
  memcpy(tmpl + bl + 1 + pl, "XXXXXX", 7); /* the NUL rides along */
  free(pre);
  free(pbuf);
  if (mkdtemp(tmpl) == NULL) {
    free(tmpl);
    dawn_fault(DAWN_LIT("io_temp_dir: cannot create a temporary directory"));
  }
  /* `prefix` was already a string, but the base may be `$TMPDIR` */
  dawn_str *s = dawn_str_from_os(tmpl, (int64_t)strlen(tmpl));
  free(tmpl);
  return s;
}

/* The file half of io_temp_dir. mkstemp(3) is the whole point: it picks the
 * name and creates the file in one step, with mode 0600, so no second caller
 * can be handed the same name and no other user can have pre-created it as a
 * symlink. A name spelled here and opened afterwards would have a window
 * between the two, which is exactly what an atomic replace must not have. */
dawn_str *dawn_io_temp_file(dawn_str *parent, dawn_str *prefix) {
  dawn_reject_nul(parent);
  dawn_reject_nul(prefix);
  char *pbuf = NULL;
  const char *base;
  if (parent->len == 0) {
    base = getenv("TMPDIR");
    if (base == NULL || base[0] == '\0') base = "/tmp";
  } else {
    pbuf = dawn_cpath(parent);
    base = pbuf;
  }
  char *pre = dawn_cpath(prefix);
  size_t bl = strlen(base);
  size_t pl = strlen(pre);
  char *tmpl = (char *)dawn_alloc(bl + 1 + pl + 7);
  memcpy(tmpl, base, bl);
  tmpl[bl] = '/';
  memcpy(tmpl + bl + 1, pre, pl);
  memcpy(tmpl + bl + 1 + pl, "XXXXXX", 7); /* the NUL rides along */
  free(pre);
  free(pbuf);
  int fd = mkstemp(tmpl);
  if (fd < 0) {
    free(tmpl);
    dawn_fault(DAWN_LIT("io_temp_file: cannot create a temporary file"));
  }
  close(fd);
  /* `prefix` was already a string, but the base may be `$TMPDIR` */
  dawn_str *s = dawn_str_from_os(tmpl, (int64_t)strlen(tmpl));
  free(tmpl);
  return s;
}

/* lstat(2), not stat(2): the mode copied is the one on the object named, never
 * the one a symlink points at. There is no POSIX-permission fallback branch
 * here the way there is on the JVM, because this runtime has no host without
 * st_mode to fall back for. */
dawn_unit dawn_io_copy_permissions(dawn_str *src, dawn_str *dst) {
  dawn_reject_nul(src);
  dawn_reject_nul(dst);
  char *a = dawn_cpath(src);
  char *b = dawn_cpath(dst);
  struct stat st;
  bool bad = lstat(a, &st) != 0 || chmod(b, st.st_mode & 07777) != 0;
  free(a);
  free(b);
  if (bad) {
    dawn_fault(DAWN_LIT("io_copy_permissions: cannot copy the file mode"));
  }
  return DAWN_UNIT;
}

bool dawn_io_is_symlink(dawn_str *path) {
  if (dawn_has_nul(path)) return false;
  char *p = dawn_cpath(path);
  struct stat st;
  bool yes = lstat(p, &st) == 0 && S_ISLNK(st.st_mode);
  free(p);
  return yes;
}

/* realpath(3) with a NULL buffer: the C library allocates one as long as the
 * answer needs, so there is no PATH_MAX guess here. Every link is followed and
 * the path has to exist; anything else is a fault, which std/io's barrier turns
 * into an `Err`. The NUL check comes first so the refusal is a fault rather
 * than a lookup of the prefix.
 *
 * wasi-libc leaves realpath out of its headers on purpose ("WASI has no
 * absolute paths": a path is relative to a preopen, and there is no root to
 * resolve against). So on that target every call is the same fault, and the
 * caller sees the `Err` a path it could not resolve gives anywhere; what to do
 * then is the caller's policy (docs/fs-real-path-design.md, R2). */
dawn_str *dawn_io_real_path(dawn_str *path) {
  dawn_reject_nul(path);
#ifdef __wasi__
  dawn_fault(DAWN_LIT("io_real_path: wasm32-wasi has no absolute paths to resolve"));
  return dawn_str_empty; /* not reached: dawn_fault does not return */
#else
  char *p = dawn_cpath(path);
  char *r = realpath(p, NULL);
  free(p);
  if (r == NULL) {
    dawn_fault(DAWN_LIT("io_real_path: cannot resolve the path"));
  }
  dawn_str *s = dawn_str_from_os(r, (int64_t)strlen(r));
  free(r);
  return s;
#endif
}

/* Exactly `n` bytes, short only at end of input. See the note on
 * `dawn_io_read_line` for why this is `read(2)` and not `fread`.
 *
 * `n` is how much the caller will take, not how much there is, so the buffer
 * grows with what actually arrives: 64 KiB first (so a language server frame,
 * the caller this exists for, is still one allocation of exactly `n`), then
 * doubling, never past `n`. Allocating `n` up front made `read_stdin(1 << 40)`
 * on a five-byte input die with "out of memory" instead of returning the five
 * bytes, which is the short read the contract promises. A negative `n` is an
 * empty read, the same as 0. Sizes stay in int64_t until a single step is
 * handed to read(2), because size_t is 32 bits on wasm32. */
dawn_bytes *dawn_io_read_stdin(int64_t n) {
  /* an owned empty buffer, not a static "": drop frees `p` now */
  if (n <= 0) return dawn_bytes_of((unsigned char *)dawn_alloc(1), 0);
  int64_t cap = n < ((int64_t)1 << 16) ? n : ((int64_t)1 << 16);
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)cap);
  int64_t got = 0;
  while (got < n) {
    if (got == cap) {
      int64_t next = cap > n / 2 ? n : cap * 2;
      unsigned char *bigger = (unsigned char *)dawn_alloc((size_t)next);
      memcpy(bigger, buf, (size_t)got);
      free(buf);
      buf = bigger;
      cap = next;
    }
    dawn_stdin_may_block();
    ssize_t step = read(0, buf + got, (size_t)(cap - got));
    if (step < 0) {
      if (errno == EINTR) continue;
      break; /* an error the caller sees as end of input, as ferror did */
    }
    if (step == 0) break; /* end of input */
    got += (int64_t)step;
  }
  return dawn_bytes_of(buf, got);
}

/* True when at least one byte can be read from standard input right now.
 *
 * End of input is deliberately *not* readiness: it is reported by the
 * blocking read, which stays the only reader. So a loop driven by this alone
 * would spin at end of input -- the third branch of the read loop in
 * selfhost/src/lsp/server.dawn (block when there is nothing else to do) is what
 * closes that, and it is the shape the design argues for rather than a patch.
 *
 * `timeout_ms` is an upper bound and not a lower one: a regular file at end of
 * input answers `false` in microseconds, and every `false` here is safe to
 * return early because the only thing a caller may do with it is stop waiting
 * and block. A `true` that is wrong would not be safe -- the caller would read
 * and hang -- so every uncertain answer below is `false`.
 *
 * `poll` alone cannot answer it. A pipe whose writer is gone reports POLLHUP
 * with no POLLIN, but a *regular file* at end of input reports POLLIN forever
 * (it is always readable; the read just returns 0). So the count comes from
 * the kernel via FIONREAD, and POLLIN is only the wake-up. Measured, both
 * rows, in docs/audit/lsp-robustness-design.md 2.2.1. */
bool dawn_io_stdin_ready(int64_t timeout_ms) {
  /* About to wait. A zero timeout is a probe and never blocks. */
  if (timeout_ms > 0) {
    dawn_stdin_may_block();
  }
  int ms;
  if (timeout_ms <= 0) {
    ms = 0;
  } else if (timeout_ms > 2147483647) {
    ms = 2147483647;
  } else {
    ms = (int)timeout_ms;
  }
  struct pollfd p;
  p.fd = 0;
  p.events = POLLIN;
  p.revents = 0;
  int r = poll(&p, 1, ms);
  /* EINTR is not retried: waiting less than asked is inside the contract, and
   * a retry with the full window back would put it outside. */
  if (r <= 0) return false;
  if ((p.revents & POLLIN) == 0) return false; /* POLLHUP alone: end of input */
  int queued = 0;
  /* ENOTTY on /dev/null and anything else that does not implement the count.
   * `false` there is right rather than merely safe: there is nothing to read. */
  if (ioctl(0, FIONREAD, &queued) != 0) return false;
  return queued > 0;
}

static dawn_adt *dawn_io_foreign_err(const char *kind, const char *message) {
  dawn_adt *a = dawn_adt_new(DAWN_TAG_FOREIGN_ERROR, 3, DAWN_MASK_THREE_BOXED);
  a->fields[0].p = dawn_str_copy(kind, (int64_t)strlen(kind));
  a->fields[1].p = dawn_str_copy(message, (int64_t)strlen(message));
  a->fields[2].p = dawn_none();
  return dawn_err(a);
}

/* Flush stdout and half-close its write direction so a peer sees EOF while
 * stdin stays open for reading (systemd Accept=yes shares one socket across
 * fd 0 and fd 1, so bare close(1) does not send FIN). On a pipe (S_ISFIFO),
 * dup2(/dev/null, 1) sends EOF to the reader while keeping fd 1 occupied so a
 * later open() cannot land on fd 1 and get written to by exit()'s fflush. */
dawn_adt *dawn_io_close_stdout_write(void) {
#ifdef __wasi__
  return dawn_io_foreign_err(
      "io.unsupported_backend",
      "io.close_stdout_write: half-closing stdout is not supported on wasm32-wasi");
#else
  errno = 0;
  if (fflush(stdout) == EOF) {
    int err = errno;
    if (err != 0 && err != EPIPE && err != ECONNRESET && err != EBADF) {
      char msg[256];
      snprintf(msg, sizeof msg, "io.close_stdout_write: fflush(stdout): %s", strerror(err));
      return dawn_io_foreign_err("io.flush_failed", msg);
    }
  }
  if (shutdown(STDOUT_FILENO, SHUT_WR) == 0) {
    return dawn_ok(dawn_box_unit(DAWN_UNIT));
  }
  int err = errno;
  if (err == ENOTCONN || err == EPIPE || err == ECONNRESET || err == EBADF) {
    return dawn_ok(dawn_box_unit(DAWN_UNIT));
  }
  if (err == ENOTSOCK) {
    struct stat st;
    if (fstat(STDOUT_FILENO, &st) != 0) {
      int serr = errno;
      if (serr == EBADF) {
        return dawn_ok(dawn_box_unit(DAWN_UNIT));
      }
      char msg[256];
      snprintf(msg, sizeof msg, "io.close_stdout_write: fstat(stdout): %s", strerror(serr));
      return dawn_io_foreign_err("io.shutdown_failed", msg);
    }
    if (S_ISFIFO(st.st_mode)) {
      int devnull = open("/dev/null", O_WRONLY | DAWN_O_CLOEXEC);
      if (devnull < 0) {
        int oerr = errno;
        char msg[256];
        snprintf(msg, sizeof msg, "io.close_stdout_write: open(/dev/null): %s", strerror(oerr));
        return dawn_io_foreign_err("io.shutdown_failed", msg);
      }
      int dup_rc;
      do {
        dup_rc = dup2(devnull, STDOUT_FILENO);
      } while (dup_rc < 0 && errno == EINTR);
      int derr = errno;
      if (devnull != STDOUT_FILENO) {
        close(devnull);
      }
      if (dup_rc < 0) {
        char msg[256];
        snprintf(msg, sizeof msg, "io.close_stdout_write: dup2(/dev/null, stdout): %s", strerror(derr));
        return dawn_io_foreign_err("io.shutdown_failed", msg);
      }
      return dawn_ok(dawn_box_unit(DAWN_UNIT));
    }
    return dawn_ok(dawn_box_unit(DAWN_UNIT));
  }
  char msg[256];
  snprintf(msg, sizeof msg, "io.close_stdout_write: shutdown(stdout, SHUT_WR): %s", strerror(err));
  return dawn_io_foreign_err("io.shutdown_failed", msg);
#endif
}

/* The two clocks, as nanoseconds in an int64_t (docs/clock-design.md).
 *
 * CLOCK_MONOTONIC and not CLOCK_BOOTTIME, although the second also counts
 * time spent suspended: HotSpot's System.nanoTime is CLOCK_MONOTONIC on
 * Linux, and a duration has to mean the same on both backends. Neither clock
 * id can fail on Linux; if one ever does, that is a fault like any other io
 * primitive's, not a made-up reading. wasi-libc implements clock_gettime over
 * the preview1 `clock_time_get`, so the same code serves wasm32-wasi. The
 * product cannot overflow before 2262, the bound the Int representation has
 * anyway. */
int64_t dawn_io_clock_wall_ns(void) {
  struct timespec ts;
  if (clock_gettime(CLOCK_REALTIME, &ts) != 0) {
    dawn_fault(DAWN_LIT("io_clock_wall_ns: the host has no wall clock"));
  }
  return (int64_t)ts.tv_sec * 1000000000 + (int64_t)ts.tv_nsec;
}

int64_t dawn_io_clock_mono_ns(void) {
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
    dawn_fault(DAWN_LIT("io_clock_mono_ns: the host has no monotonic clock"));
  }
  return (int64_t)ts.tv_sec * 1000000000 + (int64_t)ts.tv_nsec;
}

/* Block for `ns` nanoseconds, at least; zero and negative return at once.
 * nanosleep(2) reports the time left when a signal cuts it short, and the
 * loop sleeps that much again, so the only way out early is the deadline: the
 * JVM's Thread.sleep has the same contract. The request is split into seconds
 * and nanoseconds by division, never by a float. On wasi the call is
 * poll_oneoff on the monotonic clock, which blocks the instance, and a host
 * that refuses it ends the wait early (the browser shim answers NOSYS). */
dawn_unit dawn_io_sleep_ns(int64_t ns) {
  if (ns <= 0) return DAWN_UNIT;
  struct timespec req;
  req.tv_sec = (time_t)(ns / 1000000000);
  req.tv_nsec = (long)(ns % 1000000000);
  struct timespec rem;
  while (nanosleep(&req, &rem) != 0) {
    if (errno != EINTR) break;
    req = rem;
  }
  return DAWN_UNIT;
}

/* `n` bytes from the host's CSPRNG (docs/random-effect-design.md).
 *
 * getrandom(2) with no flags: it blocks until the pool is initialised, which
 * /dev/urandom does not promise early in boot. Only ENOSYS (a kernel or a
 * sandbox without the call) falls back to reading /dev/urandom; every other
 * failure is a fault, never an invented byte and never a Result, because an
 * error path the caller ignores is how a predictable all-zero token happens
 * (Go 1.24 made crypto/rand fatal for that reason). A short read and EINTR
 * are retried, which is also what makes a request larger than one call's
 * limit (2^25 - 1 bytes on Linux) come out whole. wasi-libc has no getrandom,
 * so wasm32-wasi asks getentropy, which lands on the preview1 `random_get`
 * and takes at most 256 bytes a call. A negative `n` is the caller's bug: a
 * panic. */
#ifdef __wasi__
static bool dawn_os_random(unsigned char *buf, size_t want) {
  size_t got = 0;
  while (got < want) {
    size_t chunk = want - got < 256 ? want - got : 256;
    if (getentropy(buf + got, chunk) != 0) return false;
    got += chunk;
  }
  return true;
}
#else
static bool dawn_urandom_fill(unsigned char *p, size_t n) {
  int fd = open("/dev/urandom", O_RDONLY);
  if (fd < 0) return false;
  size_t got = 0;
  while (got < n) {
    ssize_t step = read(fd, p + got, n - got);
    if (step < 0 && errno == EINTR) continue;
    if (step <= 0) {
      close(fd);
      return false;
    }
    got += (size_t)step;
  }
  close(fd);
  return true;
}

static bool dawn_os_random(unsigned char *buf, size_t want) {
  size_t got = 0;
  while (got < want) {
    ssize_t step = getrandom(buf + got, want - got, 0);
    if (step < 0) {
      if (errno == EINTR) continue;
      if (errno == ENOSYS) return dawn_urandom_fill(buf + got, want - got);
      return false;
    }
    got += (size_t)step;
  }
  return true;
}
#endif

dawn_bytes *dawn_io_random_bytes(int64_t n) {
  if (n < 0) dawn_panic(DAWN_LIT("random_bytes: n must not be negative"));
  /* an owned buffer even when empty: drop frees `p` */
  unsigned char *buf = (unsigned char *)dawn_alloc(n > 0 ? (size_t)n : 1);
  if (!dawn_os_random(buf, (size_t)n)) {
    free(buf);
    dawn_fault(DAWN_LIT("io_random_bytes: the host has no entropy source"));
  }
  return dawn_bytes_of(buf, n);
}

#ifdef __wasi__
/* No processes on wasi, so `io.run` is a fault, same shape as the other
 * honest refusals above. The signal-forwarding machinery below it goes with
 * the spawn: it exists to keep a spawned child reachable, and there is
 * nothing to spawn. */
int64_t dawn_io_run(dawn_array *argv, dawn_str *out_path, dawn_str *err_path) {
  (void)out_path;
  (void)err_path;
  dawn_drop(argv);
  dawn_fault(DAWN_LIT("io_run: no processes on wasi"));
  return -1;
}

dawn_adt *dawn_io_spawn_start(dawn_array *argv, dawn_array *env, dawn_str *cwd,
                              int64_t stdio_modes, dawn_str *in_path,
                              dawn_str *out_path, dawn_str *err_path) {
  (void)cwd;
  (void)stdio_modes;
  (void)in_path;
  (void)out_path;
  (void)err_path;
  dawn_drop(argv);
  dawn_drop(env);
  return dawn_io_foreign_err(
      "io.unsupported_backend",
      "io.spawn: child processes are not supported on wasm32-wasi");
}

dawn_adt *dawn_io_spawn_wait(int64_t handle) {
  (void)handle;
  return dawn_io_foreign_err(
      "io.unsupported_backend",
      "io.wait_child: child processes are not supported on wasm32-wasi");
}

dawn_adt *dawn_io_spawn_wait_any(dawn_array *handles) {
  dawn_drop(handles);
  return dawn_io_foreign_err(
      "io.unsupported_backend",
      "io.wait_any: child processes are not supported on wasm32-wasi");
}

dawn_adt *dawn_io_spawn_kill(int64_t handle) {
  (void)handle;
  return dawn_io_foreign_err(
      "io.unsupported_backend",
      "io.kill_child: child processes are not supported on wasm32-wasi");
}
#else
/* Spawn and wait. `posix_spawnp` rather than fork+exec: fork duplicates the
 * whole address space only to throw it away, and this runs inside a compiler.
 * Redirection is a file action for the same reason the signature takes paths
 * at all -- see the note on `io_run` in types.dawn. */
extern char **environ;

/* One synchronous spawn is armed at a time. A signal can arrive on the main
 * thread while the stack thread is still publishing the child group. Zero
 * means spawning, a positive value is the group, -1 is disarmed, and a lower
 * value records the first pending signal as -signal-1. The compare/exchange
 * hands that signal to either the spawner or the handler exactly once. */
static int dawn_run_child = -1;
_Static_assert(__atomic_always_lock_free(sizeof(int), 0),
               "process signal handoff requires lock-free int atomics");

#define DAWN_SPAWN_MAX 256

/* Active process-group IDs for concurrent Spawn children, maintained with
 * lock-free atomics so SIGTERM/SIGINT/SIGHUP handlers can forward to every
 * live child group safely. */
static int dawn_spawn_pids[DAWN_SPAWN_MAX];

static void dawn_spawn_forward_all(int sig) {
  for (int i = 0; i < DAWN_SPAWN_MAX; i++) {
    int sp = __atomic_load_n(&dawn_spawn_pids[i], __ATOMIC_SEQ_CST);
    if (sp > 0) {
      kill(-(pid_t)sp, sig);
    }
  }
}

/* Send the caller's signal to the whole child group, including compiler
 * subprocesses holding inherited output descriptors. All handler operations
 * are lock-free or async-signal-safe. */
static void dawn_run_forward(int sig) {
  int saved = errno;
  dawn_spawn_forward_all(sig);
  int p = __atomic_load_n(&dawn_run_child, __ATOMIC_SEQ_CST);
  if (p == 0 && __atomic_compare_exchange_n(&dawn_run_child, &p, -sig - 1,
                                           false, __ATOMIC_SEQ_CST,
                                           __ATOMIC_SEQ_CST)) {
    errno = saved;
    return;
  }
  if (p > 0) {
    kill(-(pid_t)p, sig);
  } else if (p == -1) {
    signal(sig, SIG_DFL);
    raise(sig);
  }
  errno = saved;
}

static const int DAWN_RUN_SIGNALS[3] = {SIGTERM, SIGINT, SIGHUP};

/* A caller becomes a background group while its child owns the terminal.
 * Blocking SIGTTOU on this thread permits handing the terminal back. */
static void dawn_run_foreground(int tty, pid_t group) {
  sigset_t set, old;
  sigemptyset(&set);
  sigaddset(&set, SIGTTOU);
  pthread_sigmask(SIG_BLOCK, &set, &old);
  tcsetpgrp(tty, group);
  pthread_sigmask(SIG_SETMASK, &old, NULL);
}

int64_t dawn_io_run(dawn_array *argv, dawn_str *out_path, dawn_str *err_path) {
  int64_t n = dawn_array_len(argv);
  if (n <= 0) {
    dawn_drop(argv);
    dawn_fault(DAWN_LIT("io_run: argv is empty"));
  }
  /* Every string is checked before the first copy, for the reason at
   * `dawn_cpath`; argv is consumed, so it goes before the raise too. */
  bool nul = dawn_has_nul(out_path) || dawn_has_nul(err_path);
  for (int64_t i = 0; i < n && !nul; i++) {
    nul = dawn_has_nul((dawn_str *)dawn_array_get(argv, i));
  }
  if (nul) {
    dawn_drop(argv);
    dawn_nul_fault();
  }
  /* The child inherits stdout (an empty out_path), and what this process has
   * written to it must reach the descriptor first, or the child's output
   * overtakes bytes the program wrote before the call. The JVM side flushes
   * System.out here for the same reason (docs/io-prims-design.md). */
  fflush(stdout);
  char **args = (char **)dawn_alloc(sizeof(char *) * (size_t)(n + 1));
  for (int64_t i = 0; i < n; i++) {
    args[i] = dawn_cpath((dawn_str *)dawn_array_get(argv, i));
  }
  args[n] = NULL;
  /* Released here rather than on the way out: `args` holds copies, so argv is
   * dead from this line on, and every path below it can fault. A fault is not
   * the end of the process -- `catch_fault` resumes -- so a drop placed after
   * the spawn leaks the list on exactly the paths a caller can observe. */
  dawn_drop(argv);

  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  char *op = NULL;
  char *ep = NULL;
  if (out_path->len > 0) {
    op = dawn_cpath(out_path);
    posix_spawn_file_actions_addopen(&fa, 1, op, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  }
  if (err_path->len > 0) {
    ep = dawn_cpath(err_path);
    posix_spawn_file_actions_addopen(&fa, 2, ep, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  }
  /* The child starts its group before exec. The pending-signal state covers
   * the interval before posix_spawnp returns its group ID. */
  struct sigaction sa;
  struct sigaction old[3];
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = dawn_run_forward;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_RESTART;
  __atomic_store_n(&dawn_run_child, 0, __ATOMIC_SEQ_CST);
  for (int i = 0; i < 3; i++) sigaction(DAWN_RUN_SIGNALS[i], &sa, &old[i]);

  pid_t pid = 0;
  posix_spawnattr_t attr;
  int rc = posix_spawnattr_init(&attr);
  if (rc == 0) {
    rc = posix_spawnattr_setpgroup(&attr, 0);
    if (rc == 0) rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
    if (rc == 0) rc = posix_spawnp(&pid, args[0], &fa, &attr, args, environ);
    posix_spawnattr_destroy(&attr);
  }
  int pending = __atomic_exchange_n(&dawn_run_child, rc == 0 ? (int)pid : -1,
                                     __ATOMIC_SEQ_CST);
  if (rc == 0 && pending < -1) kill(-pid, -pending - 1);
  posix_spawn_file_actions_destroy(&fa);
  free(op);
  free(ep);
  for (int64_t i = 0; i < n; i++) free(args[i]);
  free(args);
  if (rc != 0) {
    /* Restore first: a fault is not the end of the process (`catch_fault`
     * resumes), and leaving this program's signal dispositions rewritten
     * behind a failed spawn would outlive the call that set them. */
    for (int i = 0; i < 3; i++) sigaction(DAWN_RUN_SIGNALS[i], &old[i], NULL);
    if (pending < -1) raise(-pending - 1);
    dawn_fault(DAWN_LIT("io_run: cannot start the program"));
  }
  int tty = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC);
  pid_t caller_group = getpgrp();
  if (tty >= 0 && tcgetpgrp(tty) == caller_group) {
    dawn_run_foreground(tty, pid);
  }
  int status = 0;
  dawn_slab_before_block(); /* the child runs for as long as it runs */
  int waited;
  for (;;) {
    waited = waitpid(pid, &status, WUNTRACED);
    if (waited < 0 && errno == EINTR) continue;
    if (waited < 0 || !WIFSTOPPED(status)) break;
    /* A read/write can stop the child just before the initial tty handoff. */
    if (tty >= 0 && tcgetpgrp(tty) == pid &&
        (WSTOPSIG(status) == SIGTTIN || WSTOPSIG(status) == SIGTTOU)) {
      kill(-pid, SIGCONT);
      continue;
    }
    if (tty >= 0 && tcgetpgrp(tty) == pid) dawn_run_foreground(tty, caller_group);
    /* Let the outer shell observe a stopped job. On fg or bg, resume the
     * child with terminal ownership determined by the shell's current choice. */
    raise(SIGSTOP);
    if (tty >= 0 && tcgetpgrp(tty) == caller_group) dawn_run_foreground(tty, pid);
    kill(-pid, SIGCONT);
  }
  if (waited < 0) kill(-pid, SIGTERM);
  if (tty >= 0) {
    if (tcgetpgrp(tty) == pid) dawn_run_foreground(tty, caller_group);
    close(tty);
  }
  __atomic_store_n(&dawn_run_child, -1, __ATOMIC_SEQ_CST);
  for (int i = 0; i < 3; i++) sigaction(DAWN_RUN_SIGNALS[i], &old[i], NULL);
  if (waited < 0) dawn_fault(DAWN_LIT("io_run: waiting for the child failed"));
  /* The two numbers the JVM's Process.exitValue() also reports on POSIX. */
  if (WIFEXITED(status)) return (int64_t)WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return (int64_t)(128 + WTERMSIG(status));
  return -1;
}

typedef struct {
  pid_t pid;
  uint32_t gen;
  bool active;
  bool exited;
  int64_t exit_encoded;
} dawn_spawn_slot;

static pthread_mutex_t dawn_spawn_mu = PTHREAD_MUTEX_INITIALIZER;
static dawn_spawn_slot dawn_spawn_table[DAWN_SPAWN_MAX];
static uint32_t dawn_spawn_next_gen = 1;
static bool dawn_spawn_sig_installed = false;

static void dawn_spawn_release_slot(int slot) {
  pthread_mutex_lock(&dawn_spawn_mu);
  dawn_spawn_table[slot].active = false;
  dawn_spawn_table[slot].exited = false;
  dawn_spawn_table[slot].pid = 0;
  pthread_mutex_unlock(&dawn_spawn_mu);
}

static void dawn_spawn_install_signals(void) {
  if (dawn_spawn_sig_installed) return;
  dawn_spawn_sig_installed = true;
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = dawn_run_forward;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = SA_RESTART;
  for (int i = 0; i < 3; i++) {
    struct sigaction prev;
    if (sigaction(DAWN_RUN_SIGNALS[i], NULL, &prev) == 0 && prev.sa_handler == SIG_DFL) {
      sigaction(DAWN_RUN_SIGNALS[i], &sa, NULL);
    }
  }
}

/* Return 0 on live match (setting *out_slot), -2 on already-reaped, -1 on invalid. */
static int dawn_spawn_lookup(int64_t handle, int *out_slot) {
  if (handle <= 0) return -1;
  uint64_t u = (uint64_t)handle;
  uint64_t slot = u >> 32;
  uint32_t gen = (uint32_t)(u & 0xFFFFFFFFu);
  if (slot >= DAWN_SPAWN_MAX || gen == 0) return -1;
  dawn_spawn_slot *s = &dawn_spawn_table[slot];
  if (s->active && s->gen == gen) {
    *out_slot = (int)slot;
    return 0;
  }
  if (gen < dawn_spawn_next_gen && s->gen >= gen) {
    return -2;
  }
  return -1;
}

static dawn_adt *dawn_spawn_handle_err(const char *op, int code) {
  char msg[160];
  if (code == -2) {
    snprintf(msg, sizeof msg, "%s: child process has already been reaped", op);
    return dawn_io_foreign_err("proc.already_reaped", msg);
  }
  snprintf(msg, sizeof msg, "%s: invalid child process handle", op);
  return dawn_io_foreign_err("proc.invalid_handle", msg);
}

static int64_t dawn_spawn_encode_status(int status) {
  if (WIFEXITED(status)) return (int64_t)WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return -(int64_t)WTERMSIG(status);
  return -1;
}

static int64_t dawn_spawn_pack_any(int64_t idx, int64_t encoded) {
  return (idx << 16) | ((encoded + 1024) & 0xFFFF);
}

static int dawn_spawn_child_redirect(int target_fd, int mode, const char *path, int flags) {
  if (mode == 0) return 0;
  const char *p = (mode == 1) ? "/dev/null" : path;
  int fd = open(p, flags, 0644);
  if (fd < 0) return errno;
  if (fd != target_fd) {
    if (dup2(fd, target_fd) < 0) {
      int e = errno;
      close(fd);
      return e;
    }
    close(fd);
  }
  return 0;
}

/* Portable POSIX fallback when cwd is specified: avoids non-standard
 * posix_spawn_file_actions_addchdir_np (which requires _GNU_SOURCE / glibc >= 2.29).
 * Opens redirections before chdir so relative File(path) resolves against the
 * caller's cwd, matching posix_spawnp and JVM ProcessBuilder semantics. */
static int dawn_spawn_with_cwd(pid_t *out_pid, char **args, char **spawn_envp,
                               const char *cwd_c, int in_m, const char *ip,
                               int out_m, const char *op, int err_m, const char *ep) {
  int ep_fds[2];
  if (pipe(ep_fds) != 0) return errno;
  if (fcntl(ep_fds[0], F_SETFD, FD_CLOEXEC) != 0 ||
      fcntl(ep_fds[1], F_SETFD, FD_CLOEXEC) != 0) {
    int e = errno;
    close(ep_fds[0]);
    close(ep_fds[1]);
    return e;
  }
  pid_t cpid = fork();
  if (cpid < 0) {
    int e = errno;
    close(ep_fds[0]);
    close(ep_fds[1]);
    return e;
  }
  if (cpid == 0) {
    close(ep_fds[0]);
    int err_fd = ep_fds[1];
    if (err_fd <= 2) {
      int moved = fcntl(err_fd, F_DUPFD_CLOEXEC, 3);
      if (moved >= 0) {
        close(err_fd);
        err_fd = moved;
      }
    }
    (void)setpgid(0, 0);
    int e = dawn_spawn_child_redirect(0, in_m, ip, O_RDONLY);
    if (e == 0) e = dawn_spawn_child_redirect(1, out_m, op, O_WRONLY | O_CREAT | O_TRUNC);
    if (e == 0) e = dawn_spawn_child_redirect(2, err_m, ep, O_WRONLY | O_CREAT | O_TRUNC);
    if (e == 0 && chdir(cwd_c) != 0) e = errno;
    if (e == 0) {
      environ = spawn_envp;
      execvp(args[0], args);
      e = errno;
    }
    ssize_t wr = write(err_fd, &e, sizeof e);
    (void)wr;
    _exit(127);
  }
  close(ep_fds[1]);
  (void)setpgid(cpid, cpid);
  int child_err = 0;
  size_t got = 0;
  char *buf = (char *)&child_err;
  while (got < sizeof child_err) {
    ssize_t r = read(ep_fds[0], buf + got, sizeof child_err - got);
    if (r < 0) {
      if (errno == EINTR) continue;
      child_err = errno;
      got = sizeof child_err;
      break;
    }
    if (r == 0) break;
    got += (size_t)r;
  }
  close(ep_fds[0]);
  if (got == sizeof child_err) {
    int st = 0;
    while (waitpid(cpid, &st, 0) < 0 && errno == EINTR) {}
    return child_err != 0 ? child_err : EIO;
  }
  *out_pid = cpid;
  return 0;
}

static bool dawn_env_key_matches(const char *entry, const char *key, size_t key_len) {
  return strncmp(entry, key, key_len) == 0 && entry[key_len] == '=';
}

dawn_adt *dawn_io_spawn_start(dawn_array *argv, dawn_array *env, dawn_str *cwd,
                              int64_t stdio_modes, dawn_str *in_path,
                              dawn_str *out_path, dawn_str *err_path) {
  int64_t n = dawn_array_len(argv);
  int64_t env_n = dawn_array_len(env);
  if (n <= 0) {
    dawn_drop(argv);
    dawn_drop(env);
    return dawn_io_foreign_err("io.no_program",
                               "io.spawn: argv is empty, so there is no program to run");
  }
  int in_m = (int)(stdio_modes & 3);
  int out_m = (int)((stdio_modes >> 2) & 3);
  int err_m = (int)((stdio_modes >> 4) & 3);
  if (in_m > 2 || out_m > 2 || err_m > 2 ||
      (in_m == 2 && in_path->len == 0) ||
      (out_m == 2 && out_path->len == 0) ||
      (err_m == 2 && err_path->len == 0)) {
    dawn_drop(argv);
    dawn_drop(env);
    return dawn_io_foreign_err("proc.invalid_stdio_path",
                               "io.spawn: invalid stdio redirection mode or empty file path");
  }
  bool nul = dawn_has_nul(cwd) || dawn_has_nul(in_path) ||
             dawn_has_nul(out_path) || dawn_has_nul(err_path);
  for (int64_t i = 0; i < n && !nul; i++) {
    nul = dawn_has_nul((dawn_str *)dawn_array_get(argv, i));
  }
  for (int64_t i = 0; i < env_n && !nul; i++) {
    nul = dawn_has_nul((dawn_str *)dawn_array_get(env, i));
  }
  if (nul) {
    dawn_drop(argv);
    dawn_drop(env);
    return dawn_io_foreign_err("proc.invalid_argument",
                               "io.spawn: argument, path, or environment entry contains NUL");
  }
  int slot = -1;
  pthread_mutex_lock(&dawn_spawn_mu);
  for (int i = 0; i < DAWN_SPAWN_MAX; i++) {
    if (!dawn_spawn_table[i].active) {
      slot = i;
      dawn_spawn_table[i].active = true;
      dawn_spawn_table[i].exited = false;
      dawn_spawn_table[i].pid = 0;
      break;
    }
  }
  pthread_mutex_unlock(&dawn_spawn_mu);
  if (slot < 0) {
    dawn_drop(argv);
    dawn_drop(env);
    return dawn_io_foreign_err("proc.table_full",
                               "io.spawn: concurrent child process table is full (max 256)");
  }

  char *cwd_c = NULL;
  if (cwd->len > 0) {
    cwd_c = dawn_cpath(cwd);
    struct stat st;
    if (stat(cwd_c, &st) != 0 || !S_ISDIR(st.st_mode)) {
      char msg[256];
      snprintf(msg, sizeof msg, "io.spawn: working directory is not a directory: %s", cwd_c);
      free(cwd_c);
      dawn_spawn_release_slot(slot);
      dawn_drop(argv);
      dawn_drop(env);
      return dawn_io_foreign_err("proc.invalid_cwd", msg);
    }
  }

  char **args = (char **)dawn_alloc(sizeof(char *) * (size_t)(n + 1));
  for (int64_t i = 0; i < n; i++) {
    args[i] = dawn_cpath((dawn_str *)dawn_array_get(argv, i));
  }
  args[n] = NULL;
  dawn_drop(argv);

  char **ov = NULL;
  char **envp_alloc = NULL;
  char **spawn_envp = environ;
  if (env_n > 0) {
    ov = (char **)dawn_alloc(sizeof(char *) * (size_t)env_n);
    for (int64_t i = 0; i < env_n; i++) {
      ov[i] = dawn_cpath((dawn_str *)dawn_array_get(env, i));
    }
    dawn_drop(env);
    for (int64_t i = 0; i < env_n; i++) {
      char *eq = strchr(ov[i], '=');
      if (eq == NULL || eq == ov[i]) {
        free(cwd_c);
        for (int64_t j = 0; j < n; j++) free(args[j]);
        free(args);
        for (int64_t j = 0; j < env_n; j++) free(ov[j]);
        free(ov);
        dawn_spawn_release_slot(slot);
        return dawn_io_foreign_err("proc.invalid_env",
                                   "io.spawn: environment entry must have a non-empty key");
      }
    }
    size_t base_n = 0;
    if (environ != NULL) {
      while (environ[base_n] != NULL) base_n++;
    }
    envp_alloc = (char **)dawn_alloc(sizeof(char *) * (base_n + (size_t)env_n + 1));
    size_t out_k = 0;
    for (size_t j = 0; j < base_n; j++) {
      bool replaced = false;
      for (int64_t k = 0; k < env_n; k++) {
        size_t kl = (size_t)(strchr(ov[k], '=') - ov[k]);
        if (dawn_env_key_matches(environ[j], ov[k], kl)) {
          replaced = true;
          break;
        }
      }
      if (!replaced) envp_alloc[out_k++] = environ[j];
    }
    for (int64_t k = 0; k < env_n; k++) {
      size_t kl = (size_t)(strchr(ov[k], '=') - ov[k]);
      bool superseded = false;
      for (int64_t k2 = k + 1; k2 < env_n; k2++) {
        size_t kl2 = (size_t)(strchr(ov[k2], '=') - ov[k2]);
        if (kl == kl2 && memcmp(ov[k], ov[k2], kl) == 0) {
          superseded = true;
          break;
        }
      }
      if (!superseded) envp_alloc[out_k++] = ov[k];
    }
    envp_alloc[out_k] = NULL;
    spawn_envp = envp_alloc;
  } else {
    dawn_drop(env);
  }

  fflush(stdout);
  pthread_mutex_lock(&dawn_spawn_mu);
  dawn_spawn_install_signals();
  pthread_mutex_unlock(&dawn_spawn_mu);

  char *ip = (in_m == 2) ? dawn_cpath(in_path) : NULL;
  char *op = (out_m == 2) ? dawn_cpath(out_path) : NULL;
  char *ep = (err_m == 2) ? dawn_cpath(err_path) : NULL;

  pid_t pid = 0;
  int rc = 0;
  if (cwd_c != NULL) {
    rc = dawn_spawn_with_cwd(&pid, args, spawn_envp, cwd_c, in_m, ip, out_m, op, err_m, ep);
  } else {
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    if (in_m == 1) {
      rc = posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    } else if (in_m == 2) {
      rc = posix_spawn_file_actions_addopen(&fa, 0, ip, O_RDONLY, 0);
    }
    if (rc == 0) {
      if (out_m == 1) {
        rc = posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
      } else if (out_m == 2) {
        rc = posix_spawn_file_actions_addopen(&fa, 1, op, O_WRONLY | O_CREAT | O_TRUNC, 0644);
      }
    }
    if (rc == 0) {
      if (err_m == 1) {
        rc = posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
      } else if (err_m == 2) {
        rc = posix_spawn_file_actions_addopen(&fa, 2, ep, O_WRONLY | O_CREAT | O_TRUNC, 0644);
      }
    }
    if (rc == 0) {
      posix_spawnattr_t attr;
      rc = posix_spawnattr_init(&attr);
      if (rc == 0) {
        rc = posix_spawnattr_setpgroup(&attr, 0);
        if (rc == 0) rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
        if (rc == 0) rc = posix_spawnp(&pid, args[0], &fa, &attr, args, spawn_envp);
        posix_spawnattr_destroy(&attr);
      }
    }
    posix_spawn_file_actions_destroy(&fa);
  }

  free(ip);
  free(op);
  free(ep);
  free(cwd_c);
  for (int64_t i = 0; i < n; i++) free(args[i]);
  free(args);
  free(envp_alloc);
  if (ov != NULL) {
    for (int64_t i = 0; i < env_n; i++) free(ov[i]);
    free(ov);
  }

  if (rc != 0) {
    dawn_spawn_release_slot(slot);
    char msg[256];
    snprintf(msg, sizeof msg, "io.spawn: cannot start program: %s", strerror(rc));
    return dawn_io_foreign_err("proc.spawn_failed", msg);
  }

  pthread_mutex_lock(&dawn_spawn_mu);
  uint32_t gen = dawn_spawn_next_gen++;
  if (gen == 0) gen = dawn_spawn_next_gen++;
  dawn_spawn_table[slot].pid = pid;
  dawn_spawn_table[slot].gen = gen;
  dawn_spawn_table[slot].active = true;
  dawn_spawn_table[slot].exited = false;
  dawn_spawn_table[slot].exit_encoded = 0;
  __atomic_store_n(&dawn_spawn_pids[slot], (int)pid, __ATOMIC_SEQ_CST);
  pthread_mutex_unlock(&dawn_spawn_mu);
  int64_t handle = (int64_t)(((uint64_t)(uint32_t)slot << 32) | (uint64_t)gen);
  return dawn_ok(dawn_box_int(handle));
}

dawn_adt *dawn_io_spawn_wait(int64_t handle) {
  int slot = -1;
  pthread_mutex_lock(&dawn_spawn_mu);
  int rc = dawn_spawn_lookup(handle, &slot);
  if (rc != 0) {
    pthread_mutex_unlock(&dawn_spawn_mu);
    return dawn_spawn_handle_err("io.wait_child", rc);
  }
  dawn_spawn_slot *s = &dawn_spawn_table[slot];
  if (s->exited) {
    int64_t enc = s->exit_encoded;
    s->active = false;
    s->exited = false;
    s->pid = 0;
    __atomic_store_n(&dawn_spawn_pids[slot], 0, __ATOMIC_SEQ_CST);
    pthread_mutex_unlock(&dawn_spawn_mu);
    return dawn_ok(dawn_box_int(enc));
  }
  pid_t pid = s->pid;
  pthread_mutex_unlock(&dawn_spawn_mu);
  int status = 0;
  dawn_slab_before_block();
  pid_t w;
  for (;;) {
    w = waitpid(pid, &status, 0);
    if (w < 0 && errno == EINTR) continue;
    break;
  }
  pthread_mutex_lock(&dawn_spawn_mu);
  s->active = false;
  s->exited = false;
  s->pid = 0;
  __atomic_store_n(&dawn_spawn_pids[slot], 0, __ATOMIC_SEQ_CST);
  pthread_mutex_unlock(&dawn_spawn_mu);
  if (w < 0) {
    char msg[256];
    snprintf(msg, sizeof msg, "io.wait_child: waitpid failed: %s", strerror(errno));
    return dawn_io_foreign_err("proc.wait_failed", msg);
  }
  return dawn_ok(dawn_box_int(dawn_spawn_encode_status(status)));
}

dawn_adt *dawn_io_spawn_wait_any(dawn_array *handles) {
  int64_t n = dawn_array_len(handles);
  if (n <= 0) {
    dawn_drop(handles);
    return dawn_io_foreign_err("proc.empty_wait_set",
                               "io.wait_any: child handle list is empty");
  }
  int *slots = (int *)dawn_alloc(sizeof(int) * (size_t)n);
  pthread_mutex_lock(&dawn_spawn_mu);
  for (int64_t i = 0; i < n; i++) {
    int64_t h = dawn_peek_int(dawn_array_get(handles, i));
    int slot = -1;
    int rc = dawn_spawn_lookup(h, &slot);
    if (rc != 0) {
      pthread_mutex_unlock(&dawn_spawn_mu);
      free(slots);
      dawn_drop(handles);
      return dawn_spawn_handle_err("io.wait_any", rc);
    }
    slots[i] = slot;
  }
  dawn_drop(handles);

  /* Fast pass: return any already-exited child without blocking. */
  for (int64_t i = 0; i < n; i++) {
    int slot = slots[i];
    dawn_spawn_slot *s = &dawn_spawn_table[slot];
    if (s->exited) {
      int64_t enc = s->exit_encoded;
      s->active = false;
      s->exited = false;
      s->pid = 0;
      __atomic_store_n(&dawn_spawn_pids[slot], 0, __ATOMIC_SEQ_CST);
      pthread_mutex_unlock(&dawn_spawn_mu);
      free(slots);
      return dawn_ok(dawn_box_int(dawn_spawn_pack_any(i, enc)));
    }
    int status = 0;
    pid_t w = waitpid(s->pid, &status, WNOHANG);
    if (w > 0) {
      int64_t enc = dawn_spawn_encode_status(status);
      s->active = false;
      s->exited = false;
      s->pid = 0;
      __atomic_store_n(&dawn_spawn_pids[slot], 0, __ATOMIC_SEQ_CST);
      pthread_mutex_unlock(&dawn_spawn_mu);
      free(slots);
      return dawn_ok(dawn_box_int(dawn_spawn_pack_any(i, enc)));
    }
  }
  pthread_mutex_unlock(&dawn_spawn_mu);

  /* Block on any child exit; buffer exit status if an unrequested table entry
   * finishes first so its later wait_child / wait_any never sees ECHILD. */
  dawn_slab_before_block();
  for (;;) {
    int status = 0;
    pid_t w = waitpid(-1, &status, 0);
    if (w < 0) {
      if (errno == EINTR) continue;
      char msg[256];
      snprintf(msg, sizeof msg, "io.wait_any: waitpid(-1) failed: %s", strerror(errno));
      free(slots);
      return dawn_io_foreign_err("proc.wait_failed", msg);
    }
    int64_t enc = dawn_spawn_encode_status(status);
    pthread_mutex_lock(&dawn_spawn_mu);
    for (int64_t i = 0; i < n; i++) {
      int slot = slots[i];
      dawn_spawn_slot *s = &dawn_spawn_table[slot];
      if (s->active && !s->exited && s->pid == w) {
        s->active = false;
        s->exited = false;
        s->pid = 0;
        __atomic_store_n(&dawn_spawn_pids[slot], 0, __ATOMIC_SEQ_CST);
        pthread_mutex_unlock(&dawn_spawn_mu);
        free(slots);
        return dawn_ok(dawn_box_int(dawn_spawn_pack_any(i, enc)));
      }
    }
    for (int k = 0; k < DAWN_SPAWN_MAX; k++) {
      dawn_spawn_slot *s = &dawn_spawn_table[k];
      if (s->active && !s->exited && s->pid == w) {
        s->exited = true;
        s->exit_encoded = enc;
        __atomic_store_n(&dawn_spawn_pids[k], 0, __ATOMIC_SEQ_CST);
        break;
      }
    }
    for (int64_t i = 0; i < n; i++) {
      int slot = slots[i];
      dawn_spawn_slot *s = &dawn_spawn_table[slot];
      if (s->active && s->exited) {
        int64_t b_enc = s->exit_encoded;
        s->active = false;
        s->exited = false;
        s->pid = 0;
        __atomic_store_n(&dawn_spawn_pids[slot], 0, __ATOMIC_SEQ_CST);
        pthread_mutex_unlock(&dawn_spawn_mu);
        free(slots);
        return dawn_ok(dawn_box_int(dawn_spawn_pack_any(i, b_enc)));
      }
    }
    pthread_mutex_unlock(&dawn_spawn_mu);
  }
}

dawn_adt *dawn_io_spawn_kill(int64_t handle) {
  int slot = -1;
  pthread_mutex_lock(&dawn_spawn_mu);
  int rc = dawn_spawn_lookup(handle, &slot);
  if (rc != 0) {
    pthread_mutex_unlock(&dawn_spawn_mu);
    return dawn_spawn_handle_err("io.kill_child", rc);
  }
  dawn_spawn_slot *s = &dawn_spawn_table[slot];
  bool exited = s->exited;
  pid_t pid = s->pid;
  pthread_mutex_unlock(&dawn_spawn_mu);
  if (exited) {
    return dawn_ok(dawn_box_unit(DAWN_UNIT));
  }
  if (kill(-pid, SIGTERM) != 0 && errno != ESRCH) {
    char msg[256];
    snprintf(msg, sizeof msg, "io.kill_child: kill(-%ld, SIGTERM) failed: %s",
             (long)pid, strerror(errno));
    return dawn_io_foreign_err("proc.kill_failed", msg);
  }
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}
#endif

dawn_array *dawn_args(void) {
  /* argv[0] is the program, which `args` does not include -- the JVM backend
   * gets the same list from main's parameter. */
  dawn_array *a = dawn_array_new();
  for (int i = 1; i < dawn_argc; i++) {
    a = dawn_array_push_own(a,
      dawn_str_from_os(dawn_argv[i], (int64_t)strlen(dawn_argv[i])));
  }
  return a;
}

/* ---- non-blocking epoll reactor and TCP/Unix sockets behind std/net ----
 *
 * Thin Linux epoll + non-blocking socket primitives. All concurrency,
 * cooperative fiber scheduling, timer ordering, and bracket cleanup live in
 * std/net.dawn so the C runtime stays single-threaded with zero atomic RC tax.
 * Handles pack (slot << 32) | gen as positive 63-bit integers so ABA reuse
 * and forged IDs fail closed with net.closed / net.invalid_handle.
 * Non-Linux and wasm32-wasi return honest io.unsupported_backend refusals. */
#if defined(__linux__) && !defined(__wasi__)

#define DAWN_NET_INITIAL_CAP 256
#define DAWN_NET_MAX_CAP 65536
#define DAWN_NET_READ_MAX (16 * 1024 * 1024)
#define DAWN_NET_POLL_MAX 4096

enum {
  DAWN_NET_KIND_NONE = 0,
  DAWN_NET_KIND_POLL = 1,
  DAWN_NET_KIND_TCP_LISTENER = 2,
  DAWN_NET_KIND_TCP_STREAM = 3,
  DAWN_NET_KIND_UNIX_LISTENER = 4,
  DAWN_NET_KIND_UNIX_STREAM = 5
};

struct dawn_net_slot {
  int fd;
  uint32_t gen;
  uint8_t kind;
  bool active;
};

/* `dawn_net_table`, `dawn_net_cap`, `dawn_net_next_gen`, `dawn_net_free_stack`,
 * `dawn_net_free_top`, and `dawn_net_high` live in `struct dawn_domain`. */

static bool dawn_net_grow(void) {
  uint32_t next_cap = dawn_net_cap == 0 ? DAWN_NET_INITIAL_CAP : dawn_net_cap * 2;
  if (next_cap > DAWN_NET_MAX_CAP) return false;
  dawn_net_slot *nt = (dawn_net_slot *)dawn_sys_realloc(
      dawn_net_table, (size_t)next_cap * sizeof(dawn_net_slot));
  if (nt == NULL) return false;
  dawn_net_table = nt;
  int32_t *nf = (int32_t *)dawn_sys_realloc(
      dawn_net_free_stack, (size_t)next_cap * sizeof(int32_t));
  if (nf == NULL) return false;
  dawn_net_free_stack = nf;
  for (uint32_t i = dawn_net_cap; i < next_cap; i++) {
    dawn_net_table[i].fd = -1;
    dawn_net_table[i].gen = 0;
    dawn_net_table[i].kind = DAWN_NET_KIND_NONE;
    dawn_net_table[i].active = false;
  }
  dawn_net_cap = next_cap;
  return true;
}

static int64_t dawn_net_alloc_slot(int fd, uint8_t kind) {
  uint32_t idx;
  if (dawn_net_free_top > 0) {
    idx = (uint32_t)dawn_net_free_stack[--dawn_net_free_top];
  } else {
    if (dawn_net_high >= dawn_net_cap && !dawn_net_grow()) return -1;
    idx = dawn_net_high++;
  }
  uint32_t gen = dawn_net_next_gen++;
  if (gen == 0) gen = dawn_net_next_gen++;
  dawn_net_table[idx].fd = fd;
  dawn_net_table[idx].gen = gen;
  dawn_net_table[idx].kind = kind;
  dawn_net_table[idx].active = true;
  return (int64_t)(((uint64_t)idx << 32) | (uint64_t)gen);
}

/* Lookup result: 0 = ok, 1 = invalid/forged handle, 2 = closed/stale, 3 = wrong kind */
static int dawn_net_lookup(int64_t handle, uint8_t expected_mask, dawn_net_slot **out_slot) {
  if (handle <= 0) return 1;
  uint64_t u = (uint64_t)handle;
  uint32_t idx = (uint32_t)(u >> 32);
  uint32_t gen = (uint32_t)(u & 0xFFFFFFFFu);
  if (gen == 0 || gen >= dawn_net_next_gen || idx >= dawn_net_high) return 1;
  dawn_net_slot *s = &dawn_net_table[idx];
  if (!s->active) {
    return (s->gen == gen) ? 2 : 1;
  }
  if (s->gen != gen) return (gen < s->gen) ? 2 : 1;
  if ((expected_mask & (uint8_t)(1u << s->kind)) == 0) return 3;
  *out_slot = s;
  return 0;
}

static dawn_adt *dawn_net_handle_err(const char *op, int code) {
  char msg[160];
  if (code == 2) {
    snprintf(msg, sizeof msg, "%s: network handle is already closed", op);
    return dawn_io_foreign_err("net.closed", msg);
  }
  if (code == 3) {
    snprintf(msg, sizeof msg, "%s: network handle has the wrong resource kind", op);
    return dawn_io_foreign_err("net.invalid_handle", msg);
  }
  snprintf(msg, sizeof msg, "%s: invalid or forged network handle", op);
  return dawn_io_foreign_err("net.invalid_handle", msg);
}

static dawn_adt *dawn_net_errno_err(const char *kind, const char *op, int err) {
  char msg[256];
  snprintf(msg, sizeof msg, "%s: %s", op, strerror(err));
  return dawn_io_foreign_err(kind, msg);
}

static bool dawn_net_parse_ip(dawn_str *host, int64_t port, struct sockaddr_storage *ss,
                              socklen_t *out_len, int *out_af) {
  if (dawn_has_nul(host) || port < 0 || port > 65535) return false;
  char buf[128];
  if (host->len >= (int64_t)sizeof(buf)) return false;
  if (host->len > 0) memcpy(buf, host->p, (size_t)host->len);
  buf[host->len] = '\0';
  const char *ip = buf;
  if (buf[0] == '\0') ip = "0.0.0.0";
  else if (strcmp(buf, "localhost") == 0) ip = "127.0.0.1";

  memset(ss, 0, sizeof(*ss));
  struct in_addr v4;
  if (inet_pton(AF_INET, ip, &v4) == 1) {
    struct sockaddr_in *a = (struct sockaddr_in *)ss;
    a->sin_family = AF_INET;
    a->sin_port = htons((uint16_t)port);
    a->sin_addr = v4;
    *out_len = (socklen_t)sizeof(*a);
    *out_af = AF_INET;
    return true;
  }
  struct in6_addr v6;
  if (inet_pton(AF_INET6, ip, &v6) == 1) {
    struct sockaddr_in6 *a = (struct sockaddr_in6 *)ss;
    a->sin6_family = AF_INET6;
    a->sin6_port = htons((uint16_t)port);
    a->sin6_addr = v6;
    *out_len = (socklen_t)sizeof(*a);
    *out_af = AF_INET6;
    return true;
  }
  return false;
}

static bool dawn_net_set_nonblock_cloexec(int fd) {
  int fl = fcntl(fd, F_GETFL, 0);
  if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) return false;
  int fdfl = fcntl(fd, F_GETFD, 0);
  if (fdfl < 0 || fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC) < 0) return false;
  return true;
}

dawn_adt *dawn_io_net_poll_create(void) {
  int fd = epoll_create1(EPOLL_CLOEXEC);
  if (fd < 0) return dawn_net_errno_err("net.poll_failed", "net.poll_create", errno);
  int64_t h = dawn_net_alloc_slot(fd, DAWN_NET_KIND_POLL);
  if (h < 0) {
    close(fd);
    return dawn_io_foreign_err("net.table_full", "net.poll_create: handle table capacity exceeded");
  }
  return dawn_ok(dawn_box_int(h));
}

dawn_adt *dawn_io_net_poll_ctl(int64_t poll_h, int64_t op, int64_t target_h, int64_t events) {
  dawn_net_slot *ps = NULL;
  int rc = dawn_net_lookup(poll_h, (uint8_t)(1u << DAWN_NET_KIND_POLL), &ps);
  if (rc != 0) return dawn_net_handle_err("net.poll_ctl", rc);
  uint8_t target_mask = (uint8_t)((1u << DAWN_NET_KIND_TCP_LISTENER) |
                                  (1u << DAWN_NET_KIND_TCP_STREAM) |
                                  (1u << DAWN_NET_KIND_UNIX_LISTENER) |
                                  (1u << DAWN_NET_KIND_UNIX_STREAM));
  dawn_net_slot *ts = NULL;
  rc = dawn_net_lookup(target_h, target_mask, &ts);
  if (rc != 0) return dawn_net_handle_err("net.poll_ctl", rc);

  int eop;
  if (op == 1) eop = EPOLL_CTL_ADD;
  else if (op == 2) eop = EPOLL_CTL_MOD;
  else if (op == 3) eop = EPOLL_CTL_DEL;
  else return dawn_io_foreign_err("net.invalid_op", "net.poll_ctl: op must be 1 (add), 2 (mod), or 3 (del)");

  struct epoll_event ev;
  memset(&ev, 0, sizeof(ev));
  uint32_t mask = 0;
  if ((events & 1) != 0) mask |= EPOLLIN | EPOLLRDHUP;
  if ((events & 2) != 0) mask |= EPOLLOUT;
  ev.events = mask;
  ev.data.u64 = (uint64_t)target_h;

  int r = epoll_ctl(ps->fd, eop, ts->fd, (eop == EPOLL_CTL_DEL) ? NULL : &ev);
  if (r < 0) {
    /* Deleting an fd not currently registered is idempotent. */
    if (eop == EPOLL_CTL_DEL && errno == ENOENT) {
      return dawn_ok(dawn_box_unit(DAWN_UNIT));
    }
    return dawn_net_errno_err("net.poll_failed", "net.poll_ctl", errno);
  }
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

dawn_adt *dawn_io_net_poll_wait(int64_t poll_h, int64_t max_events, int64_t timeout_ms) {
  dawn_net_slot *ps = NULL;
  int rc = dawn_net_lookup(poll_h, (uint8_t)(1u << DAWN_NET_KIND_POLL), &ps);
  if (rc != 0) return dawn_net_handle_err("net.poll_wait", rc);

  int cap = 64;
  if (max_events > 0) {
    cap = (max_events > DAWN_NET_POLL_MAX) ? DAWN_NET_POLL_MAX : (int)max_events;
  }
  struct epoll_event stack_evs[128];
  struct epoll_event *evs = (cap <= 128)
      ? stack_evs
      : (struct epoll_event *)dawn_alloc((size_t)cap * sizeof(struct epoll_event));

  int tmo;
  if (timeout_ms < 0) tmo = -1;
  else if (timeout_ms > 2147483647LL) tmo = 2147483647;
  else tmo = (int)timeout_ms;

  int64_t deadline_ns = 0;
  if (tmo > 0) deadline_ns = dawn_io_clock_mono_ns() + (int64_t)tmo * 1000000LL;

  dawn_slab_before_block();
  int n;
  for (;;) {
    n = epoll_wait(ps->fd, evs, cap, tmo);
    if (n < 0 && errno == EINTR) {
      if (tmo > 0) {
        int64_t rem_ns = deadline_ns - dawn_io_clock_mono_ns();
        if (rem_ns <= 0) {
          n = 0;
          break;
        }
        tmo = (int)((rem_ns + 999999LL) / 1000000LL);
      }
      continue;
    }
    break;
  }
  if (n < 0) {
    int err = errno;
    if (evs != stack_evs) free(evs);
    return dawn_net_errno_err("net.poll_failed", "net.poll_wait", err);
  }
  dawn_array *out = dawn_array_new();
  for (int i = 0; i < n; i++) {
    int64_t th = (int64_t)evs[i].data.u64;
    uint32_t re = evs[i].events;
    int64_t bits = 0;
    if ((re & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR)) != 0) bits |= 1;
    if ((re & (EPOLLOUT | EPOLLHUP | EPOLLERR)) != 0) bits |= 2;
    if ((re & EPOLLERR) != 0) bits |= 4;
    if ((re & (EPOLLHUP | EPOLLRDHUP)) != 0) bits |= 8;
    out = dawn_array_push_own(out, dawn_box_int(th));
    out = dawn_array_push_own(out, dawn_box_int(bits));
  }
  if (evs != stack_evs) free(evs);
  return dawn_ok(out);
}

dawn_adt *dawn_io_net_tcp_listen(dawn_str *host, int64_t port, bool reuse_port) {
  struct sockaddr_storage ss;
  socklen_t slen = 0;
  int af = AF_INET;
  if (!dawn_net_parse_ip(host, port, &ss, &slen, &af)) {
    return dawn_io_foreign_err("net.invalid_addr", "net.tcp_listen: invalid IP address or port");
  }
  int fd = socket(af, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  if (fd < 0) return dawn_net_errno_err("net.listen_failed", "net.tcp_listen", errno);
  int one = 1;
  (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_REUSEPORT
  if (reuse_port) (void)setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
#else
  (void)reuse_port;
#endif
  if (bind(fd, (struct sockaddr *)&ss, slen) < 0) {
    int err = errno;
    close(fd);
    return dawn_net_errno_err("net.bind_failed", "net.tcp_listen", err);
  }
  if (listen(fd, 4096) < 0) {
    int err = errno;
    close(fd);
    return dawn_net_errno_err("net.listen_failed", "net.tcp_listen", err);
  }
  int64_t h = dawn_net_alloc_slot(fd, DAWN_NET_KIND_TCP_LISTENER);
  if (h < 0) {
    close(fd);
    return dawn_io_foreign_err("net.table_full", "net.tcp_listen: handle table capacity exceeded");
  }
  return dawn_ok(dawn_box_int(h));
}

dawn_adt *dawn_io_net_tcp_local_port(int64_t listener_h) {
  dawn_net_slot *s = NULL;
  int rc = dawn_net_lookup(listener_h, (uint8_t)(1u << DAWN_NET_KIND_TCP_LISTENER), &s);
  if (rc != 0) return dawn_net_handle_err("net.tcp_local_port", rc);
  struct sockaddr_storage ss;
  socklen_t slen = sizeof(ss);
  if (getsockname(s->fd, (struct sockaddr *)&ss, &slen) < 0) {
    return dawn_net_errno_err("net.addr_failed", "net.tcp_local_port", errno);
  }
  int64_t port = 0;
  if (ss.ss_family == AF_INET) {
    port = (int64_t)ntohs(((struct sockaddr_in *)&ss)->sin_port);
  } else if (ss.ss_family == AF_INET6) {
    port = (int64_t)ntohs(((struct sockaddr_in6 *)&ss)->sin6_port);
  }
  return dawn_ok(dawn_box_int(port));
}

dawn_adt *dawn_io_net_tcp_connect(dawn_str *host, int64_t port) {
  if (port <= 0 || port > 65535) {
    return dawn_io_foreign_err("net.invalid_addr", "net.tcp_connect: port must be in 1..65535");
  }
  struct sockaddr_storage ss;
  socklen_t slen = 0;
  int af = AF_INET;
  if (!dawn_net_parse_ip(host, port, &ss, &slen, &af)) {
    return dawn_io_foreign_err("net.invalid_addr", "net.tcp_connect: invalid IP address");
  }
  int fd = socket(af, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  if (fd < 0) return dawn_net_errno_err("net.connect_failed", "net.tcp_connect", errno);
  int one = 1;
  (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  int r;
  for (;;) {
    r = connect(fd, (struct sockaddr *)&ss, slen);
    if (r < 0 && errno == EINTR) continue;
    break;
  }
  bool pending = false;
  if (r < 0) {
    if (errno == EINPROGRESS) {
      pending = true;
    } else {
      int err = errno;
      close(fd);
      return dawn_net_errno_err("net.connect_failed", "net.tcp_connect", err);
    }
  }
  int64_t h = dawn_net_alloc_slot(fd, DAWN_NET_KIND_TCP_STREAM);
  if (h < 0) {
    close(fd);
    return dawn_io_foreign_err("net.table_full", "net.tcp_connect: handle table capacity exceeded");
  }
  return dawn_ok(dawn_box_int(pending ? -h : h));
}

dawn_adt *dawn_io_net_unix_listen(dawn_str *path) {
  struct sockaddr_un addr;
  if (dawn_has_nul(path) || path->len <= 0 || path->len >= (int64_t)sizeof(addr.sun_path)) {
    return dawn_io_foreign_err("net.invalid_addr", "net.unix_listen: invalid unix socket path");
  }
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  memcpy(addr.sun_path, path->p, (size_t)path->len);
  addr.sun_path[path->len] = '\0';

  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  if (fd < 0) return dawn_net_errno_err("net.listen_failed", "net.unix_listen", errno);
  if (bind(fd, (struct sockaddr *)&addr, (socklen_t)sizeof(addr)) < 0) {
    int err = errno;
    close(fd);
    return dawn_net_errno_err("net.bind_failed", "net.unix_listen", err);
  }
  if (listen(fd, 4096) < 0) {
    int err = errno;
    close(fd);
    return dawn_net_errno_err("net.listen_failed", "net.unix_listen", err);
  }
  int64_t h = dawn_net_alloc_slot(fd, DAWN_NET_KIND_UNIX_LISTENER);
  if (h < 0) {
    close(fd);
    return dawn_io_foreign_err("net.table_full", "net.unix_listen: handle table capacity exceeded");
  }
  return dawn_ok(dawn_box_int(h));
}

dawn_adt *dawn_io_net_unix_connect(dawn_str *path) {
  struct sockaddr_un addr;
  if (dawn_has_nul(path) || path->len <= 0 || path->len >= (int64_t)sizeof(addr.sun_path)) {
    return dawn_io_foreign_err("net.invalid_addr", "net.unix_connect: invalid unix socket path");
  }
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  memcpy(addr.sun_path, path->p, (size_t)path->len);
  addr.sun_path[path->len] = '\0';

  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  if (fd < 0) return dawn_net_errno_err("net.connect_failed", "net.unix_connect", errno);
  int r;
  for (;;) {
    r = connect(fd, (struct sockaddr *)&addr, (socklen_t)sizeof(addr));
    if (r < 0 && errno == EINTR) continue;
    break;
  }
  bool pending = false;
  if (r < 0) {
    if (errno == EINPROGRESS || errno == EAGAIN) {
      pending = true;
    } else {
      int err = errno;
      close(fd);
      return dawn_net_errno_err("net.connect_failed", "net.unix_connect", err);
    }
  }
  int64_t h = dawn_net_alloc_slot(fd, DAWN_NET_KIND_UNIX_STREAM);
  if (h < 0) {
    close(fd);
    return dawn_io_foreign_err("net.table_full", "net.unix_connect: handle table capacity exceeded");
  }
  return dawn_ok(dawn_box_int(pending ? -h : h));
}

dawn_adt *dawn_io_net_connect_finish(int64_t handle) {
  uint8_t mask = (uint8_t)((1u << DAWN_NET_KIND_TCP_STREAM) | (1u << DAWN_NET_KIND_UNIX_STREAM));
  dawn_net_slot *s = NULL;
  int rc = dawn_net_lookup(handle, mask, &s);
  if (rc != 0) return dawn_net_handle_err("net.connect_finish", rc);
  int err = 0;
  socklen_t elen = sizeof(err);
  if (getsockopt(s->fd, SOL_SOCKET, SO_ERROR, &err, &elen) < 0) {
    return dawn_net_errno_err("net.connect_failed", "net.connect_finish", errno);
  }
  if (err != 0) return dawn_net_errno_err("net.connect_failed", "net.connect_finish", err);
  return dawn_ok(dawn_box_int(1));
}

dawn_adt *dawn_io_net_accept(int64_t listener_h) {
  uint8_t mask = (uint8_t)((1u << DAWN_NET_KIND_TCP_LISTENER) | (1u << DAWN_NET_KIND_UNIX_LISTENER));
  dawn_net_slot *ls = NULL;
  int rc = dawn_net_lookup(listener_h, mask, &ls);
  if (rc != 0) return dawn_net_handle_err("net.accept", rc);
  uint8_t stream_kind = (ls->kind == DAWN_NET_KIND_TCP_LISTENER)
      ? DAWN_NET_KIND_TCP_STREAM
      : DAWN_NET_KIND_UNIX_STREAM;
  int cfd;
  for (;;) {
    cfd = accept(ls->fd, NULL, NULL);
    if (cfd < 0 && errno == EINTR) continue;
    break;
  }
  if (cfd < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK) return dawn_ok(dawn_box_int(0));
    return dawn_net_errno_err("net.accept_failed", "net.accept", errno);
  }
  if (!dawn_net_set_nonblock_cloexec(cfd)) {
    int err = errno;
    close(cfd);
    return dawn_net_errno_err("net.accept_failed", "net.accept", err);
  }
  if (stream_kind == DAWN_NET_KIND_TCP_STREAM) {
    int one = 1;
    (void)setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  }
  int64_t sh = dawn_net_alloc_slot(cfd, stream_kind);
  if (sh < 0) {
    close(cfd);
    return dawn_io_foreign_err("net.table_full", "net.accept: handle table capacity exceeded");
  }
  return dawn_ok(dawn_box_int(sh));
}

dawn_adt *dawn_io_net_read(int64_t stream_h, int64_t max_bytes) {
  uint8_t mask = (uint8_t)((1u << DAWN_NET_KIND_TCP_STREAM) | (1u << DAWN_NET_KIND_UNIX_STREAM));
  dawn_net_slot *s = NULL;
  int rc = dawn_net_lookup(stream_h, mask, &s);
  if (rc != 0) return dawn_net_handle_err("net.read", rc);
  if (max_bytes < 0) {
    return dawn_io_foreign_err("net.invalid_arg", "net.read: max_bytes must not be negative");
  }
  if (max_bytes == 0) {
    unsigned char *z = (unsigned char *)dawn_alloc(1);
    z[0] = 0;
    return dawn_ok(dawn_some(dawn_bytes_of(z, 0)));
  }
  int64_t want = (max_bytes > DAWN_NET_READ_MAX) ? DAWN_NET_READ_MAX : max_bytes;
  unsigned char stack_buf[16384];
  unsigned char *buf = (want <= (int64_t)sizeof(stack_buf))
      ? stack_buf
      : (unsigned char *)dawn_alloc((size_t)want);
  ssize_t r;
  for (;;) {
    r = recv(s->fd, buf, (size_t)want, MSG_DONTWAIT);
    if (r < 0 && errno == EINTR) continue;
    break;
  }
  if (r < 0) {
    int err = errno;
    if (buf != stack_buf) free(buf);
    if (err == EAGAIN || err == EWOULDBLOCK) return dawn_ok(dawn_none());
    return dawn_net_errno_err("net.read_failed", "net.read", err);
  }
  unsigned char *owned = (unsigned char *)dawn_alloc((size_t)r + 1);
  if (r > 0) memcpy(owned, buf, (size_t)r);
  owned[r] = 0;
  if (buf != stack_buf) free(buf);
  return dawn_ok(dawn_some(dawn_bytes_of(owned, (int64_t)r)));
}

dawn_adt *dawn_io_net_write(int64_t stream_h, const dawn_bytes *data, int64_t offset) {
  uint8_t mask = (uint8_t)((1u << DAWN_NET_KIND_TCP_STREAM) | (1u << DAWN_NET_KIND_UNIX_STREAM));
  dawn_net_slot *s = NULL;
  int rc = dawn_net_lookup(stream_h, mask, &s);
  if (rc != 0) return dawn_net_handle_err("net.write", rc);
  if (offset < 0 || offset > data->len) {
    return dawn_io_foreign_err("net.invalid_arg", "net.write: offset out of range");
  }
  int64_t rem = data->len - offset;
  if (rem == 0) return dawn_ok(dawn_box_int(0));
  ssize_t w;
  for (;;) {
    w = send(s->fd, data->p + offset, (size_t)rem, MSG_NOSIGNAL | MSG_DONTWAIT);
    if (w < 0 && errno == EINTR) continue;
    break;
  }
  if (w < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK) return dawn_ok(dawn_box_int(-1));
    return dawn_net_errno_err("net.write_failed", "net.write", errno);
  }
  return dawn_ok(dawn_box_int((int64_t)w));
}

dawn_adt *dawn_io_net_shutdown_write(int64_t stream_h) {
  uint8_t mask = (uint8_t)((1u << DAWN_NET_KIND_TCP_STREAM) | (1u << DAWN_NET_KIND_UNIX_STREAM));
  dawn_net_slot *s = NULL;
  int rc = dawn_net_lookup(stream_h, mask, &s);
  if (rc != 0) return dawn_net_handle_err("net.shutdown_write", rc);
  if (shutdown(s->fd, SHUT_WR) < 0 && errno != ENOTCONN) {
    return dawn_net_errno_err("net.shutdown_failed", "net.shutdown_write", errno);
  }
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

dawn_adt *dawn_io_net_close(int64_t handle) {
  uint8_t all_mask = (uint8_t)((1u << DAWN_NET_KIND_POLL) |
                               (1u << DAWN_NET_KIND_TCP_LISTENER) |
                               (1u << DAWN_NET_KIND_TCP_STREAM) |
                               (1u << DAWN_NET_KIND_UNIX_LISTENER) |
                               (1u << DAWN_NET_KIND_UNIX_STREAM));
  dawn_net_slot *s = NULL;
  int rc = dawn_net_lookup(handle, all_mask, &s);
  if (rc != 0) return dawn_net_handle_err("net.close", rc);
  int fd = s->fd;
  uint32_t idx = (uint32_t)((uint64_t)handle >> 32);
  s->active = false;
  s->fd = -1;
  s->kind = DAWN_NET_KIND_NONE;
  dawn_net_free_stack[dawn_net_free_top++] = (int32_t)idx;
  if (fd >= 0) (void)close(fd);
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

#else

static dawn_adt *dawn_net_unsupported(const char *call) {
  char msg[160];
  snprintf(msg, sizeof msg, "%s: epoll networking is only supported on Linux native targets", call);
  return dawn_io_foreign_err("io.unsupported_backend", msg);
}

dawn_adt *dawn_io_net_poll_create(void) { return dawn_net_unsupported("net.poll_create"); }
dawn_adt *dawn_io_net_poll_ctl(int64_t p, int64_t o, int64_t t, int64_t e) {
  (void)p; (void)o; (void)t; (void)e;
  return dawn_net_unsupported("net.poll_ctl");
}
dawn_adt *dawn_io_net_poll_wait(int64_t p, int64_t m, int64_t t) {
  (void)p; (void)m; (void)t;
  return dawn_net_unsupported("net.poll_wait");
}
dawn_adt *dawn_io_net_tcp_listen(dawn_str *h, int64_t p, bool r) {
  (void)h; (void)p; (void)r;
  return dawn_net_unsupported("net.tcp_listen");
}
dawn_adt *dawn_io_net_tcp_local_port(int64_t l) {
  (void)l;
  return dawn_net_unsupported("net.tcp_local_port");
}
dawn_adt *dawn_io_net_tcp_connect(dawn_str *h, int64_t p) {
  (void)h; (void)p;
  return dawn_net_unsupported("net.tcp_connect");
}
dawn_adt *dawn_io_net_unix_listen(dawn_str *p) {
  (void)p;
  return dawn_net_unsupported("net.unix_listen");
}
dawn_adt *dawn_io_net_unix_connect(dawn_str *p) {
  (void)p;
  return dawn_net_unsupported("net.unix_connect");
}
dawn_adt *dawn_io_net_connect_finish(int64_t h) {
  (void)h;
  return dawn_net_unsupported("net.connect_finish");
}
dawn_adt *dawn_io_net_accept(int64_t l) {
  (void)l;
  return dawn_net_unsupported("net.accept");
}
dawn_adt *dawn_io_net_read(int64_t s, int64_t m) {
  (void)s; (void)m;
  return dawn_net_unsupported("net.read");
}
dawn_adt *dawn_io_net_write(int64_t s, const dawn_bytes *d, int64_t o) {
  (void)s; (void)d; (void)o;
  return dawn_net_unsupported("net.write");
}
dawn_adt *dawn_io_net_shutdown_write(int64_t s) {
  (void)s;
  return dawn_net_unsupported("net.shutdown_write");
}
dawn_adt *dawn_io_net_close(int64_t h) {
  (void)h;
  return dawn_net_unsupported("net.close");
}

#endif

/* ---- GPU: the CUDA driver behind std/gpu's with_gpu_real -------------------
 *
 * The dawn_gpu_*_host family is the `RtGpu` runtime module
 * (docs/tile-backend-design.md 4.4). It reaches the driver through
 * dlopen("libcuda.so.1") rather than a link-time -lcuda, so a machine with
 * no GPU compiles and runs every other native program unchanged and learns
 * about the gap only when a program installs `with_gpu_real` and issues an
 * operation. (glibc 2.34 and later carry dlopen in libc itself, so no -ldl
 * is added to any link line.)
 *
 * Every function answers a `Result[_, ForeignError]` itself and never
 * faults. A driver refusal becomes `Err(ForeignError { kind, message })`
 * with kind = "cuda." ++ cuGetErrorName(result), message naming the driver
 * call and the numeric CUresult; a missing library or symbol is
 * `gpu.no_driver`. The one exception to "the raw device outcome" is a grid
 * or length that does not fit the driver's unsigned parameter, refused here
 * as `gpu.bad_grid` / `gpu.bad_length` rather than truncated into a launch
 * of the wrong size.
 *
 * State is one process-wide context, opened by the first operation that
 * needs it (cuInit, device 0, cuCtxCreate_v2) and released by
 * dawn_gpu_close_host, which std/gpu calls when the handler's body has
 * returned: cuCtxDestroy_v2 frees every allocation and module of the
 * context, then the library handle is dlclose'd. The versioned symbol names
 * (`_v2`) are the ones cuda.h maps the plain names to; dlsym has to spell
 * them itself.
 *
 * The launch shape is cuda-tile's host example: a Tile IR kernel is
 * launched with the grid counting tile blocks, block dims (1, 1, 1) and no
 * dynamic shared memory; the kernel's parameters are its entry's pointer
 * arguments, one 8-byte device pointer each, in order.
 *
 * The section between these two markers is what scripts/tile-gpu-diff's
 * ledger gate compares across commits; keep it contiguous.
 * === DAWN_RT_GPU_BEGIN === */

#ifndef __wasi__
#include <dlfcn.h>

typedef int dawn_cu_result;
typedef int dawn_cu_device;
typedef void *dawn_cu_context;
typedef void *dawn_cu_module;
typedef void *dawn_cu_function;
typedef void *dawn_cu_event;
typedef unsigned long long dawn_cu_deviceptr;

/* Stable CUDA Driver API attribute constants (cuda.h). */
#define DAWN_CU_DEV_ATTR_MAX_SHARED_MEMORY_PER_BLOCK 8
#define DAWN_CU_DEV_ATTR_MULTIPROCESSOR_COUNT 16
#define DAWN_CU_DEV_ATTR_L2_CACHE_SIZE 38
#define DAWN_CU_DEV_ATTR_COMPUTE_CAPABILITY_MAJOR 75
#define DAWN_CU_DEV_ATTR_COMPUTE_CAPABILITY_MINOR 76
#define DAWN_CU_DEV_ATTR_MAX_SHARED_MEMORY_PER_BLOCK_OPTIN 97

#define DAWN_CU_FUNC_ATTR_MAX_THREADS_PER_BLOCK 0
#define DAWN_CU_FUNC_ATTR_SHARED_SIZE_BYTES 1
#define DAWN_CU_FUNC_ATTR_LOCAL_SIZE_BYTES 3
#define DAWN_CU_FUNC_ATTR_NUM_REGS 4

typedef struct {
  int64_t id;
  dawn_cu_event ev;
} dawn_gpu_event_slot;

typedef struct {
  int64_t handle;
  dawn_cu_deviceptr devptr;
  int64_t nbytes;
} dawn_gpu_buf_slot;

static struct {
  void *lib;
  dawn_cu_device dev;
  dawn_cu_context ctx;
  bool ready;
  int driver_version; /* cuDriverGetVersion: 12060 for 560.94, 13000 and up for r580 */
  dawn_gpu_event_slot *events;
  size_t events_len;
  size_t events_cap;
  int64_t next_event_id;
  dawn_gpu_buf_slot *bufs;
  size_t bufs_len;
  size_t bufs_cap;
  dawn_cu_result (*init)(unsigned int);
  dawn_cu_result (*driver_get_version)(int *);
  dawn_cu_result (*device_get)(dawn_cu_device *, int);
  dawn_cu_result (*device_get_name)(char *, int, dawn_cu_device);
  dawn_cu_result (*device_get_attribute)(int *, int, dawn_cu_device);
  dawn_cu_result (*device_total_mem)(size_t *, dawn_cu_device);
  dawn_cu_result (*ctx_create)(dawn_cu_context *, unsigned int, dawn_cu_device);
  dawn_cu_result (*ctx_destroy)(dawn_cu_context);
  dawn_cu_result (*ctx_synchronize)(void);
  dawn_cu_result (*mem_alloc)(dawn_cu_deviceptr *, size_t);
  dawn_cu_result (*mem_free)(dawn_cu_deviceptr);
  dawn_cu_result (*memcpy_htod)(dawn_cu_deviceptr, const void *, size_t);
  dawn_cu_result (*memcpy_dtoh)(void *, dawn_cu_deviceptr, size_t);
  dawn_cu_result (*module_load_data)(dawn_cu_module *, const void *);
  dawn_cu_result (*module_unload)(dawn_cu_module);
  dawn_cu_result (*module_get_function)(dawn_cu_function *, dawn_cu_module, const char *);
  dawn_cu_result (*module_get_global)(dawn_cu_deviceptr *, size_t *, dawn_cu_module, const char *);
  dawn_cu_result (*func_get_attribute)(int *, int, dawn_cu_function);
  dawn_cu_result (*launch_kernel)(dawn_cu_function, unsigned int, unsigned int, unsigned int,
                                  unsigned int, unsigned int, unsigned int, unsigned int,
                                  void *, void **, void **);
  dawn_cu_result (*event_create)(dawn_cu_event *, unsigned int);
  dawn_cu_result (*event_record)(dawn_cu_event, void *);
  dawn_cu_result (*event_synchronize)(dawn_cu_event);
  dawn_cu_result (*event_elapsed_time)(float *, dawn_cu_event, dawn_cu_event);
  dawn_cu_result (*event_destroy)(dawn_cu_event);
  dawn_cu_result (*get_error_name)(dawn_cu_result, const char **);
} dawn_gpu;

/* `Err(ForeignError { kind, message, cause: None })`, both strings copied. */
static dawn_adt *dawn_gpu_refuse(const char *kind, const char *message) {
  dawn_adt *a = dawn_adt_new(DAWN_TAG_FOREIGN_ERROR, 3, DAWN_MASK_THREE_BOXED);
  a->fields[0].p = dawn_str_copy(kind, (int64_t)strlen(kind));
  a->fields[1].p = dawn_str_copy(message, (int64_t)strlen(message));
  a->fields[2].p = dawn_none();
  return dawn_err(a);
}

/* A driver refusal as the error model spells it: the CUresult's own name
 * under `cuda.`, and a message that says which call and which number. */
static dawn_adt *dawn_gpu_cu_error(const char *call, dawn_cu_result r) {
  const char *name = NULL;
  if (dawn_gpu.get_error_name == NULL || dawn_gpu.get_error_name(r, &name) != 0 || name == NULL) {
    name = "CUDA_ERROR_UNKNOWN";
  }
  char kind[128];
  char message[256];
  snprintf(kind, sizeof kind, "cuda.%s", name);
  snprintf(message, sizeof message, "%s: CUresult %d (%s)", call, r, name);
  return dawn_gpu_refuse(kind, message);
}

static void dawn_gpu_reset(void) {
  free(dawn_gpu.events);
  free(dawn_gpu.bufs);
  if (dawn_gpu.lib != NULL) dlclose(dawn_gpu.lib);
  memset(&dawn_gpu, 0, sizeof dawn_gpu);
}

/* One symbol, or the reason there is none (NULL means it was found). */
static dawn_adt *dawn_gpu_sym(void **slot, const char *name) {
  *slot = dlsym(dawn_gpu.lib, name);
  if (*slot != NULL) return NULL;
  char message[256];
  snprintf(message, sizeof message, "libcuda.so.1 has no %s", name);
  return dawn_gpu_refuse("gpu.no_driver", message);
}

#define DAWN_GPU_SYM(field, name) \
  do { \
    dawn_adt *e_ = dawn_gpu_sym((void **)&dawn_gpu.field, name); \
    if (e_ != NULL) { dawn_gpu_reset(); return e_; } \
  } while (0)

/* The library, the entry points and one context on device 0. NULL when the
 * device is ready; otherwise the refusal, with everything opened so far
 * released again. */
static dawn_adt *dawn_gpu_open(void) {
  if (dawn_gpu.ready) return NULL;
  dawn_gpu.lib = dlopen("libcuda.so.1", RTLD_NOW | RTLD_LOCAL);
  if (dawn_gpu.lib == NULL) {
    const char *why = dlerror();
    char message[512];
    snprintf(message, sizeof message, "cannot load libcuda.so.1: %s", why == NULL ? "dlopen failed" : why);
    memset(&dawn_gpu, 0, sizeof dawn_gpu);
    return dawn_gpu_refuse("gpu.no_driver", message);
  }
  DAWN_GPU_SYM(get_error_name, "cuGetErrorName");
  DAWN_GPU_SYM(init, "cuInit");
  DAWN_GPU_SYM(driver_get_version, "cuDriverGetVersion");
  DAWN_GPU_SYM(device_get, "cuDeviceGet");
  DAWN_GPU_SYM(device_get_name, "cuDeviceGetName");
  DAWN_GPU_SYM(device_get_attribute, "cuDeviceGetAttribute");
  DAWN_GPU_SYM(device_total_mem, "cuDeviceTotalMem_v2");
  DAWN_GPU_SYM(ctx_create, "cuCtxCreate_v2");
  DAWN_GPU_SYM(ctx_destroy, "cuCtxDestroy_v2");
  DAWN_GPU_SYM(ctx_synchronize, "cuCtxSynchronize");
  DAWN_GPU_SYM(mem_alloc, "cuMemAlloc_v2");
  DAWN_GPU_SYM(mem_free, "cuMemFree_v2");
  DAWN_GPU_SYM(memcpy_htod, "cuMemcpyHtoD_v2");
  DAWN_GPU_SYM(memcpy_dtoh, "cuMemcpyDtoH_v2");
  DAWN_GPU_SYM(module_load_data, "cuModuleLoadData");
  DAWN_GPU_SYM(module_unload, "cuModuleUnload");
  DAWN_GPU_SYM(module_get_function, "cuModuleGetFunction");
  DAWN_GPU_SYM(module_get_global, "cuModuleGetGlobal_v2");
  DAWN_GPU_SYM(func_get_attribute, "cuFuncGetAttribute");
  DAWN_GPU_SYM(launch_kernel, "cuLaunchKernel");
  DAWN_GPU_SYM(event_create, "cuEventCreate");
  DAWN_GPU_SYM(event_record, "cuEventRecord");
  DAWN_GPU_SYM(event_synchronize, "cuEventSynchronize");
  DAWN_GPU_SYM(event_elapsed_time, "cuEventElapsedTime");
  DAWN_GPU_SYM(event_destroy, "cuEventDestroy_v2");
  dawn_cu_result r = dawn_gpu.init(0);
  if (r != 0) { dawn_adt *e = dawn_gpu_cu_error("cuInit", r); dawn_gpu_reset(); return e; }
  if (dawn_gpu.driver_get_version(&dawn_gpu.driver_version) != 0) dawn_gpu.driver_version = 0;
  dawn_cu_device dev = 0;
  r = dawn_gpu.device_get(&dev, 0);
  if (r != 0) { dawn_adt *e = dawn_gpu_cu_error("cuDeviceGet", r); dawn_gpu_reset(); return e; }
  r = dawn_gpu.ctx_create(&dawn_gpu.ctx, 0, dev);
  if (r != 0) { dawn_adt *e = dawn_gpu_cu_error("cuCtxCreate_v2", r); dawn_gpu_reset(); return e; }
  dawn_gpu.dev = dev;
  if (dawn_gpu.next_event_id < 1) dawn_gpu.next_event_id = 1;
  dawn_gpu.ready = true;
  return NULL;
}

/* The CUDA generation that built a cubin is in its ELF header: EI_ABIVERSION
 * (byte 8) is 8 from CUDA 13 on, and a Tile IR cubin needs a driver of that
 * generation (r580, API 13000). A driver of an older generation does not
 * refuse such an image cleanly: 560.94 (API 12060) answers
 * CUDA_ERROR_INVALID_IMAGE from cuModuleLoadData on some heap layouts and
 * writes through a null pointer inside it on others (measured across
 * optimisation levels and std variants, 2026-09-02). So the refusal is made
 * here, before the loader sees the bytes, and it names both numbers. */
static dawn_adt *dawn_gpu_image_needs_newer_driver(const dawn_bytes *cubin) {
  if (cubin->len < 16 || memcmp(cubin->p, "\x7f" "ELF", 4) != 0) return NULL;
  int abi = cubin->p[8];
  int need = abi >= 8 ? 13000 : 0;
  if (dawn_gpu.driver_version >= need) return NULL;
  char message[256];
  snprintf(message, sizeof message,
           "cuModuleLoadData: a cubin with ELF ABI version %d needs driver API %d and this driver is %d",
           abi, need, dawn_gpu.driver_version);
  return dawn_gpu_refuse("gpu.driver_too_old", message);
}

dawn_adt *dawn_gpu_load_module_host(const dawn_bytes *cubin) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  e = dawn_gpu_image_needs_newer_driver(cubin);
  if (e != NULL) return e;
  dawn_cu_module mod = NULL;
  dawn_cu_result r = dawn_gpu.module_load_data(&mod, cubin->p);
  if (r != 0) return dawn_gpu_cu_error("cuModuleLoadData", r);
  return dawn_ok(dawn_box_int((int64_t)(intptr_t)mod));
}

dawn_adt *dawn_gpu_alloc_host(int64_t nbytes) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  if (nbytes < 0) return dawn_gpu_refuse("gpu.bad_length", "gpu_alloc_host: negative byte count");
  dawn_cu_deviceptr p = 0;
  dawn_cu_result r = dawn_gpu.mem_alloc(&p, (size_t)nbytes);
  if (r != 0) return dawn_gpu_cu_error("cuMemAlloc_v2", r);
  return dawn_ok(dawn_box_int((int64_t)p));
}

/* The packed-format seam: std/gpu has already laid the buffer out byte for
 * byte (every format, f64 and i64 included: std/gpu's `bytes.pack_ints`), so the
 * runtime copies and knows no format. */
dawn_adt *dawn_gpu_memcpy_htod_host(int64_t devptr, const dawn_bytes *data) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  dawn_cu_result r = dawn_gpu.memcpy_htod((dawn_cu_deviceptr)devptr, data->p, (size_t)data->len);
  if (r != 0) return dawn_gpu_cu_error("cuMemcpyHtoD_v2", r);
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

dawn_adt *dawn_gpu_memcpy_dtoh_host(int64_t devptr, int64_t nbytes) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  if (nbytes < 0) return dawn_gpu_refuse("gpu.bad_length", "gpu_memcpy_dtoh_host: negative byte count");
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)(nbytes > 0 ? nbytes : 1));
  dawn_cu_result r = dawn_gpu.memcpy_dtoh(buf, (dawn_cu_deviceptr)devptr, (size_t)nbytes);
  if (r != 0) {
    free(buf);
    return dawn_gpu_cu_error("cuMemcpyDtoH_v2", r);
  }
  return dawn_ok(dawn_bytes_of(buf, nbytes));
}

dawn_adt *dawn_gpu_launch_host(int64_t module, dawn_str *kernel, int64_t gx, int64_t gy,
                               int64_t gz, const dawn_array *args) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  /* each grid dimension is an unsigned int and the driver's own ceiling is
   * 2^31 - 1: a count that does not fit is refused, never truncated into a
   * smaller grid */
  if (gx < 0 || gx > 0x7fffffff || gy < 0 || gy > 0x7fffffff || gz < 0 || gz > 0x7fffffff) {
    return dawn_gpu_refuse("gpu.bad_grid", "gpu_launch_host: a grid dimension does not fit a launch dimension");
  }
  if (dawn_has_nul(kernel)) {
    return dawn_gpu_refuse("gpu.bad_kernel_name", "gpu_launch_host: kernel name contains NUL");
  }
  char *name = (char *)dawn_alloc((size_t)kernel->len + 1);
  if (kernel->len > 0) memcpy(name, kernel->p, (size_t)kernel->len);
  name[kernel->len] = '\0';
  dawn_cu_function fn = NULL;
  dawn_cu_result r = dawn_gpu.module_get_function(&fn, (dawn_cu_module)(intptr_t)module, name);
  free(name);
  if (r != 0) return dawn_gpu_cu_error("cuModuleGetFunction", r);
  int64_t n = dawn_array_len(args);
  dawn_cu_deviceptr *ptrs =
    (dawn_cu_deviceptr *)dawn_alloc((size_t)(n > 0 ? n : 1) * sizeof(dawn_cu_deviceptr));
  void **params = (void **)dawn_alloc((size_t)(n > 0 ? n : 1) * sizeof(void *));
  for (int64_t i = 0; i < n; i++) {
    ptrs[i] = (dawn_cu_deviceptr)dawn_peek_int(dawn_array_get(args, i)); /* borrowed */
    params[i] = &ptrs[i];
  }
  r = dawn_gpu.launch_kernel(fn, (unsigned int)gx, (unsigned int)gy, (unsigned int)gz, 1, 1, 1, 0,
                             NULL, params, NULL);
  free(params);
  free(ptrs);
  if (r != 0) return dawn_gpu_cu_error("cuLaunchKernel", r);
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

/* One module-level symbol, as the driver sees it: cuModuleGetGlobal_v2
 * answers the device address and the byte size of a global the module
 * DECLARED PUBLIC, and CUDA_ERROR_NOT_FOUND for a name it does not export
 * (a `private` global is a local ELF binding and is not exported). The two
 * numbers cross back as an Array[Int] of exactly two elements, address
 * first: the array is the shape both backends can name, and a tuple across
 * this boundary is not. The size is a size_t out-parameter, which is why
 * the symbol is the _v2 one -- the unversioned cuModuleGetGlobal takes an
 * unsigned int there and libcuda maps the plain name to it. */
dawn_adt *dawn_gpu_module_global_host(int64_t module, dawn_str *name) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  if (dawn_has_nul(name)) {
    return dawn_gpu_refuse("gpu.bad_symbol_name", "gpu_module_global_host: symbol name contains NUL");
  }
  char *sym = (char *)dawn_alloc((size_t)name->len + 1);
  if (name->len > 0) memcpy(sym, name->p, (size_t)name->len);
  sym[name->len] = '\0';
  dawn_cu_deviceptr p = 0;
  size_t nbytes = 0;
  dawn_cu_result r = dawn_gpu.module_get_global(&p, &nbytes, (dawn_cu_module)(intptr_t)module, sym);
  free(sym);
  if (r != 0) return dawn_gpu_cu_error("cuModuleGetGlobal_v2", r);
  dawn_array *a = dawn_array_new();
  a = dawn_array_push_own(a, dawn_box_int((int64_t)p));
  a = dawn_array_push_own(a, dawn_box_int((int64_t)nbytes));
  return dawn_ok(a);
}

dawn_adt *dawn_gpu_free_host(int64_t devptr) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  dawn_cu_result r = dawn_gpu.mem_free((dawn_cu_deviceptr)devptr);
  if (r != 0) return dawn_gpu_cu_error("cuMemFree_v2", r);
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

dawn_adt *dawn_gpu_sync_host(void) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  dawn_cu_result r = dawn_gpu.ctx_synchronize();
  if (r != 0) return dawn_gpu_cu_error("cuCtxSynchronize", r);
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

dawn_unit dawn_gpu_close_host(void) {
  if (dawn_gpu.ready && dawn_gpu.event_destroy != NULL) {
    for (size_t i = 0; i < dawn_gpu.events_len; i++) {
      dawn_gpu.event_destroy(dawn_gpu.events[i].ev);
    }
  }
  if (dawn_gpu.ready && dawn_gpu.ctx != NULL) dawn_gpu.ctx_destroy(dawn_gpu.ctx);
  dawn_gpu_reset();
  return DAWN_UNIT;
}

dawn_adt *dawn_gpu_device_name_host(void) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  char name[256];
  memset(name, 0, sizeof name);
  dawn_cu_result r = dawn_gpu.device_get_name(name, (int)(sizeof name - 1), dawn_gpu.dev);
  if (r != 0) return dawn_gpu_cu_error("cuDeviceGetName", r);
  name[sizeof name - 1] = '\0';
  return dawn_ok(dawn_str_copy(name, (int64_t)strlen(name)));
}

dawn_adt *dawn_gpu_device_attrs_host(void) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  int cc_major = 0;
  int cc_minor = 0;
  int sm_count = 0;
  int l2_bytes = 0;
  int max_smem = 0;
  size_t total_mem = 0;
  dawn_cu_result r = dawn_gpu.device_get_attribute(&cc_major, DAWN_CU_DEV_ATTR_COMPUTE_CAPABILITY_MAJOR, dawn_gpu.dev);
  if (r != 0) return dawn_gpu_cu_error("cuDeviceGetAttribute(COMPUTE_CAPABILITY_MAJOR)", r);
  r = dawn_gpu.device_get_attribute(&cc_minor, DAWN_CU_DEV_ATTR_COMPUTE_CAPABILITY_MINOR, dawn_gpu.dev);
  if (r != 0) return dawn_gpu_cu_error("cuDeviceGetAttribute(COMPUTE_CAPABILITY_MINOR)", r);
  r = dawn_gpu.device_get_attribute(&sm_count, DAWN_CU_DEV_ATTR_MULTIPROCESSOR_COUNT, dawn_gpu.dev);
  if (r != 0) return dawn_gpu_cu_error("cuDeviceGetAttribute(MULTIPROCESSOR_COUNT)", r);
  r = dawn_gpu.device_get_attribute(&l2_bytes, DAWN_CU_DEV_ATTR_L2_CACHE_SIZE, dawn_gpu.dev);
  if (r != 0) return dawn_gpu_cu_error("cuDeviceGetAttribute(L2_CACHE_SIZE)", r);
  r = dawn_gpu.device_total_mem(&total_mem, dawn_gpu.dev);
  if (r != 0) return dawn_gpu_cu_error("cuDeviceTotalMem_v2", r);
  r = dawn_gpu.device_get_attribute(&max_smem, DAWN_CU_DEV_ATTR_MAX_SHARED_MEMORY_PER_BLOCK_OPTIN, dawn_gpu.dev);
  if (r != 0 || max_smem <= 0) {
    r = dawn_gpu.device_get_attribute(&max_smem, DAWN_CU_DEV_ATTR_MAX_SHARED_MEMORY_PER_BLOCK, dawn_gpu.dev);
    if (r != 0) return dawn_gpu_cu_error("cuDeviceGetAttribute(MAX_SHARED_MEMORY_PER_BLOCK)", r);
  }
  dawn_array *a = dawn_array_new();
  a = dawn_array_push_own(a, dawn_box_int((int64_t)cc_major));
  a = dawn_array_push_own(a, dawn_box_int((int64_t)cc_minor));
  a = dawn_array_push_own(a, dawn_box_int((int64_t)sm_count));
  a = dawn_array_push_own(a, dawn_box_int((int64_t)l2_bytes));
  a = dawn_array_push_own(a, dawn_box_int((int64_t)total_mem));
  a = dawn_array_push_own(a, dawn_box_int((int64_t)max_smem));
  return dawn_ok(a);
}

dawn_adt *dawn_gpu_kernel_attrs_host(const dawn_bytes *cubin, dawn_str *kernel) {
  if (dawn_has_nul(kernel)) {
    return dawn_gpu_refuse("gpu.bad_kernel_name", "gpu_kernel_attrs_host: kernel name contains NUL");
  }
  if (cubin->len <= 0) {
    return dawn_gpu_refuse("gpu.bad_image", "gpu_kernel_attrs_host: empty cubin");
  }
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  e = dawn_gpu_image_needs_newer_driver(cubin);
  if (e != NULL) return e;
  dawn_cu_module mod = NULL;
  dawn_cu_result r = dawn_gpu.module_load_data(&mod, cubin->p);
  if (r != 0) return dawn_gpu_cu_error("cuModuleLoadData", r);
  char *name = (char *)dawn_alloc((size_t)kernel->len + 1);
  if (kernel->len > 0) memcpy(name, kernel->p, (size_t)kernel->len);
  name[kernel->len] = '\0';
  dawn_cu_function fn = NULL;
  r = dawn_gpu.module_get_function(&fn, mod, name);
  free(name);
  if (r != 0) {
    dawn_gpu.module_unload(mod);
    return dawn_gpu_cu_error("cuModuleGetFunction", r);
  }
  int local_bytes = 0;
  int num_regs = 0;
  int shared_bytes = 0;
  int max_threads = 0;
  r = dawn_gpu.func_get_attribute(&local_bytes, DAWN_CU_FUNC_ATTR_LOCAL_SIZE_BYTES, fn);
  if (r == 0) r = dawn_gpu.func_get_attribute(&num_regs, DAWN_CU_FUNC_ATTR_NUM_REGS, fn);
  if (r == 0) r = dawn_gpu.func_get_attribute(&shared_bytes, DAWN_CU_FUNC_ATTR_SHARED_SIZE_BYTES, fn);
  if (r == 0) r = dawn_gpu.func_get_attribute(&max_threads, DAWN_CU_FUNC_ATTR_MAX_THREADS_PER_BLOCK, fn);
  dawn_gpu.module_unload(mod);
  if (r != 0) return dawn_gpu_cu_error("cuFuncGetAttribute", r);
  dawn_array *a = dawn_array_new();
  a = dawn_array_push_own(a, dawn_box_int((int64_t)local_bytes));
  a = dawn_array_push_own(a, dawn_box_int((int64_t)num_regs));
  a = dawn_array_push_own(a, dawn_box_int((int64_t)shared_bytes));
  a = dawn_array_push_own(a, dawn_box_int((int64_t)max_threads));
  return dawn_ok(a);
}

static size_t dawn_gpu_find_event_idx(int64_t id) {
  for (size_t i = 0; i < dawn_gpu.events_len; i++) {
    if (dawn_gpu.events[i].id == id) return i;
  }
  return dawn_gpu.events_len;
}

dawn_adt *dawn_gpu_event_create_host(void) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  dawn_cu_event ev = NULL;
  dawn_cu_result r = dawn_gpu.event_create(&ev, 0);
  if (r != 0) return dawn_gpu_cu_error("cuEventCreate", r);
  if (dawn_gpu.events_len == dawn_gpu.events_cap) {
    size_t ncap = dawn_gpu.events_cap == 0 ? 16 : dawn_gpu.events_cap * 2;
    dawn_gpu_event_slot *grown =
      (dawn_gpu_event_slot *)realloc(dawn_gpu.events, ncap * sizeof(dawn_gpu_event_slot));
    if (grown == NULL) {
      dawn_gpu.event_destroy(ev);
      return dawn_gpu_refuse("gpu.out_of_memory", "gpu_event_create_host: host allocation failed");
    }
    dawn_gpu.events = grown;
    dawn_gpu.events_cap = ncap;
  }
  int64_t id = dawn_gpu.next_event_id++;
  dawn_gpu.events[dawn_gpu.events_len].id = id;
  dawn_gpu.events[dawn_gpu.events_len].ev = ev;
  dawn_gpu.events_len++;
  return dawn_ok(dawn_box_int(id));
}

dawn_adt *dawn_gpu_event_record_host(int64_t ev_id) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  size_t idx = dawn_gpu_find_event_idx(ev_id);
  if (idx == dawn_gpu.events_len) {
    return dawn_gpu_refuse("gpu.no_such_event", "gpu_event_record_host: unknown or destroyed event handle");
  }
  dawn_cu_result r = dawn_gpu.event_record(dawn_gpu.events[idx].ev, NULL);
  if (r != 0) return dawn_gpu_cu_error("cuEventRecord", r);
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

dawn_adt *dawn_gpu_event_sync_host(int64_t ev_id) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  size_t idx = dawn_gpu_find_event_idx(ev_id);
  if (idx == dawn_gpu.events_len) {
    return dawn_gpu_refuse("gpu.no_such_event", "gpu_event_sync_host: unknown or destroyed event handle");
  }
  dawn_cu_result r = dawn_gpu.event_synchronize(dawn_gpu.events[idx].ev);
  if (r != 0) return dawn_gpu_cu_error("cuEventSynchronize", r);
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

dawn_adt *dawn_gpu_event_elapsed_ms_host(int64_t start_id, int64_t stop_id) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  size_t si = dawn_gpu_find_event_idx(start_id);
  size_t ei = dawn_gpu_find_event_idx(stop_id);
  if (si == dawn_gpu.events_len || ei == dawn_gpu.events_len) {
    return dawn_gpu_refuse("gpu.no_such_event", "gpu_event_elapsed_ms_host: unknown or destroyed event handle");
  }
  float ms = 0.0f;
  dawn_cu_result r = dawn_gpu.event_elapsed_time(&ms, dawn_gpu.events[si].ev, dawn_gpu.events[ei].ev);
  if (r != 0) return dawn_gpu_cu_error("cuEventElapsedTime", r);
  return dawn_ok(dawn_box_float((double)ms));
}

dawn_adt *dawn_gpu_event_destroy_host(int64_t ev_id) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  size_t idx = dawn_gpu_find_event_idx(ev_id);
  if (idx == dawn_gpu.events_len) {
    return dawn_gpu_refuse("gpu.no_such_event", "gpu_event_destroy_host: unknown or destroyed event handle");
  }
  dawn_cu_event ev = dawn_gpu.events[idx].ev;
  dawn_gpu.events[idx] = dawn_gpu.events[dawn_gpu.events_len - 1];
  dawn_gpu.events_len--;
  dawn_cu_result r = dawn_gpu.event_destroy(ev);
  if (r != 0) return dawn_gpu_cu_error("cuEventDestroy_v2", r);
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

static size_t dawn_gpu_find_buf_idx(int64_t handle) {
  for (size_t i = 0; i < dawn_gpu.bufs_len; i++) {
    if (dawn_gpu.bufs[i].handle == handle) return i;
  }
  return dawn_gpu.bufs_len;
}

dawn_unit dawn_gpu_track_buf_host(int64_t handle, int64_t devptr, int64_t nbytes) {
  if (handle <= 0 || nbytes < 0) return DAWN_UNIT;
  size_t idx = dawn_gpu_find_buf_idx(handle);
  if (idx < dawn_gpu.bufs_len) {
    dawn_gpu.bufs[idx].devptr = (dawn_cu_deviceptr)devptr;
    dawn_gpu.bufs[idx].nbytes = nbytes;
    return DAWN_UNIT;
  }
  if (dawn_gpu.bufs_len == dawn_gpu.bufs_cap) {
    size_t ncap = dawn_gpu.bufs_cap == 0 ? 32 : dawn_gpu.bufs_cap * 2;
    dawn_gpu_buf_slot *grown =
      (dawn_gpu_buf_slot *)realloc(dawn_gpu.bufs, ncap * sizeof(dawn_gpu_buf_slot));
    if (grown == NULL) return DAWN_UNIT;
    dawn_gpu.bufs = grown;
    dawn_gpu.bufs_cap = ncap;
  }
  dawn_gpu.bufs[dawn_gpu.bufs_len].handle = handle;
  dawn_gpu.bufs[dawn_gpu.bufs_len].devptr = (dawn_cu_deviceptr)devptr;
  dawn_gpu.bufs[dawn_gpu.bufs_len].nbytes = nbytes;
  dawn_gpu.bufs_len++;
  return DAWN_UNIT;
}

dawn_unit dawn_gpu_untrack_buf_host(int64_t handle) {
  size_t idx = dawn_gpu_find_buf_idx(handle);
  if (idx < dawn_gpu.bufs_len) {
    dawn_gpu.bufs[idx] = dawn_gpu.bufs[dawn_gpu.bufs_len - 1];
    dawn_gpu.bufs_len--;
  }
  return DAWN_UNIT;
}

dawn_adt *dawn_gpu_memcpy_htod_offset_host(int64_t handle, int64_t dst_byte_offset,
                                           const dawn_bytes *data) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  if (dst_byte_offset < 0 || data->len < 0) {
    return dawn_gpu_refuse("gpu.bad_range", "gpu_memcpy_htod_offset_host: negative offset or length");
  }
  size_t idx = dawn_gpu_find_buf_idx(handle);
  if (idx == dawn_gpu.bufs_len) {
    return dawn_gpu_refuse("gpu.no_such_buffer", "gpu_memcpy_htod_offset_host: unknown or freed buffer handle");
  }
  int64_t total = dawn_gpu.bufs[idx].nbytes;
  if (dst_byte_offset > total || data->len > total - dst_byte_offset) {
    return dawn_gpu_refuse("gpu.bad_range", "gpu_memcpy_htod_offset_host: byte range exceeds buffer size");
  }
  if (data->len == 0) return dawn_ok(dawn_box_unit(DAWN_UNIT));
  dawn_cu_deviceptr dst = dawn_gpu.bufs[idx].devptr + (dawn_cu_deviceptr)(size_t)dst_byte_offset;
  dawn_cu_result r = dawn_gpu.memcpy_htod(dst, data->p, (size_t)data->len);
  if (r != 0) return dawn_gpu_cu_error("cuMemcpyHtoD_v2", r);
  return dawn_ok(dawn_box_unit(DAWN_UNIT));
}

dawn_adt *dawn_gpu_memcpy_dtoh_offset_host(int64_t handle, int64_t src_byte_offset,
                                           int64_t nbytes) {
  dawn_adt *e = dawn_gpu_open();
  if (e != NULL) return e;
  if (src_byte_offset < 0 || nbytes < 0) {
    return dawn_gpu_refuse("gpu.bad_range", "gpu_memcpy_dtoh_offset_host: negative offset or length");
  }
  size_t idx = dawn_gpu_find_buf_idx(handle);
  if (idx == dawn_gpu.bufs_len) {
    return dawn_gpu_refuse("gpu.no_such_buffer", "gpu_memcpy_dtoh_offset_host: unknown or freed buffer handle");
  }
  int64_t total = dawn_gpu.bufs[idx].nbytes;
  if (src_byte_offset > total || nbytes > total - src_byte_offset) {
    return dawn_gpu_refuse("gpu.bad_range", "gpu_memcpy_dtoh_offset_host: byte range exceeds buffer size");
  }
  unsigned char *buf = (unsigned char *)dawn_alloc((size_t)(nbytes > 0 ? nbytes : 1));
  if (nbytes == 0) return dawn_ok(dawn_bytes_of(buf, 0));
  dawn_cu_deviceptr src = dawn_gpu.bufs[idx].devptr + (dawn_cu_deviceptr)(size_t)src_byte_offset;
  dawn_cu_result r = dawn_gpu.memcpy_dtoh(buf, src, (size_t)nbytes);
  if (r != 0) {
    free(buf);
    return dawn_gpu_cu_error("cuMemcpyDtoH_v2", r);
  }
  return dawn_ok(dawn_bytes_of(buf, nbytes));
}

#else /* __wasi__: no dlopen, no driver, no device */

static dawn_adt *dawn_gpu_refuse_wasi(const char *call) {
  dawn_adt *a = dawn_adt_new(DAWN_TAG_FOREIGN_ERROR, 3, DAWN_MASK_THREE_BOXED);
  a->fields[0].p = DAWN_LIT("gpu.unsupported_backend");
  char message[128];
  snprintf(message, sizeof message, "%s: the GPU runtime is not available on wasm", call);
  a->fields[1].p = dawn_str_copy(message, (int64_t)strlen(message));
  a->fields[2].p = dawn_none();
  return dawn_err(a);
}

dawn_adt *dawn_gpu_load_module_host(const dawn_bytes *cubin) {
  (void)cubin;
  return dawn_gpu_refuse_wasi("gpu_load_module_host");
}
dawn_adt *dawn_gpu_alloc_host(int64_t nbytes) {
  (void)nbytes;
  return dawn_gpu_refuse_wasi("gpu_alloc_host");
}
dawn_adt *dawn_gpu_memcpy_htod_host(int64_t devptr, const dawn_bytes *data) {
  (void)devptr;
  (void)data;
  return dawn_gpu_refuse_wasi("gpu_memcpy_htod_host");
}
dawn_adt *dawn_gpu_memcpy_dtoh_host(int64_t devptr, int64_t nbytes) {
  (void)devptr;
  (void)nbytes;
  return dawn_gpu_refuse_wasi("gpu_memcpy_dtoh_host");
}
dawn_adt *dawn_gpu_launch_host(int64_t module, dawn_str *kernel, int64_t gx, int64_t gy,
                               int64_t gz, const dawn_array *args) {
  (void)module;
  (void)kernel;
  (void)gx;
  (void)gy;
  (void)gz;
  (void)args;
  return dawn_gpu_refuse_wasi("gpu_launch_host");
}
dawn_adt *dawn_gpu_module_global_host(int64_t module, dawn_str *name) {
  (void)module;
  (void)name;
  return dawn_gpu_refuse_wasi("gpu_module_global_host");
}
dawn_adt *dawn_gpu_free_host(int64_t devptr) {
  (void)devptr;
  return dawn_gpu_refuse_wasi("gpu_free_host");
}
dawn_adt *dawn_gpu_sync_host(void) { return dawn_gpu_refuse_wasi("gpu_sync_host"); }
dawn_unit dawn_gpu_close_host(void) { return DAWN_UNIT; }
dawn_adt *dawn_gpu_device_name_host(void) { return dawn_gpu_refuse_wasi("gpu_device_name_host"); }
dawn_adt *dawn_gpu_device_attrs_host(void) { return dawn_gpu_refuse_wasi("gpu_device_attrs_host"); }
dawn_adt *dawn_gpu_kernel_attrs_host(const dawn_bytes *cubin, dawn_str *kernel) {
  (void)cubin;
  (void)kernel;
  return dawn_gpu_refuse_wasi("gpu_kernel_attrs_host");
}
dawn_adt *dawn_gpu_event_create_host(void) { return dawn_gpu_refuse_wasi("gpu_event_create_host"); }
dawn_adt *dawn_gpu_event_record_host(int64_t ev) {
  (void)ev;
  return dawn_gpu_refuse_wasi("gpu_event_record_host");
}
dawn_adt *dawn_gpu_event_sync_host(int64_t ev) {
  (void)ev;
  return dawn_gpu_refuse_wasi("gpu_event_sync_host");
}
dawn_adt *dawn_gpu_event_elapsed_ms_host(int64_t start, int64_t stop) {
  (void)start;
  (void)stop;
  return dawn_gpu_refuse_wasi("gpu_event_elapsed_ms_host");
}
dawn_adt *dawn_gpu_event_destroy_host(int64_t ev) {
  (void)ev;
  return dawn_gpu_refuse_wasi("gpu_event_destroy_host");
}
dawn_unit dawn_gpu_track_buf_host(int64_t handle, int64_t devptr, int64_t nbytes) {
  (void)handle;
  (void)devptr;
  (void)nbytes;
  return DAWN_UNIT;
}
dawn_unit dawn_gpu_untrack_buf_host(int64_t handle) {
  (void)handle;
  return DAWN_UNIT;
}
dawn_adt *dawn_gpu_memcpy_htod_offset_host(int64_t handle, int64_t dst_byte_offset,
                                           const dawn_bytes *data) {
  (void)handle;
  (void)dst_byte_offset;
  (void)data;
  return dawn_gpu_refuse_wasi("gpu_memcpy_htod_offset_host");
}
dawn_adt *dawn_gpu_memcpy_dtoh_offset_host(int64_t handle, int64_t src_byte_offset,
                                           int64_t nbytes) {
  (void)handle;
  (void)src_byte_offset;
  (void)nbytes;
  return dawn_gpu_refuse_wasi("gpu_memcpy_dtoh_offset_host");
}
#endif
/* === DAWN_RT_GPU_END === */

#ifdef DAWN_OWN_CHECK
/* The check behind DAWN_RETURN (dawn_rt.h): a function is returning
 * normally, so none of its owned slots may still hold a reference. One that
 * does is a release the RC pass should have placed and the cleanup used to
 * paper over; with the scan disarmed it would be a leak, so say so. */
void dawn_own_leftover(void *frame) {
  void **s = (void **)frame;
  int64_t n = (int64_t)(intptr_t)s[0];
  for (int64_t i = 1; i <= n; i++) {
    if (s[i] != NULL) {
      fprintf(stderr, "dawn: a function returned with owned slot %lld still set\n",
              (long long)i);
      abort();
    }
  }
}
#endif

/* ---- share-nothing domain lifecycle (docs/domain-tls-design.md) ---------
 *
 * A worker thread creates an isolated domain with `dawn_domain_init()` and
 * tears down every mapping, handle table, dictionary entry, and pooled fiber
 * stack with `dawn_domain_destroy(d)`. Single-threaded programs never need to
 * call either: `dawn_dom` starts bound to `dawn_root_domain.head`. */
dawn_domain *dawn_domain_init(void) {
  dawn_domain *d = (dawn_domain *)dawn_sys_calloc(1, sizeof(dawn_domain));
  if (d == NULL) {
    fputs("dawn: out of memory allocating domain\n", stderr);
    exit(1);
  }
  d->head.domain_id = DAWN_ATOMIC_ADD_RELAXED(&dawn_domain_id_next, 1u);
#if !defined(__wasi__) && DAWN_CTL_FIBER
  d->stack_cur = &d->root_stack_state;
#endif
#if defined(__linux__) && !defined(__wasi__)
  d->net_next_gen = 1;
#endif
#if DAWN_SLAB_ACTIVE
  __atomic_fetch_add(&dawn_active_domains, 1u, __ATOMIC_RELEASE);
#endif
  dawn_dom = &d->head;
  return d;
}

void dawn_domain_destroy(dawn_domain *d) {
  if (d == NULL || d == &dawn_root_domain) {
    return;
  }
  dawn_domain_head *prev = dawn_dom;
  dawn_dom = &d->head;

  if (d->reactor_state != NULL) {
    void *rs = d->reactor_state;
    d->reactor_state = NULL;
    dawn_drop(rs);
  }

  if (d->dict_tab != NULL) {
    for (size_t i = 0; i < d->dict_cap; i++) {
      if (d->dict_tab[i].d != NULL) {
        dawn_free(d->dict_tab[i].d);
      }
    }
    dawn_free(d->dict_tab);
    d->dict_tab = NULL;
    d->dict_cap = 0;
    d->dict_used = 0;
  }

#ifndef __wasi__
#if DAWN_CTL_FIBER && !DAWN_FIBER_ASAN
  dawn_fiber_pool_drain();
#endif
  if (!d->ctl_dying && d->ctl_live != 0) {
    fflush(stdout);
    fprintf(stderr,
            "dawn: domain %u destroyed with %lld suspended continuation(s) still live\n",
            (unsigned)d->head.domain_id, (long long)d->ctl_live);
    abort();
  }
#endif

#if defined(__linux__) && !defined(__wasi__)
  if (d->net_table != NULL) {
    for (uint32_t i = 0; i < d->net_high; i++) {
      if (d->net_table[i].active && d->net_table[i].fd >= 0) {
        close(d->net_table[i].fd);
      }
    }
    dawn_sys_free(d->net_table);
    d->net_table = NULL;
  }
  if (d->net_free_stack != NULL) {
    dawn_sys_free(d->net_free_stack);
    d->net_free_stack = NULL;
  }
  d->net_cap = 0;
  d->net_high = 0;
  d->net_free_top = 0;
#endif

#ifdef __wasi__
  dawn_sys_free(d->wasi_owns);
  d->wasi_owns = NULL;
  d->wasi_own_len = 0;
  d->wasi_own_cap = 0;
#endif

  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.adt0_hits, d->head.adt0_hits);
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.adt0_missed, d->head.adt0_missed);
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.adt_reuse_taken, d->head.adt_reuse_taken);
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.adt_reuse_missed, d->head.adt_reuse_missed);
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.adt_steal_unique, d->head.adt_steal_unique);
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.adt_steal_shared, d->head.adt_steal_shared);
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.array_with_inplace, d->head.array_with_inplace);
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.array_with_copied, d->head.array_with_copied);
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.array_steal_taken, d->head.array_steal_taken);
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.array_steal_dup, d->head.array_steal_dup);
#ifdef DAWN_RC_CONTRACT
  DAWN_ATOMIC_ADD_RELAXED(&dawn_rc_stats_retired.adt_allocs, d->head.adt_allocs);
#endif

#if DAWN_SLAB_ACTIVE
  if (d->head.sl_span > 0) {
    dawn_domain_reg_remove(d->head.sl_lo);
    munmap((void *)d->head.sl_lo, d->head.sl_span);
    d->head.sl_lo = 0;
    d->head.sl_span = 0;
  }
  if (d->sl_grid != NULL) {
    munmap(d->sl_grid, (size_t)DAWN_SL_SLOTS * sizeof(dawn_sl_slab));
    d->sl_grid = NULL;
  }
#endif

  dawn_dom = (prev == &d->head) ? &dawn_root_domain.head : prev;
#if DAWN_SLAB_ACTIVE
  __atomic_fetch_sub(&dawn_active_domains, 1u, __ATOMIC_RELEASE);
#endif
  dawn_sys_free(d);
}

uint32_t dawn_domain_id(void) { return dawn_dom->domain_id; }
