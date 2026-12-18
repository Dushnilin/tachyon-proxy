#include "rootd.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static void bump_limits(void) {
    struct rlimit rl;
    rl.rlim_cur = RLIM_INFINITY;
    rl.rlim_max = RLIM_INFINITY;
    (void)setrlimit(RLIMIT_MEMLOCK, &rl);

    struct rlimit nof;
    if (getrlimit(RLIMIT_NOFILE, &nof) == 0) {
        if (nof.rlim_cur < 16384) {
            nof.rlim_cur = (nof.rlim_max >= 16384) ? 16384 : nof.rlim_max;
            (void)setrlimit(RLIMIT_NOFILE, &nof);
        }
    }
}

bool rootd_find_binary(const char *name, char *out, size_t out_sz) {
    if (!name || !*name) return false;
    if (strchr(name, '/') != NULL) {
        if (access(name, X_OK) == 0) {
            snprintf(out, out_sz, "%s", name);
            return true;
        }
        return false;
    }
    static const char *const k_dirs[] = {
        "/system/bin",
        "/system/xbin",
        "/vendor/bin",
        "/sbin",
        "/data/local/tmp",
    };
    for (size_t i = 0; i < sizeof(k_dirs) / sizeof(k_dirs[0]); i++) {
        snprintf(out, out_sz, "%s/%s", k_dirs[i], name);
        if (access(out, X_OK) == 0) return true;
    }
    const char *path_env = getenv("PATH");
    if (path_env) {
        char *copy = strdup(path_env);
        if (copy) {
            char *save = NULL;
            for (char *tok = strtok_r(copy, ":", &save); tok; tok = strtok_r(NULL, ":", &save)) {
                snprintf(out, out_sz, "%s/%s", tok, name);
                if (access(out, X_OK) == 0) {
                    free(copy);
                    return true;
                }
            }
            free(copy);
        }
    }
    return false;
}

int rootd_run_cmd(const char *const argv[], bool quiet) {
    char bin[PATH_MAX];
    if (!argv || !argv[0]) return -1;
    if (!rootd_find_binary(argv[0], bin, sizeof(bin))) return -1;

    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        if (quiet) {
            int devnull = open("/dev/null", O_RDWR);
            if (devnull >= 0) {
                dup2(devnull, STDOUT_FILENO);
                dup2(devnull, STDERR_FILENO);
                close(devnull);
            }
        }
        execv(bin, (char *const *)argv);
        _exit(127);
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return -1;
}

void rootd_json_escape(const char *src, char *dst, size_t dst_sz) {
    if (!dst || dst_sz == 0) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t j = 0;
    for (size_t i = 0; src[i] != '\0' && j + 2 < dst_sz; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') {
            if (j + 2 >= dst_sz) break;
            dst[j++] = '\\';
            dst[j++] = (char)c;
        } else if (c == '\n' || c == '\r' || c == '\t') {
            dst[j++] = ' ';
        } else if (c >= 0x20) {
            dst[j++] = (char)c;
        }
    }
    dst[j] = '\0';
}

static void kill_stale_pid(const char *state_dir) {
    if (!state_dir || state_dir[0] == '\0') return;
    char pid_path[PATH_MAX];
    snprintf(pid_path, sizeof(pid_path), "%s/rootd.pid", state_dir);
    FILE *f = fopen(pid_path, "r");
    if (!f) return;
    long pid_val = 0;
    if (fscanf(f, "%ld", &pid_val) == 1 && pid_val > 1 && pid_val != (long)getpid()) {
        char cmdline_path[128];
        snprintf(cmdline_path, sizeof(cmdline_path), "/proc/%ld/cmdline", pid_val);
        FILE *cf = fopen(cmdline_path, "rb");
        if (cf) {
            char cmd[256];
            size_t nr = fread(cmd, 1, sizeof(cmd) - 1, cf);
            fclose(cf);
            for (size_t i = 0; i < nr; i++) {
                if (cmd[i] == '\0') cmd[i] = ' ';
            }
            cmd[nr] = '\0';
            if (strstr(cmd, "tachyon_rootd") != NULL) {
                kill((pid_t)pid_val, SIGTERM);
                for (int i = 0; i < 8; i++) {
                    usleep(50000);
                    if (kill((pid_t)pid_val, 0) != 0 && errno == ESRCH) break;
                }
                if (kill((pid_t)pid_val, 0) == 0) {
                    kill((pid_t)pid_val, SIGKILL);
                }
            }
        }
    }
    fclose(f);
    unlink(pid_path);
}

