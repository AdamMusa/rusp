/* The rusp command's native front end (cli/preload.rb compiles it once per
 * Rusp version into the cache and links it as tmp/rusp_preload/client).
 *
 * exe/rusp runs it when the app's preloader listens: it hands the preloader
 * the command line, the folder, the environment and its own standard input,
 * output and error (SCM_RIGHTS), then waits for the exit status, passing on
 * the signals it gets (Ctrl-C) to the command's process group. No Ruby
 * starts on this path. When the preloader cannot serve the command ("F"),
 * or is not there, it runs the Ruby launcher instead: ruby -x exe/rusp.
 *
 *   client ARGS...          run `rusp ARGS...`
 *   client --rusp-hash DIR  print the app's and Rusp's file stamps (the
 *                           preloader's own reference, computed the same way)
 *
 * The stamps are what keeps a preloaded answer from being stale: every file
 * the app is made of (app/ config/ db/ lib/ public/ vendor/ gems/ and the
 * files beside them), its path, size and modification time, hashed here on
 * every command in a fraction of a millisecond; tmp/rusp_preload/watch lists
 * Rusp's own files the preloader holds in memory. */
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern char **environ;

#define PRELOAD_DIR "tmp/rusp_preload"

static const char *exe_path(void) {
  const char *e = getenv("RUSP_PRELOAD_EXE");
  return (e && *e) ? e : NULL;
}

/* The Ruby launcher, as if the preloader were not there. */
static void fallback(int argc, char **argv) {
  const char *exe = exe_path();
  if (!exe) {
    fprintf(stderr, "rusp: the preloader cannot run this command and RUSP_PRELOAD_EXE is not set\n");
    exit(1);
  }
  setenv("RUSP_PRELOAD_FALLBACK", "1", 1);
  char **args = calloc((size_t)argc + 4, sizeof(char *));
  int n = 0;
  args[n++] = "ruby";
  args[n++] = "-x";
  args[n++] = (char *)exe;
  for (int i = 1; i < argc; i++) args[n++] = argv[i];
  args[n] = NULL;
  execvp("ruby", args);
  perror("rusp: ruby");
  exit(127);
}

/* ---- stamps -------------------------------------------------------------- */

static uint64_t fnv(uint64_t h, const void *p, size_t n) {
  const unsigned char *b = p;
  for (size_t i = 0; i < n; i++) { h ^= b[i]; h *= 1099511628211ULL; }
  return h;
}

static uint64_t stamp_file(uint64_t h, const char *path, const struct stat *st) {
  char buf[96];
#ifdef __APPLE__
  long long s = (long long)st->st_mtimespec.tv_sec, ns = (long long)st->st_mtimespec.tv_nsec;
#else
  long long s = (long long)st->st_mtim.tv_sec, ns = (long long)st->st_mtim.tv_nsec;
#endif
  int n = snprintf(buf, sizeof buf, " %lld.%09lld %lld %llu\n", s, ns, (long long)st->st_size, (unsigned long long)st->st_ino);
  h = fnv(h, path, strlen(path));
  return fnv(h, buf, (size_t)n);
}

static int db_file(const char *name) {
  /* the app's SQLite databases: the db stamp, not the app's */
  return strstr(name, ".sqlite3") || strstr(name, ".sqlite") || (strlen(name) > 3 && strcmp(name + strlen(name) - 3, ".db") == 0) ||
         strstr(name, ".db-");
}

static int skipped(const char *name) {
  size_t n = strlen(name);
  if (name[0] == '.') return 1; /* .DS_Store, an editor's .x.swp, .git */
  if (n && name[n - 1] == '~') return 1;
  if (strcmp(name, "node_modules") == 0) return 1;
  return 0;
}

static int cmp_str(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }

