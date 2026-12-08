#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static struct { \
        const void *replacement; \
        const void *replacee; \
    } _interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)(unsigned long)&_replacement, \
        (const void *)(unsigned long)&_replacee \
    };

static const char *rewrite_path(const char *path, char *buf, size_t buf_sz) {
    if (!path) return NULL;
    const char *orig = getenv("NIX_RELOC_ORIG");
    const char *root = getenv("NIX_RELOC_ROOT");
    if (!orig || !orig[0]) orig = "/nix/store";
    if (!root || !root[0]) return path;

    size_t orig_len = strlen(orig);
    while (orig_len > 1 && orig[orig_len - 1] == '/') orig_len--;

    if (strncmp(path, orig, orig_len) == 0 &&
        (path[orig_len] == '/' || path[orig_len] == '\0')) {
        size_t root_len = strlen(root);
        while (root_len > 1 && root[root_len - 1] == '/') root_len--;
        int n = snprintf(buf, buf_sz, "%.*s%s", (int)root_len, root, path + orig_len);
        if (n > 0 && (size_t)n < buf_sz) {
            return buf;
        }
    }
    return path;
}

static int my_open(const char *path, int oflag, ...) {
    char buf[PATH_MAX];
    const char *p = rewrite_path(path, buf, sizeof(buf));
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode_t mode = (mode_t)va_arg(ap, int);
        va_end(ap);
        return open(p, oflag, mode);
    }
    return open(p, oflag);
}
DYLD_INTERPOSE(my_open, open)

static int my_openat(int fd, const char *path, int oflag, ...) {
    char buf[PATH_MAX];
    const char *p = rewrite_path(path, buf, sizeof(buf));
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode_t mode = (mode_t)va_arg(ap, int);
        va_end(ap);
        return openat(fd, p, oflag, mode);
    }
    return openat(fd, p, oflag);
}
DYLD_INTERPOSE(my_openat, openat)

static FILE *my_fopen(const char *path, const char *mode) {
    char buf[PATH_MAX];
    return fopen(rewrite_path(path, buf, sizeof(buf)), mode);
}
DYLD_INTERPOSE(my_fopen, fopen)

static int my_stat(const char *path, struct stat *st) {
    char buf[PATH_MAX];
    return stat(rewrite_path(path, buf, sizeof(buf)), st);
}
DYLD_INTERPOSE(my_stat, stat)

static int my_lstat(const char *path, struct stat *st) {
    char buf[PATH_MAX];
    return lstat(rewrite_path(path, buf, sizeof(buf)), st);
}
DYLD_INTERPOSE(my_lstat, lstat)

static int my_access(const char *path, int mode) {
    char buf[PATH_MAX];
    return access(rewrite_path(path, buf, sizeof(buf)), mode);
}
DYLD_INTERPOSE(my_access, access)

static DIR *my_opendir(const char *path) {
    char buf[PATH_MAX];
    return opendir(rewrite_path(path, buf, sizeof(buf)));
}
DYLD_INTERPOSE(my_opendir, opendir)

static void *my_dlopen(const char *path, int mode) {
    char buf[PATH_MAX];
    return dlopen(rewrite_path(path, buf, sizeof(buf)), mode);
}
DYLD_INTERPOSE(my_dlopen, dlopen)

static int exec_with_optional_shebang(const char *path, char *const argv[], char *const envp[], int use_envp) {
    char pbuf[PATH_MAX];
    const char *rp = rewrite_path(path, pbuf, sizeof(pbuf));

    const char *sb_mode = getenv("NIX_RELOC_INTERPOSE_SHEBANG");
    if (sb_mode && strcmp(sb_mode, "1") == 0) {
        FILE *f = fopen(rp, "r");
        if (f) {
            char line[PATH_MAX];
            if (fgets(line, sizeof(line), f) && line[0] == '#' && line[1] == '!') {
                fclose(f);
                char *p = line + 2;
                while (*p == ' ' || *p == '\t') p++;
                char *nl = strpbrk(p, "\r\n");
                if (nl) *nl = '\0';
                char *arg = strpbrk(p, " \t");
                if (arg) {
                    *arg++ = '\0';
                    while (*arg == ' ' || *arg == '\t') arg++;
                    if (*arg == '\0') arg = NULL;
                }
                char ibuf[PATH_MAX];
                const char *interp = rewrite_path(p, ibuf, sizeof(ibuf));
                if (interp != p) {
                    int orig_argc = 0;
                    while (argv[orig_argc]) orig_argc++;
                    int extra = arg ? 2 : 1;
                    char **nargv = calloc((size_t)(orig_argc + extra + 1), sizeof(char *));
                    if (nargv) {
                        int k = 0;
                        nargv[k++] = (char *)interp;
                        if (arg) nargv[k++] = arg;
                        nargv[k++] = (char *)rp;
                        for (int i = 1; i < orig_argc; i++) nargv[k++] = argv[i];
                        nargv[k] = NULL;
                        int rc = use_envp ? execve(interp, nargv, envp) : execv(interp, nargv);
                        free(nargv);
                        return rc;
                    }
                }
            } else {
                fclose(f);
            }
        }
    }
    return use_envp ? execve(rp, argv, envp) : execv(rp, argv);
}

static int my_execve(const char *path, char *const argv[], char *const envp[]) {
    return exec_with_optional_shebang(path, argv, envp, 1);
}
DYLD_INTERPOSE(my_execve, execve)

static int my_execv(const char *path, char *const argv[]) {
    return exec_with_optional_shebang(path, argv, NULL, 0);
}
DYLD_INTERPOSE(my_execv, execv)

static int my_posix_spawn(
    pid_t *restrict pid,
    const char *restrict path,
    const posix_spawn_file_actions_t *file_actions,
    const posix_spawnattr_t *restrict attrp,
    char *const argv[restrict],
    char *const envp[restrict]
) {
    char buf[PATH_MAX];
    return posix_spawn(pid, rewrite_path(path, buf, sizeof(buf)), file_actions, attrp, argv, envp);
}
DYLD_INTERPOSE(my_posix_spawn, posix_spawn)
