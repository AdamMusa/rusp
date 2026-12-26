/*
 * pidstat: CPU time, instructions and cycles retired by processes
 * (proc_pid_rusage, kernel included), for the benchmark harnesses.
 *
 *   bench/bin/pidstat PID...     prints "cpu_ns instructions cycles", summed
 *   bench/bin/pidstat -p PID...  one line per live PID: "pid cpu_ns instructions cycles"
 *
 * A PID that is gone counts nothing (sample a server's tree before and
 * after a cell; a worker that exits in between takes its counts along).
 */
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>

int main(int argc, char **argv) {
  mach_timebase_info_data_t tb;
  mach_timebase_info(&tb);
  unsigned long long ns = 0, ins = 0, cyc = 0;
  int per = argc > 1 && argv[1][0] == '-' && argv[1][1] == 'p';
  for (int i = per ? 2 : 1; i < argc; i++) {
    struct rusage_info_v4 ri;
    if (proc_pid_rusage(atoi(argv[i]), RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) continue;
    unsigned long long t = (ri.ri_user_time + ri.ri_system_time) * tb.numer / tb.denom;
    if (per) printf("%s %llu %llu %llu\n", argv[i], t, (unsigned long long)ri.ri_instructions, (unsigned long long)ri.ri_cycles);
    ns += t;
    ins += ri.ri_instructions;
    cyc += ri.ri_cycles;
  }
  if (!per) printf("%llu %llu %llu\n", ns, ins, cyc);
  return 0;
}