/* A folder, depth first, entries in name order. */
static void walk(const char *dir, uint64_t *app, uint64_t *db, int in_db) {
  DIR *d = opendir(dir);
  if (!d) return;
  char **names = NULL;
  size_t cnt = 0, cap = 0;
  struct dirent *e;
  while ((e = readdir(d))) {
    if (skipped(e->d_name)) continue;
    if (cnt == cap) { cap = cap ? cap * 2 : 32; names = realloc(names, cap * sizeof(char *)); }
    names[cnt++] = strdup(e->d_name);
  }
  closedir(d);
  if (cnt) qsort(names, cnt, sizeof(char *), cmp_str);
  char path[PATH_MAX];
  for (size_t i = 0; i < cnt; i++) {
    snprintf(path, sizeof path, "%s/%s", dir, names[i]);
    struct stat st;
    if (lstat(path, &st) == 0) {
      if (S_ISDIR(st.st_mode)) {
        walk(path, app, db, in_db);
      } else if (in_db && db_file(names[i])) {
        if (!strstr(names[i], "-shm")) *db = stamp_file(*db, path, &st); /* (-shm changes on reads) */
      } else {
        *app = stamp_file(*app, path, &st);
      }
    }
    free(names[i]);
  }
  free(names);
}

static const char *APP_DIRS[] = {"app", "config", "db", "lib", "public", "vendor", "gems", NULL};
static const char *APP_FILES[] = {"Gemfile", "Gemfile.lock", "rusp.lock", "package.json", "app.rb", ".env", ".env.development", ".env.local", ".env.development.local", NULL};

/* The app's stamp, its databases' and Rusp's own (the watch list), as hex. */
static void stamps(char *app_hex, char *db_hex, char *code_hex) {
  uint64_t app = 1469598103934665603ULL, db = app, code = app;
  for (int i = 0; APP_DIRS[i]; i++) walk(APP_DIRS[i], &app, &db, strcmp(APP_DIRS[i], "db") == 0);
  struct stat st;
  for (int i = 0; APP_FILES[i]; i++) {
    if (stat(APP_FILES[i], &st) == 0) app = stamp_file(app, APP_FILES[i], &st);
    else app = fnv(app, "-", 1);
  }
  FILE *w = fopen(PRELOAD_DIR "/watch", "r");
  if (w) {
    char line[PATH_MAX + 2];
    while (fgets(line, sizeof line, w)) {
      size_t n = strlen(line);
      while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
      if (!n) continue;
      if (stat(line, &st) == 0) code = stamp_file(code, line, &st);
      else code = fnv(code, line, n);
    }
    fclose(w);
  } else {
    code = 0;
  }
  sprintf(app_hex, "%016llx", (unsigned long long)app);
  sprintf(db_hex, "%016llx", (unsigned long long)db);
  sprintf(code_hex, "%016llx", (unsigned long long)code);
}

/* ---- the app's folder ---------------------------------------------------- */

static int is_app(const char *dir) {
  char p[PATH_MAX];
  struct stat st;
  snprintf(p, sizeof p, "%s/config/routes.rb", dir);
  return stat(p, &st) == 0 && S_ISREG(st.st_mode);
}

/* The app folder holding the current one (as cli/app_root.rb finds it). */
static int find_root(char *out) {
  char d[PATH_MAX];
  if (!getcwd(d, sizeof d)) return 0;
  for (;;) {
    if (is_app(d)) { strcpy(out, d); return 1; }
    char *slash = strrchr(d, '/');
    if (!slash) return 0;
    if (slash == d) { if (d[1] == 0) return 0; d[1] = 0; continue; }
    *slash = 0;
  }
}

/* ---- the request ----------------------------------------------------------- */

typedef struct { char *p; size_t n, cap; } buf_t;

static void put(buf_t *b, const char *s, size_t n) {
  if (b->n + n + 1 > b->cap) { b->cap = (b->n + n + 1) * 2; b->p = realloc(b->p, b->cap); }
  memcpy(b->p + b->n, s, n);
  b->n += n;
}

static void put_str(buf_t *b, const char *s) { put(b, s, strlen(s)); put(b, "", 1); }

static void put_num(buf_t *b, long long v) { char t[32]; snprintf(t, sizeof t, "%lld", v); put_str(b, t); }

static volatile pid_t child_pgid = 0;

static void forward(int sig) {
  if (child_pgid > 0) kill(-child_pgid, sig);
}

static int write_all(int fd, const char *p, size_t n) {
  while (n) {
    ssize_t w = write(fd, p, n);
    if (w < 0) { if (errno == EINTR) continue; return -1; }
    p += w; n -= (size_t)w;
  }
  return 0;
}

