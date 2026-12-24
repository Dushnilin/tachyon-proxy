#include "rootd.h"
#include "tachyon_bpf_embed.h"

#include <errno.h>
#include <fcntl.h>
#include <linux/bpf.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <unistd.h>

#ifndef SYS_bpf
#if defined(__aarch64__)
#define SYS_bpf 280
#elif defined(__arm__)
#define SYS_bpf 386
#elif defined(__x86_64__)
#define SYS_bpf 321
#elif defined(__i386__)
#define SYS_bpf 357
#else
#error "Unsupported architecture for SYS_bpf"
#endif
#endif

#define EM_BPF_ARCH 247U
#define ELF_SHT_SYMTAB 2U
#define ELF_SHT_STRTAB 3U
#define ELF_SHT_REL 9U
#define R_BPF_64_64_TYPE 1U

struct elf64_ehdr_min {
    uint8_t e_ident[16];
    uint16_t e_type;
    uint16_t e_machine;
    uint32_t e_version;
    uint64_t e_entry;
    uint64_t e_phoff;
    uint64_t e_shoff;
    uint32_t e_flags;
    uint16_t e_ehsize;
    uint16_t e_phentsize;
    uint16_t e_phnum;
    uint16_t e_shentsize;
    uint16_t e_shnum;
    uint16_t e_shstrndx;
};

struct elf64_shdr_min {
    uint32_t sh_name;
    uint32_t sh_type;
    uint64_t sh_flags;
    uint64_t sh_addr;
    uint64_t sh_offset;
    uint64_t sh_size;
    uint32_t sh_link;
    uint32_t sh_info;
    uint64_t sh_addralign;
    uint64_t sh_entsize;
};

struct elf64_sym_min {
    uint32_t st_name;
    uint8_t st_info;
    uint8_t st_other;
    uint16_t st_shndx;
    uint64_t st_value;
    uint64_t st_size;
};

struct elf64_rel_min {
    uint64_t r_offset;
    uint64_t r_info;
};

static long sys_bpf_call(enum bpf_cmd cmd, union bpf_attr *attr, size_t size) {
    return syscall(SYS_bpf, cmd, attr, size);
}

static size_t append_unique_path(char paths[][256], size_t count, size_t max_paths, const char *p) {
    if (!p || p[0] == '\0' || count >= max_paths) return count;
    for (size_t i = 0; i < count; i++) {
        if (strcmp(paths[i], p) == 0) return count;
    }
    snprintf(paths[count], 256, "%s", p);
    return count + 1;
}

static size_t collect_cgroup2_paths(char paths[][256], size_t max_paths) {
    char raw[16][256];
    size_t raw_cnt = 0;

    FILE *f = fopen("/proc/mounts", "r");
    if (f) {
        char line[512];
        while (fgets(line, sizeof(line), f)) {
            char dev[128], mnt[256], fs[64];
            if (sscanf(line, "%127s %255s %63s", dev, mnt, fs) == 3) {
                if (strcmp(fs, "cgroup2") == 0) {
                    raw_cnt = append_unique_path(raw, raw_cnt, 16, mnt);
                }
            }
        }
        fclose(f);
    }

    size_t out_cnt = 0;
    static const char *const k_priority[] = { "/sys/fs/cgroup", "/dev/cg2_bpf" };
    for (size_t p = 0; p < sizeof(k_priority) / sizeof(k_priority[0]); p++) {
        for (size_t i = 0; i < raw_cnt; i++) {
            if (strcmp(raw[i], k_priority[p]) == 0) {
                out_cnt = append_unique_path(paths, out_cnt, max_paths, raw[i]);
            }
        }
    }
    for (size_t i = 0; i < raw_cnt; i++) {
        out_cnt = append_unique_path(paths, out_cnt, max_paths, raw[i]);
    }

    struct stat st;
    if (stat("/sys/fs/cgroup/cgroup.procs", &st) == 0) {
        out_cnt = append_unique_path(paths, out_cnt, max_paths, "/sys/fs/cgroup");
    }
    if (stat("/dev/cg2_bpf/cgroup.procs", &st) == 0 ||
        (stat("/dev/cg2_bpf", &st) == 0 && S_ISDIR(st.st_mode))) {
        out_cnt = append_unique_path(paths, out_cnt, max_paths, "/dev/cg2_bpf");
    }
    return out_cnt;
}

static int attach_bpf_prog_to_cgroup(int cg_fd, int prog_fd, enum bpf_attach_type attach_type,
                                     int *out_link_fd, char *err, size_t err_sz) {
    union bpf_attr link_attr;
    memset(&link_attr, 0, sizeof(link_attr));
    link_attr.link_create.prog_fd = (uint32_t)prog_fd;
    link_attr.link_create.target_fd = (uint32_t)cg_fd;
    link_attr.link_create.attach_type = (uint32_t)attach_type;
    int link_fd = (int)sys_bpf_call(BPF_LINK_CREATE, &link_attr, sizeof(link_attr));
    if (link_fd >= 0) {
        if (out_link_fd) *out_link_fd = link_fd;
        return 0;
    }

    union bpf_attr att;
    memset(&att, 0, sizeof(att));
    att.target_fd = (uint32_t)cg_fd;
    att.attach_bpf_fd = (uint32_t)prog_fd;
    att.attach_type = (uint32_t)attach_type;
    att.attach_flags = BPF_F_ALLOW_MULTI;
    if (sys_bpf_call(BPF_PROG_ATTACH, &att, sizeof(att)) == 0) {
        if (out_link_fd) *out_link_fd = -1;
        return 0;
    }

    int multi_err = errno;
    memset(&att, 0, sizeof(att));
    att.target_fd = (uint32_t)cg_fd;
    att.attach_bpf_fd = (uint32_t)prog_fd;
    att.attach_type = (uint32_t)attach_type;
    att.attach_flags = 0;
    if (sys_bpf_call(BPF_PROG_ATTACH, &att, sizeof(att)) == 0) {
        if (out_link_fd) *out_link_fd = -1;
        return 0;
    }

    if (err && err_sz > 0) {
        snprintf(err, err_sz, "cgroup attach failed (multi: %s, single: %s)",
                 strerror(multi_err), strerror(errno));
    }
    return -1;
}

