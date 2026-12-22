/*
 * appstore-daemon v2.1 — Zero-Patch Multi-Source, Privileged Bridge, Async Jobs & Self-Upgrade Backend
 *                        for PlaidBox (Tesla INFOZ 3rd-Party AppStore)
 *
 * Pure C11 + POSIX sockets + Linux setns(CLONE_NEWNET). Zero Python / external runtime deps.
 * Strictly avoids C23 GLIBC_2.38 redirects (sscanf/strtol/strtoul) for real-car GLIBC <= 2.34 compatibility.
 *
 * Architecture:
 *   - Runs in host mount & network namespaces (so fork/exec -> appstore-ctl.sh has host mounts & curl).
 *   - Listens on 127.0.0.1:49509 in THREE network namespaces simultaneously:
 *       1) Host netns (SSH / local CLI / watchdog healthcheck)
 *       2) /var/run/netns/chromium-nointernet (appstore.hub & L1 offline WebApps)
 *       3) /var/run/netns/chromium            (L2/L3/L4 online WebApps calling Host Bridge API)
 *   - Temporary Phone QR LAN-Drop Pairing listener on 0.0.0.0:49510:
 *       Closed by default; opened for 120 seconds on POST /api/v2/pair/start with 128-bit random token.
 *   - Passes JSON bodies via 0600 temp file under /run/appstore/ to appstore-ctl.sh via execve("/bin/bash", ...)
 *     (never system()), eliminating shell injection.
 *   - Atomic Hot Self-Upgrade: runs prepare-self-update (with --self-test), returns HTTP 200 to UI, then
 *     spawns a setsid() detached child running commit-self-update with a 5-second rollback watchdog.
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef APPSTORE_VERSION
#define APPSTORE_VERSION "2.9.2"
#endif

#define APPSTORE_PORT 49509
#define APPSTORE_PAIR_PORT 49510
#define MAX_API_WORKERS 16
#define CTL_TIMEOUT_DEFAULT_MS 45000
#define CTL_TIMEOUT_LONG_MS 90000
#define CTL_SCRIPT "/opt/games/usr/appstore/bin/appstore-ctl.sh"
#define NETNS_DIR "/var/run/netns"
#define MAX_NETNS_WATCHERS 24
#define PAIR_UPLOAD_PATH "/run/appstore/pair-upload.tpkg.tar.gz"
#define MAX_REQ_BYTES 131072
#define MAX_OUT_BYTES 524288
#define MAX_UPLOAD_BYTES (32 * 1024 * 1024)

static volatile sig_atomic_t g_running = 1;

/* Concurrency & Temporary LAN-Drop pairing state */
static pthread_mutex_t g_worker_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_active_workers = 0;

static pthread_mutex_t g_pair_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_pair_fd = -1;
static char g_pair_token[40] = {0};
static time_t g_pair_expiry = 0;
static char g_pair_url[256] = {0};
static char g_pair_bound_ip[64] = {0};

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

static void reset_child_signals_and_oom(void) {
    signal(SIGPIPE, SIG_DFL);
    signal(SIGTERM, SIG_DFL);
    signal(SIGINT, SIG_DFL);
    signal(SIGCHLD, SIG_DFL);
    int ofd = open("/proc/self/oom_score_adj", O_WRONLY | O_CLOEXEC);
    if (ofd >= 0) {
        ssize_t _w = write(ofd, "0\n", 2);
        (void)_w;
        close(ofd);
    }
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000ULL);
}

static void handle_sig(int s) {
    (void)s;
    g_running = 0;
}

static int valid_token_ident(const char *s, size_t maxlen) {
    if (!s || !*s) return 0;
    size_t len = strlen(s);
    if (len < 1 || len > maxlen) return 0;
    if (strstr(s, "..") != NULL) return 0;
    for (size_t i = 0; i < len; i++) {
        char c = s[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-')) {
            return 0;
        }
    }
    return 1;
}

static int consttime_eq(const char *a, const char *b) {
    if (!a || !b) return 0;
    size_t la = strlen(a), lb = strlen(b);
    if (la == 0 || la != lb) return 0;
    unsigned char diff = 0;
    for (size_t i = 0; i < la; i++) {
        diff |= (unsigned char)(a[i] ^ b[i]);
    }
    return diff == 0;
}

static long parse_dec_long(const char *s) {
    if (!s) return 0;
    while (*s == ' ' || *s == '\t') s++;
    long v = 0;
    while (*s >= '0' && *s <= '9') {
        if (v > 100000000L) break;
        v = v * 10 + (*s - '0');
        s++;
    }
    return v;
}

static int create_listener(uint32_t bind_ip_host_order, uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(bind_ip_host_order);
    addr.sin_port = htons(port);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 64) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int send_fd_over_unix(int sock, int fd_to_send) {
    char dummy = 'F';
    struct iovec iov = { .iov_base = &dummy, .iov_len = 1 };
    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } u;
    memset(&u, 0, sizeof(u));
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = u.buf;
    msg.msg_controllen = sizeof(u.buf);
    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
    cm->cmsg_level = SOL_SOCKET;
    cm->cmsg_type = SCM_RIGHTS;
    cm->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cm), &fd_to_send, sizeof(int));
    return sendmsg(sock, &msg, MSG_NOSIGNAL) >= 0 ? 0 : -1;
}

static int recv_fd_over_unix(int sock) {
    struct pollfd pfd = { .fd = sock, .events = POLLIN, .revents = 0 };
    if (poll(&pfd, 1, 2000) <= 0) return -1;
    char dummy = 0;
    struct iovec iov = { .iov_base = &dummy, .iov_len = 1 };
    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } u;
    memset(&u, 0, sizeof(u));
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = u.buf;
    msg.msg_controllen = sizeof(u.buf);
    if (recvmsg(sock, &msg, MSG_CMSG_CLOEXEC) <= 0) return -1;
    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
    if (!cm || cm->cmsg_level != SOL_SOCKET || cm->cmsg_type != SCM_RIGHTS) return -1;
    int rfd = -1;
    memcpy(&rfd, CMSG_DATA(cm), sizeof(int));
    return rfd;
}

/* Race-free netns bind via fork + setns + SCM_RIGHTS so parent NEVER leaves host netns */
static int create_netns_listener(const char *netns_path, uint16_t port) {
    int target_fd = open(netns_path, O_RDONLY | O_CLOEXEC);
    if (target_fd < 0) return -1;
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0, sv) < 0) {
        close(target_fd);
        return -1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        close(sv[0]);
        close(sv[1]);
        close(target_fd);
        return -1;
    }
    if (pid == 0) {
        close(sv[0]);
        if (setns(target_fd, CLONE_NEWNET) == 0) {
            int lfd = create_listener(INADDR_LOOPBACK, port);
            if (lfd >= 0) {
                (void)send_fd_over_unix(sv[1], lfd);
                close(lfd);
            }
        }
        close(sv[1]);
        close(target_fd);
        _exit(0);
    }
    close(sv[1]);
    close(target_fd);
    int lfd = recv_fd_over_unix(sv[0]);
    close(sv[0]);
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return lfd;
}

typedef struct {
    char path[96];
    int fd;
    dev_t dev;
    ino_t ino;
    int seen;
} NetnsWatcher;

static void refresh_netns_watcher(NetnsWatcher *w) {
    struct stat st;
    if (w->path[0] && stat(w->path, &st) == 0) {
        if (w->fd < 0 || st.st_dev != w->dev || st.st_ino != w->ino) {
            if (w->fd >= 0) {
                close(w->fd);
                w->fd = -1;
            }
            int nfd = create_netns_listener(w->path, APPSTORE_PORT);
            if (nfd >= 0) {
                w->fd = nfd;
                w->dev = st.st_dev;
                w->ino = st.st_ino;
                fprintf(stderr, "[appstore-daemon] attached :%d in %s (ino=%lu)\n",
                        APPSTORE_PORT, w->path, (unsigned long)w->ino);
                fflush(stderr);
            }
        }
    } else if (w->fd >= 0) {
        close(w->fd);
        w->fd = -1;
        w->dev = 0;
        w->ino = 0;
    }
}

