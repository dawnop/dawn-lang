/* Multi-threaded share-nothing domain test for runtime/c/dawn_rt.{h,c}.
 *
 * Verifies Phase 2A domain isolation:
 *   1. Four concurrent POSIX threads each initialize an independent dawn_domain
 *      and run slab allocations, ADT reset/reuse, adt0 singletons, Arrays,
 *      trait dictionary interning, scope keys, ctl fibers (resume and discard),
 *      and per-domain epoll + TCP loopback traffic concurrently, across two
 *      create/destroy cycles (zero races under TSan, zero leaks under LSan).
 *   2. When DAWN_SLAB_ACTIVE is 1, freeing a slab pointer belonging to another
 *      live domain aborts loudly (tested in both root->worker and worker->root
 *      directions via fork).
 */

#define _POSIX_C_SOURCE 200809L

#include "dawn_rt.h"

#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include "unicode_stubs.h"

#define NTHREADS 4

static void die(const char *msg) {
  fprintf(stderr, "FAIL: %s\n", msg);
  exit(1);
}

#define CHECK(cond, msg) \
  do { \
    if (!(cond)) die(msg); \
  } while (0)

/* ---- ctl fiber helpers ------------------------------------------------- */

static void *ctl_arm_resume(dawn_clo *self, void *arg0, void *k, void *ev) {
  (void)self;
  int64_t v = dawn_peek_int(arg0);
  dawn_drop(arg0);
  dawn_clo *kc = (dawn_clo *)k;
  void *res = ((void *(*)(dawn_clo *, void *, void *))kc->fn)(
      kc, dawn_box_int(v + 10), ev);
  dawn_drop(k);
  return res;
}

static void *ctl_arm_discard(dawn_clo *self, void *arg0, void *k, void *ev) {
  (void)self;
  int64_t v = dawn_peek_int(arg0);
  dawn_drop(arg0);
  dawn_discard(k, ev);
  dawn_drop(k);
  dawn_drop(ev);
  return dawn_box_int(v + 99);
}

static void *ctl_rest_resume(dawn_clo *self, void *ev) {
  int64_t hid = self->caps[0].i;
  dawn_clo *arm = (dawn_clo *)self->caps[1].p;
  int64_t acc = 0;
  for (int64_t i = 0; i < 4; i++) {
    void *a = dawn_box_int(i + 1);
    void *args[1] = {a};
    void *got = dawn_ctl_yield(hid, arm, dawn_unit_box, 1, args);
    acc += dawn_peek_int(got);
    dawn_drop(got);
    dawn_drop(a);
  }
  dawn_drop(ev);
  return dawn_box_int(acc);
}

static void *ctl_rest_discard(dawn_clo *self, void *ev) {
  DAWN_OWN_FRAME(1);
  int64_t hid = self->caps[0].i;
  dawn_clo *arm = (dawn_clo *)self->caps[1].p;
  dawn_own[1] = dawn_str_copy("discarded-frame-payload", 23);
  void *a = dawn_box_int(7);
  void *args[1] = {a};
  void *got = dawn_ctl_yield(hid, arm, dawn_unit_box, 1, args);
  /* Unreachable when arm discards continuation. */
  dawn_drop(got);
  dawn_drop(a);
  dawn_drop(dawn_take(&dawn_own[1]));
  dawn_drop(ev);
  DAWN_RETURN(dawn_box_int(-1));
}

static void exercise_ctl(int64_t hid_base) {
  dawn_clo *arm_r = dawn_clo_new((void *)ctl_arm_resume, 0, 0);
  dawn_clo *arm_d = dawn_clo_new((void *)ctl_arm_discard, 0, 0);
  for (int i = 0; i < 40; i++) {
    int64_t hid = hid_base + i;
    dawn_clo *rest = dawn_clo_new((void *)ctl_rest_resume, 2, 2);
    rest->caps[0].i = hid;
    rest->caps[1].p = dawn_dup(arm_r);
    void *res = dawn_ctl_enter(hid, rest, dawn_unit_box);
    CHECK(dawn_peek_int(res) == 50, "ctl resume sum must equal 50");
    dawn_drop(res);
    dawn_drop(rest);
  }
  for (int i = 0; i < 10; i++) {
    int64_t hid = hid_base + 1000 + i;
    dawn_clo *rest = dawn_clo_new((void *)ctl_rest_discard, 2, 2);
    rest->caps[0].i = hid;
    rest->caps[1].p = dawn_dup(arm_d);
    void *res = dawn_ctl_enter(hid, rest, dawn_unit_box);
    CHECK(dawn_peek_int(res) == 106, "ctl discard result must equal 106");
    dawn_drop(res);
    dawn_drop(rest);
  }
  dawn_drop(arm_r);
  dawn_drop(arm_d);
}

