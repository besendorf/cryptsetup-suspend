/* SPDX-License-Identifier: GPL-3.0-or-later
 * Run the helper against process-local devices and scratch files. */
#define _GNU_SOURCE
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <termios.h>
#include <unistd.h>
#include <libcryptsetup.h>

static int fake_open(const char *, int);
static int fake_getattr(int, struct termios *);
static int fake_setattr(int, int, const struct termios *);

#define open fake_open
#define access(path, mode) access(strrchr(path, '/') + 1, mode)
#define sync() ((void)0)
#define setpriority(...) 0
#define mlock(...) 0
#define mlockall(...) 0
#define tcgetattr fake_getattr
#define tcsetattr fake_setattr
#define main helper_main
#include "../src/cryptsetup-suspend.c"
#undef main
#undef open

static int fake_open(const char *path, int flags) {
    if (!strncmp(path, "/sys/power/", 11))
        return open(path + 11, flags);
    errno = ENOENT;
    return -1;
}

static struct termios terminal = { .c_lflag = ECHO };
static int fake_getattr(int fd, struct termios *t) {
    (void)fd;
    *t = terminal;
    return getenv("GET_ERROR") ? -1 : 0;
}

static int fake_setattr(int fd, int action, const struct termios *t) {
    (void)fd;
    (void)action;
    if (getenv("SET_ERROR") && !(t->c_lflag & ECHO)) {
        errno = EIO;
        return -1;
    }
    if (!getenv("KEEP_ECHO"))
        terminal = *t;
    return 0;
}

int crypt_init_by_name(struct crypt_device **cd, const char *name) {
    *cd = (struct crypt_device *)name;
    return 0;
}

const char *crypt_get_type(struct crypt_device *cd) {
    return !strcmp((const char *)cd, "unreadable") ? NULL : CRYPT_LUKS1;
}

void crypt_free(struct crypt_device *cd) { (void)cd; }

const char *crypt_get_device_name(struct crypt_device *cd) {
    return (const char *)cd;
}

int crypt_suspend(struct crypt_device *cd, const char *name) {
    (void)cd;
    fprintf(stderr, "suspend %s\n", name);
    return !strcmp(name, "fail") ? -EIO : 0;
}

int crypt_get_active_device(struct crypt_device *cd, const char *name,
                            struct crypt_active_device *cad) {
    (void)cd;
    cad->flags = !strcmp(name, "external") ? 0 : CRYPT_ACTIVATE_SUSPENDED;
    return 0;
}

int crypt_resume_by_passphrase(struct crypt_device *cd, const char *name,
                               int slot, const char *pass, size_t len) {
    (void)cd;
    (void)slot;
    (void)pass;
    (void)len;
    fprintf(stderr, "\nresume %s\n", name);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 1) {
        char buf[32], c;
        /* A failed terminal setup must consume no input. */
        return read_passphrase(0, 1, "prompt", buf, sizeof(buf)) != -1 ||
               read(0, &c, 1) != 1 || c != 'x';
    }
    return helper_main(argc, argv);
}