static int bpf_map_create_fd(uint32_t map_type, uint32_t key_size, uint32_t value_size,
                             uint32_t max_entries, uint32_t flags, const char *name) {
    union bpf_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.map_type = map_type;
    attr.key_size = key_size;
    attr.value_size = value_size;
    attr.max_entries = max_entries;
    attr.map_flags = flags;
    if (name) {
        snprintf(attr.map_name, sizeof(attr.map_name), "%s", name);
    }
    int fd = (int)sys_bpf_call(BPF_MAP_CREATE, &attr, sizeof(attr));
    if (fd < 0 && errno == EINVAL && name) {
        memset(&attr, 0, sizeof(attr));
        attr.map_type = map_type;
        attr.key_size = key_size;
        attr.value_size = value_size;
        attr.max_entries = max_entries;
        attr.map_flags = flags;
        fd = (int)sys_bpf_call(BPF_MAP_CREATE, &attr, sizeof(attr));
    }
    return fd;
}

static int bpf_map_update_fd(int fd, const void *key, const void *val, uint64_t flags) {
    union bpf_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.map_fd = (uint32_t)fd;
    attr.key = (uint64_t)(uintptr_t)key;
    attr.value = (uint64_t)(uintptr_t)val;
    attr.flags = flags;
    return (int)sys_bpf_call(BPF_MAP_UPDATE_ELEM, &attr, sizeof(attr));
}

static int bpf_map_lookup_fd(int fd, const void *key, void *val) {
    union bpf_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.map_fd = (uint32_t)fd;
    attr.key = (uint64_t)(uintptr_t)key;
    attr.value = (uint64_t)(uintptr_t)val;
    return (int)sys_bpf_call(BPF_MAP_LOOKUP_ELEM, &attr, sizeof(attr));
}

static int bpf_map_delete_fd(int fd, const void *key) {
    union bpf_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.map_fd = (uint32_t)fd;
    attr.key = (uint64_t)(uintptr_t)key;
    return (int)sys_bpf_call(BPF_MAP_DELETE_ELEM, &attr, sizeof(attr));
}

static int bpf_map_get_next_key_fd(int fd, const void *prev_key, void *next_key) {
    union bpf_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.map_fd = (uint32_t)fd;
    attr.key = (uint64_t)(uintptr_t)prev_key;
    attr.next_key = (uint64_t)(uintptr_t)next_key;
    return (int)sys_bpf_call(BPF_MAP_GET_NEXT_KEY, &attr, sizeof(attr));
}

static int bpf_prog_load_fd(enum bpf_prog_type prog_type, enum bpf_attach_type attach_type,
                            const struct bpf_insn *insns, uint32_t insn_cnt,
                            const char *prog_name, char *err, size_t err_sz) {
    static const char license[] = "GPL";
    union bpf_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.prog_type = (uint32_t)prog_type;
    attr.expected_attach_type = (prog_type == BPF_PROG_TYPE_SOCK_OPS)
                                    ? 0U
                                    : (uint32_t)attach_type;
    attr.insn_cnt = insn_cnt;
    attr.insns = (uint64_t)(uintptr_t)insns;
    attr.license = (uint64_t)(uintptr_t)license;
    if (prog_name) {
        snprintf(attr.prog_name, sizeof(attr.prog_name), "%s", prog_name);
    }

    int fd = (int)sys_bpf_call(BPF_PROG_LOAD, &attr, sizeof(attr));
    if (fd >= 0) return fd;

    int first_errno = errno;
    if (first_errno == EINVAL && prog_name) {
        memset(attr.prog_name, 0, sizeof(attr.prog_name));
        fd = (int)sys_bpf_call(BPF_PROG_LOAD, &attr, sizeof(attr));
        if (fd >= 0) return fd;
        first_errno = errno;
    }

    if (err && err_sz > 0 &&
        (first_errno == EACCES || first_errno == EINVAL || first_errno == E2BIG)) {
        size_t log_sz = 64 * 1024;
        char *log_buf = calloc(1, log_sz);
        if (log_buf) {
            memset(&attr, 0, sizeof(attr));
            attr.prog_type = (uint32_t)prog_type;
            attr.expected_attach_type = (prog_type == BPF_PROG_TYPE_SOCK_OPS)
                                            ? 0U
                                            : (uint32_t)attach_type;
            attr.insn_cnt = insn_cnt;
            attr.insns = (uint64_t)(uintptr_t)insns;
            attr.license = (uint64_t)(uintptr_t)license;
            attr.log_level = 1;
            attr.log_size = (uint32_t)log_sz;
            attr.log_buf = (uint64_t)(uintptr_t)log_buf;
            (void)sys_bpf_call(BPF_PROG_LOAD, &attr, sizeof(attr));
            log_buf[log_sz - 1] = '\0';
            size_t len = strlen(log_buf);
            const char *tail = (len > 384) ? (log_buf + len - 384) : log_buf;
            snprintf(err, err_sz, "bpf_prog_load(%s): %s (%s)",
                     prog_name ? prog_name : "prog", strerror(first_errno), tail);
            free(log_buf);
            return -1;
        }
    }
    if (err && err_sz > 0) {
        snprintf(err, err_sz, "bpf_prog_load(%s): %s",
                 prog_name ? prog_name : "prog", strerror(first_errno));
    }
    return -1;
}

