/*
 * cyros-keyd: hardware button daemon for CyrOS.
 *
 * Watches every input device that has a power, volume or brightness key
 * and acts on it, whether the launcher or a game is in front:
 *
 *   Power, short press     suspend   (POWER_BUTTON=suspend|poweroff|ignore)
 *   Power, held 3 seconds  power off (POWER_LONG_PRESS seconds, 0 = off)
 *   Volume up / down       cyros-volume up / down (repeats while held)
 *   Mute                   cyros-volume toggle
 *   Brightness up / down   cyros-brightness up / down
 *
 * Settings come from /etc/cyros/cyros.conf. The press that wakes the
 * device from suspend is ignored, so it does not send it straight back
 * to sleep.
 *
 *   cyros-keyd                      run
 *   cyros-keyd --dry-run --events "power:1@0,power:0@0.4,tick@5"
 *                                   feed synthetic key events (key:value@seconds,
 *                                   or tick@seconds to let time pass) and print
 *                                   the commands instead of running them
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_DEV 32
#define BITS_LONG (sizeof(long) * 8)
#define TEST_BIT(bits, n) (((bits)[(n) / BITS_LONG] >> ((n) % BITS_LONG)) & 1)

static int dry_run;
static double now_override = -1; /* simulated clock in --dry-run */
static volatile sig_atomic_t quit_requested;

static char power_action[16] = "suspend";
static double long_press = 3.0;

static double now(void)
{
    struct timespec ts;

    if (now_override >= 0)
        return now_override;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + ts.tv_nsec / 1e9;
}

static void run(const char *a, const char *b)
{
    pid_t pid;
    int status;

    if (dry_run) {
        printf("run: %s %s\n", a, b);
        fflush(stdout);
        return;
    }
    pid = fork();
    if (pid == 0) {
        int fd = open("/dev/null", O_WRONLY);

        if (fd >= 0) {
            dup2(fd, 1);
            dup2(fd, 2);
        }
        execlp(a, a, b, (char *)NULL);
        _exit(127);
    }
    if (pid > 0)
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
            ;
}

static void load_config(void)
{
    const char *etc = getenv("CYROS_ETC") ? getenv("CYROS_ETC") : "/etc/cyros";
    char path[512], line[256];
    FILE *f;

    snprintf(path, sizeof(path), "%s/cyros.conf", etc);
    f = fopen(path, "r");
    if (!f)
        return;
    while (fgets(line, sizeof(line), f)) {
        char *s = line, *v, *e;

        while (isspace((unsigned char)*s))
            s++;
        v = strchr(s, '=');
        if (!v || *s == '#')
            continue;
        *v++ = 0;
        e = strpbrk(v, "# \t\r\n");
        if (e)
            *e = 0;
        if (!strcmp(s, "POWER_BUTTON") && *v)
            snprintf(power_action, sizeof(power_action), "%s", v);
        else if (!strcmp(s, "POWER_LONG_PRESS") && *v)
            long_press = atof(v);
    }
    fclose(f);
}

/* ---- key handling ---- */

static double power_down_at = -1; /* when the power key went down */
static int power_long_done;
static double ignore_power_until;

static void power_short(void)
{
    if (!strcmp(power_action, "suspend")) {
        run("cyros-power", "suspend");
        /* we are back from suspend: the wake-up press must not count */
        ignore_power_until = now() + 1.5;
    } else if (!strcmp(power_action, "poweroff")) {
        run("cyros-power", "poweroff");
    }
}

/* Call regularly: powers off once the key has been held long enough. */
static void check_long_press(void)
{
    if (power_down_at < 0 || power_long_done || long_press <= 0)
        return;
    if (now() - power_down_at >= long_press) {
        power_long_done = 1;
        run("cyros-power", "poweroff");
    }
}

static void key_event(int code, int value)
{
    double t = now();

    switch (code) {
    case KEY_POWER:
        if (value == 1) {
            if (t < ignore_power_until)
                return;
            power_down_at = t;
            power_long_done = 0;
        } else if (value == 0 && power_down_at >= 0) {
            int was_long = power_long_done;

            power_down_at = -1;
            if (!was_long)
                power_short();
        }
        break;
    case KEY_VOLUMEUP:
        if (value)
            run("cyros-volume", "up");
        break;
    case KEY_VOLUMEDOWN:
        if (value)
            run("cyros-volume", "down");
        break;
    case KEY_MUTE:
        if (value == 1)
            run("cyros-volume", "toggle");
        break;
    case KEY_BRIGHTNESSUP:
        if (value)
            run("cyros-brightness", "up");
        break;
    case KEY_BRIGHTNESSDOWN:
        if (value)
            run("cyros-brightness", "down");
        break;
    }
}

