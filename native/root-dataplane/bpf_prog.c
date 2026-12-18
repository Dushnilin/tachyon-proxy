#define __TACHYON_BPF_SIDE__
#include "shared_bpf.h"

#define SEC(NAME) __attribute__((section(NAME), used))

#define BPF_MAP_TYPE_HASH 1U
#define BPF_MAP_TYPE_ARRAY 2U
#define BPF_MAP_TYPE_LRU_HASH 9U
#define BPF_MAP_TYPE_LPM_TRIE 11U

#define BPF_F_NO_PREALLOC 1U
#define BPF_ANY 0ULL

#define SOCK_STREAM 1U
#define SOCK_DGRAM 2U
#define IPPROTO_TCP 6U
#define IPPROTO_UDP 17U

#define BPF_SOCK_OPS_TCP_CONNECT_CB 3U
#define BPF_SOCK_OPS_ACTIVE_ESTABLISHED_CB 4U

#define AID_DNS 1051U

#define bpf_htons(x) ((__u16)__builtin_bswap16((__u16)(x)))
#define bpf_ntohs(x) ((__u16)__builtin_bswap16((__u16)(x)))
#define bpf_htonl(x) ((__u32)__builtin_bswap32((__u32)(x)))
#define bpf_ntohl(x) ((__u32)__builtin_bswap32((__u32)(x)))

struct bpf_sock_addr_ctx {
    __u32 user_family;
    __u32 user_ip4;
    __u32 user_ip6[4];
    __u32 user_port;
    __u32 family;
    __u32 type;
    __u32 protocol;
    __u32 msg_src_ip4;
    __u32 msg_src_ip6[4];
    __u64 sk;
};

struct bpf_sock_ops_ctx {
    __u32 op;
    __u32 args[4];
    __u32 family;
    __u32 remote_ip4;
    __u32 local_ip4;
    __u32 remote_ip6[4];
    __u32 local_ip6[4];
    __u32 remote_port;
    __u32 local_port;
};

static void *(*const bpf_map_lookup_elem)(void *map, const void *key) =
    (void *)1;
static long (*const bpf_map_update_elem)(void *map, const void *key,
                                         const void *value, __u64 flags) =
    (void *)2;
static __u64 (*const bpf_get_current_uid_gid)(void) = (void *)15;
static __u64 (*const bpf_get_socket_cookie)(void *ctx) = (void *)46;

SEC("maps")
struct tachyon_bpf_map_def cfg_map = {
    .type = BPF_MAP_TYPE_ARRAY,
    .key_size = sizeof(__u32),
    .value_size = sizeof(struct tachyon_cfg),
    .max_entries = 1,
    .map_flags = 0,
};

SEC("maps")
struct tachyon_bpf_map_def uid_map = {
    .type = BPF_MAP_TYPE_HASH,
    .key_size = sizeof(__u32),
    .value_size = sizeof(__u8),
    .max_entries = 4096,
    .map_flags = 0,
};

SEC("maps")
struct tachyon_bpf_map_def bypass_v4 = {
    .type = BPF_MAP_TYPE_LPM_TRIE,
    .key_size = sizeof(struct tachyon_lpm_v4_key),
    .value_size = sizeof(__u8),
    .max_entries = 256,
    .map_flags = BPF_F_NO_PREALLOC,
};

SEC("maps")
struct tachyon_bpf_map_def bypass_v6 = {
    .type = BPF_MAP_TYPE_LPM_TRIE,
    .key_size = sizeof(struct tachyon_lpm_v6_key),
    .value_size = sizeof(__u8),
    .max_entries = 256,
    .map_flags = BPF_F_NO_PREALLOC,
};

SEC("maps")
struct tachyon_bpf_map_def cookie_map = {
    .type = BPF_MAP_TYPE_LRU_HASH,
    .key_size = sizeof(__u64),
    .value_size = sizeof(struct tachyon_orig_dst),
    .max_entries = 16384,
    .map_flags = 0,
};