static uint32_t bpf_get_prog_id(int prog_fd) {
    struct bpf_prog_info info;
    memset(&info, 0, sizeof(info));
    union bpf_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.info.bpf_fd = (uint32_t)prog_fd;
    attr.info.info_len = sizeof(info);
    attr.info.info = (uint64_t)(uintptr_t)&info;
    if (sys_bpf_call(BPF_OBJ_GET_INFO_BY_FD, &attr, sizeof(attr)) == 0) {
        return info.id;
    }
    return 0;
}

void rootd_bpf_probe(struct rootd_probe_info *info) {
    struct utsname uts;
    if (uname(&uts) == 0) {
        snprintf(info->kernel, sizeof(info->kernel), "%s", uts.release);
    }

    char cg_paths[16][256];
    size_t cg_cnt = collect_cgroup2_paths(cg_paths, 16);
    if (cg_cnt > 0) {
        snprintf(info->cgroup2_path, sizeof(info->cgroup2_path), "%s", cg_paths[0]);
    } else {
        info->cgroup2_path[0] = '\0';
    }

    static const struct bpf_insn trivial_insns[2] = {
        { .code = 0xb7, .dst_reg = 0, .src_reg = 0, .off = 0, .imm = 1 },
        { .code = 0x95, .dst_reg = 0, .src_reg = 0, .off = 0, .imm = 0 },
    };

    char err[256] = {0};
    int prog_fd = bpf_prog_load_fd(
        BPF_PROG_TYPE_CGROUP_SOCK_ADDR,
        BPF_CGROUP_INET4_CONNECT,
        trivial_insns,
        2,
        "tachyon_probe",
        err,
        sizeof(err));

    if (prog_fd < 0) {
        info->bpf_syscall = false;
        info->ebpf_supported = false;
        if (info->reason[0] == '\0') {
            snprintf(info->reason, sizeof(info->reason), "%s", err);
        }
        return;
    }
    info->bpf_syscall = true;

    if (cg_cnt == 0) {
        info->ebpf_supported = false;
        snprintf(info->reason, sizeof(info->reason), "cgroup2 not mounted");
        close(prog_fd);
        return;
    }

    char last_err[256] = {0};
    bool attached = false;
    for (size_t i = 0; i < cg_cnt; i++) {
        int cg_fd = open(cg_paths[i], O_RDONLY | O_DIRECTORY);
        if (cg_fd < 0) {
            snprintf(last_err, sizeof(last_err),
                     "cannot open cgroup2 %s: %s", cg_paths[i], strerror(errno));
            continue;
        }
        int link_fd = -1;
        char att_err[256] = {0};
        if (attach_bpf_prog_to_cgroup(cg_fd, prog_fd, BPF_CGROUP_INET4_CONNECT,
                                      &link_fd, att_err, sizeof(att_err)) == 0) {
            snprintf(info->cgroup2_path, sizeof(info->cgroup2_path), "%s", cg_paths[i]);
            info->ebpf_supported = true;
            info->bpf_link = (link_fd >= 0);
            if (link_fd >= 0) {
                close(link_fd);
            } else {
                union bpf_attr det;
                memset(&det, 0, sizeof(det));
                det.target_fd = (uint32_t)cg_fd;
                det.attach_bpf_fd = (uint32_t)prog_fd;
                det.attach_type = BPF_CGROUP_INET4_CONNECT;
                (void)sys_bpf_call(BPF_PROG_DETACH, &det, sizeof(det));
            }
            close(cg_fd);
            attached = true;
            break;
        }
        snprintf(last_err, sizeof(last_err), "%s: %s", cg_paths[i], att_err);
        close(cg_fd);
    }

    if (!attached) {
        info->ebpf_supported = false;
        snprintf(info->reason, sizeof(info->reason), "%s", last_err);
    }

    close(prog_fd);
}

struct map_entry_rec {
    char name[32];
    uint64_t offset;
    int fd;
};

struct prog_spec {
    const char *sec_name;
    const char *bpf_name;
    enum bpf_prog_type prog_type;
    enum bpf_attach_type attach_type;
    bool required;
};