static void write_pid_file(const char *state_dir) {
    if (!state_dir || state_dir[0] == '\0') return;
    char pid_path[PATH_MAX];
    snprintf(pid_path, sizeof(pid_path), "%s/rootd.pid", state_dir);
    FILE *f = fopen(pid_path, "w");
    if (f) {
        fprintf(f, "%d\n", (int)getpid());
        fclose(f);
    }
}

static void remove_pid_file(const char *state_dir) {
    if (!state_dir || state_dir[0] == '\0') return;
    char pid_path[PATH_MAX];
    snprintf(pid_path, sizeof(pid_path), "%s/rootd.pid", state_dir);
    unlink(pid_path);
}

static int cmd_probe(void) {
    bump_limits();
    struct rootd_probe_info info;
    memset(&info, 0, sizeof(info));
    info.uid = (int)getuid();
    info.root_available = (info.uid == 0);
    if (!info.root_available) {
        snprintf(info.reason, sizeof(info.reason), "uid=%d (root required)", info.uid);
    } else {
        rootd_bpf_probe(&info);
        rootd_iptables_probe(&info);
    }

    char esc_kernel[256], esc_cg[512], esc_reason[512];
    rootd_json_escape(info.kernel, esc_kernel, sizeof(esc_kernel));
    rootd_json_escape(info.cgroup2_path, esc_cg, sizeof(esc_cg));
    rootd_json_escape(info.reason, esc_reason, sizeof(esc_reason));

    printf("{\"root_available\":%s,\"uid\":%d,\"kernel\":\"%s\",\"cgroup2_path\":\"%s\","
           "\"bpf_syscall\":%s,\"bpf_link\":%s,\"ebpf_supported\":%s,\"tproxy_supported\":%s,"
           "\"iptables\":%s,\"ip6tables\":%s,\"reason\":\"%s\"}\n",
           info.root_available ? "true" : "false",
           info.uid,
           esc_kernel,
           esc_cg,
           info.bpf_syscall ? "true" : "false",
           info.bpf_link ? "true" : "false",
           info.ebpf_supported ? "true" : "false",
           info.tproxy_supported ? "true" : "false",
           info.iptables ? "true" : "false",
           info.ip6tables ? "true" : "false",
           esc_reason);
    fflush(stdout);
    return 0;
}

static int cmd_cleanup(const char *state_dir) {
    kill_stale_pid(state_dir);
    if (state_dir && state_dir[0] != '\0') {
        rootd_bpf_cleanup_legacy(state_dir);
    }
    rootd_iptables_cleanup();
    printf("{\"status\":\"cleaned\"}\n");
    fflush(stdout);
    return 0;
}