SEC("maps")
struct tachyon_bpf_map_def tcp_nat_map = {
    .type = BPF_MAP_TYPE_LRU_HASH,
    .key_size = sizeof(struct tachyon_tcp_nat_key),
    .value_size = sizeof(struct tachyon_orig_dst),
    .max_entries = 16384,
    .map_flags = 0,
};

SEC("maps")
struct tachyon_bpf_map_def dns_cookie_map = {
    .type = BPF_MAP_TYPE_LRU_HASH,
    .key_size = sizeof(__u64),
    .value_size = sizeof(struct tachyon_orig_dst),
    .max_entries = 8192,
    .map_flags = 0,
};

static __inline __attribute__((always_inline)) struct tachyon_cfg *load_cfg(void) {
    __u32 key = 0;
    return (struct tachyon_cfg *)bpf_map_lookup_elem(&cfg_map, &key);
}

static __inline __attribute__((always_inline)) int uid_should_proxy(
    const struct tachyon_cfg *cfg,
    __u32 uid,
    int is_dns) {
    if (uid == cfg->app_uid) {
        return 0;
    }
    if (cfg->uid_mode == TACHYON_UID_MODE_ALL) {
        return 1;
    }
    if (is_dns && (uid == 0U || uid == AID_DNS)) {
        return 1;
    }
    __u8 *found = (__u8 *)bpf_map_lookup_elem(&uid_map, &uid);
    if (cfg->uid_mode == TACHYON_UID_MODE_ALLOW) {
        return found != 0;
    }
    if (cfg->uid_mode == TACHYON_UID_MODE_DENY) {
        return found == 0;
    }
    return 1;
}

static __inline __attribute__((always_inline)) int is_v4_loopback_or_special(__u32 ip_be) {
    __u32 host = bpf_ntohl(ip_be);
    if ((host & 0xFF000000U) == 0x7F000000U) return 1;
    if ((host & 0xFF000000U) == 0x00000000U) return 1;
    if ((host & 0xE0000000U) == 0xE0000000U) return 1;
    return 0;
}

static __inline __attribute__((always_inline)) int is_v4_fakeip(__u32 ip_be) {
    __u32 host = bpf_ntohl(ip_be);
    return (host & 0xFFFE0000U) == 0xC6120000U;
}

static __inline __attribute__((always_inline)) int is_v4_bypassed(__u32 ip_be) {
    if (is_v4_loopback_or_special(ip_be)) {
        return 1;
    }
    if (is_v4_fakeip(ip_be)) {
        return 0;
    }
    struct tachyon_lpm_v4_key key;
    __builtin_memset(&key, 0, sizeof(key));
    key.prefixlen = 32;
    key.addr[0] = (__u8)(ip_be & 0xFFU);
    key.addr[1] = (__u8)((ip_be >> 8) & 0xFFU);
    key.addr[2] = (__u8)((ip_be >> 16) & 0xFFU);
    key.addr[3] = (__u8)((ip_be >> 24) & 0xFFU);
    return bpf_map_lookup_elem(&bypass_v4, &key) != 0;
}

static __inline __attribute__((always_inline)) int is_v4_mapped_v6(const __u32 ip6[4]) {
    return ip6[0] == 0U && ip6[1] == 0U && ip6[2] == bpf_htonl(0x0000FFFFU);
}

static __inline __attribute__((always_inline)) int is_v6_loopback_or_special(const __u32 ip6[4]) {
    if (ip6[0] == 0U && ip6[1] == 0U && ip6[2] == 0U &&
        (ip6[3] == 0U || ip6[3] == bpf_htonl(1U))) {
        return 1;
    }
    __u32 w0 = bpf_ntohl(ip6[0]);
    if ((w0 & 0xFFC00000U) == 0xFE800000U) return 1;
    if ((w0 & 0xFF000000U) == 0xFF000000U) return 1;
    return 0;
}

static __inline __attribute__((always_inline)) int is_v6_fakeip(const __u32 ip6[4]) {
    __u32 w0 = bpf_ntohl(ip6[0]);
    return (w0 & 0xFFFFC000U) == 0xFC000000U;
}