static const struct prog_spec k_progs[] = {
    { "cgroup/connect4", "ty_conn4", BPF_PROG_TYPE_CGROUP_SOCK_ADDR, BPF_CGROUP_INET4_CONNECT, true },
    { "cgroup/connect6", "ty_conn6", BPF_PROG_TYPE_CGROUP_SOCK_ADDR, BPF_CGROUP_INET6_CONNECT, true },
    { "sockops", "ty_sockops", BPF_PROG_TYPE_SOCK_OPS, BPF_CGROUP_SOCK_OPS, true },
    { "cgroup/getpeername4", "ty_peer4", BPF_PROG_TYPE_CGROUP_SOCK_ADDR, BPF_CGROUP_INET4_GETPEERNAME, false },
    { "cgroup/getpeername6", "ty_peer6", BPF_PROG_TYPE_CGROUP_SOCK_ADDR, BPF_CGROUP_INET6_GETPEERNAME, false },
    { "cgroup/sendmsg4", "ty_send4", BPF_PROG_TYPE_CGROUP_SOCK_ADDR, BPF_CGROUP_UDP4_SENDMSG, false },
    { "cgroup/recvmsg4", "ty_recv4", BPF_PROG_TYPE_CGROUP_SOCK_ADDR, BPF_CGROUP_UDP4_RECVMSG, false },
    { "cgroup/sendmsg6", "ty_send6", BPF_PROG_TYPE_CGROUP_SOCK_ADDR, BPF_CGROUP_UDP6_SENDMSG, false },
    { "cgroup/recvmsg6", "ty_recv6", BPF_PROG_TYPE_CGROUP_SOCK_ADDR, BPF_CGROUP_UDP6_RECVMSG, false },
};

static void close_runtime_fds(struct rootd_bpf_runtime *rt) {
    for (size_t i = 0; i < 16; i++) {
        bool was_legacy = (rt->link_fds[i] < 0);
        if (rt->link_fds[i] >= 0) {
            close(rt->link_fds[i]);
            rt->link_fds[i] = -1;
        }
        if (rt->prog_fds[i] >= 0) {
            if (was_legacy && rt->cgroup_fd >= 0 && rt->attach_types[i] != 0) {
                union bpf_attr att;
                memset(&att, 0, sizeof(att));
                att.target_fd = (uint32_t)rt->cgroup_fd;
                att.attach_bpf_fd = (uint32_t)rt->prog_fds[i];
                att.attach_type = rt->attach_types[i];
                (void)sys_bpf_call(BPF_PROG_DETACH, &att, sizeof(att));
            }
            close(rt->prog_fds[i]);
            rt->prog_fds[i] = -1;
        }
        rt->attach_types[i] = 0;
    }
    if (rt->cgroup_fd >= 0) { close(rt->cgroup_fd); rt->cgroup_fd = -1; }
    if (rt->cfg_map_fd >= 0) { close(rt->cfg_map_fd); rt->cfg_map_fd = -1; }
    if (rt->uid_map_fd >= 0) { close(rt->uid_map_fd); rt->uid_map_fd = -1; }
    if (rt->bypass_v4_fd >= 0) { close(rt->bypass_v4_fd); rt->bypass_v4_fd = -1; }
    if (rt->bypass_v6_fd >= 0) { close(rt->bypass_v6_fd); rt->bypass_v6_fd = -1; }
    if (rt->cookie_map_fd >= 0) { close(rt->cookie_map_fd); rt->cookie_map_fd = -1; }
    if (rt->tcp_nat_map_fd >= 0) { close(rt->tcp_nat_map_fd); rt->tcp_nat_map_fd = -1; }
    if (rt->dns_cookie_map_fd >= 0) { close(rt->dns_cookie_map_fd); rt->dns_cookie_map_fd = -1; }
    rt->attached_count = 0;
}

static void init_runtime_fds(struct rootd_bpf_runtime *rt) {
    memset(rt, 0, sizeof(*rt));
    rt->cfg_map_fd = -1;
    rt->uid_map_fd = -1;
    rt->bypass_v4_fd = -1;
    rt->bypass_v6_fd = -1;
    rt->cookie_map_fd = -1;
    rt->tcp_nat_map_fd = -1;
    rt->dns_cookie_map_fd = -1;
    rt->cgroup_fd = -1;
    for (size_t i = 0; i < 16; i++) {
        rt->prog_fds[i] = -1;
        rt->link_fds[i] = -1;
    }
}