#if defined(__linux__) && !defined(__wasi__)
static int64_t unwrap_ok_int(dawn_adt *res, const char *ctx) {
  CHECK(res != NULL && res->tag == DAWN_TAG_OK, ctx);
  int64_t v = dawn_peek_int(res->fields[0].p);
  dawn_drop(res);
  return v;
}

static void unwrap_ok_unit(dawn_adt *res, const char *ctx) {
  CHECK(res != NULL && res->tag == DAWN_TAG_OK, ctx);
  dawn_drop(res);
}

static void exercise_net(void) {
  int64_t poll_h = unwrap_ok_int(dawn_io_net_poll_create(), "net_poll_create");
  dawn_str *loop = dawn_str_copy("127.0.0.1", 9);
  int64_t lst_h = unwrap_ok_int(dawn_io_net_tcp_listen(loop, 0, false), "tcp_listen");
  int64_t port = unwrap_ok_int(dawn_io_net_tcp_local_port(lst_h), "tcp_local_port");
  CHECK(port > 0 && port <= 65535, "ephemeral port in range");

  unwrap_ok_unit(dawn_io_net_poll_ctl(poll_h, 1, lst_h, 1), "poll_ctl add listener");
  int64_t cli_raw = unwrap_ok_int(dawn_io_net_tcp_connect(loop, port), "tcp_connect");
  bool cli_pending = cli_raw < 0;
  int64_t cli_h = cli_pending ? -cli_raw : cli_raw;
  dawn_drop(loop);

  int64_t srv_h = -1;
  for (int tries = 0; tries < 50 && srv_h < 0; tries++) {
    dawn_adt *ev_res = dawn_io_net_poll_wait(poll_h, 8, 50);
    CHECK(ev_res != NULL && ev_res->tag == DAWN_TAG_OK, "poll_wait accept");
    dawn_drop(ev_res);
    dawn_adt *acc = dawn_io_net_accept(lst_h);
    if (acc->tag == DAWN_TAG_OK) {
      int64_t h = dawn_peek_int(acc->fields[0].p);
      if (h > 0) srv_h = h;
    }
    dawn_drop(acc);
  }
  CHECK(srv_h > 0, "accepted loopback client");

  /* Wait for non-blocking client connect completion when EINPROGRESS. */
  if (cli_pending) {
    unwrap_ok_unit(dawn_io_net_poll_ctl(poll_h, 1, cli_h, 2), "poll_ctl add client OUT");
    for (int tries = 0; tries < 50; tries++) {
      dawn_adt *ev_res = dawn_io_net_poll_wait(poll_h, 8, 50);
      dawn_drop(ev_res);
      dawn_adt *fin = dawn_io_net_connect_finish(cli_h);
      bool ok = fin->tag == DAWN_TAG_OK;
      dawn_drop(fin);
      if (ok) break;
    }
  }

  dawn_str *msg_s = dawn_str_copy("hello-domain-tls-payload-0123456789", 35);
  dawn_bytes *msg = dawn_bytes_utf8(msg_s);
  dawn_drop(msg_s);
  int64_t written = unwrap_ok_int(dawn_io_net_write(cli_h, msg, 0), "net_write");
  CHECK(written == 35, "wrote full payload");

  unwrap_ok_unit(dawn_io_net_poll_ctl(poll_h, 1, srv_h, 1), "poll_ctl add server IN");
  dawn_bytes *got = NULL;
  for (int tries = 0; tries < 50 && got == NULL; tries++) {
    dawn_adt *ev_res = dawn_io_net_poll_wait(poll_h, 8, 50);
    dawn_drop(ev_res);
    dawn_adt *rd = dawn_io_net_read(srv_h, 64);
    if (rd->tag == DAWN_TAG_OK) {
      dawn_adt *opt = (dawn_adt *)rd->fields[0].p;
      if (opt->tag == DAWN_TAG_SOME) {
        got = (dawn_bytes *)dawn_dup(opt->fields[0].p);
      }
    }
    dawn_drop(rd);
  }
  CHECK(got != NULL && dawn_bytes_eq(got, msg), "received exact payload");
  dawn_drop(got);
  dawn_drop(msg);

  unwrap_ok_unit(dawn_io_net_close(cli_h), "close cli");
  unwrap_ok_unit(dawn_io_net_close(srv_h), "close srv");
  unwrap_ok_unit(dawn_io_net_close(lst_h), "close lst");
  unwrap_ok_unit(dawn_io_net_close(poll_h), "close poll");
}
#endif

typedef struct {
  int idx;
  pthread_barrier_t *bar;
  uint32_t observed_id;
  dawn_dict *dict_ptr;
} worker_arg;