static int key_code(const char *name)
{
    static const struct { const char *name; int code; } keys[] = {
        {"power", KEY_POWER},          {"volumeup", KEY_VOLUMEUP},
        {"volumedown", KEY_VOLUMEDOWN}, {"mute", KEY_MUTE},
        {"brightnessup", KEY_BRIGHTNESSUP},
        {"brightnessdown", KEY_BRIGHTNESSDOWN},
    };
    unsigned i;

    for (i = 0; i < sizeof(keys) / sizeof(keys[0]); i++)
        if (!strcmp(name, keys[i].name))
            return keys[i].code;
    return -1;
}

/* --dry-run --events "power:1@0,power:0@0.4,tick@5" */
static int simulate(const char *events)
{
    char *copy = strdup(events), *tok, *save = NULL;

    now_override = 0;
    for (tok = strtok_r(copy, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
        char *at = strchr(tok, '@'), *colon;
        double t;
        int code;

        if (!at) {
            fprintf(stderr, "cyros-keyd: bad event %s\n", tok);
            return 1;
        }
        *at = 0;
        t = atof(at + 1);
        /* let time pass in small steps so long presses fire on time */
        while (now_override + 0.1 < t) {
            now_override += 0.1;
            check_long_press();
        }
        now_override = t;
        check_long_press();
        if (!strcmp(tok, "tick"))
            continue;
        colon = strchr(tok, ':');
        if (!colon) {
            fprintf(stderr, "cyros-keyd: bad event %s\n", tok);
            return 1;
        }
        *colon = 0;
        code = key_code(tok);
        if (code < 0) {
            fprintf(stderr, "cyros-keyd: unknown key %s\n", tok);
            return 1;
        }
        key_event(code, atoi(colon + 1));
        check_long_press();
    }
    free(copy);
    return 0;
}

/* ---- devices ---- */

static int fds[MAX_DEV], nfds;

static const char *input_dir(void)
{
    return getenv("CYROS_INPUT") ? getenv("CYROS_INPUT") : "/dev/input";
}

static void open_devices(void)
{
    DIR *d = opendir(input_dir());
    struct dirent *e;
    int i;

    for (i = 0; i < nfds; i++)
        close(fds[i]);
    nfds = 0;
    if (!d)
        return;
    while ((e = readdir(d)) && nfds < MAX_DEV) {
        unsigned long keys[KEY_MAX / BITS_LONG + 1];
        char path[512];
        int fd;

        if (strncmp(e->d_name, "event", 5))
            continue;
        snprintf(path, sizeof(path), "%s/%s", input_dir(), e->d_name);
        fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0)
            continue;
        memset(keys, 0, sizeof(keys));
        if (ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(keys)), keys) < 0 ||
            !(TEST_BIT(keys, KEY_POWER) || TEST_BIT(keys, KEY_VOLUMEUP) ||
              TEST_BIT(keys, KEY_MUTE) || TEST_BIT(keys, KEY_BRIGHTNESSUP))) {
            close(fd);
            continue;
        }
        fds[nfds++] = fd;
    }
    closedir(d);
}

static int count_nodes(void)
{
    DIR *d = opendir(input_dir());
    struct dirent *e;
    int n = 0;

    if (!d)
        return 0;
    while ((e = readdir(d)))
        if (!strncmp(e->d_name, "event", 5))
            n++;
    closedir(d);
    return n;
}

static void on_signal(int sig)
{
    (void)sig;
    quit_requested = 1;
}

int main(int argc, char **argv)
{
    const char *events = NULL;
    struct sigaction sa;
    double last_scan;
    int nodes, i;

    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--dry-run"))
            dry_run = 1;
        else if (!strcmp(argv[i], "--events") && i + 1 < argc)
            events = argv[++i];
        else {
            fprintf(stderr, "Usage: cyros-keyd [--dry-run --events LIST]\n");
            return 1;
        }
    }
    load_config();
    if (events)
        return simulate(events);

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    open_devices();
    nodes = count_nodes();
    last_scan = now();

    while (!quit_requested) {
        struct pollfd p[MAX_DEV];
        int rc;

        for (i = 0; i < nfds; i++) {
            p[i].fd = fds[i];
            p[i].events = POLLIN;
        }
        /* wake up often while the power key is held, to time long presses */
        rc = poll(p, (nfds_t)nfds, power_down_at >= 0 ? 100 : 2000);
        if (rc > 0) {
            for (i = 0; i < nfds; i++) {
                struct input_event ev[16];
                ssize_t len;

                if (!(p[i].revents & POLLIN))
                    continue;
                while ((len = read(fds[i], ev, sizeof(ev))) > 0) {
                    size_t k;

                    for (k = 0; k < (size_t)len / sizeof(ev[0]); k++)
                        if (ev[k].type == EV_KEY)
                            key_event(ev[k].code, ev[k].value);
                }
            }
        }
        check_long_press();
        if (now() - last_scan >= 3) {
            int n = count_nodes();

            if (n != nodes) {
                open_devices();
                nodes = n;
            }
            last_scan = now();
        }
    }
    for (i = 0; i < nfds; i++)
        close(fds[i]);
    return 0;
}
