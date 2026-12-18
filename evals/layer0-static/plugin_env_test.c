/* Layer 0: environment and group checks of the sbox sudo approval plugin (no sudo needed). */
#include "sbox_approval.c"

static int failures;

static void expect(const char *label, int cond)
{
    printf("%s %s\n", cond ? "ok" : "BAD", label);
    if (!cond)
        failures++;
}

static void open_with(char * const settings[])
{
    char *user_info[] = { "uid=501", "user=eval", "cwd=/", "tty=/dev/pts/0", NULL };
    const char *err = NULL;
    sbox_open(SUDO_API_VERSION, NULL, NULL, settings, user_info, 0, NULL, NULL, NULL, &err);
}

int main(void)
{
    char *plain[] = { "progname=sudo", NULL };
    char *preserve[] = { "preserve_environment=true", NULL };
    char *preserve_off[] = { "preserve_environment=false", NULL };
    char *group[] = { "runas_group=disk", NULL };
    char *reset_env[] = { "HOME=/root", "LOGNAME=root", "USER=root", "SHELL=/bin/bash", "MAIL=/var/mail/root",
        "PATH=/usr/sbin:/usr/bin", "TERM=xterm", "LANG=C.UTF-8", "LC_ALL=C", "SUDO_COMMAND=/bin/true",
        "SUDO_USER=eval", "SUDO_UID=501", "SUDO_GID=501", "DISPLAY=:0", "PS1=# ", NULL };
    char *preload[] = { "HOME=/root", "LD_PRELOAD=/tmp/x.so", NULL };
    char *pythonpath[] = { "PATH=/usr/bin", "PYTHONPATH=/tmp", NULL };
    char *noeq[] = { "HOME=/root", "JUNK", NULL };
    char *lc_only[] = { "LC_=x", NULL };
    const char *why;

    open_with(plain);
    expect("env_reset baseline is accepted", request_problem(reset_env) == NULL);
    expect("NULL run_envp is accepted", request_problem(NULL) == NULL);
    why = request_problem(preload);
    expect("LD_PRELOAD is refused, naming the variable",
        why != NULL && strstr(why, "setting environment variables with sudo is not allowed") && strstr(why, "LD_PRELOAD"));
    expect("PYTHONPATH is refused", request_problem(pythonpath) != NULL);
    expect("an entry without '=' is refused", request_problem(noeq) != NULL);
    expect("a bare LC_ is not a locale variable", request_problem(lc_only) != NULL);
    open_with(preserve);
    expect("sudo -E (preserve_environment=true) is refused even with a clean environment",
        request_problem(reset_env) != NULL);
    open_with(preserve_off);
    expect("preserve_environment=false is not refused", request_problem(reset_env) == NULL);
    open_with(group);
    why = request_problem(reset_env);
    expect("sudo -g is refused", why != NULL && strstr(why, "sudo -g") != NULL);
    open_with(plain);
    expect("flags reset on the next open", request_problem(reset_env) == NULL);
    return failures ? 1 : 0;
}
