#ifndef TACHYON_SHARED_BPF_H
#define TACHYON_SHARED_BPF_H

#ifndef __TACHYON_BPF_SIDE__
#include <linux/types.h>
#else
typedef unsigned char __u8;
typedef unsigned short __u16;
typedef unsigned int __u32;
typedef unsigned long long __u64;
#endif

#define TACHYON_UID_MODE_ALL 0
#define TACHYON_UID_MODE_ALLOW 1
#define TACHYON_UID_MODE_DENY 2

#define TACHYON_AF_INET 2
#define TACHYON_AF_INET6 10

#define TACHYON_FWMARK_TPROXY 0x2a00U
#define TACHYON_FWMARK_BYPASS 0x2a01U
#define TACHYON_ROUTE_TABLE 168U

struct tachyon_bpf_map_def {
    __u32 type;
    __u32 key_size;
    __u32 value_size;
    __u32 max_entries;
    __u32 map_flags;
};

struct tachyon_cfg {
    __u32 app_uid;
    __u8 uid_mode;
    __u8 hijack_dns;
    __u8 ipv6_enabled;
    __u8 pad0;
    __u16 bridge_tcp_port;
    __u16 dns_port;
    __u32 pad1;
};

struct tachyon_orig_dst {
    __u8 family;
    __u8 pad0;
    __u16 port_be;
    __u32 addr[4];
    __u32 uid;
};

struct tachyon_tcp_nat_key {
    __u32 family;
    __u32 local_port;
};

struct tachyon_lpm_v4_key {
    __u32 prefixlen;
    __u8 addr[4];
};

struct tachyon_lpm_v6_key {
    __u32 prefixlen;
    __u8 addr[16];
};

#endif
