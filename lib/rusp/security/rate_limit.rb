# Rusp::RateLimitTable -- the shared counters behind `rate_limit` and
# Rusp.throttled?: fixed windows in memory mapped before the workers fork,
# updated with atomics, so a limit holds across the whole server.
#
# The table was direct-mapped: two keys landing in the same slot reset
# each other's window, so a client could clear its own count (or a
# victim's) by sending requests whose key collides -- the limiter failed
# open. Now each key maps to a set of 4 slots (one 64-byte cache line):
#
#   * a key already in its set is counted there (one atomic add);
#   * a new key takes an empty slot, else one whose window has passed,
#     else the slot with the fewest hits in this window (LRU-like by
#     count: a client close to its limit is the last to be evicted, and
#     evicting it needs 4 other live keys with more hits in the same set);
#   * the set index mixes the key with a random seed chosen when the
#     table is made (Spinel's String#hash is not seeded, so set flooding
#     cannot be planned offline);
#   * if the set keeps changing under it (8 tries), the hit counts as over
#     any limit: contention fails closed.
#
# No allocation: the table is mapped once; a hit is a few loads and one
# compare-and-swap or add.
module Rusp
  module RateLimitTable
    ffi_source <<~C
      #include <stdint.h>
      #include <stdlib.h>
      #include <sys/types.h>
      #include <sys/mman.h>
      #if !defined(__APPLE__) && !defined(__FreeBSD__) && !defined(__OpenBSD__)
      #include <sys/random.h>
      #endif

      typedef struct { uint64_t key; uint64_t wc; } rusp_rls; /* wc: window << 32 | count */
      #define RUSP_RLS_WAYS 4
      #define RUSP_RLS_SETS 16384
      #define RUSP_RLS_HEAD 4 /* one cache line in front: the seed */

      void *rusp_shared_map(const char *tag, size_t n, int *fresh); /* native.rb */
      intptr_t rusp_rls_create(void) {
        size_t n = sizeof(rusp_rls) * (RUSP_RLS_HEAD + RUSP_RLS_WAYS * RUSP_RLS_SETS);
        int fresh = 1;
        void *p = rusp_shared_map("rls", n, &fresh);
        if (!p) return 0;
        if (!fresh) return (intptr_t)(intptr_t)p; /* (seeded by the process that made it) */
        uint64_t seed = 0;
      #if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__)
        arc4random_buf(&seed, sizeof seed);
      #else
        if (getrandom(&seed, sizeof seed, 0) != (ssize_t)sizeof seed) seed = (uint64_t)(uintptr_t)p;
      #endif
        ((rusp_rls *)p)->key = seed | 1;
        return (intptr_t)(intptr_t)p;
      }

      static rusp_rls *rusp_rls_set(intptr_t base, uint64_t k) {
        rusp_rls *t = (rusp_rls *)(intptr_t)base;
        uint64_t h = (k ^ t->key) * 0x9E3779B97F4A7C15ull;
        return t + RUSP_RLS_HEAD + (size_t)((h >> 40) % RUSP_RLS_SETS) * RUSP_RLS_WAYS;
      }

      /* Which set `key` maps to (tests). */
      intptr_t rusp_rls_set_of(intptr_t base, intptr_t key) {
        uint64_t k = (uint64_t)key ? (uint64_t)key : 1;
        return (intptr_t)((rusp_rls_set(base, k) - (rusp_rls *)(intptr_t)base - RUSP_RLS_HEAD) / RUSP_RLS_WAYS);
      }

      /* Counts one hit for `key` in window `win`; answers the count so far
         in that window (0x7fffffff under contention: over any limit). */
      intptr_t rusp_rls_hit(intptr_t base, intptr_t key, intptr_t win) {
        if (!base) return 0;
        uint64_t k = (uint64_t)key ? (uint64_t)key : 1; /* 0 marks an empty slot */
        uint64_t w = (uint64_t)(uint32_t)win;
        rusp_rls *set = rusp_rls_set(base, k);
        for (int attempt = 0; attempt < 8; attempt++) {
          int victim = 0, retry = 0;
          uint64_t vkey = 0, vscore = UINT64_MAX;
          for (int i = 0; i < RUSP_RLS_WAYS; i++) {
            rusp_rls *s = set + i;
            uint64_t sk = __atomic_load_n(&s->key, __ATOMIC_ACQUIRE);
            uint64_t cur = __atomic_load_n(&s->wc, __ATOMIC_ACQUIRE);
            if (sk == k) {
              if ((cur >> 32) == w) return (intptr_t)(__atomic_add_fetch(&s->wc, 1, __ATOMIC_ACQ_REL) & 0xffffffffu);
              if (__atomic_compare_exchange_n(&s->wc, &cur, (w << 32) | 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return 1;
              retry = 1;
              break;
            }
            uint64_t score = sk == 0 ? 0 : (cur >> 32) != w ? 1 : 2 + (cur & 0xffffffffu);
            if (score < vscore) { vscore = score; victim = i; vkey = sk; }
          }
          if (retry) continue;
          rusp_rls *v = set + victim;
          if (__atomic_compare_exchange_n(&v->key, &vkey, k, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            __atomic_store_n(&v->wc, (w << 32) | 1, __ATOMIC_RELEASE);
            return 1;
          }
        }
        return 0x7fffffff;
      }
    C
    ffi_func :rusp_rls_create, [], :long
    ffi_func :rusp_rls_hit, [:long, :long, :long], :long
    ffi_func :rusp_rls_set_of, [:long, :long], :long
  end
end
