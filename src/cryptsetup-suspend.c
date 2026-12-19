/*
 * Small program to LUKS suspend devices before system suspend and,
 * optionally, to resume them again after wakeup
 *
 * Copyright: (c) 2018      Guilhem Moulin <guilhem@debian.org>
 *            (c) 2018-2020 Jonas Meurer <jonas@freesources.org>
 *            (c) 2026      Janik Besendorf <janik@besendorf.org>
 *
 * Based on debian/scripts/suspend/cryptsetup-suspend.c from the Debian
 * cryptsetup package. The --resume mode and the other changes for the
 * Fedora port were written with AI assistance.
 * Assisted-by: Claude Opus 5.5
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 */

/*
 * This program is meant to run inside a chroot on a RAM-backed filesystem
 * (see cryptsetup-suspend-wrapper): once the LUKS devices are suspended,
 * nothing may be read from them until they are resumed. That's why, unlike
 * the Debian version, it can also prompt for the passphrases and resume the
 * devices itself (--resume), so the chroot doesn't need a shell or any
 * other tools.
 */

#define _GNU_SOURCE
#include <stdlib.h>
#include <stdio.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdarg.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <unistd.h>
#include <string.h>
#include <termios.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <sys/resource.h>

#include <libcryptsetup.h>

#define SYSFS_POWER_SYNC_ON_SUSPEND    "/sys/power/sync_on_suspend"
#define SYSFS_POWER_FREEZE_FILESYSTEMS "/sys/power/freeze_filesystems"
#define SYSFS_POWER_STATE              "/sys/power/state"
#define KMSG                        "/dev/kmsg"

/* Same limit as cryptsetup(8) uses for interactive passphrases */
#define PASSPHRASE_MAX              512
/* Seconds to wait before retrying when the prompt can't be shown */
#define RETRY_DELAY                 2

struct device {
    const char *name;
    bool suspended;
    bool resume;
};

static void usage(void) {
    printf("Usage: cryptsetup-suspend [-r|--reverse] [-R|--resume [-n|--no-resume <name>]...] <name> [<name> ...]\n"
           "      -r, --reverse             process luks devices in reverse order\n"
           "      -R, --resume              after wakeup, ask for passphrases and resume\n"
           "                                the devices (in reverse order of suspension)\n"
           "      -n, --no-resume <name>    with --resume: leave <name> suspended, the\n"
           "                                caller resumes it (may be repeated)\n\n");
    exit(1);
}

/* Log to stderr and to the kernel log buffer. journald reads that once it
 * runs again, so the messages are in the journal after resume (with the
 * identifier cryptsetup-suspend). */
static void logmsg(const char *fmt, ...) {
    char buf[512];
    va_list ap;

    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);

    fprintf(stderr, "%s\n", buf);

    int fd = open(KMSG, O_WRONLY | O_CLOEXEC | O_NOCTTY);
    if (fd >= 0) {
        dprintf(fd, "<5>cryptsetup-suspend: %s\n", buf);
        close(fd);
    }
}

/* Calculate free memory (MemAvailable + SwapFree) from /proc/meminfo */
static uint64_t get_mem_swap_avail_kb(void) {
    FILE *meminfo = fopen("/proc/meminfo", "r");
    if (meminfo == NULL)
        err(EXIT_FAILURE, "couldn't open /proc/meminfo");

    unsigned long long mem_avail_kb = 0, swap_free_kb = 0;
    char line[256];
    while (fgets(line, sizeof(line), meminfo)) {
        if (strncmp(line, "MemAvailable:", strlen("MemAvailable:")) == 0) {
            if (sscanf(line, "MemAvailable: %llu kB", &mem_avail_kb) != 1)
                errx(EXIT_FAILURE, "couldn't read MemAvailable from /proc/meminfo");
        } else if (strncmp(line, "SwapFree:", strlen("SwapFree:")) == 0) {
            if (sscanf(line, "SwapFree: %llu kB", &swap_free_kb) != 1)
                errx(EXIT_FAILURE, "couldn't read SwapFree from /proc/meminfo");
        }
    }
    fclose(meminfo);

    uint64_t mem_swap_avail_kb = mem_avail_kb + swap_free_kb;
    if (mem_swap_avail_kb == 0)
       errx(EXIT_FAILURE, "error reading available memory and swap from /proc/meminfo");

    return mem_swap_avail_kb;
}

/* Read the first character of a sysfs attribute. Returns -1 on error. */
static int sysfs_read_char(const char *path) {
    char c;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;
    ssize_t r = read(fd, &c, 1);
    close(fd);
    return r == 1 ? (unsigned char)c : -1;
}