static void refresh_all_netns_watchers(NetnsWatcher watchers[MAX_NETNS_WATCHERS]) {
    for (int i = 0; i < MAX_NETNS_WATCHERS; i++) watchers[i].seen = 0;

    DIR *d = opendir(NETNS_DIR);
    if (d) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strncmp(de->d_name, "chromium", 8) != 0) continue;
            size_t nlen = strlen(de->d_name);
            if (nlen == 0 || nlen >= 70 || strchr(de->d_name, '/') != NULL || strstr(de->d_name, "..") != NULL) continue;
            char full[96];
            int plen = snprintf(full, sizeof(full), "%s/%s", NETNS_DIR, de->d_name);
            if (plen <= 0 || (size_t)plen >= sizeof(full)) continue;

            int slot = -1;
            int free_slot = -1;
            for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
                if (watchers[i].path[0] && strcmp(watchers[i].path, full) == 0) {
                    slot = i;
                    break;
                }
                if (free_slot < 0 && watchers[i].path[0] == '\0' && watchers[i].fd < 0) {
                    free_slot = i;
                }
            }
            if (slot < 0) {
                if (free_slot < 0) continue;
                slot = free_slot;
                snprintf(watchers[slot].path, sizeof(watchers[slot].path), "%s", full);
                watchers[slot].fd = -1;
                watchers[slot].dev = 0;
                watchers[slot].ino = 0;
            }
            watchers[slot].seen = 1;
            refresh_netns_watcher(&watchers[slot]);
        }
        closedir(d);
    }

    for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
        if (!watchers[i].seen && (watchers[i].fd >= 0 || watchers[i].path[0])) {
            if (watchers[i].fd >= 0) close(watchers[i].fd);
            watchers[i].fd = -1;
            watchers[i].dev = 0;
            watchers[i].ino = 0;
            watchers[i].path[0] = '\0';
        }
    }
}

static int run_ctl_timeout(char *const argv[], char *outbuf, size_t outcap, int timeout_ms) {
    int out_pipe[2], err_pipe[2];
    if (pipe2(out_pipe, O_CLOEXEC | O_NONBLOCK) < 0) return -1;
    if (pipe2(err_pipe, O_CLOEXEC | O_NONBLOCK) < 0) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);
        return -1;
    }
    if (pid == 0) {
        setpgid(0, 0);
        reset_child_signals_and_oom();
        close(out_pipe[0]);
        close(err_pipe[0]);
        int fl1 = fcntl(out_pipe[1], F_GETFL, 0);
        if (fl1 >= 0) fcntl(out_pipe[1], F_SETFL, fl1 & ~O_NONBLOCK);
        int fl2 = fcntl(err_pipe[1], F_GETFL, 0);
        if (fl2 >= 0) fcntl(err_pipe[1], F_SETFL, fl2 & ~O_NONBLOCK);
        dup2(out_pipe[1], STDOUT_FILENO);
        dup2(err_pipe[1], STDERR_FILENO);
        close(out_pipe[1]);
        close(err_pipe[1]);
        char *envp[] = {
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "HOME=/root",
            "APPSTORE_DAEMON_VERSION=" APPSTORE_VERSION,
            NULL
        };
        execve("/bin/bash", argv, envp);
        _exit(127);
    }

    close(out_pipe[1]);
    close(err_pipe[1]);
    if (outbuf && outcap > 0) outbuf[0] = '\0';

    char errbuf[4096];
    errbuf[0] = '\0';
    size_t out_len = 0, err_len = 0;
    int out_open = 1, err_open = 1, timed_out = 0;
    uint64_t deadline = monotonic_ms() + (uint64_t)(timeout_ms > 1000 ? timeout_ms : CTL_TIMEOUT_DEFAULT_MS);

    while (out_open || err_open) {
        uint64_t now = monotonic_ms();
        if (now >= deadline) {
            timed_out = 1;
            break;
        }
        int rem_ms = (int)(deadline - now);
        if (rem_ms > 500) rem_ms = 500;

        struct pollfd pfds[2];
        int map[2];
        int nfds = 0;
        if (out_open) {
            pfds[nfds].fd = out_pipe[0];
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            map[nfds++] = 0;
        }
        if (err_open) {
            pfds[nfds].fd = err_pipe[0];
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            map[nfds++] = 1;
        }
        int pr = poll(pfds, (nfds_t)nfds, rem_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) {
            int wst = 0;
            if (waitpid(pid, &wst, WNOHANG) == pid) {
                /* Child exited; drain remaining buffered bytes without blocking on leaked grandchild FDs */
                char scratch[1024];
                while (out_open) {
                    ssize_t n = read(out_pipe[0], scratch, sizeof(scratch));
                    if (n > 0 && outbuf && outcap > 1 && out_len < outcap - 1) {
                        size_t cp = (size_t)n;
                        if (out_len + cp >= outcap) cp = outcap - 1 - out_len;
                        memcpy(outbuf + out_len, scratch, cp);
                        out_len += cp;
                        outbuf[out_len] = '\0';
                    } else break;
                }
                while (err_open) {
                    ssize_t n = read(err_pipe[0], scratch, sizeof(scratch));
                    if (n > 0 && err_len < sizeof(errbuf) - 1) {
                        size_t cp = (size_t)n;
                        if (err_len + cp >= sizeof(errbuf)) cp = sizeof(errbuf) - 1 - err_len;
                        memcpy(errbuf + err_len, scratch, cp);
                        err_len += cp;
                        errbuf[err_len] = '\0';
                    } else break;
                }
                close(out_pipe[0]);
                close(err_pipe[0]);
                if (err_len > 0) {
                    fprintf(stderr, "[appstore-daemon] ctl(%s) stderr: %.240s\n", argv[2] ? argv[2] : "?", errbuf);
                    fflush(stderr);
                }
                int rc = WIFEXITED(wst) ? WEXITSTATUS(wst) : 1;
                if (rc != 0 && outbuf && outcap > 1 && out_len == 0 && err_len > 0) {
                    snprintf(outbuf, outcap, "%s", errbuf);
                }
                return rc;
            }
            continue;
        }
        for (int i = 0; i < nfds; i++) {
            if (!(pfds[i].revents & (POLLIN | POLLHUP | POLLERR))) continue;
            if (map[i] == 0) {
                char scratch[4096];
                ssize_t n = read(out_pipe[0], scratch, sizeof(scratch));
                if (n > 0) {
                    if (outbuf && outcap > 1 && out_len < outcap - 1) {
                        size_t cp = (size_t)n;
                        if (out_len + cp >= outcap) cp = outcap - 1 - out_len;
                        memcpy(outbuf + out_len, scratch, cp);
                        out_len += cp;
                        outbuf[out_len] = '\0';
                    }
                } else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) {
                    out_open = 0;
                }
            } else {
                char scratch[1024];
                ssize_t n = read(err_pipe[0], scratch, sizeof(scratch));
                if (n > 0) {
                    if (err_len < sizeof(errbuf) - 1) {
                        size_t cp = (size_t)n;
                        if (err_len + cp >= sizeof(errbuf)) cp = sizeof(errbuf) - 1 - err_len;
                        memcpy(errbuf + err_len, scratch, cp);
                        err_len += cp;
                        errbuf[err_len] = '\0';
                    }
                } else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) {
                    err_open = 0;
                }
            }
        }
    }

    close(out_pipe[0]);
    close(err_pipe[0]);

    if (timed_out) {
        fprintf(stderr, "[appstore-daemon] TIMEOUT (%dms) killing ctl(%s) pgid=%d\n",
                timeout_ms, argv[2] ? argv[2] : "?", (int)pid);
        fflush(stderr);
        kill(-pid, SIGKILL);
        kill(pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        if (outbuf && outcap > 1) {
            snprintf(outbuf, outcap, "{\"ok\":false,\"message\":\"后台命令执行超时 (%ds)，已自动保护并重置\"}", timeout_ms / 1000);
        }
        return 124;
    }

    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (err_len > 0) {
        fprintf(stderr, "[appstore-daemon] ctl(%s) stderr: %.240s\n", argv[2] ? argv[2] : "?", errbuf);
        fflush(stderr);
    }
    int rc = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
    if (rc != 0 && outbuf && outcap > 1 && out_len == 0 && err_len > 0) {
        snprintf(outbuf, outcap, "%s", errbuf);
    }
    return rc;
}

