/*
 * pidstat: CPU time, instructions and cycles retired by processes
 * (proc_pid_rusage, kernel included), for the benchmark harnesses.
 *
 *   bench/bin/pidstat PID...     prints "cpu_ns instructions cycles", summed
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
  for (int i = 1; i < argc; i++) {
    struct rusage_info_v4 ri;
    if (proc_pid_rusage(atoi(argv[i]), RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) continue;
    ns += (ri.ri_user_time + ri.ri_system_time) * tb.numer / tb.denom;
    ins += ri.ri_instructions;
    cyc += ri.ri_cycles;
  }
  printf("%llu %llu %llu\n", ns, ins, cyc);
  return 0;
}
