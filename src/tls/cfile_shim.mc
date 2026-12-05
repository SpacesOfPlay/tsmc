// Imports added on export so this module resolves standalone (LSP).
import ext_libc;

// cfile_shim — directory/stat/sleep externs.

when os(windows) {
    extern "msvcrt.dll" {
        i64 _findfirst(u8* spec, void* finddata);
        i32 _findnext(i64 handle, void* finddata);
        i32 _findclose(i64 handle);
        i32 _access(u8* path, i32 mode);
        i32 _chdir(u8* path);
        i32 _mkdir(u8* path);
        u8* _getcwd(u8* buf, i32 size);
        i32 system(u8* cmd);
    }
    extern "kernel32.dll" {
        void Sleep(u32 ms);
        u32 GetModuleFileNameA(void* mod, u8* name, u32 size);
    }
    extern "winmm.dll" {
        u32 timeBeginPeriod(u32 uPeriod);
        u32 timeEndPeriod(u32 uPeriod);
    }
    // u64 → u32 Sleep wrapper.
    void rl_sleep_u64(u64 ms) { Sleep(cast(u32, ms)); }
    // POSIX-name file ops: Windows ships only the _-prefixed msvcrt variants,
    // so the POSIX spellings are stubs here (real on the linux/macOS arms,
    // stubbed on wasm below).
    i32 access(u8* path, i32 mode) { return 0 - 1; }
    u8* getcwd(u8* buf, u64 size) { return null; }
    i32 chdir(u8* path) { return 0 - 1; }
    i32 mkdir(u8* path, u32 mode) { return 0 - 1; }
    i64 readlink(u8* path, u8* buf, u64 bufsiz) { return 0 - 1; }
}
when os(linux) || os(macos) || os(ios) {
    void rl_sleep_u64(u64 ms) { }
}
// timespec/dirent/DIR passed as void* so import order does not matter.
when os(linux) {
    // Existence only: every mode passes for a name that exists.
    i32 access(u8* path, i32 mode) {
        ignore mode;
        return file_exists(path) ? 0 : -1;
    }
    i32 chdir(u8* path) { return sys_chdir(path) < 0 ? -1 : 0; }
    i32 mkdir(u8* path, u32 mode) {
        return sys_mkdirat(-100, path, cast(i32, mode)) < 0 ? -1 : 0;
    }
    u8* getcwd(u8* buf, u64 size) {
        return sys_getcwd(buf, cast(i64, size)) < 0 ? null : buf;
    }
    i64 readlink(u8* path, u8* buf, u64 bufsiz) {
        i64 n = sys_readlinkat(-100, path, buf, cast(i64, bufsiz));
        return n < 0 ? -1 : n;
    }
    // Whole milliseconds, as Sleep on Windows.
    i32 nanosleep(void* req, void* rem) {
        i64* ts = cast(i64*, req);
        thread_sleep(cast(i32, ts[0] * 1000 + ts[1] / 1000000));
        if rem != null {
            i64* r = cast(i64*, rem);
            r[0] = 0;
            r[1] = 0;
        }
        return 0;
    }

    private {
        // The environment the program started with, unless one was set.
        u8** __cf_envp() {
            u8** e = sys_envp();
            if e == null && sys_argv() != null { e = sys_argv() + get_argc() + 1; }
            return e;
        }
    }
    // /bin/sh -c cmd; returns the wait status.
    i32 system(u8* cmd) {
        if cmd == null { return 1; }
        u8*[4] argv;
        argv[0] = "sh";
        argv[1] = "-c";
        argv[2] = cmd;
        argv[3] = null;
        i32 pid = sys_fork();
        if pid < 0 { return -1; }
        if pid == 0 {
            ignore sys_execve("/bin/sh", &argv[0], __cf_envp());
            sys_exit_group(127);
        }
        i32 status = 0;
        while true {
            i32 r = sys_wait4(pid, &status, 0, null);
            if r == pid { return status; }
            if r != -4 { return -1; }
        }
    }

    // DIR over getdents64. Records are linux_dirent64: d_reclen at 16,
    // d_name at 19.
    private {
        const i32 __CF_DIR_BUF = 4096;
        struct __cf_dir {
            i32 fd;
            i32 pos;
            i32 len;
            u8* buf;
        }
    }
    void* opendir(u8* name) {
        i64 fd = open(name, 0);
        if fd < 0 { return null; }
        u8* buf = alloc<u8>(__CF_DIR_BUF);
        i32 n = sys_getdents64(cast(i32, fd), cast(void*, buf), __CF_DIR_BUF);
        if n < 0 {
            close(fd);
            free(buf);
            return null;
        }
        __cf_dir* d = new(__cf_dir);
        *d = __cf_dir{ .fd = cast(i32, fd), .pos = 0, .len = n, .buf = buf };
        return cast(void*, d);
    }
    i32 closedir(void* dir) {
        __cf_dir* d = cast(__cf_dir*, dir);
        close(cast(i64, d.fd));
        free(d.buf);
        free(dir);
        return 0;
    }
}
when os(macos) || os(ios) {
    extern "libSystem.B.dylib" {
        i32 access(u8* path, i32 mode);
        i32 chdir(u8* path);
        i32 mkdir(u8* path, u32 mode);
        u8* getcwd(u8* buf, u64 size);
        i32 system(u8* cmd);
        i32 nanosleep(void* req, void* rem);
        i32 usleep(u32 usec);
        i64 readlink(u8* path, u8* buf, u64 bufsiz);
        i32 _NSGetExecutablePath(u8* buf, u32* bufsize);
        void* opendir(u8* name);
        void* readdir(void* dir);
        i32 closedir(void* dir);
    }
    // f64 → u32 usleep wrapper.
    void rl_usleep(f64 us) { usleep(cast(u32, us)); }
}
// readdir wrapper. Sets d_name to the system dirent's name field
// at the per-platform offset.
when os(linux) || os(macos) || os(ios) {
    struct dirent {
        u8* d_name;
    }
    private { dirent rl_readdir_slot; }
}
when os(linux) {
    dirent* rl_readdir(void* dir) { return readdir(dir); }
    dirent* readdir(void* dir) {
        __cf_dir* d = cast(__cf_dir*, dir);
        if d.pos >= d.len {
            i32 n = sys_getdents64(d.fd, cast(void*, d.buf), __CF_DIR_BUF);
            if n <= 0 { return null; }
            d.len = n;
            d.pos = 0;
        }
        u8* rec = d.buf + d.pos;
        d.pos = d.pos + cast(i32, *cast(u16*, rec + 16));
        rl_readdir_slot.d_name = rec + 19;
        return &rl_readdir_slot;
    }
}
when os(macos) || os(ios) {
    // Darwin 64-bit-inode: d_name at offset 21.
    dirent* rl_readdir(void* dir) {
        void* p = readdir(dir);
        if p == null { return null; }
        rl_readdir_slot.d_name = cast(u8*, p) + cast(u64, 21);
        return &rl_readdir_slot;
    }
}

