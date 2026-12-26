/* Windows: the C library's <time.h> (through Spinel's Windows layer), with
   CLOCK_MONOTONIC_RAW, which Linux has and Windows' clock_gettime does not:
   the monotonic clock is the performance counter there, which no time
   adjustment slews. Only a Windows build reaches this file
   (lib/rusp/win32 on its include path). */
#include_next <time.h>
#ifndef RUSP_WIN32_TIME_H
#define RUSP_WIN32_TIME_H
#ifndef CLOCK_MONOTONIC_RAW
#define CLOCK_MONOTONIC_RAW CLOCK_MONOTONIC
#endif
#endif