int rootd_bpf_start(struct rootd_bpf_runtime *rt, const struct rootd_config *cfg,
                    char *err, size_t err_sz) {
    init_runtime_fds(rt);

    const uint8_t *elf = tachyon_bpf_o;
    size_t elf_len = tachyon_bpf_o_len;
    if (elf_len < sizeof(struct elf64_ehdr_min)) {
        snprintf(err, err_sz, "embedded BPF ELF truncated");
        return -1;
    }

    struct elf64_ehdr_min eh;
    memcpy(&eh, elf, sizeof(eh));
    if (eh.e_ident[0] != 0x7f || eh.e_ident[1] != 'E' ||
        eh.e_ident[2] != 'L' || eh.e_ident[3] != 'F' ||
        eh.e_ident[4] != 2 || eh.e_ident[5] != 1 ||
        eh.e_machine != EM_BPF_ARCH || eh.e_shentsize < sizeof(struct elf64_shdr_min) ||
        eh.e_shnum == 0 || eh.e_shoff + (uint64_t)eh.e_shnum * eh.e_shentsize > elf_len) {
        snprintf(err, err_sz, "invalid embedded BPF ELF header");
        return -1;
    }

    struct elf64_shdr_min *shdrs = calloc(eh.e_shnum, sizeof(*shdrs));
    if (!shdrs) {
        snprintf(err, err_sz, "oom");
        return -1;
    }
    for (uint16_t i = 0; i < eh.e_shnum; i++) {
        memcpy(&shdrs[i], elf + eh.e_shoff + (size_t)i * eh.e_shentsize, sizeof(shdrs[i]));
    }

    if (eh.e_shstrndx >= eh.e_shnum ||
        shdrs[eh.e_shstrndx].sh_offset + shdrs[eh.e_shstrndx].sh_size > elf_len) {
        free(shdrs);
        snprintf(err, err_sz, "invalid shstrtab");
        return -1;
    }
    const char *shstr = (const char *)(elf + shdrs[eh.e_shstrndx].sh_offset);
    size_t shstr_sz = (size_t)shdrs[eh.e_shstrndx].sh_size;

    int symtab_idx = -1;
    int strtab_idx = -1;
    int maps_idx = -1;
    for (uint16_t i = 0; i < eh.e_shnum; i++) {
        if (shdrs[i].sh_name >= shstr_sz) continue;
        const char *name = shstr + shdrs[i].sh_name;
        if (shdrs[i].sh_type == ELF_SHT_SYMTAB) symtab_idx = (int)i;
        else if (shdrs[i].sh_type == ELF_SHT_STRTAB && i != eh.e_shstrndx && strcmp(name, ".strtab") == 0) strtab_idx = (int)i;
        else if (strcmp(name, "maps") == 0) maps_idx = (int)i;
    }

    if (symtab_idx < 0 || strtab_idx < 0 || maps_idx < 0 ||
        shdrs[symtab_idx].sh_offset + shdrs[symtab_idx].sh_size > elf_len ||
        shdrs[strtab_idx].sh_offset + shdrs[strtab_idx].sh_size > elf_len ||
        shdrs[maps_idx].sh_offset + shdrs[maps_idx].sh_size > elf_len) {
        free(shdrs);
        snprintf(err, err_sz, "missing ELF maps/symtab/strtab");
        return -1;
    }

    const char *strtab = (const char *)(elf + shdrs[strtab_idx].sh_offset);
    size_t strtab_sz = (size_t)shdrs[strtab_idx].sh_size;
    size_t sym_entsize = (shdrs[symtab_idx].sh_entsize >= sizeof(struct elf64_sym_min))
                             ? (size_t)shdrs[symtab_idx].sh_entsize
                             : sizeof(struct elf64_sym_min);
    size_t sym_count = (size_t)shdrs[symtab_idx].sh_size / sym_entsize;

    struct map_entry_rec maps[16];
    size_t map_count = 0;
    for (size_t s = 0; s < sym_count && map_count < 16; s++) {
        struct elf64_sym_min sym;
        memcpy(&sym, elf + shdrs[symtab_idx].sh_offset + s * sym_entsize, sizeof(sym));
        if (sym.st_shndx != (uint16_t)maps_idx) continue;
        if (sym.st_name >= strtab_sz) continue;
        const char *mname = strtab + sym.st_name;
        if (mname[0] == '\0') continue;
        if (sym.st_value + sizeof(struct tachyon_bpf_map_def) > shdrs[maps_idx].sh_size) continue;

        struct tachyon_bpf_map_def def;
        memcpy(&def, elf + shdrs[maps_idx].sh_offset + sym.st_value, sizeof(def));
        int mfd = bpf_map_create_fd(def.type, def.key_size, def.value_size,
                                    def.max_entries, def.map_flags, mname);
        if (mfd < 0) {
            snprintf(err, err_sz, "bpf_map_create(%s): %s", mname, strerror(errno));
            free(shdrs);
            close_runtime_fds(rt);
            return -1;
        }
        snprintf(maps[map_count].name, sizeof(maps[map_count].name), "%s", mname);
        maps[map_count].offset = sym.st_value;
        maps[map_count].fd = mfd;
        map_count++;

        if (strcmp(mname, "cfg_map") == 0) rt->cfg_map_fd = mfd;
        else if (strcmp(mname, "uid_map") == 0) rt->uid_map_fd = mfd;
        else if (strcmp(mname, "bypass_v4") == 0) rt->bypass_v4_fd = mfd;
        else if (strcmp(mname, "bypass_v6") == 0) rt->bypass_v6_fd = mfd;
        else if (strcmp(mname, "cookie_map") == 0) rt->cookie_map_fd = mfd;
        else if (strcmp(mname, "tcp_nat_map") == 0) rt->tcp_nat_map_fd = mfd;
        else if (strcmp(mname, "dns_cookie_map") == 0) rt->dns_cookie_map_fd = mfd;
        else close(mfd);
    }

    if (rt->cfg_map_fd < 0 || rt->uid_map_fd < 0 || rt->bypass_v4_fd < 0 ||
        rt->bypass_v6_fd < 0 || rt->cookie_map_fd < 0 || rt->tcp_nat_map_fd < 0 ||
        rt->dns_cookie_map_fd < 0) {
        free(shdrs);
        close_runtime_fds(rt);
        snprintf(err, err_sz, "not all required BPF maps created");
        return -1;
    }

    if (rootd_bpf_sync_config(rt, cfg, err, err_sz) != 0) {
        free(shdrs);
        close_runtime_fds(rt);
        return -1;
    }

    char cg_paths[16][256];
    size_t cg_cnt = collect_cgroup2_paths(cg_paths, 16);
    if (cg_cnt == 0) {
        free(shdrs);
        close_runtime_fds(rt);
        snprintf(err, err_sz, "cgroup2 not mounted");
        return -1;
    }

    static const struct bpf_insn probe_insns[2] = {
        { .code = 0xb7, .dst_reg = 0, .src_reg = 0, .off = 0, .imm = 1 },
        { .code = 0x95, .dst_reg = 0, .src_reg = 0, .off = 0, .imm = 0 },
    };
    int probe_fd = bpf_prog_load_fd(
        BPF_PROG_TYPE_CGROUP_SOCK_ADDR,
        BPF_CGROUP_INET4_CONNECT,
        probe_insns,
        2,
        "tachyon_pick",
        NULL,
        0);
    int first_open_fd = -1;
    char open_err[256] = {0};
    for (size_t i = 0; i < cg_cnt; i++) {
        int cg_fd = open(cg_paths[i], O_RDONLY | O_DIRECTORY);
        if (cg_fd < 0) {
            snprintf(open_err, sizeof(open_err), "open %s: %s", cg_paths[i], strerror(errno));
            continue;
        }
        if (probe_fd >= 0) {
            int test_link = -1;
            if (attach_bpf_prog_to_cgroup(cg_fd, probe_fd, BPF_CGROUP_INET4_CONNECT,
                                          &test_link, NULL, 0) == 0) {
                if (test_link >= 0) {
                    close(test_link);
                } else {
                    union bpf_attr det;
                    memset(&det, 0, sizeof(det));
                    det.target_fd = (uint32_t)cg_fd;
                    det.attach_bpf_fd = (uint32_t)probe_fd;
                    det.attach_type = BPF_CGROUP_INET4_CONNECT;
                    (void)sys_bpf_call(BPF_PROG_DETACH, &det, sizeof(det));
                }
                rt->cgroup_fd = cg_fd;
                break;
            }
        }
        if (first_open_fd < 0) {
            first_open_fd = cg_fd;
        } else {
            close(cg_fd);
        }
    }
    if (probe_fd >= 0) close(probe_fd);
    if (rt->cgroup_fd < 0) {
        rt->cgroup_fd = first_open_fd;
    } else if (first_open_fd >= 0) {
        close(first_open_fd);
    }
    if (rt->cgroup_fd < 0) {
        free(shdrs);
        close_runtime_fds(rt);
        snprintf(err, err_sz, "%s", open_err[0] ? open_err : "cannot open cgroup2");
        return -1;
    }

    bool send4_ok = false, recv4_ok = false, send6_ok = false, recv6_ok = false;
    FILE *legacy_f = NULL;

    for (size_t p = 0; p < sizeof(k_progs) / sizeof(k_progs[0]); p++) {
        const struct prog_spec *spec = &k_progs[p];
        bool is_required = spec->required && (strcmp(spec->sec_name, "cgroup/connect6") != 0 || cfg->ipv6);
        int sec_idx = -1;
        for (uint16_t i = 0; i < eh.e_shnum; i++) {
            if (shdrs[i].sh_name < shstr_sz && strcmp(shstr + shdrs[i].sh_name, spec->sec_name) == 0) {
                sec_idx = (int)i;
                break;
            }
        }
        if (sec_idx < 0 || shdrs[sec_idx].sh_size == 0 || (shdrs[sec_idx].sh_size % 8) != 0 ||
            shdrs[sec_idx].sh_offset + shdrs[sec_idx].sh_size > elf_len) {
            if (is_required) {
                free(shdrs);
                close_runtime_fds(rt);
                snprintf(err, err_sz, "missing ELF section %s", spec->sec_name);
                return -1;
            }
            continue;
        }

        size_t insn_cnt = (size_t)(shdrs[sec_idx].sh_size / sizeof(struct bpf_insn));
        struct bpf_insn *insns = malloc((size_t)shdrs[sec_idx].sh_size);
        if (!insns) {
            free(shdrs);
            close_runtime_fds(rt);
            snprintf(err, err_sz, "oom");
            return -1;
        }
        memcpy(insns, elf + shdrs[sec_idx].sh_offset, (size_t)shdrs[sec_idx].sh_size);

        char rel_name[96];
        snprintf(rel_name, sizeof(rel_name), ".rel%s", spec->sec_name);
        for (uint16_t i = 0; i < eh.e_shnum; i++) {
            if (shdrs[i].sh_type != ELF_SHT_REL || shdrs[i].sh_name >= shstr_sz) continue;
            if (strcmp(shstr + shdrs[i].sh_name, rel_name) != 0) continue;
            if (shdrs[i].sh_offset + shdrs[i].sh_size > elf_len) break;
            size_t rel_entsize = (shdrs[i].sh_entsize >= sizeof(struct elf64_rel_min))
                                     ? (size_t)shdrs[i].sh_entsize
                                     : sizeof(struct elf64_rel_min);
            size_t rel_cnt = (size_t)shdrs[i].sh_size / rel_entsize;
            for (size_t r = 0; r < rel_cnt; r++) {
                struct elf64_rel_min rel;
                memcpy(&rel, elf + shdrs[i].sh_offset + r * rel_entsize, sizeof(rel));
                uint32_t rtype = (uint32_t)(rel.r_info & 0xFFFFFFFFULL);
                uint32_t rsym = (uint32_t)(rel.r_info >> 32);
                if (rtype != R_BPF_64_64_TYPE || rsym >= sym_count) {
                    free(insns);
                    free(shdrs);
                    close_runtime_fds(rt);
                    snprintf(err, err_sz, "unsupported BPF reloc type=%u in %s", rtype, spec->sec_name);
                    return -1;
                }
                struct elf64_sym_min sym;
                memcpy(&sym, elf + shdrs[symtab_idx].sh_offset + (size_t)rsym * sym_entsize, sizeof(sym));
                if (sym.st_shndx != (uint16_t)maps_idx) {
                    free(insns);
                    free(shdrs);
                    close_runtime_fds(rt);
                    snprintf(err, err_sz, "non-map BPF reloc in %s", spec->sec_name);
                    return -1;
                }
                int target_fd = -1;
                for (size_t m = 0; m < map_count; m++) {
                    if (maps[m].offset == sym.st_value) {
                        target_fd = maps[m].fd;
                        break;
                    }
                }
                size_t idx = (size_t)(rel.r_offset / sizeof(struct bpf_insn));
                if (target_fd < 0 || idx + 1 >= insn_cnt) {
                    free(insns);
                    free(shdrs);
                    close_runtime_fds(rt);
                    snprintf(err, err_sz, "invalid map reloc offset in %s", spec->sec_name);
                    return -1;
                }
                insns[idx].src_reg = BPF_PSEUDO_MAP_FD;
                insns[idx].imm = target_fd;
                insns[idx + 1].imm = 0;
            }
        }

        char load_err[256] = {0};
        int prog_fd = bpf_prog_load_fd(spec->prog_type, spec->attach_type, insns,
                                       (uint32_t)insn_cnt, spec->bpf_name,
                                       load_err, sizeof(load_err));
        free(insns);
        if (prog_fd < 0) {
            if (is_required) {
                if (legacy_f) fclose(legacy_f);
                free(shdrs);
                close_runtime_fds(rt);
                snprintf(err, err_sz, "%s", load_err);
                return -1;
            }
            fprintf(stderr, "warn: optional BPF prog %s skipped: %s\n", spec->sec_name, load_err);
            continue;
        }

        int link_fd = -1;
        char att_err[256] = {0};
        if (attach_bpf_prog_to_cgroup(rt->cgroup_fd, prog_fd, spec->attach_type,
                                      &link_fd, att_err, sizeof(att_err)) != 0) {
            close(prog_fd);
            if (is_required) {
                if (legacy_f) fclose(legacy_f);
                free(shdrs);
                close_runtime_fds(rt);
                snprintf(err, err_sz, "attach(%s): %s", spec->sec_name, att_err);
                return -1;
            }
            fprintf(stderr, "warn: optional BPF attach %s skipped: %s\n", spec->sec_name, att_err);
            continue;
        }
        if (link_fd >= 0) {
            rt->used_bpf_link = true;
        }
        rt->prog_fds[rt->attached_count] = prog_fd;
        rt->link_fds[rt->attached_count] = link_fd;
        rt->attach_types[rt->attached_count] = (uint32_t)spec->attach_type;
        rt->attached_count++;

        if (link_fd < 0) {
            if (!legacy_f && cfg->state_dir[0] != '\0') {
                char lpath[PATH_MAX];
                snprintf(lpath, sizeof(lpath), "%s/root-bpf-legacy.state", cfg->state_dir);
                legacy_f = fopen(lpath, "a");
            }
            uint32_t pid = bpf_get_prog_id(prog_fd);
            if (legacy_f && pid != 0) {
                fprintf(legacy_f, "%u %u\n", (uint32_t)spec->attach_type, pid);
            }
        }

        if (strcmp(spec->sec_name, "cgroup/sendmsg4") == 0) send4_ok = true;
        else if (strcmp(spec->sec_name, "cgroup/recvmsg4") == 0) recv4_ok = true;
        else if (strcmp(spec->sec_name, "cgroup/sendmsg6") == 0) send6_ok = true;
        else if (strcmp(spec->sec_name, "cgroup/recvmsg6") == 0) recv6_ok = true;
    }

    if (legacy_f) {
        fflush(legacy_f);
        fclose(legacy_f);
    }
    free(shdrs);
    rt->dns_hooks_attached = send4_ok && recv4_ok && (!cfg->ipv6 || (send6_ok && recv6_ok));
    return 0;
}

