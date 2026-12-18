/*
 * sbox_approval.c: sudo approval plugin for sbox guests (sudo >= 1.9).
 *
 * Rules, checked in order for every command sudo is about to run:
 *   1. Real uid 0 is always allowed (Lima boot scripts run `sudo -iu` as root).
 *   2. /etc/sbox/sudo-mode: "open" allows, "deny" refuses, "approve" asks
 *      sbox-approvald and blocks until it answers. A missing, unsafe or
 *      unknown mode file refuses.
 *   3. In approve mode, a request is refused before anyone is asked if it
 *      sets environment variables (sudo -E, --preserve-env, VAR=value on the
 *      command line: anything in run_envp beyond what env_reset itself keeps)
 *      or picks a group with -g, because the Mac shows neither. 99-sbox adds
 *      NOSETENV in sudoers too; this is the second lock.
 *
 * Wire protocol with sbox-approvald (/run/sbox/approvald.sock, root only):
 *   plugin -> daemon: one JSON object on one line, at most 64 KiB:
 *     {"v":1,"user":S,"uid":N,"runas_uid":N,"command":S,"argv":[S...],
 *      "cwd":S,"tty":S,"noninteractive":B}
 *     Every byte outside printable ASCII (and '"', '\') is sent as \u00XX,
 *     so the daemon can recover the exact bytes (latin-1 round trip).
 *   daemon -> plugin: one line, at most 64 bytes:
 *     "ALLOW" | "DENY denied" | "DENY timeout" | "DENY unavailable" |
 *     "DENY busy" | "DENY invalid"
 *   Anything else, a closed socket or no answer before the deadline denies.
 *
 * open() always returns 1: returning 0 would disable the plugin (allow all)
 * and -1 would make sudo fail for root too.
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include <sudo_plugin.h>

#ifndef SBOX_MODE_FILE
#define SBOX_MODE_FILE "/etc/sbox/sudo-mode"
#endif
#ifndef SBOX_MODE_OWNER
#define SBOX_MODE_OWNER 0
#endif
#ifndef SBOX_SOCK_PATH
#define SBOX_SOCK_PATH "/run/sbox/approvald.sock"
#endif
#define SBOX_MAX_REQ 65536
#define SBOX_MAX_FIELD 4096
#define SBOX_WAIT_MS (660 * 1000)
#define SBOX_CONNECT_MS 5000

static sudo_printf_t sbox_printf;
static long sbox_real_uid = -1;
static int sbox_noninteractive;
static int sbox_preserve_env;
static int sbox_runas_group;
static char sbox_user[256];
static char sbox_cwd[SBOX_MAX_FIELD];
static char sbox_tty[256];
static char sbox_env_err[160];

/*
 * Names env_reset can put in the command's environment by itself: what sudoers
 * sets (HOME ... SUDO_*), its default env_keep list and its default env_check
 * list (plus LC_*). The guest user can already give the kept ones any value with
 * a plain `export`, so allowing them adds nothing; anything else in run_envp
 * came from -E, --preserve-env or VAR=value and is refused.
 */
static const char *const sbox_env_allowed[] = {
    "HOME", "LOGNAME", "USER", "USERNAME", "SHELL", "MAIL", "PATH",
    "SUDO_COMMAND", "SUDO_USER", "SUDO_UID", "SUDO_GID", "SUDO_HOME", "SUDO_TTY",
    "COLORS", "DISPLAY", "HOSTNAME", "KRB5CCNAME", "LS_COLORS", "PS1", "PS2",
    "XAUTHORITY", "XAUTHORIZATION", "XDG_CURRENT_DESKTOP",
    "COLORTERM", "LANG", "LANGUAGE", "LINGUAS", "TERM", "TZ",
    NULL
};