int main(int argc, char **argv) {
  struct timeval t0;
  gettimeofday(&t0, NULL);
  if (argc == 3 && strcmp(argv[1], "--rusp-hash") == 0) {
    if (chdir(argv[2]) != 0) return 1;
    char a[17], d[17], c[17];
    stamps(a, d, c);
    printf("%s %s %s\n", a, d, c);
    return 0;
  }
  char root[PATH_MAX], cwd[PATH_MAX];
  if (!getcwd(cwd, sizeof cwd) || !find_root(root)) fallback(argc, argv);
  if (chdir(root) != 0) fallback(argc, argv);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  struct sockaddr_un sa;
  memset(&sa, 0, sizeof sa);
  sa.sun_family = AF_UNIX;
  strcpy(sa.sun_path, PRELOAD_DIR "/sock"); /* (relative: an app's path may be longer than sun_path) */
  if (fd < 0 || connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
    if (chdir(cwd) != 0) { /* (the launcher starts from the same folder) */ }
    fallback(argc, argv);
  }
  char app_hex[17], db_hex[17], code_hex[17];
  stamps(app_hex, db_hex, code_hex);
  if (chdir(cwd) != 0) { /* (kept: the preloader's command changes to cwd itself) */ }

  buf_t b = {0};
  put_str(&b, "1");
  char t[64];
  snprintf(t, sizeof t, "%ld.%06d", (long)t0.tv_sec, (int)t0.tv_usec);
  put_str(&b, t);
  put_str(&b, cwd);
  put_str(&b, app_hex);
  put_str(&b, db_hex);
  put_str(&b, code_hex);
  put_num(&b, argc - 1);
  for (int i = 1; i < argc; i++) put_str(&b, argv[i]);
  int envc = 0;
  for (char **e = environ; *e; e++) envc++;
  put_num(&b, envc);
  for (char **e = environ; *e; e++) put_str(&b, *e);

  /* header: "RUSP" + the payload's length, with the three descriptors */
  unsigned char head[8] = {'R', 'U', 'S', 'P', (unsigned char)(b.n >> 24), (unsigned char)(b.n >> 16), (unsigned char)(b.n >> 8), (unsigned char)b.n};
  struct iovec iov = {head, sizeof head};
  int fds[3] = {0, 1, 2};
  char cbuf[CMSG_SPACE(sizeof fds)];
  memset(cbuf, 0, sizeof cbuf);
  struct msghdr msg;
  memset(&msg, 0, sizeof msg);
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = cbuf;
  msg.msg_controllen = sizeof cbuf;
  struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
  cm->cmsg_level = SOL_SOCKET;
  cm->cmsg_type = SCM_RIGHTS;
  cm->cmsg_len = CMSG_LEN(sizeof fds);
  memcpy(CMSG_DATA(cm), fds, sizeof fds);
  if (sendmsg(fd, &msg, 0) < 0 || write_all(fd, b.p, b.n) < 0) fallback(argc, argv);

  struct sigaction act;
  memset(&act, 0, sizeof act);
  act.sa_handler = forward;
  sigemptyset(&act.sa_mask);
  int sigs[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2, SIGWINCH};
  for (size_t i = 0; i < sizeof sigs / sizeof sigs[0]; i++) sigaction(sigs[i], &act, NULL);

  /* replies, one per line: P<pid> (its process group), F (run the launcher
     instead), X<status> (the command ended), K<signal> (killed by it) */
  char line[256];
  size_t ln = 0;
  int fb = 0;
  for (;;) {
    char c;
    ssize_t r = read(fd, &c, 1);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) {
      if (fb) fallback(argc, argv);
      fprintf(stderr, "rusp: the preloader stopped before the command ended (`RUSP_PRELOAD=0 rusp ...` runs without it)\n");
      return 1;
    }
    if (c != '\n') { if (ln < sizeof line - 1) line[ln++] = c; continue; }
    line[ln] = 0;
    ln = 0;
    if (line[0] == 'P') child_pgid = (pid_t)atol(line + 1);
    else if (line[0] == 'F') fb = 1;
    else if (line[0] == 'X') { if (fb) fallback(argc, argv); return atoi(line + 1); }
    else if (line[0] == 'K') {
      if (fb) fallback(argc, argv);
      int s = atoi(line + 1);
      signal(s, SIG_DFL);
      kill(getpid(), s);
      return 128 + s;
    }
  }
}