/* Write a string to a sysfs attribute. Returns 0 or a negative errno. */
static int sysfs_write(const char *path, const char *value) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0)
        return -errno;
    size_t len = strlen(value);
    ssize_t r = write(fd, value, len);
    int e = r < 0 ? errno : 0;
    /* errors may also be reported on close, e.g. for /sys/power/state */
    if (close(fd) < 0 && e == 0)
        e = errno;
    if (e != 0)
        return -e;
    return (size_t)r == len ? 0 : -EIO;
}

/* /sys/power knobs we switched off and have to switch on again at exit */
static bool sync_on_suspend_reset = false;
static bool freeze_filesystems_reset = false;

/* Switch off a boolean /sys/power knob. Returns true if it was on. */
static bool sysfs_disable(const char *path) {
    int c = sysfs_read_char(path);
    if (c == '0')
        return false;
    if (c != '1')
        errx(EXIT_FAILURE, "unexpected value from %s", path);
    int r = sysfs_write(path, "0");
    if (r < 0)
        errx(EXIT_FAILURE, "couldn't write to %s: %s", path, strerror(-r));
    return true;
}

static void sysfs_restore(void) {
    int r;
    if (sync_on_suspend_reset) {
        r = sysfs_write(SYSFS_POWER_SYNC_ON_SUSPEND, "1");
        if (r < 0)
            warnx("couldn't write to %s: %s", SYSFS_POWER_SYNC_ON_SUSPEND, strerror(-r));
        sync_on_suspend_reset = false;
    }
    if (freeze_filesystems_reset) {
        r = sysfs_write(SYSFS_POWER_FREEZE_FILESYSTEMS, "1");
        if (r < 0)
            warnx("couldn't write to %s: %s", SYSFS_POWER_FREEZE_FILESYSTEMS, strerror(-r));
        freeze_filesystems_reset = false;
    }
}