static int run_ctl(char *const argv[], char *outbuf, size_t outcap) {
    return run_ctl_timeout(argv, outbuf, outcap, CTL_TIMEOUT_DEFAULT_MS);
}

static void spawn_detached_ctl(const char *cmd, const char *arg1, unsigned int delay_us) {
    pid_t pid = fork();
    if (pid == 0) {
        if (fork() == 0) {
            setsid();
            reset_child_signals_and_oom();
            int devnull = open("/dev/null", O_RDWR);
            if (devnull >= 0) {
                dup2(devnull, STDIN_FILENO);
                if (devnull > 2) close(devnull);
            }
            int logfd = open("/var/log/appstore-detached.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
            if (logfd >= 0) {
                dup2(logfd, STDOUT_FILENO);
                dup2(logfd, STDERR_FILENO);
                if (logfd > 2) close(logfd);
            }
            if (delay_us > 0) usleep(delay_us);
            char *argv[5];
            argv[0] = "bash";
            argv[1] = CTL_SCRIPT;
            argv[2] = (char *)cmd;
            argv[3] = (char *)arg1;
            argv[4] = NULL;
            char *envp[] = {
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "HOME=/root",
                "APPSTORE_DAEMON_VERSION=" APPSTORE_VERSION,
                NULL
            };
            execve("/bin/bash", argv, envp);
            _exit(127);
        }
        _exit(0);
    } else if (pid > 0) {
        waitpid(pid, NULL, 0);
    }
}

static void json_escape(const char *src, char *dst, size_t dstcap) {
    size_t j = 0;
    for (size_t i = 0; src && src[i] && j + 6 < dstcap; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            dst[j++] = '\\';
            dst[j++] = (char)c;
        } else if (c == '\n') {
            dst[j++] = '\\';
            dst[j++] = 'n';
        } else if (c == '\r') {
            continue;
        } else if (c == '\t') {
            dst[j++] = ' ';
        } else if (c < 0x20) {
            continue;
        } else {
            dst[j++] = (char)c;
        }
    }
    dst[j] = '\0';
}

static void write_all(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, MSG_NOSIGNAL);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            usleep(1000);
        } else {
            break;
        }
    }
}

static void send_http(int fd, int status, const char *status_text, const char *ctype, const char *body) {
    size_t blen = body ? strlen(body) : 0;
    char hdr[1024];
    int hlen = snprintf(hdr, sizeof(hdr),
        "HTTP/1.1 %d %s\r\n"
        "Content-Type: %s\r\n"
        "Content-Length: %zu\r\n"
        "Access-Control-Allow-Origin: *\r\n"
        "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        "Access-Control-Allow-Headers: Content-Type, X-Filename\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n",
        status, status_text, ctype, blen);
    if (hlen > 0) write_all(fd, hdr, (size_t)hlen);
    if (blen > 0) write_all(fd, body, blen);
}

static int parse_req_line(const char *req, char *method, size_t mcap, char *path, size_t pcap) {
    const char *p = req;
    size_t i = 0;
    while (*p && *p != ' ' && *p != '\r' && *p != '\n' && i + 1 < mcap) method[i++] = *p++;
    method[i] = '\0';
    if (*p != ' ' || i == 0) return 0;
    while (*p == ' ') p++;
    size_t j = 0;
    while (*p && *p != ' ' && *p != '\r' && *p != '\n' && j + 1 < pcap) path[j++] = *p++;
    path[j] = '\0';
    return j > 0;
}

static int extract_query_param(const char *path, const char *key, char *out, size_t outcap) {
    const char *q = strchr(path, '?');
    if (!q) return 0;
    q++;
    size_t klen = strlen(key);
    while (*q) {
        if (strncmp(q, key, klen) == 0 && q[klen] == '=') {
            q += klen + 1;
            size_t i = 0;
            while (q[i] && q[i] != '&' && i + 1 < outcap) {
                out[i] = q[i];
                i++;
            }
            out[i] = '\0';
            return i > 0;
        }
        q = strchr(q, '&');
        if (!q) break;
        q++;
    }
    return 0;
}

static int extract_json_str(const char *json, const char *key, char *out, size_t outcap) {
    if (!json || !key) return 0;
    char needle[96];
    snprintf(needle, sizeof(needle), "\"%s\"", key);
    const char *k = strstr(json, needle);
    if (!k) return 0;
    const char *colon = strchr(k + strlen(needle), ':');
    if (!colon) return 0;
    const char *p = colon + 1;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (*p != '"') return 0;
    p++;
    size_t i = 0;
    while (*p && *p != '"' && i + 1 < outcap) {
        if (*p == '\\' && p[1]) p++;
        out[i++] = *p++;
    }
    out[i] = '\0';
    return i > 0;
}

static int write_temp_json(const char *body, size_t blen, char *path_out, size_t pcap) {
    snprintf(path_out, pcap, "/run/appstore/req.XXXXXX");
    int fd = mkstemp(path_out);
    if (fd < 0) return -1;
    fchmod(fd, 0600);
    if (body && blen > 0) {
        size_t off = 0;
        while (off < blen) {
            ssize_t w = write(fd, body + off, blen - off);
            if (w <= 0) break;
            off += (size_t)w;
        }
    } else {
        ssize_t nw = write(fd, "{}\n", 3);
        (void)nw;
    }
    close(fd);
    return 0;
}

static void send_ctl_json_resp(int cfd, int rc, const char *out) {
    int code = 200;
    const char *text = "OK";
    if (rc == 43) {
        code = 403;
        text = "Forbidden";
    } else if (rc == 49) {
        code = 409;
        text = "Conflict";
    } else if (rc != 0) {
        code = 400;
        text = "Bad Request";
    }
    const char *p = out;
    while (p && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) p++;
    if (p && (p[0] == '{' || p[0] == '[')) {
        send_http(cfd, code, text, "application/json", p);
    } else {
        char esc[4096], resp[4608];
        json_escape(out ? out : "", esc, sizeof(esc));
        snprintf(resp, sizeof(resp), "{\"ok\":%s,\"message\":\"%s\"}",
                 rc == 0 ? "true" : "false", esc);
        send_http(cfd, code, text, "application/json", resp);
    }
}

static void close_pair_session(void) {
    if (g_pair_fd >= 0) {
        close(g_pair_fd);
        g_pair_fd = -1;
    }
    memset(g_pair_token, 0, sizeof(g_pair_token));
    memset(g_pair_url, 0, sizeof(g_pair_url));
    memset(g_pair_bound_ip, 0, sizeof(g_pair_bound_ip));
    g_pair_expiry = 0;
}

static int start_pair_session(char *resp_out, size_t rcap) {
    close_pair_session();

    unsigned char rnd[16];
    int ufd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (ufd < 0 || read(ufd, rnd, sizeof(rnd)) != (ssize_t)sizeof(rnd)) {
        if (ufd >= 0) close(ufd);
        snprintf(resp_out, rcap, "{\"ok\":false,\"message\":\"urandom unavailable\"}");
        return -1;
    }
    close(ufd);
    static const char hex[] = "0123456789abcdef";
    for (int i = 0; i < 16; i++) {
        g_pair_token[i * 2] = hex[(rnd[i] >> 4) & 0xf];
        g_pair_token[i * 2 + 1] = hex[rnd[i] & 0xf];
    }
    g_pair_token[32] = '\0';

    g_pair_fd = create_listener(INADDR_ANY, APPSTORE_PAIR_PORT);
    if (g_pair_fd < 0) {
        close_pair_session();
        snprintf(resp_out, rcap, "{\"ok\":false,\"message\":\"failed to bind pairing port 49510\"}");
        return -1;
    }
    g_pair_expiry = time(NULL) + 120;

    char lan_ip[128] = "127.0.0.1";
    char ip_out[256] = {0};
    char *argv[] = { "bash", CTL_SCRIPT, "lan-ip", NULL };
    if (run_ctl(argv, ip_out, sizeof(ip_out)) == 0 && ip_out[0]) {
        size_t j = 0;
        for (size_t i = 0; ip_out[i] && ip_out[i] != '\n' && ip_out[i] != '\r' && j + 1 < sizeof(lan_ip); i++) {
            if ((ip_out[i] >= '0' && ip_out[i] <= '9') || ip_out[i] == '.') lan_ip[j++] = ip_out[i];
        }
        if (j > 0) lan_ip[j] = '\0';
    }

    snprintf(g_pair_url, sizeof(g_pair_url), "http://%s:%d/pair?t=%s",
             lan_ip, APPSTORE_PAIR_PORT, g_pair_token);
    snprintf(resp_out, rcap,
             "{\"ok\":true,\"active\":true,\"port\":%d,\"lan_ip\":\"%s\",\"token\":\"%s\",\"url\":\"%s\",\"expires_in\":120}",
             APPSTORE_PAIR_PORT, lan_ip, g_pair_token, g_pair_url);
    fprintf(stderr, "[appstore-daemon] LAN-Drop pairing opened on :%d for 120s (%s)\n",
            APPSTORE_PAIR_PORT, lan_ip);
    fflush(stderr);
    return 0;
}

