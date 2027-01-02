/*
 * plaidbox-statusbar v2.3.0 — Tesla INFOZ Top Status Bar Capsules & Quick Switch Control Center
 *
 * Pure C11 + Xlib (-lX11 -lm -ldl) + Linux evdev (/dev/input/touch).
 * Dynamically loads stock INFOZ:
 *   - libcairo.so.2 (Universal Sans + Noto Sans CJK SC anti-aliased vector typography, RGB24)
 *   - libXcomposite.so.1 (reads QtCar's unobstructed offscreen window pixmap for real-time
 *     native status-bar icon/banner collision avoidance & pixel-exact translucent blending)
 * Supports:
 *   - Unified Top-Bar Quick Switch Control Center (/run/appstore/switches/<app>.json)
 *   - Multiple independent StatusBar Capsules (/run/appstore/statusbar/<app>.json)
 *   - Built-in 16-Hex Touch Keypad for ZeroTier Network ID & generic StatusBar style switcher
 * Strictly avoids C23 GLIBC_2.38 redirects (no sscanf/strtol/strtoul) for GLIBC <= 2.34 compat.
 */

#define _GNU_SOURCE
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <ctype.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef APPSTORE_VERSION
#define APPSTORE_VERSION "2.10.2"
#endif

#define LIFECYCLE_TRANSITION_FILE "/run/appstore/lifecycle.transition"

#define STATUS_DIR     "/run/appstore/statusbar"
#define SWITCH_DIR     "/run/appstore/switches"
#define OBSTACLE_SIM   "/run/appstore/statusbar/.obstacle_sim.json"
#define UI_PREFS_FILE  "/run/appstore/ui_prefs.json"
#define UI_THEME_OUT   "/run/appstore/ui_theme.json"
#define CTL_SCRIPT     "/opt/games/usr/appstore/bin/appstore-ctl.sh"
#define TOUCH_DEV      "/dev/input/touch"

#define PILL_DEFAULT_X 1088
#define PILL_Y         9
#define PILL_H         34
#define PILL_MAX_W     680

#define SCAN_X0        750
#define SCAN_X1        1780
#define SCAN_W         (SCAN_X1 - SCAN_X0)
#define SCAN_Y0        6
#define SCAN_H         40
#define SAFE_MARGIN    18

#define POP_W_ITEM     376
#define POP_H_STATUS   228
#define POP_H_KEYPAD   368
#define POP_W_SWITCHES 412
#define POP_Y          54

#define MAX_ITEMS      4
#define MAX_SWITCHES   10
#define MAX_SEGS       6

#define SEG_CONTROL_CENTER 0
#define SEG_STATUS_ITEM    1

#define POP_MODE_ITEM_STATUS 0
#define POP_MODE_ITEM_KEYPAD 1
#define POP_MODE_SWITCHES    2

/* ---------- Dynamic Cairo ABI ---------- */
typedef struct _cairo_surface cairo_surface_t;
typedef struct _cairo cairo_t;
typedef struct {
    double x_bearing, y_bearing, width, height, x_advance, y_advance;
} my_cairo_text_extents_t;

enum { MY_CAIRO_FORMAT_RGB24 = 1 };
enum { MY_CAIRO_SLANT_NORMAL = 0, MY_CAIRO_WEIGHT_NORMAL = 0, MY_CAIRO_WEIGHT_BOLD = 1 };

typedef struct {
    int ready;
    void *handle;
    cairo_surface_t *(*image_surface_create_for_data)(unsigned char *, int, int, int, int);
    void (*surface_flush)(cairo_surface_t *);
    void (*surface_destroy)(cairo_surface_t *);
    cairo_t *(*create)(cairo_surface_t *);
    void (*destroy)(cairo_t *);
    void (*select_font_face)(cairo_t *, const char *, int, int);
    void (*set_font_size)(cairo_t *, double);
    void (*set_source_rgba)(cairo_t *, double, double, double, double);
    void (*move_to)(cairo_t *, double, double);
    void (*show_text)(cairo_t *, const char *);
    void (*text_extents)(cairo_t *, const char *, my_cairo_text_extents_t *);
    cairo_surface_t *measure_surf;
    cairo_t *measure_cr;
    uint32_t measure_buf[16];
} CairoAPI;

static CairoAPI g_cairo;

static void init_cairo_api(void) {
    memset(&g_cairo, 0, sizeof(g_cairo));
    const char *libs[] = { "libcairo.so.2", "/usr/lib/libcairo.so.2", "/usr/lib/x86_64-linux-gnu/libcairo.so.2" };
    for (int i = 0; i < 3 && !g_cairo.handle; i++) g_cairo.handle = dlopen(libs[i], RTLD_LAZY | RTLD_LOCAL);
    if (!g_cairo.handle) return;

    *(void **)(&g_cairo.image_surface_create_for_data) = dlsym(g_cairo.handle, "cairo_image_surface_create_for_data");
    *(void **)(&g_cairo.surface_flush)                 = dlsym(g_cairo.handle, "cairo_surface_flush");
    *(void **)(&g_cairo.surface_destroy)               = dlsym(g_cairo.handle, "cairo_surface_destroy");
    *(void **)(&g_cairo.create)                        = dlsym(g_cairo.handle, "cairo_create");
    *(void **)(&g_cairo.destroy)                       = dlsym(g_cairo.handle, "cairo_destroy");
    *(void **)(&g_cairo.select_font_face)              = dlsym(g_cairo.handle, "cairo_select_font_face");
    *(void **)(&g_cairo.set_font_size)                 = dlsym(g_cairo.handle, "cairo_set_font_size");
    *(void **)(&g_cairo.set_source_rgba)               = dlsym(g_cairo.handle, "cairo_set_source_rgba");
    *(void **)(&g_cairo.move_to)                       = dlsym(g_cairo.handle, "cairo_move_to");
    *(void **)(&g_cairo.show_text)                     = dlsym(g_cairo.handle, "cairo_show_text");
    *(void **)(&g_cairo.text_extents)                  = dlsym(g_cairo.handle, "cairo_text_extents");

    if (g_cairo.image_surface_create_for_data && g_cairo.surface_flush && g_cairo.surface_destroy &&
        g_cairo.create && g_cairo.destroy && g_cairo.select_font_face && g_cairo.set_font_size &&
        g_cairo.set_source_rgba && g_cairo.move_to && g_cairo.show_text && g_cairo.text_extents) {
        g_cairo.measure_surf = g_cairo.image_surface_create_for_data(
            (unsigned char *)g_cairo.measure_buf, MY_CAIRO_FORMAT_RGB24, 4, 4, 16);
        if (g_cairo.measure_surf) {
            g_cairo.measure_cr = g_cairo.create(g_cairo.measure_surf);
            if (g_cairo.measure_cr) g_cairo.ready = 1;
        }
    }
}

/* ---------- Dynamic XComposite ABI ---------- */
typedef struct {
    int ready;
    void *handle;
    Bool (*query_ext)(Display *, int *, int *);
    Pixmap (*name_window_pixmap)(Display *, Window);
} XCompAPI;

static XCompAPI g_xcomp;

static void init_xcomp_api(Display *dpy) {
    memset(&g_xcomp, 0, sizeof(g_xcomp));
    const char *libs[] = { "libXcomposite.so.1", "/usr/lib/libXcomposite.so.1", "/usr/lib/x86_64-linux-gnu/libXcomposite.so.1" };
    for (int i = 0; i < 3 && !g_xcomp.handle; i++) g_xcomp.handle = dlopen(libs[i], RTLD_LAZY | RTLD_LOCAL);
    if (!g_xcomp.handle) return;
    *(void **)(&g_xcomp.query_ext)          = dlsym(g_xcomp.handle, "XCompositeQueryExtension");
    *(void **)(&g_xcomp.name_window_pixmap) = dlsym(g_xcomp.handle, "XCompositeNameWindowPixmap");
    if (g_xcomp.query_ext && g_xcomp.name_window_pixmap) {
        int evb = 0, errb = 0;
        if (g_xcomp.query_ext(dpy, &evb, &errb)) g_xcomp.ready = 1;
    }
}

/* ---------- Data Models ---------- */
typedef struct {
    char app_id[64];
    char label[48];
    char detail[64];
    char title[96];
    char subtitle[96];
    char nwid[24];
    char dot[24];
    char theme[24];
    char display_mode[24];
    char anchor[24];
    char bg_color[16];
    char text_color[16];
    char border_color[16];
    int radius;
    int show_dot;
    int online;
    int hidden;
} StatusItem;

typedef struct {
    char theme_mode[16]; /* "auto" | "day" | "night" */
    char language[16];   /* "auto" | "zh-CN" | "en" | BCP-47 */
    char resolved_language[16];
    int is_en;
    int privacy_hide_all;
    char hidden_ids[16][64];
    int hidden_cnt;
} UiPrefs;

static int g_lang_en = 0;
#define SBT(zh, en) (g_lang_en ? (en) : (zh))

typedef struct {
    char app_id[64];
    char title[96];
    char subtitle[128];
    int enabled;
} SwitchItem;

typedef struct {
    int kind;     /* SEG_CONTROL_CENTER or SEG_STATUS_ITEM */
    int item_idx; /* index into items[] when kind == SEG_STATUS_ITEM */
    int x0;
    int x1;
} PillSegment;

static volatile sig_atomic_t g_running = 1;
static int g_xerr_seen = 0;

static void mark_lifecycle_transition(void) {
    int fd = open(LIFECYCLE_TRANSITION_FILE, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd >= 0) close(fd);
}

static void handle_sig(int s) {
    int saved_errno = errno;
    (void)s;
    mark_lifecycle_transition();
    g_running = 0;
    errno = saved_errno;
}
static int x_err_handler(Display *d, XErrorEvent *ev) { (void)d; (void)ev; g_xerr_seen = 1; return 0; }

static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

/* ---------- Safe Manual Parsers (zero sscanf/strtol/strtoul) ---------- */
static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

static int parse_hex_rgb(const char *s, uint32_t *out) {
    if (!s || !out) return 0;
    if (*s == '#') s++;
    uint32_t v = 0;
    for (int i = 0; i < 6; i++) {
        int h = hex_nibble(s[i]);
        if (h < 0) return 0;
        v = (v << 4) | (uint32_t)h;
    }
    if (s[6] != '\0') return 0;
    *out = v;
    return 1;
}

static int parse_int_manual(const char *s, int defv) {
    if (!s) return defv;
    while (*s == ' ' || *s == '\t' || *s == '\n' || *s == '\r') s++;
    int neg = 0;
    if (*s == '-') { neg = 1; s++; }
    else if (*s == '+') s++;
    if (*s < '0' || *s > '9') return defv;
    int val = 0;
    while (*s >= '0' && *s <= '9') {
        if (val < 10000000) val = val * 10 + (*s - '0');
        s++;
    }
    return neg ? -val : val;
}

static int read_sysfs_int(const char *path, int *out_val) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    char buf[64];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = '\0';
    int v = parse_int_manual(buf, -999999);
    if (v == -999999) return 0;
    *out_val = v;
    return 1;
}

/* Atom MCU2 fallback: /sys/class/backlight is empty and dpms never flips,
 * so when no usable backlight node exists, read CD_displayState via
 * `ldvs CenterDisplay` (0 = display off, >0 = on), throttled to one
 * ldvs call per 3 seconds. Missing/unparsable/failed ldvs fails open. */
static int cd_parse_display_state(const char *out, int *sleeping) {
    const char *p = strstr(out, "CD_displayState");
    if (!p) return 0;
    p += 15;
    const char *nl = strchr(p, '\n');
    const char *eq = strchr(p, '=');
    if (eq && (!nl || eq < nl)) {
        p = eq + 1;
    } else {
        const char *last_comma = NULL;
        for (const char *q = p; *q && q != nl; q++) {
            if (*q == ',') last_comma = q;
        }
        if (last_comma) p = last_comma + 1;
    }
    while (*p && p != nl && !(*p >= '0' && *p <= '9') &&
           !(*p == '-' && p[1] >= '0' && p[1] <= '9')) p++;
    if (!*p || p == nl) return 0;
    int v = parse_int_manual(p, -999999);
    if (v == -999999) return 0;
    *sleeping = (v == 0);
    return 1;
}

static int cd_display_sleeping(void) {
    static uint64_t last_ms = 0;
    static int last_sleeping = 0;
    uint64_t now = now_ms();
    if (last_ms && now >= last_ms && now - last_ms < 3000ULL) return last_sleeping;
    last_ms = now;
    last_sleeping = 0;
    const char *bin = getenv("PLAIDBOX_LDVS_BIN");
    if (!bin || !*bin) bin = "/usr/local/bin/ldvs";
    if (access(bin, X_OK) != 0) return 0;
    int fds[2];
    if (pipe(fds) != 0) return 0;
    pid_t pid = fork();
    if (pid < 0) { close(fds[0]); close(fds[1]); return 0; }
    if (pid == 0) {
        dup2(fds[1], STDOUT_FILENO);
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) dup2(devnull, STDERR_FILENO);
        close(fds[0]);
        close(fds[1]);
        execl(bin, bin, "CenterDisplay", (char *)NULL);
        _exit(127);
    }
    close(fds[1]);
    static char buf[65536];
    size_t used = 0;
    int found = 0, sleeping = 0, stop_child = 0;
    uint64_t deadline = now_ms() + 2000ULL;
    while (used + 1 < sizeof(buf)) {
        uint64_t t = now_ms();
        if (t >= deadline) { stop_child = 1; break; }
        struct pollfd pfd;
        pfd.fd = fds[0];
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, (int)(deadline - t));
        if (pr < 0) { if (errno == EINTR) continue; break; }
        if (pr == 0) { stop_child = 1; break; }
        ssize_t n = read(fds[0], buf + used, sizeof(buf) - 1 - used);
        if (n < 0) { if (errno == EINTR) continue; break; }
        if (n == 0) break;
        used += (size_t)n;
        buf[used] = '\0';
        if (cd_parse_display_state(buf, &sleeping)) { found = 1; stop_child = 1; break; }
    }
    if (used + 1 >= sizeof(buf)) stop_child = 1;
    close(fds[0]);
    if (stop_child) kill(pid, SIGKILL);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    buf[used] = '\0';
    if (!found && !stop_child && WIFEXITED(status) && WEXITSTATUS(status) == 0) {
        found = cd_parse_display_state(buf, &sleeping);
    }
    if (found) last_sleeping = sleeping;
    return last_sleeping;
}

/* Fail-open display-off / loadshed detector.
 * Returns 1 when runsvdir is in loadshed/lowpower/sentry, when >=1 backlight
 * panel exists and ALL are off, or (Atom, no backlight node) when
 * CD_displayState is 0. Missing/unparsable signals fail open (0 = awake)
 * so the UI can never get stuck asleep. */
static int is_vehicle_display_sleeping(void) {
    const char *rdir = getenv("PLAIDBOX_RUNSVDIR_DIR");
    if (!rdir || !*rdir) rdir = "/run/runit/runsvdir";
    char lpath[320], lbuf[320];
    snprintf(lpath, sizeof(lpath), "%s/current", rdir);
    ssize_t ln = readlink(lpath, lbuf, sizeof(lbuf) - 1);
    if (ln > 0) {
        lbuf[ln] = '\0';
        while (ln > 1 && lbuf[ln - 1] == '/') lbuf[--ln] = '\0';
        const char *base = strrchr(lbuf, '/');
        base = base ? base + 1 : lbuf;
        if (strcmp(base, "loadshed") == 0 ||
            strcmp(base, "lowpower") == 0 ||
            strcmp(base, "sentry") == 0) {
            return 1;
        }
    }

    const char *bdir = getenv("PLAIDBOX_BACKLIGHT_DIR");
    if (!bdir || !*bdir) bdir = "/sys/class/backlight";
    DIR *d = opendir(bdir);
    if (!d) return cd_display_sleeping();
    int found_bl = 0, any_on = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        char p_pwr[512], p_act[512], p_bri[512];
        snprintf(p_pwr, sizeof(p_pwr), "%s/%.128s/bl_power", bdir, ent->d_name);
        snprintf(p_act, sizeof(p_act), "%s/%.128s/actual_brightness", bdir, ent->d_name);
        snprintf(p_bri, sizeof(p_bri), "%s/%.128s/brightness", bdir, ent->d_name);

        int bl_pwr = 0, bri = -1;
        int has_pwr = read_sysfs_int(p_pwr, &bl_pwr);
        int has_bri = read_sysfs_int(p_act, &bri);
        if (!has_bri) has_bri = read_sysfs_int(p_bri, &bri);
        if (!has_pwr && !has_bri) {
            /* Non-backlight subdir or unreadable sysfs: fail-open */
            continue;
        }
        found_bl++;
        if (!has_bri) {
            if (bl_pwr == 0) any_on = 1;
        } else if (bl_pwr == 0 && bri > 0) {
            any_on = 1;
        }
    }
    closedir(d);
    if (found_bl > 0 && !any_on) return 1;
    if (found_bl == 0) return cd_display_sleeping();
    return 0;
}