static void copy_value(char *dst, size_t dstlen, const char *src)
{
    size_t n = strnlen(src, dstlen - 1);
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void say(const char *msg)
{
    if (sbox_printf != NULL)
        sbox_printf(SUDO_CONV_ERROR_MSG, "%s\n", msg);
}

static int sbox_open(unsigned int version, sudo_conv_t conversation,
    sudo_printf_t plugin_printf, char * const settings[],
    char * const user_info[], int submit_optind, char * const submit_argv[],
    char * const submit_envp[], char * const plugin_options[],
    const char **errstr)
{
    (void)version; (void)conversation; (void)submit_optind;
    (void)submit_argv; (void)submit_envp; (void)plugin_options; (void)errstr;

    sbox_printf = plugin_printf;
    sbox_real_uid = -1;
    sbox_noninteractive = 0;
    sbox_preserve_env = 0;
    sbox_runas_group = 0;
    sbox_user[0] = sbox_cwd[0] = sbox_tty[0] = '\0';

    for (int i = 0; settings != NULL && settings[i] != NULL; i++) {
        if (strcmp(settings[i], "noninteractive=true") == 0)
            sbox_noninteractive = 1;
        else if (strncmp(settings[i], "preserve_environment=", 21) == 0 &&
                 strcmp(settings[i] + 21, "false") != 0)
            sbox_preserve_env = 1;
        else if (strncmp(settings[i], "runas_group=", 12) == 0)
            sbox_runas_group = 1;
    }
    for (int i = 0; user_info != NULL && user_info[i] != NULL; i++) {
        const char *kv = user_info[i];
        if (strncmp(kv, "uid=", 4) == 0) {
            char *end = NULL;
            errno = 0;
            long v = strtol(kv + 4, &end, 10);
            if (errno == 0 && end != kv + 4 && *end == '\0' && v >= 0)
                sbox_real_uid = v;
        } else if (strncmp(kv, "user=", 5) == 0) {
            copy_value(sbox_user, sizeof(sbox_user), kv + 5);
        } else if (strncmp(kv, "cwd=", 4) == 0) {
            copy_value(sbox_cwd, sizeof(sbox_cwd), kv + 4);
        } else if (strncmp(kv, "tty=", 4) == 0) {
            copy_value(sbox_tty, sizeof(sbox_tty), kv + 4);
        }
    }
    return 1;
}

static void sbox_close(void)
{
}

static int sbox_show_version(int verbose)
{
    (void)verbose;
    if (sbox_printf != NULL)
        sbox_printf(SUDO_CONV_INFO_MSG, "sbox approval plugin version 1\n");
    return 1;
}

/* Returns 'o' (open), 'd' (deny) or 'a' (approve). Anything unsafe is 'd'. */
static char read_mode(void)
{
    char buf[33];
    struct stat st;
    int fd = open(SBOX_MODE_FILE, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NOCTTY);
    if (fd < 0)
        return 'd';
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != SBOX_MODE_OWNER ||
        (st.st_mode & (S_IWGRP | S_IWOTH)) != 0) {
        close(fd);
        return 'd';
    }
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0)
        return 'd';
    buf[n] = '\0';
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == ' ' || buf[n - 1] == '\r'))
        buf[--n] = '\0';
    if (strcmp(buf, "open") == 0)
        return 'o';
    if (strcmp(buf, "approve") == 0)
        return 'a';
    return 'd';
}

struct sbuf {
    char *p;
    size_t len;
    size_t cap;
    int overflow;
};

static void sb_raw(struct sbuf *b, const char *s, size_t n)
{
    if (b->overflow || n > b->cap - b->len - 1) {
        b->overflow = 1;
        return;
    }
    memcpy(b->p + b->len, s, n);
    b->len += n;
    b->p[b->len] = '\0';
}

#define SB_LIT(b, lit) sb_raw((b), (lit), sizeof(lit) - 1)

static void sb_str(struct sbuf *b, const char *s)
{
    static const char hex[] = "0123456789abcdef";
    sb_raw(b, "\"", 1);
    for (const unsigned char *c = (const unsigned char *)s; *c != '\0' && !b->overflow; c++) {
        if (*c >= 0x20 && *c < 0x7f && *c != '"' && *c != '\\') {
            sb_raw(b, (const char *)c, 1);
        } else {
            char esc[6] = { '\\', 'u', '0', '0', hex[*c >> 4], hex[*c & 0x0f] };
            sb_raw(b, esc, sizeof(esc));
        }
    }
    sb_raw(b, "\"", 1);
}