static __inline __attribute__((always_inline)) int is_v6_bypassed(const __u32 ip6[4]) {
    if (is_v6_loopback_or_special(ip6)) {
        return 1;
    }
    if (is_v6_fakeip(ip6)) {
        return 0;
    }
    struct tachyon_lpm_v6_key key;
    __builtin_memset(&key, 0, sizeof(key));
    key.prefixlen = 128;
    for (int i = 0; i < 4; i++) {
        __u32 w = ip6[i];
        key.addr[i * 4 + 0] = (__u8)(w & 0xFFU);
        key.addr[i * 4 + 1] = (__u8)((w >> 8) & 0xFFU);
        key.addr[i * 4 + 2] = (__u8)((w >> 16) & 0xFFU);
        key.addr[i * 4 + 3] = (__u8)((w >> 24) & 0xFFU);
    }
    return bpf_map_lookup_elem(&bypass_v6, &key) != 0;
}

SEC("cgroup/connect4")
int tachyon_connect4(struct bpf_sock_addr_ctx *ctx) {
    struct tachyon_cfg *cfg = load_cfg();
    if (!cfg) return 1;

    __u32 uid = (__u32)(bpf_get_current_uid_gid() & 0xFFFFFFFFULL);
    __u16 dport_be = (__u16)(ctx->user_port & 0xFFFFU);
    int is_dns = (dport_be == bpf_htons(53U));

    if (ctx->type == SOCK_STREAM) {
        if (!uid_should_proxy(cfg, uid, is_dns)) return 1;
        int is_tcp_dns = (cfg->hijack_dns && is_dns && cfg->dns_port != 0U);
        if (is_tcp_dns ? is_v4_loopback_or_special(ctx->user_ip4)
                       : is_v4_bypassed(ctx->user_ip4)) {
            return 1;
        }

        __u16 target_port = is_tcp_dns ? cfg->dns_port : cfg->bridge_tcp_port;
        if (target_port == 0U) return 1;

        struct tachyon_orig_dst orig;
        __builtin_memset(&orig, 0, sizeof(orig));
        orig.family = TACHYON_AF_INET;
        orig.port_be = dport_be;
        orig.addr[0] = ctx->user_ip4;
        orig.uid = uid;

        __u64 cookie = bpf_get_socket_cookie(ctx);
        bpf_map_update_elem(&cookie_map, &cookie, &orig, BPF_ANY);

        ctx->user_ip4 = bpf_htonl(0x7F000001U);
        ctx->user_port = (__u32)bpf_htons(target_port);
        return 1;
    }

    if (ctx->type == SOCK_DGRAM && cfg->hijack_dns && is_dns && cfg->dns_port != 0U) {
        if (!uid_should_proxy(cfg, uid, 1)) return 1;
        if (is_v4_loopback_or_special(ctx->user_ip4)) return 1;

        struct tachyon_orig_dst orig;
        __builtin_memset(&orig, 0, sizeof(orig));
        orig.family = TACHYON_AF_INET;
        orig.port_be = dport_be;
        orig.addr[0] = ctx->user_ip4;
        orig.uid = uid;

        __u64 cookie = bpf_get_socket_cookie(ctx);
        bpf_map_update_elem(&cookie_map, &cookie, &orig, BPF_ANY);
        bpf_map_update_elem(&dns_cookie_map, &cookie, &orig, BPF_ANY);

        ctx->user_ip4 = bpf_htonl(0x7F000001U);
        ctx->user_port = (__u32)bpf_htons(cfg->dns_port);
    }
    return 1;
}