static uint64_t fnv1a_bytes(uint64_t h, const void *data, size_t len) {
    const unsigned char *p = (const unsigned char *)data;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static uint64_t fnv1a_str(uint64_t h, const char *s) {
    if (!s) s = "";
    h = fnv1a_bytes(h, s, strlen(s));
    unsigned char sep = 0x1F;
    return fnv1a_bytes(h, &sep, 1);
}

static uint64_t fnv1a_i32(uint64_t h, int v) {
    return fnv1a_bytes(h, &v, sizeof(v));
}

static int extract_json_str(const char *json, const char *key, char *out, size_t cap) {
    if (!json || !key || cap == 0) return 0;
    out[0] = '\0';
    char needle[64];
    snprintf(needle, sizeof(needle), "\"%s\"", key);
    const char *p = strstr(json, needle);
    if (!p) return 0;
    p = strchr(p + strlen(needle), ':');
    if (!p) return 0;
    p++;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (*p != '"') return 0;
    p++;
    size_t i = 0;
    while (*p && *p != '"' && i + 1 < cap) {
        if (*p == '\\' && p[1]) p++;
        out[i++] = *p++;
    }
    out[i] = '\0';
    return i > 0;
}

static int extract_json_bool(const char *json, const char *key, int defv) {
    if (!json || !key) return defv;
    char needle[64];
    snprintf(needle, sizeof(needle), "\"%s\"", key);
    const char *p = strstr(json, needle);
    if (!p) return defv;
    p = strchr(p + strlen(needle), ':');
    if (!p) return defv;
    p++;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (strncmp(p, "true", 4) == 0) return 1;
    if (strncmp(p, "false", 5) == 0) return 0;
    return defv;
}

static int extract_json_int(const char *json, const char *key, int defv) {
    if (!json || !key) return defv;
    char needle[64];
    snprintf(needle, sizeof(needle), "\"%s\"", key);
    const char *p = strstr(json, needle);
    if (!p) return defv;
    p = strchr(p + strlen(needle), ':');
    if (!p) return defv;
    p++;
    return parse_int_manual(p, defv);
}

static void extract_16hex_fallback(const char *src, char *out, size_t cap) {
    if (!src || !out || cap < 17) return;
    out[0] = '\0';
    for (size_t i = 0; src[i]; i++) {
        int ok = 1;
        for (int k = 0; k < 16; k++) {
            if (!src[i + k] || hex_nibble(src[i + k]) < 0) { ok = 0; break; }
        }
        if (ok) {
            for (int k = 0; k < 16; k++) out[k] = (char)tolower((unsigned char)src[i + k]);
            out[16] = '\0';
            return;
        }
    }
}

static void spawn_ctl(const char *subcmd, const char *app_id, const char *action) {
    if (!subcmd || !*subcmd) return;
    pid_t pid = fork();
    if (pid == 0) {
        if (fork() == 0) {
            setsid();
            int dn = open("/dev/null", O_RDWR);
            if (dn >= 0) {
                dup2(dn, STDIN_FILENO);
                if (dn > 2) close(dn);
            }
            int lf = open("/var/log/appstore-statusbar.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
            if (lf >= 0) {
                dup2(lf, STDOUT_FILENO);
                dup2(lf, STDERR_FILENO);
                if (lf > 2) close(lf);
            }
            signal(SIGCHLD, SIG_DFL);
            signal(SIGPIPE, SIG_DFL);
            signal(SIGTERM, SIG_DFL);
            signal(SIGINT, SIG_DFL);
            {
                int ofd = open("/proc/self/oom_score_adj", O_WRONLY | O_CLOEXEC);
                if (ofd >= 0) { ssize_t _w = write(ofd, "0\n", 2); (void)_w; close(ofd); }
            }
            char *argv[6];
            int ai = 0;
            argv[ai++] = "bash";
            argv[ai++] = CTL_SCRIPT;
            argv[ai++] = (char *)subcmd;
            if (app_id && *app_id) argv[ai++] = (char *)app_id;
            if (action && *action) argv[ai++] = (char *)action;
            argv[ai] = NULL;
            char env_bl[320], env_rsv[320];
            char *envp[8];
            int ei = 0;
            envp[ei++] = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
            envp[ei++] = "HOME=/root";
            const char *eb = getenv("PLAIDBOX_BACKLIGHT_DIR");
            if (eb && *eb) {
                snprintf(env_bl, sizeof(env_bl), "PLAIDBOX_BACKLIGHT_DIR=%.280s", eb);
                envp[ei++] = env_bl;
            }
            const char *er = getenv("PLAIDBOX_RUNSVDIR_DIR");
            if (er && *er) {
                snprintf(env_rsv, sizeof(env_rsv), "PLAIDBOX_RUNSVDIR_DIR=%.280s", er);
                envp[ei++] = env_rsv;
            }
            envp[ei] = NULL;
            execve("/bin/bash", argv, envp);
            _exit(127);
        }
        _exit(0);
    } else if (pid > 0) {
        waitpid(pid, NULL, 0);
    }
}

/* ---------- Fallback 5x7 Bitmap Font ---------- */
static const uint8_t FONT5X7[][7] = {
    {0x00,0x00,0x00,0x00,0x00,0x00,0x00},{0x04,0x04,0x04,0x04,0x04,0x00,0x04},
    {0x0A,0x0A,0x00,0x00,0x00,0x00,0x00},{0x0A,0x1F,0x0A,0x0A,0x1F,0x0A,0x00},
    {0x04,0x0F,0x14,0x0E,0x05,0x1E,0x04},{0x18,0x19,0x02,0x04,0x08,0x13,0x03},
    {0x0C,0x12,0x14,0x08,0x15,0x12,0x0D},{0x04,0x04,0x00,0x00,0x00,0x00,0x00},
    {0x02,0x04,0x08,0x08,0x08,0x04,0x02},{0x08,0x04,0x02,0x02,0x02,0x04,0x08},
    {0x00,0x0A,0x04,0x1F,0x04,0x0A,0x00},{0x00,0x04,0x04,0x1F,0x04,0x04,0x00},
    {0x00,0x00,0x00,0x00,0x00,0x06,0x04},{0x00,0x00,0x00,0x1F,0x00,0x00,0x00},
    {0x00,0x00,0x00,0x00,0x00,0x06,0x06},{0x01,0x02,0x02,0x04,0x08,0x08,0x10},
    {0x0E,0x11,0x13,0x15,0x19,0x11,0x0E},{0x04,0x0C,0x04,0x04,0x04,0x04,0x0E},
    {0x0E,0x11,0x01,0x02,0x04,0x08,0x1F},{0x0E,0x11,0x01,0x06,0x01,0x11,0x0E},
    {0x02,0x06,0x0A,0x12,0x1F,0x02,0x02},{0x1F,0x10,0x1E,0x01,0x01,0x11,0x0E},
    {0x06,0x08,0x10,0x1E,0x11,0x11,0x0E},{0x1F,0x01,0x02,0x04,0x08,0x08,0x08},
    {0x0E,0x11,0x11,0x0E,0x11,0x11,0x0E},{0x0E,0x11,0x11,0x0F,0x01,0x02,0x0C},
    {0x00,0x06,0x06,0x00,0x06,0x06,0x00},{0x00,0x06,0x06,0x00,0x06,0x04,0x08},
    {0x02,0x04,0x08,0x10,0x08,0x04,0x02},{0x00,0x00,0x1F,0x00,0x1F,0x00,0x00},
    {0x08,0x04,0x02,0x01,0x02,0x04,0x08},{0x0E,0x11,0x01,0x02,0x04,0x00,0x04},
    {0x0E,0x11,0x17,0x15,0x17,0x10,0x0E},{0x0E,0x11,0x11,0x1F,0x11,0x11,0x11},
    {0x1E,0x11,0x11,0x1E,0x11,0x11,0x1E},{0x0E,0x11,0x10,0x10,0x10,0x11,0x0E},
    {0x1E,0x11,0x11,0x11,0x11,0x11,0x1E},{0x1F,0x10,0x10,0x1E,0x10,0x10,0x1F},
    {0x1F,0x10,0x10,0x1E,0x10,0x10,0x10},{0x0E,0x11,0x10,0x17,0x11,0x11,0x0F},
    {0x11,0x11,0x11,0x1F,0x11,0x11,0x11},{0x0E,0x04,0x04,0x04,0x04,0x04,0x0E},
    {0x07,0x02,0x02,0x02,0x02,0x12,0x0C},{0x11,0x12,0x14,0x18,0x14,0x12,0x11},
    {0x10,0x10,0x10,0x10,0x10,0x10,0x1F},{0x11,0x1B,0x15,0x15,0x11,0x11,0x11},
    {0x11,0x19,0x15,0x13,0x11,0x11,0x11},{0x0E,0x11,0x11,0x11,0x11,0x11,0x0E},
    {0x1E,0x11,0x11,0x1E,0x10,0x10,0x10},{0x0E,0x11,0x11,0x11,0x15,0x12,0x0D},
    {0x1E,0x11,0x11,0x1E,0x14,0x12,0x11},{0x0F,0x10,0x10,0x0E,0x01,0x01,0x1E},
    {0x1F,0x04,0x04,0x04,0x04,0x04,0x04},{0x11,0x11,0x11,0x11,0x11,0x11,0x0E},
    {0x11,0x11,0x11,0x11,0x11,0x0A,0x04},{0x11,0x11,0x11,0x15,0x15,0x1B,0x11},
    {0x11,0x11,0x0A,0x04,0x0A,0x11,0x11},{0x11,0x11,0x0A,0x04,0x04,0x04,0x04},
    {0x1F,0x01,0x02,0x04,0x08,0x10,0x1F},{0x0E,0x08,0x08,0x08,0x08,0x08,0x0E},
    {0x10,0x08,0x08,0x04,0x02,0x02,0x01},{0x0E,0x02,0x02,0x02,0x02,0x02,0x0E},
    {0x04,0x0A,0x11,0x00,0x00,0x00,0x00},{0x00,0x00,0x00,0x00,0x00,0x00,0x1F},
};

/* ---------- Pixel Drawing Primitives ---------- */
static inline uint32_t make_rgb(int r, int g, int b) {
    if (r < 0) r = 0; else if (r > 255) r = 255;
    if (g < 0) g = 0; else if (g > 255) g = 255;
    if (b < 0) b = 0; else if (b > 255) b = 255;
    return ((uint32_t)r << 16) | ((uint32_t)g << 8) | (uint32_t)b;
}

static inline uint32_t blend_rgb(uint32_t bg, uint32_t fg, float a) {
    if (a <= 0.0f) return bg;
    if (a >= 1.0f) return fg;
    int br = (bg >> 16) & 0xFF, bgc = (bg >> 8) & 0xFF, bb = bg & 0xFF;
    int fr = (fg >> 16) & 0xFF, fgc = (fg >> 8) & 0xFF, fb = fg & 0xFF;
    return make_rgb((int)(br + (fr - br) * a + 0.5f),
                    (int)(bgc + (fgc - bgc) * a + 0.5f),
                    (int)(bb + (fb - bb) * a + 0.5f));
}

static float sdf_round_rect(float px, float py, float x0, float y0, float w, float h, float rad) {
    if (rad > w * 0.5f) rad = w * 0.5f;
    if (rad > h * 0.5f) rad = h * 0.5f;
    float cx = x0 + w * 0.5f, cy = y0 + h * 0.5f;
    float hx = w * 0.5f - rad, hy = h * 0.5f - rad;
    float dx = fabsf(px - cx) - hx, dy = fabsf(py - cy) - hy;
    float ox = dx > 0.0f ? dx : 0.0f, oy = dy > 0.0f ? dy : 0.0f;
    float inside = (dx > dy ? dx : dy);
    if (inside > 0.0f) inside = 0.0f;
    return sqrtf(ox * ox + oy * oy) + inside - rad;
}

static void draw_round_rect(uint32_t *fb, int W, int H, int x0, int y0, int w, int h,
                            float rad, uint32_t fill_c, float fill_a,
                            uint32_t border_c, float border_a, float border_w) {
    int xmin = x0 - 2; if (xmin < 0) xmin = 0;
    int ymin = y0 - 2; if (ymin < 0) ymin = 0;
    int xmax = x0 + w + 2; if (xmax > W) xmax = W;
    int ymax = y0 + h + 2; if (ymax > H) ymax = H;
    for (int y = ymin; y < ymax; y++) {
        for (int x = xmin; x < xmax; x++) {
            float d = sdf_round_rect((float)x + 0.5f, (float)y + 0.5f,
                                     (float)x0, (float)y0, (float)w, (float)h, rad);
            if (d < 1.0f) {
                float cov = d <= -0.5f ? 1.0f : (0.5f - d);
                if (cov < 0.0f) cov = 0.0f;
                if (cov > 1.0f) cov = 1.0f;
                uint32_t cur = fb[y * W + x];
                if (fill_a > 0.0f) cur = blend_rgb(cur, fill_c, fill_a * cov);
                if (border_w > 0.0f && border_a > 0.0f && d > -border_w - 0.8f) {
                    float in_b = d + border_w;
                    float bcov = in_b <= 0.0f ? (1.0f + in_b) : (0.5f - d);
                    if (in_b > 0.0f && d <= -0.5f) bcov = 1.0f;
                    if (bcov < 0.0f) bcov = 0.0f;
                    if (bcov > 1.0f) bcov = 1.0f;
                    cur = blend_rgb(cur, border_c, border_a * bcov);
                }
                fb[y * W + x] = cur;
            }
        }
    }
}

static void draw_circle(uint32_t *fb, int W, int H, float cx, float cy, float r, uint32_t c, float alpha) {
    int xmin = (int)(cx - r - 2); if (xmin < 0) xmin = 0;
    int ymin = (int)(cy - r - 2); if (ymin < 0) ymin = 0;
    int xmax = (int)(cx + r + 3); if (xmax > W) xmax = W;
    int ymax = (int)(cy + r + 3); if (ymax > H) ymax = H;
    for (int y = ymin; y < ymax; y++) {
        for (int x = xmin; x < xmax; x++) {
            float dx = (float)x + 0.5f - cx, dy = (float)y + 0.5f - cy;
            float d = sqrtf(dx * dx + dy * dy) - r;
            if (d < 1.0f) {
                float cov = d <= -0.5f ? 1.0f : (0.5f - d);
                if (cov < 0.0f) cov = 0.0f;
                if (cov > 1.0f) cov = 1.0f;
                fb[y * W + x] = blend_rgb(fb[y * W + x], c, alpha * cov);
            }
        }
    }
}

/* Crisp vector 2-slider Control Center icon (16x14 area centered around cx, cy) */
static void draw_sliders_icon(uint32_t *fb, int W, int H, int x, int cy, uint32_t col, uint32_t acc) {
    draw_round_rect(fb, W, H, x,     cy - 5, 14, 3, 1.5f, col, 0.45f, 0, 0.0f, 0.0f);
    draw_circle(fb, W, H, (float)(x + 11), (float)(cy - 3.5f), 3.1f, acc, 1.0f);
    draw_round_rect(fb, W, H, x,     cy + 2, 14, 3, 1.5f, col, 0.45f, 0, 0.0f, 0.0f);
    draw_circle(fb, W, H, (float)(x + 3.5f), (float)(cy + 3.5f), 3.1f, col, 0.92f);
}

/* ---------- Vector Text Rendering ---------- */
static int has_non_ascii(const char *s) {
    if (!s) return 0;
    for (; *s; s++) if ((unsigned char)*s >= 0x80) return 1;
    return 0;
}

static const char *pick_font_family(const char *s, int mono) {
    if (has_non_ascii(s)) return "Noto Sans CJK SC";
    if (mono) return "Universal Sans Mono Numerals";
    return "Universal Sans";
}

static void draw_bitmap_fallback(uint32_t *fb, int W, int H, int x, int y_top, const char *s, int scale, uint32_t col) {
    int cx = x;
    for (size_t i = 0; s[i]; i++) {
        unsigned char ch = (unsigned char)s[i];
        if (ch >= 0x80) continue;
        if (ch >= 'a' && ch <= 'z') ch = (unsigned char)(ch - 'a' + 'A');
        if (ch < 32 || ch > 95) ch = ' ';
        const uint8_t *glyph = FONT5X7[ch - 32];
        for (int row = 0; row < 7; row++) {
            uint8_t bits = glyph[row];
            for (int col_i = 0; col_i < 5; col_i++) {
                if (bits & (1u << (4 - col_i))) {
                    for (int sy = 0; sy < scale; sy++) {
                        int py = y_top + row * scale + sy;
                        if (py < 0 || py >= H) continue;
                        for (int sx = 0; sx < scale; sx++) {
                            int px = cx + col_i * scale + sx;
                            if (px >= 0 && px < W) fb[py * W + px] = col;
                        }
                    }
                }
            }
        }
        cx += (5 * scale) + scale;
    }
}

static int measure_utf8_px(const char *s, double px_size, int bold, int mono) {
    if (!s || !*s) return 0;
    if (g_cairo.ready && g_cairo.measure_cr) {
        const char *fam = pick_font_family(s, mono);
        g_cairo.select_font_face(g_cairo.measure_cr, fam, MY_CAIRO_SLANT_NORMAL,
                                 bold ? MY_CAIRO_WEIGHT_BOLD : MY_CAIRO_WEIGHT_NORMAL);
        g_cairo.set_font_size(g_cairo.measure_cr, px_size);
        my_cairo_text_extents_t ext;
        memset(&ext, 0, sizeof(ext));
        g_cairo.text_extents(g_cairo.measure_cr, s, &ext);
        int w = (int)(ext.x_advance + 0.99);
        return w > 0 ? w : 0;
    }
    int sc = px_size >= 14.0 ? 2 : 1;
    return (int)strlen(s) * (6 * sc) - sc;
}

static void clamp_utf8_to_width(const char *src, double px_size, int bold, int mono, int max_w,
                                char *out, size_t cap) {
    if (!src || !out || cap == 0) return;
    snprintf(out, cap, "%s", src);
    if (max_w <= 0) { out[0] = '\0'; return; }
    if (measure_utf8_px(out, px_size, bold, mono) <= max_w) return;

    size_t len = strlen(out);
    while (len > 0) {
        len--;
        while (len > 0 && ((unsigned char)out[len] & 0xC0) == 0x80) len--;
        char cand[256];
        size_t copy_l = len < sizeof(cand) - 4 ? len : sizeof(cand) - 4;
        memcpy(cand, src, copy_l);
        cand[copy_l] = '.'; cand[copy_l + 1] = '.'; cand[copy_l + 2] = '.'; cand[copy_l + 3] = '\0';
        if (measure_utf8_px(cand, px_size, bold, mono) <= max_w || len == 0) {
            snprintf(out, cap, "%s", cand);
            return;
        }
    }
}

static void draw_utf8_text(uint32_t *fb, int W, int H, int x, int y_center, const char *s,
                           double px_size, int bold, int mono, uint32_t col, int max_w, int align) {
    if (!s || !*s) return;
    char clamped[256];
    if (max_w > 0) clamp_utf8_to_width(s, px_size, bold, mono, max_w, clamped, sizeof(clamped));
    else snprintf(clamped, sizeof(clamped), "%s", s);

    int tw = measure_utf8_px(clamped, px_size, bold, mono);
    int draw_x = x;
    if (align == 1) draw_x = x - tw / 2;
    else if (align == 2) draw_x = x - tw;

    if (g_cairo.ready) {
        cairo_surface_t *surf = g_cairo.image_surface_create_for_data(
            (unsigned char *)fb, MY_CAIRO_FORMAT_RGB24, W, H, W * 4);
        if (surf) {
            cairo_t *cr = g_cairo.create(surf);
            if (cr) {
                const char *fam = pick_font_family(clamped, mono);
                g_cairo.select_font_face(cr, fam, MY_CAIRO_SLANT_NORMAL,
                                         bold ? MY_CAIRO_WEIGHT_BOLD : MY_CAIRO_WEIGHT_NORMAL);
                g_cairo.set_font_size(cr, px_size);
                g_cairo.set_source_rgba(cr,
                    ((col >> 16) & 0xFF) / 255.0, ((col >> 8) & 0xFF) / 255.0, (col & 0xFF) / 255.0, 1.0);
                g_cairo.move_to(cr, (double)draw_x, (double)y_center + px_size * 0.36);
                g_cairo.show_text(cr, clamped);
                g_cairo.destroy(cr);
            }
            g_cairo.surface_flush(surf);
            g_cairo.surface_destroy(surf);
        }
        return;
    }
    int sc = px_size >= 14.0 ? 2 : 1;
    draw_bitmap_fallback(fb, W, H, draw_x, y_center - (7 * sc) / 2, clamped, sc, col);
}

static uint32_t dot_color(const char *dot, int online) {
    uint32_t custom = 0;
    if (dot && dot[0] == '#' && parse_hex_rgb(dot, &custom)) return custom;
    if (dot && strcmp(dot, "green") == 0)  return make_rgb(16, 185, 129);
    if (dot && strcmp(dot, "blue") == 0)   return make_rgb(59, 130, 246);
    if (dot && strcmp(dot, "cyan") == 0)   return make_rgb(6, 182, 212);
    if (dot && strcmp(dot, "amber") == 0)  return make_rgb(245, 158, 11);
    if (dot && strcmp(dot, "purple") == 0) return make_rgb(139, 92, 246);
    if (dot && strcmp(dot, "red") == 0)    return make_rgb(239, 68, 68);
    if (dot && strcmp(dot, "gray") == 0)   return make_rgb(148, 163, 184);
    return online ? make_rgb(16, 185, 129) : make_rgb(148, 163, 184);
}

/* ---------- Loaders ---------- */
static int cmp_item(const void *a, const void *b) {
    return strcmp(((const StatusItem *)a)->app_id, ((const StatusItem *)b)->app_id);
}
static int cmp_switch(const void *a, const void *b) {
    return strcmp(((const SwitchItem *)a)->app_id, ((const SwitchItem *)b)->app_id);
}

static int load_items(StatusItem *items, int max_n) {
    DIR *d = opendir(STATUS_DIR);
    if (!d) return 0;
    int cnt = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL && cnt < max_n) {
        if (ent->d_name[0] == '.') continue;
        size_t nl = strlen(ent->d_name);
        if (nl < 6 || strcmp(ent->d_name + nl - 5, ".json") != 0) continue;
        char fp[320];
        snprintf(fp, sizeof(fp), "%s/%s", STATUS_DIR, ent->d_name);
        int fd = open(fp, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        char buf[4096];
        ssize_t n = read(fd, buf, sizeof(buf) - 1);
        close(fd);
        if (n <= 0) continue;
        buf[n] = '\0';

        StatusItem it;
        memset(&it, 0, sizeof(it));
        if (!extract_json_str(buf, "app_id", it.app_id, sizeof(it.app_id))) {
            size_t bl = nl - 5; if (bl >= sizeof(it.app_id)) bl = sizeof(it.app_id) - 1;
            memcpy(it.app_id, ent->d_name, bl); it.app_id[bl] = '\0';
        }
        if (!extract_json_str(buf, "label", it.label, sizeof(it.label))) snprintf(it.label, sizeof(it.label), "APP");
        extract_json_str(buf, "detail", it.detail, sizeof(it.detail));
        if (!extract_json_str(buf, "title", it.title, sizeof(it.title))) snprintf(it.title, sizeof(it.title), "%s", it.app_id);
        extract_json_str(buf, "subtitle", it.subtitle, sizeof(it.subtitle));
        if (!extract_json_str(buf, "nwid", it.nwid, sizeof(it.nwid))) extract_16hex_fallback(it.subtitle, it.nwid, sizeof(it.nwid));
        if (!extract_json_str(buf, "dot", it.dot, sizeof(it.dot))) snprintf(it.dot, sizeof(it.dot), "gray");
        if (!extract_json_str(buf, "theme", it.theme, sizeof(it.theme))) snprintf(it.theme, sizeof(it.theme), "auto");
        if (!extract_json_str(buf, "display_mode", it.display_mode, sizeof(it.display_mode))) snprintf(it.display_mode, sizeof(it.display_mode), "full");
        if (!extract_json_str(buf, "anchor", it.anchor, sizeof(it.anchor))) snprintf(it.anchor, sizeof(it.anchor), "auto_left");
        extract_json_str(buf, "bg_color", it.bg_color, sizeof(it.bg_color));
        extract_json_str(buf, "text_color", it.text_color, sizeof(it.text_color));
        extract_json_str(buf, "border_color", it.border_color, sizeof(it.border_color));
        it.radius = extract_json_int(buf, "radius", 16);
        if (it.radius < 2) it.radius = 2;
        if (it.radius > 17) it.radius = 17;
        it.show_dot = extract_json_bool(buf, "show_dot", 1);
        it.online = extract_json_bool(buf, "online", 0);
        items[cnt++] = it;
    }
    closedir(d);
    if (cnt > 1) qsort(items, (size_t)cnt, sizeof(StatusItem), cmp_item);
    return cnt;
}

static int load_switches(SwitchItem *sws, int max_n) {
    DIR *d = opendir(SWITCH_DIR);
    if (!d) return 0;
    int cnt = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL && cnt < max_n) {
        if (ent->d_name[0] == '.') continue;
        size_t nl = strlen(ent->d_name);
        if (nl < 6 || strcmp(ent->d_name + nl - 5, ".json") != 0) continue;
        char fp[320];
        snprintf(fp, sizeof(fp), "%s/%s", SWITCH_DIR, ent->d_name);
        int fd = open(fp, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        char buf[2048];
        ssize_t n = read(fd, buf, sizeof(buf) - 1);
        close(fd);
        if (n <= 0) continue;
        buf[n] = '\0';

        SwitchItem sw;
        memset(&sw, 0, sizeof(sw));
        if (!extract_json_str(buf, "app_id", sw.app_id, sizeof(sw.app_id))) {
            size_t bl = nl - 5; if (bl >= sizeof(sw.app_id)) bl = sizeof(sw.app_id) - 1;
            memcpy(sw.app_id, ent->d_name, bl); sw.app_id[bl] = '\0';
        }
        if (!extract_json_str(buf, "title", sw.title, sizeof(sw.title))) snprintf(sw.title, sizeof(sw.title), "%s", sw.app_id);
        extract_json_str(buf, "subtitle", sw.subtitle, sizeof(sw.subtitle));
        sw.enabled = extract_json_bool(buf, "enabled", 0);
        sws[cnt++] = sw;
    }
    closedir(d);
    if (cnt > 1) qsort(sws, (size_t)cnt, sizeof(SwitchItem), cmp_switch);
    return cnt;
}

static int starts_with_ci(const char *s, const char *prefix) {
    if (!s || !prefix) return 0;
    while (*prefix) {
        if (!*s) return 0;
        if (tolower((unsigned char)*s) != tolower((unsigned char)*prefix)) return 0;
        s++;
        prefix++;
    }
    return 1;
}

static void load_ui_prefs(UiPrefs *out) {
    memset(out, 0, sizeof(*out));
    snprintf(out->theme_mode, sizeof(out->theme_mode), "auto");
    snprintf(out->language, sizeof(out->language), "auto");
    int fd = open(UI_PREFS_FILE, O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        char buf[4096];
        ssize_t n = read(fd, buf, sizeof(buf) - 1);
        close(fd);
        if (n > 0) {
            buf[n] = '\0';
            char tm[16] = {0};
            if (extract_json_str(buf, "theme_mode", tm, sizeof(tm))) {
                if (strcmp(tm, "day") == 0 || strcmp(tm, "night") == 0 || strcmp(tm, "auto") == 0) {
                    snprintf(out->theme_mode, sizeof(out->theme_mode), "%s", tm);
                }
            }
            char lg[16] = {0};
            if (extract_json_str(buf, "language", lg, sizeof(lg))) {
                snprintf(out->language, sizeof(out->language), "%s", lg);
            }
            char rlg[16] = {0};
            if (extract_json_str(buf, "resolved_language", rlg, sizeof(rlg))) {
                snprintf(out->resolved_language, sizeof(out->resolved_language), "%s", rlg);
            }
            out->privacy_hide_all = extract_json_bool(buf, "privacy_hide_all_capsules", 0);

            const char *p = strstr(buf, "\"hidden_capsules\"");
            if (p) {
                p = strchr(p, '[');
                if (p) {
                    p++;
                    while (*p && *p != ']' && out->hidden_cnt < 16) {
                        while (*p && *p != '"' && *p != ']') p++;
                        if (*p != '"') break;
                        p++;
                        size_t k = 0;
                        while (*p && *p != '"' && k + 1 < sizeof(out->hidden_ids[0])) {
                            if (*p == '\\' && p[1]) p++;
                            out->hidden_ids[out->hidden_cnt][k++] = *p++;
                        }
                        out->hidden_ids[out->hidden_cnt][k] = '\0';
                        if (*p == '"') p++;
                        if (k > 0) out->hidden_cnt++;
                    }
                }
            }
        }
    }

    if (out->language[0] && strcmp(out->language, "auto") != 0) {
        out->is_en = starts_with_ci(out->language, "zh") ? 0 : 1;
    } else if (out->resolved_language[0]) {
        out->is_en = starts_with_ci(out->resolved_language, "zh") ? 0 : 1;
    } else {
        const char *env_l = getenv("LC_ALL");
        if (!env_l || !*env_l) env_l = getenv("LANG");
        out->is_en = (env_l && starts_with_ci(env_l, "en")) ? 1 : 0;
    }
}

static int is_capsule_hidden(const UiPrefs *p, const char *app_id) {
    if (!p || !app_id || !*app_id) return 0;
    if (p->privacy_hide_all) return 1;
    for (int i = 0; i < p->hidden_cnt; i++) {
        if (strcmp(p->hidden_ids[i], app_id) == 0) return 1;
    }
    return 0;
}

static int resolve_effective_is_day(const UiPrefs *p, uint32_t avg_bg, int *out_veh_day, int *out_luma) {
    int br = (int)((avg_bg >> 16) & 0xFF);
    int bg = (int)((avg_bg >> 8) & 0xFF);
    int bb = (int)(avg_bg & 0xFF);
    int luma = (br * 299 + bg * 587 + bb * 114) / 1000;
    int veh_day = (luma > 135) ? 1 : 0;
    if (out_veh_day) *out_veh_day = veh_day;
    if (out_luma) *out_luma = luma;
    if (p && strcmp(p->theme_mode, "day") == 0) return 1;
    if (p && strcmp(p->theme_mode, "night") == 0) return 0;
    return veh_day;
}

static void write_vehicle_theme_if_changed(uint32_t avg_bg, int veh_day, int luma) {
    static int last_day = -1;
    if (last_day == veh_day && access(UI_THEME_OUT, F_OK) == 0) return;
    last_day = veh_day;
    int br = (int)((avg_bg >> 16) & 0xFF);
    int bg = (int)((avg_bg >> 8) & 0xFF);
    int bb = (int)(avg_bg & 0xFF);
    char tmp[128];
    snprintf(tmp, sizeof(tmp), "%s.tmp", UI_THEME_OUT);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return;
    char json[256];
    int len = snprintf(json, sizeof(json),
                       "{\"vehicle_theme\":\"%s\",\"is_day\":%s,\"luma\":%d,\"bg_hex\":\"#%02x%02x%02x\",\"source\":\"qtcar-xcomposite\",\"updated_at\":%ld}\n",
                       veh_day ? "day" : "night", veh_day ? "true" : "false", luma,
                       br, bg, bb, (long)time(NULL));
    if (len > 0) {
        ssize_t _w = write(fd, json, (size_t)len);
        (void)_w;
    }
    close(fd);
    rename(tmp, UI_THEME_OUT);
}

static int filter_visible_items(const StatusItem *all_items, int all_cnt, StatusItem *vis_items, int max_n) {
    int vc = 0;
    for (int i = 0; i < all_cnt && vc < max_n; i++) {
        if (!all_items[i].hidden) vis_items[vc++] = all_items[i];
    }
    return vc;
}

/* ---------- XComposite QtCar Offscreen Scanner & Dynamic Collision Avoidance ---------- */
typedef struct {
    Window qtcar_win;
    Pixmap qtcar_pix;
    int using_composite;
} QtCarSource;

static void qtcar_release(Display *dpy, QtCarSource *qs) {
    if (qs->qtcar_pix != None) {
        XSync(dpy, False);
        g_xerr_seen = 0;
        XFreePixmap(dpy, qs->qtcar_pix);
        XSync(dpy, False);
        g_xerr_seen = 0;
        qs->qtcar_pix = None;
    }
    qs->qtcar_win = None;
    qs->using_composite = 0;
}

static void qtcar_acquire(Display *dpy, Window root, Window pill_win, Window pop_win, QtCarSource *qs) {
    qtcar_release(dpy, qs);
    if (!g_xcomp.ready) return;

    Window r_ret, p_ret, *children = NULL;
    unsigned int nchild = 0;
    if (!XQueryTree(dpy, root, &r_ret, &p_ret, &children, &nchild) || !children) return;

    Window found = None;
    for (unsigned int i = 0; i < nchild; i++) {
        Window w = children[i];
        if (w == pill_win || w == pop_win) continue;
        XWindowAttributes wa;
        g_xerr_seen = 0;
        if (!XGetWindowAttributes(dpy, w, &wa) || g_xerr_seen) continue;
        if (wa.map_state != IsViewable || wa.width < 1000 || wa.height < 800) continue;

        char *wname = NULL;
        int is_qtcar = 0;
        if (XFetchName(dpy, w, &wname) && wname) {
            if (strstr(wname, "QtCar") != NULL) is_qtcar = 1;
            XFree(wname);
        }
        if (!is_qtcar) {
            XClassHint ch;
            memset(&ch, 0, sizeof(ch));
            if (XGetClassHint(dpy, w, &ch)) {
                if ((ch.res_name && strstr(ch.res_name, "QtCar")) ||
                    (ch.res_class && strstr(ch.res_class, "QtCar"))) is_qtcar = 1;
                if (ch.res_name) XFree(ch.res_name);
                if (ch.res_class) XFree(ch.res_class);
            }
        }
        if (is_qtcar) { found = w; break; }
    }
    XFree(children);

    if (found != None) {
        g_xerr_seen = 0;
        Pixmap px = g_xcomp.name_window_pixmap(dpy, found);
        XSync(dpy, False);
        if (px != None && !g_xerr_seen) {
            qs->qtcar_win = found;
            qs->qtcar_pix = px;
            qs->using_composite = 1;
            fprintf(stderr, "[plaidbox-statusbar] attached XComposite pixmap for QtCar win=0x%lx\n", (unsigned long)found);
            fflush(stderr);
        }
        XSync(dpy, False);
        g_xerr_seen = 0;
    }
}

static int load_sim_obstacle(int *out_x0, int *out_x1) {
    int fd = open(OBSTACLE_SIM, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    char buf[256];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = '\0';
    int x0 = extract_json_int(buf, "x0", -1);
    int x1 = extract_json_int(buf, "x1", -1);
    if (x0 >= 0 && x1 > x0) { *out_x0 = x0; *out_x1 = x1; return 1; }
    return 0;
}

typedef struct {
    char app_id[64];
    char mode[24];
    int cw;
    uint64_t last_used;
} ItemWidthCache;

static ItemWidthCache g_item_w_cache[MAX_ITEMS * 4];
static uint64_t g_item_w_tick = 0;

static int stabilize_item_width(const char *app_id, const char *mode, int raw_cw, int min_w, int max_w) {
    if (raw_cw < min_w) raw_cw = min_w;
    if (raw_cw > max_w) raw_cw = max_w;
    int snapped = ((raw_cw + 15) / 16) * 16;
    if (snapped < min_w) snapped = min_w;
    if (snapped > max_w) snapped = max_w;
    if (!app_id || !*app_id) return snapped;

    const char *m = mode ? mode : "";
    uint64_t tick = ++g_item_w_tick;
    int empty_idx = -1;
    int lru_idx = 0;
    uint64_t lru_val = UINT64_MAX;
    for (int i = 0; i < (int)(sizeof(g_item_w_cache) / sizeof(g_item_w_cache[0])); i++) {
        if (g_item_w_cache[i].cw > 0 &&
            strcmp(g_item_w_cache[i].app_id, app_id) == 0 &&
            strcmp(g_item_w_cache[i].mode, m) == 0) {
            int prev = g_item_w_cache[i].cw;
            if (raw_cw > prev || raw_cw <= prev - 24) {
                g_item_w_cache[i].cw = snapped;
            }
            g_item_w_cache[i].last_used = tick;
            return g_item_w_cache[i].cw;
        }
        if (g_item_w_cache[i].cw == 0) {
            if (empty_idx < 0) empty_idx = i;
        } else if (g_item_w_cache[i].last_used < lru_val) {
            lru_val = g_item_w_cache[i].last_used;
            lru_idx = i;
        }
    }
    int slot = (empty_idx >= 0) ? empty_idx : lru_idx;
    snprintf(g_item_w_cache[slot].app_id, sizeof(g_item_w_cache[slot].app_id), "%s", app_id);
    snprintf(g_item_w_cache[slot].mode, sizeof(g_item_w_cache[slot].mode), "%s", m);
    g_item_w_cache[slot].cw = snapped;
    g_item_w_cache[slot].last_used = tick;
    return snapped;
}

static int compute_cc_width(int switch_cnt, int active_sw, int show_cc_fallback, const char *mode) {
    if (switch_cnt <= 0) {
        return show_cc_fallback ? 38 : 0;
    }
    if (mode && strcmp(mode, "dot_only") == 0) return 38;
    char txt[32];
    const char *m = (mode && strcmp(mode, "compact") == 0) ? "compact" : "full";
    if (strcmp(m, "compact") == 0) snprintf(txt, sizeof(txt), "%d/%d", active_sw, switch_cnt);
    else snprintf(txt, sizeof(txt), SBT("开关 %d/%d", "SW %d/%d"), active_sw, switch_cnt);
    int tw = measure_utf8_px(txt, 14.5, 1, 0);
    int raw_w = 32 + tw + 12;
    return stabilize_item_width("__cc__", m, raw_w, 64, 160);
}

static int compute_item_width(const StatusItem *it, const char *mode_override) {
    const char *mode = (mode_override && *mode_override) ? mode_override : it->display_mode;
    if (strcmp(mode, "dot_only") == 0) return 32;

    int dot_pad = it->show_dot ? 25 : 12;
    if (strcmp(mode, "ip_only") == 0) {
        const char *d = it->detail[0] ? it->detail : "OFFLINE";
        int raw_cw = dot_pad + measure_utf8_px(d, 14.5, 0, 1) + 13;
        return stabilize_item_width(it->app_id, "ip_only", raw_cw, 72, 260);
    }
    if (strcmp(mode, "compact") == 0) {
        int cw = dot_pad + measure_utf8_px(it->label, 14.5, 1, 0) + 13;
        return cw < 58 ? 58 : (cw > 150 ? 150 : cw);
    }
    int lbl_w = measure_utf8_px(it->label, 14.5, 1, 0);
    int det_w = it->detail[0] ? measure_utf8_px(it->detail, 14.5, 0, 1) : 0;
    int raw_cw = dot_pad + lbl_w + (det_w > 0 ? (7 + det_w) : 0) + 13;
    return stabilize_item_width(it->app_id, "full", raw_cw, 80, 280);
}

static int compute_strip_width(const StatusItem *items, int item_cnt, int switch_cnt, int active_sw,
                               int show_cc_fallback, const char *force_mode) {
    int total = 0;
    int segs = 0;
    if (switch_cnt > 0 || show_cc_fallback) {
        total += compute_cc_width(switch_cnt, active_sw, show_cc_fallback, force_mode);
        segs++;
    }
    for (int i = 0; i < item_cnt; i++) {
        int cw = compute_item_width(&items[i], force_mode);
        if (segs > 0) total += 8;
        total += cw;
        segs++;
    }
    if (total > PILL_MAX_W) total = PILL_MAX_W;
    return total;
}

typedef struct {
    int visible;
    int x;
    int w;
    char eff_mode[24]; /* "" means per-item preference; "compact" / "dot_only" when forced by crowding */
    uint32_t avg_bg;
    uint32_t underlay[PILL_MAX_W * PILL_H];
    int has_underlay;
    PillSegment segs[MAX_SEGS];
    int seg_cnt;
} PlacementResult;

static uint64_t g_last_xcomp_try = 0;

static void scan_topbar_and_place(Display *dpy, Window root, Window pill_win, Window pop_win,
                                  QtCarSource *qs, int scr_w,
                                  const StatusItem *items, int item_cnt,
                                  int switch_cnt, int active_sw, int show_cc_fallback,
                                  int cur_x, int cur_w, int pill_mapped,
                                  PlacementResult *res) {
    memset(res, 0, sizeof(*res));
    res->visible = 1;
    res->avg_bg = make_rgb(223, 224, 223);
    res->w = compute_strip_width(items, item_cnt, switch_cnt, active_sw, show_cc_fallback, "");
    res->x = PILL_DEFAULT_X;
    if (scr_w > 0 && res->x + res->w > scr_w - 16) {
        int fx = scr_w - 16 - res->w;
        res->x = fx > 16 ? fx : 16;
    }

    int scan_x0 = (scr_w >= 1600) ? SCAN_X0 : (scr_w * 38 / 100);
    if (scan_x0 < 200) scan_x0 = 200;
    int scan_x1 = (scr_w > 0) ? (scr_w - 140) : SCAN_X1;
    if (scan_x1 > SCAN_X1) scan_x1 = SCAN_X1;
    if (scr_w > 16 && scan_x1 > scr_w - 8) scan_x1 = scr_w - 8;
    int scan_w = scan_x1 - scan_x0;
    if (scan_w < 120 || scan_w > SCAN_W) return;

    XImage *strip = NULL;
    int from_qtcar = 0;

    static uint64_t last_win_chk = 0;
    uint64_t t_now = now_ms();
    if (g_xcomp.ready && qs->qtcar_win != None && (t_now - last_win_chk >= 2500)) {
        last_win_chk = t_now;
        XWindowAttributes wa;
        XSync(dpy, False);
        g_xerr_seen = 0;
        int ok = XGetWindowAttributes(dpy, qs->qtcar_win, &wa);
        XSync(dpy, False);
        if (!ok || g_xerr_seen || wa.map_state != IsViewable) {
            fprintf(stderr, "[plaidbox-statusbar] QtCar window invalidated; rebinding XComposite\n");
            fflush(stderr);
            qtcar_release(dpy, qs);
            g_last_xcomp_try = 0;
        }
    }
    if (g_xcomp.ready && qs->qtcar_pix == None && (g_last_xcomp_try == 0 || t_now - g_last_xcomp_try >= 5000)) {
        g_last_xcomp_try = t_now;
        qtcar_acquire(dpy, root, pill_win, pop_win, qs);
    }
    if (qs->qtcar_pix != None) {
        XSync(dpy, False);
        g_xerr_seen = 0;
        strip = XGetImage(dpy, qs->qtcar_pix, scan_x0, SCAN_Y0, (unsigned int)scan_w, SCAN_H, AllPlanes, ZPixmap);
        if (!strip || g_xerr_seen) {
            if (strip) { XDestroyImage(strip); strip = NULL; }
            qtcar_release(dpy, qs);
        } else {
            from_qtcar = 1;
        }
    }

    if (!strip) {
        XSync(dpy, False);
        g_xerr_seen = 0;
        strip = XGetImage(dpy, root, scan_x0, SCAN_Y0, (unsigned int)scan_w, SCAN_H, AllPlanes, ZPixmap);
        if (!strip || g_xerr_seen) {
            if (strip) XDestroyImage(strip);
            g_xerr_seen = 0;
            return;
        }
    }

    uint8_t raw_busy[SCAN_W];
    uint8_t busy[SCAN_W];
    memset(raw_busy, 0, sizeof(raw_busy));
    memset(busy, 0, sizeof(busy));

    for (int dx = 0; dx < scan_w; dx++) {
        int gx = scan_x0 + dx;
        if (!from_qtcar && pill_mapped && gx >= cur_x - 2 && gx <= cur_x + cur_w + 2) continue;
        unsigned long p_top = XGetPixel(strip, dx, 1);
        unsigned long p_bot = XGetPixel(strip, dx, SCAN_H - 2);
        int br = (int)((((p_top >> 16) & 0xFF) + ((p_bot >> 16) & 0xFF)) / 2);
        int bg = (int)((((p_top >> 8) & 0xFF) + ((p_bot >> 8) & 0xFF)) / 2);
        int bb = (int)(((p_top & 0xFF) + (p_bot & 0xFF)) / 2);

        int hits = 0;
        for (int dy = 5; dy <= SCAN_H - 7; dy++) {
            unsigned long px = XGetPixel(strip, dx, dy);
            int diff = abs((int)((px >> 16) & 0xFF) - br) +
                       abs((int)((px >> 8) & 0xFF) - bg) +
                       abs((int)(px & 0xFF) - bb);
            if (diff > 44) hits++;
        }
        if (hits >= 2) raw_busy[dx] = 1;
    }

    int sim_x0 = 0, sim_x1 = 0;
    if (load_sim_obstacle(&sim_x0, &sim_x1)) {
        for (int gx = sim_x0; gx <= sim_x1; gx++) {
            int dx = gx - scan_x0;
            if (dx >= 0 && dx < scan_w) raw_busy[dx] = 1;
        }
    }

    for (int dx = 0; dx < scan_w; dx++) {
        if (!raw_busy[dx]) continue;
        int a = dx - SAFE_MARGIN; if (a < 0) a = 0;
        int b = dx + SAFE_MARGIN; if (b >= scan_w) b = scan_w - 1;
        for (int k = a; k <= b; k++) busy[k] = 1;
    }

    const char *modes[3] = { "", "compact", "dot_only" };
    int anchor_right = (item_cnt > 0 && strcmp(items[0].anchor, "auto_right") == 0);
    int pref_left_hi = (scr_w >= 1600) ? 920 : (scr_w * 48 / 100);
    int pref_left_lo = (scr_w >= 1600) ? 860 : (scr_w * 45 / 100);
    int placed = 0;

    for (int fi = 0; fi < 3 && !placed; fi++) {
        int need_w = compute_strip_width(items, item_cnt, switch_cnt, active_sw, show_cc_fallback, modes[fi]);
        int best_x = -1;
        int i = 0;
        while (i < scan_w) {
            while (i < scan_w && busy[i]) i++;
            int s = i;
            while (i < scan_w && !busy[i]) i++;
            int e = i;
            int gw = e - s;
            int gx_s = scan_x0 + s;
            int gx_e = scan_x0 + e;
            if (gw >= need_w) {
                if (!anchor_right) {
                    if (gx_s >= pref_left_hi) { best_x = gx_s; break; }
                    else if (best_x < 0 && gx_e - need_w >= pref_left_lo) best_x = gx_s;
                } else {
                    best_x = gx_e - need_w;
                }
            }
        }
        if (best_x >= 0) {
            res->visible = 1;
            res->x = best_x;
            res->w = need_w;
            snprintf(res->eff_mode, sizeof(res->eff_mode), "%s", modes[fi]);
            placed = 1;
        }
    }

    if (!placed) {
        res->visible = 0;
        XDestroyImage(strip);
        return;
    }

    long sr = 0, sg = 0, sb = 0, scnt = 0;
    int uy_off = PILL_Y - SCAN_Y0;
    if (from_qtcar && res->x >= scan_x0 && res->x + res->w <= scan_x1 && uy_off >= 0 && uy_off + PILL_H <= SCAN_H) {
        for (int y = 0; y < PILL_H; y++) {
            for (int x = 0; x < res->w; x++) {
                unsigned long px = XGetPixel(strip, (res->x - scan_x0) + x, uy_off + y);
                int r = (int)((px >> 16) & 0xFF), g = (int)((px >> 8) & 0xFF), b = (int)(px & 0xFF);
                res->underlay[y * res->w + x] = make_rgb(r, g, b);
                if (y == 1 || y == PILL_H - 2) { sr += r; sg += g; sb += b; scnt++; }
            }
        }
        res->has_underlay = 1;
    } else {
        int sx = res->x - scan_x0 - 6; if (sx < 0) sx = 0; if (sx >= scan_w) sx = scan_w - 1;
        for (int y = 2; y < SCAN_H - 2; y += 4) {
            unsigned long px = XGetPixel(strip, sx, y);
            sr += (px >> 16) & 0xFF; sg += (px >> 8) & 0xFF; sb += px & 0xFF; scnt++;
        }
    }
    if (scnt > 0) res->avg_bg = make_rgb((int)(sr / scnt), (int)(sg / scnt), (int)(sb / scnt));
    XDestroyImage(strip);
}

static void blit_fb(Display *dpy, Window win, GC gc, Visual *vis, int depth,
                    const uint32_t *fb, int w, int h) {
    uint32_t *buf = malloc((size_t)w * (size_t)h * 4);
    if (!buf) return;
    memcpy(buf, fb, (size_t)w * (size_t)h * 4);
    XImage *img = XCreateImage(dpy, vis, (unsigned int)depth, ZPixmap, 0,
                               (char *)buf, (unsigned int)w, (unsigned int)h, 32, w * 4);
    if (img) {
        XPutImage(dpy, win, gc, img, 0, 0, 0, 0, (unsigned int)w, (unsigned int)h);
        XDestroyImage(img);
    } else free(buf);
}

/* ---------- Render Multi-Segment Top-Bar Strip ---------- */
static void render_pill(Display *dpy, Window win, GC gc, Visual *vis, int depth,
                        const StatusItem *items, int item_cnt,
                        int switch_cnt, int active_sw, int show_cc_fallback,
                        PlacementResult *pl, int is_day, int pop_open, int pop_mode, int sel_item) {
    int pw = pl->w;
    if (pw < 20) return;
    uint32_t *fb = malloc((size_t)pw * PILL_H * 4);
    if (!fb) return;

    if (pl->has_underlay) memcpy(fb, pl->underlay, (size_t)pw * PILL_H * 4);
    else for (int i = 0; i < pw * PILL_H; i++) fb[i] = pl->avg_bg;

    pl->seg_cnt = 0;
    int xcur = 0;

    /* Segment 0: Control Center Quick-Switch Pill (or privacy restore icon when all capsules hidden) */
    if ((switch_cnt > 0 || show_cc_fallback) && pl->seg_cnt < MAX_SEGS) {
        int cw = compute_cc_width(switch_cnt, active_sw, show_cc_fallback, pl->eff_mode);
        if (xcur + cw > pw) cw = pw - xcur;
        if (cw >= 32) {
            int cc_open = (pop_open && pop_mode == POP_MODE_SWITCHES);
            uint32_t fill = is_day ? (cc_open ? make_rgb(224, 236, 255) : make_rgb(248, 250, 252))
                                   : (cc_open ? make_rgb(30, 58, 102)   : make_rgb(22, 31, 48));
            uint32_t bd   = cc_open ? make_rgb(59, 130, 246)
                                    : (is_day ? make_rgb(15, 23, 42) : make_rgb(255, 255, 255));
            float bda     = cc_open ? 0.90f : (is_day ? 0.16f : 0.22f);
            uint32_t tc   = is_day ? make_rgb(23, 26, 32) : make_rgb(241, 245, 249);
            uint32_t acc  = active_sw > 0 ? make_rgb(16, 185, 129) : make_rgb(148, 163, 184);

            draw_round_rect(fb, pw, PILL_H, xcur + 1, 2, cw - 2, PILL_H - 4, 16.0f,
                            fill, 0.92f, bd, bda, cc_open ? 1.5f : 1.1f);
            if (switch_cnt <= 0 || strcmp(pl->eff_mode, "dot_only") == 0) {
                draw_sliders_icon(fb, pw, PILL_H, xcur + (cw - 14) / 2, PILL_H / 2, tc, acc);
            } else {
                draw_sliders_icon(fb, pw, PILL_H, xcur + 11, PILL_H / 2, tc, acc);
                char txt[32];
                if (strcmp(pl->eff_mode, "compact") == 0) snprintf(txt, sizeof(txt), "%d/%d", active_sw, switch_cnt);
                else snprintf(txt, sizeof(txt), SBT("开关 %d/%d", "SW %d/%d"), active_sw, switch_cnt);
                draw_utf8_text(fb, pw, PILL_H, xcur + 30, PILL_H / 2, txt, 14.2, 1, 0, tc, cw - 38, 0);
            }

            pl->segs[pl->seg_cnt].kind = SEG_CONTROL_CENTER;
            pl->segs[pl->seg_cnt].item_idx = -1;
            pl->segs[pl->seg_cnt].x0 = xcur;
            pl->segs[pl->seg_cnt].x1 = xcur + cw;
            pl->seg_cnt++;
            xcur += cw + 8;
        }
    }

    /* Segments 1..N: Individual StatusBar Capsules */
    for (int i = 0; i < item_cnt && pl->seg_cnt < MAX_SEGS; i++) {
        const StatusItem *it = &items[i];
        const char *mode = pl->eff_mode[0] ? pl->eff_mode : it->display_mode;
        int cw = compute_item_width(it, mode);
        if (xcur + cw > pw) cw = pw - xcur;
        if (cw < 24) break;

        int is_sel = (pop_open && pop_mode != POP_MODE_SWITCHES && sel_item == i);
        uint32_t dc = dot_color(it->dot, it->online);

        int frameless = (strcmp(it->theme, "frameless") == 0);
        int dark_g    = (strcmp(it->theme, "dark_glass") == 0);
        int light_g   = (strcmp(it->theme, "light_glass") == 0);
        int cyber     = (strcmp(it->theme, "cyber_tint") == 0);

        uint32_t cap_fill = is_day ? make_rgb(248, 250, 252) : make_rgb(22, 31, 48);
        float fill_a      = is_day ? 0.88f : 0.90f;
        uint32_t cap_bd   = is_day ? make_rgb(15, 23, 42) : make_rgb(255, 255, 255);
        float bd_a        = is_day ? 0.14f : 0.20f;
        uint32_t txt_col  = is_day ? make_rgb(23, 26, 32) : make_rgb(241, 245, 249);
        uint32_t sub_col  = is_day ? make_rgb(82, 92, 108) : make_rgb(148, 163, 184);

        if (frameless) {
            fill_a = is_sel ? 0.18f : 0.0f;
            cap_fill = is_day ? make_rgb(59, 130, 246) : make_rgb(96, 165, 250);
            bd_a = is_sel ? 0.70f : 0.0f;
            cap_bd = make_rgb(59, 130, 246);
        } else if (dark_g) {
            cap_fill = make_rgb(15, 23, 38); fill_a = 0.94f;
            cap_bd = make_rgb(148, 163, 184); bd_a = 0.30f;
            txt_col = make_rgb(248, 250, 252); sub_col = make_rgb(168, 180, 198);
        } else if (light_g) {
            cap_fill = make_rgb(255, 255, 255); fill_a = 0.96f;
            cap_bd = make_rgb(15, 23, 42); bd_a = 0.16f;
            txt_col = make_rgb(15, 23, 42); sub_col = make_rgb(71, 85, 105);
        } else if (cyber) {
            cap_fill = it->online ? (is_day ? make_rgb(236, 253, 245) : make_rgb(6, 58, 45))
                                  : (is_day ? make_rgb(241, 245, 249) : make_rgb(30, 41, 59));
            fill_a = 0.94f;
            cap_bd = it->online ? dc : make_rgb(148, 163, 184);
            bd_a = it->online ? 0.72f : 0.35f;
            txt_col = it->online ? (is_day ? make_rgb(6, 95, 70) : make_rgb(167, 243, 208))
                                 : (is_day ? make_rgb(71, 85, 105) : make_rgb(203, 213, 225));
            sub_col = txt_col;
        }

        uint32_t ov = 0;
        if (it->bg_color[0] && parse_hex_rgb(it->bg_color, &ov)) { cap_fill = ov; fill_a = 0.94f; }
        if (it->text_color[0] && parse_hex_rgb(it->text_color, &ov)) { txt_col = ov; sub_col = ov; }
        if (it->border_color[0] && parse_hex_rgb(it->border_color, &ov)) { cap_bd = ov; bd_a = 0.78f; }

        if (is_sel && !frameless) { cap_bd = make_rgb(59, 130, 246); bd_a = 0.90f; }

        if (fill_a > 0.0f || bd_a > 0.0f) {
            draw_round_rect(fb, pw, PILL_H, xcur + 1, 2, cw - 2, PILL_H - 4,
                            (float)it->radius, cap_fill, fill_a, cap_bd, bd_a, is_sel ? 1.5f : 1.1f);
        }

        if (strcmp(mode, "dot_only") == 0) {
            draw_circle(fb, pw, PILL_H, (float)(xcur + cw / 2), (float)(PILL_H / 2), 7.5f, dc, 0.25f);
            draw_circle(fb, pw, PILL_H, (float)(xcur + cw / 2), (float)(PILL_H / 2), 4.6f, dc, 1.0f);
        } else {
            int tx = xcur + 12;
            if (it->show_dot) {
                draw_circle(fb, pw, PILL_H, (float)(xcur + 14), (float)(PILL_H / 2), 6.2f, dc, 0.24f);
                draw_circle(fb, pw, PILL_H, (float)(xcur + 14), (float)(PILL_H / 2), 3.9f, dc, 1.0f);
                tx = xcur + 24;
            }
            int avail = (xcur + cw - 9) - tx;
            if (strcmp(mode, "ip_only") == 0) {
                const char *d = it->detail[0] ? it->detail : "OFFLINE";
                draw_utf8_text(fb, pw, PILL_H, tx, PILL_H / 2, d, 14.5, 0, 1,
                               it->online ? txt_col : sub_col, avail, 0);
            } else if (strcmp(mode, "compact") == 0) {
                draw_utf8_text(fb, pw, PILL_H, tx, PILL_H / 2, it->label, 14.5, 1, 0, txt_col, avail, 0);
            } else {
                int lw = measure_utf8_px(it->label, 14.5, 1, 0);
                if (lw > avail - 16) lw = avail;
                draw_utf8_text(fb, pw, PILL_H, tx, PILL_H / 2, it->label, 14.5, 1, 0, txt_col, lw, 0);
                if (it->detail[0] && avail - lw - 7 > 16) {
                    draw_utf8_text(fb, pw, PILL_H, tx + lw + 6, PILL_H / 2, it->detail, 14.5, 0, 1,
                                   it->online ? txt_col : sub_col, avail - lw - 6, 0);
                }
            }
        }

        pl->segs[pl->seg_cnt].kind = SEG_STATUS_ITEM;
        pl->segs[pl->seg_cnt].item_idx = i;
        pl->segs[pl->seg_cnt].x0 = xcur;
        pl->segs[pl->seg_cnt].x1 = xcur + cw;
        pl->seg_cnt++;
        xcur += cw + 8;
    }

    blit_fb(dpy, win, gc, vis, depth, fb, pw, PILL_H);
    free(fb);
}

/* ---------- Popover Dimension Helper ---------- */
static void compute_pop_dims(int pop_mode, int switch_cnt, int all_item_cnt, int *out_w, int *out_h) {
    if (pop_mode == POP_MODE_SWITCHES) {
        int rows = switch_cnt > 0 ? switch_cnt : 1;
        *out_w = POP_W_SWITCHES;
        *out_h = 68 + rows * 64 + (all_item_cnt > 0 ? (34 + all_item_cnt * 54) : 0);
    } else if (pop_mode == POP_MODE_ITEM_KEYPAD) {
        *out_w = POP_W_ITEM;
        *out_h = POP_H_KEYPAD;
    } else {
        *out_w = POP_W_ITEM;
        *out_h = POP_H_STATUS;
    }
}

static int compute_pop_x_for_seg(int pill_x, int seg_x0, int seg_x1, int pop_w, int scr_w) {
    int seg_cx = pill_x + (seg_x0 + seg_x1) / 2;
    int px = seg_cx - pop_w / 2;
    if (px < 20) px = 20;
    if (px + pop_w > scr_w - 20) px = scr_w - pop_w - 20;
    return px;
}

/* ---------- Render 3-Mode Popover ---------- */
static const char *KEYPAD_LABELS[4][5] = {
    { "1", "2", "3", "4", "退格" },
    { "5", "6", "7", "8", "清空" },
    { "9", "0", "a", "b", "c" },
    { "d", "e", "f", "默认", "复原" }
};
static const char *KEYPAD_LABELS_EN[4][5] = {
    { "1", "2", "3", "4", "Bksp" },
    { "5", "6", "7", "8", "Clear" },
    { "9", "0", "a", "b", "c" },
    { "d", "e", "f", "Def", "Reset" }
};
static const char *keypad_label(int r, int c) {
    return g_lang_en ? KEYPAD_LABELS_EN[r][c] : KEYPAD_LABELS[r][c];
}

static void render_popover(Display *dpy, Window win, GC gc, Visual *vis, int depth,
                           const StatusItem *it, const StatusItem *all_items, int all_item_cnt,
                           const SwitchItem *switches, int switch_cnt,
                           int is_day, int pop_mode, const char *edit_nwid) {
    int pw = 0, ph = 0;
    compute_pop_dims(pop_mode, switch_cnt, all_item_cnt, &pw, &ph);
    uint32_t *fb = malloc((size_t)pw * (size_t)ph * 4);
    if (!fb) return;

    uint32_t outer_bg = is_day ? make_rgb(218, 222, 228) : make_rgb(10, 14, 22);
    for (int i = 0; i < pw * ph; i++) fb[i] = outer_bg;

    uint32_t card_bg = is_day ? make_rgb(252, 253, 255) : make_rgb(17, 25, 40);
    uint32_t card_bd = is_day ? make_rgb(148, 163, 184) : make_rgb(71, 85, 105);
    uint32_t txt_pri = is_day ? make_rgb(15, 23, 42)    : make_rgb(248, 250, 252);
    uint32_t txt_mut = is_day ? make_rgb(100, 116, 139) : make_rgb(148, 163, 184);
    uint32_t box_bg  = is_day ? make_rgb(241, 245, 249) : make_rgb(11, 18, 30);
    uint32_t key_bg  = is_day ? make_rgb(235, 240, 247) : make_rgb(30, 41, 59);
    uint32_t key_sp  = is_day ? make_rgb(226, 232, 240) : make_rgb(45, 58, 82);

    draw_round_rect(fb, pw, ph, 2, 2, pw - 4, ph - 4, 18.0f,
                    card_bg, 1.0f, card_bd, 0.55f, 1.4f);

    if (pop_mode == POP_MODE_SWITCHES) {
        int act_cnt = 0;
        for (int k = 0; k < switch_cnt; k++) if (switches[k].enabled) act_cnt++;

        draw_sliders_icon(fb, pw, ph, 20, 29, txt_pri,
                          act_cnt > 0 ? make_rgb(16, 185, 129) : make_rgb(148, 163, 184));
        draw_utf8_text(fb, pw, ph, 42, 29, SBT("PlaidBox 快捷开关中心", "PlaidBox Quick Switches"), 16.0, 1, 0, txt_pri, 210, 0);

        char cnt_str[64];
        snprintf(cnt_str, sizeof(cnt_str), SBT("%d/%d 已开启", "%d/%d ON"), act_cnt, switch_cnt);
        draw_utf8_text(fb, pw, ph, 322, 29, cnt_str, 12.5, 0, 0, txt_mut, 86, 2);

        /* Close button top-right */
        draw_round_rect(fb, pw, ph, 332, 14, 64, 30, 9.0f, key_sp, 1.0f, card_bd, 0.40f, 1.0f);
        draw_utf8_text(fb, pw, ph, 332 + 32, 29, SBT("关闭", "Close"), 13.0, 1, 0, txt_pri, 56, 1);

        int sw_rows = switch_cnt > 0 ? switch_cnt : 1;
        if (switch_cnt <= 0) {
            draw_utf8_text(fb, pw, ph, pw / 2, 88, SBT("暂未安装快捷开关插件", "No quick-switch plugins installed"), 14.0, 0, 0, txt_mut, 340, 1);
        } else {
            for (int k = 0; k < switch_cnt; k++) {
                int y0 = 56 + k * 64;
                uint32_t row_bd = switches[k].enabled ? make_rgb(16, 185, 129) : card_bd;
                float row_bda = switches[k].enabled ? 0.45f : 0.25f;
                draw_round_rect(fb, pw, ph, 16, y0, pw - 32, 56, 13.0f,
                                box_bg, 1.0f, row_bd, row_bda, 1.1f);

                draw_utf8_text(fb, pw, ph, 30, y0 + 20, switches[k].title, 14.5, 1, 0, txt_pri, 282, 0);
                const char *sub = switches[k].subtitle[0] ? switches[k].subtitle
                                                          : (switches[k].enabled ? SBT("已开启", "Enabled") : SBT("已关闭", "Disabled"));
                uint32_t scol = switches[k].enabled ? make_rgb(16, 185, 129) : txt_mut;
                draw_utf8_text(fb, pw, ph, 30, y0 + 40, sub, 12.0, 0, 0, scol, 282, 0);

                /* Tesla / iOS Pill Toggle Switch */
                int tx = pw - 82, ty = y0 + 14, tw = 50, th = 28;
                uint32_t track = switches[k].enabled
                    ? make_rgb(16, 185, 129)
                    : (is_day ? make_rgb(203, 213, 225) : make_rgb(51, 65, 85));
                draw_round_rect(fb, pw, ph, tx, ty, tw, th, 14.0f, track, 1.0f, track, 0.0f, 0.0f);
                float thumb_cx = switches[k].enabled ? (float)(tx + tw - 14) : (float)(tx + 14);
                draw_circle(fb, pw, ph, thumb_cx, (float)(ty + 14), 11.0f, make_rgb(255, 255, 255), 1.0f);
            }
        }

        /* P1-3: Top-bar Capsule Privacy Visibility Section */
        if (all_item_cnt > 0 && all_items) {
            int hdr_y = 56 + sw_rows * 64 + 12;
            draw_utf8_text(fb, pw, ph, 20, hdr_y, SBT("顶栏胶囊隐私显隐（轻触切换显示/隐藏）", "Top-Bar Capsule Privacy (Tap to Toggle)"), 12.5, 1, 0, txt_mut, pw - 40, 0);
            int base_y = hdr_y + 18;
            for (int k = 0; k < all_item_cnt; k++) {
                int y0 = base_y + k * 54;
                int shown = !all_items[k].hidden;
                uint32_t dc = dot_color(all_items[k].dot, all_items[k].online);
                uint32_t row_bd = shown ? make_rgb(59, 130, 246) : card_bd;
                float row_bda = shown ? 0.42f : 0.25f;
                draw_round_rect(fb, pw, ph, 16, y0, pw - 32, 46, 12.0f,
                                box_bg, 1.0f, row_bd, row_bda, 1.0f);
                draw_circle(fb, pw, ph, 31.0f, (float)(y0 + 23), 4.5f, shown ? dc : txt_mut, 1.0f);
                char cname[128];
                snprintf(cname, sizeof(cname), "%s (%s)", all_items[k].label, all_items[k].app_id);
                draw_utf8_text(fb, pw, ph, 44, y0 + 16, cname, 13.5, 1, 0, txt_pri, 260, 0);
                draw_utf8_text(fb, pw, ph, 44, y0 + 34,
                               shown ? SBT("顶栏显示中 · 点击隐私隐藏", "Visible · Tap to hide")
                                     : SBT("已隐私隐藏 · 点击恢复显示", "Hidden · Tap to restore"),
                               11.5, 0, 0, shown ? make_rgb(59, 130, 246) : txt_mut, 260, 0);

                int tx = pw - 82, ty = y0 + 10, tw = 50, th = 26;
                uint32_t track = shown
                    ? make_rgb(59, 130, 246)
                    : (is_day ? make_rgb(203, 213, 225) : make_rgb(51, 65, 85));
                draw_round_rect(fb, pw, ph, tx, ty, tw, th, 13.0f, track, 1.0f, track, 0.0f, 0.0f);
                float thumb_cx = shown ? (float)(tx + tw - 13) : (float)(tx + 13);
                draw_circle(fb, pw, ph, thumb_cx, (float)(ty + 13), 10.0f, make_rgb(255, 255, 255), 1.0f);
            }
        }
    } else if (pop_mode == POP_MODE_ITEM_STATUS && it) {
        uint32_t dc = dot_color(it->dot, it->online);
        int has_nwid = (strcmp(it->app_id, "zerotier.one") == 0 || it->nwid[0] != '\0');

        draw_circle(fb, pw, ph, 26.0f, 29.0f, 8.5f, dc, 0.24f);
        draw_circle(fb, pw, ph, 26.0f, 29.0f, 4.8f, dc, 1.0f);
        draw_utf8_text(fb, pw, ph, 44, 29, it->title, 16.0, 1, 0, txt_pri, pw - 148, 0);

        /* P1-3: Top-right one-tap privacy hide capsule button */
        draw_round_rect(fb, pw, ph, pw - 96, 14, 80, 30, 9.0f, key_sp, 1.0f, card_bd, 0.45f, 1.0f);
        draw_utf8_text(fb, pw, ph, pw - 56, 29, SBT("隐藏胶囊", "Hide"), 12.5, 1, 0, txt_pri, 74, 1);

        draw_round_rect(fb, pw, ph, 16, 52, pw - 32, 104, 13.0f,
                        box_bg, 1.0f, card_bd, 0.28f, 1.0f);

        if (has_nwid) {
            const char *st_val = it->online ? SBT("已连接 ONLINE", "Connected") : SBT("已暂停 OFFLINE", "Paused");
            uint32_t st_col = it->online ? make_rgb(16, 185, 129) : txt_mut;
            const char *ip_val = (it->online && it->detail[0]) ? it->detail : "—";
            const char *net_val = it->nwid[0] ? it->nwid : (it->subtitle[0] ? it->subtitle : SBT("未配置", "Not set"));

            draw_utf8_text(fb, pw, ph, 28, 72,  SBT("运行状态", "Status"), 13.5, 0, 0, txt_mut, 90, 0);
            draw_utf8_text(fb, pw, ph, pw - 28, 72, st_val, 14.0, 1, 0, st_col, 220, 2);
            draw_utf8_text(fb, pw, ph, 28, 103, SBT("虚拟 IP", "Virtual IP"), 13.5, 0, 0, txt_mut, 90, 0);
            draw_utf8_text(fb, pw, ph, pw - 28, 103, ip_val, 14.5, 1, 1, txt_pri, 220, 2);
            draw_utf8_text(fb, pw, ph, 28, 134, SBT("网络 ID", "Network ID"), 13.5, 0, 0, txt_mut, 90, 0);
            draw_utf8_text(fb, pw, ph, pw - 28, 134, net_val, 14.0, 0, 1, txt_pri, 225, 2);

            uint32_t b1_col = it->online ? make_rgb(217, 119, 6) : make_rgb(16, 185, 129);
            draw_round_rect(fb, pw, ph, 16, 170, 114, 42, 11.0f, b1_col, 1.0f, b1_col, 0.9f, 1.0f);
            draw_utf8_text(fb, pw, ph, 16 + 57, 191, it->online ? SBT("暂停组网", "Pause") : SBT("启动组网", "Start"),
                           14.0, 1, 0, make_rgb(255, 255, 255), 104, 1);

            uint32_t b2_col = make_rgb(37, 99, 235);
            draw_round_rect(fb, pw, ph, 138, 170, 132, 42, 11.0f, b2_col, 1.0f, b2_col, 0.9f, 1.0f);
            draw_utf8_text(fb, pw, ph, 138 + 66, 191, SBT("修改网络 ID", "Edit Net ID"),
                           14.0, 1, 0, make_rgb(255, 255, 255), 124, 1);

            draw_round_rect(fb, pw, ph, 278, 170, 82, 42, 11.0f, key_sp, 1.0f, card_bd, 0.45f, 1.0f);
            draw_utf8_text(fb, pw, ph, 278 + 41, 191, SBT("关闭", "Close"), 14.0, 1, 0, txt_pri, 74, 1);
        } else {
            /* Generic StatusBar-only capsule popover (e.g. sys.hud) */
            const char *st_val = it->online ? SBT("实时监测中", "Monitoring") : SBT("已暂停", "Paused");
            uint32_t st_col = it->online ? make_rgb(16, 185, 129) : txt_mut;
            draw_utf8_text(fb, pw, ph, 28, 72,  SBT("组件状态", "Status"), 13.5, 0, 0, txt_mut, 90, 0);
            draw_utf8_text(fb, pw, ph, pw - 28, 72, st_val, 14.0, 1, 0, st_col, 220, 2);
            draw_utf8_text(fb, pw, ph, 28, 103, SBT("实时指标", "Metric"), 13.5, 0, 0, txt_mut, 90, 0);
            draw_utf8_text(fb, pw, ph, pw - 28, 103, it->detail[0] ? it->detail : "—", 14.0, 1, 1, txt_pri, 225, 2);
            draw_utf8_text(fb, pw, ph, 28, 134, SBT("详细说明", "Details"), 13.5, 0, 0, txt_mut, 90, 0);
            draw_utf8_text(fb, pw, ph, pw - 28, 134, it->subtitle[0] ? it->subtitle : it->app_id, 13.5, 0, 0, txt_mut, 225, 2);

            uint32_t b1_col = make_rgb(37, 99, 235);
            draw_round_rect(fb, pw, ph, 16, 170, 220, 42, 11.0f, b1_col, 1.0f, b1_col, 0.9f, 1.0f);
            draw_utf8_text(fb, pw, ph, 16 + 110, 191, SBT("切换顶栏显示样式", "Cycle Capsule Style"),
                           14.0, 1, 0, make_rgb(255, 255, 255), 210, 1);

            draw_round_rect(fb, pw, ph, 246, 170, 114, 42, 11.0f, key_sp, 1.0f, card_bd, 0.45f, 1.0f);
            draw_utf8_text(fb, pw, ph, 246 + 57, 191, SBT("关闭", "Close"), 14.0, 1, 0, txt_pri, 104, 1);
        }
    } else if (pop_mode == POP_MODE_ITEM_KEYPAD && it) {
        int cur_len = (int)strlen(edit_nwid);
        char hdr[96];
        snprintf(hdr, sizeof(hdr), SBT("修改 16 位网络 ID (%d/16)", "Edit 16-Hex Net ID (%d/16)"), cur_len);
        draw_utf8_text(fb, pw, ph, 20, 28, hdr, 15.5, 1, 0, txt_pri, pw - 40, 0);

        uint32_t in_bd = (cur_len == 16) ? make_rgb(16, 185, 129) : make_rgb(59, 130, 246);
        draw_round_rect(fb, pw, ph, 16, 48, pw - 32, 42, 11.0f,
                        box_bg, 1.0f, in_bd, 0.85f, 1.5f);
        char disp[32];
        if (cur_len < 16) snprintf(disp, sizeof(disp), "%s_", edit_nwid);
        else snprintf(disp, sizeof(disp), "%s", edit_nwid);
        draw_utf8_text(fb, pw, ph, pw / 2, 69, disp, 17.5, 1, 1, txt_pri, pw - 48, 1);

        for (int r = 0; r < 4; r++) {
            for (int c = 0; c < 5; c++) {
                int kx = 16 + c * 70, ky = 102 + r * 50;
                int is_special = (c == 4 && r <= 1) || (r == 3 && c >= 3);
                draw_round_rect(fb, pw, ph, kx, ky, 64, 43, 10.0f,
                                is_special ? key_sp : key_bg, 1.0f, card_bd, 0.35f, 1.0f);
                const char *kl = keypad_label(r, c);
                draw_utf8_text(fb, pw, ph, kx + 32, ky + 22, kl, is_special ? 13.5 : 16.5, 1, !is_special, txt_pri, 58, 1);
            }
        }

        draw_round_rect(fb, pw, ph, 16, 310, 104, 44, 11.0f, key_sp, 1.0f, card_bd, 0.45f, 1.0f);
        draw_utf8_text(fb, pw, ph, 16 + 52, 332, SBT("返回", "Back"), 14.5, 1, 0, txt_pri, 94, 1);

        uint32_t save_c = (cur_len == 16) ? make_rgb(16, 185, 129) : make_rgb(100, 116, 139);
        draw_round_rect(fb, pw, ph, 128, 310, 232, 44, 11.0f, save_c, 1.0f, save_c, 0.9f, 1.0f);
        draw_utf8_text(fb, pw, ph, 128 + 116, 332,
                       cur_len == 16 ? SBT("保存并加入该网络", "Save & Join Network")
                                     : SBT("请输入完整 16 位十六进制", "Enter 16 Hex Characters"),
                       14.0, 1, 0, make_rgb(255, 255, 255), 220, 1);
    }

    blit_fb(dpy, win, gc, vis, depth, fb, pw, ph);
    free(fb);
}

/* ---------- Touch Evdev Reader ---------- */
typedef struct {
    int fd, min_x, max_x, min_y, max_y, cur_x, cur_y, down_pending;
} TouchReader;

static void touch_close(TouchReader *tr) {
    if (tr->fd >= 0) {
        close(tr->fd);
        tr->fd = -1;
    }
    tr->down_pending = 0;
}

static void touch_open(TouchReader *tr) {
    touch_close(tr);
    tr->fd = open(TOUCH_DEV, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    tr->min_x = 0; tr->max_x = 32767; tr->min_y = 0; tr->max_y = 32767;
    tr->cur_x = 0; tr->cur_y = 0; tr->down_pending = 0;
    if (tr->fd < 0) return;

    struct input_absinfo ai;
    if (ioctl(tr->fd, EVIOCGABS(ABS_MT_POSITION_X), &ai) == 0 && ai.maximum > ai.minimum) {
        tr->min_x = ai.minimum; tr->max_x = ai.maximum;
    } else if (ioctl(tr->fd, EVIOCGABS(ABS_X), &ai) == 0 && ai.maximum > ai.minimum) {
        tr->min_x = ai.minimum; tr->max_x = ai.maximum;
    }
    if (ioctl(tr->fd, EVIOCGABS(ABS_MT_POSITION_Y), &ai) == 0 && ai.maximum > ai.minimum) {
        tr->min_y = ai.minimum; tr->max_y = ai.maximum;
    } else if (ioctl(tr->fd, EVIOCGABS(ABS_Y), &ai) == 0 && ai.maximum > ai.minimum) {
        tr->min_y = ai.minimum; tr->max_y = ai.maximum;
    }
    fprintf(stderr, "[plaidbox-statusbar] touch opened %s axis X=[%d..%d] Y=[%d..%d]\n",
            TOUCH_DEV, tr->min_x, tr->max_x, tr->min_y, tr->max_y);
    fflush(stderr);
}

static int touch_poll_tap(TouchReader *tr, int scr_w, int scr_h, int *out_x, int *out_y) {
    if (tr->fd < 0) return 0;
    struct input_event ev;
    int got_tap = 0;
    for (;;) {
        ssize_t n = read(tr->fd, &ev, sizeof(ev));
        if (n == (ssize_t)sizeof(ev)) {
            if (ev.type == EV_ABS) {
                if (ev.code == ABS_X || ev.code == ABS_MT_POSITION_X) tr->cur_x = ev.value;
                else if (ev.code == ABS_Y || ev.code == ABS_MT_POSITION_Y) tr->cur_y = ev.value;
            } else if (ev.type == EV_KEY) {
                if ((ev.code == BTN_TOUCH || ev.code == BTN_LEFT) && ev.value == 1) tr->down_pending = 1;
            } else if (ev.type == EV_SYN && ev.code == SYN_REPORT) {
                if (tr->down_pending) {
                    tr->down_pending = 0;
                    long rx = (long)(tr->max_x - tr->min_x); if (rx <= 0) rx = 1;
                    long ry = (long)(tr->max_y - tr->min_y); if (ry <= 0) ry = 1;
                    *out_x = (int)(((long)(tr->cur_x - tr->min_x) * (long)scr_w) / rx);
                    *out_y = (int)(((long)(tr->cur_y - tr->min_y) * (long)scr_h) / ry);
                    got_tap = 1;
                }
            }
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            break;
        } else {
            /* Device disconnected / S3 rebind (ENODEV/EIO/EOF): close so retry reopens cleanly */
            touch_close(tr);
            break;
        }
    }
    return got_tap;
}

static int x_io_err_handler(Display *dpy) {
    (void)dpy;
    mark_lifecycle_transition();
    static const char msg[] = "[plaidbox-statusbar] X11 display closed (QtCar/UI restart); exiting cleanly\n";
    ssize_t _w = write(STDERR_FILENO, msg, sizeof(msg) - 1);
    (void)_w;
    _exit(0);
    return 0;
}

static int is_planned_lifecycle_transition_ms(uint64_t tnow_ms, uint64_t boot_ms) {
    if (tnow_ms >= boot_ms && (tnow_ms - boot_ms) < 25000) return 1;
    struct stat st;
    time_t now_s = time(NULL);
    if (stat(LIFECYCLE_TRANSITION_FILE, &st) == 0) {
        if (now_s + 2 >= st.st_mtime && (now_s - st.st_mtime) < 45) return 1;
    }
    return 0;
}

static void try_discover_xauthority(int force_rescan) {
    const char *cur = getenv("XAUTHORITY");
    if (!force_rescan && cur && *cur && access(cur, R_OK) == 0) return;

    DIR *pd = opendir("/proc");
    if (pd) {
        struct dirent *ent;
        while ((ent = readdir(pd)) != NULL) {
            if (ent->d_name[0] < '0' || ent->d_name[0] > '9') continue;
            char cpath[64];
            snprintf(cpath, sizeof(cpath), "/proc/%.20s/cmdline", ent->d_name);
            int fd = open(cpath, O_RDONLY | O_CLOEXEC);
            if (fd < 0) continue;
            char buf[2048];
            ssize_t n = read(fd, buf, sizeof(buf) - 1);
            close(fd);
            if (n <= 0) continue;
            buf[n] = '\0';

            const char *arg0 = buf;
            const char *base = strrchr(arg0, '/');
            base = base ? base + 1 : arg0;
            if (strcmp(base, "Xorg") != 0 && strcmp(base, "X") != 0 && strcmp(base, "Xwayland") != 0) continue;

            ssize_t pos = 0;
            while (pos < n) {
                const char *tok = buf + pos;
                size_t tl = strlen(tok);
                pos += (ssize_t)tl + 1;
                if (strcmp(tok, "-auth") == 0 && pos < n) {
                    const char *authp = buf + pos;
                    if (authp[0] == '/' && access(authp, R_OK) == 0) {
                        setenv("XAUTHORITY", authp, 1);
                        closedir(pd);
                        return;
                    }
                }
            }
        }
        closedir(pd);
    }

    const char *fallbacks[] = { "/root/.Xauthority", "/home/tesla/.Xauthority", "/var/run/xauth/A:0-0", NULL };
    for (int i = 0; fallbacks[i]; i++) {
        if (access(fallbacks[i], R_OK) == 0) {
            setenv("XAUTHORITY", fallbacks[i], 1);
            return;
        }
    }
    if (force_rescan) {
        unsetenv("XAUTHORITY");
    }
}

static Display *open_display_quietly(const char *disp_name, int quiet) {
    if (!quiet) return XOpenDisplay(disp_name);
    int saved_err = fcntl(STDERR_FILENO, F_DUPFD_CLOEXEC, 3);
    int dn = open("/dev/null", O_WRONLY | O_CLOEXEC);
    if (saved_err >= 0 && dn >= 0) {
        dup2(dn, STDERR_FILENO);
    }
    if (dn >= 0 && dn != STDERR_FILENO) close(dn);
    Display *dpy = XOpenDisplay(disp_name);
    if (saved_err >= 0) {
        dup2(saved_err, STDERR_FILENO);
        close(saved_err);
    }
    return dpy;
}

static int run_self_test(void) {
    if (access("/bin/bash", X_OK) != 0) { fprintf(stderr, "SELF_TEST_FAIL missing /bin/bash\n"); return 1; }
    printf("STATUSBAR_SELF_TEST_OK %s\n", APPSTORE_VERSION);
    return 0;
}

static void escape_restricted_cgroup_and_oom(int oom_adj) {
    char pbuf[32];
    int plen = snprintf(pbuf, sizeof(pbuf), "%d\n", (int)getpid());
    if (plen > 0) {
        const char *cgs[] = {
            "/sys/fs/cgroup/memory/cgroup.procs",
            "/sys/fs/cgroup/pids/cgroup.procs",
            "/sys/fs/cgroup/cgroup.procs",
            NULL
        };
        for (int i = 0; cgs[i]; i++) {
            int cfd = open(cgs[i], O_WRONLY | O_CLOEXEC);
            if (cfd >= 0) {
                ssize_t _w = write(cfd, pbuf, (size_t)plen);
                (void)_w;
                close(cfd);
            }
        }
    }
    char obuf[16];
    int olen = snprintf(obuf, sizeof(obuf), "%d\n", oom_adj);
    if (olen > 0) {
        int ofd = open("/proc/self/oom_score_adj", O_WRONLY | O_CLOEXEC);
        if (ofd >= 0) {
            ssize_t _w = write(ofd, obuf, (size_t)olen);
            (void)_w;
            close(ofd);
        }
    }
}

int main(int argc, char **argv) {
    if (argc >= 2) {
        if (strcmp(argv[1], "--version") == 0) { printf("%s\n", APPSTORE_VERSION); return 0; }
        if (strcmp(argv[1], "--self-test") == 0) return run_self_test();
    }

    signal(SIGTERM, handle_sig);
    signal(SIGINT, handle_sig);
    signal(SIGPIPE, SIG_IGN);
    /* Keep SIGCHLD as SIG_DFL so child timeout/waitpid works cleanly; spawn_ctl double-forks. */
    escape_restricted_cgroup_and_oom(-400);

    /* Kernel-enforced single-instance flock (O_CLOEXEC prevents child inheritance) */
    umask(0022);
    mkdir("/run/appstore", 0755);
    (void)chmod("/run/appstore", 0755);
    int sb_lock_fd = open("/run/appstore/statusbar.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (sb_lock_fd < 0 || flock(sb_lock_fd, LOCK_EX | LOCK_NB) < 0) {
        fprintf(stderr, "[plaidbox-statusbar] another instance already holds /run/appstore/statusbar.lock; exiting\n");
        fflush(stderr);
        if (sb_lock_fd >= 0) close(sb_lock_fd);
        return 0;
    }
    {
        int pfd = open("/run/appstore/statusbar.pid", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (pfd >= 0) {
            char pbuf[32];
            int plen = snprintf(pbuf, sizeof(pbuf), "%d\n", (int)getpid());
            if (plen > 0) { ssize_t _w = write(pfd, pbuf, (size_t)plen); (void)_w; }
            close(pfd);
        }
    }

    mkdir("/run/appstore/fontcache", 0755);
    (void)chmod("/run/appstore/fontcache", 0755);
    setenv("XDG_CACHE_HOME", "/run/appstore/fontcache", 1);
    {
        static const char fc_xml[] =
            "<?xml version=\"1.0\"?>\n"
            "<!DOCTYPE fontconfig SYSTEM \"fonts.dtd\">\n"
            "<fontconfig>\n"
            "  <include ignore_missing=\"yes\">/etc/fonts/fonts.conf</include>\n"
            "  <cachedir>/run/appstore/fontcache</cachedir>\n"
            "</fontconfig>\n";
        int fcfd = open("/run/appstore/fonts.conf", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (fcfd >= 0) {
            ssize_t _w = write(fcfd, fc_xml, sizeof(fc_xml) - 1);
            (void)_w;
            close(fcfd);
            setenv("FONTCONFIG_FILE", "/run/appstore/fonts.conf", 1);
        }
    }

    init_cairo_api();

    const char *disp_name = getenv("DISPLAY");
    if (!disp_name || !*disp_name) disp_name = ":0";

    try_discover_xauthority(0);
    Display *dpy = NULL;
    int wait_logged = 0;
    for (int tries = 0; g_running; tries++) {
        if (is_vehicle_display_sleeping()) {
            struct timespec ts = { 1, 500000000L };
            nanosleep(&ts, NULL);
            continue;
        }
        if (tries > 0) try_discover_xauthority(1);
        dpy = open_display_quietly(disp_name, tries > 0);
        if (dpy) break;
        if (!wait_logged) {
            wait_logged = 1;
            fprintf(stderr, "[plaidbox-statusbar] waiting for X11 DISPLAY=%s...\n", disp_name);
            fflush(stderr);
        }
        unsigned int sl_us = (tries < 20) ? 500000U : 2000000U;
        for (unsigned int elapsed = 0; elapsed < sl_us && g_running; elapsed += 250000U) {
            usleep(250000U);
        }
    }
    if (!dpy) {
        mark_lifecycle_transition();
        return 0;
    }

    XSetErrorHandler(x_err_handler);
    XSetIOErrorHandler(x_io_err_handler);
    init_xcomp_api(dpy);

    int scr = DefaultScreen(dpy);
    Window root = RootWindow(dpy, scr);
    Visual *vis = DefaultVisual(dpy, scr);
    int depth = DefaultDepth(dpy, scr);
    int scr_w = DisplayWidth(dpy, scr);
    int scr_h = DisplayHeight(dpy, scr);
    GC gc = XCreateGC(dpy, root, 0, NULL);

    XSetWindowAttributes attrs;
    memset(&attrs, 0, sizeof(attrs));
    attrs.override_redirect = True;
    attrs.background_pixel = make_rgb(223, 224, 223);
    attrs.border_pixel = 0;

    int cur_pill_x = PILL_DEFAULT_X, cur_pill_w = 180;
    Window pill_win = XCreateWindow(dpy, root, cur_pill_x, PILL_Y, (unsigned int)cur_pill_w, PILL_H, 0,
                                    depth, InputOutput, vis,
                                    CWOverrideRedirect | CWBackPixel | CWBorderPixel, &attrs);
    XStoreName(dpy, pill_win, "TeslaTest");
    XSelectInput(dpy, pill_win, ExposureMask | ButtonPressMask);

    int cur_pop_x = 980, cur_pop_w = POP_W_ITEM, cur_pop_h = POP_H_STATUS;
    Window pop_win = XCreateWindow(dpy, root, cur_pop_x, POP_Y, (unsigned int)cur_pop_w, (unsigned int)cur_pop_h, 0,
                                   depth, InputOutput, vis,
                                   CWOverrideRedirect | CWBackPixel | CWBorderPixel, &attrs);
    XStoreName(dpy, pop_win, "TeslaTest");
    XSelectInput(dpy, pop_win, ExposureMask | ButtonPressMask);

    QtCarSource qs;
    memset(&qs, 0, sizeof(qs));
    qtcar_acquire(dpy, root, pill_win, pop_win, &qs);

    TouchReader tr;
    memset(&tr, 0, sizeof(tr));
    tr.fd = -1;
    touch_open(&tr);

    StatusItem all_items[MAX_ITEMS];
    StatusItem vis_items[MAX_ITEMS];
    SwitchItem switches[MAX_SWITCHES];
    UiPrefs prefs;
    load_ui_prefs(&prefs);
    g_lang_en = prefs.is_en;
    PlacementResult last_pl;
    memset(&last_pl, 0, sizeof(last_pl));
    last_pl.visible = 1; last_pl.x = cur_pill_x; last_pl.w = cur_pill_w;
    last_pl.avg_bg = make_rgb(223, 224, 223);

    int all_cnt = 0, item_cnt = 0, switch_cnt = 0, active_sw = 0, show_cc_fb = 0;
    int eff_is_day = 1;
    int pill_mapped = 0, pop_open = 0, pop_mode = POP_MODE_ITEM_STATUS;
    int sel_item = 0;
    char edit_nwid[24] = "";
    uint64_t boot_ms = now_ms();
    uint64_t last_tap_ms = 0, last_evdev_ms = 0, last_x11_ms = 0, last_poll_ms = 0;
    uint64_t last_touch_try_ms = boot_ms;
    uint64_t last_dm_wd_ms = boot_ms, dm_next_retry_ms = 0;
    uint64_t last_data_sig = 0, last_render_sig = 0, last_ximg_ms = 0, last_raise_ms = 0;
    int display_sleeping = 0, force_redraw = 1;
    int dm_streak = 0, dm_reported = 0;
    int xfd = ConnectionNumber(dpy);

    fprintf(stderr, "[plaidbox-statusbar v%s] ready on %s (%dx%d) cairo=%d xcomp=%d watching %s & %s\n",
            APPSTORE_VERSION, disp_name, scr_w, scr_h, g_cairo.ready, g_xcomp.ready, STATUS_DIR, SWITCH_DIR);
    fflush(stderr);

    while (g_running) {
        /* Fail-safe stateless quiet mode when display is off or car is in loadshed/lowpower/sentry */
        int now_sleeping = is_vehicle_display_sleeping();
        if (now_sleeping && !display_sleeping) {
            display_sleeping = 1;
            if (pop_open) {
                pop_open = 0;
                pop_mode = POP_MODE_ITEM_STATUS;
                XUnmapWindow(dpy, pop_win);
                XFlush(dpy);
            }
            qtcar_release(dpy, &qs);
            touch_close(&tr);
            fprintf(stderr, "[plaidbox-statusbar] display off / loadshed: entering quiet mode\n");
            fflush(stderr);
        } else if (!now_sleeping && display_sleeping) {
            display_sleeping = 0;
            last_touch_try_ms = now_ms();
            touch_open(&tr);
            g_last_xcomp_try = 0;
            last_poll_ms = 0;
            last_ximg_ms = 0;
            last_render_sig = 0;
            force_redraw = 1;
            fprintf(stderr, "[plaidbox-statusbar] display on: resuming active mode\n");
            fflush(stderr);
        }

        if (display_sleeping) {
            struct pollfd spfd;
            spfd.fd = xfd;
            spfd.events = POLLIN;
            spfd.revents = 0;
            poll(&spfd, 1, 1500);
            /* Passively drain X11 events (and detect Xorg exit) with zero GPU/Cairo/flock/touch work */
            while (XPending(dpy) > 0) {
                XEvent ev;
                XNextEvent(dpy, &ev);
            }
            continue;
        }

        struct pollfd pfds[2];
        int nfds = 0;
        pfds[nfds].fd = xfd; pfds[nfds].events = POLLIN; pfds[nfds].revents = 0; nfds++;
        if (tr.fd >= 0) { pfds[nfds].fd = tr.fd; pfds[nfds].events = POLLIN; pfds[nfds].revents = 0; nfds++; }

        poll(pfds, (nfds_t)nfds, force_redraw ? 0 : 200);
        uint64_t tnow = now_ms();

        int tap_x = -1, tap_y = -1, got_tap = 0;

        while (XPending(dpy) > 0) {
            XEvent ev;
            XNextEvent(dpy, &ev);
            if (ev.type == Expose) {
                if (ev.xexpose.window == pill_win && pill_mapped && (item_cnt > 0 || switch_cnt > 0 || show_cc_fb)) {
                    render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                } else if (ev.xexpose.window == pop_win && pop_open) {
                    const StatusItem *si = (sel_item >= 0 && sel_item < item_cnt) ? &vis_items[sel_item] : NULL;
                    render_popover(dpy, pop_win, gc, vis, depth, si, all_items, all_cnt, switches, switch_cnt,
                                   eff_is_day, pop_mode, edit_nwid);
                }
            } else if (ev.type == ButtonPress) {
                /* Avoid double-firing when evdev touch already delivered this tap */
                if ((tnow - last_evdev_ms) >= 600) {
                    if (ev.xbutton.window == pill_win) {
                        tap_x = cur_pill_x + ev.xbutton.x; tap_y = PILL_Y + ev.xbutton.y; got_tap = 1; last_x11_ms = tnow;
                    } else if (ev.xbutton.window == pop_win) {
                        tap_x = cur_pop_x + ev.xbutton.x; tap_y = POP_Y + ev.xbutton.y; got_tap = 1; last_x11_ms = tnow;
                    }
                }
            }
        }

        if (tr.fd < 0 && tnow - last_touch_try_ms >= 2000) {
            last_touch_try_ms = tnow;
            touch_open(&tr);
        }
        int tx = 0, ty = 0;
        if (touch_poll_tap(&tr, scr_w, scr_h, &tx, &ty)) {
            if ((tnow - last_x11_ms) >= 600) {
                tap_x = tx; tap_y = ty; got_tap = 1;
            }
            last_evdev_ms = tnow;
        }

        uint64_t debounce = (pop_open && pop_mode == POP_MODE_ITEM_KEYPAD) ? 140 : 220;
        if (got_tap && pill_mapped && (item_cnt > 0 || switch_cnt > 0 || show_cc_fb) && (tnow - last_tap_ms) >= debounce) {
            last_tap_ms = tnow;
            int hit_pill = (tap_x >= cur_pill_x - 8 && tap_x <= cur_pill_x + cur_pill_w + 8 &&
                            tap_y >= 0 && tap_y <= 54);
            int hit_pop  = (pop_open && tap_x >= cur_pop_x && tap_x <= cur_pop_x + cur_pop_w &&
                            tap_y >= POP_Y && tap_y <= POP_Y + cur_pop_h);

            if (hit_pill) {
                int rx = tap_x - cur_pill_x;
                int hit_seg = -1;
                for (int s = 0; s < last_pl.seg_cnt; s++) {
                    if (rx >= last_pl.segs[s].x0 - 4 && rx <= last_pl.segs[s].x1 + 4) { hit_seg = s; break; }
                }
                if (hit_seg < 0 && last_pl.seg_cnt > 0) hit_seg = 0;

                if (hit_seg >= 0) {
                    PillSegment *sg = &last_pl.segs[hit_seg];
                    if (sg->kind == SEG_CONTROL_CENTER) {
                        if (pop_open && pop_mode == POP_MODE_SWITCHES) {
                            pop_open = 0;
                            XUnmapWindow(dpy, pop_win);
                        } else {
                            pop_open = 1;
                            pop_mode = POP_MODE_SWITCHES;
                            compute_pop_dims(pop_mode, switch_cnt, all_cnt, &cur_pop_w, &cur_pop_h);
                            cur_pop_x = compute_pop_x_for_seg(cur_pill_x, sg->x0, sg->x1, cur_pop_w, scr_w);
                            XMoveResizeWindow(dpy, pop_win, cur_pop_x, POP_Y, (unsigned int)cur_pop_w, (unsigned int)cur_pop_h);
                            XMapRaised(dpy, pop_win);
                            render_popover(dpy, pop_win, gc, vis, depth, NULL, all_items, all_cnt, switches, switch_cnt,
                                           eff_is_day, pop_mode, edit_nwid);
                        }
                        fprintf(stderr, "[plaidbox-statusbar] CC pill tapped (%d,%d) -> pop_open=%d\n", tap_x, tap_y, pop_open);
                        fflush(stderr);
                    } else {
                        int idx = sg->item_idx;
                        if (pop_open && pop_mode != POP_MODE_SWITCHES && sel_item == idx) {
                            pop_open = 0;
                            pop_mode = POP_MODE_ITEM_STATUS;
                            XUnmapWindow(dpy, pop_win);
                        } else if (idx >= 0 && idx < item_cnt) {
                            sel_item = idx;
                            pop_open = 1;
                            pop_mode = POP_MODE_ITEM_STATUS;
                            compute_pop_dims(pop_mode, switch_cnt, all_cnt, &cur_pop_w, &cur_pop_h);
                            cur_pop_x = compute_pop_x_for_seg(cur_pill_x, sg->x0, sg->x1, cur_pop_w, scr_w);
                            XMoveResizeWindow(dpy, pop_win, cur_pop_x, POP_Y, (unsigned int)cur_pop_w, (unsigned int)cur_pop_h);
                            XMapRaised(dpy, pop_win);
                            render_popover(dpy, pop_win, gc, vis, depth, &vis_items[sel_item], all_items, all_cnt, switches, switch_cnt,
                                           eff_is_day, pop_mode, edit_nwid);
                        }
                        fprintf(stderr, "[plaidbox-statusbar] item[%d] pill tapped (%d,%d) -> pop_open=%d\n", idx, tap_x, tap_y, pop_open);
                        fflush(stderr);
                    }
                    render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                    XFlush(dpy);
                }
            } else if (hit_pop) {
                int rx = tap_x - cur_pop_x;
                int ry = tap_y - POP_Y;

                if (pop_mode == POP_MODE_SWITCHES) {
                    int sw_rows = switch_cnt > 0 ? switch_cnt : 1;
                    int cap_base_y = 56 + sw_rows * 64 + 30;
                    if (ry <= 48 && rx >= 324) {
                        pop_open = 0;
                        XUnmapWindow(dpy, pop_win);
                        render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                    &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                        XFlush(dpy);
                    } else if (ry >= 54 && ry < 56 + sw_rows * 64 && switch_cnt > 0) {
                        int row = (ry - 56) / 64;
                        if (row >= 0 && row < switch_cnt) {
                            switches[row].enabled = !switches[row].enabled;
                            active_sw = 0;
                            for (int k = 0; k < switch_cnt; k++) if (switches[k].enabled) active_sw++;
                            fprintf(stderr, "[plaidbox-statusbar] switch row[%d] (%s) toggled -> %d\n",
                                    row, switches[row].app_id, switches[row].enabled);
                            fflush(stderr);
                            spawn_ctl("switch-toggle", switches[row].app_id,
                                      switches[row].enabled ? "on" : "off");
                            render_popover(dpy, pop_win, gc, vis, depth, NULL, all_items, all_cnt, switches, switch_cnt,
                                           eff_is_day, pop_mode, edit_nwid);
                            render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                        &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                            XFlush(dpy);
                        }
                    } else if (all_cnt > 0 && ry >= cap_base_y) {
                        int crow = (ry - cap_base_y) / 54;
                        if (crow >= 0 && crow < all_cnt) {
                            all_items[crow].hidden = !all_items[crow].hidden;
                            fprintf(stderr, "[plaidbox-statusbar] capsule privacy[%d] (%s) hidden -> %d\n",
                                    crow, all_items[crow].app_id, all_items[crow].hidden);
                            fflush(stderr);
                            spawn_ctl("capsule-visibility", all_items[crow].app_id,
                                      all_items[crow].hidden ? "hide" : "show");
                            item_cnt = filter_visible_items(all_items, all_cnt, vis_items, MAX_ITEMS);
                            show_cc_fb = (switch_cnt == 0 && all_cnt > 0 && item_cnt == 0) ? 1 : 0;
                            render_popover(dpy, pop_win, gc, vis, depth, NULL, all_items, all_cnt, switches, switch_cnt,
                                           eff_is_day, pop_mode, edit_nwid);
                            render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                        &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                            XFlush(dpy);
                        }
                    }
                } else if (pop_mode == POP_MODE_ITEM_STATUS && sel_item >= 0 && sel_item < item_cnt) {
                    const StatusItem *it = &vis_items[sel_item];
                    int has_nwid = (strcmp(it->app_id, "zerotier.one") == 0 || it->nwid[0] != '\0');
                    if (ry >= 10 && ry <= 48 && rx >= cur_pop_w - 100 && rx <= cur_pop_w - 10) {
                        /* P1-3: One-tap privacy hide capsule from popover top-right */
                        char hid_id[64];
                        snprintf(hid_id, sizeof(hid_id), "%s", it->app_id);
                        fprintf(stderr, "[plaidbox-statusbar] one-tap hide capsule (%s)\n", hid_id);
                        fflush(stderr);
                        spawn_ctl("capsule-visibility", hid_id, "hide");
                        for (int k = 0; k < all_cnt; k++) {
                            if (strcmp(all_items[k].app_id, hid_id) == 0) all_items[k].hidden = 1;
                        }
                        item_cnt = filter_visible_items(all_items, all_cnt, vis_items, MAX_ITEMS);
                        show_cc_fb = (switch_cnt == 0 && all_cnt > 0 && item_cnt == 0) ? 1 : 0;
                        pop_open = 0;
                        pop_mode = POP_MODE_ITEM_STATUS;
                        XUnmapWindow(dpy, pop_win);
                        render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                    &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                        XFlush(dpy);
                    } else if (ry >= 166 && ry <= 216) {
                        if (has_nwid) {
                            if (rx >= 12 && rx <= 132) {
                                spawn_ctl("statusbar-action", it->app_id, "toggle");
                            } else if (rx >= 134 && rx <= 274) {
                                pop_mode = POP_MODE_ITEM_KEYPAD;
                                compute_pop_dims(pop_mode, switch_cnt, all_cnt, &cur_pop_w, &cur_pop_h);
                                snprintf(edit_nwid, sizeof(edit_nwid), "%s", it->nwid);
                                XMoveResizeWindow(dpy, pop_win, cur_pop_x, POP_Y, (unsigned int)cur_pop_w, (unsigned int)cur_pop_h);
                                render_popover(dpy, pop_win, gc, vis, depth, it, all_items, all_cnt, switches, switch_cnt,
                                               eff_is_day, pop_mode, edit_nwid);
                                XFlush(dpy);
                            } else if (rx >= 276 && rx <= cur_pop_w - 10) {
                                pop_open = 0; XUnmapWindow(dpy, pop_win);
                                render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                            &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                                XFlush(dpy);
                            }
                        } else {
                            if (rx >= 12 && rx <= 240) {
                                spawn_ctl("statusbar-action", it->app_id, "toggle");
                            } else if (rx >= 242 && rx <= cur_pop_w - 10) {
                                pop_open = 0; XUnmapWindow(dpy, pop_win);
                                render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                            &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                                XFlush(dpy);
                            }
                        }
                    }
                } else if (pop_mode == POP_MODE_ITEM_KEYPAD && sel_item >= 0 && sel_item < item_cnt) {
                    const StatusItem *it = &vis_items[sel_item];
                    if (ry >= 100 && ry <= 298 && rx >= 14 && rx <= cur_pop_w - 14) {
                        int r = (ry - 102) / 50, c = (rx - 16) / 70;
                        if (r >= 0 && r < 4 && c >= 0 && c < 5) {
                            size_t elen = strlen(edit_nwid);
                            if (r == 0 && c == 4) { if (elen > 0) edit_nwid[elen - 1] = '\0'; }
                            else if (r == 1 && c == 4) { edit_nwid[0] = '\0'; }
                            else if (r == 3 && c == 3) { snprintf(edit_nwid, sizeof(edit_nwid), "8056c2e21c000001"); }
                            else if (r == 3 && c == 4) { snprintf(edit_nwid, sizeof(edit_nwid), "%s", it->nwid); }
                            else {
                                const char *kl = KEYPAD_LABELS[r][c];
                                if (kl[0] && kl[1] == '\0' && elen < 16) {
                                    edit_nwid[elen] = kl[0]; edit_nwid[elen + 1] = '\0';
                                }
                            }
                            render_popover(dpy, pop_win, gc, vis, depth, it, all_items, all_cnt, switches, switch_cnt,
                                           eff_is_day, pop_mode, edit_nwid);
                            XFlush(dpy);
                        }
                    } else if (ry >= 306 && ry <= 358) {
                        if (rx >= 14 && rx <= 122) {
                            pop_mode = POP_MODE_ITEM_STATUS;
                            compute_pop_dims(pop_mode, switch_cnt, all_cnt, &cur_pop_w, &cur_pop_h);
                            XMoveResizeWindow(dpy, pop_win, cur_pop_x, POP_Y, (unsigned int)cur_pop_w, (unsigned int)cur_pop_h);
                            render_popover(dpy, pop_win, gc, vis, depth, it, all_items, all_cnt, switches, switch_cnt,
                                           eff_is_day, pop_mode, edit_nwid);
                            XFlush(dpy);
                        } else if (rx >= 126 && rx <= cur_pop_w - 14 && strlen(edit_nwid) == 16) {
                            char act[40];
                            snprintf(act, sizeof(act), "join-%s", edit_nwid);
                            spawn_ctl("statusbar-action", it->app_id, act);
                            pop_mode = POP_MODE_ITEM_STATUS;
                            compute_pop_dims(pop_mode, switch_cnt, all_cnt, &cur_pop_w, &cur_pop_h);
                            XMoveResizeWindow(dpy, pop_win, cur_pop_x, POP_Y, (unsigned int)cur_pop_w, (unsigned int)cur_pop_h);
                            render_popover(dpy, pop_win, gc, vis, depth, it, all_items, all_cnt, switches, switch_cnt,
                                           eff_is_day, pop_mode, edit_nwid);
                            XFlush(dpy);
                        }
                    }
                }
            } else if (pop_open) {
                pop_open = 0; pop_mode = POP_MODE_ITEM_STATUS;
                XUnmapWindow(dpy, pop_win);
                render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                            &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                XFlush(dpy);
            }
        }

        /* Mutual Watchdog: auto-heal appstore-daemon if it crashes or gets OOM-killed */
        if ((tnow - boot_ms) >= 6000 && tnow - last_dm_wd_ms >= 3000) {
            last_dm_wd_ms = tnow;
            if (access("/run/appstore/merged-webapps/appstore.hub", F_OK) == 0 &&
                access("/run/appstore/bin/appstore-daemon", X_OK) == 0) {
                int dfd = open("/run/appstore/daemon.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0644);
                if (dfd >= 0) {
                    if (flock(dfd, LOCK_EX | LOCK_NB) == 0) {
                        flock(dfd, LOCK_UN);
                        close(dfd);
                        if (tnow >= dm_next_retry_ms && dm_streak < 8) {
                            int planned = is_planned_lifecycle_transition_ms(tnow, boot_ms);
                            fprintf(stderr, "[plaidbox-statusbar] watchdog: appstore-daemon offline, respawning (streak=%d planned=%d)\n", dm_streak, planned);
                            fflush(stderr);
                            spawn_ctl("ensure-daemon", "", "");
                            if (planned) {
                                dm_next_retry_ms = tnow + 3000ULL;
                            } else {
                                if (!dm_reported) {
                                    dm_reported = 1;
                                    spawn_ctl("report-auto-error", "daemon-crash", "appstore.daemon");
                                }
                                int shift = dm_streak > 3 ? 3 : dm_streak;
                                dm_next_retry_ms = tnow + (uint64_t)(3000 << shift);
                                dm_streak++;
                            }
                        }
                    } else {
                        close(dfd);
                        dm_reported = 0;
                        if (dm_streak > 0 && tnow >= dm_next_retry_ms + 6000) dm_streak = 0;
                    }
                }
            }
        }

        /* Periodic status, switches, UI prefs, theme & collision-avoidance scan (350ms) */
        if (force_redraw || (tnow - last_poll_ms >= 350)) {
            last_poll_ms = tnow;
            load_ui_prefs(&prefs);
            if (g_lang_en != prefs.is_en) {
                g_lang_en = prefs.is_en;
                memset(g_item_w_cache, 0, sizeof(g_item_w_cache));
                force_redraw = 1;
            }
            all_cnt = load_items(all_items, MAX_ITEMS);
            for (int k = 0; k < all_cnt; k++) {
                all_items[k].hidden = is_capsule_hidden(&prefs, all_items[k].app_id);
            }
            item_cnt = filter_visible_items(all_items, all_cnt, vis_items, MAX_ITEMS);
            switch_cnt = load_switches(switches, MAX_SWITCHES);
            active_sw = 0;
            for (int k = 0; k < switch_cnt; k++) if (switches[k].enabled) active_sw++;
            show_cc_fb = (switch_cnt == 0 && all_cnt > 0 && item_cnt == 0) ? 1 : 0;
            if (sel_item >= item_cnt) sel_item = 0;

            if (item_cnt == 0 && switch_cnt == 0 && !show_cc_fb) {
                if (pop_open) { pop_open = 0; XUnmapWindow(dpy, pop_win); }
                if (pill_mapped) { pill_mapped = 0; XUnmapWindow(dpy, pill_win); XFlush(dpy); }
                last_render_sig = 0;
                force_redraw = 0;
            } else {
                uint64_t data_sig = 1469598103934665603ULL;
                data_sig = fnv1a_str(data_sig, prefs.theme_mode);
                data_sig = fnv1a_i32(data_sig, g_lang_en);
                data_sig = fnv1a_i32(data_sig, item_cnt);
                data_sig = fnv1a_i32(data_sig, all_cnt);
                data_sig = fnv1a_i32(data_sig, switch_cnt);
                data_sig = fnv1a_i32(data_sig, active_sw);
                data_sig = fnv1a_i32(data_sig, show_cc_fb);
                data_sig = fnv1a_i32(data_sig, pop_open);
                data_sig = fnv1a_i32(data_sig, pop_mode);
                data_sig = fnv1a_i32(data_sig, sel_item);
                if (pop_open && pop_mode == POP_MODE_ITEM_KEYPAD) {
                    data_sig = fnv1a_str(data_sig, edit_nwid);
                }
                for (int k = 0; k < all_cnt; k++) {
                    data_sig = fnv1a_str(data_sig, all_items[k].app_id);
                    data_sig = fnv1a_str(data_sig, all_items[k].label);
                    data_sig = fnv1a_str(data_sig, all_items[k].detail);
                    data_sig = fnv1a_str(data_sig, all_items[k].title);
                    data_sig = fnv1a_str(data_sig, all_items[k].subtitle);
                    data_sig = fnv1a_str(data_sig, all_items[k].nwid);
                    data_sig = fnv1a_str(data_sig, all_items[k].dot);
                    data_sig = fnv1a_str(data_sig, all_items[k].theme);
                    data_sig = fnv1a_str(data_sig, all_items[k].display_mode);
                    data_sig = fnv1a_str(data_sig, all_items[k].anchor);
                    data_sig = fnv1a_str(data_sig, all_items[k].bg_color);
                    data_sig = fnv1a_str(data_sig, all_items[k].text_color);
                    data_sig = fnv1a_str(data_sig, all_items[k].border_color);
                    data_sig = fnv1a_i32(data_sig, all_items[k].radius);
                    data_sig = fnv1a_i32(data_sig, all_items[k].show_dot);
                    data_sig = fnv1a_i32(data_sig, all_items[k].online);
                    data_sig = fnv1a_i32(data_sig, all_items[k].hidden);
                }
                for (int k = 0; k < switch_cnt; k++) {
                    data_sig = fnv1a_str(data_sig, switches[k].app_id);
                    data_sig = fnv1a_str(data_sig, switches[k].title);
                    data_sig = fnv1a_str(data_sig, switches[k].subtitle);
                    data_sig = fnv1a_i32(data_sig, switches[k].enabled);
                }

                int data_changed = (data_sig != last_data_sig);
                int need_ximg = force_redraw || !pill_mapped || data_changed ||
                                (last_ximg_ms == 0) || (tnow - last_ximg_ms >= 1000) ||
                                (access(OBSTACLE_SIM, F_OK) == 0);
                int geom_changed = 0;

                if (need_ximg) {
                    last_ximg_ms = tnow;
                    PlacementResult pl;
                    scan_topbar_and_place(dpy, root, pill_win, pop_win, &qs, scr_w,
                                          vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                          cur_pill_x, cur_pill_w, pill_mapped, &pl);
                    if (!pl.visible) {
                        if (pop_open) { pop_open = 0; XUnmapWindow(dpy, pop_win); }
                        if (pill_mapped) { pill_mapped = 0; XUnmapWindow(dpy, pill_win); XFlush(dpy); }
                        last_render_sig = 0;
                        force_redraw = 0;
                        continue;
                    }

                    int veh_day = 1, luma = 223;
                    eff_is_day = resolve_effective_is_day(&prefs, pl.avg_bg, &veh_day, &luma);
                    write_vehicle_theme_if_changed(pl.avg_bg, veh_day, luma);

                    if (pill_mapped && abs(pl.x - cur_pill_x) < 6 && pl.w == cur_pill_w) pl.x = cur_pill_x;
                    if (pl.x != cur_pill_x || pl.w != cur_pill_w) {
                        fprintf(stderr, "[plaidbox-statusbar] layout reflow: x=%d->%d w=%d->%d sw=%d/%d vis=%d/%d theme=%s(%s) mode=%s\n",
                                cur_pill_x, pl.x, cur_pill_w, pl.w, active_sw, switch_cnt, item_cnt, all_cnt,
                                prefs.theme_mode, eff_is_day ? "day" : "night",
                                pl.eff_mode[0] ? pl.eff_mode : "auto");
                        fflush(stderr);
                        cur_pill_x = pl.x; cur_pill_w = pl.w;
                        XMoveResizeWindow(dpy, pill_win, cur_pill_x, PILL_Y, (unsigned int)cur_pill_w, PILL_H);
                        geom_changed = 1;
                    }
                    if (!geom_changed && !data_changed && last_pl.seg_cnt > 0 &&
                        pl.x == last_pl.x && pl.w == last_pl.w &&
                        strcmp(pl.eff_mode, last_pl.eff_mode) == 0) {
                        pl.seg_cnt = last_pl.seg_cnt;
                        memcpy(pl.segs, last_pl.segs, sizeof(pl.segs));
                    }
                    last_pl = pl;
                }

                /* Resize popover dynamically if switch_cnt or all_cnt changed while open */
                if (pop_open) {
                    if (pop_mode != POP_MODE_SWITCHES && item_cnt == 0) {
                        pop_open = 0;
                        XUnmapWindow(dpy, pop_win);
                        geom_changed = 1;
                    } else {
                        int nw = 0, nh = 0;
                        compute_pop_dims(pop_mode, switch_cnt, all_cnt, &nw, &nh);
                        if (nw != cur_pop_w || nh != cur_pop_h) {
                            cur_pop_w = nw; cur_pop_h = nh;
                            XMoveResizeWindow(dpy, pop_win, cur_pop_x, POP_Y, (unsigned int)cur_pop_w, (unsigned int)cur_pop_h);
                            geom_changed = 1;
                        }
                    }
                }

                uint64_t render_sig = data_sig;
                render_sig = fnv1a_i32(render_sig, last_pl.x);
                render_sig = fnv1a_i32(render_sig, last_pl.w);
                render_sig = fnv1a_i32(render_sig, (int)last_pl.avg_bg);
                render_sig = fnv1a_i32(render_sig, last_pl.has_underlay);
                render_sig = fnv1a_str(render_sig, last_pl.eff_mode);
                render_sig = fnv1a_i32(render_sig, eff_is_day);
                if (last_pl.has_underlay && last_pl.w > 0) {
                    int n_px = last_pl.w * PILL_H;
                    for (int p = 0; p < n_px; p += 19) {
                        render_sig = fnv1a_i32(render_sig, (int)last_pl.underlay[p]);
                    }
                }

                int did_x_work = 0;
                int newly_mapped = 0;
                if (!pill_mapped) {
                    pill_mapped = 1;
                    XMapRaised(dpy, pill_win);
                    last_raise_ms = tnow;
                    newly_mapped = 1;
                    did_x_work = 1;
                } else if (force_redraw || geom_changed || (tnow - last_raise_ms >= 5000)) {
                    XRaiseWindow(dpy, pill_win);
                    last_raise_ms = tnow;
                    did_x_work = 1;
                }

                if (force_redraw || newly_mapped || geom_changed || last_pl.seg_cnt == 0 || render_sig != last_render_sig) {
                    render_pill(dpy, pill_win, gc, vis, depth, vis_items, item_cnt, switch_cnt, active_sw, show_cc_fb,
                                &last_pl, eff_is_day, pop_open, pop_mode, sel_item);
                    if (pop_open) {
                        XRaiseWindow(dpy, pop_win);
                        const StatusItem *si = (sel_item >= 0 && sel_item < item_cnt) ? &vis_items[sel_item] : NULL;
                        render_popover(dpy, pop_win, gc, vis, depth, si, all_items, all_cnt, switches, switch_cnt,
                                       eff_is_day, pop_mode, edit_nwid);
                    }
                    did_x_work = 1;
                } else if (pop_open && (tnow - last_raise_ms < 50)) {
                    XRaiseWindow(dpy, pop_win);
                    did_x_work = 1;
                }

                if (did_x_work) XFlush(dpy);
                last_data_sig = data_sig;
                last_render_sig = render_sig;
                force_redraw = 0;
            }
        }
    }

    mark_lifecycle_transition();
    qtcar_release(dpy, &qs);
    touch_close(&tr);
    XFreeGC(dpy, gc);
    XDestroyWindow(dpy, pop_win);
    XDestroyWindow(dpy, pill_win);
    XCloseDisplay(dpy);
    return 0;
}