static void clear_hash_map_u32(int fd) {
    uint32_t prev = 0, next = 0;
    bool has_prev = false;
    while (bpf_map_get_next_key_fd(fd, has_prev ? &prev : NULL, &next) == 0) {
        if (has_prev) {
            (void)bpf_map_delete_fd(fd, &prev);
        }
        prev = next;
        has_prev = true;
    }
    if (has_prev) {
        (void)bpf_map_delete_fd(fd, &prev);
    }
}

static void clear_lpm_map(int fd, size_t key_sz) {
    uint8_t prev[32];
    uint8_t next[32];
    memset(prev, 0, sizeof(prev));
    memset(next, 0, sizeof(next));
    bool has_prev = false;
    while (bpf_map_get_next_key_fd(fd, has_prev ? prev : NULL, next) == 0) {
        if (has_prev) {
            (void)bpf_map_delete_fd(fd, prev);
        }
        memcpy(prev, next, key_sz);
        has_prev = true;
    }
    if (has_prev) {
        (void)bpf_map_delete_fd(fd, prev);
    }
}

int rootd_bpf_sync_config(struct rootd_bpf_runtime *rt, const struct rootd_config *cfg,
                          char *err, size_t err_sz) {
    struct tachyon_cfg bcfg;
    memset(&bcfg, 0, sizeof(bcfg));
    bcfg.app_uid = cfg->app_uid;
    bcfg.uid_mode = cfg->uid_mode;
    bcfg.hijack_dns = cfg->hijack_dns ? 1U : 0U;
    bcfg.ipv6_enabled = cfg->ipv6 ? 1U : 0U;
    bcfg.bridge_tcp_port = cfg->bridge_tcp_port;
    bcfg.dns_port = cfg->dns_port;

    uint32_t z = 0;
    if (bpf_map_update_fd(rt->cfg_map_fd, &z, &bcfg, BPF_ANY) != 0) {
        snprintf(err, err_sz, "update cfg_map: %s", strerror(errno));
        return -1;
    }

    clear_hash_map_u32(rt->uid_map_fd);
    uint8_t one = 1;
    for (size_t i = 0; i < cfg->uid_count; i++) {
        uint32_t u = cfg->uids[i];
        (void)bpf_map_update_fd(rt->uid_map_fd, &u, &one, BPF_ANY);
    }

    clear_lpm_map(rt->bypass_v4_fd, sizeof(struct tachyon_lpm_v4_key));
    for (size_t i = 0; i < cfg->bypass_v4_count; i++) {
        struct tachyon_lpm_v4_key k;
        memset(&k, 0, sizeof(k));
        k.prefixlen = cfg->bypass_v4[i].prefixlen;
        memcpy(k.addr, cfg->bypass_v4[i].addr, 4);
        (void)bpf_map_update_fd(rt->bypass_v4_fd, &k, &one, BPF_ANY);
    }

    clear_lpm_map(rt->bypass_v6_fd, sizeof(struct tachyon_lpm_v6_key));
    for (size_t i = 0; i < cfg->bypass_v6_count; i++) {
        struct tachyon_lpm_v6_key k;
        memset(&k, 0, sizeof(k));
        k.prefixlen = cfg->bypass_v6[i].prefixlen;
        memcpy(k.addr, cfg->bypass_v6[i].addr, 16);
        (void)bpf_map_update_fd(rt->bypass_v6_fd, &k, &one, BPF_ANY);
    }
    return 0;
}