SEC("cgroup/connect6")
int tachyon_connect6(struct bpf_sock_addr_ctx *ctx) {
    struct tachyon_cfg *cfg = load_cfg();
    if (!cfg) return 1;

    __u32 ip6[4];
    ip6[0] = ctx->user_ip6[0];
    ip6[1] = ctx->user_ip6[1];
    ip6[2] = ctx->user_ip6[2];
    ip6[3] = ctx->user_ip6[3];

    __u32 uid = (__u32)(bpf_get_current_uid_gid() & 0xFFFFFFFFULL);
    __u16 dport_be = (__u16)(ctx->user_port & 0xFFFFU);
    int is_dns = (dport_be == bpf_htons(53U));
    int v4_mapped = is_v4_mapped_v6(ip6);

    if (v4_mapped) {
        __u32 ip4 = ip6[3];
        if (ctx->type == SOCK_STREAM) {
            if (!uid_should_proxy(cfg, uid, is_dns)) return 1;
            int is_tcp_dns = (cfg->hijack_dns && is_dns && cfg->dns_port != 0U);
            if (is_tcp_dns ? is_v4_loopback_or_special(ip4)
                           : is_v4_bypassed(ip4)) {
                return 1;
            }

            __u16 target_port = is_tcp_dns ? cfg->dns_port : cfg->bridge_tcp_port;
            if (target_port == 0U) return 1;

            struct tachyon_orig_dst orig;
            __builtin_memset(&orig, 0, sizeof(orig));
            orig.family = TACHYON_AF_INET;
            orig.port_be = dport_be;
            orig.addr[0] = ip4;
            orig.uid = uid;

            __u64 cookie = bpf_get_socket_cookie(ctx);
            bpf_map_update_elem(&cookie_map, &cookie, &orig, BPF_ANY);

            ctx->user_ip6[0] = 0U;
            ctx->user_ip6[1] = 0U;
            ctx->user_ip6[2] = bpf_htonl(0x0000FFFFU);
            ctx->user_ip6[3] = bpf_htonl(0x7F000001U);
            ctx->user_port = (__u32)bpf_htons(target_port);
            return 1;
        }
        if (ctx->type == SOCK_DGRAM && cfg->hijack_dns && is_dns && cfg->dns_port != 0U) {
            if (!uid_should_proxy(cfg, uid, 1)) return 1;
            if (is_v4_loopback_or_special(ip4)) return 1;

            struct tachyon_orig_dst orig;
            __builtin_memset(&orig, 0, sizeof(orig));
            orig.family = TACHYON_AF_INET;
            orig.port_be = dport_be;
            orig.addr[0] = ip4;
            orig.uid = uid;

            __u64 cookie = bpf_get_socket_cookie(ctx);
            bpf_map_update_elem(&cookie_map, &cookie, &orig, BPF_ANY);
            bpf_map_update_elem(&dns_cookie_map, &cookie, &orig, BPF_ANY);

            ctx->user_ip6[0] = 0U;
            ctx->user_ip6[1] = 0U;
            ctx->user_ip6[2] = bpf_htonl(0x0000FFFFU);
            ctx->user_ip6[3] = bpf_htonl(0x7F000001U);
            ctx->user_port = (__u32)bpf_htons(cfg->dns_port);
        }
        return 1;
    }

    if (!cfg->ipv6_enabled) return 1;

    if (ctx->type == SOCK_STREAM) {
        if (!uid_should_proxy(cfg, uid, is_dns)) return 1;
        int is_tcp_dns = (cfg->hijack_dns && is_dns && cfg->dns_port != 0U);
        if (is_tcp_dns ? is_v6_loopback_or_special(ip6)
                       : is_v6_bypassed(ip6)) {
            return 1;
        }

        __u16 target_port = is_tcp_dns ? cfg->dns_port : cfg->bridge_tcp_port;
        if (target_port == 0U) return 1;

        struct tachyon_orig_dst orig;
        __builtin_memset(&orig, 0, sizeof(orig));
        orig.family = TACHYON_AF_INET6;
        orig.port_be = dport_be;
        orig.addr[0] = ip6[0];
        orig.addr[1] = ip6[1];
        orig.addr[2] = ip6[2];
        orig.addr[3] = ip6[3];
        orig.uid = uid;

        __u64 cookie = bpf_get_socket_cookie(ctx);
        bpf_map_update_elem(&cookie_map, &cookie, &orig, BPF_ANY);

        ctx->user_ip6[0] = 0U;
        ctx->user_ip6[1] = 0U;
        ctx->user_ip6[2] = 0U;
        ctx->user_ip6[3] = bpf_htonl(1U);
        ctx->user_port = (__u32)bpf_htons(target_port);
        return 1;
    }

    if (ctx->type == SOCK_DGRAM && cfg->hijack_dns && is_dns && cfg->dns_port != 0U) {
        if (!uid_should_proxy(cfg, uid, 1)) return 1;
        if (is_v6_loopback_or_special(ip6)) return 1;

        struct tachyon_orig_dst orig;
        __builtin_memset(&orig, 0, sizeof(orig));
        orig.family = TACHYON_AF_INET6;
        orig.port_be = dport_be;
        orig.addr[0] = ip6[0];
        orig.addr[1] = ip6[1];
        orig.addr[2] = ip6[2];
        orig.addr[3] = ip6[3];
        orig.uid = uid;

        __u64 cookie = bpf_get_socket_cookie(ctx);
        bpf_map_update_elem(&cookie_map, &cookie, &orig, BPF_ANY);
        bpf_map_update_elem(&dns_cookie_map, &cookie, &orig, BPF_ANY);

        ctx->user_ip6[0] = 0U;
        ctx->user_ip6[1] = 0U;
        ctx->user_ip6[2] = 0U;
        ctx->user_ip6[3] = bpf_htonl(1U);
        ctx->user_port = (__u32)bpf_htons(cfg->dns_port);
    }
    return 1;
}