static const dawn_dict test_dict_tmpl = {.nslots = 1, .slots = {NULL}, .nargs = 0};
static dawn_dict test_dict_arg_a = {.nslots = 1, .slots = {NULL}, .nargs = 0};
static dawn_dict test_dict_arg_b = {.nslots = 1, .slots = {NULL}, .nargs = 0};

static void *worker_fn(void *raw) {
  worker_arg *wa = (worker_arg *)raw;
  dawn_domain *d = dawn_domain_init();
  uint32_t did = dawn_domain_id();
  CHECK(did >= 1, "worker domain id must be >= 1");
  wa->observed_id = did;

  pthread_barrier_wait(wa->bar);

  /* 1. Scope keys start independently at 1 per domain. */
  CHECK(dawn_scope_new_key() == 1, "first scope key in domain must be 1");
  CHECK(dawn_scope_new_key() == 2, "second scope key in domain must be 2");

  /* 2. Slab + ADT + reuse + adt0 + strings. */
  dawn_adt *head = dawn_adt0(0);
  for (int i = 0; i < 1000; i++) {
    dawn_adt *n = dawn_adt_new(1, 2, 2);
    n->fields[0].i = (int64_t)i + (int64_t)wa->idx * 10000;
    n->fields[1].p = head;
    head = n;
  }
  int64_t count = 0;
  while (head->tag == 1) {
    dawn_adt *next = (dawn_adt *)dawn_dup(head->fields[1].p);
    dawn_adt *tok = dawn_adt_reset(head);
    dawn_adt *rebuilt = dawn_adt_reuse(tok, 2, 2, 0);
    rebuilt->fields[0].i = count;
    rebuilt->fields[1].i = count + 1;
    dawn_drop(rebuilt);
    head = next;
    count++;
  }
  CHECK(count == 1000, "walked 1000 ADT nodes");
  dawn_drop(head);

  /* 3. Arrays: push, in-place with, steal. */
  dawn_array *arr = dawn_array_new();
  for (int i = 0; i < 128; i++) {
    arr = dawn_array_push_own(arr, dawn_box_int((int64_t)i));
  }
  for (int i = 0; i < 128; i++) {
    void *stolen = dawn_array_steal(arr, i);
    int64_t v = dawn_peek_int(stolen);
    dawn_drop(stolen);
    arr = dawn_array_with(arr, i, dawn_box_int(v * 2));
  }
  CHECK(dawn_peek_int(dawn_array_get(arr, 127)) == 254, "array value mismatch");
  dawn_drop(arr);

  /* 4. Per-domain trait dictionary interning. */
  dawn_dict *d1 = dawn_dict_new(&test_dict_tmpl, 2, &test_dict_arg_a, &test_dict_arg_b);
  dawn_dict *d2 = dawn_dict_new(&test_dict_tmpl, 2, &test_dict_arg_a, &test_dict_arg_b);
  CHECK(d1 == d2, "same-domain dict interning must deduplicate");
  wa->dict_ptr = d1;

  /* 5. User-space ctl fibers (or pthread fallback under TSan). */
  exercise_ctl((int64_t)(wa->idx + 1) * 100000);

  /* 6. Per-domain epoll + TCP loopback. */
#if defined(__linux__) && !defined(__wasi__)
  exercise_net();
#endif

  /* 7. Per-domain RC counters populated independently. */
  CHECK(dawn_adt0_hits >= 1, "domain adt0_hits incremented");
  CHECK(dawn_adt_reuse_taken >= 1000, "domain adt_reuse_taken incremented");
  CHECK(dawn_array_with_inplace >= 128, "domain array_with_inplace incremented");
  CHECK(dawn_array_steal_taken >= 128, "domain array_steal_taken incremented");

  /* Synchronize before destroying so dict_ptr comparison sees live unique domains. */
  pthread_barrier_wait(wa->bar);

  dawn_domain_destroy(d);
  CHECK(dawn_domain_id() == 0, "domain id resets to root after destroy");
  return NULL;
}

#if DAWN_SLAB_ACTIVE
typedef struct {
  void *foreign_ptr;
  pthread_mutex_t mu;
  pthread_cond_t cv;
  int ready;
  int done;
} foreign_free_ctx;

static void *worker_free_root_ptr(void *raw) {
  foreign_free_ctx *ctx = (foreign_free_ctx *)raw;
  dawn_domain *d = dawn_domain_init();
  CHECK(!dawn_slab_owns(ctx->foreign_ptr), "worker must not own root slab ptr");
  /* Must abort loudly via dawn_domain_check_foreign_free. */
  dawn_free(ctx->foreign_ptr);
  dawn_domain_destroy(d);
  return NULL;
}

