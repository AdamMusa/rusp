/* Windows: the C library's <time.h> (through Spinel's Windows layer),
   then what Rusp adds to it (rusp_win32.h). Only a Windows build reaches
   this file (lib/rusp/win32 on its include path). */
#include_next <time.h>
#include "rusp_win32.h"