SEC("sockops")
int tachyon_sockops(struct bpf_sock_ops_ctx *skops) {
    if (skops->op != BPF_SOCK_OPS_TCP_CONNECT_CB &&
        skops->op != BPF_SOCK_OPS_ACTIVE_ESTABLISHED_CB) {
        return 1;
    }
    if (skops->local_port == 0U) {
        return 1;
    }
    __u64 cookie = bpf_get_socket_cookie(skops);
    struct tachyon_orig_dst *dst =
        (struct tachyon_orig_dst *)bpf_map_lookup_elem(&cookie_map, &cookie);
    if (!dst) {
        return 1;
    }
    struct tachyon_tcp_nat_key nat_key;
    __builtin_memset(&nat_key, 0, sizeof(nat_key));
    nat_key.family = (__u32)dst->family;
    nat_key.local_port = skops->local_port;
    bpf_map_update_elem(&tcp_nat_map, &nat_key, dst, BPF_ANY);
    return 1;
}

SEC("cgroup/getpeername4")
int tachyon_getpeername4(struct bpf_sock_addr_ctx *ctx) {
    struct tachyon_cfg *cfg = load_cfg();
    if (!cfg) return 1;
    if (ctx->user_ip4 != bpf_htonl(0x7F000001U)) return 1;
    __u16 port_be = (__u16)(ctx->user_port & 0xFFFFU);
    if (port_be != bpf_htons(cfg->bridge_tcp_port) &&
        !(cfg->dns_port != 0U && port_be == bpf_htons(cfg->dns_port))) {
        return 1;
    }
    __u64 cookie = bpf_get_socket_cookie(ctx);
    struct tachyon_orig_dst *orig =
        (struct tachyon_orig_dst *)bpf_map_lookup_elem(&cookie_map, &cookie);
    if (!orig || orig->family != TACHYON_AF_INET) return 1;
    ctx->user_ip4 = orig->addr[0];
    ctx->user_port = (__u32)orig->port_be;
    return 1;
}