static void *worker_alloc_and_hold(void *raw) {
  foreign_free_ctx *ctx = (foreign_free_ctx *)raw;
  dawn_domain *d = dawn_domain_init();
  dawn_str *s = dawn_str_copy("worker-owned-slab-block", 23);
  CHECK(dawn_slab_owns(s), "worker string must live in worker slab");
  pthread_mutex_lock(&ctx->mu);
  ctx->foreign_ptr = s;
  ctx->ready = 1;
  pthread_cond_signal(&ctx->cv);
  while (!ctx->done) pthread_cond_wait(&ctx->cv, &ctx->mu);
  pthread_mutex_unlock(&ctx->mu);
  dawn_drop(s);
  dawn_domain_destroy(d);
  return NULL;
}

static void run_cross_domain_death_tests(void) {
  /* Case A: worker frees a root-domain slab pointer -> SIGABRT. */
  {
    pid_t pid = fork();
    CHECK(pid >= 0, "fork case A");
    if (pid == 0) {
      /* Close stderr so expected abort diagnostic stays quiet in test output. */
      if (freopen("/dev/null", "w", stderr) == NULL) {}
      dawn_str *s = dawn_str_copy("root-owned-slab-block", 21);
      CHECK(dawn_slab_owns(s), "root string must live in root slab");
      foreign_free_ctx ctx = {.foreign_ptr = s};
      pthread_t th;
      CHECK(pthread_create(&th, NULL, worker_free_root_ptr, &ctx) == 0, "create th A");
      pthread_join(th, NULL);
      _exit(0);
    }
    int st = 0;
    CHECK(waitpid(pid, &st, 0) == pid, "waitpid case A");
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT,
          "cross-domain dawn_free root->worker must abort with SIGABRT");
  }

  /* Case B: root frees a live worker-domain slab pointer -> SIGABRT. */
  {
    pid_t pid = fork();
    CHECK(pid >= 0, "fork case B");
    if (pid == 0) {
      if (freopen("/dev/null", "w", stderr) == NULL) {}
      foreign_free_ctx ctx;
      memset(&ctx, 0, sizeof ctx);
      pthread_mutex_init(&ctx.mu, NULL);
      pthread_cond_init(&ctx.cv, NULL);
      pthread_t th;
      CHECK(pthread_create(&th, NULL, worker_alloc_and_hold, &ctx) == 0, "create th B");
      pthread_mutex_lock(&ctx.mu);
      while (!ctx.ready) pthread_cond_wait(&ctx.cv, &ctx.mu);
      void *p = ctx.foreign_ptr;
      pthread_mutex_unlock(&ctx.mu);
      CHECK(!dawn_slab_owns(p), "root must not own worker slab ptr");
      dawn_free(p);
      _exit(0);
    }
    int st = 0;
    CHECK(waitpid(pid, &st, 0) == pid, "waitpid case B");
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT,
          "cross-domain dawn_free worker->root must abort with SIGABRT");
  }
}
#endif

int main(int argc, char **argv) {
  dawn_rt_init(argc, argv);
  CHECK(dawn_domain_id() == 0, "initial domain id must be 0");

  /* Root domain smoke before workers. */
  dawn_str *pre = dawn_str_copy("root-before", 11);
  CHECK(pre->len == 11, "root pre-alloc ok");
  dawn_drop(pre);

  for (int cycle = 0; cycle < 2; cycle++) {
    pthread_barrier_t bar;
    CHECK(pthread_barrier_init(&bar, NULL, NTHREADS) == 0, "barrier init");
    pthread_t threads[NTHREADS];
    worker_arg args[NTHREADS];
    for (int i = 0; i < NTHREADS; i++) {
      args[i].idx = i;
      args[i].bar = &bar;
      args[i].observed_id = 0;
      args[i].dict_ptr = NULL;
      CHECK(pthread_create(&threads[i], NULL, worker_fn, &args[i]) == 0,
            "pthread_create worker");
    }
    for (int i = 0; i < NTHREADS; i++) {
      CHECK(pthread_join(threads[i], NULL) == 0, "pthread_join worker");
    }
    pthread_barrier_destroy(&bar);

    for (int i = 0; i < NTHREADS; i++) {
      for (int j = i + 1; j < NTHREADS; j++) {
        CHECK(args[i].observed_id != args[j].observed_id,
              "domain ids must be unique across threads");
        CHECK(args[i].dict_ptr != args[j].dict_ptr,
              "per-domain dict pointers must not be shared across domains");
      }
    }
  }

#if DAWN_SLAB_ACTIVE
  run_cross_domain_death_tests();
#endif

  /* Root domain smoke after workers. */
  dawn_str *post = dawn_str_copy("root-after", 10);
  CHECK(post->len == 10, "root post-alloc ok");
  dawn_drop(post);
  CHECK(dawn_domain_id() == 0, "root domain id intact");

  puts("domain_tls_test: ok");
  return 0;
}