// wasm: no real filesystem. Directory/path ops are stubs; the JS-host
// VFS (RPW4) serves bundled assets through fopen/fread (cstdlib_shim
// wasm arm). Sleep is a no-op (the RAF loop paces frames).
when os(wasm) {
    i32 access(u8* path, i32 mode) { ignore path; ignore mode; return 0 - 1; }
    i32 chdir(u8* path) { ignore path; return 0 - 1; }
    i32 mkdir(u8* path, u32 mode) { ignore path; ignore mode; return 0 - 1; }
    u8* getcwd(u8* buf, u64 size) {
        if buf != null && size > 0 { *buf = 0; }
        return buf;
    }
    i32 system(u8* cmd) { ignore cmd; return 0 - 1; }
    void* opendir(u8* name) { ignore name; return null; }
    i32 closedir(void* dir) { ignore dir; return 0; }
    i64 readlink(u8* path, u8* buf, u64 bufsiz) { ignore path; ignore buf; ignore bufsiz; return 0 - 1; }

    struct dirent { u8* d_name; }
    dirent* rl_readdir(void* dir) { ignore dir; return null; }

    void rl_sleep_u64(u64 ms) { ignore ms; }
}

// <sys/stat.h> file-type tests.
bool S_ISREG(i32 mode) { return (mode & 0xF000) == 0x8000; }
bool S_ISDIR(i32 mode) { return (mode & 0xF000) == 0x4000; }

// Stub: reports "not a regular file".
i32 rl_fstat(u8* path, void* buf) { return 0 - 1; }

i32 errno = 0;

// Null FILE* sentinels for fflush(stdout/stderr). Output still
// reaches the console. Named c_stdout/c_stderr — transminc maps the
// C names here by default — so they can't shadow minc's stdout()/
// stderr() builtins in units that concatenate this shim.
void* c_stdout = null;
void* c_stderr = null;