static int cmd_run(const char *config_path) {
    (void)prctl(PR_SET_PDEATHSIG, SIGTERM);
    bump_limits();

    struct rootd_config cfg;
    char err[256] = {0};
    if (rootd_load_config(config_path, &cfg, err, sizeof(err)) != 0) {
        char esc[512];
        rootd_json_escape(err, esc, sizeof(esc));
        printf("{\"status\":\"error\",\"error\":\"%s\"}\n", esc);
        fflush(stdout);
        return 1;
    }

    kill_stale_pid(cfg.state_dir);
    rootd_bpf_cleanup_legacy(cfg.state_dir);
    rootd_iptables_cleanup();
    write_pid_file(cfg.state_dir);

    struct rootd_bpf_runtime bpf_rt;
    memset(&bpf_rt, 0, sizeof(bpf_rt));
    bool bpf_active = false;
    bool need_tcp_tproxy = false;
    bool need_udp_tproxy = false;
    bool need_dns_nat = false;
    const char *ready_mode = "ebpf";
    const char *ready_udp = "direct";
    const char *dns_backend = "none";
    bool ready_dns = false;

    if (cfg.mode == ROOTD_MODE_EBPF) {
        if (rootd_bpf_start(&bpf_rt, &cfg, err, sizeof(err)) != 0) {
            char esc[512];
            rootd_json_escape(err, esc, sizeof(esc));
            printf("{\"status\":\"error\",\"error\":\"%s\"}\n", esc);
            fflush(stdout);
            remove_pid_file(cfg.state_dir);
            return 1;
        }
        bpf_active = true;
        ready_mode = "ebpf";
        if (cfg.hijack_dns && cfg.dns_port != 0) {
            ready_dns = true;
            if (bpf_rt.dns_hooks_attached) {
                dns_backend = "ebpf";
                need_dns_nat = false;
            } else {
                dns_backend = "nat";
                need_dns_nat = true;
            }
        }
        if (cfg.udp_proxy) {
            struct rootd_probe_info pinfo;
            memset(&pinfo, 0, sizeof(pinfo));
            rootd_iptables_probe(&pinfo);
            if (pinfo.tproxy_supported) {
                need_udp_tproxy = true;
                ready_udp = "tproxy";
            } else {
                need_udp_tproxy = false;
                ready_udp = "direct";
            }
        }
    } else {
        ready_mode = "tproxy";
        need_tcp_tproxy = true;
        need_udp_tproxy = cfg.udp_proxy;
        ready_udp = cfg.udp_proxy ? "tproxy" : "direct";
        if (cfg.hijack_dns && cfg.dns_port != 0) {
            ready_dns = true;
            dns_backend = "nat";
            need_dns_nat = true;
        }
    }

    if (need_tcp_tproxy || need_udp_tproxy || need_dns_nat) {
        if (rootd_iptables_apply(&cfg, need_tcp_tproxy, need_udp_tproxy, need_dns_nat,
                                 err, sizeof(err)) != 0) {
            char esc[512];
            rootd_json_escape(err, esc, sizeof(esc));
            printf("{\"status\":\"error\",\"error\":\"%s\"}\n", esc);
            fflush(stdout);
            if (bpf_active) rootd_bpf_stop(&bpf_rt, cfg.state_dir);
            rootd_iptables_cleanup();
            remove_pid_file(cfg.state_dir);
            return 1;
        }
    }

    int rc = rootd_bridge_run(
        &cfg,
        config_path,
        &bpf_rt,
        bpf_active,
        need_udp_tproxy,
        need_dns_nat,
        ready_mode,
        ready_udp,
        ready_dns,
        dns_backend,
        bpf_rt.used_bpf_link);

    if (rc != 0) {
        printf("{\"status\":\"error\",\"error\":\"bridge listen failed\"}\n");
        fflush(stdout);
    }
    if (bpf_active) rootd_bpf_stop(&bpf_rt, cfg.state_dir);
    rootd_iptables_cleanup();
    remove_pid_file(cfg.state_dir);
    return (rc == 0) ? 0 : 1;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    if (argc < 2) {
        fprintf(stderr, "usage: %s <probe|cleanup|run> ...\n", argv[0]);
        return 2;
    }
    if (strcmp(argv[1], "probe") == 0) {
        return cmd_probe();
    }
    if (strcmp(argv[1], "cleanup") == 0) {
        const char *state_dir = "";
        for (int i = 2; i + 1 < argc; i++) {
            if (strcmp(argv[i], "--state-dir") == 0) {
                state_dir = argv[i + 1];
            }
        }
        return cmd_cleanup(state_dir);
    }
    if (strcmp(argv[1], "run") == 0) {
        const char *cfg_path = NULL;
        for (int i = 2; i + 1 < argc; i++) {
            if (strcmp(argv[i], "--config") == 0) {
                cfg_path = argv[i + 1];
            }
        }
        if (!cfg_path) {
            printf("{\"status\":\"error\",\"error\":\"missing --config\"}\n");
            fflush(stdout);
            return 2;
        }
        return cmd_run(cfg_path);
    }
    fprintf(stderr, "unknown command: %s\n", argv[1]);
    return 2;
}
