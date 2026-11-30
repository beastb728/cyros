/*
 * cyros-ui: graphical, controller-driven launcher for CyrOS.
 *
 * Draws straight to the Linux framebuffer (/dev/fb0) and reads every
 * evdev device, so it works with a keyboard or any game controller:
 *
 *   D-pad / left stick / arrow keys   move
 *   A / Enter / Space                 select
 *   B / Esc / Backspace               back
 *   L1, R1 / Tab, PgUp, PgDn          switch tab
 *   Start                             Games tab
 *   Select                            Settings tab
 *
 * Tabs: Games (the library in /etc/cyros/library.conf, with play time),
 * Settings (profile, brightness, volume), System (live CyrOS state) and
 * Power. All actions go through the cyros-* commands, so the policy
 * stays in one place.
 *
 *   cyros-ui                          run on the framebuffer
 *   cyros-ui --render FILE.ppm [--size WxH] [--tab N] [--keys k1,k2,...]
 *                                     draw one frame to a PPM file without
 *                                     touching the hardware; commands are
 *                                     printed instead of run (for tests)
 *
 * Paths follow the CYROS_ETC, CYROS_RUN, CYROS_LIB, CYROS_SYS and
 * CYROS_PROC environment variables like the shell tools.
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/input.h>
#include <linux/kd.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#include "font.h"

#define C_BG     0x0f1318
#define C_PANEL  0x1a2029
#define C_LINE   0x2a323d
#define C_TEXT   0xe8ecf0
#define C_DIM    0x8792a0
#define C_ACCENT 0x3fa9f5
#define C_SELECT 0x22476b
#define C_GOOD   0x4cc274
#define C_WARN   0xf5b041
#define C_BAD    0xe5534b

#define ARRAY_LEN(a) (sizeof(a) / sizeof((a)[0]))

static const char *etc_dir, *run_dir, *lib_dir, *sys_dir, *proc_dir, *share_dir;
static int dry_run;
static volatile sig_atomic_t quit_requested;

/* ------------------------------------------------------------------ */
/* helpers                                                             */
/* ------------------------------------------------------------------ */

static char *trim(char *s)
{
    char *e;

    while (isspace((unsigned char)*s))
        s++;
    e = s + strlen(s);
    while (e > s && isspace((unsigned char)e[-1]))
        *--e = 0;
    return s;
}

static int read_line(const char *path, char *buf, size_t n)
{
    FILE *f = fopen(path, "r");

    buf[0] = 0;
    if (!f)
        return -1;
    if (!fgets(buf, (int)n, f))
        buf[0] = 0;
    fclose(f);
    buf[strcspn(buf, "\r\n")] = 0;
    return buf[0] ? 0 : -1;
}

static void read_state(const char *dir, const char *name, char *buf, size_t n,
                       const char *def)
{
    char path[512];

    snprintf(path, sizeof(path), "%s/%s", dir, name);
    if (read_line(path, buf, n) < 0)
        snprintf(buf, n, "%s", def);
}

static long read_long(const char *path, long def)
{
    char buf[64];

    if (read_line(path, buf, sizeof(buf)) < 0)
        return def;
    return strtol(buf, NULL, 10);
}

/* Look up KEY=value in /etc/cyros/cyros.conf. */
static long conf_long(const char *key, long def)
{
    char path[512], line[256];
    size_t klen = strlen(key);
    long val = def;
    FILE *f;

    snprintf(path, sizeof(path), "%s/cyros.conf", etc_dir);
    f = fopen(path, "r");
    if (!f)
        return def;
    while (fgets(line, sizeof(line), f)) {
        char *s = trim(line), *hash;

        if (strncmp(s, key, klen) != 0 || s[klen] != '=')
            continue;
        s += klen + 1;
        hash = strchr(s, '#');
        if (hash)
            *hash = 0;
        s = trim(s);
        if (*s)
            val = strtol(s, NULL, 10);
    }
    fclose(f);
    return val;
}

/* Run a command and wait for it. quiet: discard its output. */
static int run_argv(char *const argv[], int quiet)
{
    pid_t pid;
    int status, i;

    if (dry_run) {
        printf("run:");
        for (i = 0; argv[i]; i++)
            printf(" %s", argv[i]);
        printf("\n");
        fflush(stdout);
        return 0;
    }
    pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        if (quiet) {
            int fd = open("/dev/null", O_WRONLY);

            if (fd >= 0) {
                dup2(fd, 1);
                dup2(fd, 2);
            }
        }
        execvp(argv[0], argv);
        _exit(127);
    }
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR)
            return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

#define RUN(...)                                        \
    do {                                                \
        char *const run_args_[] = {__VA_ARGS__, NULL};  \
        run_argv(run_args_, 1);                         \
    } while (0)