static void sb_num(struct sbuf *b, long v)
{
    char num[32];
    int n = snprintf(num, sizeof(num), "%ld", v);
    if (n > 0 && (size_t)n < sizeof(num))
        sb_raw(b, num, (size_t)n);
    else
        b->overflow = 1;
}

static const char *info_value(char * const info[], const char *key)
{
    size_t klen = strlen(key);
    for (int i = 0; info != NULL && info[i] != NULL; i++) {
        if (strncmp(info[i], key, klen) == 0 && info[i][klen] == '=')
            return info[i] + klen + 1;
    }
    return NULL;
}

static long remaining_ms(const struct timespec *deadline)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    long ms = (long)(deadline->tv_sec - now.tv_sec) * 1000L +
        (deadline->tv_nsec - now.tv_nsec) / 1000000L;
    return ms < 0 ? 0 : ms;
}

static int send_all(int fd, const char *p, size_t n, const struct timespec *deadline)
{
    while (n > 0) {
        struct pollfd pfd = { fd, POLLOUT, 0 };
        long ms = remaining_ms(deadline);
        if (ms == 0)
            return -1;
        int pr = poll(&pfd, 1, (int)ms);
        if (pr < 0 && errno == EINTR)
            continue;
        if (pr <= 0)
            return -1;
        ssize_t w = send(fd, p, n, MSG_NOSIGNAL);
        if (w < 0 && (errno == EINTR || errno == EAGAIN))
            continue;
        if (w <= 0)
            return -1;
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

/* Reads one line (without the newline) into out. Returns 0 on success. */
static int read_line(int fd, char *out, size_t outlen, const struct timespec *deadline)
{
    size_t len = 0;
    for (;;) {
        struct pollfd pfd = { fd, POLLIN, 0 };
        long ms = remaining_ms(deadline);
        if (ms == 0)
            return -1;
        int pr = poll(&pfd, 1, ms > 60000 ? 60000 : (int)ms);
        if (pr < 0 && errno == EINTR)
            continue;
        if (pr < 0)
            return -1;
        if (pr == 0)
            continue;
        char c;
        ssize_t r = recv(fd, &c, 1, 0);
        if (r < 0 && (errno == EINTR || errno == EAGAIN))
            continue;
        if (r <= 0)
            return -1;
        if (c == '\n') {
            out[len] = '\0';
            return 0;
        }
        if (len + 1 >= outlen)
            return -1;
        out[len++] = c;
    }
}

static const char *ask_approvald(char * const command_info[], char * const run_argv[])
{
    static char req[SBOX_MAX_REQ];
    struct sbuf b = { req, 0, sizeof(req), 0 };
    const char *command = info_value(command_info, "command");
    const char *runas_uid = info_value(command_info, "runas_uid");
    char *end = NULL;
    long ruid = -1;

    req[0] = '\0';
    if (runas_uid != NULL) {
        errno = 0;
        ruid = strtol(runas_uid, &end, 10);
        if (errno != 0 || end == runas_uid || *end != '\0')
            ruid = -1;
    }

    SB_LIT(&b, "{\"v\":1,\"user\":");
    sb_str(&b, sbox_user);
    SB_LIT(&b, ",\"uid\":");
    sb_num(&b, sbox_real_uid);
    SB_LIT(&b, ",\"runas_uid\":");
    sb_num(&b, ruid);
    SB_LIT(&b, ",\"command\":");
    sb_str(&b, command != NULL ? command : "");
    SB_LIT(&b, ",\"argv\":[");
    for (int i = 0; run_argv != NULL && run_argv[i] != NULL; i++) {
        if (i > 0)
            SB_LIT(&b, ",");
        sb_str(&b, run_argv[i]);
    }
    SB_LIT(&b, "],\"cwd\":");
    sb_str(&b, sbox_cwd);
    SB_LIT(&b, ",\"tty\":");
    sb_str(&b, sbox_tty);
    SB_LIT(&b, ",\"noninteractive\":");
    sb_raw(&b, sbox_noninteractive ? "true" : "false", sbox_noninteractive ? 4 : 5);
    SB_LIT(&b, "}\n");
    if (b.overflow)
        return "sbox: command too long to show for approval";

    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0)
        return "sbox: approver unavailable";
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    copy_value(addr.sun_path, sizeof(addr.sun_path), SBOX_SOCK_PATH);

    struct timespec deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += SBOX_CONNECT_MS / 1000;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 && errno != EINPROGRESS) {
        close(fd);
        return "sbox: approver unavailable (sbox-approvald is not running)";
    }
    if (send_all(fd, req, b.len, &deadline) != 0) {
        close(fd);
        return "sbox: approver unavailable";
    }

    char reply[64];
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += SBOX_WAIT_MS / 1000;
    int rc = read_line(fd, reply, sizeof(reply), &deadline);
    close(fd);
    if (rc != 0)
        return "sbox: approver unavailable";
    if (strcmp(reply, "ALLOW") == 0)
        return NULL;
    if (strcmp(reply, "DENY denied") == 0)
        return "sbox: denied by user";
    if (strcmp(reply, "DENY timeout") == 0)
        return "sbox: timed out waiting for approval on your Mac";
    if (strcmp(reply, "DENY busy") == 0)
        return "sbox: too many sudo requests waiting for approval; try again shortly";
    if (strcmp(reply, "DENY invalid") == 0)
        return "sbox: request refused by the approver";
    return "sbox: approver unavailable";
}

