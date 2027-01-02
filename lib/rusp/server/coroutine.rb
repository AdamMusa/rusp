# C coroutines: the event loop's unit of concurrency.
#
# A coroutine is a C stack of its own and a saved stack pointer, switched
# by a few lines of assembly (the callee-saved registers and sp, nothing
# else: no system call, no signal mask). Ruby code runs on it as on any
# other stack; where it would wait (a database answer, a timer, a channel)
# it parks, and the loop runs its other connections until something wakes
# it. Parked requests (lib/rusp/server/park.rb), Live streams
# (lib/rusp/controller/streaming.rb) and Rusp::Task run on them.
#
# Stacks are mmap'd with a PROT_NONE guard below them and kept in a pool:
# a finished coroutine's stack goes back warm and the next spawn takes it
# without a system call. A stack is virtual space until touched, so what a
# parked coroutine costs is the depth it reached (a page or two), not the
# size of the mapping. While a coroutine runs, the thread's stack bounds
# (sp_thread_stack_lo/hi) are its own: a recursion that runs into the
# guard raises SystemStackError inside the coroutine (Spinel's fault
# handler reads those bounds), the allocator's headroom check measures the
# right stack, and backtraces stop at the coroutine's first frame.
#
# A switch carries what Spinel keeps per stack, as its own fibers do:
#   * the GC's shadow root stack: each coroutine has its own, from index 0,
#     saved and loaded at each switch -- a parking coroutine's in its own
#     park frame, so they travel with its stack copy; while it is parked a
#     GC hook marks them (and the loop's, while a coroutine runs);
#   * the exception context: armed rescue/ensure handlers, catch and
#     break scopes, the proc-return chain. A park with only its base
#     handler and the frames above it armed (the rule) keeps those frames
#     in its park frame too, and its base handler is its run stack's; any
#     other takes Spinel's sp_exc_ctx save/load.
# In a batch (rusp_co_run) a parking coroutine hands the stack straight to
# the next ready one: a hop through a channel is one switch, not two.
# Nothing is switched inside an FFI call that borrows a String's buffer:
# park and resume take no String, so no C code ever holds one across a
# switch and Spinel's FFI string arguments stay uncopied (a Fiber.new or
# an ffi_callback in the program would make Spinel copy every one).
#
# Entering Ruby on a fresh stack: the trampoline calls Rusp.co_entry(slot)
# (or, for a Rusp.spawn block and a Rusp::Task, co_entry_spawn and
# co_entry_task) directly, by the C names Spinel gives them
# (sp_Rusp_s_co_entry...), declared below with the signature Spinel
# generates for them. If such a name or
# signature ever changes the program does not compile (a conflicting or
# missing definition), so it can never misbehave at run time;
# test/coroutine_feature_test.rb builds it on every run.
#
# Threaded builds (RUSP_THREADS > 1 runs loops on Spinel's threads, whose
# roots and handlers are per thread and published at safepoints) keep the
# Enumerator stacks: Rusp::Co.on? is false there, as with RUSP_CO=0.
module Rusp
  # Raised at a coroutine's park point when it is cancelled
  # (Rusp::Task#cancel) or its wait times out; ensure blocks run.
  class Cancelled < StandardError; end
  # What a cancel raises: one object, a sentinel like Go's
  # context.Canceled (on Spinel making an exception and its message is
  # most of a raise: a supervisor restarting 1,000 children raises it
  # 1,000 times). A timed-out wait raises its own, with the time.
  CANCEL = Cancelled.new("cancelled")
  # A push to a closed channel, or a wait off any coroutine.
  class TaskChannelError < StandardError; end

  module Co
    ffi_source <<-C
      #include <sys/mman.h>
      #include <inttypes.h>
      #include <string.h>
      #include <stdlib.h>
      #include <stdint.h>
      #include <unistd.h>
      #include <time.h>
      #include <fcntl.h>
      #include <errno.h>

      /* What preemption calls (the hook below; lib/rusp/server/park.rb
         sets it). */
      void (*rusp_co_preempt_fn)(void);

      /* The Ruby method every coroutine starts in (Rusp.co_entry below).
         Spinel names a module's singleton method sp_<Module>_s_<name> and
         gives this one an Integer in and nothing out (its value is never
         used); a mismatch is a compile error here, never a wrong call. */
      static void sp_Rusp_s_co_entry(sp_int lv_slot);
      static void sp_Rusp_s_co_entry_spawn(sp_int lv_slot);
      static void sp_Rusp_s_co_entry_task(sp_int lv_slot);
      static void sp_Rusp_s_co_entry_runner(sp_int lv_slot);

      intptr_t rusp_co_clock_ms(void) {
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        return (intptr_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
      }

      #ifndef SP_THREADS
      #define RUSP_CO_OK 1
      #else
      #define RUSP_CO_OK 0
      #endif

      #if RUSP_CO_OK && (defined(__aarch64__) || defined(__x86_64__)) && (!defined(_WIN32) || defined(__x86_64__))
      #ifdef _WIN32
      #include <windows.h>
      #endif

      void *sp_exc_ctx_new(void);
      void sp_exc_ctx_free(void *p);
      void sp_exc_ctx_save(void *p);
      void sp_exc_ctx_load(void *p);
      void sp_exc_ctx_mark(void *p);
      void sp_exc_arm(jmp_buf b);
      void sp_exc_disarm(void);
      const char *sp_exc_cur_cls(void);
      const char *sp_exc_cur_msg(void);

      /* ---- the switch -------------------------------------------------------
         rusp_co_swap(save, to): pushes the callee-saved registers on the
         running stack, stores sp in *save, loads `to` as sp, pops that
         stack's registers and returns into it. A fresh stack is primed so
         its first switch "returns" into rusp_co_boot. */
      #define RUSP_CO_STR_(x) #x
      #define RUSP_CO_STR(x) RUSP_CO_STR_(x)
      #ifdef __USER_LABEL_PREFIX__
      #define RUSP_CO_SYM RUSP_CO_STR(__USER_LABEL_PREFIX__) "rusp_co_swap"
      #else
      #define RUSP_CO_SYM "rusp_co_swap"
      #endif
      /* The switch is assembled into .text and the section the compiler was
         in is put back after it (ELF: .pushsection/.popsection): a top-level
         asm that leaves the compiler in another section breaks the debug
         line labels of what follows under -g (GNU as: "leb128 operand is an
         undefined symbol: .LVU..."), as Fluxpinel compiles ffi_sources. */
      #ifdef __APPLE__
      #define RUSP_CO_HIDE ".private_extern " RUSP_CO_SYM "\\n"
      #define RUSP_CO_TYPE ""
      #define RUSP_CO_TEXT ".text\\n"
      #define RUSP_CO_END ""
      #elif defined(_WIN32)
      #define RUSP_CO_HIDE ""
      #define RUSP_CO_TYPE ".def " RUSP_CO_SYM "; .scl 2; .type 32; .endef\\n"
      #define RUSP_CO_TEXT ".text\\n" /* (COFF: no section stack) */
      #define RUSP_CO_END ""
      #else
      #define RUSP_CO_HIDE ".hidden " RUSP_CO_SYM "\\n"
      #define RUSP_CO_TYPE ".type " RUSP_CO_SYM ", @function\\n"
      #define RUSP_CO_TEXT ".pushsection .text\\n"
      #define RUSP_CO_END ".popsection\\n"
      #endif
      void rusp_co_swap(void **save, void *to);
      #if defined(__aarch64__)
      __asm__(RUSP_CO_TEXT ".p2align 2\\n.globl " RUSP_CO_SYM "\\n" RUSP_CO_HIDE RUSP_CO_TYPE RUSP_CO_SYM ":\\n"
              "  sub sp, sp, #160\\n"
              "  stp x19, x20, [sp, #0]\\n"
              "  stp x21, x22, [sp, #16]\\n"
              "  stp x23, x24, [sp, #32]\\n"
              "  stp x25, x26, [sp, #48]\\n"
              "  stp x27, x28, [sp, #64]\\n"
              "  stp x29, x30, [sp, #80]\\n"
              "  stp d8, d9, [sp, #96]\\n"
              "  stp d10, d11, [sp, #112]\\n"
              "  stp d12, d13, [sp, #128]\\n"
              "  stp d14, d15, [sp, #144]\\n"
              "  mov x9, sp\\n"
              "  str x9, [x0]\\n"
              "  mov sp, x1\\n"
              "  ldp x19, x20, [sp, #0]\\n"
              "  ldp x21, x22, [sp, #16]\\n"
              "  ldp x23, x24, [sp, #32]\\n"
              "  ldp x25, x26, [sp, #48]\\n"
              "  ldp x27, x28, [sp, #64]\\n"
              "  ldp x29, x30, [sp, #80]\\n"
              "  ldp d8, d9, [sp, #96]\\n"
              "  ldp d10, d11, [sp, #112]\\n"
              "  ldp d12, d13, [sp, #128]\\n"
              "  ldp d14, d15, [sp, #144]\\n"
              "  add sp, sp, #160\\n"
              "  ret\\n" RUSP_CO_END);
      #elif defined(_WIN32)
      /* Windows x64: save in (rcx), to in rdx; the callee-saved set is rbx,
         rbp, rdi, rsi, r12..r15 and xmm6..xmm15, and the running stack's
         bounds live in the TEB (StackBase gs:0x08, StackLimit gs:0x10,
         DeallocationStack gs:0x1478), which the memory manager and the
         unwinder read: each stack carries its own, so a coroutine's stack
         is, to Windows, the thread's stack while it runs. The frame, from
         the saved sp up: DeallocationStack, StackLimit, StackBase, xmm6..15
         (160 bytes), r15 r14 r13 r12 rsi rdi rbx rbp, the return address. */
      __asm__(RUSP_CO_TEXT ".p2align 4\\n.globl " RUSP_CO_SYM "\\n" RUSP_CO_HIDE RUSP_CO_TYPE RUSP_CO_SYM ":\\n"
              "  pushq %rbp\\n  pushq %rbx\\n  pushq %rdi\\n  pushq %rsi\\n"
              "  pushq %r12\\n  pushq %r13\\n  pushq %r14\\n  pushq %r15\\n"
              "  subq $160, %rsp\\n"
              "  movups %xmm6, 0(%rsp)\\n  movups %xmm7, 16(%rsp)\\n"
              "  movups %xmm8, 32(%rsp)\\n  movups %xmm9, 48(%rsp)\\n"
              "  movups %xmm10, 64(%rsp)\\n  movups %xmm11, 80(%rsp)\\n"
              "  movups %xmm12, 96(%rsp)\\n  movups %xmm13, 112(%rsp)\\n"
              "  movups %xmm14, 128(%rsp)\\n  movups %xmm15, 144(%rsp)\\n"
              "  pushq %gs:0x08\\n  pushq %gs:0x10\\n  pushq %gs:0x1478\\n"
              "  movq %rsp, (%rcx)\\n"
              "  movq %rdx, %rsp\\n"
              "  popq %gs:0x1478\\n  popq %gs:0x10\\n  popq %gs:0x08\\n"
              "  movups 0(%rsp), %xmm6\\n  movups 16(%rsp), %xmm7\\n"
              "  movups 32(%rsp), %xmm8\\n  movups 48(%rsp), %xmm9\\n"
              "  movups 64(%rsp), %xmm10\\n  movups 80(%rsp), %xmm11\\n"
              "  movups 96(%rsp), %xmm12\\n  movups 112(%rsp), %xmm13\\n"
              "  movups 128(%rsp), %xmm14\\n  movups 144(%rsp), %xmm15\\n"
              "  addq $160, %rsp\\n"
              "  popq %r15\\n  popq %r14\\n  popq %r13\\n  popq %r12\\n"
              "  popq %rsi\\n  popq %rdi\\n  popq %rbx\\n  popq %rbp\\n"
              "  ret\\n" RUSP_CO_END);
      #else
      __asm__(RUSP_CO_TEXT ".p2align 4\\n.globl " RUSP_CO_SYM "\\n" RUSP_CO_HIDE RUSP_CO_TYPE RUSP_CO_SYM ":\\n"
              "  pushq %rbp\\n"
              "  pushq %rbx\\n"
              "  pushq %r12\\n"
              "  pushq %r13\\n"
              "  pushq %r14\\n"
              "  pushq %r15\\n"
              "  movq %rsp, (%rdi)\\n"
              "  movq %rsi, %rsp\\n"
              "  popq %r15\\n"
              "  popq %r14\\n"
              "  popq %r13\\n"
              "  popq %r12\\n"
              "  popq %rbx\\n"
              "  popq %rbp\\n"
              "  ret\\n" RUSP_CO_END);
      #endif

      enum { CO_FREE = 0, CO_FRESH = 1, CO_RUNNING = 2, CO_PARKED = 3, CO_DONE = 4, CO_FAILED = 5 };
      /* why a park ended (rusp_co_park's answer) */
      enum { CO_WOKEN = 1, CO_CANCELLED = 2, CO_TIMEDOUT = 3 };

      /* A coroutine, 96 bytes. What a parked one keeps besides is on its own
         stack, in its park frame -- its shadow roots and the handler frames
         it had armed above its base handler (rusp_co_park_c) -- so it
         travels with the copy of the stack it used once evicted from its run
         stack; a Spinel exception context only when it parked with more set
         (a catch, a break in flight, an exception being handled...). */
      typedef struct rusp_co {
        void *sp;                   /* saved stack pointer while not running */
        void ***roots;              /* its shadow roots while not running: on its stack (nroots of them),
                                       or a buffer of its own (roots_heap) */
        void *exc;                  /* its exception context when not plain (NULL until one is needed) */
        union {
          struct rusp_co *resumer;  /* who resumed it (NULL: the loop) */
          struct rusp_co *next_free; /* the pool's link, while free */
        };
        char *save;                 /* compact: the copy of what it used, from its sp to the run stack's top */
        char *map;                  /* its own mapping (guard first; NULL: none) */
        union {
          intptr_t wake_at;         /* its timer's deadline (ms), 0: none (while parked) */
          char *err;                /* class of an exception that escaped it (malloc'd; once failed, has_err) */
        };
        int id;                     /* its handle: index in rusp_co_tab */
        int slot;                   /* the Ruby job it runs (its kind's entry's argument) */
        int gen;                    /* bumped at each park: stale timers and wakes are ignored */
        int nroots;
        unsigned saved, save_cap;   /* bytes in the copy, and allocated */
        short rs;                   /* its run stack (its frames' addresses are that stack's; -1: none) */
        unsigned char state;
        unsigned char why;          /* what ended its park */
        unsigned char queued;       /* on a ready queue */
        unsigned char cancel;       /* cancel requested: its park answers CO_CANCELLED */
        unsigned char external;     /* resumed by its owner (a parked request's loop), not rusp_co_run */
        unsigned char compact;      /* runs on a shared run stack */
        unsigned char resident;     /* parked with its frames still in place there (no copy yet) */
        unsigned char gc_marks;     /* collections that marked it since it last ran (2: skipped by minor ones) */
        unsigned char xplain;       /* parked plain: its base handler, xn frames above it, nothing else (rusp_co_park_c) */
        unsigned char xn;           /* those frames, kept after its roots */
        unsigned char kind;         /* which Ruby entry it starts in (rusp_co_entries) */
        unsigned char has_err;      /* err is set */
        unsigned char roots_heap;   /* roots is a malloc'd buffer (too many for its stack) */
      } rusp_co;
      /* A handler frame above the base, as a plain park keeps it */
      typedef struct { jmp_buf jb; const char *msg, *cls; void *obj; int recur_mark, root_mark, rescue_mark; } rusp_co_xframe;
      #define RUSP_CO_XFRAMES(c) ((rusp_co_xframe *)((char *)(c)->roots + (((size_t)(c)->nroots * sizeof(void **) + 15) & ~(size_t)15)))
      /* (roots kept on the parking coroutine's stack up to this many; past it, a buffer) */
      #define RUSP_CO_STACK_ROOTS 4096

      static rusp_co **rusp_co_tab;           /* by handle */
      static intptr_t rusp_co_n, rusp_co_cap;     /* handles made, table size */
      static rusp_co *rusp_co_pool;           /* finished, stack kept */
      static intptr_t rusp_co_pooled, rusp_co_pool_max = 64;
      static size_t rusp_co_stack = 256 * 1024, rusp_co_guard = 64 * 1024;
      static rusp_co *rusp_co_cur;            /* running (NULL: the loop) */
      static rusp_co *rusp_co_last;           /* the one that last handed back to its resumer (rusp_co_resume's answer is its) */
      static void *rusp_co_home_sp;           /* the loop's sp while a coroutine runs */
      static char *rusp_co_home_lo, *rusp_co_home_hi; /* the loop's stack bounds, while a coroutine runs */
      static void ***rusp_co_home_roots; static int rusp_co_home_nroots, rusp_co_home_rcap;
      static void *rusp_co_home_exc;          /* the loop's exception context while a coroutine runs */
      static int rusp_co_ready_flag;          /* initialised and usable */
      static intptr_t rusp_co_live, rusp_co_parked, rusp_co_mapped, rusp_co_spawns, rusp_co_switches, rusp_co_peak;
      static void (*rusp_co_prev_hook)(void);
      #ifdef SP_POLL_TICK
      /* preemption (below): on, and the poll budget a request's coroutine
         is resumed with at most */
      static int rusp_co_pre_on, rusp_co_pre_every = 64;
      #endif
      /* Compact parking (the default; RUSP_CO_COMPACT=0 gives every
         coroutine a stack of its own): a coroutine resumed from the loop
         runs on one shared run stack; when it parks, the bytes it
         used (its sp to the stack's top) are copied out and the run stack
         is free for the next one, which is copied back in at the same
         addresses when resumed. A parked coroutine then costs what it
         used, not a page or more of stack. */
      static int rusp_co_compact_on;
      static size_t rusp_co_run_size = 1024 * 1024;
      /* Run stacks, mapped as needed up to RUSP_CO_RUN_STACKS (64): a
         parked coroutine's frames stay where they are until its stack is
         wanted by another coroutine, and only then are they copied out
         (evicted). Up to that many coroutines switch with no copy at all
         (a request and its task, a ring of stages); past it, the one to
         evict is found by a clock hand, and a parked coroutine costs only
         its copy. A resident one costs the stack pages it touched (one, as
         a rule). */
      /* jb: the base handler of the coroutines that start on it. Each starts
         at the same address there, so one buffer serves them all: a
         coroutine that parks holding only it keeps no context (xplain). */
      typedef struct { char *lo, *hi; rusp_co *owner; unsigned char ref, listed; jmp_buf jb; } rusp_co_rs_t;
      static rusp_co_rs_t *rusp_co_rss;
      static int rusp_co_nrs, rusp_co_rs_max = 64, rusp_co_rs_hand;
      static int *rusp_co_rs_free; static int rusp_co_rs_nfree; /* stacks with no coroutine bound */
      static intptr_t rusp_co_saved_bytes;        /* in all copies of parked coroutines */
      /* A batch (rusp_co_run): coroutines resumed one after another from the
         loop hand the runtime's state straight to each other; the loop's own
         roots and handlers, saved at the first, are put back once, at the
         end (home_stale: the globals hold the last coroutine's, already
         saved). Nothing that can collect runs in between. */
      static int rusp_co_batch, rusp_co_home_stale;
      /* resumes a batch may still make (its budget), direct switches included */
      static intptr_t rusp_co_run_left;
      /* The run stack whose base handler sp_exc_stack[0] holds now (-1: not one's) */
      static int rusp_co_slot0 = -1;
      static void *rusp_co_root_fiber;        /* sp_fiber_worker_root(): code on it may switch */
      static int rusp_co_dump_frames = -1;    /* RUSP_CO_FRAMES=n: the frames of the first n parks, to stderr */

      /* ---- shadow roots ------------------------------------------------------ */
      static void rusp_co_roots_save(void ****buf, int *n, int *cap) {
        int total = sp_gc_nroots;
        if (*cap < total) {
          int nc = total < 8 ? 8 : total;
          void ***nb = (void ***)realloc(*buf, sizeof(void **) * (size_t)nc);
          if (!nb) { fputs("rusp: out of memory (coroutine roots)\\n", stderr); _exit(70); }
          *buf = nb; *cap = nc;
        }
        int n1 = total < SP_GC_STACK_MAX ? total : SP_GC_STACK_MAX;
        if (n1 > 0) memcpy(*buf, sp_gc_roots, sizeof(void **) * (size_t)n1);
        if (total > n1) memcpy(*buf + n1, sp_gc_roots_ext, sizeof(void **) * (size_t)(total - n1));
        *n = total;
      }
      static void rusp_co_roots_load(void ***buf, int n) {
        int n1 = n < SP_GC_STACK_MAX ? n : SP_GC_STACK_MAX;
        if (n1 > 0) memcpy(sp_gc_roots, buf, sizeof(void **) * (size_t)n1);
        if (n > n1) {
          if (!sp_gc_roots_ext_reserve(n)) { fputs("rusp: out of memory (coroutine roots)\\n", stderr); _exit(70); }
          memcpy(sp_gc_roots_ext, buf + n1, sizeof(void **) * (size_t)(n - n1));
        }
        sp_gc_nroots = n;
      }
      /* (a few roots, the rule at a park: copied in line, no loop or call) */
      #define RUSP_CO_COPY8(dst, src, n) do { switch (n) { \
          case 8: (dst)[7] = (src)[7]; /* FALLTHRU */ case 7: (dst)[6] = (src)[6]; /* FALLTHRU */ \
          case 6: (dst)[5] = (src)[5]; /* FALLTHRU */ case 5: (dst)[4] = (src)[4]; /* FALLTHRU */ \
          case 4: (dst)[3] = (src)[3]; /* FALLTHRU */ case 3: (dst)[2] = (src)[2]; /* FALLTHRU */ \
          case 2: (dst)[1] = (src)[1]; /* FALLTHRU */ case 1: (dst)[0] = (src)[0]; /* FALLTHRU */ \
          default: break; } } while (0)
      static inline void rusp_co_roots_in(rusp_co *c) {
        int n = c->nroots;
        if (n <= 8 && n <= SP_GC_STACK_MAX) { RUSP_CO_COPY8(sp_gc_roots, c->roots, n); sp_gc_nroots = n; }
        else if (n <= SP_GC_STACK_MAX) { memcpy(sp_gc_roots, c->roots, sizeof(void **) * (size_t)n); sp_gc_nroots = n; }
        else rusp_co_roots_load(c->roots, n);
      }
      /* The running coroutine's roots into buf (n = sp_gc_nroots of them) */
      static inline void rusp_co_roots_copy(void ***buf, int n) {
        if (n <= 8 && n <= SP_GC_STACK_MAX) { RUSP_CO_COPY8(buf, sp_gc_roots, n); return; }
        int n1 = n < SP_GC_STACK_MAX ? n : SP_GC_STACK_MAX;
        memcpy(buf, sp_gc_roots, sizeof(void **) * (size_t)n1);
        if (n > n1) memcpy(buf + n1, sp_gc_roots_ext, sizeof(void **) * (size_t)(n - n1));
      }
      static void rusp_co_roots_mark(void ***buf, int n) {
        for (int i = 0; i < n; i++) {
          void **e = buf[i];
          if ((uintptr_t)e & (uintptr_t)3) sp_gc_mark_root_entry(e);
          else { void *o = *e; if (o) sp_gc_mark(o); }
        }
      }
      /* A compact coroutine's roots while it is parked: they point into the
         run stack, whose bytes are in its copy -- each address in
         [lo, hi) is read at the same offset in the copy. */
      static char *rusp_co_tr_lo, *rusp_co_tr_hi, *rusp_co_tr_copy;
      static inline void *rusp_co_tr(const void *p) {
        const char *q = (const char *)p;
        return (q >= rusp_co_tr_lo && q < rusp_co_tr_hi) ? (void *)(rusp_co_tr_copy + (q - rusp_co_tr_lo)) : (void *)q;
      }
      static void rusp_co_mark_flat_tr(void **e) {
        uintptr_t u = (uintptr_t)e;
        if (u & (uintptr_t)1) sp_mark_rbval(*(sp_RbVal *)rusp_co_tr((void *)(u & ~(uintptr_t)1)));
        else if (u & (uintptr_t)2) {
          const char *str = *(const char **)rusp_co_tr((void *)(u & ~(uintptr_t)2));
          if (str) sp_mark_string((const char *)rusp_co_tr(str));
        } else {
          void *o = *(void **)rusp_co_tr(e);
          if (o) sp_gc_mark(rusp_co_tr(o));
        }
      }
      static void rusp_co_mark_parked_compact(rusp_co *c) {
        rusp_co_tr_lo = (char *)c->sp; rusp_co_tr_hi = (char *)c->sp + c->saved; rusp_co_tr_copy = c->save;
        void ***rb = c->roots_heap ? c->roots : (void ***)rusp_co_tr(c->roots);
        for (int i = 0; i < c->nroots; i++) {
          void **e = rb[i];
          uintptr_t u = (uintptr_t)e;
          if ((u & (uintptr_t)3) == (uintptr_t)3) {
            const sp_gc_frame_hdr *h = (const sp_gc_frame_hdr *)rusp_co_tr((void *)(u & ~(uintptr_t)3));
            const sp_RbVal *v = (const sp_RbVal *)(h + 1);
            for (int k = 0; k < h->nv; k++) sp_mark_rbval(v[k]);
            void **const *pp = (void **const *)(v + h->nv);
            for (int k = 0; k < h->np; k++) if (pp[k]) rusp_co_mark_flat_tr(pp[k]);
          } else rusp_co_mark_flat_tr(e);
        }
        /* its exception context: the objects its handlers carry, and the
           proc-return chain, whose nodes are on its (copied) stack */
        if (c->xplain && c->xn) {
          const rusp_co_xframe *xf = (const rusp_co_xframe *)rusp_co_tr(RUSP_CO_XFRAMES(c));
          for (int i = 0; i < c->xn; i++) if (xf[i].obj) sp_gc_mark(xf[i].obj);
        }
        sp_exc_ctx_t *x = c->xplain ? NULL : (sp_exc_ctx_t *)c->exc;
        if (x && !x->live) {
          for (int i = 0; i < x->en; i++) if (x->ef[i].obj) sp_gc_mark(x->ef[i].obj);
          for (sp_proc_home *ph = x->prhead; ph; ) {
            sp_proc_home *t = (sp_proc_home *)rusp_co_tr(ph);
            sp_mark_rbval(t->val);
            ph = t->prev;
          }
        }
        rusp_co_tr_lo = rusp_co_tr_hi = NULL;
      }

      /* Every stack not running now is a root: the loop's (while a
         coroutine runs), each parked coroutine's, and each coroutine
         suspended in a resume of another. */
      static void rusp_co_gc_hook(void) {
        if (rusp_co_prev_hook) rusp_co_prev_hook();
        if (rusp_co_cur) {
          rusp_co_roots_mark(rusp_co_home_roots, rusp_co_home_nroots);
          if (rusp_co_home_exc) sp_exc_ctx_mark(rusp_co_home_exc);
        }
        for (intptr_t i = 0; i < rusp_co_n; i++) {
          rusp_co *c = rusp_co_tab[i];
          if (!c || c == rusp_co_cur) continue;
          if (c->state != CO_PARKED && c->state != CO_RUNNING) continue; /* RUNNING here: suspended in a resume */
          /* A coroutine parked through two collections since it last ran
             holds only objects those collections promoted (what a root
             names directly is promoted when marked, the rest of the graph
             at its next survival): a minor collection, which does not look
             into old objects, has nothing to find through it, as with a
             fiber that has not run. 20,000 parked requests are then not
             walked at every minor collection. */
          if (sp_gc_minor && c->state == CO_PARKED && c->gc_marks >= 2) continue;
          if (c->gc_marks < 2) c->gc_marks++;
          if (c->compact && c->state == CO_PARKED && !c->resident) { rusp_co_mark_parked_compact(c); continue; }
          rusp_co_roots_mark(c->roots, c->nroots);
          if (c->xplain && c->xn) { const rusp_co_xframe *xf = RUSP_CO_XFRAMES(c); for (int i = 0; i < c->xn; i++) if (xf[i].obj) sp_gc_mark(xf[i].obj); }
          if (c->exc && !c->xplain) sp_exc_ctx_mark(c->exc);
        }
      }
      static void rusp_co_dummy_body(sp_Fiber *f) { (void)f; }

      /* ---- stacks ------------------------------------------------------------ */
      static size_t rusp_co_page_size;
      static size_t rusp_co_page(void) {
        if (!rusp_co_page_size) { intptr_t p = sysconf(_SC_PAGESIZE); rusp_co_page_size = p > 0 ? (size_t)p : 4096; }
        return rusp_co_page_size;
      }
      #ifdef _WIN32
      /* Windows: a stack committed whole, its guard pages inaccessible.
         (Spinel's mmap reserves a large mapping and commits it on first
         touch, from an exception handler that needs stack to run on: a
         coroutine's stack cannot grow that way.) */
      static char *rusp_co_stack_map(size_t len) {
        char *m = (char *)VirtualAlloc(NULL, len, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
        DWORD old;
        if (m && !VirtualProtect(m, rusp_co_guard, PAGE_NOACCESS, &old)) { VirtualFree(m, 0, MEM_RELEASE); m = NULL; }
        return m;
      }
      #define RUSP_CO_UNMAP(m, len) VirtualFree((m), 0, MEM_RELEASE)
      #else
      #define RUSP_CO_UNMAP(m, len) munmap((m), (len))
      #endif
      static int rusp_co_map(rusp_co *c) {
        size_t len = rusp_co_guard + rusp_co_stack;
      #ifdef _WIN32
        char *m = rusp_co_stack_map(len);
        if (!m) return 0;
        c->map = m;
        rusp_co_mapped++;
        return 1;
      #else
        int fl = MAP_PRIVATE | MAP_ANON;
      #ifdef MAP_STACK
        fl |= MAP_STACK;
      #endif
      #ifdef MAP_NORESERVE
        fl |= MAP_NORESERVE;
      #endif
        char *m = (char *)mmap(NULL, len, PROT_READ | PROT_WRITE, fl, -1, 0);
        if (m == MAP_FAILED) return 0;
        if (mprotect(m, rusp_co_guard, PROT_NONE) != 0) { munmap(m, len); return 0; }
        c->map = m;
        rusp_co_mapped++;
        return 1;
      #endif
      }
      static void rusp_co_unmap(rusp_co *c) {
        if (!c->map) return;
        RUSP_CO_UNMAP(c->map, rusp_co_guard + rusp_co_stack);
        c->map = NULL;
        rusp_co_mapped--;
      }
      /* The stack a started coroutine runs on: its run stack's, or its own */
      static inline char *rusp_co_lo(const rusp_co *c) { return c->compact ? rusp_co_rss[c->rs].lo : c->map + rusp_co_guard; }
      static inline char *rusp_co_hi(const rusp_co *c) { return c->compact ? rusp_co_rss[c->rs].hi : c->map + rusp_co_guard + rusp_co_stack; }

      static void rusp_co_boot(void);
      static void rusp_co_prime(rusp_co *c) {
        char *c_lo = rusp_co_lo(c), *c_hi = rusp_co_hi(c); (void)c_lo;
        uintptr_t top = ((uintptr_t)c_hi - 16) & ~(uintptr_t)15;
      #if defined(__aarch64__)
        /* the switch's frame: x19..x30 then d8..d15; lr (slot 11) is the
           entry, fp (slot 10) zero so an unwinder stops here */
        void **s = (void **)(top - 160);
        for (int i = 0; i < 20; i++) s[i] = 0;
        s[11] = (void *)rusp_co_boot;
        c->sp = s;
      #elif defined(_WIN32)
        /* the switch's frame (above), then `ret` into the entry with
           rsp % 16 == 8, as after a call, a zero return address and 32
           bytes of home space above it; the TEB values it runs under: the
           stack's top, its bottom (all of it committed) and the start of
           its mapping */
        uintptr_t ret_slot = ((uintptr_t)c_hi & ~(uintptr_t)15) - 48;
        void **s = (void **)(ret_slot - 248);
        memset(s, 0, 256 + 8);
        s[0] = c_lo - rusp_co_guard;
        s[1] = c_lo;
        s[2] = c_hi;
        s[31] = (void *)rusp_co_boot;
        c->sp = s;
      #else
        /* rbp rbx r12..r15 popped, then `ret` into the entry with
           rsp % 16 == 8, as after a call; a zero return address above it */
        void **s = (void **)top;
        *--s = 0;
        *--s = (void *)rusp_co_boot;
        for (int i = 0; i < 6; i++) *--s = 0;
        c->sp = s;
      #endif
      }

      /* ---- the exception context at a switch -------------------------------
         Spinel keeps a fiber's handlers (begin/rescue, catch, break scopes,
         the proc-return chain, the exception in flight...) in globals, and a
         switch saves the outgoing one's and loads the incoming one's
         (sp_exc_ctx_save/load: every armed handler's jmp_buf and some 25
         fields). Most coroutines park holding exactly the base handler
         rusp_co_boot armed and nothing else: such a park keeps nothing
         (xplain), and its resume puts back the base handler of its run stack
         (the same for every coroutine that starts there, at the same
         address) and empty stacks. Anything else takes Spinel's path. */
      /* Everything of the handler state at rest but the depth of the
         exception stack (the base handler's slot clean): a park in this
         state is plain, keeping only the frames above the base. */
      static inline int rusp_co_exc_rest_plain(void) {
        /* (one test of them all: or'ed, no branch each) */
        uintptr_t p = (uintptr_t)sp_exc_msg[0] | (uintptr_t)sp_exc_obj[0] | (uintptr_t)sp_proc_ret_head
                    | (uintptr_t)sp_pending_cause | (uintptr_t)sp_inflight_cause | (uintptr_t)sp_re_frame_top;
        unsigned i = (unsigned)sp_poly_recur_mark[0] | (unsigned)sp_catch_top | (unsigned)sp_brk_top
                   | (unsigned)(sp_unwind_kind ^ SP_UNWIND_NONE) | (unsigned)sp_rescue_sp | (unsigned)sp_at_exit_inherited
                   | (unsigned)sp_exc_mm_why | (unsigned)sp_poly_recur_top;
        return (p | (uintptr_t)i) == 0;
      }
      /* The globals hold a plain park's state: every field at rest, only the
         depth and the frames above the base handler may differ -- so a
         plain resume right after one has little to write */
      static int rusp_co_gplain;
      /* c, suspended in a resume of another coroutine: its handler state out
         of the globals (plain when it holds only its base handler) */
      static void rusp_co_exc_out(rusp_co *c) {
      #ifndef SP_CEXT
        if (c->compact && rusp_co_slot0 == c->rs && sp_exc_top == 1 && rusp_co_exc_rest_plain()
            && !(c->exc && ((sp_exc_ctx_t *)c->exc)->hash_linked)) { c->xplain = 1; c->xn = 0; rusp_co_gplain = 1; return; }
      #endif
        c->xplain = 0; c->xn = 0;
        if (!c->exc) c->exc = sp_exc_ctx_new();
        sp_exc_ctx_save(c->exc);
        rusp_co_gplain = 0;
      }
      static inline void rusp_co_exc_rest(void) {
        sp_catch_top = 0; sp_brk_top = 0; sp_proc_ret_head = NULL; sp_unwind_kind = SP_UNWIND_NONE;
        sp_rescue_sp = 0; sp_at_exit_inherited = 0; sp_pending_cause = NULL; sp_inflight_cause = NULL;
        sp_exc_mm_why = 0; sp_re_frame_top = NULL; sp_poly_recur_top = 0; sp_poly_recur_ixtop = 0;
        rusp_co_gplain = 1;
      }
      /* no handler at all: a coroutine about to start (its boot arms the base) */
      static void rusp_co_exc_empty_in(void) {
        sp_exc_top = 0; sp_exc_msg[0] = 0; sp_exc_obj[0] = 0; sp_poly_recur_mark[0] = 0;
        if (!rusp_co_gplain) rusp_co_exc_rest();
        rusp_co_slot0 = -1;
      }
      /* c goes on running: its handler state into the globals (for a plain
         park, its base handler: the frames above it its park puts back) */
      static void rusp_co_exc_in(rusp_co *c) {
        if (c->xplain) {
          if (rusp_co_slot0 != c->rs) { memcpy(sp_exc_stack[0], rusp_co_rss[c->rs].jb, sizeof(jmp_buf)); rusp_co_slot0 = c->rs; }
          sp_exc_msg[0] = 0; sp_exc_obj[0] = 0; sp_poly_recur_mark[0] = 0; sp_exc_rootmark[0] = 0; sp_rescue_mark[0] = 0;
          sp_exc_top = 1; sp_exc_msg[1] = 0; sp_exc_obj[1] = 0;
          if (!rusp_co_gplain) rusp_co_exc_rest();
          return;
        }
        sp_exc_ctx_load(c->exc);
        rusp_co_gplain = 0;
        /* (its first handler is still its run stack's base: it may park plain again) */
        sp_exc_ctx_t *x = (sp_exc_ctx_t *)c->exc;
        rusp_co_slot0 = c->compact && x->en >= 1 && memcmp(&x->ef[0].jb, rusp_co_rss[c->rs].jb, sizeof(jmp_buf)) == 0 ? c->rs : -1;
      }
      static void rusp_co_home_load(void) {
        sp_exc_ctx_load(rusp_co_home_exc); rusp_co_slot0 = -1; rusp_co_gplain = 0;
        rusp_co_roots_load(rusp_co_home_roots, rusp_co_home_nroots);
      }

      /* c stops running: its shadow roots out of the globals, onto its own
         stack -- the frame this expands in (a park's, or a resume's of a
         coroutine that resumes another), which stays put until c runs again
         -- or, past RUSP_CO_STACK_ROOTS, into a buffer. xbytes more are
         reserved after them (a plain park's frames). */
      #define RUSP_CO_ROOTS_OUT(c, xbytes) do { \
          int nr_ = sp_gc_nroots; \
          if (nr_ <= RUSP_CO_STACK_ROOTS) { \
            if ((c)->roots_heap) { free((c)->roots); (c)->roots_heap = 0; } \
            (c)->roots = (void ***)__builtin_alloca((((size_t)nr_ * sizeof(void **) + 15) & ~(size_t)15) + (size_t)(xbytes) + 16); \
          } else { \
            void ***nb_ = (void ***)realloc((c)->roots_heap ? (c)->roots : NULL, sizeof(void **) * (size_t)nr_); \
            if (!nb_) { fputs("rusp: out of memory (coroutine roots)\\n", stderr); _exit(70); } \
            (c)->roots = nb_; (c)->roots_heap = 1; \
          } \
          rusp_co_roots_copy((c)->roots, nr_); \
          (c)->nroots = nr_; \
        } while (0)

      /* c, whose own state is saved (it parked) or gone (it ended), hands
         the runtime back to its resumer: the resumer's roots, handlers and
         stack bounds go back into the globals (the loop's are left for the
         batch's end while a batch runs). */
      static void rusp_co_hand_back(rusp_co *c) {
        rusp_co *r = c->resumer;
        rusp_co_cur = r; rusp_co_last = c;
        if (r) {
          sp_thread_stack_lo = rusp_co_lo(r); sp_thread_stack_hi = rusp_co_hi(r);
          rusp_co_exc_in(r); rusp_co_roots_in(r);
        } else {
          sp_thread_stack_lo = rusp_co_home_lo; sp_thread_stack_hi = rusp_co_home_hi;
          if (rusp_co_batch) rusp_co_home_stale = 1; /* (put back at the batch's end) */
          else rusp_co_home_load();
        }
      }

      /* Where each kind of coroutine starts (Rusp.co_entry and its kin, by
         the C names Spinel gives them): called through this table, so no
         entry is inlined into rusp_co_boot and its frame -- which every
         parked coroutine carries -- holds no other kind's locals (a Task's
         rescue buffer, a request's). */
      static void (*volatile rusp_co_entries[4])(sp_int);

      /* The first code a coroutine runs. Never returns: it ends by
         switching back to its resumer for good. */
      /* (the base handler's buffer: setjmp fills it, sp_exc_arm copies it
         into the handler stack, and nothing reads it again -- kept off the
         coroutine's stack, where a parked one would carry it: its run
         stack's, or for a coroutine on a stack of its own this one) */
      static jmp_buf rusp_co_boot_jb;
      static void rusp_co_boot(void) {
        rusp_co *c = rusp_co_cur;
        char *jb = c->compact ? (char *)rusp_co_rss[c->rs].jb : (char *)rusp_co_boot_jb;
        if (setjmp(*(jmp_buf *)jb) == 0) {
          sp_exc_arm(*(jmp_buf *)jb);
          rusp_co_slot0 = c->compact ? c->rs : -1;
          if (c->kind == 1) sp_Rusp_s_co_entry_spawn((sp_int)c->slot); /* (inlined here: one frame for the two) */
          else rusp_co_entries[c->kind]((sp_int)c->slot);
          sp_exc_disarm();
          c = rusp_co_cur;
          c->state = CO_DONE;
        } else {
          /* an exception no rescue in it took (SystemStackError, an
             Exception that is not a StandardError, a raise in an ensure);
             only globals are read here, not what the registers held at the
             setjmp (another coroutine's, on a run stack) */
          c = rusp_co_cur;
          const char *cls = sp_exc_cur_cls();
          const char *msg = sp_exc_cur_msg();
          size_t n = strlen(cls ? cls : "") + strlen(msg ? msg : "") + 32;
          char *e = (char *)malloc(n);
          if (e) { snprintf(e, n, "%s%s%s", cls && *cls ? cls : "an exception", msg && *msg ? ": " : "", msg ? msg : ""); c->err = e; c->has_err = 1; }
          c->state = CO_FAILED;
        }
        c->nroots = 0;
        rusp_co *r = c->resumer;
        rusp_co_hand_back(c);
        rusp_co_swap(&c->sp, r ? r->sp : rusp_co_home_sp);
        abort(); /* (never resumed again) */
      }

      /* The frames of a parked compact coroutine, from the switch up to its
         first: where its bytes go (RUSP_CO_FRAMES, for tuning). */
      #ifdef _WIN32
      static void rusp_co_frames(rusp_co *c) { (void)c; }
      #else
      #include <dlfcn.h>
      #if defined(__GLIBC__) && !defined(__USE_GNU)
      /* glibc declares dladdr and Dl_info only under _GNU_SOURCE, which must
         come before the program's first header: declared here as glibc
         lays them out. */
      typedef struct { const char *dli_fname; void *dli_fbase; const char *dli_sname; void *dli_saddr; } Dl_info;
      extern int dladdr(const void *, Dl_info *);
      #endif
      static void rusp_co_frames(rusp_co *c) {
        char *top = rusp_co_hi(c);
        void **fp = (void **)((char *)c->sp + 80); /* the switch saved x29 here (aarch64), rbp at +40 (x86_64) */
      #if defined(__x86_64__)
        fp = (void **)((char *)c->sp + 40);
      #endif
        char *prev = (char *)c->sp;
        fprintf(stderr, "coroutine %" PRIdPTR " parked: %" PRIdPTR " bytes\\n", (intptr_t)c->id, (intptr_t)(top - (char *)c->sp));
        char *f = (char *)*fp;
        while (f && f > prev && f < top) {
          void *ret = ((void **)f)[1];
          Dl_info di; const char *nm = dladdr(ret, &di) && di.dli_sname ? di.dli_sname : "?";
          intptr_t off = dladdr(ret, &di) ? (intptr_t)((char *)ret - (char *)di.dli_fbase) : 0;
          fprintf(stderr, "  %6" PRIdPTR " bytes  frame returning into %p (image offset 0x%lx, near %s)\\n", (intptr_t)(f + 16 - prev), ret, off, nm);
          prev = f + 16;
          f = (char *)((void **)f)[0];
        }
        fprintf(stderr, "  %6" PRIdPTR " bytes  above the last frame\\n", (intptr_t)(top - prev));
      }
      #endif

      /* ---- the API ----------------------------------------------------------- */
      #define rusp_co_now_ms rusp_co_clock_ms

      /* stack_kb (0: 256), pool (stacks kept warm; <0: 64). 1 when usable. */
      intptr_t rusp_co_init(intptr_t stack_kb, intptr_t pool) {
        if (rusp_co_ready_flag) return 1;
        size_t pg = rusp_co_page();
        if (stack_kb > 0) rusp_co_stack = (size_t)stack_kb * 1024;
        /* Spinel's allocator raises SystemStackError once less than
           SP_STACK_MARGIN is left on the running stack (its slow paths need
           that much for malloc and the collector): a stack gets that much
           plus 64 KB to run in, at least. */
      #ifdef SP_STACK_MARGIN
        if (rusp_co_stack < (size_t)SP_STACK_MARGIN + 64 * 1024) rusp_co_stack = (size_t)SP_STACK_MARGIN + 64 * 1024;
      #endif
        rusp_co_stack = (rusp_co_stack + pg - 1) / pg * pg;
        if (rusp_co_stack < 4 * pg) rusp_co_stack = 4 * pg;
        rusp_co_guard = (rusp_co_guard + pg - 1) / pg * pg;
        if (pool >= 0) rusp_co_pool_max = pool;
        const char *fd = getenv("RUSP_CO_FRAMES");
        if (fd && *fd) rusp_co_dump_frames = atoi(fd);
        const char *ce = getenv("RUSP_CO_COMPACT");
        if (!(ce && ce[0] == '0')) {
          size_t len = rusp_co_guard + rusp_co_run_size;
          int fl = MAP_PRIVATE | MAP_ANON;
      #ifdef MAP_STACK
          fl |= MAP_STACK;
      #endif
          (void)len; (void)fl;
          const char *rn = getenv("RUSP_CO_RUN_STACKS");
          if (rn && atoi(rn) > 0) rusp_co_rs_max = atoi(rn);
          rusp_co_rss = (rusp_co_rs_t *)calloc((size_t)rusp_co_rs_max, sizeof(rusp_co_rs_t));
          rusp_co_rs_free = (int *)malloc(sizeof(int) * (size_t)rusp_co_rs_max);
          rusp_co_compact_on = rusp_co_rss && rusp_co_rs_free;
        }
        rusp_co_home_exc = sp_exc_ctx_new();
        rusp_co_root_fiber = sp_fiber_worker_root();
        rusp_co_entries[0] = sp_Rusp_s_co_entry;
        rusp_co_entries[1] = sp_Rusp_s_co_entry_spawn;
        rusp_co_entries[2] = sp_Rusp_s_co_entry_task;
        rusp_co_entries[3] = sp_Rusp_s_co_entry_runner;
        /* Spinel installs its own suspended-fibers hook only when there is
           none, at its first fiber: make one now (it is collected), so its
           hook is in place to be chained before this one goes in. */
        if (!sp_gc_mark_suspended_fibers_hook) (void)sp_Fiber_new(rusp_co_dummy_body);
        rusp_co_prev_hook = sp_gc_mark_suspended_fibers_hook;
        sp_gc_mark_suspended_fibers_hook = rusp_co_gc_hook;
        rusp_co_ready_flag = 1;
        return 1;
      }
      intptr_t rusp_co_available(void) { return rusp_co_ready_flag; }

      /* A coroutine that will run its kind's entry (rusp_co_entries: 0
         Rusp.co_entry, 1 Rusp.co_entry_spawn, 2 Rusp.co_entry_task) with
         slot at its first resume: its handle, or -1 (no memory for a stack). */
      intptr_t rusp_co_spawn_kind(intptr_t slot, intptr_t kind) {
        if (!rusp_co_ready_flag || kind < 0 || kind > 3) return -1;
        rusp_co *c = rusp_co_pool;
        if (c) { rusp_co_pool = c->next_free; rusp_co_pooled--; }
        else {
          c = (rusp_co *)calloc(1, sizeof(rusp_co));
          if (!c) return -1;
          if (!rusp_co_compact_on && !rusp_co_map(c)) { free(c); return -1; }
          if (rusp_co_n == rusp_co_cap) {
            intptr_t nc = rusp_co_cap ? rusp_co_cap * 2 : 256;
            rusp_co **nt = (rusp_co **)realloc(rusp_co_tab, sizeof(rusp_co *) * (size_t)nc);
            if (!nt) { rusp_co_unmap(c); free(c); return -1; }
            rusp_co_tab = nt; rusp_co_cap = nc;
          }
          c->id = (int)rusp_co_n;
          rusp_co_tab[rusp_co_n++] = c;
        }
        if (!rusp_co_compact_on && !c->map && !rusp_co_map(c)) { c->next_free = rusp_co_pool; rusp_co_pool = c; rusp_co_pooled++; return -1; }
        c->slot = (int)slot; c->kind = (unsigned char)kind; c->state = CO_FRESH; c->resumer = NULL;
        c->nroots = 0; c->gen++; c->wake_at = 0; c->why = 0; c->queued = 0; c->cancel = 0; c->external = 0; c->compact = 0; c->saved = 0; c->rs = -1; c->resident = 0; c->xplain = 0; c->xn = 0;
        rusp_co_live++; rusp_co_spawns++;
        if (rusp_co_live > rusp_co_peak) rusp_co_peak = rusp_co_live;
        return c->id;
      }
      intptr_t rusp_co_spawn(intptr_t slot) { return rusp_co_spawn_kind(slot, 0); }

      static inline __attribute__((always_inline)) rusp_co *rusp_co_get(intptr_t h) { return (uintptr_t)h < (uintptr_t)rusp_co_n ? rusp_co_tab[h] : NULL; }

      /* Nobody is bound to run stack i any more: it goes on the free list. */
      static void rusp_co_rs_unbind(int i) {
        rusp_co_rss[i].owner = NULL;
        if (!rusp_co_rss[i].listed) { rusp_co_rss[i].listed = 1; rusp_co_rs_free[rusp_co_rs_nfree++] = i; }
      }

      static void rusp_co_buf_put(char *b, size_t cap);
      static void rusp_co_release(rusp_co *c) {
        if (c->has_err) { free(c->err); c->has_err = 0; }
        c->state = CO_FREE; c->nroots = 0; c->queued = 0; c->wake_at = 0;
        if (c->compact) {
          if (c->rs >= 0 && rusp_co_rss[c->rs].owner == c) rusp_co_rs_unbind(c->rs);
          c->resident = 0;
          rusp_co_saved_bytes -= (intptr_t)c->saved; c->saved = 0;
          if (c->save_cap > 16 * 1024) { free(c->save); c->save = NULL; c->save_cap = 0; }
        }
        if (c->roots_heap) { free(c->roots); c->roots_heap = 0; }
        c->roots = NULL;
        rusp_co_live--;
        if (rusp_co_pooled >= rusp_co_pool_max) {
          /* past the warm ones only the record stays (its handle may be
             reused): a burst of parked coroutines leaves no stacks, stack
             copies or handler contexts behind */
          rusp_co_unmap(c);
          rusp_co_buf_put(c->save, c->save_cap); c->save = NULL; c->save_cap = 0;
          if (c->exc) { sp_exc_ctx_free(c->exc); c->exc = NULL; }
        }
        c->next_free = rusp_co_pool; rusp_co_pool = c; rusp_co_pooled++;
      }

      /* A stack copy, out or back in: n is a multiple of 8 (a saved sp is
         8-aligned at least, the stack's top page-aligned), copied in
         128-byte blocks (fewer instructions than the libc's memcpy for these
         sizes: a hop through a ring of 1,000 copies two of them) */
      typedef struct { uint64_t w[16]; } rusp_co_blk128;
      static inline void rusp_co_copy(char *d, const char *s, size_t n) {
        size_t i = 0;
        for (; i + 128 <= n; i += 128) { rusp_co_blk128 t; __builtin_memcpy(&t, s + i, 128); __builtin_memcpy(d + i, &t, 128); }
        for (; i < n; i += 8) { uint64_t a; __builtin_memcpy(&a, s + i, 8); __builtin_memcpy(d + i, &a, 8); }
      }
      /* Stack-copy buffers of finished coroutines, kept for the next ones
         by size (16-byte classes up to 8 KB, at most 1 MB in all): a group
         restart's children copy out into their predecessors' buffers
         instead of a malloc and a free each, and a burst still leaves no
         more than this behind. Linked through their first word. */
      #define RUSP_CO_BUF_CLASSES 512
      #define RUSP_CO_BUF_KEEP (1024 * 1024)
      static char *rusp_co_bufs[RUSP_CO_BUF_CLASSES];
      static size_t rusp_co_buf_bytes;
      static void rusp_co_buf_put(char *b, size_t cap) {
        if (!b) return;
        size_t k = cap / 16;
        if (cap % 16 == 0 && k > 0 && k < RUSP_CO_BUF_CLASSES && rusp_co_buf_bytes + cap <= RUSP_CO_BUF_KEEP) {
          *(char **)b = rusp_co_bufs[k]; rusp_co_bufs[k] = b; rusp_co_buf_bytes += cap;
        } else free(b);
      }
      static inline char *rusp_co_buf_take(size_t cap) {
        size_t k = cap / 16;
        if (k >= RUSP_CO_BUF_CLASSES || !rusp_co_bufs[k]) return NULL;
        char *b = rusp_co_bufs[k]; rusp_co_bufs[k] = *(char **)b; rusp_co_buf_bytes -= cap;
        return b;
      }
      /* The parked coroutine whose frames sit on its run stack: copied out
         to its own buffer, the stack free for another. */
      static void rusp_co_evict(rusp_co *o) {
        size_t used = (size_t)(rusp_co_rss[o->rs].hi - (char *)o->sp);
        if (o->save_cap < used || o->save_cap > 4 * used + 4096) {
          size_t cap = (used + 15) & ~(size_t)15;
          char *nb = rusp_co_buf_take(cap);
          if (nb) { rusp_co_buf_put(o->save, o->save_cap); }
          else {
            nb = (char *)realloc(o->save, cap);
            if (!nb) { fputs("rusp: out of memory (parked coroutine)\\n", stderr); _exit(70); }
          }
          o->save = nb; o->save_cap = (unsigned)cap;
        }
        rusp_co_copy(o->save, (const char *)o->sp, used);
        o->saved = (unsigned)used; rusp_co_saved_bytes += (intptr_t)used;
        o->resident = 0;
        rusp_co_rss[o->rs].owner = NULL; /* (claimed at once by the caller) */
        if (rusp_co_dump_frames > 0) { rusp_co_dump_frames--; rusp_co_frames(o); }
      }
      /* Makes run stack i free for c: 1, or 0 when a running coroutine
         (one suspended in a resume) holds it. */
      static int rusp_co_rs_claim(int i, rusp_co *c) {
        rusp_co *o = rusp_co_rss[i].owner;
        if (o && o != c) {
          if (o->state != CO_PARKED || !o->resident) return 0;
          rusp_co_evict(o);
        }
        rusp_co_rss[i].owner = c;
        rusp_co_rss[i].ref = 1;
        return 1;
      }
      /* A new run stack (its guard below it): its index, -1 when none can be mapped. */
      static int rusp_co_rs_new(void) {
        if (rusp_co_nrs >= rusp_co_rs_max) return -1;
        size_t len = rusp_co_guard + rusp_co_run_size;
      #ifdef _WIN32
        char *wm = rusp_co_stack_map(len);
        if (!wm) return -1;
        int wi = rusp_co_nrs++;
        rusp_co_rss[wi].lo = wm + rusp_co_guard; rusp_co_rss[wi].hi = wm + len;
        rusp_co_rss[wi].owner = NULL; rusp_co_rss[wi].ref = 0; rusp_co_rss[wi].listed = 0;
        return wi;
      #endif
        int fl = MAP_PRIVATE | MAP_ANON;
      #ifdef MAP_STACK
        fl |= MAP_STACK;
      #endif
      #ifdef MAP_NORESERVE
        fl |= MAP_NORESERVE;
      #endif
        char *m = (char *)mmap(NULL, len, PROT_READ | PROT_WRITE, fl, -1, 0);
        if (m == MAP_FAILED) return -1;
        if (mprotect(m, rusp_co_guard, PROT_NONE) != 0) { munmap(m, len); return -1; }
        int i = rusp_co_nrs++;
        rusp_co_rss[i].lo = m + rusp_co_guard; rusp_co_rss[i].hi = m + len;
        rusp_co_rss[i].owner = NULL; rusp_co_rss[i].ref = 0; rusp_co_rss[i].listed = 0;
        return i;
      }
      /* The run stack a fresh coroutine is bound to: one with nobody bound,
         else a new one, else the next the clock hand finds whose coroutine
         is parked in place and not used since the hand last passed (it is
         evicted); -1 when every one is held by a running coroutine. */
      static int rusp_co_rs_pick(void) {
        while (rusp_co_rs_nfree > 0) {
          int i = rusp_co_rs_free[--rusp_co_rs_nfree];
          rusp_co_rss[i].listed = 0;
          if (!rusp_co_rss[i].owner) return i;
        }
        int i = rusp_co_rs_new();
        if (i >= 0) return i;
        for (int step = 0; step < 2 * rusp_co_nrs; step++) {
          int j = rusp_co_rs_hand;
          rusp_co_rs_hand = (rusp_co_rs_hand + 1) % rusp_co_nrs;
          rusp_co *o = rusp_co_rss[j].owner;
          if (!o) return j;
          if (o->state != CO_PARKED || !o->resident) continue;
          if (rusp_co_rss[j].ref) { rusp_co_rss[j].ref = 0; continue; }
          return j;
        }
        return -1;
      }

      /* Can c be resumed now? 1 and its stack is claimed, 0 when it cannot
         be (its run stack holds a running coroutine; no stack for a fresh
         one). Nothing else changes. */
      static int rusp_co_claim_slow(rusp_co *c);
      static inline __attribute__((always_inline)) int rusp_co_claim(rusp_co *c) {
        if (c->compact && c->resident) { rusp_co_rss[c->rs].ref = 1; return 1; } /* (the rule in a busy loop) */
        return rusp_co_claim_slow(c);
      }
      static __attribute__((noinline)) int rusp_co_claim_slow(rusp_co *c) {
        if (c->state == CO_FRESH) {
          /* on a run stack that can be had; one started while every run
             stack holds a running coroutine (nested resumes) gets a stack of
             its own */
          int i = rusp_co_compact_on ? rusp_co_rs_pick() : -1;
          c->compact = i >= 0; c->rs = i; c->resident = 0;
          if (c->compact) rusp_co_rs_claim(i, c);
          else if (!c->map && !rusp_co_map(c)) return 0;
          return 1;
        }
        if (c->compact && !c->resident) return rusp_co_rs_claim(c->rs, c);
        if (c->compact) rusp_co_rss[c->rs].ref = 1;
        return 1;
      }
      /* c (claimed) goes on, resumed by r (NULL: the loop): its frames back
         in place, its roots, handlers and stack bounds into the globals. The
         outgoing side's are saved already. */
      static void rusp_co_enter(rusp_co *c, rusp_co *r) {
        if (c->state == CO_PARKED) rusp_co_parked--;
        if (c->state == CO_FRESH) {
          sp_gc_nroots = 0;
          rusp_co_exc_empty_in();
          rusp_co_prime(c);
        } else {
          if (c->compact && !c->resident) {
            rusp_co_copy((char *)c->sp, c->save, c->saved); /* (its stack is claimed; its roots are in it) */
            rusp_co_saved_bytes -= (intptr_t)c->saved; c->saved = 0;
          }
          c->resident = 0;
          rusp_co_roots_in(c);
          rusp_co_exc_in(c);
        }
        sp_thread_stack_lo = rusp_co_lo(c); sp_thread_stack_hi = rusp_co_hi(c);
        c->resumer = r; c->state = CO_RUNNING; c->queued = 0; c->gc_marks = 0;
      #ifdef SP_POLL_TICK
        if (rusp_co_pre_on && c->external && sp_poll_budget > rusp_co_pre_every) sp_poll_budget = rusp_co_pre_every;
      #endif
        rusp_co_cur = c; rusp_co_switches++;
      }

      /* Runs the coroutine until it parks or ends: 1 parked, 0 finished,
         -1 an exception escaped it (rusp_co_error names its class), -2 it
         cannot be resumed (not parked, or asked from inside a Spinel
         fiber). Resuming from inside another coroutine nests: a park of
         the inner one comes back here. Inside a batch (rusp_co_run) a
         coroutine that parks may hand the stack straight to the next ready
         one (rusp_co_park): the answer is then for the one that came back
         to the loop, rusp_co_last. */
      intptr_t rusp_co_resume(intptr_t h) {
        rusp_co *c = rusp_co_get(h);
        if (!c || (c->state != CO_FRESH && c->state != CO_PARKED)) return -2;
        if (sp_fiber_current != rusp_co_root_fiber) return -2;
        rusp_co *r = rusp_co_cur;
        if (!rusp_co_claim(c)) return -2; /* its stack holds a running coroutine */
        /* the resumer's roots and handlers out */
        if (r) { RUSP_CO_ROOTS_OUT(r, 0); rusp_co_exc_out(r); }
        else if (!rusp_co_home_stale) {
          rusp_co_roots_save(&rusp_co_home_roots, &rusp_co_home_nroots, &rusp_co_home_rcap);
          sp_exc_ctx_save(rusp_co_home_exc);
          rusp_co_home_lo = sp_thread_stack_lo; rusp_co_home_hi = sp_thread_stack_hi;
        }
        rusp_co_home_stale = 0;
        rusp_co_enter(c, r);
        rusp_co_swap(r ? &r->sp : &rusp_co_home_sp, c->sp);
        /* back: rusp_co_last parked or ended, and put the resumer's state back */
        rusp_co *x = rusp_co_last;
        if (x->state == CO_PARKED) return 1;
        if (x->compact) rusp_co_rs_unbind(x->rs);
        intptr_t res = x->state == CO_DONE ? 0 : -1;
        if (res == 0) rusp_co_release(x);
        else x->state = CO_DONE; /* failed: released by rusp_co_free once its error is read */
        return res;
      }

      /* A failed coroutine's handle back to the pool (after rusp_co_error). */
      intptr_t rusp_co_free(intptr_t h) {
        rusp_co *c = rusp_co_get(h);
        if (!c || c->state != CO_DONE) return 0;
        rusp_co_release(c);
        return 1;
      }

      const char *rusp_co_error(intptr_t h) {
        rusp_co *c = rusp_co_get(h);
        return c && c->has_err ? c->err : "";
      }

      static inline __attribute__((always_inline)) rusp_co *rusp_co_direct_next(rusp_co *c);
      /* Parks the running coroutine: back to its resumer until resumed --
         or, in a batch, straight on to the next ready coroutine (one switch
         instead of two through the loop's stack). Answers why it was
         resumed (1 woken, 2 cancelled, 3 timed out), or 0 when there is
         nothing to park (not on a coroutine, or inside a Spinel fiber it
         resumed: the caller then waits as it otherwise would). */
      /* A park, once c's roots are out (on its stack, where c->roots points,
         with room after them for k frames): its handler state out, then on
         to the next ready coroutine or back to its resumer; resumed, the
         frames above its base go back. k < 0: Spinel's context. */
      static inline __attribute__((always_inline)) intptr_t rusp_co_park_rest(rusp_co *c, int k) {
        if (k >= 0) {
          c->xplain = 1; c->xn = (unsigned char)k;
          rusp_co_xframe *xf = RUSP_CO_XFRAMES(c);
          for (int i = 0; i < k; i++) {
            rusp_co_xframe *f = &xf[i];
            memcpy(&f->jb, &sp_exc_stack[i + 1], sizeof(jmp_buf));
            f->msg = sp_exc_msg[i + 1]; f->cls = sp_exc_cls[i + 1]; f->obj = sp_exc_obj[i + 1];
            f->recur_mark = sp_poly_recur_mark[i + 1]; f->root_mark = sp_exc_rootmark[i + 1]; f->rescue_mark = sp_rescue_mark[i + 1];
          }
          rusp_co_gplain = 1;
        } else {
          c->xplain = 0; c->xn = 0;
          if (!c->exc) c->exc = sp_exc_ctx_new();
          sp_exc_ctx_save(c->exc);
          rusp_co_gplain = 0;
        }
        rusp_co *n = rusp_co_direct_next(c); /* (picked while c still holds its stack) */
        c->state = CO_PARKED;
        rusp_co_parked++;
        if (c->compact) c->resident = 1; /* (its frames stay; copied out when the stack is wanted) */
        if (n) {
          rusp_co_enter(n, NULL);
          rusp_co_swap(&c->sp, n->sp);
        } else {
          rusp_co *r = c->resumer;
          rusp_co_hand_back(c);
          rusp_co_swap(&c->sp, r ? r->sp : rusp_co_home_sp);
        }
        /* resumed: its roots and base handler are back (rusp_co_enter) */
        if (c->xn) {
          const rusp_co_xframe *xf = RUSP_CO_XFRAMES(c);
          int k2 = c->xn;
          for (int i = 0; i < k2; i++) {
            const rusp_co_xframe *f = &xf[i];
            memcpy(&sp_exc_stack[i + 1], &f->jb, sizeof(jmp_buf));
            sp_exc_msg[i + 1] = f->msg; sp_exc_cls[i + 1] = f->cls; sp_exc_obj[i + 1] = f->obj;
            sp_poly_recur_mark[i + 1] = f->recur_mark; sp_exc_rootmark[i + 1] = f->root_mark; sp_rescue_mark[i + 1] = f->rescue_mark;
          }
          sp_exc_top = 1 + k2;
          if (sp_exc_top < SP_EXC_STACK_MAX) { sp_exc_msg[sp_exc_top] = 0; sp_exc_obj[sp_exc_top] = 0; }
        }
        c->gen++; c->wake_at = 0;
        if (c->cancel) { c->cancel = 0; return CO_CANCELLED; }
        return c->why;
      }
      /* The park frames, sized for what they keep: every parked coroutine's
         stack copy holds one, so the common ones have no room to spare --
         up to 8 roots and no frame or one above the base -- and any other
         takes what it needs (alloca). */
      #define RUSP_CO_PARK_FIXED(name, nroots_max, nx) \
        static __attribute__((noinline)) intptr_t name(rusp_co *c, int k) { \
          char buf_[(nroots_max) * sizeof(void **) + (nx) * sizeof(rusp_co_xframe)] __attribute__((aligned(16))); \
          if (c->roots_heap) { free(c->roots); c->roots_heap = 0; } \
          int nr_ = sp_gc_nroots; \
          c->roots = (void ***)buf_; rusp_co_roots_copy(c->roots, nr_); c->nroots = nr_; \
          return rusp_co_park_rest(c, k); \
        }
      RUSP_CO_PARK_FIXED(rusp_co_park_f0, 8, 0)
      RUSP_CO_PARK_FIXED(rusp_co_park_f1, 8, 1)
      RUSP_CO_PARK_FIXED(rusp_co_park_f2, 8, 2)
      static __attribute__((noinline)) intptr_t rusp_co_park_any(rusp_co *c, int k) {
        RUSP_CO_ROOTS_OUT(c, k > 0 ? (size_t)k * sizeof(rusp_co_xframe) : 0);
        return rusp_co_park_rest(c, k);
      }
      /* (actors, below: the runner that drains their queue) */
      static rusp_co *rusp_ac_runner;
      static rusp_co *rusp_ac_deferred;       /* the runner in charge, parked until the loop's next pass (rusp_ac_yield) */
      static void rusp_ac_parked(rusp_co *c);
      /* Parks c, the running coroutine (every way in reaches it by a tail call) */
      static __attribute__((noinline)) intptr_t rusp_co_park_c(rusp_co *c) {
        if (sp_fiber_current != rusp_co_root_fiber) return 0;
        if (c->cancel) { c->cancel = 0; return CO_CANCELLED; }
        if (c == rusp_ac_runner) rusp_ac_parked(c);
        c->why = CO_WOKEN;
        /* plain: only its base handler and frames above it armed, the rest
           at rest -- those frames are kept after its roots */
        int k = -1;
      #ifndef SP_CEXT
        if (c->compact && rusp_co_slot0 == c->rs && sp_exc_top >= 1 && sp_exc_top <= 256 && sp_gc_nroots <= RUSP_CO_STACK_ROOTS
            && rusp_co_exc_rest_plain() && !(c->exc && ((sp_exc_ctx_t *)c->exc)->hash_linked)) k = sp_exc_top - 1;
      #endif
        int nr = sp_gc_nroots;
        if (nr <= 8 && k <= 0) return rusp_co_park_f0(c, k);
        if (nr <= 8 && k == 1) return rusp_co_park_f1(c, k);
        if (nr <= 8 && k == 2) return rusp_co_park_f2(c, k);
        return rusp_co_park_any(c, k);
      }
      intptr_t rusp_co_park(void) {
        rusp_co *c = rusp_co_cur;
        return c ? rusp_co_park_c(c) : 0;
      }

      /* The running coroutine's handle, -1 on the loop's stack. */
      intptr_t rusp_co_current(void) { return rusp_co_cur ? rusp_co_cur->id : -1; }
      /* The job slot a live coroutine runs (-1: none). */
      intptr_t rusp_co_slot(intptr_t h) {
        rusp_co *c = rusp_co_get(h);
        return c && c->state != CO_FREE && c->state != CO_DONE ? c->slot : -1;
      }

      /* May the coroutine h park now (it is the one running, outside any
         Spinel fiber)? */
      intptr_t rusp_co_can_park(intptr_t h) {
        return rusp_co_cur && rusp_co_cur->id == h && sp_fiber_current == sp_fiber_worker_root();
      }

      /* ---- preemption ------------------------------------------------------
         A request that keeps its worker's core (a loop computing for tens of
         milliseconds) is parked after RUSP_PREEMPT_MS of running, at the
         back of the loop's queue: the loop serves its other connections and
         resumes it, as the BEAM's schedulers time-share a process that
         spins. It needs a Spinel built with --poll-hook support (its
         runtime defines SP_POLL_TICK, sp_poll_hook): its loops and
         recursions then count down a budget, and every SPINEL_POLL_EVERY
         ticks call this hook, at a point where Ruby code may run (no
         runtime lock held, the frame's roots live), as at a park point.
         rusp build passes --poll-hook to such a Spinel (cli/rusp.rb).
         Without it nothing here is compiled and a request runs to its end.

         The hook reads the clock (the CPU's counter where it has one: no
         system call) only on a parked request's coroutine; elsewhere it
         returns at once. Spinel counts a tick per pass of most loops but
         one per 1,024 passes of a scalar-only `while`, so the budget
         adapts: it halves while hooks come further apart than a sixteenth
         of the slice and doubles while they come closer than a 64th
         (RUSP_PREEMPT_EVERY fixes it instead). A request's coroutine is
         resumed with at most that budget left, and its slice starts at its
         first hook after a switch (rusp_co_switches moved), so a resume
         costs a store. Past the slice it calls rusp_co_preempt_fn:
         Rusp.co_preempt (lib/rusp/server/park.rb, which sets it; a program
         without parked requests has none), by the C name Spinel gives it
         as the trampoline calls Rusp.co_entry. That parks the request with
         Rusp.park_sleep(0) where it may (on its own coroutine, outside a
         transaction), keeping the request-scoped state park_yield keeps. */
      #ifdef SP_POLL_TICK
      #define RUSP_CO_PREEMPT_BUILT 1
      static int64_t rusp_co_pre_slice;     /* the slice in clock units (0: off) */
      static int64_t rusp_co_pre_lo, rusp_co_pre_hi; /* the hooks' spacing aimed at */
      static int64_t rusp_co_pre_t0;        /* when the running slice began */
      static int64_t rusp_co_pre_last;      /* the last hook */
      static intptr_t rusp_co_pre_sw = -1;  /* rusp_co_switches then */
      static int rusp_co_pre_in;            /* inside Rusp.co_preempt */
      static int rusp_co_pre_fixed;         /* RUSP_PREEMPT_EVERY given */
      static intptr_t rusp_co_preempts;     /* parks by preemption (stat 18) */
      #if defined(__aarch64__)
      static inline int64_t rusp_co_pre_now(void) { uint64_t v; __asm__ __volatile__("mrs %0, cntvct_el0" : "=r"(v)); return (int64_t)v; }
      static int64_t rusp_co_pre_hz(void) { uint64_t f; __asm__ __volatile__("mrs %0, cntfrq_el0" : "=r"(f)); return f ? (int64_t)f : 1000000000; }
      #else
      static inline int64_t rusp_co_pre_now(void) {
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
      }
      static int64_t rusp_co_pre_hz(void) { return 1000000000; }
      #endif
      static void rusp_co_poll_hook(void) {
        rusp_co *c = rusp_co_cur;
        if (!c || !c->external || rusp_co_pre_in) return;
        int64_t now = rusp_co_pre_now();
        if (!rusp_co_pre_fixed && rusp_co_pre_sw == rusp_co_switches) { /* (hooks of one run: no park between) */
          int64_t dt = now - rusp_co_pre_last;
          if (dt > rusp_co_pre_hi && rusp_co_pre_every > 1) rusp_co_pre_every >>= 1;
          else if (dt < rusp_co_pre_lo && rusp_co_pre_every < (1 << 16)) rusp_co_pre_every <<= 1;
        }
        rusp_co_pre_last = now;
        sp_poll_budget = rusp_co_pre_every;
        if (rusp_co_pre_sw != rusp_co_switches) { rusp_co_pre_sw = rusp_co_switches; rusp_co_pre_t0 = now; return; }
        if (now - rusp_co_pre_t0 < rusp_co_pre_slice) return;
        if (sp_fiber_current != sp_fiber_worker_root()) return;
        void (*f)(void) = rusp_co_preempt_fn;
        if (!f) return;
        rusp_co_pre_t0 = now; /* (when it may not park now: asked again a slice later) */
        intptr_t sw = rusp_co_switches;
        rusp_co_pre_in = 1;
        f();
        rusp_co_pre_in = 0;
        if (rusp_co_switches != sw) rusp_co_preempts++;
      }
      #else
      #define RUSP_CO_PREEMPT_BUILT 0
      static intptr_t rusp_co_preempts;
      #endif
      /* Installs the hook with a slice of `us` microseconds (0: off).
         1 when on, 0 when this build cannot preempt. */
      intptr_t rusp_co_preempt_init(intptr_t us) {
      #if RUSP_CO_PREEMPT_BUILT
        int64_t hz = rusp_co_pre_hz();
        rusp_co_pre_slice = (int64_t)((double)us * (double)hz / 1e6);
        rusp_co_pre_hi = rusp_co_pre_slice / 16;
        rusp_co_pre_lo = rusp_co_pre_slice / 64;
        const char *pe = getenv("RUSP_PREEMPT_EVERY");
        if (pe && atoi(pe) > 0) { rusp_co_pre_every = atoi(pe); rusp_co_pre_fixed = 1; }
        sp_poll_hook = us > 0 ? rusp_co_poll_hook : NULL;
        rusp_co_pre_on = us > 0;
        return us > 0;
      #else
        (void)us;
        return 0;
      #endif
      }
      intptr_t rusp_co_preempt_built(void) { return RUSP_CO_PREEMPT_BUILT; }

      /* ---- the scheduler: a ready queue and a timer heap ------------------
         For coroutines the loop schedules itself (Rusp::Task): a woken one
         goes on the FIFO ready queue, a sleeping one on the timer heap;
         rusp_co_run resumes what is due. */
      static intptr_t *rusp_co_rq; static intptr_t rusp_co_rq_head, rusp_co_rq_tail, rusp_co_rq_cap;
      /* woken coroutines their owner resumes (rusp_co_ext_next) */
      static intptr_t *rusp_co_xq; static intptr_t rusp_co_xq_n, rusp_co_xq_cap;
      typedef struct { intptr_t at; intptr_t h; intptr_t gen; } rusp_co_timer_t;
      static rusp_co_timer_t *rusp_co_th; static intptr_t rusp_co_th_n, rusp_co_th_cap;
      static void rusp_co_th_pop(void);

      /* (a ring whose size is a power of two: positions are masked) */
      static __attribute__((noinline)) int rusp_co_rq_grow(void) {
        intptr_t nc = rusp_co_rq_cap ? rusp_co_rq_cap * 2 : 1024;
        intptr_t *nq = (intptr_t *)malloc(sizeof(intptr_t) * (size_t)nc);
        if (!nq) return 0;
        for (intptr_t i = rusp_co_rq_head; i < rusp_co_rq_tail; i++) nq[i - rusp_co_rq_head] = rusp_co_rq[i & (rusp_co_rq_cap - 1)];
        free(rusp_co_rq);
        rusp_co_rq_tail -= rusp_co_rq_head; rusp_co_rq_head = 0;
        rusp_co_rq = nq; rusp_co_rq_cap = nc;
        return 1;
      }
      static inline int rusp_co_rq_push(intptr_t h) {
        if (rusp_co_rq_tail - rusp_co_rq_head == rusp_co_rq_cap && !rusp_co_rq_grow()) return 0;
        rusp_co_rq[rusp_co_rq_tail & (rusp_co_rq_cap - 1)] = h;
        rusp_co_rq_tail++;
        return 1;
      }

      /* Makes a parked coroutine ready (its park answers `why`): 1 when
         queued, 0 when it was not waiting. */
      static intptr_t rusp_co_ready(rusp_co *c, int why) {
        if ((c->state != CO_PARKED && c->state != CO_FRESH) || c->queued) return 0;
        if (c->external) {
          if (rusp_co_xq_n == rusp_co_xq_cap) {
            intptr_t nc = rusp_co_xq_cap ? rusp_co_xq_cap * 2 : 256;
            intptr_t *nq = (intptr_t *)realloc(rusp_co_xq, sizeof(intptr_t) * (size_t)nc);
            if (!nq) return 0;
            rusp_co_xq = nq; rusp_co_xq_cap = nc;
          }
          rusp_co_xq[rusp_co_xq_n++] = c->id;
          c->queued = 1; c->why = why;
          return 1;
        }
        if (!rusp_co_rq_push(c->id)) return 0;
        c->queued = 1; c->why = why;
        return 1;
      }
      intptr_t rusp_co_wake(intptr_t h) {
        rusp_co *c = rusp_co_get(h);
        return c ? rusp_co_ready(c, CO_WOKEN) : 0;
      }
      /* Rusp::Co.wake's first step: a coroutine the scheduler runs is
         queued here (1, or 0 when it was not waiting); 2 when its owner
         must wake it (a parked request, a Live stream). */
      intptr_t rusp_co_wake_fast(intptr_t h) {
        rusp_co *c = rusp_co_get(h);
        if (!c) return 0;
        if (c->external) return 2;
        return rusp_co_ready(c, CO_WOKEN);
      }
      /* h is resumed by its owner: woken or timed out, it goes on the
         queue rusp_co_ext_next drains instead of being run here. */
      intptr_t rusp_co_external(intptr_t h) {
        rusp_co *c = rusp_co_get(h);
        if (!c) return 0;
        c->external = 1;
        return 1;
      }
      /* The next woken external coroutine (oldest first), -1: none. */
      static intptr_t rusp_co_xq_head;
      intptr_t rusp_co_ext_next(void) {
        while (rusp_co_xq_head < rusp_co_xq_n) {
          intptr_t h = rusp_co_xq[rusp_co_xq_head++];
          rusp_co *c = rusp_co_get(h);
          if (c && c->queued && c->state == CO_PARKED) { c->queued = 0; return h; }
        }
        rusp_co_xq_head = rusp_co_xq_n = 0;
        return -1;
      }
      /* Due timers onto their queues (without running anything). */
      static void rusp_co_timers_due(void) {
        if (!rusp_co_th_n) return;
        intptr_t now = rusp_co_now_ms();
        while (rusp_co_th_n && rusp_co_th[0].at <= now) {
          rusp_co_timer_t t = rusp_co_th[0];
          rusp_co_th_pop();
          rusp_co *c = rusp_co_get(t.h);
          if (c && c->gen == t.gen && c->state == CO_PARKED) rusp_co_ready(c, CO_TIMEDOUT);
        }
      }

      /* Cancels h: its current or next park raises Rusp::Cancelled. */
      intptr_t rusp_co_cancel(intptr_t h) {
        rusp_co *c = rusp_co_get(h);
        if (!c || c->state == CO_FREE || c->state == CO_DONE) return 0;
        c->cancel = 1;
        if (c->state == CO_PARKED) rusp_co_ready(c, CO_CANCELLED);
        return 1;
      }

      static void rusp_co_th_push(intptr_t at, intptr_t h, intptr_t gen) {
        if (rusp_co_th_n == rusp_co_th_cap) {
          intptr_t nc = rusp_co_th_cap ? rusp_co_th_cap * 2 : 256;
          rusp_co_timer_t *nt = (rusp_co_timer_t *)realloc(rusp_co_th, sizeof(*nt) * (size_t)nc);
          if (!nt) return;
          rusp_co_th = nt; rusp_co_th_cap = nc;
        }
        intptr_t i = rusp_co_th_n++;
        while (i > 0) {
          intptr_t p = (i - 1) / 2;
          if (rusp_co_th[p].at <= at) break;
          rusp_co_th[i] = rusp_co_th[p]; i = p;
        }
        rusp_co_th[i].at = at; rusp_co_th[i].h = h; rusp_co_th[i].gen = gen;
      }
      static void rusp_co_th_pop(void) {
        rusp_co_timer_t last = rusp_co_th[--rusp_co_th_n];
        intptr_t i = 0;
        for (;;) {
          intptr_t l = 2 * i + 1;
          if (l >= rusp_co_th_n) break;
          intptr_t m = (l + 1 < rusp_co_th_n && rusp_co_th[l + 1].at < rusp_co_th[l].at) ? l + 1 : l;
          if (rusp_co_th[m].at >= last.at) break;
          rusp_co_th[i] = rusp_co_th[m]; i = m;
        }
        if (rusp_co_th_n > 0) rusp_co_th[i] = last;
      }

      /* Parks the running coroutine for at most ms (ms < 0: no limit).
         Answers as rusp_co_park; 3 when the time ran out. */
      /* (out of line: the park after it is then a tail call, and no frame of
         the way in stays on the parked coroutine's stack) */
      static __attribute__((noinline)) void rusp_co_set_timer(rusp_co *c, intptr_t ms) {
        c->wake_at = rusp_co_now_ms() + ms;
        rusp_co_th_push(c->wake_at, c->id, c->gen);
      }
      static inline intptr_t rusp_co_park_ms_c(rusp_co *c, intptr_t ms) {
        if (ms >= 0) rusp_co_set_timer(c, ms);
        return rusp_co_park_c(c);
      }
      intptr_t rusp_co_park_ms(intptr_t ms) {
        rusp_co *c = rusp_co_cur;
        return c ? rusp_co_park_ms_c(c, ms) : 0;
      }

      /* Rusp::Co.wait's first step: a coroutine the scheduler runs parks
         here (rusp_co_park_ms's answer); -3 when its owner parks it. */
      intptr_t rusp_co_wait_fast(intptr_t ms) {
        rusp_co *c = rusp_co_cur;
        if (!c) return 0;
        if (c->external) return -3;
        return rusp_co_park_ms_c(c, ms);
      }

      /* Moves due timers to the ready queue, then resumes ready coroutines
         (those woken meanwhile too) until the queue is empty or `budget`
         resumes ran. Answers how many ran. Finished coroutines' handles go
         back to the pool; a failed one is reported through Rusp.co_failed
         by its Ruby side before it is freed. */
      /* job slots of coroutines that failed in rusp_co_run, for their Ruby
         side to free (Rusp::Co.run_ready) */
      static intptr_t *rusp_co_fs; static intptr_t rusp_co_fs_n, rusp_co_fs_cap;
      intptr_t rusp_co_failed_slot(void) { return rusp_co_fs_n > 0 ? rusp_co_fs[--rusp_co_fs_n] : -1; }
      static void rusp_co_home_back(void) {
        if (!rusp_co_home_stale) return;
        rusp_co_home_load();
        rusp_co_home_stale = 0;
      }
      intptr_t rusp_co_run(intptr_t budget) {
        if (rusp_ac_deferred && !rusp_co_cur) { rusp_co *d = rusp_ac_deferred; rusp_ac_deferred = NULL; rusp_co_ready(d, CO_WOKEN); }
        rusp_co_timers_due();
        int nested = rusp_co_cur != NULL; /* (from a coroutine: no batching) */
        if (!nested) rusp_co_batch = 1;
        intptr_t outer_left = rusp_co_run_left;
        rusp_co_run_left = budget;
        while (rusp_co_rq_head < rusp_co_rq_tail && rusp_co_run_left > 0) {
          intptr_t h = rusp_co_rq[rusp_co_rq_head & (rusp_co_rq_cap - 1)];
          rusp_co_rq_head++;
          rusp_co *c = rusp_co_get(h);
          if (!c || !c->queued || (c->state != CO_PARKED && c->state != CO_FRESH)) continue;
          rusp_co_run_left--;
          intptr_t st = rusp_co_resume(h);
          if (st == -2) {
            /* (its stack holds a running coroutine: a nested run; it stays ready) */
            c->queued = 0; rusp_co_ready(c, c->why ? c->why : CO_WOKEN);
            break;
          }
          if (st == -1) {
            /* an exception its block did not rescue (a Rusp.spawn block:
               no rescue of its own, its stack keeps only the base handler);
               the one that came back, which a direct switch may have run */
            rusp_co *x = rusp_co_last;
            fprintf(stderr, "rusp: a coroutine failed: %s\\n", x->has_err ? x->err : "an exception");
            if (x->kind == 0) { /* (the other kinds free their slot as they start) */
              if (rusp_co_fs_n == rusp_co_fs_cap) {
                intptr_t nc = rusp_co_fs_cap ? rusp_co_fs_cap * 2 : 64;
                intptr_t *nf = (intptr_t *)realloc(rusp_co_fs, sizeof(intptr_t) * (size_t)nc);
                if (nf) { rusp_co_fs = nf; rusp_co_fs_cap = nc; }
              }
              if (rusp_co_fs_n < rusp_co_fs_cap) rusp_co_fs[rusp_co_fs_n++] = x->slot;
            }
            rusp_co_free(x->id);
          }
        }
        intptr_t ran = budget - rusp_co_run_left;
        rusp_co_run_left = outer_left;
        if (!nested) { rusp_co_batch = 0; rusp_co_home_back(); }
        if (rusp_co_rq_head == rusp_co_rq_tail) rusp_co_rq_head = rusp_co_rq_tail = 0;
        return ran;
      }

      /* The ready coroutine a parking one hands the stack to directly, in a
         batch: the queue's next, claimed, or NULL (back through the loop:
         not in a batch, c nested or resumed by its owner, the budget spent,
         nothing ready, or the next one's stack is c's own). */
      static inline __attribute__((always_inline)) rusp_co *rusp_co_direct_next(rusp_co *c) {
        if (!rusp_co_batch || c->resumer || c->external || rusp_co_run_left <= 0) return NULL;
        while (rusp_co_rq_head < rusp_co_rq_tail) {
          rusp_co *n = rusp_co_get(rusp_co_rq[rusp_co_rq_head & (rusp_co_rq_cap - 1)]);
          if (!n || !n->queued || (n->state != CO_PARKED && n->state != CO_FRESH) || n->external) { rusp_co_rq_head++; continue; }
          if (!rusp_co_claim(n)) return NULL; /* (c, running, holds its stack: the loop resumes it once c is parked) */
          rusp_co_rq_head++;
          rusp_co_run_left--;
          return n;
        }
        return NULL;
      }

      /* Milliseconds until the first timer (-1: none; 0: something is ready). */
      intptr_t rusp_co_next_ms(void) {
        if (rusp_co_rq_head < rusp_co_rq_tail || rusp_co_xq_head < rusp_co_xq_n || rusp_ac_deferred) return 0;
        while (rusp_co_th_n) {
          rusp_co *c = rusp_co_get(rusp_co_th[0].h);
          if (c && c->gen == rusp_co_th[0].gen && c->state == CO_PARKED) break;
          rusp_co_th_pop(); /* (stale: woken or cancelled since) */
        }
        if (!rusp_co_th_n) return -1;
        intptr_t d = rusp_co_th[0].at - rusp_co_now_ms();
        return d < 0 ? 0 : d;
      }

      /* ---- actors (lib/rusp/server/actor.rb) ---------------------------------
         An actor has no stack while it waits for a message: it is its Ruby
         object and an id. A message to an idle actor puts its id on the
         actors' ready ring; one coroutine, the runner (kind 3), pops ids and
         runs each actor's handler for what its mailbox holds, one actor
         after another on the same stack, with no switch between them. A
         handler that parks (a channel, a timer, an ask) parks the runner
         with it: that runner is then that actor's until the handler ends,
         and the ring goes on in a new runner. A runner that finds the ring
         empty, or another runner in charge, ends. */
      static int32_t *rusp_ac_q; static intptr_t rusp_ac_qh, rusp_ac_qt, rusp_ac_qcap; /* the ring: absolute positions, masked */
      /* A dead actor's id is reused only once every ring entry made before
         it died has been popped (a stale entry never reaches the id's next
         owner): freed ids wait here with the ring's tail at their death. */
      typedef struct { int32_t id; intptr_t at; } rusp_ac_limbo_t;
      static rusp_ac_limbo_t *rusp_ac_lim; static intptr_t rusp_ac_limh, rusp_ac_limt, rusp_ac_limcap;
      static intptr_t rusp_ac_n = 1, rusp_ac_live, rusp_ac_runs, rusp_ac_runners; /* (id 0 is never made: a state word of 0 means "not started") */
      static int rusp_ac_yielding;
      /* (the ring and the limbo double when full: positions stay absolute) */
      static __attribute__((noinline)) int rusp_ac_q_grow(void) {
        intptr_t nc = rusp_ac_qcap ? rusp_ac_qcap * 2 : 1024;
        int32_t *nq = (int32_t *)malloc(sizeof(int32_t) * (size_t)nc);
        if (!nq) return 0;
        for (intptr_t i = rusp_ac_qh; i < rusp_ac_qt; i++) nq[i & (nc - 1)] = rusp_ac_q[i & (rusp_ac_qcap - 1)];
        free(rusp_ac_q); rusp_ac_q = nq; rusp_ac_qcap = nc;
        return 1;
      }
      static __attribute__((noinline)) int rusp_ac_lim_grow(void) {
        intptr_t nc = rusp_ac_limcap ? rusp_ac_limcap * 2 : 256;
        rusp_ac_limbo_t *nl = (rusp_ac_limbo_t *)malloc(sizeof(rusp_ac_limbo_t) * (size_t)nc);
        if (!nl) return 0;
        for (intptr_t i = rusp_ac_limh; i < rusp_ac_limt; i++) nl[i & (nc - 1)] = rusp_ac_lim[i & (rusp_ac_limcap - 1)];
        free(rusp_ac_lim); rusp_ac_lim = nl; rusp_ac_limcap = nc;
        return 1;
      }
      /* A new runner, ready: it drains the ring when the scheduler gets to it. */
      static void rusp_ac_start(void) {
        intptr_t h = rusp_co_spawn_kind(0, 3);
        if (h < 0) return; /* (no coroutines: Rusp::Co.run_ready drains the ring on the loop's stack) */
        rusp_ac_runner = rusp_co_tab[h];
        rusp_ac_runners++;
        rusp_co_ready(rusp_ac_runner, CO_WOKEN);
      }
      /* The runner in charge parks (in a handler): the ring goes on in
         another, unless it is only letting the loop run (rusp_ac_yield). */
      static void rusp_ac_parked(rusp_co *c) {
        (void)c;
        if (rusp_ac_yielding) return;
        rusp_ac_runner = NULL;
        if (rusp_ac_qh < rusp_ac_qt) rusp_ac_start();
      }
      /* An id for a new actor. */
      intptr_t rusp_ac_alloc(void) {
        rusp_ac_live++;
        if (rusp_ac_limh < rusp_ac_limt) {
          rusp_ac_limbo_t *l = &rusp_ac_lim[rusp_ac_limh & (rusp_ac_limcap - 1)];
          if (l->at <= rusp_ac_qh) { rusp_ac_limh++; return l->id; }
        }
        return rusp_ac_n++;
      }
      /* A dead actor's id (reused once the ring has passed it). */
      intptr_t rusp_ac_free(intptr_t id) {
        if (rusp_ac_limt - rusp_ac_limh == rusp_ac_limcap && !rusp_ac_lim_grow()) return 0; /* (the id is lost, not reused) */
        rusp_ac_limbo_t *l = &rusp_ac_lim[rusp_ac_limt & (rusp_ac_limcap - 1)];
        l->id = (int32_t)id; l->at = rusp_ac_qt;
        rusp_ac_limt++;
        rusp_ac_live--;
        return 1;
      }
      /* The actor id goes on the ring (its Ruby side knows it is not there
         yet); a runner is started if none is in charge. */
      intptr_t rusp_ac_push(intptr_t id) {
        if (rusp_ac_qt - rusp_ac_qh == rusp_ac_qcap && !rusp_ac_q_grow()) return 0;
        rusp_ac_q[rusp_ac_qt & (rusp_ac_qcap - 1)] = (int32_t)id;
        rusp_ac_qt++;
        if (!rusp_ac_runner && rusp_co_ready_flag) rusp_ac_start();
        return 1;
      }
      /* A runner's next actor id: -1 when the ring is empty or another
         runner is in charge (the caller ends), -2 when it should let the
         loop run first (rusp_ac_yield). Off any runner (no coroutines) it
         just pops. */
      intptr_t rusp_ac_next(void) {
        rusp_co *c = rusp_co_cur;
        if (c) {
          if (c != rusp_ac_runner) {
            if (rusp_ac_runner) return -1;
            rusp_ac_runner = c;
          }
          if ((++rusp_ac_runs & 4095) == 0 && rusp_co_batch) return -2;
        }
        if (rusp_ac_qh == rusp_ac_qt) {
          if (c) rusp_ac_runner = NULL; /* (positions stay absolute: the limbo compares them) */
          return -1;
        }
        int32_t id = rusp_ac_q[rusp_ac_qh & (rusp_ac_qcap - 1)];
        rusp_ac_qh++;
        if (c) c->slot = id;
        return id;
      }
      /* The runner in charge lets the rest of the loop run (its other
         coroutines, its sockets, timers): it parks, still in charge, and
         the loop's next rusp_co_run resumes it first. */
      intptr_t rusp_ac_yield(void) {
        rusp_co *c = rusp_co_cur;
        if (!c || c != rusp_ac_runner || rusp_ac_deferred) return 0;
        rusp_ac_deferred = c;
        rusp_ac_yielding = 1;
        intptr_t r = rusp_co_park_c(c);
        rusp_ac_yielding = 0;
        return r;
      }
      /* The actor whose handler the running coroutine runs (-1: none). */
      intptr_t rusp_ac_self(void) {
        rusp_co *c = rusp_co_cur;
        return c && c->kind == 3 && c->state == CO_RUNNING ? c->slot : -1;
      }
      /* Ends the handler actor id is parked in (a runner parked with it is
         cancelled: Rusp::Cancelled at its park point). 1 when one was. */
      intptr_t rusp_ac_cancel(intptr_t id) {
        for (intptr_t i = 0; i < rusp_co_n; i++) {
          rusp_co *c = rusp_co_tab[i];
          if (c && c->kind == 3 && c->state == CO_PARKED && c->slot == id && c != rusp_ac_runner) {
            c->cancel = 1;
            rusp_co_ready(c, CO_CANCELLED);
            return 1;
          }
        }
        return 0;
      }
      /* 0 ids queued, 1 live actors, 2 ids ever made, 3 runners started */
      intptr_t rusp_ac_stat(intptr_t k) {
        switch (k) {
        case 0: return rusp_ac_qt - rusp_ac_qh; case 1: return rusp_ac_live; case 2: return rusp_ac_n; case 3: return rusp_ac_runners;
        default: return -1;
        }
      }

      /* ---- wakes from other threads ------------------------------------------
         C code running on another thread (a CPU pool doing a bcrypt) wakes
         the coroutine waiting for it with rusp_co_notify(h): the handle goes
         down a pipe whose read end the event loop watches, and the loop
         wakes it (Rusp::Co.drain_notify). The write end blocks rather than
         lose a wake; the read end never blocks the loop. */
      static int rusp_co_np[2] = {-1, -1};
      intptr_t rusp_co_notify_fd(void) {
        if (rusp_co_np[0] < 0) {
          int p[2];
          if (pipe(p) != 0) return -1;
          fcntl(p[0], F_SETFL, fcntl(p[0], F_GETFL) | O_NONBLOCK);
          fcntl(p[0], F_SETFD, FD_CLOEXEC);
          fcntl(p[1], F_SETFD, FD_CLOEXEC);
          rusp_co_np[0] = p[0]; rusp_co_np[1] = p[1];
        }
        return rusp_co_np[0];
      }
      intptr_t rusp_co_notify(intptr_t h) {
        if (rusp_co_np[1] < 0) return 0;
        intptr_t v = h;
        for (;;) {
          ssize_t w = write(rusp_co_np[1], &v, sizeof v);
          if (w == (ssize_t)sizeof v) return 1;
          if (w < 0 && errno == EINTR) continue;
          return 0;
        }
      }
      /* The next handle sent down the pipe, -1 when it is empty. */
      intptr_t rusp_co_notify_next(void) {
        if (rusp_co_np[0] < 0) return -1;
        intptr_t v;
        ssize_t r = read(rusp_co_np[0], &v, sizeof v);
        return r == (ssize_t)sizeof v ? v : -1;
      }

      /* 0 live, 1 parked, 2 stacks mapped, 3 pooled, 4 spawns, 5 switches,
         6 peak live, 7 stack bytes, 8 guard bytes, 9 ready queued, 10 timers,
         11 bytes in parked compact coroutines' copies, 12 compact parking on */
      intptr_t rusp_co_stat(intptr_t k) {
        switch (k) {
        case 0: return rusp_co_live; case 1: return rusp_co_parked; case 2: return rusp_co_mapped;
        case 3: return rusp_co_pooled; case 4: return rusp_co_spawns; case 5: return rusp_co_switches;
        case 6: return rusp_co_peak; case 7: return (intptr_t)rusp_co_stack; case 8: return (intptr_t)rusp_co_guard;
        case 9: return rusp_co_rq_tail - rusp_co_rq_head; case 10: return rusp_co_th_n;
        case 11: return rusp_co_saved_bytes; case 12: return rusp_co_compact_on;
        case 13: case 14: case 15: case 16: {
          /* what the parked coroutines hold, by part: 13 their structs, 14
             their saved roots, 15 their exception contexts, 16 their stack
             copies (allocated) */
          intptr_t t = 0;
          for (intptr_t i = 0; i < rusp_co_n; i++) {
            rusp_co *c = rusp_co_tab[i];
            if (!c || c->state != CO_PARKED) continue;
            if (k == 13) t += (intptr_t)sizeof(rusp_co);
            else if (k == 14) t += c->roots_heap ? (intptr_t)c->nroots * (intptr_t)sizeof(void **) : 0; /* (else on its stack, in its copy) */
            else if (k == 16) t += (intptr_t)c->save_cap;
            else if (c->exc && !c->xplain) {
              sp_exc_ctx_t *x = (sp_exc_ctx_t *)c->exc;
              t += (intptr_t)sizeof(sp_exc_ctx_t) + (intptr_t)x->ecap * (intptr_t)sizeof(sp_exc_saved_frame) + (intptr_t)x->ccap * (intptr_t)sizeof(sp_catch_saved_frame)
                 + (intptr_t)x->bcap * (intptr_t)sizeof(sp_brk_saved_frame) + (intptr_t)x->rcap * (intptr_t)sizeof(void *) + (intptr_t)x->rrcap * (intptr_t)sizeof(sp_poly_recur_frame);
            }
          }
          return t;
        }
        case 17: { /* the handlers a parked coroutine keeps armed, summed */
          intptr_t t = 0;
          for (intptr_t i = 0; i < rusp_co_n; i++) {
            rusp_co *c = rusp_co_tab[i];
            if (c && c->state == CO_PARKED) t += c->xplain ? 1 + c->xn : (c->exc ? ((sp_exc_ctx_t *)c->exc)->en : 0);
          }
          return t;
        }
        case 18: return rusp_co_preempts;
        default: return -1;
        }
      }

      #else /* threaded build or another CPU: no C coroutines (the Enumerator path) */
      intptr_t rusp_co_init(intptr_t stack_kb, intptr_t pool) { (void)stack_kb; (void)pool; return 0; }
      intptr_t rusp_co_available(void) { return 0; }
      intptr_t rusp_co_spawn(intptr_t slot) { (void)slot; return -1; }
      intptr_t rusp_co_spawn_kind(intptr_t slot, intptr_t kind) { (void)slot; (void)kind; return -1; }
      intptr_t rusp_co_resume(intptr_t h) { (void)h; return -2; }
      intptr_t rusp_co_free(intptr_t h) { (void)h; return 0; }
      const char *rusp_co_error(intptr_t h) { (void)h; return ""; }
      intptr_t rusp_co_park(void) { return 0; }
      intptr_t rusp_co_park_ms(intptr_t ms) { (void)ms; return 0; }
      intptr_t rusp_co_current(void) { return -1; }
      intptr_t rusp_co_slot(intptr_t h) { (void)h; return -1; }
      intptr_t rusp_co_can_park(intptr_t h) { (void)h; return 0; }
      intptr_t rusp_co_wake(intptr_t h) { (void)h; return 0; }
      intptr_t rusp_co_wake_fast(intptr_t h) { (void)h; return 0; }
      intptr_t rusp_co_wait_fast(intptr_t ms) { (void)ms; return 0; }
      intptr_t rusp_co_cancel(intptr_t h) { (void)h; return 0; }
      intptr_t rusp_co_external(intptr_t h) { (void)h; return 0; }
      intptr_t rusp_co_ext_next(void) { return -1; }
      intptr_t rusp_co_run(intptr_t budget) { (void)budget; return 0; }
      intptr_t rusp_co_failed_slot(void) { return -1; }
      intptr_t rusp_co_next_ms(void) { return -1; }
      intptr_t rusp_co_stat(intptr_t k) { (void)k; return 0; }
      intptr_t rusp_co_notify_fd(void) { return -1; }
      intptr_t rusp_co_notify(intptr_t h) { (void)h; return 0; }
      intptr_t rusp_co_notify_next(void) { return -1; }
      intptr_t rusp_co_preempt_init(intptr_t us) { (void)us; return 0; }
      intptr_t rusp_co_preempt_built(void) { return 0; }
      /* actors without coroutines: the ring only (drained on the loop's stack) */
      static int32_t *rusp_ac_q; static intptr_t rusp_ac_qh, rusp_ac_qt, rusp_ac_qcap, rusp_ac_n = 1, rusp_ac_live;
      typedef struct { int32_t id; intptr_t at; } rusp_ac_limbo_t; /* (as with coroutines: reused once the ring passed it) */
      static rusp_ac_limbo_t *rusp_ac_lim; static intptr_t rusp_ac_limh, rusp_ac_limt, rusp_ac_limcap;
      intptr_t rusp_ac_alloc(void) {
        rusp_ac_live++;
        if (rusp_ac_limh < rusp_ac_limt && rusp_ac_lim[rusp_ac_limh & (rusp_ac_limcap - 1)].at <= rusp_ac_qh)
          return rusp_ac_lim[rusp_ac_limh++ & (rusp_ac_limcap - 1)].id;
        return rusp_ac_n++;
      }
      intptr_t rusp_ac_free(intptr_t id) {
        rusp_ac_live--;
        if (rusp_ac_limt - rusp_ac_limh == rusp_ac_limcap) {
          intptr_t nc = rusp_ac_limcap ? rusp_ac_limcap * 2 : 256;
          rusp_ac_limbo_t *nl = (rusp_ac_limbo_t *)malloc(sizeof(rusp_ac_limbo_t) * (size_t)nc);
          if (!nl) return 0;
          for (intptr_t i = rusp_ac_limh; i < rusp_ac_limt; i++) nl[i & (nc - 1)] = rusp_ac_lim[i & (rusp_ac_limcap - 1)];
          free(rusp_ac_lim); rusp_ac_lim = nl; rusp_ac_limcap = nc;
        }
        rusp_ac_lim[rusp_ac_limt & (rusp_ac_limcap - 1)].id = (int32_t)id;
        rusp_ac_lim[rusp_ac_limt & (rusp_ac_limcap - 1)].at = rusp_ac_qt;
        rusp_ac_limt++;
        return 1;
      }
      intptr_t rusp_ac_push(intptr_t id) {
        if (rusp_ac_qt - rusp_ac_qh == rusp_ac_qcap) {
          intptr_t nc = rusp_ac_qcap ? rusp_ac_qcap * 2 : 1024;
          int32_t *nq = (int32_t *)malloc(sizeof(int32_t) * (size_t)nc);
          if (!nq) return 0;
          for (intptr_t i = rusp_ac_qh; i < rusp_ac_qt; i++) nq[i & (nc - 1)] = rusp_ac_q[i & (rusp_ac_qcap - 1)];
          free(rusp_ac_q); rusp_ac_q = nq; rusp_ac_qcap = nc;
        }
        rusp_ac_q[rusp_ac_qt++ & (rusp_ac_qcap - 1)] = (int32_t)id;
        return 1;
      }
      intptr_t rusp_ac_next(void) { return rusp_ac_qh == rusp_ac_qt ? -1 : rusp_ac_q[rusp_ac_qh++ & (rusp_ac_qcap - 1)]; }
      intptr_t rusp_ac_yield(void) { return 0; }
      intptr_t rusp_ac_self(void) { return -1; }
      intptr_t rusp_ac_cancel(intptr_t id) { (void)id; return 0; }
      intptr_t rusp_ac_stat(intptr_t k) { return k == 0 ? rusp_ac_qt - rusp_ac_qh : k == 1 ? rusp_ac_live : k == 2 ? rusp_ac_n : 0; }
      #endif
    C

    ffi_func :rusp_co_init, [:long, :long], :long
    ffi_func :rusp_co_available, [], :long
    ffi_func :rusp_co_spawn, [:long], :long
    ffi_func :rusp_co_spawn_kind, [:long, :long], :long
    ffi_func :rusp_co_resume, [:long], :long
    ffi_func :rusp_co_free, [:long], :long
    ffi_func :rusp_co_error, [:long], :str
    ffi_func :rusp_co_park, [], :long
    ffi_func :rusp_co_park_ms, [:long], :long
    ffi_func :rusp_co_current, [], :long
    ffi_func :rusp_co_slot, [:long], :long
    ffi_func :rusp_co_can_park, [:long], :long
    ffi_func :rusp_co_wake, [:long], :long
    ffi_func :rusp_co_wake_fast, [:long], :long
    ffi_func :rusp_co_wait_fast, [:long], :long
    ffi_func :rusp_co_cancel, [:long], :long
    ffi_func :rusp_co_external, [:long], :long
    ffi_func :rusp_co_ext_next, [], :long
    ffi_func :rusp_co_run, [:long], :long
    ffi_func :rusp_co_failed_slot, [], :long
    ffi_func :rusp_co_next_ms, [], :long
    ffi_func :rusp_co_stat, [:long], :long
    ffi_func :rusp_co_clock_ms, [], :long
    ffi_func :rusp_co_notify_fd, [], :long
    ffi_func :rusp_co_notify_next, [], :long
    ffi_func :rusp_co_preempt_init, [:long], :long
    ffi_func :rusp_co_preempt_built, [], :long
    ffi_func :rusp_ac_alloc, [], :long
    ffi_func :rusp_ac_free, [:long], :long
    ffi_func :rusp_ac_push, [:long], :long
    ffi_func :rusp_ac_next, [], :long
    ffi_func :rusp_ac_yield, [], :long
    ffi_func :rusp_ac_self, [], :long
    ffi_func :rusp_ac_cancel, [:long], :long
    ffi_func :rusp_ac_stat, [:long], :long

    WOKEN = 1
    CANCELLED = 2
    TIMEDOUT = 3

    # Coroutines on? Decided once, at the first use: RUSP_CO=0 keeps
    # Enumerator stacks; RUSP_CO_STACK_KB sizes the stacks (default 256);
    # RUSP_CO_POOL is how many finished coroutines keep their stack (or
    # stack copy) warm (default 64).
    #: () -> bool
    def self.on?
      s = $rusp_co_state
      return s == 1 if s != 0
      ok = ENV["RUSP_CO"] != "0" && Co.rusp_co_init(ENV["RUSP_CO_STACK_KB"].to_i, (ENV["RUSP_CO_POOL"] || "-1").to_i) == 1
      $rusp_co_state = ok ? 1 : 2
      Co.preempt_start if ok
      ok
    end

    # The preemption slice (RUSP_PREEMPT_MS, default 1; 0: off), where
    # the Spinel that built the program can preempt (rusp_co_preempt_built).
    # (sup_run's "cpu hog 1%", good requests per second at load ~260:
    # 0.5 ms 9.2k, 1 ms 9.1k, 2 ms 8.8k; the numbers behind the default)
    #: () -> void
    def self.preempt_start
      return nil if Co.rusp_co_preempt_built != 1
      v = ENV["RUSP_PREEMPT_MS"].to_s
      us = v.empty? ? 1000 : (v.to_f * 1000).to_i
      Co.rusp_co_preempt_init(us < 0 ? 0 : us)
      nil
    end

    # A job's slot in Rusp::CO_JOBS (what Rusp.co_entry runs).
    #: (untyped) -> Integer
    def self.attach(job)
      free = CO_FREE_SLOTS
      if free.empty?
        CO_JOBS << job
        CO_JOBS.size - 1
      else
        s = free.pop.to_i # (never nil here: an Integer, as Rusp.co_entry's C signature needs)
        CO_JOBS[s] = job
        s
      end
    end

    #: (Integer) -> void
    def self.release_slot(slot) # (not `detach`: Spinel takes that name for Process.detach, whose helper thread links the threaded runtime)
      return if slot < 0 || CO_JOBS[slot].nil?
      CO_JOBS[slot] = nil
      CO_FREE_SLOTS << slot
      nil
    end

    # A coroutine for the job in `slot`: its handle, or -1 (none: the
    # caller runs the job another way).
    #: (Integer) -> Integer
    def self.spawn(slot)
      return -1 unless on?
      Co.rusp_co_spawn(slot)
    end

    # The running coroutine's handle (-1: the loop's own stack).
    #: () -> Integer
    def self.current
      $rusp_co_state == 1 ? Co.rusp_co_current : -1
    end

    # Runs the loop-scheduled coroutines that are due (Rusp::Task); the
    # event loop calls it each pass, a program without one calls
    # Rusp::Co.run_all.
    #: () -> Integer
    def self.run_ready
      unless $rusp_co_state == 1
        Rusp.co_entry_runner(0) if Co.rusp_ac_stat(0) > 0 # (actors, without coroutines: on this stack)
        return 0
      end
      n = Co.rusp_co_run(1 << 20)
      while (s = Co.rusp_co_failed_slot) >= 0
        Co.release_slot(s)
      end
      n
    end

    # Runs scheduled coroutines until none is ready and no timer is set
    # (a program whose only "loop" is its tasks: a script, a benchmark).
    #: () -> void
    def self.run_all
      unless $rusp_co_state == 1
        Co.run_ready while Co.rusp_ac_stat(0) > 0 # (actors, without coroutines)
        return nil
      end
      loop do
        Co.run_ready
        d = Co.rusp_co_next_ms
        break if d < 0
        sleep(d / 1000.0) if d > 0
      end
      nil
    end

    # Parks the running coroutine until something wakes it (Co.wake), at
    # most ms milliseconds (-1: no limit). The job it runs decides how: a
    # parked request through the loop's park lists, a task through the C
    # scheduler. Answers WOKEN or TIMEDOUT (a wait may also end early:
    # callers check their condition again), raises Rusp::Cancelled when
    # cancelled, and answers 0 when there is nothing to park (the loop's
    # own stack, or inside an Enumerator).
    #: (Integer) -> Integer
    def self.wait(ms)
      r = Co.rusp_co_wait_fast(ms) # (a task or spawn: parked in C, no dispatch)
      if r == -3
        job = CO_JOBS[Co.rusp_co_slot(Co.rusp_co_current)]
        return 0 if job.nil?
        return job.co_wait(ms)
      end
      raise CANCEL if r == CANCELLED
      r
    end

    # Wakes the coroutine h if it waits (through the job it runs).
    #: (Integer) -> void
    def self.wake(h)
      return nil if h < 0 || Co.rusp_co_wake_fast(h) != 2
      s = Co.rusp_co_slot(h)
      return nil if s < 0
      job = CO_JOBS[s]
      job.co_wake(h) unless job.nil?
      nil
    end

    # Wakes the coroutines other threads asked for (rusp_co_notify), when
    # the loop sees the notify pipe readable.
    #: () -> void
    def self.drain_notify
      while (h = Co.rusp_co_notify_next) >= 0
        Co.wake(h)
      end
      nil
    end

    # Live coroutines, parked ones, stacks mapped, pooled, spawns,
    # switches, peak, stack and guard bytes (for the dashboard and tests).
    #: () -> Hash[String, Integer]
    def self.stats
      h = {} #: Hash[String, Integer]
      %w[live parked mapped pooled spawns switches peak stack_bytes guard_bytes ready timers saved_bytes compact
         parked_struct_bytes parked_root_bytes parked_exc_bytes parked_copy_bytes parked_handlers preempts].each_with_index do |k, i|
        h[k] = Co.rusp_co_stat(i)
      end
      h
    end
  end

  # What each slot's coroutine runs: a ParkedRequest, a LiveStream, a Task
  # (anything with co_run, co_wait and co_wake), nil when free.
  CO_JOBS = []
  CO_FREE_SLOTS = [0]
  CO_FREE_SLOTS.pop
  $rusp_co_state = 0 # 0: not decided, 1: on, 2: off
  NO_SPAWN = proc { nil }
  # A Rusp.spawn block until its coroutine starts, else NO_SPAWN: one per
  # slot, kept for the slot's next spawn (an Array of Procs would box them,
  # and calling one taken from it is the slow polymorphic call).
  class SpawnSlot
    attr_accessor :blk #: Proc
    def initialize
      @blk = NO_SPAWN
    end
  end
  CO_SPAWNS = [SpawnSlot.new]
  CO_SPAWNS.pop
  CO_SPAWN_FREE = [0]
  CO_SPAWN_FREE.pop

  # Where every coroutine starts (the C trampoline calls them by name):
  # co_entry for a job in CO_JOBS (a parked request, a Live stream), and
  # what an Enumerator stack runs when coroutines are off; co_entry_spawn
  # for a Rusp.spawn block; co_entry_task for a Rusp::Task. A negative
  # slot does nothing: the calls at load below keep the methods in every
  # build. (Their values are never used: Spinel then compiles them to C
  # functions returning void, which the trampoline's declarations say.)
  #: (Integer) -> void
  def self.co_entry(slot)
    return nil if slot < 0
    job = CO_JOBS[slot]
    return nil if job.nil?
    job.co_run
    Co.release_slot(slot)
    nil
  end
  Rusp.co_entry(-1)

  # (the block is the coroutine's from here: its slot is free at once)
  #: (Integer) -> void
  def self.co_entry_spawn(slot)
    return nil if slot < 0
    hs = CO_SPAWNS[slot]
    blk = hs.blk
    hs.blk = NO_SPAWN
    CO_SPAWN_FREE << slot
    blk.call
    nil
  end
  Rusp.co_entry_spawn(-1)

  # A unit of work on its own C coroutine, scheduled by the event loop
  # (Rusp::Co.run_ready each pass) -- for fan-out and background work that
  # waits:
  #
  #   tasks = urls.map { |u| Rusp::Task.spawn { fetch(u) } }
  #   bodies = tasks.map(&:value)          # parks the caller, not the loop
  #
  # An exception that escapes the block ends the task, not the loop: it is
  # kept and raised by #value (#error names it). #cancel raises
  # Rusp::Cancelled at the task's park point, so its ensure blocks run.
  # Without coroutines (RUSP_CO=0, a threaded build) the block runs at
  # once, inline.
  class Task
    attr_reader :error # the exception that ended it, or nil
    attr_reader :handle #: Integer
    attr_accessor :watcher # the Rusp::TaskSupervisor it is a child of (nil: none)
    attr_accessor :child_ix #: Integer # its place among the supervisor's children

    #: () { () -> untyped } -> Rusp::Task
    def self.spawn(&blk)
      t = Task.new(blk)
      t.start
      t
    end

    def initialize(blk)
      @blk = blk
      @result = nil
      @error = nil
      @done = false
      @handle = -1
      @watcher = nil
      @child_ix = -1
      @joiners = NO_JOINERS # (a list of its own once someone waits)
    end

    NO_JOINERS = [0].first(0).freeze

    # A task supervised from the start (Rusp::TaskSupervisor).
    def self.spawn_child(blk, sup, ix)
      t = Task.new(blk)
      t.watcher = sup
      t.child_ix = ix
      t.start
      t
    end

    #: () -> void
    def start
      if Co.on?
        free = CO_TASK_FREE
        slot = free.empty? ? CO_TASKS.size : free.pop.to_i
        if slot == CO_TASKS.size
          CO_TASKS << self
        else
          CO_TASKS[slot] = self
        end
        h = Co.rusp_co_spawn_kind(slot, 2)
        if h >= 0
          @handle = h
          Co.rusp_co_wake(h) # (queued: the loop's next pass starts it)
          return nil
        end
        CO_TASKS[slot] = NO_TASK
        free << slot
      end
      co_run
      nil
    end

    # ---- its coroutine's side (Rusp.co_entry, Co.wait, Co.wake) ----

    def co_run
      begin
        @result = @blk.call
      rescue => e
        @error = e
      end
      @done = true
      js = @joiners
      unless js.empty?
        @joiners = NO_JOINERS
        js.each { |h| Co.wake(h) }
      end
      w = @watcher
      w.child_exited(self) unless w.nil?
      nil
    end

    #: (Integer) -> Integer
    def co_wait(ms)
      r = Co.rusp_co_park_ms(ms)
      raise CANCEL if r == Co::CANCELLED
      r
    end

    #: (Integer) -> void
    def co_wake(h)
      Co.rusp_co_wake(h)
      nil
    end

    # ---- the caller's side ----

    #: () -> bool
    def done?
      @done
    end

    def alive?
      !@done
    end

    # Waits for the task (parking the caller when it runs on a coroutine,
    # else running the scheduled coroutines until this one is done) and
    # answers its result, raising what ended it.
    def value
      join
      e = @error
      raise e unless e.nil?
      @result
    end

    #: () -> Rusp::Task
    def join
      until @done
        me = Co.current
        if me >= 0
          @joiners = [me] if @joiners.frozen?
          @joiners << me unless @joiners.include?(me)
          Co.wait(-1)
        else
          Co.run_ready
          next if @done
          d = Co.rusp_co_next_ms
          break if d < 0
          sleep(d / 1000.0) if d > 0
        end
      end
      self
    end

    # Raises Rusp::Cancelled at its park point (its ensure blocks run).
    #: () -> bool
    def cancel
      return false if @done || @handle < 0
      Co.rusp_co_cancel(@handle) == 1
    end
  end
  NO_TASK = Task.new(NO_SPAWN)
  # (by slot: a Rusp::Task until its coroutine starts, else NO_TASK)
  CO_TASKS = [NO_TASK]
  CO_TASKS.pop
  CO_TASK_FREE = [0]
  CO_TASK_FREE.pop

  #: (Integer) -> void
  def self.co_entry_task(slot)
    return nil if slot < 0
    t = CO_TASKS[slot]
    CO_TASKS[slot] = NO_TASK
    CO_TASK_FREE << slot
    t.co_run
    nil
  end
  Rusp.co_entry_task(-1)

  # Fire and forget: the block runs on a C coroutine of its own, scheduled
  # by the loop, with no Rusp::Task to wait on (an exception that escapes
  # it is logged). The cheapest unit of concurrency: what a parked one
  # costs is the stack it used and a few words.
  #   Rusp.spawn { consume(queue) }
  # The block waits in CO_SPAWNS until its coroutine starts (no object of
  # its own: the Proc is the unit's only Ruby object). No rescue around
  # it: an exception that escapes the block ends at the coroutine's base,
  # which logs it -- one armed handler less for every parked spawn to keep.
  #: () { () -> untyped } -> Integer
  def self.spawn(&blk)
    if Co.on?
      free = CO_SPAWN_FREE
      if free.empty?
        slot = CO_SPAWNS.size
        hs = SpawnSlot.new
        CO_SPAWNS << hs
      else
        slot = free.pop.to_i
        hs = CO_SPAWNS[slot]
      end
      hs.blk = blk
      h = Co.rusp_co_spawn_kind(slot, 1)
      if h >= 0
        Co.rusp_co_wake(h)
        return h
      end
      hs.blk = NO_SPAWN
      free << slot
    end
    blk.call
    -1
  end

  # A supervisor of tasks, in process: its children are Rusp::Tasks, and
  # when one ends with an exception it is restarted by the strategy --
  #   :one_for_one   only that child;
  #   :one_for_all   every child (the others are cancelled first: their
  #                  ensure blocks run, then all start again in order);
  #   :rest_for_one  that child and the ones declared after it.
  # More than max_restarts restarts within within_ms and the supervisor
  # gives up: every child is cancelled and #failed? answers true (the
  # restart intensity; a crash loop is stopped, not retried forever).
  # Per child, restart: :permanent restarts after any exit, :transient
  # (the default) only after an exception, :temporary never.
  #
  #   sup = Rusp::TaskSupervisor.new(strategy: :rest_for_one)
  #   sup.child(:feed) { consume(feed) }
  #   sup.child(:indexer) { index(queue) }
  #   sup.start
  #
  # For children in processes of their own (a crash that takes the
  # process down), use Rusp.supervise (docs/fault-tolerance.md).
  class TaskSupervisor
    ONE_FOR_ONE = 0
    ONE_FOR_ALL = 1
    REST_FOR_ONE = 2
    PERMANENT = 0
    TRANSIENT = 1
    TEMPORARY = 2

    attr_reader :restarts #: Integer
    attr_reader :last_error # what the last crash raised

    def initialize(strategy: :one_for_one, max_restarts: 3, within_ms: 5000)
      st = strategy.to_s
      @strategy = st == "one_for_all" ? ONE_FOR_ALL : (st == "rest_for_one" ? REST_FOR_ONE : ONE_FOR_ONE)
      @max = max_restarts
      @within = within_ms
      @names = [""]
      @names.pop
      @bodies = [proc { nil }]
      @bodies.pop
      @policy = [0]
      @policy.pop
      @tasks = [Task.new(proc { nil })]
      @tasks.pop
      @stopping = [false] # per child: cancelled by the supervisor (its exit is no crash)
      @stopping.pop
      @times = [0] # recent restart times, oldest first
      @times.pop
      @pending = 0 # children being stopped before a group restart
      @restart_from = -1 # the first child the group restart starts again
      @restarts = 0
      @failed = false
      @last_error = nil
    end

    #: (untyped, ?restart: untyped) { () -> untyped } -> Rusp::TaskSupervisor
    def child(name, restart: :transient, &blk)
      r = restart.to_s
      @names << name.to_s
      @bodies << blk
      @policy << (r == "permanent" ? PERMANENT : (r == "temporary" ? TEMPORARY : TRANSIENT))
      @tasks << Task.new(blk)
      @stopping << false
      self
    end

    # Starts every child, in order.
    def start
      i = 0
      while i < @names.size
        start_child(i)
        i += 1
      end
      self
    end

    #: () -> bool
    def failed?
      @failed
    end

    # The running task of the child (by name), or nil.
    def [](name)
      i = @names.index(name.to_s)
      i.nil? ? nil : @tasks[i]
    end

    # Cancels every child, the last first.
    def stop
      i = @tasks.size - 1
      while i >= 0
        t = @tasks[i]
        unless t.done?
          @stopping[i] = true
          t.cancel
        end
        i -= 1
      end
      nil
    end

    # (Rusp::Task#co_run, on the exiting child's coroutine)
    #: (Rusp::Task) -> void
    def child_exited(t)
      i = t.child_ix
      return nil if i < 0 || i >= @tasks.size || !@tasks[i].equal?(t)
      if @stopping[i]
        @stopping[i] = false
        @pending -= 1 if @pending > 0
        start_group if @pending == 0 && @restart_from >= 0
        return nil
      end
      crashed = !t.error.nil?
      pol = @policy[i]
      return nil if @failed || pol == TEMPORARY || (pol == TRANSIENT && !crashed)
      @last_error = t.error if crashed
      return give_up unless note_restart
      if @strategy == ONE_FOR_ONE
        start_child(i)
        return nil
      end
      # the others go first (from the last), then the group starts again
      from = @strategy == ONE_FOR_ALL ? 0 : i
      @restart_from = from
      j = @tasks.size - 1
      while j >= from
        tj = @tasks[j]
        if j != i && !tj.done?
          @stopping[j] = true
          @pending += 1
          tj.cancel
        end
        j -= 1
      end
      start_group if @pending == 0
      nil
    end

    private

    def start_child(i)
      @tasks[i] = Task.spawn_child(@bodies[i], self, i)
      nil
    end

    def start_group
      from = @restart_from
      @restart_from = -1
      i = from
      while i < @tasks.size
        start_child(i) if @tasks[i].done?
        i += 1
      end
      nil
    end

    # One more restart: false when it is past the intensity.
    #: () -> bool
    def note_restart
      now = Co.rusp_co_clock_ms
      t = @times
      t.shift while !t.empty? && now - t[0] >= @within
      t << now
      @restarts += 1
      t.size <= @max
    end

    def give_up
      @failed = true
      stop
      nil
    end
  end

  # A FIFO between coroutines: #pop parks the caller while it is empty,
  # #push wakes the first waiter. A capacity > 0 bounds it: #push parks
  # while it is full (backpressure).
  class TaskChannel
    #: (?Integer) -> void
    def initialize(capacity = 0)
      @cap = capacity
      @buf = [nil]
      @buf.pop
      @head = 0
      # the coroutines waiting in #pop (takers) and in #push (givers),
      # oldest first: the first in an Integer (-1: none), the rest in a list
      # (one waiter is the rule: no Array work for it)
      @taker = -1
      @takers = [0]
      @takers.pop
      @giver = -1
      @givers = [0]
      @givers.pop
      @closed = false
    end

    # Values waiting in it.
    #: () -> Integer
    def queued
      @buf.size - @head
    end

    def closed?
      @closed
    end

    def push(v)
      raise TaskChannelError, "push to a closed channel" if @closed
      while @cap > 0 && queued >= @cap
        me = Co.rusp_co_current
        raise TaskChannelError, "channel full and not on a coroutine" if me < 0
        if @giver < 0
          @giver = me
        elsif @giver != me && !@givers.include?(me)
          @givers << me
        end
        Co.wait(-1)
        raise TaskChannelError, "push to a closed channel" if @closed
      end
      @buf << v
      t = @taker
      if t >= 0
        @taker = @takers.empty? ? -1 : @takers.shift.to_i
        Co.wake(t) if Co.rusp_co_wake_fast(t) == 2 # (a task's is queued by then; a request's through its job)
      end
      self
    end

    # The next value; nil once closed and empty. Waits at most ms (-1: no
    # limit), then raises Rusp::Cancelled.
    def pop(ms = -1)
      return nil if @head >= @buf.size && !pop_wait(ms)
      v = @buf[@head]
      @head += 1
      if @head == @buf.size # (drained: the list is reused from its start, nothing allocated)
        @buf.clear
        @head = 0
      else
        @buf[@head - 1] = nil
        if @head > 64 && @head * 2 > @buf.size
          @buf = @buf[@head..] || []
          @head = 0
        end
      end
      g = @giver
      if g >= 0
        @giver = @givers.empty? ? -1 : @givers.shift.to_i
        Co.wake(g) if Co.rusp_co_wake_fast(g) == 2
      end
      v
    end

    def close
      @closed = true
      ts = @takers + @givers
      ts.unshift(@giver) if @giver >= 0
      ts.unshift(@taker) if @taker >= 0
      @taker = -1
      @giver = -1
      @takers.clear
      @givers.clear
      ts.each { |h| Co.wake(h) }
      nil
    end

    private

    # (#pop's wait: true once a value is there, false when it is closed and empty)
    #: (Integer) -> bool
    def pop_wait(ms)
      deadline = ms < 0 ? 0 : Co.rusp_co_clock_ms + ms
      while @head >= @buf.size
        return false if @closed
        me = Co.rusp_co_current
        raise TaskChannelError, "channel empty and not on a coroutine" if me < 0
        left = -1
        if ms >= 0
          left = deadline - Co.rusp_co_clock_ms
          if left <= 0
            if @taker == me
              @taker = @takers.empty? ? -1 : @takers.shift.to_i
            else
              @takers.delete(me)
            end
            raise Cancelled, "timed out after #{ms} ms"
          end
        end
        if @taker < 0
          @taker = me
        elsif @taker != me && !@takers.include?(me)
          @takers << me
        end
        Co.wait(left)
      end
      true
    end
  end

  # Parks the running coroutine for ms milliseconds while the loop runs;
  # on the loop's own stack, sleeps.
  #: (Integer) -> void
  def self.sleep_ms(ms)
    deadline = Co.rusp_co_clock_ms + ms
    while (left = deadline - Co.rusp_co_clock_ms) > 0
      if Co.wait(left) == 0
        sleep(left / 1000.0)
        break
      end
    end
    nil
  end
end
require_relative "actor"