int rootd_bpf_lookup_tcp_nat(const struct rootd_bpf_runtime *rt, uint32_t family,
                               uint16_t local_port, struct tachyon_orig_dst *out) {
    struct tachyon_tcp_nat_key key;
    memset(&key, 0, sizeof(key));
    key.family = family;
    key.local_port = local_port;
    return bpf_map_lookup_fd(rt->tcp_nat_map_fd, &key, out);
}

void rootd_bpf_stop(struct rootd_bpf_runtime *rt, const char *state_dir) {
    close_runtime_fds(rt);
    if (state_dir && state_dir[0] != '\0') {
        char lpath[PATH_MAX];
        snprintf(lpath, sizeof(lpath), "%s/root-bpf-legacy.state", state_dir);
        unlink(lpath);
    }
}

void rootd_bpf_cleanup_legacy(const char *state_dir) {
    if (!state_dir || state_dir[0] == '\0') return;
    char lpath[PATH_MAX];
    snprintf(lpath, sizeof(lpath), "%s/root-bpf-legacy.state", state_dir);
    FILE *f = fopen(lpath, "r");
    if (!f) return;

    char cg_paths[16][256];
    size_t cg_cnt = collect_cgroup2_paths(cg_paths, 16);
    int cg_fds[16];
    size_t open_cnt = 0;
    for (size_t i = 0; i < cg_cnt; i++) {
        int fd = open(cg_paths[i], O_RDONLY | O_DIRECTORY);
        if (fd >= 0) cg_fds[open_cnt++] = fd;
    }
    if (open_cnt > 0) {
        uint32_t atype = 0, pid = 0;
        while (fscanf(f, "%u %u", &atype, &pid) == 2) {
            union bpf_attr get_attr;
            memset(&get_attr, 0, sizeof(get_attr));
            get_attr.prog_id = pid;
            int pfd = (int)sys_bpf_call(BPF_PROG_GET_FD_BY_ID, &get_attr, sizeof(get_attr));
            if (pfd >= 0) {
                for (size_t i = 0; i < open_cnt; i++) {
                    union bpf_attr det;
                    memset(&det, 0, sizeof(det));
                    det.target_fd = (uint32_t)cg_fds[i];
                    det.attach_bpf_fd = (uint32_t)pfd;
                    det.attach_type = atype;
                    (void)sys_bpf_call(BPF_PROG_DETACH, &det, sizeof(det));
                }
                close(pfd);
            }
        }
        for (size_t i = 0; i < open_cnt; i++) close(cg_fds[i]);
    }
    fclose(f);
    unlink(lpath);
}