static int env_name_allowed(const char *kv, size_t len)
{
    if (len > 3 && strncmp(kv, "LC_", 3) == 0)
        return 1;
    for (int i = 0; sbox_env_allowed[i] != NULL; i++) {
        if (strlen(sbox_env_allowed[i]) == len && strncmp(kv, sbox_env_allowed[i], len) == 0)
            return 1;
    }
    return 0;
}

/* NULL when the request sets no environment variables and picks no group. */
static const char *request_problem(char * const run_envp[])
{
    static const char base[] = "sbox: setting environment variables with sudo is not allowed";
    if (sbox_runas_group)
        return "sbox: choosing a group with sudo -g is not allowed";
    if (sbox_preserve_env)
        return base;
    for (int i = 0; run_envp != NULL && run_envp[i] != NULL; i++) {
        const char *kv = run_envp[i];
        const char *eq = strchr(kv, '=');
        if (eq == NULL || eq == kv)
            return base;
        size_t len = (size_t)(eq - kv);
        if (env_name_allowed(kv, len))
            continue;
        /* Name the variable (letters, digits and _ only, at most 64) to help debugging. */
        char name[65];
        size_t n = 0;
        for (size_t j = 0; j < len && n < sizeof(name) - 1; j++) {
            char c = kv[j];
            name[n++] = ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                         (c >= '0' && c <= '9') || c == '_') ? c : '?';
        }
        name[n] = '\0';
        snprintf(sbox_env_err, sizeof(sbox_env_err), "%s (%s)", base, name);
        return sbox_env_err;
    }
    return NULL;
}

static int sbox_check(char * const command_info[], char * const run_argv[],
    char * const run_envp[], const char **errstr)
{
    if (sbox_real_uid == 0)
        return 1;

    switch (read_mode()) {
    case 'o':
        return 1;
    case 'a': {
        const char *why = request_problem(run_envp);
        if (why != NULL) {
            say(why);
            *errstr = why;
            return 0;
        }
        why = ask_approvald(command_info, run_argv);
        if (why == NULL)
            return 1;
        say(why);
        *errstr = why;
        return 0;
    }
    default:
        say("sbox: sudo is disabled in this sandbox");
        *errstr = "sbox: sudo is disabled in this sandbox";
        return 0;
    }
}

__attribute__((visibility("default")))
struct approval_plugin sbox_approval = {
    SUDO_APPROVAL_PLUGIN,
    SUDO_API_VERSION,
    sbox_open,
    sbox_close,
    sbox_check,
    sbox_show_version
};
