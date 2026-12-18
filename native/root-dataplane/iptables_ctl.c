#include "rootd.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define ARRAY_LEN(a) (sizeof(a) / sizeof((a)[0]))

static void run_ipt(const char *bin, const char *const args[], size_t count) {
    const char *argv[32];
    if (count + 3 >= 32) return;
    argv[0] = bin;
    argv[1] = "-w";
    argv[2] = "2";
    for (size_t i = 0; i < count; i++) {
        argv[3 + i] = args[i];
    }
    argv[3 + count] = NULL;
    (void)rootd_run_cmd(argv, true);
}

static int run_ipt_checked(const char *bin, const char *const args[], size_t count) {
    const char *argv[32];
    if (count + 3 >= 32) return -1;
    argv[0] = bin;
    argv[1] = "-w";
    argv[2] = "2";
    for (size_t i = 0; i < count; i++) {
        argv[3 + i] = args[i];
    }
    argv[3 + count] = NULL;
    return rootd_run_cmd(argv, true);
}

static bool has_tproxy_target(void) {
    FILE *f = fopen("/proc/net/ip_tables_targets", "r");
    if (!f) return true;
    char line[128];
    bool found = false;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "TPROXY", 6) == 0 &&
            (line[6] == '\n' || line[6] == '\r' || line[6] == '\0' || line[6] == ' ')) {
            found = true;
            break;
        }
    }
    fclose(f);
    return found;
}

void rootd_iptables_probe(struct rootd_probe_info *info) {
    char bin[PATH_MAX];
    info->iptables = rootd_find_binary("iptables", bin, sizeof(bin));
    info->ip6tables = rootd_find_binary("ip6tables", bin, sizeof(bin));
    bool has_ip = rootd_find_binary("ip", bin, sizeof(bin));

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    bool transparent_ok = false;
    if (fd >= 0) {
        int one = 1;
        transparent_ok = (setsockopt(fd, SOL_IP, IP_TRANSPARENT, &one, sizeof(one)) == 0);
        close(fd);
    }
    info->tproxy_supported = info->iptables && has_ip && has_tproxy_target() && transparent_ok;
}

static void cleanup_family(const char *bin, bool v6) {
    char dummy[PATH_MAX];
    if (!rootd_find_binary(bin, dummy, sizeof(dummy))) return;

    const char *del_out[] = { "-t", "mangle", "-D", "OUTPUT", "-j", "TACHYON_OUT" };
    const char *del_pre[] = { "-t", "mangle", "-D", "PREROUTING", "-j", "TACHYON_PRE" };
    const char *del_dns[] = { "-t", "nat", "-D", "OUTPUT", "-j", "TACHYON_DNS_OUT" };
    for (int i = 0; i < 4; i++) {
        run_ipt(bin, del_out, ARRAY_LEN(del_out));
        run_ipt(bin, del_pre, ARRAY_LEN(del_pre));
        run_ipt(bin, del_dns, ARRAY_LEN(del_dns));
    }

    const char *flush_out[] = { "-t", "mangle", "-F", "TACHYON_OUT" };
    const char *delc_out[] = { "-t", "mangle", "-X", "TACHYON_OUT" };
    const char *flush_pre[] = { "-t", "mangle", "-F", "TACHYON_PRE" };
    const char *delc_pre[] = { "-t", "mangle", "-X", "TACHYON_PRE" };
    const char *flush_mark[] = { "-t", "mangle", "-F", "TACHYON_MARK" };
    const char *delc_mark[] = { "-t", "mangle", "-X", "TACHYON_MARK" };
    const char *flush_dns[] = { "-t", "nat", "-F", "TACHYON_DNS_OUT" };
    const char *delc_dns[] = { "-t", "nat", "-X", "TACHYON_DNS_OUT" };

    run_ipt(bin, flush_out, ARRAY_LEN(flush_out));
    run_ipt(bin, delc_out, ARRAY_LEN(delc_out));
    run_ipt(bin, flush_pre, ARRAY_LEN(flush_pre));
    run_ipt(bin, delc_pre, ARRAY_LEN(delc_pre));
    run_ipt(bin, flush_mark, ARRAY_LEN(flush_mark));
    run_ipt(bin, delc_mark, ARRAY_LEN(delc_mark));
    run_ipt(bin, flush_dns, ARRAY_LEN(flush_dns));
    run_ipt(bin, delc_dns, ARRAY_LEN(delc_dns));

    if (rootd_find_binary("ip", dummy, sizeof(dummy))) {
        char mark_str[32];
        char tbl_str[16];
        snprintf(mark_str, sizeof(mark_str), "0x%x/0x%x", TACHYON_FWMARK_TPROXY, TACHYON_FWMARK_TPROXY);
        snprintf(tbl_str, sizeof(tbl_str), "%u", TACHYON_ROUTE_TABLE);
        if (!v6) {
            const char *rdel[] = { "ip", "rule", "del", "fwmark", mark_str, "lookup", tbl_str, NULL };
            const char *fdel[] = { "ip", "route", "flush", "table", tbl_str, NULL };
            for (int i = 0; i < 4; i++) (void)rootd_run_cmd(rdel, true);
            (void)rootd_run_cmd(fdel, true);
        } else {
            const char *rdel6[] = { "ip", "-6", "rule", "del", "fwmark", mark_str, "lookup", tbl_str, NULL };
            const char *fdel6[] = { "ip", "-6", "route", "flush", "table", tbl_str, NULL };
            for (int i = 0; i < 4; i++) (void)rootd_run_cmd(rdel6, true);
            (void)rootd_run_cmd(fdel6, true);
        }
    }
}

