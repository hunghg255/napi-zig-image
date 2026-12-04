/* WebAssembly only: wasi-libc's preopened directories, for a module that is
   never given any.

   Zig's wasi-libc scans the preopened directories in a constructor
   (preopens.c, linked as soon as anything can open a file, such as
   stb_image's fopen) and exits the module with code 71 when the host's WASI
   answers fd_prestat_get with anything but EBADF - as the minimal browser
   WASI of napi-zig's loaders does (ENOSYS). napi-zig's loaders give no
   preopened directories in Node.js either, so no file was ever reachable.
   These are all the symbols preopens.c defines, so the linker never takes
   it out of libc.a (this object is linked before anything pulls libc's
   file functions in), and an open fails with ENOENT, as after an empty
   scan. */
#include <errno.h>
#include <stddef.h>

int __wasilibc_find_relpath(const char *path, const char **abs_prefix, char **relative_path,
                            size_t relative_path_len) {
    (void)path, (void)abs_prefix, (void)relative_path, (void)relative_path_len;
    return -1;
}

int __wasilibc_find_abspath(const char *path, const char **abs_prefix, const char **relative_path) {
    (void)path, (void)abs_prefix, (void)relative_path;
    return -1;
}

int __wasilibc_register_preopened_fd(int fd, const char *prefix) {
    (void)fd, (void)prefix;
    errno = ENOTSUP;
    return -1;
}

void __wasilibc_populate_preopens(void) {}

void __wasilibc_reset_preopens(void) {}