SEC("cgroup/getpeername6")
int tachyon_getpeername6(struct bpf_sock_addr_ctx *ctx) {
    struct tachyon_cfg *cfg = load_cfg();
    if (!cfg) return 1;
    __u32 ip6[4];
    ip6[0] = ctx->user_ip6[0];
    ip6[1] = ctx->user_ip6[1];
    ip6[2] = ctx->user_ip6[2];
    ip6[3] = ctx->user_ip6[3];
    int is_loop4 = is_v4_mapped_v6(ip6) && ip6[3] == bpf_htonl(0x7F000001U);
    int is_loop6 = (ip6[0] == 0U && ip6[1] == 0U && ip6[2] == 0U && ip6[3] == bpf_htonl(1U));
    if (!is_loop4 && !is_loop6) return 1;

    __u16 port_be = (__u16)(ctx->user_port & 0xFFFFU);
    if (port_be != bpf_htons(cfg->bridge_tcp_port) &&
        !(cfg->dns_port != 0U && port_be == bpf_htons(cfg->dns_port))) {
        return 1;
    }
    __u64 cookie = bpf_get_socket_cookie(ctx);
    struct tachyon_orig_dst *orig =
        (struct tachyon_orig_dst *)bpf_map_lookup_elem(&cookie_map, &cookie);
    if (!orig) return 1;
    if (orig->family == TACHYON_AF_INET) {
        ctx->user_ip6[0] = 0U;
        ctx->user_ip6[1] = 0U;
        ctx->user_ip6[2] = bpf_htonl(0x0000FFFFU);
        ctx->user_ip6[3] = orig->addr[0];
        ctx->user_port = (__u32)orig->port_be;
    } else if (orig->family == TACHYON_AF_INET6) {
        ctx->user_ip6[0] = orig->addr[0];
        ctx->user_ip6[1] = orig->addr[1];
        ctx->user_ip6[2] = orig->addr[2];
        ctx->user_ip6[3] = orig->addr[3];
        ctx->user_port = (__u32)orig->port_be;
    }
    return 1;
}

SEC("cgroup/sendmsg4")
int tachyon_sendmsg4(struct bpf_sock_addr_ctx *ctx) {
    struct tachyon_cfg *cfg = load_cfg();
    if (!cfg || !cfg->hijack_dns || cfg->dns_port == 0U) return 1;

    __u16 dport_be = (__u16)(ctx->user_port & 0xFFFFU);
    if (dport_be != bpf_htons(53U)) return 1;
    if (is_v4_loopback_or_special(ctx->user_ip4)) return 1;

    __u32 uid = (__u32)(bpf_get_current_uid_gid() & 0xFFFFFFFFULL);
    if (!uid_should_proxy(cfg, uid, 1)) return 1;

    struct tachyon_orig_dst orig;
    __builtin_memset(&orig, 0, sizeof(orig));
    orig.family = TACHYON_AF_INET;
    orig.port_be = dport_be;
    orig.addr[0] = ctx->user_ip4;
    orig.uid = uid;

    __u64 cookie = bpf_get_socket_cookie(ctx);
    bpf_map_update_elem(&dns_cookie_map, &cookie, &orig, BPF_ANY);

    ctx->user_ip4 = bpf_htonl(0x7F000001U);
    ctx->user_port = (__u32)bpf_htons(cfg->dns_port);
    return 1;
}

SEC("cgroup/recvmsg4")
int tachyon_recvmsg4(struct bpf_sock_addr_ctx *ctx) {
    struct tachyon_cfg *cfg = load_cfg();
    if (!cfg || !cfg->hijack_dns || cfg->dns_port == 0U) return 1;

    __u16 sport_be = (__u16)(ctx->user_port & 0xFFFFU);
    if (sport_be != bpf_htons(cfg->dns_port)) return 1;
    if (ctx->user_ip4 != bpf_htonl(0x7F000001U)) return 1;

    __u64 cookie = bpf_get_socket_cookie(ctx);
    struct tachyon_orig_dst *orig =
        (struct tachyon_orig_dst *)bpf_map_lookup_elem(&dns_cookie_map, &cookie);
    if (!orig || orig->family != TACHYON_AF_INET) return 1;

    ctx->user_ip4 = orig->addr[0];
    ctx->user_port = (__u32)orig->port_be;
    return 1;
}