void rootd_iptables_cleanup(void) {
    cleanup_family("iptables", false);
    cleanup_family("ip6tables", true);
}

static int apply_dns_nat_family(const char *bin, const struct rootd_config *cfg, bool v6) {
    char dummy[PATH_MAX];
    if (!rootd_find_binary(bin, dummy, sizeof(dummy))) return -1;

    char app_uid_s[24], dns_port_s[16], bypass_s[32];
    snprintf(app_uid_s, sizeof(app_uid_s), "%u", cfg->app_uid);
    snprintf(dns_port_s, sizeof(dns_port_s), "%u", cfg->dns_port);
    snprintf(bypass_s, sizeof(bypass_s), "0x%x/0x%x", TACHYON_FWMARK_BYPASS, TACHYON_FWMARK_BYPASS);

    const char *mk[] = { "-t", "nat", "-N", "TACHYON_DNS_OUT" };
    run_ipt(bin, mk, ARRAY_LEN(mk));
    const char *fl[] = { "-t", "nat", "-F", "TACHYON_DNS_OUT" };
    if (run_ipt_checked(bin, fl, ARRAY_LEN(fl)) != 0) return -1;

    const char *ret_app[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-m", "owner", "--uid-owner", app_uid_s, "-j", "RETURN" };
    const char *ret_mark[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-m", "mark", "--mark", bypass_s, "-j", "RETURN" };
    const char *ret_lo[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-d", v6 ? "::1/128" : "127.0.0.0/8", "-j", "RETURN" };
    run_ipt(bin, ret_app, ARRAY_LEN(ret_app));
    run_ipt(bin, ret_mark, ARRAY_LEN(ret_mark));
    run_ipt(bin, ret_lo, ARRAY_LEN(ret_lo));

    if (cfg->uid_mode == TACHYON_UID_MODE_DENY) {
        for (size_t i = 0; i < cfg->uid_count; i++) {
            char uid_s[24];
            snprintf(uid_s, sizeof(uid_s), "%u", cfg->uids[i]);
            const char *ret_u[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-m", "owner", "--uid-owner", uid_s, "-j", "RETURN" };
            run_ipt(bin, ret_u, ARRAY_LEN(ret_u));
        }
    } else if (cfg->uid_mode == TACHYON_UID_MODE_ALLOW) {
        const char *redir_u0_udp[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-p", "udp", "--dport", "53", "-m", "owner", "--uid-owner", "0", "-j", "REDIRECT", "--to-ports", dns_port_s };
        const char *redir_u0_tcp[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-p", "tcp", "--dport", "53", "-m", "owner", "--uid-owner", "0", "-j", "REDIRECT", "--to-ports", dns_port_s };
        const char *redir_dns_udp[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-p", "udp", "--dport", "53", "-m", "owner", "--uid-owner", "1051", "-j", "REDIRECT", "--to-ports", dns_port_s };
        const char *redir_dns_tcp[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-p", "tcp", "--dport", "53", "-m", "owner", "--uid-owner", "1051", "-j", "REDIRECT", "--to-ports", dns_port_s };
        run_ipt(bin, redir_u0_udp, ARRAY_LEN(redir_u0_udp));
        run_ipt(bin, redir_u0_tcp, ARRAY_LEN(redir_u0_tcp));
        run_ipt(bin, redir_dns_udp, ARRAY_LEN(redir_dns_udp));
        run_ipt(bin, redir_dns_tcp, ARRAY_LEN(redir_dns_tcp));
        for (size_t i = 0; i < cfg->uid_count; i++) {
            char uid_s[24];
            snprintf(uid_s, sizeof(uid_s), "%u", cfg->uids[i]);
            const char *ru[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-p", "udp", "--dport", "53", "-m", "owner", "--uid-owner", uid_s, "-j", "REDIRECT", "--to-ports", dns_port_s };
            const char *rt[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-p", "tcp", "--dport", "53", "-m", "owner", "--uid-owner", uid_s, "-j", "REDIRECT", "--to-ports", dns_port_s };
            run_ipt(bin, ru, ARRAY_LEN(ru));
            run_ipt(bin, rt, ARRAY_LEN(rt));
        }
        const char *jmp[] = { "-t", "nat", "-I", "OUTPUT", "1", "-j", "TACHYON_DNS_OUT" };
        return run_ipt_checked(bin, jmp, ARRAY_LEN(jmp));
    }

    const char *redir_udp[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-p", "udp", "--dport", "53", "-j", "REDIRECT", "--to-ports", dns_port_s };
    const char *redir_tcp[] = { "-t", "nat", "-A", "TACHYON_DNS_OUT", "-p", "tcp", "--dport", "53", "-j", "REDIRECT", "--to-ports", dns_port_s };
    if (run_ipt_checked(bin, redir_udp, ARRAY_LEN(redir_udp)) != 0) return -1;
    if (run_ipt_checked(bin, redir_tcp, ARRAY_LEN(redir_tcp)) != 0) return -1;
    const char *jmp[] = { "-t", "nat", "-I", "OUTPUT", "1", "-j", "TACHYON_DNS_OUT" };
    return run_ipt_checked(bin, jmp, ARRAY_LEN(jmp));
}

static int apply_tproxy_family(const char *bin, const struct rootd_config *cfg,
                               bool need_tcp, bool need_udp, bool skip_dns_53,
                               bool v6, char *err, size_t err_sz) {
    char dummy[PATH_MAX];
    if (!rootd_find_binary(bin, dummy, sizeof(dummy))) {
        if (!v6) snprintf(err, err_sz, "%s not found", bin);
        return v6 ? 0 : -1;
    }

    char app_uid_s[24], tmark_s[32], bmark_s[32], tcp_p_s[16], udp_p_s[16], tbl_s[16];
    snprintf(app_uid_s, sizeof(app_uid_s), "%u", cfg->app_uid);
    snprintf(tmark_s, sizeof(tmark_s), "0x%x/0x%x", TACHYON_FWMARK_TPROXY, TACHYON_FWMARK_TPROXY);
    snprintf(bmark_s, sizeof(bmark_s), "0x%x/0x%x", TACHYON_FWMARK_BYPASS, TACHYON_FWMARK_BYPASS);
    snprintf(tcp_p_s, sizeof(tcp_p_s), "%u", cfg->bridge_tcp_port);
    snprintf(udp_p_s, sizeof(udp_p_s), "%u", cfg->bridge_udp_port);
    snprintf(tbl_s, sizeof(tbl_s), "%u", TACHYON_ROUTE_TABLE);

    const char *mk_m[] = { "-t", "mangle", "-N", "TACHYON_MARK" };
    const char *fl_m[] = { "-t", "mangle", "-F", "TACHYON_MARK" };
    const char *mk_o[] = { "-t", "mangle", "-N", "TACHYON_OUT" };
    const char *fl_o[] = { "-t", "mangle", "-F", "TACHYON_OUT" };
    const char *mk_p[] = { "-t", "mangle", "-N", "TACHYON_PRE" };
    const char *fl_p[] = { "-t", "mangle", "-F", "TACHYON_PRE" };
    run_ipt(bin, mk_m, ARRAY_LEN(mk_m));
    if (run_ipt_checked(bin, fl_m, ARRAY_LEN(fl_m)) != 0) {
        if (!v6) snprintf(err, err_sz, "%s mangle table unavailable", bin);
        return v6 ? 0 : -1;
    }
    run_ipt(bin, mk_o, ARRAY_LEN(mk_o));
    run_ipt(bin, fl_o, ARRAY_LEN(fl_o));
    run_ipt(bin, mk_p, ARRAY_LEN(mk_p));
    run_ipt(bin, fl_p, ARRAY_LEN(fl_p));

    if (need_tcp) {
        const char *m_tcp[] = { "-t", "mangle", "-A", "TACHYON_MARK", "-p", "tcp", "-j", "MARK", "--set-xmark", tmark_s };
        if (run_ipt_checked(bin, m_tcp, ARRAY_LEN(m_tcp)) != 0) {
            if (!v6) snprintf(err, err_sz, "%s MARK tcp failed", bin);
            return v6 ? 0 : -1;
        }
    }
    if (need_udp) {
        const char *m_udp[] = { "-t", "mangle", "-A", "TACHYON_MARK", "-p", "udp", "-j", "MARK", "--set-xmark", tmark_s };
        if (run_ipt_checked(bin, m_udp, ARRAY_LEN(m_udp)) != 0) {
            if (!v6) snprintf(err, err_sz, "%s MARK udp failed", bin);
            return v6 ? 0 : -1;
        }
    }

    const char *r_app[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-m", "owner", "--uid-owner", app_uid_s, "-j", "RETURN" };
    const char *r_byp[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-m", "mark", "--mark", bmark_s, "-j", "RETURN" };
    const char *r_lo[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-d", v6 ? "::1/128" : "127.0.0.0/8", "-j", "RETURN" };
    run_ipt(bin, r_app, ARRAY_LEN(r_app));
    run_ipt(bin, r_byp, ARRAY_LEN(r_byp));
    run_ipt(bin, r_lo, ARRAY_LEN(r_lo));

    if (skip_dns_53) {
        const char *r_dns_u[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-p", "udp", "--dport", "53", "-j", "RETURN" };
        const char *r_dns_t[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-p", "tcp", "--dport", "53", "-j", "RETURN" };
        run_ipt(bin, r_dns_u, ARRAY_LEN(r_dns_u));
        run_ipt(bin, r_dns_t, ARRAY_LEN(r_dns_t));
    }

    /* FakeIP должен проксироваться до проверки bypass CIDR */
    const char *fakeip_cidr = v6 ? "fc00::/18" : "198.18.0.0/15";
    const char *r_fake[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-d", fakeip_cidr, "-j", "TACHYON_MARK" };
    run_ipt(bin, r_fake, ARRAY_LEN(r_fake));

    if (!v6) {
        for (size_t i = 0; i < cfg->bypass_v4_count; i++) {
            const char *r_c[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-d", cfg->bypass_v4[i].text, "-j", "RETURN" };
            run_ipt(bin, r_c, ARRAY_LEN(r_c));
        }
    } else {
        for (size_t i = 0; i < cfg->bypass_v6_count; i++) {
            const char *r_c[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-d", cfg->bypass_v6[i].text, "-j", "RETURN" };
            run_ipt(bin, r_c, ARRAY_LEN(r_c));
        }
    }

    if (cfg->uid_mode == TACHYON_UID_MODE_DENY) {
        for (size_t i = 0; i < cfg->uid_count; i++) {
            char uid_s[24];
            snprintf(uid_s, sizeof(uid_s), "%u", cfg->uids[i]);
            const char *ru[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-m", "owner", "--uid-owner", uid_s, "-j", "RETURN" };
            run_ipt(bin, ru, ARRAY_LEN(ru));
        }
        const char *go[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-j", "TACHYON_MARK" };
        run_ipt(bin, go, ARRAY_LEN(go));
    } else if (cfg->uid_mode == TACHYON_UID_MODE_ALLOW) {
        for (size_t i = 0; i < cfg->uid_count; i++) {
            char uid_s[24];
            snprintf(uid_s, sizeof(uid_s), "%u", cfg->uids[i]);
            const char *ru[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-m", "owner", "--uid-owner", uid_s, "-j", "TACHYON_MARK" };
            run_ipt(bin, ru, ARRAY_LEN(ru));
        }
    } else {
        const char *go[] = { "-t", "mangle", "-A", "TACHYON_OUT", "-j", "TACHYON_MARK" };
        run_ipt(bin, go, ARRAY_LEN(go));
    }

    if (need_tcp) {
        const char *tp_tcp[] = {
            "-t", "mangle", "-A", "TACHYON_PRE", "-p", "tcp", "-m", "mark", "--mark", tmark_s,
            "-j", "TPROXY", "--on-port", tcp_p_s, "--on-ip", v6 ? "::1" : "127.0.0.1"
        };
        if (run_ipt_checked(bin, tp_tcp, ARRAY_LEN(tp_tcp)) != 0) {
            if (!v6) snprintf(err, err_sz, "%s TPROXY tcp target failed", bin);
            return v6 ? 0 : -1;
        }
    }
    if (need_udp) {
        const char *tp_udp[] = {
            "-t", "mangle", "-A", "TACHYON_PRE", "-p", "udp", "-m", "mark", "--mark", tmark_s,
            "-j", "TPROXY", "--on-port", udp_p_s, "--on-ip", v6 ? "::1" : "127.0.0.1"
        };
        if (run_ipt_checked(bin, tp_udp, ARRAY_LEN(tp_udp)) != 0) {
            if (!v6) snprintf(err, err_sz, "%s TPROXY udp target failed", bin);
            return v6 ? 0 : -1;
        }
    }

    if (!v6) {
        const char *ip_r[] = { "ip", "rule", "add", "fwmark", tmark_s, "lookup", tbl_s, NULL };
        const char *ip_rt[] = { "ip", "route", "replace", "local", "default", "dev", "lo", "table", tbl_s, NULL };
        if (rootd_run_cmd(ip_r, true) != 0 || rootd_run_cmd(ip_rt, true) != 0) {
            snprintf(err, err_sz, "ip rule/route table %u failed", TACHYON_ROUTE_TABLE);
            return -1;
        }
    } else {
        const char *ip6_r[] = { "ip", "-6", "rule", "add", "fwmark", tmark_s, "lookup", tbl_s, NULL };
        const char *ip6_rt[] = { "ip", "-6", "route", "replace", "local", "default", "dev", "lo", "table", tbl_s, NULL };
        (void)rootd_run_cmd(ip6_r, true);
        (void)rootd_run_cmd(ip6_rt, true);
    }

    const char *j_out[] = { "-t", "mangle", "-I", "OUTPUT", "1", "-j", "TACHYON_OUT" };
    const char *j_pre[] = { "-t", "mangle", "-I", "PREROUTING", "1", "-j", "TACHYON_PRE" };
    if (run_ipt_checked(bin, j_out, ARRAY_LEN(j_out)) != 0 ||
        run_ipt_checked(bin, j_pre, ARRAY_LEN(j_pre)) != 0) {
        if (!v6) snprintf(err, err_sz, "%s hook OUTPUT/PREROUTING failed", bin);
        return v6 ? 0 : -1;
    }
    return 0;
}

int rootd_iptables_apply(const struct rootd_config *cfg, bool need_tcp_tproxy,
                         bool need_udp_tproxy, bool need_dns_nat,
                         char *err, size_t err_sz) {
    rootd_iptables_cleanup();

    if (need_dns_nat && cfg->hijack_dns && cfg->dns_port != 0) {
        if (apply_dns_nat_family("iptables", cfg, false) != 0) {
            fprintf(stderr, "warn: iptables nat DNS redirect failed\n");
        }
        if (cfg->ipv6) {
            (void)apply_dns_nat_family("ip6tables", cfg, true);
        }
    }

    if (need_tcp_tproxy || need_udp_tproxy) {
        bool skip_dns_53 = cfg->hijack_dns && cfg->dns_port != 0;
        if (apply_tproxy_family("iptables", cfg, need_tcp_tproxy, need_udp_tproxy,
                                skip_dns_53, false, err, err_sz) != 0) {
            rootd_iptables_cleanup();
            return -1;
        }
        if (cfg->ipv6) {
            char v6_err[128] = {0};
            if (apply_tproxy_family("ip6tables", cfg, need_tcp_tproxy, need_udp_tproxy,
                                    skip_dns_53, true, v6_err, sizeof(v6_err)) != 0) {
                fprintf(stderr, "warn: ip6tables TPROXY skipped: %s\n", v6_err);
            }
        }
    }
    return 0;
}