static const char PAIR_MOBILE_HTML[] =
"<!DOCTYPE html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">"
"<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
"<title>PlaidBox 手机扫码投送 · 内网防劫持</title>"
"<style>"
"body{margin:0;padding:18px;background:#0a0f1d;color:#eef2ff;font-family:-apple-system,BlinkMacSystemFont,'PingFang SC',sans-serif;}"
".box{max-width:460px;margin:0 auto;background:#121a2f;border:1px solid rgba(255,255,255,.12);border-radius:20px;padding:20px;}"
"h1{margin:0 0 6px;font-size:19px;}p{margin:0 0 14px;color:#94a3b8;font-size:12.5px;line-height:1.5;}"
"label{display:block;font-size:12px;color:#cbd5e1;margin:12px 0 6px;}"
"input[type=text],input[type=file]{width:100%;box-sizing:border-box;padding:11px;border-radius:12px;border:1px solid rgba(255,255,255,.15);background:#090d19;color:#fff;font-size:14px;}"
"button{width:100%;margin-top:12px;padding:12px;border:none;border-radius:12px;background:linear-gradient(135deg,#3b82f6,#06b6d4);color:#fff;font-weight:700;font-size:15px;}"
".sep{height:1px;background:rgba(255,255,255,.1);margin:18px 0;}"
".sas{display:none;margin-top:14px;padding:14px;border-radius:14px;background:rgba(245,158,11,.15);border:1px solid rgba(251,191,36,.5);text-align:center;}"
".sas b{display:block;font-size:26px;letter-spacing:3px;color:#fcd34d;font-family:ui-monospace,monospace;margin:6px 0;}"
"#msg{margin-top:12px;padding:12px;border-radius:12px;background:#090d19;font-size:12.5px;color:#7dd3fc;display:none;white-space:pre-wrap;line-height:1.5;}"
"</style></head><body><div class=\"box\">"
"<h1>PlaidBox · 局域网安全投送</h1>"
"<p>已启用 IP 绑定 + 单次锁定 + 双屏 SAS 防掉包核验。上传后请核对下方 6 位核验码与车机屏幕一致再确认。</p>"
"<label>方式 1：粘贴自定义第三方软件源地址（index.json）</label>"
"<input id=\"url\" type=\"text\" placeholder=\"https://example.com/tesla-repo/index.json\">"
"<label>软件源备注名（可选）</label>"
"<input id=\"name\" type=\"text\" placeholder=\"例如：车友极客源\">"
"<button onclick=\"sendSource()\">推送软件源到车机</button>"
"<div class=\"sep\"></div>"
"<label>方式 2：上传本地离线包（.tpkg.tar.gz）</label>"
"<input id=\"pkg\" type=\"file\" accept=\".gz,.tgz\">"
"<button onclick=\"sendPkg()\">计算核验码并上传到车机</button>"
"<div class=\"sas\" id=\"sasBox\"><div>手机端双屏防篡改核验码（SAS）</div><b id=\"sasVal\">----</b><div style=\"font-size:11.5px;color:#fde68a;\">请确认车机屏幕显示完全一致的 6 位码后再点接收</div></div>"
"<div id=\"msg\"></div>"
"</div><script>"
"const tok=new URLSearchParams(location.search).get('t')||'';"
"const msg=document.getElementById('msg');"
"function show(t){msg.style.display='block';msg.textContent=t;}"
"function showSas(h){const c=(h.slice(0,4)+'-'+h.slice(4,6)).toUpperCase();document.getElementById('sasVal').textContent=c;document.getElementById('sasBox').style.display='block';return c;}"
"function sha256Hex(u8){"
"const K=[0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,"
"0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,"
"0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,"
"0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,"
"0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,"
"0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,"
"0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,"
"0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2];"
"let H=[0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19];"
"const l=u8.length,bl=((l+9+63)&~63),b=new Uint8Array(bl);b.set(u8);b[l]=0x80;"
"const dv=new DataView(b.buffer);dv.setUint32(bl-8,Math.floor(l/0x20000000),false);dv.setUint32(bl-4,(l<<3)>>>0,false);"
"const w=new Uint32Array(64);"
"const rr=(x,n)=>(x>>>n)|(x<<(32-n));"
"for(let o=0;o<bl;o+=64){"
"for(let i=0;i<16;i++)w[i]=dv.getUint32(o+i*4,false);"
"for(let i=16;i<64;i++){const s0=rr(w[i-15],7)^rr(w[i-15],18)^(w[i-15]>>>3),s1=rr(w[i-2],17)^rr(w[i-2],19)^(w[i-2]>>>10);w[i]=(w[i-16]+s0+w[i-7]+s1)>>>0;}"
"let[a,B,c,d,e,f,g,h]=H;"
"for(let i=0;i<64;i++){const S1=rr(e,6)^rr(e,11)^rr(e,25),ch=(e&f)^(~e&g),t1=(h+S1+ch+K[i]+w[i])>>>0,S0=rr(a,2)^rr(a,13)^rr(a,22),maj=(a&B)^(a&c)^(B&c),t2=(S0+maj)>>>0;h=g;g=f;f=e;e=(d+t1)>>>0;d=c;c=B;B=a;a=(t1+t2)>>>0;}"
"H=[H[0]+a,H[1]+B,H[2]+c,H[3]+d,H[4]+e,H[5]+f,H[6]+g,H[7]+h].map(x=>x>>>0);}"
"return H.map(x=>x.toString(16).padStart(8,'0')).join('');}"
"async function sendSource(){"
"const url=document.getElementById('url').value.trim(),name=document.getElementById('name').value.trim();"
"if(!url){show('请填写软件源 index.json 地址');return;}"
"const hx=sha256Hex(new TextEncoder().encode(url));showSas(hx);"
"show('正在推送到车机并校验...');"
"const r=await fetch('/pair/submit-source?t='+encodeURIComponent(tok),{method:'POST',headers:{'Content-Type':'application/json','X-Client-SHA256':hx},body:JSON.stringify({url,name})});"
"const d=await r.json();show(d.ok?'已推送到车机，请核对上方 6 位码并在车屏确认！\\n'+(d.message||''):('失败: '+(d.message||r.status)));}"
"async function sendPkg(){"
"const f=document.getElementById('pkg').files[0];if(!f){show('请先选择一个 .tpkg.tar.gz 文件');return;}"
"show('正在本地计算 SHA-256 防篡改核验码...');"
"const buf=await f.arrayBuffer(),u8=new Uint8Array(buf),hx=sha256Hex(u8),sas=showSas(hx);"
"show('正在上传 '+f.name+' ('+Math.round(f.size/1024)+' KB) · 核验码 '+sas+'...');"
"const r=await fetch('/pair/upload-pkg?t='+encodeURIComponent(tok),{method:'POST',headers:{'Content-Type':'application/octet-stream','X-Filename':f.name,'X-Client-SHA256':hx},body:buf});"
"const d=await r.json();show(d.ok?'上传并通过预检！请核对上方 6 位码并在车屏确认安装。\\n'+(d.message||''):('拦截/失败: '+(d.message||r.status)));}"
"</script></body></html>";

