/*
 * pidstat: CPU time, instructions and cycles retired by processes
 * (proc_pid_rusage, kernel included), for the benchmark harnesses.
 *
 *   bench/bin/pidstat PID...     prints "cpu_ns instructions cycles p_instructions", summed
 *   bench/bin/pidstat -p PID...  one line per live PID: "pid cpu_ns instructions cycles p_instructions"
 *
 * p_instructions: the instructions retired on performance cores (Apple
 * silicon; RUSAGE_INFO_V6). The rest ran on efficiency cores, which take
 * two to four times as long per request: how much of a cell ran there
 * moves its p99 by several times from run to run, so the harnesses report
 * the share beside each p99. 0 where the kernel does not tell.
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
  unsigned long long ns = 0, ins = 0, cyc = 0, pins = 0;
  int per = argc > 1 && argv[1][0] == '-' && argv[1][1] == 'p';
  for (int i = per ? 2 : 1; i < argc; i++) {
    struct rusage_info_v6 ri;
    unsigned long long p = 0;
    if (proc_pid_rusage(atoi(argv[i]), RUSAGE_INFO_V6, (rusage_info_t *)&ri) == 0) {
      p = ri.ri_pinstructions;
    } else if (proc_pid_rusage(atoi(argv[i]), RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) {
      continue;
    }
    unsigned long long t = (ri.ri_user_time + ri.ri_system_time) * tb.numer / tb.denom;
    if (per) printf("%s %llu %llu %llu %llu\n", argv[i], t, (unsigned long long)ri.ri_instructions, (unsigned long long)ri.ri_cycles, p);
    ns += t;
    ins += ri.ri_instructions;
    cyc += ri.ri_cycles;
    pins += p;
  }
  if (!per) printf("%llu %llu %llu %llu\n", ns, ins, cyc, pins);
  return 0;
}
