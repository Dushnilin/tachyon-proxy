#ifndef TACHYON_ROOTD_H
#define TACHYON_ROOTD_H

#include "shared_bpf.h"

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define ROOTD_MAX_UIDS 2048
#define ROOTD_MAX_CIDRS 128

enum rootd_mode {
    ROOTD_MODE_EBPF = 0,
    ROOTD_MODE_TPROXY = 1,
};

struct rootd_cidr_v4 {
    uint32_t prefixlen;
    uint8_t addr[4];
    char text[32];
};

struct rootd_cidr_v6 {
    uint32_t prefixlen;
    uint8_t addr[16];
    char text[64];
};

struct rootd_config {
    enum rootd_mode mode;
    uint16_t socks_port;
    uint16_t dns_port;
    uint16_t bridge_tcp_port;
    uint16_t bridge_udp_port;
    uint32_t app_uid;
    uint8_t uid_mode;
    uint32_t uids[ROOTD_MAX_UIDS];
    size_t uid_count;
    bool hijack_dns;
    bool udp_proxy;
    bool ipv6;
    struct rootd_cidr_v4 bypass_v4[ROOTD_MAX_CIDRS];
    size_t bypass_v4_count;
    struct rootd_cidr_v6 bypass_v6[ROOTD_MAX_CIDRS];
    size_t bypass_v6_count;
    char state_dir[PATH_MAX];
};

struct rootd_bpf_runtime {
    int cfg_map_fd;
    int uid_map_fd;
    int bypass_v4_fd;
    int bypass_v6_fd;
    int cookie_map_fd;
    int tcp_nat_map_fd;
    int dns_cookie_map_fd;
    int prog_fds[16];
    int link_fds[16];
    uint32_t attach_types[16];
    int cgroup_fd;
    size_t attached_count;
    bool used_bpf_link;
    bool dns_hooks_attached;
};

struct rootd_probe_info {
    bool root_available;
    int uid;
    char kernel[128];
    char cgroup2_path[256];
    bool bpf_syscall;
    bool bpf_link;
    bool ebpf_supported;
    bool tproxy_supported;
    bool iptables;
    bool ip6tables;
    char reason[256];
};

/* Общие утилиты */
int rootd_run_cmd(const char *const argv[], bool quiet);
bool rootd_find_binary(const char *name, char *out, size_t out_sz);
void rootd_json_escape(const char *src, char *dst, size_t dst_sz);

/* config.c */
int rootd_load_config(const char *path, struct rootd_config *cfg, char *err, size_t err_sz);

/* bpf_loader.c */
void rootd_bpf_probe(struct rootd_probe_info *info);
int rootd_bpf_start(struct rootd_bpf_runtime *rt, const struct rootd_config *cfg, char *err, size_t err_sz);
int rootd_bpf_sync_config(struct rootd_bpf_runtime *rt, const struct rootd_config *cfg, char *err, size_t err_sz);
int rootd_bpf_lookup_tcp_nat(const struct rootd_bpf_runtime *rt, uint32_t family, uint16_t local_port, struct tachyon_orig_dst *out);
void rootd_bpf_stop(struct rootd_bpf_runtime *rt, const char *state_dir);
void rootd_bpf_cleanup_legacy(const char *state_dir);

/* iptables_ctl.c */
void rootd_iptables_probe(struct rootd_probe_info *info);
int rootd_iptables_apply(const struct rootd_config *cfg, bool need_tcp_tproxy, bool need_udp_tproxy, bool need_dns_nat, char *err, size_t err_sz);
void rootd_iptables_cleanup(void);

/* socks_bridge.c */
int rootd_bridge_run(
    const struct rootd_config *cfg_init,
    const char *config_path,
    struct rootd_bpf_runtime *bpf_rt,
    bool bpf_active,
    bool udp_tproxy_active,
    bool dns_nat_active,
    const char *ready_mode,
    const char *ready_udp_mode,
    bool ready_dns,
    const char *ready_dns_backend,
    bool ready_bpf_link);

#endif