static void handle_pair_client(int cfd) {
    int fl = fcntl(cfd, F_GETFL, 0);
    if (fl >= 0) fcntl(cfd, F_SETFL, fl & ~O_NONBLOCK);
    struct timeval tv = { 15, 0 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    char hdrbuf[8192];
    ssize_t n = recv(cfd, hdrbuf, sizeof(hdrbuf) - 1, 0);
    if (n <= 0) { close(cfd); return; }
    hdrbuf[n] = '\0';

    char method[16] = {0}, path[512] = {0};
    if (!parse_req_line(hdrbuf, method, sizeof(method), path, sizeof(path))) {
        send_http(cfd, 400, "Bad Request", "application/json", "{\"ok\":false,\"message\":\"malformed request\"}");
        close(cfd);
        return;
    }

    if (strcmp(method, "OPTIONS") == 0) {
        send_http(cfd, 204, "No Content", "text/plain", "");
        close(cfd);
        return;
    }

    char tok[64] = {0};
    if (!g_pair_token[0] || time(NULL) >= g_pair_expiry ||
        !extract_query_param(path, "t", tok, sizeof(tok)) || !consttime_eq(tok, g_pair_token)) {
        send_http(cfd, 403, "Forbidden", "application/json",
                  "{\"ok\":false,\"message\":\"配对令牌无效或已过期，请在车机重新开启扫码配对\"}");
        close(cfd);
        return;
    }

    /* Layer 1: Pin pairing session to first scanning phone IP */
    char peer_ip[64] = "unknown";
    struct sockaddr_in peer_sa;
    socklen_t peer_len = sizeof(peer_sa);
    if (getpeername(cfd, (struct sockaddr *)&peer_sa, &peer_len) == 0) {
        inet_ntop(AF_INET, &peer_sa.sin_addr, peer_ip, sizeof(peer_ip));
    }
    if (g_pair_bound_ip[0] == '\0') {
        snprintf(g_pair_bound_ip, sizeof(g_pair_bound_ip), "%s", peer_ip);
        fprintf(stderr, "[appstore-daemon] LAN-Drop bound to peer IP %s\n", g_pair_bound_ip);
        fflush(stderr);
    } else if (strcmp(g_pair_bound_ip, peer_ip) != 0) {
        fprintf(stderr, "[appstore-daemon] LAN-Drop IP hijack blocked: got %s, bound %s\n", peer_ip, g_pair_bound_ip);
        fflush(stderr);
        send_http(cfd, 403, "Forbidden", "application/json",
                  "{\"ok\":false,\"message\":\"LAN 防劫持拦截：本次配对已锁定首发手机 IP，拒绝其他局域网设备抢占\"}");
        close(cfd);
        return;
    }

    if (strcmp(method, "GET") == 0 && strncmp(path, "/pair", 5) == 0) {
        send_http(cfd, 200, "OK", "text/html; charset=utf-8", PAIR_MOBILE_HTML);
        close(cfd);
        return;
    }

    char *hdr_end = strstr(hdrbuf, "\r\n\r\n");
    if (!hdr_end) {
        send_http(cfd, 400, "Bad Request", "application/json", "{\"ok\":false,\"message\":\"incomplete headers\"}");
        close(cfd);
        return;
    }

    /* Single-shot lock: refuse overwrite if a pending transfer awaits driver confirmation */
    if (access("/run/appstore/pair_pending.json", F_OK) == 0) {
        send_http(cfd, 409, "Conflict", "application/json",
                  "{\"ok\":false,\"message\":\"车机端已有待确认的投送内容，请先在车屏确认或忽略后再投送\"}");
        close(cfd);
        return;
    }

    char client_sha[65] = {0};
    const char *xsha = strcasestr(hdrbuf, "X-Client-SHA256:");
    if (xsha && xsha < hdr_end) {
        xsha += 16;
        while (*xsha == ' ' || *xsha == '\t') xsha++;
        size_t si = 0;
        while (xsha[si] && xsha[si] != '\r' && xsha[si] != '\n' && si < 64) {
            char c = xsha[si];
            if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) client_sha[si++] = c;
            else if (c >= 'A' && c <= 'F') client_sha[si++] = (char)(c - 'A' + 'a');
            else break;
        }
        client_sha[si] = '\0';
        if (si != 64) client_sha[0] = '\0';
    }

    const char *cl = strcasestr(hdrbuf, "Content-Length:");
    long need = (cl && cl < hdr_end) ? parse_dec_long(cl + 15) : 0;
    const char *body_start = hdr_end + 4;
    size_t have = (size_t)(hdrbuf + n - body_start);

    if (strcmp(method, "POST") == 0 && strncmp(path, "/pair/submit-source", 19) == 0) {
        if (need <= 0 || need > 16384) {
            send_http(cfd, 400, "Bad Request", "application/json", "{\"ok\":false,\"message\":\"invalid body size\"}");
            close(cfd);
            return;
        }
        char *body = calloc(1, (size_t)need + 1);
        if (!body) { close(cfd); return; }
        size_t got = have < (size_t)need ? have : (size_t)need;
        memcpy(body, body_start, got);
        while (got < (size_t)need) {
            ssize_t m = recv(cfd, body + got, (size_t)need - got, 0);
            if (m <= 0) break;
            got += (size_t)m;
        }
        body[got] = '\0';

        char reqfile[64] = {0};
        char *out = calloc(1, MAX_OUT_BYTES);
        if (out && write_temp_json(body, got, reqfile, sizeof(reqfile)) == 0) {
            char *argv[] = { "bash", CTL_SCRIPT, "pair-stage-source", reqfile, peer_ip, client_sha, NULL };
            int rc = run_ctl(argv, out, MAX_OUT_BYTES);
            unlink(reqfile);
            send_ctl_json_resp(cfd, rc, out);
        } else {
            send_http(cfd, 500, "Internal Server Error", "application/json", "{\"ok\":false,\"message\":\"stage error\"}");
        }
        free(out);
        free(body);
        close(cfd);
        return;
    }

    if (strcmp(method, "POST") == 0 && strncmp(path, "/pair/upload-pkg", 16) == 0) {
        if (need <= 0 || need > MAX_UPLOAD_BYTES) {
            send_http(cfd, 400, "Bad Request", "application/json", "{\"ok\":false,\"message\":\"package size out of range (max 32MB)\"}");
            close(cfd);
            return;
        }
        char fname[128] = "upload.tpkg.tar.gz";
        const char *xf = strcasestr(hdrbuf, "X-Filename:");
        if (xf && xf < hdr_end) {
            xf += 11;
            while (*xf == ' ' || *xf == '\t') xf++;
            size_t i = 0;
            while (xf[i] && xf[i] != '\r' && xf[i] != '\n' && i + 1 < sizeof(fname)) {
                char c = xf[i];
                fname[i] = ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                            (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') ? c : '_';
                i++;
            }
            if (i > 0) fname[i] = '\0';
        }
        int ufd = open(PAIR_UPLOAD_PATH, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (ufd < 0) {
            send_http(cfd, 500, "Internal Server Error", "application/json", "{\"ok\":false,\"message\":\"cannot open upload file\"}");
            close(cfd);
            return;
        }
        size_t written = 0;
        size_t init_len = have < (size_t)need ? have : (size_t)need;
        if (init_len > 0) {
            ssize_t nw = write(ufd, body_start, init_len);
            if (nw > 0) written += (size_t)nw;
        }
        char chunk[16384];
        while (written < (size_t)need) {
            size_t want = (size_t)need - written;
            if (want > sizeof(chunk)) want = sizeof(chunk);
            ssize_t m = recv(cfd, chunk, want, 0);
            if (m <= 0) break;
            if (write(ufd, chunk, (size_t)m) != m) break;
            written += (size_t)m;
        }
        close(ufd);

        char *out = calloc(1, MAX_OUT_BYTES);
        if (out && written == (size_t)need) {
            char *argv[] = { "bash", CTL_SCRIPT, "pair-stage-pkg", PAIR_UPLOAD_PATH, fname, peer_ip, client_sha, NULL };
            int rc = run_ctl(argv, out, MAX_OUT_BYTES);
            send_ctl_json_resp(cfd, rc, out);
        } else {
            unlink(PAIR_UPLOAD_PATH);
            send_http(cfd, 400, "Bad Request", "application/json", "{\"ok\":false,\"message\":\"truncated upload\"}");
        }
        free(out);
        close(cfd);
        return;
    }

    send_http(cfd, 404, "Not Found", "application/json", "{\"ok\":false,\"message\":\"unknown pair route\"}");
    close(cfd);
}

static void handle_api_client(int cfd) {
    int fl = fcntl(cfd, F_GETFL, 0);
    if (fl >= 0) fcntl(cfd, F_SETFL, fl & ~O_NONBLOCK);
    struct timeval tv = { 30, 0 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    char *req = calloc(1, MAX_REQ_BYTES);
    if (!req) { close(cfd); return; }

    ssize_t n = recv(cfd, req, MAX_REQ_BYTES - 1, 0);
    if (n <= 0) {
        free(req);
        close(cfd);
        return;
    }
    req[n] = '\0';

    char *hdr_end = strstr(req, "\r\n\r\n");
    if (hdr_end) {
        const char *cl = strcasestr(req, "Content-Length:");
        if (cl && cl < hdr_end) {
            long need = parse_dec_long(cl + 15);
            size_t have = (size_t)(req + n - (hdr_end + 4));
            while (need > 0 && have < (size_t)need && (size_t)n < MAX_REQ_BYTES - 1) {
                ssize_t m = recv(cfd, req + n, MAX_REQ_BYTES - 1 - (size_t)n, 0);
                if (m <= 0) break;
                n += m;
                req[n] = '\0';
                have += (size_t)m;
            }
        }
    }

    char method[16] = {0}, path[512] = {0};
    if (!parse_req_line(req, method, sizeof(method), path, sizeof(path))) {
        send_http(cfd, 400, "Bad Request", "application/json", "{\"ok\":false,\"message\":\"malformed request\"}");
        free(req);
        close(cfd);
        return;
    }

    if (strcmp(method, "OPTIONS") == 0) {
        send_http(cfd, 204, "No Content", "text/plain", "");
        free(req);
        close(cfd);
        return;
    }

    const char *body = hdr_end ? (hdr_end + 4) : "";
    size_t blen = strlen(body);

    /* Strip query string for route matching */
    char route[512];
    strncpy(route, path, sizeof(route) - 1);
    route[sizeof(route) - 1] = '\0';
    char *qmark = strchr(route, '?');
    if (qmark) *qmark = '\0';

    char *out = calloc(1, MAX_OUT_BYTES);
    if (!out) {
        send_http(cfd, 500, "Internal Server Error", "application/json", "{\"ok\":false,\"message\":\"oom\"}");
        free(req);
        close(cfd);
        return;
    }

    /* Direct ultra-fast zero-fork health ping + pairing routes managed in-memory */
    if (strcmp(method, "GET") == 0 && strcmp(route, "/api/v2/ping") == 0) {
        int wk = 0;
        pthread_mutex_lock(&g_worker_mu);
        wk = g_active_workers;
        pthread_mutex_unlock(&g_worker_mu);
        char resp[256];
        snprintf(resp, sizeof(resp),
                 "{\"ok\":true,\"version\":\"%s\",\"pid\":%d,\"workers\":%d}",
                 APPSTORE_VERSION, (int)getpid(), wk);
        send_http(cfd, 200, "OK", "application/json", resp);
    } else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/v2/pair/start") == 0) {
        char resp[1024];
        pthread_mutex_lock(&g_pair_mu);
        int rc = start_pair_session(resp, sizeof(resp));
        pthread_mutex_unlock(&g_pair_mu);
        send_http(cfd, rc == 0 ? 200 : 500, rc == 0 ? "OK" : "Internal Server Error", "application/json", resp);
    } else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/v2/pair/stop") == 0) {
        pthread_mutex_lock(&g_pair_mu);
        close_pair_session();
        pthread_mutex_unlock(&g_pair_mu);
        send_http(cfd, 200, "OK", "application/json", "{\"ok\":true,\"active\":false}");
    } else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/v2/pair/status") == 0) {
        time_t now = time(NULL);
        pthread_mutex_lock(&g_pair_mu);
        int active = (g_pair_fd >= 0 && now < g_pair_expiry) ? 1 : 0;
        long rem = active ? (long)(g_pair_expiry - now) : 0;
        char url_cp[256], ip_cp[64];
        snprintf(url_cp, sizeof(url_cp), "%s", active ? g_pair_url : "");
        snprintf(ip_cp, sizeof(ip_cp), "%s", active ? g_pair_bound_ip : "");
        pthread_mutex_unlock(&g_pair_mu);
        char pend[4096] = "null";
        int pfd = open("/run/appstore/pair_pending.json", O_RDONLY | O_CLOEXEC);
        if (pfd >= 0) {
            ssize_t pr = read(pfd, pend, sizeof(pend) - 1);
            if (pr > 0) pend[pr] = '\0';
            else strcpy(pend, "null");
            close(pfd);
        }
        char resp[5120];
        snprintf(resp, sizeof(resp),
                 "{\"ok\":true,\"active\":%s,\"expires_in\":%ld,\"url\":\"%s\",\"bound_ip\":\"%s\",\"pending\":%s}",
                 active ? "true" : "false", rem, url_cp, ip_cp, pend);
        send_http(cfd, 200, "OK", "application/json", resp);
    } else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/v2/pair/confirm") == 0) {
        char reqfile[64] = {0};
        if (write_temp_json(body, blen, reqfile, sizeof(reqfile)) == 0) {
            char *argv[] = { "bash", CTL_SCRIPT, "pair-confirm", reqfile, NULL };
            int rc = run_ctl_timeout(argv, out, MAX_OUT_BYTES, CTL_TIMEOUT_LONG_MS);
            unlink(reqfile);
            if (rc == 0 && strstr(body, "\"reject\"") == NULL) {
                pthread_mutex_lock(&g_pair_mu);
                close_pair_session();
                pthread_mutex_unlock(&g_pair_mu);
            }
            send_ctl_json_resp(cfd, rc, out);
        } else {
            send_http(cfd, 500, "Internal Server Error", "application/json", "{\"ok\":false,\"message\":\"tmpfile error\"}");
        }
    } else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/v2/bootstrap") == 0) {
        char *argv[] = { "bash", CTL_SCRIPT, "bootstrap-json", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        send_ctl_json_resp(cfd, rc, out);
    } else if (strcmp(method, "GET") == 0 && (strcmp(route, "/api/v2/status") == 0 || strcmp(route, "/api/status") == 0)) {
        char *argv[] = { "bash", CTL_SCRIPT, "status-json", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        send_ctl_json_resp(cfd, rc, out);
    } else if (strcmp(method, "GET") == 0 && (strcmp(route, "/api/v2/catalog") == 0 || strcmp(route, "/api/catalog") == 0)) {
        char *argv[] = { "bash", CTL_SCRIPT, "catalog-json", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        send_ctl_json_resp(cfd, rc, out);
    } else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/v2/sources") == 0) {
        char *argv[] = { "bash", CTL_SCRIPT, "sources-json", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        send_ctl_json_resp(cfd, rc, out);
    } else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/v2/jobs") == 0) {
        char *argv[] = { "bash", CTL_SCRIPT, "jobs-json", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        send_ctl_json_resp(cfd, rc, out);
    } else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/v2/autostart") == 0) {
        char *argv[] = { "bash", CTL_SCRIPT, "autostart-json", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        send_ctl_json_resp(cfd, rc, out);
    } else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/v2/statusbar") == 0) {
        char *argv[] = { "bash", CTL_SCRIPT, "statusbar-json", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        send_ctl_json_resp(cfd, rc, out);
    } else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/v2/switches") == 0) {
        char *argv[] = { "bash", CTL_SCRIPT, "switches-json", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        send_ctl_json_resp(cfd, rc, out);
    } else if (strcmp(method, "GET") == 0 && strcmp(route, "/api/v2/storage") == 0) {
        char *argv[] = { "bash", CTL_SCRIPT, "storage-json", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        send_ctl_json_resp(cfd, rc, out);
    } else if (strcmp(method, "POST") == 0 &&
               (strcmp(route, "/api/v2/sources/add") == 0 ||
                strcmp(route, "/api/v2/sources/toggle") == 0 ||
                strcmp(route, "/api/v2/sources/remove") == 0 ||
                strcmp(route, "/api/v2/sources/sync") == 0 ||
                strcmp(route, "/api/v2/apps/install") == 0 ||
                strcmp(route, "/api/v2/apps/set-permission") == 0 ||
                strcmp(route, "/api/v2/apps/remove") == 0 ||
                strcmp(route, "/api/v2/apps/rollback") == 0 ||
                strcmp(route, "/api/v2/jobs/install") == 0 ||
                strcmp(route, "/api/v2/jobs/cancel") == 0 ||
                strcmp(route, "/api/v2/jobs/update-all") == 0 ||
                strcmp(route, "/api/v2/autostart/set") == 0 ||
                strcmp(route, "/api/v2/statusbar/action") == 0 ||
                strcmp(route, "/api/v2/statusbar/visibility") == 0 ||
                strcmp(route, "/api/v2/prefs/set") == 0 ||
                strcmp(route, "/api/v2/storage/gc") == 0 ||
                strcmp(route, "/api/v2/switches/toggle") == 0 ||
                strcmp(route, "/api/v2/debug/mock-profile") == 0 ||
                strcmp(route, "/api/v2/apps/logs") == 0 ||
                strcmp(route, "/api/v2/apps/clear-logs") == 0 ||
                strcmp(route, "/api/v2/apps/clear-data") == 0 ||
                strcmp(route, "/api/v2/apps/restart-service") == 0 ||
                strcmp(route, "/api/v2/error-report") == 0 ||
                strcmp(route, "/api/install") == 0 ||
                strcmp(route, "/api/remove") == 0)) {
        const char *subcmd = NULL;
        int tmo_ms = CTL_TIMEOUT_DEFAULT_MS;
        if (strcmp(route, "/api/v2/sources/add") == 0) subcmd = "source-add";
        else if (strcmp(route, "/api/v2/sources/toggle") == 0) subcmd = "source-toggle";
        else if (strcmp(route, "/api/v2/sources/remove") == 0) subcmd = "source-remove";
        else if (strcmp(route, "/api/v2/sources/sync") == 0) { subcmd = "sync-sources"; tmo_ms = CTL_TIMEOUT_LONG_MS; }
        else if (strcmp(route, "/api/v2/apps/install") == 0 || strcmp(route, "/api/install") == 0) { subcmd = "app-install"; tmo_ms = CTL_TIMEOUT_LONG_MS; }
        else if (strcmp(route, "/api/v2/apps/set-permission") == 0) subcmd = "app-set-permission";
        else if (strcmp(route, "/api/v2/apps/rollback") == 0) subcmd = "app-rollback";
        else if (strcmp(route, "/api/v2/jobs/install") == 0) subcmd = "job-start-install";
        else if (strcmp(route, "/api/v2/jobs/cancel") == 0) subcmd = "job-cancel";
        else if (strcmp(route, "/api/v2/jobs/update-all") == 0) subcmd = "job-update-all";
        else if (strcmp(route, "/api/v2/autostart/set") == 0) subcmd = "autostart-set";
        else if (strcmp(route, "/api/v2/statusbar/action") == 0) subcmd = "statusbar-action";
        else if (strcmp(route, "/api/v2/statusbar/visibility") == 0) subcmd = "capsule-visibility";
        else if (strcmp(route, "/api/v2/prefs/set") == 0) subcmd = "prefs-set";
        else if (strcmp(route, "/api/v2/storage/gc") == 0) subcmd = "storage-gc";
        else if (strcmp(route, "/api/v2/switches/toggle") == 0) subcmd = "switch-toggle";
        else if (strcmp(route, "/api/v2/debug/mock-profile") == 0) subcmd = "mock-profile-set";
        else if (strcmp(route, "/api/v2/apps/logs") == 0) subcmd = "app-logs";
        else if (strcmp(route, "/api/v2/apps/clear-logs") == 0) subcmd = "app-clear-logs";
        else if (strcmp(route, "/api/v2/apps/clear-data") == 0) subcmd = "app-clear-data";
        else if (strcmp(route, "/api/v2/apps/restart-service") == 0) subcmd = "app-restart-service";
        else if (strcmp(route, "/api/v2/error-report") == 0) subcmd = "error-report";
        else subcmd = "app-remove";

        char reqfile[64] = {0};
        if (write_temp_json(body, blen, reqfile, sizeof(reqfile)) == 0) {
            char *argv[] = { "bash", CTL_SCRIPT, (char *)subcmd, reqfile, NULL };
            int rc = run_ctl_timeout(argv, out, MAX_OUT_BYTES, tmo_ms);
            unlink(reqfile);
            send_ctl_json_resp(cfd, rc, out);
        } else {
            send_http(cfd, 500, "Internal Server Error", "application/json", "{\"ok\":false,\"message\":\"tmpfile error\"}");
        }
    } else if (strcmp(method, "POST") == 0 && strncmp(route, "/api/v2/bridge/", 15) == 0) {
        const char *action = route + 15;
        if (!valid_token_ident(action, 32)) {
            send_http(cfd, 400, "Bad Request", "application/json", "{\"ok\":false,\"message\":\"invalid bridge action\"}");
        } else {
            char reqfile[64] = {0};
            if (write_temp_json(body, blen, reqfile, sizeof(reqfile)) == 0) {
                char *argv[] = { "bash", CTL_SCRIPT, "bridge-dispatch", (char *)action, reqfile, NULL };
                int rc = run_ctl(argv, out, MAX_OUT_BYTES);
                unlink(reqfile);
                send_ctl_json_resp(cfd, rc, out);
            } else {
                send_http(cfd, 500, "Internal Server Error", "application/json", "{\"ok\":false,\"message\":\"tmpfile error\"}");
            }
        }
    } else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/v2/self-update") == 0) {
        char reqfile[64] = {0};
        if (write_temp_json(body, blen, reqfile, sizeof(reqfile)) == 0) {
            char *argv[] = { "bash", CTL_SCRIPT, "prepare-self-update", reqfile, NULL };
            int rc = run_ctl_timeout(argv, out, MAX_OUT_BYTES, CTL_TIMEOUT_LONG_MS);
            unlink(reqfile);
            if (rc == 0) {
                char target_ver[48] = {0};
                if (extract_json_str(out, "target_version", target_ver, sizeof(target_ver)) &&
                    valid_token_ident(target_ver, 32)) {
                    send_ctl_json_resp(cfd, 0, out);
                    spawn_detached_ctl("commit-self-update", target_ver, 250000);
                } else {
                    send_http(cfd, 500, "Internal Server Error", "application/json",
                              "{\"ok\":false,\"message\":\"missing target_version from prepare-self-update\"}");
                }
            } else {
                send_ctl_json_resp(cfd, rc, out);
            }
        } else {
            send_http(cfd, 500, "Internal Server Error", "application/json", "{\"ok\":false,\"message\":\"tmpfile error\"}");
        }
    } else if (strcmp(method, "POST") == 0 && strcmp(route, "/api/v2/self-rollback") == 0) {
        char *argv[] = { "bash", CTL_SCRIPT, "prepare-self-rollback", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        if (rc == 0) {
            send_ctl_json_resp(cfd, 0, out);
            spawn_detached_ctl("rollback-self-update", NULL, 250000);
        } else {
            send_ctl_json_resp(cfd, rc, out);
        }
    } else if (strcmp(method, "POST") == 0 && (strcmp(route, "/api/v2/reload-ui") == 0 || strcmp(route, "/api/reload-ui") == 0)) {
        char *argv[] = { "bash", CTL_SCRIPT, "check-park", NULL };
        int rc = run_ctl(argv, out, MAX_OUT_BYTES);
        if (rc != 0) {
            send_http(cfd, 409, "Conflict", "application/json",
                      "{\"ok\":false,\"message\":\"安全保护：请先挂入 P 驻车档再刷新车机界面 (Park gear required)\"}");
        } else {
            send_http(cfd, 200, "OK", "application/json",
                      "{\"ok\":true,\"message\":\"正在安全刷新车机界面 (约 3 秒)...\"}");
            spawn_detached_ctl("reload-ui", NULL, 400000);
        }
    } else {
        send_http(cfd, 404, "Not Found", "application/json", "{\"ok\":false,\"message\":\"not found\"}");
    }

    free(out);
    free(req);
    close(cfd);
}

static int run_self_test(void) {
    const char *tools[] = { "/bin/bash", "/usr/bin/jq", "/usr/bin/openssl", "/usr/bin/curl", NULL };
    for (int i = 0; tools[i]; i++) {
        if (access(tools[i], X_OK) != 0) {
            fprintf(stderr, "SELF_TEST_FAIL missing executable: %s\n", tools[i]);
            return 1;
        }
    }
    int s = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (s < 0) {
        fprintf(stderr, "SELF_TEST_FAIL socket(): %s\n", strerror(errno));
        return 1;
    }
    close(s);
    if (access(CTL_SCRIPT, R_OK) != 0) {
        fprintf(stderr, "SELF_TEST_FAIL unreadable %s\n", CTL_SCRIPT);
        return 1;
    }
    printf("SELF_TEST_OK %s\n", APPSTORE_VERSION);
    return 0;
}

static void *api_worker_thread(void *arg) {
    int cfd = (int)(intptr_t)arg;
    handle_api_client(cfd);
    pthread_mutex_lock(&g_worker_mu);
    if (g_active_workers > 0) g_active_workers--;
    pthread_mutex_unlock(&g_worker_mu);
    return NULL;
}

static void dispatch_api_client(int cfd) {
    pthread_mutex_lock(&g_worker_mu);
    if (g_active_workers >= MAX_API_WORKERS) {
        pthread_mutex_unlock(&g_worker_mu);
        send_http(cfd, 503, "Service Unavailable", "application/json",
                  "{\"ok\":false,\"busy\":true,\"message\":\"后台并发请求较多，请稍候自动重试\"}");
        close(cfd);
        return;
    }
    g_active_workers++;
    pthread_mutex_unlock(&g_worker_mu);

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, 256 * 1024);
    pthread_t th;
    if (pthread_create(&th, &attr, api_worker_thread, (void *)(intptr_t)cfd) != 0) {
        pthread_attr_destroy(&attr);
        pthread_mutex_lock(&g_worker_mu);
        if (g_active_workers > 0) g_active_workers--;
        pthread_mutex_unlock(&g_worker_mu);
        handle_api_client(cfd);
        return;
    }
    pthread_attr_destroy(&attr);
}

int main(int argc, char **argv) {
    if (argc >= 2) {
        if (strcmp(argv[1], "--version") == 0) {
            printf("%s\n", APPSTORE_VERSION);
            return 0;
        }
        if (strcmp(argv[1], "--self-test") == 0) {
            return run_self_test();
        }
    }

    signal(SIGTERM, handle_sig);
    signal(SIGINT, handle_sig);
    signal(SIGPIPE, SIG_IGN);
    escape_restricted_cgroup_and_oom(-500);

    /* Kernel-enforced single-instance lock (O_CLOEXEC keeps child commands clean) */
    mkdir("/run/appstore", 0755);
    int daemon_lock_fd = open("/run/appstore/daemon.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (daemon_lock_fd < 0 || flock(daemon_lock_fd, LOCK_EX | LOCK_NB) < 0) {
        fprintf(stderr, "[appstore-daemon] another instance already holds /run/appstore/daemon.lock; exiting\n");
        fflush(stderr);
        if (daemon_lock_fd >= 0) close(daemon_lock_fd);
        return 0;
    }
    {
        int pfd = open("/run/appstore/daemon.pid", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (pfd >= 0) {
            char pbuf[32];
            int plen = snprintf(pbuf, sizeof(pbuf), "%d\n", (int)getpid());
            if (plen > 0) { ssize_t _w = write(pfd, pbuf, (size_t)plen); (void)_w; }
            close(pfd);
        }
    }

    int host_fd = create_listener(INADDR_LOOPBACK, APPSTORE_PORT);
    if (host_fd < 0) {
        fprintf(stderr, "[appstore-daemon] failed to bind host 127.0.0.1:%d: %s\n",
                APPSTORE_PORT, strerror(errno));
        return 1;
    }

    NetnsWatcher watchers[MAX_NETNS_WATCHERS];
    for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
        watchers[i].path[0] = '\0';
        watchers[i].fd = -1;
        watchers[i].dev = 0;
        watchers[i].ino = 0;
        watchers[i].seen = 0;
    }
    refresh_all_netns_watchers(watchers);

    fprintf(stderr, "[appstore-daemon v%s] listening on host 127.0.0.1:%d (dynamically watching /var/run/netns/chromium*)\n",
            APPSTORE_VERSION, APPSTORE_PORT);
    fflush(stderr);

    time_t last_wd = 0, sb_next_retry = 0, last_ns_scan = time(NULL);
    int sb_streak = 0;

    while (g_running) {
        time_t now = time(NULL);
        if (now != last_ns_scan) {
            last_ns_scan = now;
            refresh_all_netns_watchers(watchers);
        }
        pthread_mutex_lock(&g_pair_mu);
        if (g_pair_fd >= 0 && now >= g_pair_expiry) {
            fprintf(stderr, "[appstore-daemon] LAN-Drop pairing expired; closing :%d\n", APPSTORE_PAIR_PORT);
            fflush(stderr);
            close_pair_session();
        }
        int cur_pair_fd = g_pair_fd;
        pthread_mutex_unlock(&g_pair_mu);

        /* Watchdog: auto-heal plaidbox-statusbar if it crashes while store is active */
        if (now - last_wd >= 3) {
            last_wd = now;
            if (access("/run/appstore/merged-webapps/appstore.hub", F_OK) == 0 &&
                access("/run/appstore/bin/plaidbox-statusbar", X_OK) == 0) {
                int sbfd = open("/run/appstore/statusbar.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0644);
                if (sbfd >= 0) {
                    if (flock(sbfd, LOCK_EX | LOCK_NB) == 0) {
                        flock(sbfd, LOCK_UN);
                        close(sbfd);
                        if (now >= sb_next_retry && sb_streak < 8) {
                            fprintf(stderr, "[appstore-daemon] watchdog: plaidbox-statusbar offline, respawning (streak=%d)\n", sb_streak);
                            fflush(stderr);
                            spawn_detached_ctl("ensure-statusbar", NULL, 0);
                            if (sb_streak == 0) {
                                spawn_detached_ctl("report-auto-error", "statusbar-crash", 100000);
                            }
                            int shift = sb_streak > 3 ? 3 : sb_streak;
                            sb_next_retry = now + (3 << shift);
                            sb_streak++;
                        }
                    } else {
                        close(sbfd);
                        if (sb_streak > 0 && now >= sb_next_retry + 6) sb_streak = 0;
                    }
                }
            }
        }

        struct pollfd pfds[2 + MAX_NETNS_WATCHERS];
        int kinds[2 + MAX_NETNS_WATCHERS]; /* 0 = api, 1 = pair */
        int nfds = 0;

        pfds[nfds].fd = host_fd;
        pfds[nfds].events = POLLIN;
        pfds[nfds].revents = 0;
        kinds[nfds++] = 0;

        for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
            if (watchers[i].fd >= 0) {
                pfds[nfds].fd = watchers[i].fd;
                pfds[nfds].events = POLLIN;
                pfds[nfds].revents = 0;
                kinds[nfds++] = 0;
            }
        }
        if (cur_pair_fd >= 0) {
            pfds[nfds].fd = cur_pair_fd;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            kinds[nfds++] = 1;
        }

        int pr = poll(pfds, (nfds_t)nfds, 400);
        if (pr > 0) {
            for (int i = 0; i < nfds; i++) {
                if (pfds[i].revents & POLLIN) {
                    for (;;) {
                        int cfd = accept4(pfds[i].fd, NULL, NULL, SOCK_CLOEXEC);
                        if (cfd < 0) break;
                        if (kinds[i] == 1) {
                            pthread_mutex_lock(&g_pair_mu);
                            handle_pair_client(cfd);
                            pthread_mutex_unlock(&g_pair_mu);
                        } else {
                            dispatch_api_client(cfd);
                        }
                    }
                }
            }
        }
    }

    close_pair_session();
    for (int i = 0; i < MAX_NETNS_WATCHERS; i++) {
        if (watchers[i].fd >= 0) close(watchers[i].fd);
    }
    close(host_fd);
    return 0;
}
