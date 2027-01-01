/* Windows: Spinel's <sys/socket.h>, then what Rusp adds to it
   (../rusp_win32.h: the names of passing a descriptor). Only a Windows
   build reaches this file (lib/rusp/win32 on its include path). */
#include_next <sys/socket.h>
#include "../rusp_win32.h"