/* Run a command and capture the first line of its output. */
static int capture(char *const argv[], char *buf, size_t n)
{
    int fds[2], status;
    ssize_t len;
    pid_t pid;

    buf[0] = 0;
    if (dry_run || pipe(fds) < 0)
        return -1;
    pid = fork();
    if (pid < 0) {
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    if (pid == 0) {
        int null = open("/dev/null", O_WRONLY);

        dup2(fds[1], 1);
        if (null >= 0)
            dup2(null, 2);
        close(fds[0]);
        execvp(argv[0], argv);
        _exit(127);
    }
    close(fds[1]);
    len = read(fds[0], buf, n - 1);
    buf[len > 0 ? len : 0] = 0;
    close(fds[0]);
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
        ;
    buf[strcspn(buf, "\n")] = 0;
    return 0;
}

/* ------------------------------------------------------------------ */
/* drawing                                                             */
/* ------------------------------------------------------------------ */

typedef struct {
    int w, h;
    uint32_t *px;
} Canvas;

static int S = 2; /* pixel scale of the font */

static void fill(Canvas *c, int x, int y, int w, int h, uint32_t col)
{
    int x1 = x + w, y1 = y + h, i, j;

    if (x < 0)
        x = 0;
    if (y < 0)
        y = 0;
    if (x1 > c->w)
        x1 = c->w;
    if (y1 > c->h)
        y1 = c->h;
    for (j = y; j < y1; j++)
        for (i = x; i < x1; i++)
            c->px[(size_t)j * c->w + i] = col;
}

static int cell_w(int s) { return (FONT_W + 1) * s; }
static int line_h(void) { return (FONT_H + 5) * S; }

static int text_w(const char *t, int s)
{
    int n = (int)strlen(t);

    return n ? n * cell_w(s) - s : 0;
}

/* Draw text at scale s; returns the x after the text. */
static int text_s(Canvas *c, int x, int y, int s, uint32_t col, const char *t)
{
    for (; *t; t++) {
        int ch = (unsigned char)*t, r, k, dy;

        if (ch < FONT_FIRST || ch > FONT_LAST)
            ch = '?';
        dy = strchr(FONT_DESCENDERS, ch) ? FONT_DESCENT * s : 0;
        for (r = 0; r < FONT_H; r++)
            for (k = 0; k < FONT_W; k++)
                if (font_glyphs[ch - FONT_FIRST][r][k] == '#')
                    fill(c, x + k * s, y + dy + r * s, s, s, col);
        x += cell_w(s);
    }
    return x;
}

static int text(Canvas *c, int x, int y, uint32_t col, const char *t)
{
    return text_s(c, x, y, S, col, t);
}

static void text_right(Canvas *c, int xr, int y, uint32_t col, const char *t)
{
    text(c, xr - text_w(t, S), y, col, t);
}

/* Fit text into max_px by cutting it and adding "..". */
static void text_fit(Canvas *c, int x, int y, int max_px, uint32_t col, const char *t)
{
    char buf[256];
    int max_chars = (max_px + S) / cell_w(S);

    if ((int)strlen(t) <= max_chars || max_chars < 3) {
        text(c, x, y, col, t);
        return;
    }
    snprintf(buf, sizeof(buf), "%.*s..", max_chars - 2, t);
    text(c, x, y, col, buf);
}

/* ------------------------------------------------------------------ */
/* framebuffer and console                                             */
/* ------------------------------------------------------------------ */

static struct {
    int fd;
    uint8_t *mem;
    size_t len;
    struct fb_var_screeninfo v;
    struct fb_fix_screeninfo f;
} fb = {.fd = -1};

static int fb_open(void)
{
    const char *dev = getenv("CYROS_FB") ? getenv("CYROS_FB") : "/dev/fb0";

    fb.fd = open(dev, O_RDWR);
    if (fb.fd < 0)
        return -1;
    if (ioctl(fb.fd, FBIOGET_VSCREENINFO, &fb.v) < 0 ||
        ioctl(fb.fd, FBIOGET_FSCREENINFO, &fb.f) < 0)
        goto fail;
    if (fb.v.bits_per_pixel != 32 && fb.v.bits_per_pixel != 24 &&
        fb.v.bits_per_pixel != 16)
        goto fail;
    fb.len = fb.f.smem_len;
    fb.mem = mmap(NULL, fb.len, PROT_READ | PROT_WRITE, MAP_SHARED, fb.fd, 0);
    if (fb.mem == MAP_FAILED)
        goto fail;
    return 0;
fail:
    close(fb.fd);
    fb.fd = -1;
    return -1;
}

static uint32_t fb_pack(uint32_t rgb)
{
    uint32_t r = (rgb >> 16) & 0xff, g = (rgb >> 8) & 0xff, b = rgb & 0xff;

    return ((r >> (8 - fb.v.red.length)) << fb.v.red.offset) |
           ((g >> (8 - fb.v.green.length)) << fb.v.green.offset) |
           ((b >> (8 - fb.v.blue.length)) << fb.v.blue.offset);
}

static void fb_blit(const Canvas *c)
{
    int bpp = fb.v.bits_per_pixel / 8;
    int w = c->w < (int)fb.v.xres ? c->w : (int)fb.v.xres;
    int h = c->h < (int)fb.v.yres ? c->h : (int)fb.v.yres;
    int direct = bpp == 4 && fb.v.red.offset == 16 && fb.v.green.offset == 8 &&
                 fb.v.blue.offset == 0;
    uint8_t *base = fb.mem + (size_t)fb.v.yoffset * fb.f.line_length +
                    (size_t)fb.v.xoffset * bpp;
    int x, y;

    for (y = 0; y < h; y++) {
        uint8_t *row = base + (size_t)y * fb.f.line_length;
        const uint32_t *src = c->px + (size_t)y * c->w;

        if ((size_t)(row - fb.mem) + (size_t)w * bpp > fb.len)
            break;
        if (direct) {
            memcpy(row, src, (size_t)w * 4);
            continue;
        }
        for (x = 0; x < w; x++) {
            uint32_t p = fb_pack(src[x]);

            memcpy(row + (size_t)x * bpp, &p, bpp);
        }
    }
}

static struct termios saved_tio;
static int tio_saved, kd_graphics;

static void screen_enter(void)
{
    if (isatty(0) && tcgetattr(0, &saved_tio) == 0) {
        struct termios t = saved_tio;

        tio_saved = 1;
        t.c_lflag &= ~(ICANON | ECHO);
        tcsetattr(0, TCSANOW, &t);
    }
    /* Stop the text console drawing over us. */
    if (ioctl(0, KDSETMODE, KD_GRAPHICS) == 0)
        kd_graphics = 1;
    printf("\033[?25l");
    fflush(stdout);
}

static void screen_leave(void)
{
    if (kd_graphics) {
        ioctl(0, KDSETMODE, KD_TEXT);
        kd_graphics = 0;
    }
    if (tio_saved) {
        tcflush(0, TCIFLUSH); /* drop the keys we consumed as evdev */
        tcsetattr(0, TCSANOW, &saved_tio);
        tio_saved = 0;
    }
    printf("\033[?25h\033[2J\033[H");
    fflush(stdout);
}

/* ------------------------------------------------------------------ */
/* input                                                               */
/* ------------------------------------------------------------------ */

enum {
    A_NONE, A_UP, A_DOWN, A_LEFT, A_RIGHT, A_OK, A_BACK, A_NEXT, A_PREV,
    A_HOME, A_SETTINGS
};

#define MAX_DEV 32
#define BITS_LONG (sizeof(long) * 8)

typedef struct {
    int fd;
    int pad; /* has gamepad buttons: its sticks count as navigation */
    int min[2], max[2], armed[2];
} Dev;

static Dev devs[MAX_DEV];
static int ndev;

static const char *input_dir(void)
{
    return getenv("CYROS_INPUT") ? getenv("CYROS_INPUT") : "/dev/input";
}

static int count_event_nodes(void)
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

static void input_close(void)
{
    int i;

    for (i = 0; i < ndev; i++)
        close(devs[i].fd);
    ndev = 0;
}

static void input_open(void)
{
    DIR *d = opendir(input_dir());
    struct dirent *e;

    input_close();
    if (!d)
        return;
    while ((e = readdir(d)) && ndev < MAX_DEV) {
        unsigned long keys[KEY_MAX / BITS_LONG + 1];
        char path[512];
        Dev *dv = &devs[ndev];
        int a;

        if (strncmp(e->d_name, "event", 5))
            continue;
        snprintf(path, sizeof(path), "%s/%s", input_dir(), e->d_name);
        dv->fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (dv->fd < 0)
            continue;
        memset(keys, 0, sizeof(keys));
        ioctl(dv->fd, EVIOCGBIT(EV_KEY, sizeof(keys)), keys);
        dv->pad = (keys[BTN_GAMEPAD / BITS_LONG] >> (BTN_GAMEPAD % BITS_LONG)) & 1;
        for (a = 0; a < 2; a++) {
            struct input_absinfo ai;

            dv->min[a] = dv->max[a] = 0;
            dv->armed[a] = 1;
            if (ioctl(dv->fd, EVIOCGABS(a == 0 ? ABS_X : ABS_Y), &ai) == 0) {
                dv->min[a] = ai.minimum;
                dv->max[a] = ai.maximum;
            }
        }
        ndev++;
    }
    closedir(d);
}

static int map_key(int code, int value)
{
    int action = A_NONE, nav = 0;

    switch (code) {
    case KEY_UP: case BTN_DPAD_UP: action = A_UP; nav = 1; break;
    case KEY_DOWN: case BTN_DPAD_DOWN: action = A_DOWN; nav = 1; break;
    case KEY_LEFT: case BTN_DPAD_LEFT: action = A_LEFT; nav = 1; break;
    case KEY_RIGHT: case BTN_DPAD_RIGHT: action = A_RIGHT; nav = 1; break;
    case KEY_ENTER: case KEY_KPENTER: case KEY_SPACE: case BTN_SOUTH:
        action = A_OK; break;
    case KEY_ESC: case KEY_BACKSPACE: case BTN_EAST: action = A_BACK; break;
    case KEY_TAB: case KEY_PAGEDOWN: case BTN_TR: action = A_NEXT; break;
    case KEY_PAGEUP: case BTN_TL: action = A_PREV; break;
    case BTN_START: case KEY_HOME: action = A_HOME; break;
    case BTN_SELECT: case BTN_MODE: action = A_SETTINGS; break;
    }
    if (value == 0 || (value == 2 && !nav))
        return A_NONE;
    return action;
}

static int map_abs(Dev *dv, int code, int value)
{
    int axis, center, half, off;

    if (code == ABS_HAT0X)
        return value < 0 ? A_LEFT : value > 0 ? A_RIGHT : A_NONE;
    if (code == ABS_HAT0Y)
        return value < 0 ? A_UP : value > 0 ? A_DOWN : A_NONE;
    if (!dv->pad || (code != ABS_X && code != ABS_Y))
        return A_NONE;
    axis = code == ABS_X ? 0 : 1;
    if (dv->max[axis] <= dv->min[axis])
        return A_NONE;
    center = (dv->min[axis] + dv->max[axis]) / 2;
    half = (dv->max[axis] - dv->min[axis]) / 2;
    off = value - center;
    if (dv->armed[axis] && abs(off) > half / 2) {
        dv->armed[axis] = 0;
        if (axis == 0)
            return off < 0 ? A_LEFT : A_RIGHT;
        return off < 0 ? A_UP : A_DOWN;
    }
    if (abs(off) < half / 4)
        dv->armed[axis] = 1;
    return A_NONE;
}

/* ------------------------------------------------------------------ */
/* model                                                               */
/* ------------------------------------------------------------------ */

typedef struct {
    char name[96];
    long secs;
    int sessions;
} Game;

static Game games[256];
static int ngames;

static void load_games(void)
{
    char path[512], line[1024];
    FILE *f;

    ngames = 0;
    snprintf(path, sizeof(path), "%s/library.conf", etc_dir);
    f = fopen(path, "r");
    if (f) {
        while (fgets(line, sizeof(line), f) && ngames < (int)ARRAY_LEN(games)) {
            char *s = trim(line), *bar;

            if (!*s || *s == '#')
                continue;
            bar = strchr(s, '|');
            if (bar)
                *bar = 0;
            s = trim(s);
            if (!*s)
                continue;
            snprintf(games[ngames].name, sizeof(games[ngames].name), "%s", s);
            games[ngames].secs = 0;
            games[ngames].sessions = 0;
            ngames++;
        }
        fclose(f);
    }

    snprintf(path, sizeof(path), "%s/playtime", lib_dir);
    f = fopen(path, "r");
    if (!f)
        return;
    while (fgets(line, sizeof(line), f)) {
        char *name = strtok(line, "\t"), *secs = strtok(NULL, "\t"),
             *sess = strtok(NULL, "\t\n");
        int i;

        if (!name || !secs)
            continue;
        for (i = 0; i < ngames; i++)
            if (!strcmp(games[i].name, name)) {
                games[i].secs = strtol(secs, NULL, 10);
                games[i].sessions = sess ? atoi(sess) : 0;
            }
    }
    fclose(f);
}

typedef struct {
    char profile[32], mode[16], rec[32], reason[48], cls[128], cpu[16],
         pred[16], battery[48], temp[16], version[24], applied[64];
    long mem_kb;
    int services_up, services_total;
    int brightness; /* percent, -1 when there is no backlight */
    int volume;     /* percent, -1 when unknown */
    int muted;
} Status;

static Status st;

static int backlight_percent(void)
{
    char path[512];
    struct dirent *e;
    DIR *d;
    int pct = -1;

    snprintf(path, sizeof(path), "%s/class/backlight", sys_dir);
    d = opendir(path);
    if (!d)
        return -1;
    while ((e = readdir(d))) {
        char p[1024];
        long cur, max;

        if (e->d_name[0] == '.')
            continue;
        snprintf(p, sizeof(p), "%s/%s/max_brightness", path, e->d_name);
        max = read_long(p, 0);
        snprintf(p, sizeof(p), "%s/%s/brightness", path, e->d_name);
        cur = read_long(p, 0);
        if (max > 0) {
            pct = (int)((cur * 100 + max / 2) / max);
            break;
        }
    }
    closedir(d);
    return pct;
}

static void load_volume(void)
{
    char *const argv[] = {"cyros-volume", NULL};
    char buf[128], *pct;

    st.volume = -1;
    st.muted = 0;
    if (capture(argv, buf, sizeof(buf)) < 0)
        return;
    pct = strchr(buf, '%');
    if (!pct)
        return;
    while (pct > buf && isdigit((unsigned char)pct[-1]))
        pct--;
    st.volume = atoi(pct);
    st.muted = strstr(buf, "muted") != NULL;
}

static void load_status(void)
{
    static const char *const services[] = {
        "cyros-telemetryd", "cyros-decisiond", "cyros-autoprofiled",
        "cyros-keyd", "cyros-watchdogd"};
    char path[512], line[256];
    unsigned i;
    FILE *f;

    read_state(etc_dir, "default_profile", st.profile, sizeof(st.profile), "balanced");
    read_state(etc_dir, "mode", st.mode, sizeof(st.mode), "auto");
    read_state(share_dir, "version", st.version, sizeof(st.version), "?");
    read_state(run_dir, "recommendation", st.rec, sizeof(st.rec), "-");
    read_state(run_dir, "reason", st.reason, sizeof(st.reason), "-");
    read_state(run_dir, "class", st.cls, sizeof(st.cls), "unknown -");
    read_state(run_dir, "cpu", st.cpu, sizeof(st.cpu), "?");
    read_state(run_dir, "predicted", st.pred, sizeof(st.pred), "?");
    read_state(run_dir, "battery", st.battery, sizeof(st.battery), "none AC");
    read_state(run_dir, "temp", st.temp, sizeof(st.temp), "none");
    read_state(run_dir, "applied", st.applied, sizeof(st.applied), "-");

    st.mem_kb = -1;
    snprintf(path, sizeof(path), "%s/meminfo", proc_dir);
    f = fopen(path, "r");
    if (f) {
        while (fgets(line, sizeof(line), f))
            if (sscanf(line, "MemAvailable: %ld", &st.mem_kb) == 1)
                break;
        fclose(f);
    }

    st.services_up = 0;
    st.services_total = (int)ARRAY_LEN(services);
    for (i = 0; i < ARRAY_LEN(services); i++) {
        long pid;

        snprintf(path, sizeof(path), "%s/%s.pid", run_dir, services[i]);
        pid = read_long(path, 0);
        if (pid > 0 && kill((pid_t)pid, 0) == 0)
            st.services_up++;
    }
    st.brightness = backlight_percent();
}

/* ------------------------------------------------------------------ */
/* UI state and actions                                                */
/* ------------------------------------------------------------------ */

enum { TAB_GAMES, TAB_SETTINGS, TAB_SYSTEM, TAB_POWER, NTABS };
static const char *const tab_names[NTABS] = {"Games", "Settings", "System", "Power"};

enum { SET_PROFILE, SET_BRIGHTNESS, SET_VOLUME, NSETTINGS };
static const char *const profile_choices[] = {"auto", "performance", "balanced", "powersave"};

enum { PW_SUSPEND, PW_REBOOT, PW_POWEROFF, PW_EXIT, NPOWER };
static const char *const power_names[NPOWER] = {"Suspend", "Reboot", "Power off", "Exit to shell"};

static int tab, sel[NTABS], scroll_top, confirm = -1;
static char toast[128];
static time_t toast_until;
static int launch_index = -1;

static void say(const char *msg)
{
    snprintf(toast, sizeof(toast), "%s", msg);
    toast_until = time(NULL) + 3;
}

static int profile_choice(void)
{
    unsigned i;

    if (strcmp(st.mode, "manual") != 0)
        return 0;
    for (i = 1; i < ARRAY_LEN(profile_choices); i++)
        if (!strcmp(st.profile, profile_choices[i]))
            return (int)i;
    return 0;
}

static int item_count(void)
{
    switch (tab) {
    case TAB_GAMES: return ngames;
    case TAB_SETTINGS: return NSETTINGS;
    case TAB_POWER: return NPOWER;
    }
    return 0;
}

static void switch_tab(int t)
{
    tab = (t + NTABS) % NTABS;
    scroll_top = 0;
    confirm = -1;
    if (tab == TAB_SETTINGS)
        load_volume();
}

static void adjust_setting(int dir)
{
    char msg[96];

    switch (sel[TAB_SETTINGS]) {
    case SET_PROFILE: {
        int n = (int)ARRAY_LEN(profile_choices);
        int c = (profile_choice() + dir + n) % n;

        RUN("cyros-profile", (char *)profile_choices[c]);
        snprintf(msg, sizeof(msg), "Profile: %s", profile_choices[c]);
        say(msg);
        if (dry_run) { /* reflect the change without the real command */
            snprintf(st.mode, sizeof(st.mode), "%s", c ? "manual" : "auto");
            if (c)
                snprintf(st.profile, sizeof(st.profile), "%s", profile_choices[c]);
        }
        break;
    }
    case SET_BRIGHTNESS:
        RUN("cyros-brightness", dir > 0 ? "up" : "down");
        break;
    case SET_VOLUME:
        RUN("cyros-volume", dir > 0 ? "up" : "down");
        load_volume();
        break;
    }
    if (!dry_run)
        load_status();
}

/* Returns 1 when the UI should exit. */
static int handle(int a)
{
    int n = item_count();

    if (a != A_OK)
        confirm = -1;
    switch (a) {
    case A_UP:
        if (n)
            sel[tab] = (sel[tab] - 1 + n) % n;
        break;
    case A_DOWN:
        if (n)
            sel[tab] = (sel[tab] + 1) % n;
        break;
    case A_LEFT:
    case A_RIGHT:
        if (tab == TAB_SETTINGS)
            adjust_setting(a == A_RIGHT ? 1 : -1);
        else
            switch_tab(tab + (a == A_RIGHT ? 1 : -1));
        break;
    case A_NEXT: switch_tab(tab + 1); break;
    case A_PREV: switch_tab(tab - 1); break;
    case A_HOME: switch_tab(TAB_GAMES); break;
    case A_SETTINGS: switch_tab(TAB_SETTINGS); break;
    case A_BACK:
        if (tab != TAB_GAMES)
            switch_tab(TAB_GAMES);
        break;
    case A_OK:
        if (tab == TAB_GAMES && n) {
            launch_index = sel[tab];
        } else if (tab == TAB_SETTINGS) {
            if (sel[tab] == SET_VOLUME) {
                RUN("cyros-volume", st.muted ? "unmute" : "mute");
                load_volume();
            } else {
                adjust_setting(1);
            }
        } else if (tab == TAB_POWER) {
            int p = sel[tab];

            if ((p == PW_REBOOT || p == PW_POWEROFF) && confirm != p) {
                confirm = p;
                say("Press A again to confirm");
                break;
            }
            confirm = -1;
            if (p == PW_SUSPEND)
                RUN("cyros-power", "suspend");
            else if (p == PW_REBOOT)
                RUN("cyros-power", "reboot");
            else if (p == PW_POWEROFF)
                RUN("cyros-power", "poweroff");
            else
                return 1;
        }
        break;
    }
    return 0;
}

/* ------------------------------------------------------------------ */
/* rendering                                                           */
/* ------------------------------------------------------------------ */

static void format_playtime(const Game *g, char *buf, size_t n)
{
    if (g->secs <= 0)
        snprintf(buf, n, "New");
    else if (g->secs < 3600)
        snprintf(buf, n, "%ldm", (g->secs + 59) / 60);
    else
        snprintf(buf, n, "%ldh %02ldm", g->secs / 3600, (g->secs % 3600) / 60);
}

static void bar(Canvas *c, int x, int y, int w, int h, int pct, uint32_t col)
{
    fill(c, x, y, w, h, C_LINE);
    if (pct > 0)
        fill(c, x, y, w * (pct > 100 ? 100 : pct) / 100, h, col);
}

static void draw_top(Canvas *c, int bar_h)
{
    char cap[16], status[32], buf[64], clock[16];
    int pad = 6 * S, x, y = (bar_h - FONT_H * S) / 2;
    time_t now = time(NULL);
    struct tm tm;

    fill(c, 0, 0, c->w, bar_h, C_PANEL);
    text(c, pad, y, C_ACCENT, "CyrOS");

    localtime_r(&now, &tm);
    strftime(clock, sizeof(clock), "%H:%M", &tm);
    x = c->w - pad - text_w(clock, S);
    text(c, x, y, C_TEXT, clock);

    if (sscanf(st.battery, "%15s %31s", cap, status) == 2 && strcmp(cap, "none")) {
        int pct = atoi(cap), bw = 12 * S, bh = FONT_H * S;
        uint32_t col = pct <= 15 ? C_BAD : pct <= 30 ? C_WARN : C_GOOD;

        snprintf(buf, sizeof(buf), "%d%%%s", pct, strcmp(status, "Charging") ? "" : "+");
        x -= 4 * cell_w(S) + text_w(buf, S);
        text(c, x, y, C_TEXT, buf);
        x -= bw + 2 * S;
        fill(c, x, y, bw, bh, C_DIM);
        fill(c, x + S, y + S, bw - 2 * S, bh - 2 * S, C_PANEL);
        fill(c, x + bw, y + bh / 3, S, bh / 3, C_DIM);
        fill(c, x + 2 * S, y + 2 * S, (bw - 4 * S) * pct / 100, bh - 4 * S, col);
    }
    if (strcmp(st.temp, "none")) {
        int t = atoi(st.temp);

        snprintf(buf, sizeof(buf), "%dC", t);
        x -= 3 * cell_w(S) + text_w(buf, S);
        text(c, x, y, t >= 90 ? C_BAD : t >= 80 ? C_WARN : C_TEXT, buf);
    }
    snprintf(buf, sizeof(buf), "%s%s", st.profile, strcmp(st.mode, "manual") ? "" : "*");
    x -= 3 * cell_w(S) + text_w(buf, S);
    text(c, x, y, C_DIM, buf);
}

static void draw_tabs(Canvas *c, int y)
{
    int x = 6 * S, i;

    for (i = 0; i < NTABS; i++) {
        int w = text_w(tab_names[i], S);

        if (i == tab) {
            text(c, x, y, C_TEXT, tab_names[i]);
            fill(c, x, y + FONT_H * S + 2 * S, w, S, C_ACCENT);
        } else {
            text(c, x, y, C_DIM, tab_names[i]);
        }
        x += w + 4 * cell_w(S);
    }
    fill(c, 0, y + FONT_H * S + 4 * S, c->w, S > 1 ? S / 2 : 1, C_LINE);
}

static void row_bg(Canvas *c, int y, int row_h, int selected)
{
    if (!selected)
        return;
    fill(c, 4 * S, y, c->w - 8 * S, row_h, C_SELECT);
    fill(c, 4 * S, y, S, row_h, C_ACCENT);
}

static void draw_games(Canvas *c, int y0, int y1)
{
    int row_h = line_h() + 2 * S, visible = (y1 - y0) / row_h, i;
    int pad = 10 * S;

    if (!ngames) {
        const char *a = "No games yet.";
        const char *b = "Add them to /etc/cyros/library.conf";
        const char *d = "as \"Name | command\".";
        int y = y0 + (y1 - y0) / 3;

        text(c, (c->w - text_w(a, S)) / 2, y, C_TEXT, a);
        text(c, (c->w - text_w(b, S)) / 2, y + line_h(), C_DIM, b);
        text(c, (c->w - text_w(d, S)) / 2, y + 2 * line_h(), C_DIM, d);
        return;
    }
    if (visible < 1)
        visible = 1;
    if (sel[tab] < scroll_top)
        scroll_top = sel[tab];
    if (sel[tab] >= scroll_top + visible)
        scroll_top = sel[tab] - visible + 1;

    for (i = scroll_top; i < ngames && i < scroll_top + visible; i++) {
        int y = y0 + (i - scroll_top) * row_h, ty = y + (row_h - FONT_H * S) / 2;
        char pt[32];

        row_bg(c, y, row_h, i == sel[tab]);
        format_playtime(&games[i], pt, sizeof(pt));
        text_fit(c, pad, ty, c->w - 2 * pad - text_w("0000h 00m", S), C_TEXT, games[i].name);
        text_right(c, c->w - pad, ty, games[i].secs > 0 ? C_DIM : C_ACCENT, pt);
    }
    if (scroll_top > 0)
        text_right(c, c->w - 2 * S, y0, C_DIM, "^");
    if (scroll_top + visible < ngames)
        text_right(c, c->w - 2 * S, y1 - FONT_H * S, C_DIM, "v");
}

static void draw_settings(Canvas *c, int y0)
{
    int row_h = line_h() + 4 * S, pad = 10 * S, i;
    int bar_w = 30 * S, bar_x = c->w - pad - bar_w - text_w(" 100%", S);

    for (i = 0; i < NSETTINGS; i++) {
        int y = y0 + i * row_h, ty = y + (row_h - FONT_H * S) / 2;
        int selected = i == sel[TAB_SETTINGS];
        char val[64];

        row_bg(c, y, row_h, selected);
        switch (i) {
        case SET_PROFILE:
            text(c, pad, ty, C_TEXT, "Profile");
            if (strcmp(st.mode, "manual"))
                snprintf(val, sizeof(val), "Auto (%s)", st.profile);
            else
                snprintf(val, sizeof(val), "%s", st.profile);
            if (selected) {
                char tmp[80];

                snprintf(tmp, sizeof(tmp), "< %s >", val);
                text_right(c, c->w - pad, ty, C_ACCENT, tmp);
            } else {
                text_right(c, c->w - pad, ty, C_TEXT, val);
            }
            break;
        case SET_BRIGHTNESS:
            text(c, pad, ty, C_TEXT, "Brightness");
            if (st.brightness < 0) {
                text_right(c, c->w - pad, ty, C_DIM, "no backlight");
            } else {
                snprintf(val, sizeof(val), "%d%%", st.brightness);
                bar(c, bar_x, ty + S, bar_w, FONT_H * S - 2 * S, st.brightness, C_ACCENT);
                text_right(c, c->w - pad, ty, C_TEXT, val);
            }
            break;
        case SET_VOLUME:
            text(c, pad, ty, C_TEXT, "Volume");
            if (st.volume < 0) {
                text_right(c, c->w - pad, ty, C_DIM, "no sound card");
            } else {
                if (st.muted)
                    snprintf(val, sizeof(val), "muted");
                else
                    snprintf(val, sizeof(val), "%d%%", st.volume);
                bar(c, bar_x, ty + S, bar_w, FONT_H * S - 2 * S, st.volume,
                    st.muted ? C_DIM : C_ACCENT);
                text_right(c, c->w - pad, ty, st.muted ? C_DIM : C_TEXT, val);
            }
            break;
        }
    }
}

static void draw_system(Canvas *c, int y0)
{
    char lines[10][2][96], cls[64], game[64];
    int n = 0, i, pad = 10 * S, label_w = text_w("Temperature  ", S);

#define LINE(label, ...)                                                    \
    do {                                                                    \
        snprintf(lines[n][0], sizeof(lines[n][0]), "%s", label);            \
        snprintf(lines[n][1], sizeof(lines[n][1]), __VA_ARGS__);            \
        n++;                                                                \
    } while (0)

    LINE("Profile", "%s (%s)", st.profile, st.mode);
    LINE("Applied", "%s", st.applied);
    LINE("Advice", "%s, %s", st.rec, st.reason);
    cls[0] = game[0] = 0;
    sscanf(st.cls, "%63s %63s", cls, game);
    if (!strcmp(cls, "gaming"))
        LINE("Workload", "gaming: %s", game);
    else
        LINE("Workload", "%s", cls);
    LINE("CPU", "%s%% now, %s%% forecast", st.cpu, st.pred);
    if (strcmp(st.temp, "none"))
        LINE("Temperature", "%s C", st.temp);
    else
        LINE("Temperature", "n/a");
    LINE("Battery", "%s", st.battery);
    if (st.mem_kb >= 0)
        LINE("Memory", "%ld MB free", st.mem_kb / 1024);
    LINE("Services", "%d of %d running", st.services_up, st.services_total);
    LINE("Version", "CyrOS %s", st.version);
#undef LINE

    for (i = 0; i < n; i++) {
        int y = y0 + i * line_h() + 2 * S;

        text(c, pad, y, C_DIM, lines[i][0]);
        text_fit(c, pad + label_w, y, c->w - 2 * pad - label_w,
                 i == 8 && st.services_up < st.services_total ? C_WARN : C_TEXT,
                 lines[i][1]);
    }
}

static void draw_power(Canvas *c, int y0)
{
    int row_h = line_h() + 4 * S, pad = 10 * S, i;

    for (i = 0; i < NPOWER; i++) {
        int y = y0 + i * row_h, ty = y + (row_h - FONT_H * S) / 2;

        row_bg(c, y, row_h, i == sel[TAB_POWER]);
        text(c, pad, ty, confirm == i ? C_WARN : C_TEXT, power_names[i]);
        if (confirm == i)
            text_right(c, c->w - pad, ty, C_WARN, "press A to confirm");
    }
}

static void draw(Canvas *c)
{
    int bar_h, tabs_y, y0, foot_h, y1;
    const char *hint;

    /* 320x240 is the design size; scale up by whole pixels. */
    S = c->w / 320 < c->h / 240 ? c->w / 320 : c->h / 240;
    if (S < 1)
        S = 1;
    bar_h = line_h() + 4 * S;
    tabs_y = bar_h + 5 * S;
    y0 = tabs_y + FONT_H * S + 10 * S;
    foot_h = line_h() + 4 * S;
    y1 = c->h - foot_h - 2 * S;

    fill(c, 0, 0, c->w, c->h, C_BG);
    draw_top(c, bar_h);
    draw_tabs(c, tabs_y);

    switch (tab) {
    case TAB_GAMES: draw_games(c, y0, y1); break;
    case TAB_SETTINGS: draw_settings(c, y0); break;
    case TAB_SYSTEM: draw_system(c, y0); break;
    case TAB_POWER: draw_power(c, y0); break;
    }

    fill(c, 0, c->h - foot_h, c->w, foot_h, C_PANEL);
    switch (tab) {
    case TAB_GAMES: hint = "A Play   L/R Tabs"; break;
    case TAB_SETTINGS: hint = "<> Change   A Toggle   B Back"; break;
    case TAB_POWER: hint = "A Select   B Back"; break;
    default: hint = "L/R Tabs   B Back"; break;
    }
    text(c, 6 * S, c->h - foot_h + (foot_h - FONT_H * S) / 2, C_DIM, hint);
    if (toast[0] && time(NULL) < toast_until)
        text_right(c, c->w - 6 * S, c->h - foot_h + (foot_h - FONT_H * S) / 2,
                   C_ACCENT, toast);
}

static int write_ppm(const Canvas *c, const char *path)
{
    FILE *f = fopen(path, "wb");
    int i;

    if (!f)
        return -1;
    fprintf(f, "P6\n%d %d\n255\n", c->w, c->h);
    for (i = 0; i < c->w * c->h; i++) {
        uint32_t p = c->px[i];
        unsigned char rgb[3] = {(unsigned char)(p >> 16), (unsigned char)(p >> 8),
                                (unsigned char)p};

        fwrite(rgb, 1, 3, f);
    }
    return fclose(f);
}

/* ------------------------------------------------------------------ */
/* main                                                                */
/* ------------------------------------------------------------------ */

static void on_signal(int sig)
{
    (void)sig;
    quit_requested = 1;
}

static const char *env_or(const char *name, const char *def)
{
    const char *v = getenv(name);

    return v && *v ? v : def;
}

static int key_action(const char *name)
{
    static const char *const names[] = {"none", "up", "down", "left", "right", "ok",
                                        "back", "next", "prev", "home", "settings"};
    unsigned i;

    for (i = 0; i < ARRAY_LEN(names); i++)
        if (!strcmp(name, names[i]))
            return (int)i;
    return -1;
}

static void launch_game(int idx)
{
    char *argv[] = {"cyros-launch", games[idx].name, NULL};

    if (dry_run) {
        run_argv(argv, 0);
        return;
    }
    screen_leave();
    input_close();
    printf("Starting %s...\n", games[idx].name);
    fflush(stdout);
    run_argv(argv, 0);
    screen_enter();
    input_open();
    load_games();
}

static int render_mode(const char *out, const char *size, const char *keys)
{
    Canvas c;
    int w = 640, h = 480;

    if (size && sscanf(size, "%dx%d", &w, &h) != 2) {
        fprintf(stderr, "cyros-ui: bad --size %s\n", size);
        return 1;
    }
    if (w < 64 || h < 48 || w > 8192 || h > 8192) {
        fprintf(stderr, "cyros-ui: size out of range\n");
        return 1;
    }
    dry_run = 1;
    c.w = w;
    c.h = h;
    c.px = calloc((size_t)w * h, sizeof(uint32_t));
    if (!c.px)
        return 1;
    load_games();
    load_status();
    if (tab == TAB_SETTINGS)
        load_volume();
    if (keys) {
        char *copy = strdup(keys), *k;

        for (k = strtok(copy, ","); k; k = strtok(NULL, ",")) {
            int a = key_action(k);

            if (a < 0) {
                fprintf(stderr, "cyros-ui: unknown key %s\n", k);
                return 1;
            }
            if (handle(a)) {
                printf("exit\n");
                break;
            }
            if (launch_index >= 0) {
                launch_game(launch_index);
                launch_index = -1;
            }
        }
        free(copy);
    }
    draw(&c);
    if (write_ppm(&c, out) < 0) {
        perror(out);
        return 1;
    }
    free(c.px);
    return 0;
}

int main(int argc, char **argv)
{
    const char *render = NULL, *size = NULL, *keys = NULL;
    struct sigaction sa;
    long dim_after, suspend_after;
    time_t last_input, last_status = 0, last_scan;
    int dimmed = 0, saved_brightness = -1, i;
    Canvas c;

    etc_dir = env_or("CYROS_ETC", "/etc/cyros");
    run_dir = env_or("CYROS_RUN", "/run/cyros");
    lib_dir = env_or("CYROS_LIB", "/var/lib/cyros");
    sys_dir = env_or("CYROS_SYS", "/sys");
    proc_dir = env_or("CYROS_PROC", "/proc");
    share_dir = env_or("CYROS_SHARE", "/usr/share/cyros");

    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--render") && i + 1 < argc)
            render = argv[++i];
        else if (!strcmp(argv[i], "--size") && i + 1 < argc)
            size = argv[++i];
        else if (!strcmp(argv[i], "--keys") && i + 1 < argc)
            keys = argv[++i];
        else if (!strcmp(argv[i], "--tab") && i + 1 < argc)
            tab = atoi(argv[++i]) % NTABS;
        else {
            fprintf(stderr, "Usage: cyros-ui [--render FILE.ppm [--size WxH] "
                            "[--tab N] [--keys k1,k2,...]]\n");
            return 1;
        }
    }
    if (render)
        return render_mode(render, size, keys);

    if (fb_open() < 0) {
        fprintf(stderr, "cyros-ui: no usable framebuffer\n");
        return 2;
    }
    c.w = (int)fb.v.xres;
    c.h = (int)fb.v.yres;
    c.px = calloc((size_t)c.w * c.h, sizeof(uint32_t));
    if (!c.px)
        return 1;

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);

    dim_after = conf_long("UI_DIM_SECONDS", 120);
    suspend_after = conf_long("UI_SUSPEND_SECONDS", 0);

    screen_enter();
    input_open();
    load_games();
    last_input = last_scan = time(NULL);

    while (!quit_requested) {
        struct pollfd pfd[MAX_DEV];
        time_t now = time(NULL);
        int rc;

        if (now - last_status >= 2) {
            load_status();
            load_games(); /* pick up library edits and new play time */
            if (sel[TAB_GAMES] >= ngames)
                sel[TAB_GAMES] = ngames ? ngames - 1 : 0;
            last_status = now;
        }
        draw(&c);
        fb_blit(&c);

        for (i = 0; i < ndev; i++) {
            pfd[i].fd = devs[i].fd;
            pfd[i].events = POLLIN;
        }
        rc = poll(pfd, (nfds_t)ndev, 1000);
        now = time(NULL);
        if (rc > 0) {
            for (i = 0; i < ndev; i++) {
                struct input_event ev[32];
                ssize_t len;

                if (!(pfd[i].revents & (POLLIN | POLLERR | POLLHUP)))
                    continue;
                while ((len = read(devs[i].fd, ev, sizeof(ev))) > 0) {
                    size_t k;

                    for (k = 0; k < (size_t)len / sizeof(ev[0]); k++) {
                        int a = A_NONE;

                        if (ev[k].type == EV_KEY)
                            a = map_key(ev[k].code, ev[k].value);
                        else if (ev[k].type == EV_ABS)
                            a = map_abs(&devs[i], ev[k].code, ev[k].value);
                        if (a == A_NONE)
                            continue;
                        last_input = now;
                        if (dimmed) { /* first input only wakes the screen */
                            char pct[16];

                            snprintf(pct, sizeof(pct), "%d", saved_brightness);
                            RUN("cyros-brightness", pct);
                            dimmed = 0;
                            continue;
                        }
                        if (handle(a))
                            quit_requested = 1;
                        if (launch_index >= 0) {
                            launch_game(launch_index);
                            launch_index = -1;
                            last_input = time(NULL);
                            goto next_frame; /* devices were reopened */
                        }
                    }
                }
                if (len < 0 && errno == ENODEV)
                    last_scan = 0; /* unplugged: rescan now */
            }
        }
        if (now - last_scan >= 3) {
            if (count_event_nodes() != ndev || last_scan == 0)
                input_open();
            last_scan = now;
        }
        if (dim_after > 0 && !dimmed && now - last_input >= dim_after &&
            st.brightness > 10) {
            saved_brightness = st.brightness;
            RUN("cyros-brightness", "10");
            dimmed = 1;
        }
        if (suspend_after > 0 && now - last_input >= suspend_after) {
            RUN("cyros-power", "suspend");
            last_input = time(NULL);
        }
next_frame:;
    }

    screen_leave();
    input_close();
    return 0;
}