SEC("cgroup/sendmsg6")
int tachyon_sendmsg6(struct bpf_sock_addr_ctx *ctx) {
    struct tachyon_cfg *cfg = load_cfg();
    if (!cfg || !cfg->hijack_dns || cfg->dns_port == 0U) return 1;

    __u16 dport_be = (__u16)(ctx->user_port & 0xFFFFU);
    if (dport_be != bpf_htons(53U)) return 1;

    __u32 ip6[4];
    ip6[0] = ctx->user_ip6[0];
    ip6[1] = ctx->user_ip6[1];
    ip6[2] = ctx->user_ip6[2];
    ip6[3] = ctx->user_ip6[3];

    __u32 uid = (__u32)(bpf_get_current_uid_gid() & 0xFFFFFFFFULL);
    if (!uid_should_proxy(cfg, uid, 1)) return 1;

    if (is_v4_mapped_v6(ip6)) {
        if (is_v4_loopback_or_special(ip6[3])) return 1;
        struct tachyon_orig_dst orig;
        __builtin_memset(&orig, 0, sizeof(orig));
        orig.family = TACHYON_AF_INET;
        orig.port_be = dport_be;
        orig.addr[0] = ip6[3];
        orig.uid = uid;

        __u64 cookie = bpf_get_socket_cookie(ctx);
        bpf_map_update_elem(&dns_cookie_map, &cookie, &orig, BPF_ANY);

        ctx->user_ip6[0] = 0U;
        ctx->user_ip6[1] = 0U;
        ctx->user_ip6[2] = bpf_htonl(0x0000FFFFU);
        ctx->user_ip6[3] = bpf_htonl(0x7F000001U);
        ctx->user_port = (__u32)bpf_htons(cfg->dns_port);
        return 1;
    }

    if (!cfg->ipv6_enabled || is_v6_loopback_or_special(ip6)) return 1;

    struct tachyon_orig_dst orig;
    __builtin_memset(&orig, 0, sizeof(orig));
    orig.family = TACHYON_AF_INET6;
    orig.port_be = dport_be;
    orig.addr[0] = ip6[0];
    orig.addr[1] = ip6[1];
    orig.addr[2] = ip6[2];
    orig.addr[3] = ip6[3];
    orig.uid = uid;

    __u64 cookie = bpf_get_socket_cookie(ctx);
    bpf_map_update_elem(&dns_cookie_map, &cookie, &orig, BPF_ANY);

    ctx->user_ip6[0] = 0U;
    ctx->user_ip6[1] = 0U;
    ctx->user_ip6[2] = 0U;
    ctx->user_ip6[3] = bpf_htonl(1U);
    ctx->user_port = (__u32)bpf_htons(cfg->dns_port);
    return 1;
}

SEC("cgroup/recvmsg6")
int tachyon_recvmsg6(struct bpf_sock_addr_ctx *ctx) {
    struct tachyon_cfg *cfg = load_cfg();
    if (!cfg || !cfg->hijack_dns || cfg->dns_port == 0U) return 1;

    __u16 sport_be = (__u16)(ctx->user_port & 0xFFFFU);
    if (sport_be != bpf_htons(cfg->dns_port)) return 1;

    __u32 ip6[4];
    ip6[0] = ctx->user_ip6[0];
    ip6[1] = ctx->user_ip6[1];
    ip6[2] = ctx->user_ip6[2];
    ip6[3] = ctx->user_ip6[3];

    int is_loop4 = is_v4_mapped_v6(ip6) && ip6[3] == bpf_htonl(0x7F000001U);
    int is_loop6 = (ip6[0] == 0U && ip6[1] == 0U && ip6[2] == 0U && ip6[3] == bpf_htonl(1U));
    if (!is_loop4 && !is_loop6) return 1;

    __u64 cookie = bpf_get_socket_cookie(ctx);
    struct tachyon_orig_dst *orig =
        (struct tachyon_orig_dst *)bpf_map_lookup_elem(&dns_cookie_map, &cookie);
    if (!orig) return 1;

    if (orig->family == TACHYON_AF_INET) {
        ctx->user_ip6[0] = 0U;
        ctx->user_ip6[1] = 0U;
        ctx->user_ip6[2] = bpf_htonl(0x0000FFFFU);
        ctx->user_ip6[3] = orig->addr[0];
        ctx->user_port = (__u32)orig->port_be;
    } else if (orig->family == TACHYON_AF_INET6) {
        ctx->user_ip6[0] = orig->addr[0];
        ctx->user_ip6[1] = orig->addr[1];
        ctx->user_ip6[2] = orig->addr[2];
        ctx->user_ip6[3] = orig->addr[3];
        ctx->user_port = (__u32)orig->port_be;
    }
    return 1;
}

char _license[] SEC("license") = "GPL";
