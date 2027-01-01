# The machine the server runs on, for the dashboard's OS page: physical
# memory and what is available, swap in use, and the size and free space
# of the disk holding a path. Read in C on demand (a page view), never on
# a request's path.
module Rusp
  module OSData
    ffi_source <<~C
      #ifdef _WIN32
      #include <windows.h>
      #else
      #include <sys/statvfs.h>
      #endif
      #include <inttypes.h>
      #include <unistd.h>
      #include <stdlib.h>
      #include <stdio.h>
      #include <string.h>
      #if defined(__APPLE__)
      #include <sys/sysctl.h>
      #include <mach/mach.h>
      #include <mach/vm_statistics.h>
      #include <libproc.h>
      #include <sys/proc_info.h>
      #elif !defined(_WIN32)
      #include <sys/sysinfo.h>
      #include <dirent.h>
      #endif

      /* Physical memory in KB. */
      intptr_t rusp_os_mem_total_kb(void) {
      #if defined(_WIN32)
        MEMORYSTATUSEX ms; ms.dwLength = sizeof ms;
        if (!GlobalMemoryStatusEx(&ms)) return -1;
        return (intptr_t)(ms.ullTotalPhys / 1024);
      #elif defined(__APPLE__)
        unsigned long long m = 0; size_t n = sizeof(m);
        if (sysctlbyname("hw.memsize", &m, &n, NULL, 0) != 0) return -1;
        return (intptr_t)(m / 1024);
      #else
        struct sysinfo si;
        if (sysinfo(&si) != 0) return -1;
        return (intptr_t)((unsigned long long)si.totalram * si.mem_unit / 1024);
      #endif
      }

      /* Memory available to new work in KB: free plus reclaimable pages
         (inactive and purgeable on macOS; free plus buffers on Linux,
         where /proc/meminfo's MemAvailable is read first by the Ruby side). */
      intptr_t rusp_os_mem_avail_kb(void) {
      #if defined(_WIN32)
        MEMORYSTATUSEX ms; ms.dwLength = sizeof ms;
        if (!GlobalMemoryStatusEx(&ms)) return -1;
        return (intptr_t)(ms.ullAvailPhys / 1024);
      #elif defined(__APPLE__)
        vm_statistics64_data_t vs; mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
        if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vs, &cnt) != KERN_SUCCESS) return -1;
        intptr_t page = sysconf(_SC_PAGESIZE);
        unsigned long long pages = (unsigned long long)vs.free_count + vs.inactive_count + vs.purgeable_count;
        return (intptr_t)(pages * (unsigned long long)page / 1024);
      #else
        struct sysinfo si;
        if (sysinfo(&si) != 0) return -1;
        return (intptr_t)(((unsigned long long)si.freeram + si.bufferram) * si.mem_unit / 1024);
      #endif
      }

      /* Swap in use in KB. */
      intptr_t rusp_os_swap_used_kb(void) {
      #if defined(_WIN32)
        /* (the commit charge beyond physical memory: the paging file in use) */
        MEMORYSTATUSEX ms; ms.dwLength = sizeof ms;
        if (!GlobalMemoryStatusEx(&ms)) return -1;
        unsigned long long used = ms.ullTotalPageFile - ms.ullAvailPageFile, phys = ms.ullTotalPhys - ms.ullAvailPhys;
        return (intptr_t)(used > phys ? (used - phys) / 1024 : 0);
      #elif defined(__APPLE__)
        struct xsw_usage sw; size_t n = sizeof(sw);
        if (sysctlbyname("vm.swapusage", &sw, &n, NULL, 0) != 0) return -1;
        return (intptr_t)(sw.xsu_used / 1024);
      #else
        struct sysinfo si;
        if (sysinfo(&si) != 0) return -1;
        return (intptr_t)(((unsigned long long)si.totalswap - si.freeswap) * si.mem_unit / 1024);
      #endif
      }

      /* The disk holding path: its size (which 0) or what is free to an
         unprivileged process (which 1), in KB. */
      intptr_t rusp_os_disk_kb(const char *path, intptr_t which) {
      #ifdef _WIN32
        ULARGE_INTEGER avail, total, free_all;
        if (!GetDiskFreeSpaceExA(path, &avail, &total, &free_all)) return -1;
        return (intptr_t)((which == 0 ? total.QuadPart : avail.QuadPart) / 1024);
      #else
        struct statvfs v;
        if (statvfs(path, &v) != 0) return -1;
        unsigned long long blocks = which == 0 ? (unsigned long long)v.f_blocks : (unsigned long long)v.f_bavail;
        return (intptr_t)(blocks * (unsigned long long)v.f_frsize / 1024);
      #endif
      }

      /* Open sockets of process pid (TCP connections, the listener, the
         supervisor's channel), -1 when it cannot be read. */
      intptr_t rusp_os_proc_sockets(intptr_t pid) {
      #if defined(_WIN32)
        (void)pid; /* (not read on Windows) */
        return -1;
      #elif defined(__APPLE__)
        int n = proc_pidinfo((int)pid, PROC_PIDLISTFDS, 0, NULL, 0);
        if (n <= 0) return -1;
        struct proc_fdinfo *fds = malloc((size_t)n);
        if (!fds) return -1;
        n = proc_pidinfo((int)pid, PROC_PIDLISTFDS, 0, fds, n);
        intptr_t c = 0;
        for (int i = 0; n > 0 && i < n / (int)sizeof(struct proc_fdinfo); i++)
          if (fds[i].proc_fdtype == PROX_FDTYPE_SOCKET) c++;
        free(fds);
        return n <= 0 ? -1 : c;
      #else
        char dir[64], link[320], target[64];
        snprintf(dir, sizeof dir, "/proc/%" PRIdPTR "/fd", pid);
        DIR *d = opendir(dir);
        if (!d) return -1;
        struct dirent *e;
        intptr_t c = 0;
        while ((e = readdir(d)) != NULL) {
          if (e->d_name[0] == '.') continue;
          snprintf(link, sizeof link, "%s/%s", dir, e->d_name);
          ssize_t k = readlink(link, target, sizeof target - 1);
          if (k > 0) { target[k] = 0; if (strncmp(target, "socket:", 7) == 0) c++; }
        }
        closedir(d);
        return c;
      #endif
      }
    C
    ffi_func :rusp_os_proc_sockets, [:long], :long
    ffi_func :rusp_os_mem_total_kb, [], :long
    ffi_func :rusp_os_mem_avail_kb, [], :long
    ffi_func :rusp_os_swap_used_kb, [], :long
    ffi_func :rusp_os_disk_kb, [:str, :long], :long

    # [total, available] physical memory in KB.
    #: () -> Array[Integer]
    def self.memory_kb
      total = OSData.rusp_os_mem_total_kb
      avail = -1
      if File.exist?("/proc/meminfo")
        File.read("/proc/meminfo").each_line do |l|
          avail = l.split(" ")[1].to_s.to_i if l.start_with?("MemAvailable:")
        end
      end
      avail = OSData.rusp_os_mem_avail_kb if avail < 0
      [total, avail]
    end

    def self.swap_used_kb
      OSData.rusp_os_swap_used_kb
    end

    def self.sockets(pid)
      OSData.rusp_os_proc_sockets(pid)
    end

    # [size, free] of the disk holding path, in KB.
    #: (String) -> Array[Integer]
    def self.disk_kb(path)
      [OSData.rusp_os_disk_kb(path, 0), OSData.rusp_os_disk_kb(path, 1)]
    end
  end
end
