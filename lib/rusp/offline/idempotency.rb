# Rusp::IdempotencyTable -- the store behind Idempotency-Key: one table in
# memory mapped before the workers fork, so a key seen by one worker is
# seen by all of them.
#
# A key moves through three states:
#
#   empty  ->  running (claimed by the request that saw it first)
#          ->  done    (the response is kept until the key expires)
#
# A second request with the key meets `running` (answered 409: the first is
# still at work) or `done` (answered with the kept response, if its
# fingerprint -- method, target, credentials and body -- is the first
# request's; a different request under a used key is refused). A claim not
# completed within its run time (a worker that died mid-request) counts as
# empty again.
#
# The table is sets of 8 slots; a key's set comes from its hash mixed with a
# seed chosen when the table is made. Each set has a lock word (a process
# that died holding it loses it after 2 s). A new key takes an empty or
# expired slot, else the done entry of its set that expires first; running
# entries are never taken, so a set of 8 running requests answers `full`.
# A slot holds a fixed number of response bytes: a longer response keeps
# its status and headers only (replayed with an empty body).
#
# No allocation on the request path but the copy of a replayed response;
# every operation is a lock, a scan of 8 slots and a memcpy.
module Rusp
  module IdempotencyTable
    ffi_source <<-C
      #include <stdint.h>
      #include <stdlib.h>
      #include <string.h>
      #include <time.h>
      #include <sched.h>
      #include <sys/types.h>
      #include <sys/mman.h>
      #if !defined(__APPLE__) && !defined(__FreeBSD__) && !defined(__OpenBSD__)
      #include <sys/random.h>
      #endif

      #define RUSP_IDEM_WAYS 8
      #define RUSP_IDEM_KEYMAX 200

      typedef struct {
        uint64_t seed;
        int64_t sets;
        int64_t data_max;
        int64_t slot_bytes;
        uint64_t pad[4];
      } rusp_idem_head;

      typedef struct { uint64_t lock; uint64_t pad[7]; } rusp_idem_set;

      typedef struct {
        uint64_t khash;
        uint64_t fhash;
        int64_t expires;   /* monotonic ms: the run deadline, then the TTL */
        int32_t state;     /* 0 empty, 1 running, 2 done */
        int32_t klen;
        int64_t dlen;
        char key[RUSP_IDEM_KEYMAX];
        /* then data_max bytes: a flag byte ('F' whole, 'T' head only) and the response */
      } rusp_idem_slot;

      static int64_t rusp_idem_now(void) {
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
      }

      static rusp_idem_head *rusp_idem_hd(intptr_t base) { return (rusp_idem_head *)(intptr_t)base; }

      static rusp_idem_set *rusp_idem_setp(intptr_t base, int64_t i) {
        return (rusp_idem_set *)((char *)(intptr_t)base + sizeof(rusp_idem_head)) + i;
      }

      static rusp_idem_slot *rusp_idem_slotp(intptr_t base, int64_t i) {
        rusp_idem_head *h = rusp_idem_hd(base);
        char *slots = (char *)(intptr_t)base + sizeof(rusp_idem_head) + sizeof(rusp_idem_set) * (size_t)h->sets;
        return (rusp_idem_slot *)(slots + (size_t)i * (size_t)h->slot_bytes);
      }

      /* Makes the table: `sets` sets of 8 slots, `data_max` response bytes
         each. 0 if the memory cannot be mapped. */
      intptr_t rusp_idem_create(intptr_t sets, intptr_t data_max) {
        if (sets < 1) sets = 1;
        if (data_max < 256) data_max = 256;
        size_t slot = (sizeof(rusp_idem_slot) + (size_t)data_max + 1 + 63) & ~(size_t)63;
        size_t n = sizeof(rusp_idem_head) + sizeof(rusp_idem_set) * (size_t)sets + slot * RUSP_IDEM_WAYS * (size_t)sets;
        void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) return 0;
        rusp_idem_head *h = (rusp_idem_head *)p;
        uint64_t seed = 0;
      #if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__)
        arc4random_buf(&seed, sizeof seed);
      #else
        if (getrandom(&seed, sizeof seed, 0) != (ssize_t)sizeof seed) seed = (uint64_t)(uintptr_t)p;
      #endif
        h->seed = seed | 1;
        h->sets = sets;
        h->data_max = data_max;
        h->slot_bytes = (int64_t)slot;
        return (intptr_t)(intptr_t)p;
      }

      /* FNV-1a over n bytes, continuing from h (0: start a new hash). */
      intptr_t rusp_idem_hash(const char *s, intptr_t n, intptr_t h) {
        uint64_t x = h ? (uint64_t)h : 0xcbf29ce484222325ull;
        for (intptr_t i = 0; i < n; i++) { x ^= (uint8_t)s[i]; x *= 0x100000001b3ull; }
        x ^= (uint64_t)n;
        return (intptr_t)(x ? x : 1);
      }

      static uint64_t rusp_idem_khash(intptr_t base, const char *key, intptr_t klen) {
        uint64_t x = (uint64_t)rusp_idem_hash(key, klen, 0) ^ rusp_idem_hd(base)->seed;
        x *= 0x9E3779B97F4A7C15ull;
        return x ? x : 1;
      }

      static int rusp_idem_lock(rusp_idem_set *s) {
        for (int i = 0; i < 200000; i++) {
          uint64_t now = (uint64_t)rusp_idem_now() | 1;
          uint64_t z = 0;
          if (__atomic_compare_exchange_n(&s->lock, &z, now, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return 1;
          uint64_t held = __atomic_load_n(&s->lock, __ATOMIC_RELAXED);
          if (held && now > held + 2000 &&
              __atomic_compare_exchange_n(&s->lock, &held, now, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return 1;
          if (i > 32) sched_yield();
        }
        return 0;
      }

      static void rusp_idem_unlock(rusp_idem_set *s) { __atomic_store_n(&s->lock, 0, __ATOMIC_RELEASE); }

      /* The slot of `key` in its set (live entries only), or -1. */
      static int64_t rusp_idem_find(intptr_t base, int64_t set, uint64_t kh, const char *key, intptr_t klen, int64_t now) {
        for (int i = 0; i < RUSP_IDEM_WAYS; i++) {
          int64_t si = set * RUSP_IDEM_WAYS + i;
          rusp_idem_slot *sl = rusp_idem_slotp(base, si);
          if (sl->state == 0 || sl->expires <= now) continue;
          if (sl->khash == kh && sl->klen == klen && memcmp(sl->key, key, (size_t)klen) == 0) return si;
        }
        return -1;
      }

      /* Claims `key` for a request with fingerprint fh. The answer is
         slot << 3 | code: 1 claimed (run the request; the claim lasts run_ms),
         2 done (replay the kept response), 3 running elsewhere, 4 used by a
         different request, 5 no slot free, 6 not a usable key. */
      intptr_t rusp_idem_claim(intptr_t base, const char *key, intptr_t klen, intptr_t fh, intptr_t run_ms) {
        if (!base || klen <= 0 || klen > RUSP_IDEM_KEYMAX) return 6;
        rusp_idem_head *h = rusp_idem_hd(base);
        uint64_t kh = rusp_idem_khash(base, key, klen);
        int64_t set = (int64_t)((kh >> 33) % (uint64_t)h->sets);
        rusp_idem_set *st = rusp_idem_setp(base, set);
        if (!rusp_idem_lock(st)) return 5;
        int64_t now = rusp_idem_now();
        intptr_t out;
        int64_t hit = rusp_idem_find(base, set, kh, key, klen, now);
        if (hit >= 0) {
          rusp_idem_slot *sl = rusp_idem_slotp(base, hit);
          int code = sl->state == 1 ? 3 : (sl->fhash == (uint64_t)fh ? 2 : 4);
          out = (intptr_t)(hit << 3) | code;
        } else {
          int64_t victim = -1, vexp = INT64_MAX;
          for (int i = 0; i < RUSP_IDEM_WAYS; i++) {
            int64_t si = set * RUSP_IDEM_WAYS + i;
            rusp_idem_slot *sl = rusp_idem_slotp(base, si);
            if (sl->state == 0 || sl->expires <= now) { victim = si; break; }
            if (sl->state == 2 && sl->expires < vexp) { vexp = sl->expires; victim = si; }
          }
          if (victim < 0) {
            out = 5;
          } else {
            rusp_idem_slot *sl = rusp_idem_slotp(base, victim);
            sl->khash = kh;
            sl->fhash = (uint64_t)fh;
            sl->klen = (int32_t)klen;
            memcpy(sl->key, key, (size_t)klen);
            sl->dlen = 0;
            sl->expires = now + (run_ms > 0 ? run_ms : 60000);
            sl->state = 1;
            out = (intptr_t)(victim << 3) | 1;
          }
        }
        rusp_idem_unlock(st);
        return out;
      }

      /* Ends the running claim on `key`: keeps head+body for ttl_ms (head
         only if both do not fit). 1 kept whole, 2 head only, 0 no claim. */
      intptr_t rusp_idem_complete(intptr_t base, const char *key, intptr_t klen, const char *head, intptr_t hlen,
                              const char *body, intptr_t blen, intptr_t ttl_ms) {
        if (!base || klen <= 0 || klen > RUSP_IDEM_KEYMAX) return 0;
        rusp_idem_head *h = rusp_idem_hd(base);
        uint64_t kh = rusp_idem_khash(base, key, klen);
        int64_t set = (int64_t)((kh >> 33) % (uint64_t)h->sets);
        rusp_idem_set *st = rusp_idem_setp(base, set);
        if (!rusp_idem_lock(st)) return 0;
        int64_t now = rusp_idem_now();
        intptr_t out = 0;
        int64_t hit = rusp_idem_find(base, set, kh, key, klen, now);
        if (hit >= 0 && rusp_idem_slotp(base, hit)->state == 1) {
          rusp_idem_slot *sl = rusp_idem_slotp(base, hit);
          char *d = (char *)(sl + 1);
          if (hlen < 0) hlen = 0;
          if (blen < 0) blen = 0;
          if (hlen > h->data_max) hlen = h->data_max;
          int whole = hlen + blen <= h->data_max;
          d[0] = whole ? 'F' : 'T';
          memcpy(d + 1, head, (size_t)hlen);
          if (whole && blen > 0) memcpy(d + 1 + hlen, body, (size_t)blen);
          sl->dlen = 1 + hlen + (whole ? blen : 0);
          sl->expires = now + (ttl_ms > 0 ? ttl_ms : 1);
          sl->state = 2;
          out = whole ? 1 : 2;
        }
        rusp_idem_unlock(st);
        return out;
      }

      /* Drops the running claim on `key` (the request may run again). */
      intptr_t rusp_idem_release(intptr_t base, const char *key, intptr_t klen) {
        if (!base || klen <= 0 || klen > RUSP_IDEM_KEYMAX) return 0;
        rusp_idem_head *h = rusp_idem_hd(base);
        uint64_t kh = rusp_idem_khash(base, key, klen);
        int64_t set = (int64_t)((kh >> 33) % (uint64_t)h->sets);
        rusp_idem_set *st = rusp_idem_setp(base, set);
        if (!rusp_idem_lock(st)) return 0;
        int64_t hit = rusp_idem_find(base, set, kh, key, klen, rusp_idem_now());
        intptr_t out = 0;
        if (hit >= 0 && rusp_idem_slotp(base, hit)->state == 1) {
          rusp_idem_slotp(base, hit)->state = 0;
          out = 1;
        }
        rusp_idem_unlock(st);
        return out;
      }

      /* The kept response of `key` (flag byte first), "" when there is none. */
      static _Thread_local char *rusp_idem_buf;
      static _Thread_local intptr_t rusp_idem_cap;
      const char *rusp_idem_fetch(intptr_t base, const char *key, intptr_t klen) {
        sp_ffi_bin_len = 0;
        if (!base || klen <= 0 || klen > RUSP_IDEM_KEYMAX) return "";
        rusp_idem_head *h = rusp_idem_hd(base);
        uint64_t kh = rusp_idem_khash(base, key, klen);
        int64_t set = (int64_t)((kh >> 33) % (uint64_t)h->sets);
        rusp_idem_set *st = rusp_idem_setp(base, set);
        if (!rusp_idem_lock(st)) return "";
        int64_t hit = rusp_idem_find(base, set, kh, key, klen, rusp_idem_now());
        intptr_t n = 0;
        if (hit >= 0 && rusp_idem_slotp(base, hit)->state == 2) {
          rusp_idem_slot *sl = rusp_idem_slotp(base, hit);
          n = (intptr_t)sl->dlen;
          if (n > rusp_idem_cap) {
            char *nb = realloc(rusp_idem_buf, (size_t)n);
            if (nb) { rusp_idem_buf = nb; rusp_idem_cap = n; } else n = 0;
          }
          if (n > 0) memcpy(rusp_idem_buf, (char *)(sl + 1), (size_t)n);
        }
        rusp_idem_unlock(st);
        sp_ffi_bin_len = (int)n;
        return n > 0 ? rusp_idem_buf : "";
      }

      /* Live entries (running or done): tests and the dashboard. */
      intptr_t rusp_idem_count(intptr_t base) {
        if (!base) return 0;
        rusp_idem_head *h = rusp_idem_hd(base);
        int64_t now = rusp_idem_now();
        intptr_t n = 0;
        for (int64_t i = 0; i < h->sets * RUSP_IDEM_WAYS; i++) {
          rusp_idem_slot *sl = rusp_idem_slotp(base, i);
          if (sl->state != 0 && sl->expires > now) n++;
        }
        return n;
      }

      /* The set a key maps to (tests). */
      intptr_t rusp_idem_set_of(intptr_t base, const char *key, intptr_t klen) {
        if (!base) return -1;
        return (intptr_t)((rusp_idem_khash(base, key, klen) >> 33) % (uint64_t)rusp_idem_hd(base)->sets);
      }
    C
    ffi_func :rusp_idem_create, [:long, :long], :long
    ffi_func :rusp_idem_hash, [:str, :long, :long], :long
    ffi_func :rusp_idem_claim, [:long, :str, :long, :long, :long], :long
    ffi_func :rusp_idem_complete, [:long, :str, :long, :str, :long, :str, :long, :long], :long
    ffi_func :rusp_idem_release, [:long, :str, :long], :long
    ffi_func :rusp_idem_fetch, [:long, :str, :long], :binstr
    ffi_func :rusp_idem_count, [:long], :long
    ffi_func :rusp_idem_set_of, [:long, :str, :long], :long
  end

  # The Ruby face of the table (the C does the work).
  class IdempotencyStore
    CLAIMED = 1
    DONE = 2
    RUNNING = 3
    MISMATCH = 4
    FULL = 5
    INVALID = 6

    attr_reader :base #: Integer

    #: (Integer, Integer) -> void
    def initialize(slots, response_bytes)
      sets = (slots + 7) / 8
      sets = 1 if sets < 1
      @base = IdempotencyTable.rusp_idem_create(sets, response_bytes)
    end

    #: () -> bool
    def ready?
      @base != 0
    end

    # The fingerprint of a request: method, target, credentials, body.
    #: (String, String, String, String) -> Integer
    def self.fingerprint(verb, target, auth, body)
      h = IdempotencyTable.rusp_idem_hash(verb, verb.bytesize, 0)
      h = IdempotencyTable.rusp_idem_hash(target, target.bytesize, h)
      h = IdempotencyTable.rusp_idem_hash(auth, auth.bytesize, h)
      IdempotencyTable.rusp_idem_hash(body, body.bytesize, h)
    end

    # One of the codes above (CLAIMED: run the request).
    #: (String, Integer, Integer) -> Integer
    def claim(key, fingerprint, run_ms)
      IdempotencyTable.rusp_idem_claim(@base, key, key.bytesize, fingerprint, run_ms) & 7
    end

    # Keeps the response for ttl_ms: 1 whole, 2 head only, 0 no claim.
    #: (String, String, String, Integer) -> Integer
    def complete(key, head, body, ttl_ms)
      IdempotencyTable.rusp_idem_complete(@base, key, key.bytesize, head, head.bytesize, body, body.bytesize, ttl_ms)
    end

    #: (String) -> bool
    def release(key)
      IdempotencyTable.rusp_idem_release(@base, key, key.bytesize) == 1
    end

    # The kept bytes ("" for none): a flag ("F" whole, "T" head only), then
    # the head and the body.
    #: (String) -> String
    def fetch(key)
      IdempotencyTable.rusp_idem_fetch(@base, key, key.bytesize).b
    end

    #: () -> Integer
    def live_count
      IdempotencyTable.rusp_idem_count(@base)
    end

    #: (String) -> Integer
    def set_of(key)
      IdempotencyTable.rusp_idem_set_of(@base, key, key.bytesize)
    end
  end
end