static int write_all(int fd, const char *s) {
    size_t len = strlen(s);
    while (len > 0) {
        ssize_t r = write(fd, s, len);
        if (r < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        s += r;
        len -= r;
    }
    return 0;
}

/* Prompt for a passphrase on the terminal with echo disabled.
 * Returns the passphrase length or -1 on EOF/error. */
static ssize_t read_passphrase(int in, int out, const char *prompt, char *buf, size_t size) {
    struct termios old, noecho, actual;
    ssize_t ret = -1;
    size_t len = 0;
    bool too_long = false;

    if (tcgetattr(in, &old) < 0)
        goto failed;
    noecho = old;
    noecho.c_lflag &= ~ECHO;
    noecho.c_lflag |= ICANON | ECHONL;
    /* Discard the wakeup key. tcsetattr can succeed after applying only
     * some changes, so verify echo is off before displaying the prompt. */
    if (tcsetattr(in, TCSAFLUSH, &noecho) < 0 ||
            tcgetattr(in, &actual) < 0 || (actual.c_lflag & ECHO))
        goto out;

    if (write_all(out, prompt) < 0)
        goto out;

    for (;;) {
        char ch;
        ssize_t r = read(in, &ch, 1);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            break;
        if (ch == '\n' || ch == '\r') {
            ret = len;
            break;
        }
        if (len < size)
            buf[len++] = ch;
        else
            too_long = true;
    }

out:
    if (tcsetattr(in, TCSAFLUSH, &old) < 0)
        logmsg("couldn't restore terminal settings: %s", strerror(errno));

failed:
    if (too_long) {
        write_all(out, "Passphrase too long.\n");
        ret = -1;
    }
    if (ret < 0)
        explicit_bzero(buf, size);
    return ret;
}

/* A successful crypt_init_by_name can still mean an unreadable header. */
static bool init_luks(struct crypt_device **cd, const char *name) {
    if (crypt_init_by_name(cd, name) < 0)
        return false;
    const char *type = crypt_get_type(*cd);
    return type && (!strcmp(type, CRYPT_LUKS1) || !strcmp(type, CRYPT_LUKS2));
}

/* Prompt for the passphrase of a suspended LUKS device and resume it.
 * Return true only if we actually authenticated a passphrase.
 * Loops until the device is resumed: the system is unusable as long as
 * (for instance) the root filesystem device remains suspended. */
static bool resume_device(const char *name, int tty_in, int tty_out, char *pass) {
    for (;;) {
        struct crypt_device *cd = NULL;
        struct crypt_active_device cad;
        char prompt[512];
        int r;

        if (!init_luks(&cd, name)) {
            logmsg("couldn't load LUKS header for %s", name);
            crypt_free(cd);
            sleep(RETRY_DELAY);
            continue;
        }

        if (crypt_get_active_device(cd, name, &cad) == 0 &&
                !(cad.flags & CRYPT_ACTIVATE_SUSPENDED)) {
            /* resumed by someone else already */
            crypt_free(cd);
            return false;
        }

        snprintf(prompt, sizeof(prompt), "Enter passphrase to resume %s (%s): ",
                 name, crypt_get_device_name(cd));
        ssize_t len = read_passphrase(tty_in, tty_out, prompt, pass, PASSPHRASE_MAX);
        if (len < 0) {
            crypt_free(cd);
            sleep(RETRY_DELAY);
            continue;
        }

        r = crypt_resume_by_passphrase(cd, name, CRYPT_ANY_SLOT, pass, len);
        explicit_bzero(pass, PASSPHRASE_MAX);
        crypt_free(cd);

        if (r >= 0) {
            logmsg("resumed LUKS device %s", name);
            return true;
        } else if (r == -EPERM) {
            logmsg("No key available with this passphrase for %s", name);
        } else {
            logmsg("couldn't resume LUKS device %s: %s", name, strerror(-r));
            sleep(RETRY_DELAY);
        }
    }
}

int main(int argc, char *argv[]) {
    int rv = 0;
    bool reverse = false;
    bool do_resume = false;
    const char **no_resume;
    int n_no_resume = 0;
    int c;

    static const struct option longopts[] = {
        { "reverse",   no_argument,       NULL, 'r' },
        { "resume",    no_argument,       NULL, 'R' },
        { "no-resume", required_argument, NULL, 'n' },
        { "help",      no_argument,       NULL, 'h' },
        { NULL, 0, NULL, 0 }
    };

    if (!(no_resume = calloc(argc, sizeof(*no_resume))))
        err(EXIT_FAILURE, "calloc");

    /* Process commandline arguments */
    while ((c = getopt_long(argc, argv, "+rRn:h", longopts, NULL)) != -1) {
        switch (c) {
        case 'r':
            reverse = true;
            break;
        case 'R':
            do_resume = true;
            break;
        case 'n':
            no_resume[n_no_resume++] = optarg;
            break;
        default:
            usage();
        }
    }

    int d_size = argc - optind;
    if (d_size < 1)
        usage();

    /* Read in devices */
    struct device devices[d_size];
    for (int i = 0; i < d_size; i++) {
        devices[i].name = reverse ? argv[argc-i-1] : argv[optind+i];
        devices[i].suspended = false;
        devices[i].resume = do_resume;
        for (int j = 0; j < n_no_resume; j++) {
            if (strcmp(devices[i].name, no_resume[j]) == 0)
                devices[i].resume = false;
        }
    }

    /* libdevmapper reads DM_DISABLE_UDEV when it is loaded, so it must be
     * set by our caller. Without it, resuming a device waits for udev, which
     * is frozen at that point. */
    if (do_resume && !getenv("DM_DISABLE_UDEV"))
        warnx("DM_DISABLE_UDEV is not set, resuming devices might hang");

    /* Terminal for the passphrase prompt; open it now, while we still can */
    int tty_in = STDIN_FILENO, tty_out = STDERR_FILENO;
    if (do_resume) {
        int fd = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC);
        if (fd >= 0)
            tty_in = tty_out = fd;
    }

    /* Switch the /sys/power knobs on again however we exit */
    atexit(sysfs_restore);

    /* Disable sync_on_suspend in Linux kernel
     *
     * Only available in Linux kernel >= 5.6 */
    if (access(SYSFS_POWER_SYNC_ON_SUSPEND, W_OK) < 0) {
        if (errno == ENOENT)
            warnx("kernel too old, can't disable sync on suspend");
    } else {
        sync_on_suspend_reset = sysfs_disable(SYSFS_POWER_SYNC_ON_SUSPEND);
    }

    /* Likewise, newer kernels can freeze all filesystems before suspend.
     * Freezing one that is stacked on a suspended device (e.g. on an LVM
     * volume on top of LUKS) would block forever. */
    if (access(SYSFS_POWER_FREEZE_FILESYSTEMS, W_OK) == 0)
        freeze_filesystems_reset = sysfs_disable(SYSFS_POWER_FREEZE_FILESYSTEMS);

    /* Change process priority to -20 (highest) to avoid races between
     * the LUKS suspend(s) and the suspend-on-ram. */
    if (setpriority(PRIO_PROCESS, 0, -20) == -1)
        warn("can't lower process priority to -20");

    /* Get memory settings of keyslots from processed LUKS2 devices */
    uint64_t argon2i_max_memory_kb = 0;
    for (int i = 0; i < d_size; i++) {
        struct crypt_device *cd = NULL;
        if (!init_luks(&cd, devices[i].name)) {
            warnx("couldn't load LUKS header for %s", devices[i].name);
            rv = EXIT_FAILURE;
        } else if (strcmp(crypt_get_type(cd), CRYPT_LUKS2) == 0) {
            /* Only LUKS2 devices may use argon2i PBKDF */
            int ks_max = crypt_keyslot_max(crypt_get_type(cd));
            for (int j = 0; j < ks_max; j++) {
                crypt_keyslot_info ki = crypt_keyslot_status(cd, j);
                /* Only look at active keyslots */
                if (ki != CRYPT_SLOT_ACTIVE && ki != CRYPT_SLOT_ACTIVE_LAST)
                    continue;
                struct crypt_pbkdf_type pbkdf_ki;
                if (crypt_keyslot_get_pbkdf(cd, j, &pbkdf_ki) < 0) {
                    warnx("couldn't get PBKDF for keyslot %d of device %s", j, devices[i].name);
                    rv = EXIT_FAILURE;
                } else if (pbkdf_ki.max_memory_kb > argon2i_max_memory_kb) {
                    argon2i_max_memory_kb = pbkdf_ki.max_memory_kb;
                }
            }
        }
        crypt_free(cd);
    }
    if (rv != 0)
        return rv;

    /* Add some more memory to be on the safe side
     * TODO: find a reasonable value */
    argon2i_max_memory_kb += 2 * 1024; // 2MB

    /* Check if we have enough memory available to prevent mlock() from
     * triggering the OOM killer. */
    uint64_t mem_swap_avail_kb = get_mem_swap_avail_kb();
    if (argon2i_max_memory_kb > mem_swap_avail_kb) {
        errx(EXIT_FAILURE, "Error: Available memory (%llu kb) less than required (%llu kb)",
             (unsigned long long)mem_swap_avail_kb, (unsigned long long)argon2i_max_memory_kb);
    }

    /* Allocate and lock memory for later usage by LUKS resume in order to
     * prevent swapping out after LUKS devices (which might include swap
     * storage) have been suspended. mlock() also populates the pages, so
     * they are really reserved. The reservation is released right before
     * the devices get resumed. */
    size_t reserve_len = argon2i_max_memory_kb * 1024;
    fprintf(stderr, "Allocating and mlocking memory: %llu kb\n",
            (unsigned long long)argon2i_max_memory_kb);
    void *reserve = mmap(NULL, reserve_len, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (reserve == MAP_FAILED)
        err(EXIT_FAILURE, "couldn't allocate enough memory");
    if (mlock(reserve, reserve_len) == -1)
        err(EXIT_FAILURE, "couldn't lock enough memory");

    /* Keep this program (and the libraries it uses) in memory */
    if (mlockall(MCL_CURRENT) == -1)
        warn("couldn't lock process memory");

    /* Passphrase buffer, never swapped out */
    char *pass = NULL;
    if (do_resume) {
        pass = mmap(NULL, PASSPHRASE_MAX, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (pass == MAP_FAILED)
            err(EXIT_FAILURE, "couldn't allocate memory");
        if (mlock(pass, PASSPHRASE_MAX) == -1)
            err(EXIT_FAILURE, "couldn't lock memory");
        madvise(pass, PASSPHRASE_MAX, MADV_DONTDUMP);
    }

    /* Do the final filesystem sync since we disabled sync_on_suspend in
     * Linux kernel. */
    sync();

    for (int i = 0; i < d_size; i++) {
        struct crypt_device *cd = NULL;
        if (!init_luks(&cd, devices[i].name) || crypt_suspend(cd, devices[i].name)) {
            logmsg("couldn't suspend LUKS device %s", devices[i].name);
            crypt_free(cd);
            rv = EXIT_FAILURE;
            break;
        }
        devices[i].suspended = true;
        logmsg("suspended LUKS device %s", devices[i].name);
        crypt_free(cd);
    }

    /* A partial suspension must go straight to recovery, never to sleep. */
    if (rv == 0) {
        logmsg("Sleeping...");
        int r = sysfs_write(SYSFS_POWER_STATE, "mem");
        if (r < 0) {
            logmsg("couldn't write to %s: %s", SYSFS_POWER_STATE, strerror(-r));
            rv = EXIT_FAILURE;
        }
    }
    logmsg("Resuming...");

    /* Restore original sync_on_suspend and freeze_filesystems values */
    sysfs_restore();

    if (do_resume) {
        /* Release the reserved memory for the PBKDF */
        munlock(reserve, reserve_len);
        munmap(reserve, reserve_len);

        /* Resume in reverse order of suspension: lower devices first */
        bool authenticated = false;
        for (int i = d_size - 1; i >= 0; i--) {
            if (devices[i].suspended && devices[i].resume)
                authenticated |= resume_device(devices[i].name, tty_in, tty_out, pass);
        }
        /* The wrapper captures stdout. Never signal success on rollback. */
        if (rv == 0 && authenticated)
            puts("authenticated");
    }

    return rv;
}
