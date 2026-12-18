#include "rootd.h"

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void skip_ws(const char **p) {
    while (**p && (unsigned char)**p <= ' ') {
        (*p)++;
    }
}

static int parse_string(const char **p, char *out, size_t out_sz) {
    skip_ws(p);
    if (**p != '"') return -1;
    (*p)++;
    size_t len = 0;
    while (**p && **p != '"') {
        unsigned char c = (unsigned char)**p;
        if (c == '\\') {
            (*p)++;
            if (!**p) return -1;
            char esc = **p;
            char decoded = esc;
            switch (esc) {
                case '"': decoded = '"'; break;
                case '\\': decoded = '\\'; break;
                case '/': decoded = '/'; break;
                case 'n': decoded = '\n'; break;
                case 'r': decoded = '\r'; break;
                case 't': decoded = '\t'; break;
                default: decoded = esc; break;
            }
            if (len + 1 < out_sz) out[len++] = decoded;
            (*p)++;
        } else {
            if (len + 1 < out_sz) out[len++] = (char)c;
            (*p)++;
        }
    }
    if (**p != '"') return -1;
    (*p)++;
    out[len] = '\0';
    return 0;
}

static int parse_uint(const char **p, uint64_t *val) {
    skip_ws(p);
    if (!isdigit((unsigned char)**p)) return -1;
    errno = 0;
    char *end = NULL;
    unsigned long long v = strtoull(*p, &end, 10);
    if (errno != 0 || end == *p) return -1;
    *p = end;
    *val = (uint64_t)v;
    return 0;
}

static int parse_bool(const char **p, bool *val) {
    skip_ws(p);
    if (strncmp(*p, "true", 4) == 0) {
        *p += 4;
        *val = true;
        return 0;
    }
    if (strncmp(*p, "false", 5) == 0) {
        *p += 5;
        *val = false;
        return 0;
    }
    return -1;
}

static int skip_value(const char **p) {
    skip_ws(p);
    char c = **p;
    if (c == '"') {
        char tmp[16];
        return parse_string(p, tmp, sizeof(tmp));
    }
    if (c == 't') {
        bool b;
        return parse_bool(p, &b);
    }
    if (c == 'f') {
        bool b;
        return parse_bool(p, &b);
    }
    if (strncmp(*p, "null", 4) == 0) {
        *p += 4;
        return 0;
    }
    if (c == '-' || isdigit((unsigned char)c)) {
        if (c == '-') (*p)++;
        if (!isdigit((unsigned char)**p)) return -1;
        while (isdigit((unsigned char)**p)) (*p)++;
        if (**p == '.') {
            (*p)++;
            while (isdigit((unsigned char)**p)) (*p)++;
        }
        if (**p == 'e' || **p == 'E') {
            (*p)++;
            if (**p == '+' || **p == '-') (*p)++;
            while (isdigit((unsigned char)**p)) (*p)++;
        }
        return 0;
    }
    if (c == '[') {
        (*p)++;
        skip_ws(p);
        if (**p == ']') {
            (*p)++;
            return 0;
        }
        while (1) {
            if (skip_value(p) != 0) return -1;
            skip_ws(p);
            if (**p == ',') {
                (*p)++;
                continue;
            }
            if (**p == ']') {
                (*p)++;
                return 0;
            }
            return -1;
        }
    }
    if (c == '{') {
        (*p)++;
        skip_ws(p);
        if (**p == '}') {
            (*p)++;
            return 0;
        }
        char key[64];
        while (1) {
            if (parse_string(p, key, sizeof(key)) != 0) return -1;
            skip_ws(p);
            if (**p != ':') return -1;
            (*p)++;
            if (skip_value(p) != 0) return -1;
            skip_ws(p);
            if (**p == ',') {
                (*p)++;
                continue;
            }
            if (**p == '}') {
                (*p)++;
                return 0;
            }
            return -1;
        }
    }
    return -1;
}

static int parse_cidr_v4(const char *str, struct rootd_cidr_v4 *out) {
    char buf[64];
    snprintf(buf, sizeof(buf), "%s", str);
    char *slash = strchr(buf, '/');
    uint32_t prefix = 32;
    if (slash) {
        *slash = '\0';
        char *end = NULL;
        unsigned long p = strtoul(slash + 1, &end, 10);
        if (end == slash + 1 || *end != '\0' || p > 32) return -1;
        prefix = (uint32_t)p;
    }
    struct in_addr addr;
    if (inet_pton(AF_INET, buf, &addr) != 1) return -1;
    uint32_t raw = ntohl(addr.s_addr);
    uint32_t mask = (prefix == 0) ? 0U : (0xFFFFFFFFU << (32U - prefix));
    uint32_t net = htonl(raw & mask);
    memcpy(out->addr, &net, 4);
    out->prefixlen = prefix;
    char norm[INET_ADDRSTRLEN];
    if (!inet_ntop(AF_INET, &net, norm, sizeof(norm))) return -1;
    snprintf(out->text, sizeof(out->text), "%s/%u", norm, prefix);
    return 0;
}

static int parse_cidr_v6(const char *str, struct rootd_cidr_v6 *out) {
    char buf[96];
    snprintf(buf, sizeof(buf), "%s", str);
    char *slash = strchr(buf, '/');
    uint32_t prefix = 128;
    if (slash) {
        *slash = '\0';
        char *end = NULL;
        unsigned long p = strtoul(slash + 1, &end, 10);
        if (end == slash + 1 || *end != '\0' || p > 128) return -1;
        prefix = (uint32_t)p;
    }
    struct in6_addr addr;
    if (inet_pton(AF_INET6, buf, &addr) != 1) return -1;
    uint32_t rem = prefix;
    for (int i = 0; i < 16; i++) {
        if (rem >= 8) {
            out->addr[i] = addr.s6_addr[i];
            rem -= 8;
        } else if (rem > 0) {
            uint8_t mask = (uint8_t)(0xFFU << (8U - rem));
            out->addr[i] = addr.s6_addr[i] & mask;
            rem = 0;
        } else {
            out->addr[i] = 0;
        }
    }
    out->prefixlen = prefix;
    char norm[INET6_ADDRSTRLEN];
    if (!inet_ntop(AF_INET6, out->addr, norm, sizeof(norm))) return -1;
    snprintf(out->text, sizeof(out->text), "%s/%u", norm, prefix);
    return 0;
}

int rootd_load_config(const char *path, struct rootd_config *cfg, char *err, size_t err_sz) {
    memset(cfg, 0, sizeof(*cfg));
    cfg->mode = ROOTD_MODE_EBPF;
    cfg->socks_port = 2080;
    cfg->dns_port = 1053;
    cfg->bridge_tcp_port = 2081;
    cfg->bridge_udp_port = 2082;
    cfg->uid_mode = TACHYON_UID_MODE_ALL;
    cfg->hijack_dns = true;
    cfg->udp_proxy = true;
    cfg->ipv6 = false;

    FILE *f = fopen(path, "rb");
    if (!f) {
        snprintf(err, err_sz, "cannot open config %s: %s", path, strerror(errno));
        return -1;
    }
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        snprintf(err, err_sz, "fseek failed");
        return -1;
    }
    long fsz = ftell(f);
    if (fsz <= 0 || fsz > 1024 * 1024) {
        fclose(f);
        snprintf(err, err_sz, "invalid config size: %ld", fsz);
        return -1;
    }
    rewind(f);
    char *raw = malloc((size_t)fsz + 1);
    if (!raw) {
        fclose(f);
        snprintf(err, err_sz, "oom");
        return -1;
    }
    size_t nread = fread(raw, 1, (size_t)fsz, f);
    fclose(f);
    raw[nread] = '\0';

    const char *p = raw;
    skip_ws(&p);
    if (*p != '{') {
        free(raw);
        snprintf(err, err_sz, "config root must be JSON object");
        return -1;
    }
    p++;
    skip_ws(&p);
    if (*p == '}') {
        free(raw);
        return 0;
    }

    char key[64];
    char str_val[PATH_MAX];
    while (1) {
        if (parse_string(&p, key, sizeof(key)) != 0) {
            free(raw);
            snprintf(err, err_sz, "invalid JSON key");
            return -1;
        }
        skip_ws(&p);
        if (*p != ':') {
            free(raw);
            snprintf(err, err_sz, "expected ':' after key %s", key);
            return -1;
        }
        p++;
        skip_ws(&p);

        if (strcmp(key, "mode") == 0) {
            if (parse_string(&p, str_val, sizeof(str_val)) != 0) goto bad_val;
            if (strcmp(str_val, "tproxy") == 0) cfg->mode = ROOTD_MODE_TPROXY;
            else if (strcmp(str_val, "ebpf") == 0) cfg->mode = ROOTD_MODE_EBPF;
            else goto bad_val;
        } else if (strcmp(key, "socks_port") == 0) {
            uint64_t v = 0;
            if (parse_uint(&p, &v) != 0 || v == 0 || v > 65535) goto bad_val;
            cfg->socks_port = (uint16_t)v;
        } else if (strcmp(key, "dns_port") == 0) {
            uint64_t v = 0;
            if (parse_uint(&p, &v) != 0 || v > 65535) goto bad_val;
            cfg->dns_port = (uint16_t)v;
        } else if (strcmp(key, "bridge_tcp_port") == 0) {
            uint64_t v = 0;
            if (parse_uint(&p, &v) != 0 || v == 0 || v > 65535) goto bad_val;
            cfg->bridge_tcp_port = (uint16_t)v;
        } else if (strcmp(key, "bridge_udp_port") == 0) {
            uint64_t v = 0;
            if (parse_uint(&p, &v) != 0 || v == 0 || v > 65535) goto bad_val;
            cfg->bridge_udp_port = (uint16_t)v;
        } else if (strcmp(key, "app_uid") == 0) {
            uint64_t v = 0;
            if (parse_uint(&p, &v) != 0 || v > 0xFFFFFFFFULL) goto bad_val;
            cfg->app_uid = (uint32_t)v;
        } else if (strcmp(key, "uid_mode") == 0) {
            if (parse_string(&p, str_val, sizeof(str_val)) != 0) goto bad_val;
            if (strcmp(str_val, "allow") == 0) cfg->uid_mode = TACHYON_UID_MODE_ALLOW;
            else if (strcmp(str_val, "deny") == 0) cfg->uid_mode = TACHYON_UID_MODE_DENY;
            else cfg->uid_mode = TACHYON_UID_MODE_ALL;
        } else if (strcmp(key, "hijack_dns") == 0) {
            if (parse_bool(&p, &cfg->hijack_dns) != 0) goto bad_val;
        } else if (strcmp(key, "udp_proxy") == 0) {
            if (parse_bool(&p, &cfg->udp_proxy) != 0) goto bad_val;
        } else if (strcmp(key, "ipv6") == 0) {
            if (parse_bool(&p, &cfg->ipv6) != 0) goto bad_val;
        } else if (strcmp(key, "state_dir") == 0) {
            if (parse_string(&p, cfg->state_dir, sizeof(cfg->state_dir)) != 0) goto bad_val;
        } else if (strcmp(key, "uids") == 0) {
            if (*p != '[') goto bad_val;
            p++;
            skip_ws(&p);
            if (*p != ']') {
                while (1) {
                    uint64_t u = 0;
                    if (parse_uint(&p, &u) != 0 || u > 0xFFFFFFFFULL) goto bad_val;
                    if (cfg->uid_count < ROOTD_MAX_UIDS) {
                        cfg->uids[cfg->uid_count++] = (uint32_t)u;
                    }
                    skip_ws(&p);
                    if (*p == ',') { p++; continue; }
                    if (*p == ']') { p++; break; }
                    goto bad_val;
                }
            } else {
                p++;
            }
        } else if (strcmp(key, "bypass_v4") == 0) {
            if (*p != '[') goto bad_val;
            p++;
            skip_ws(&p);
            if (*p != ']') {
                while (1) {
                    if (parse_string(&p, str_val, sizeof(str_val)) != 0) goto bad_val;
                    if (cfg->bypass_v4_count < ROOTD_MAX_CIDRS) {
                        if (parse_cidr_v4(str_val, &cfg->bypass_v4[cfg->bypass_v4_count]) == 0) {
                            cfg->bypass_v4_count++;
                        }
                    }
                    skip_ws(&p);
                    if (*p == ',') { p++; continue; }
                    if (*p == ']') { p++; break; }
                    goto bad_val;
                }
            } else {
                p++;
            }
        } else if (strcmp(key, "bypass_v6") == 0) {
            if (*p != '[') goto bad_val;
            p++;
            skip_ws(&p);
            if (*p != ']') {
                while (1) {
                    if (parse_string(&p, str_val, sizeof(str_val)) != 0) goto bad_val;
                    if (cfg->bypass_v6_count < ROOTD_MAX_CIDRS) {
                        if (parse_cidr_v6(str_val, &cfg->bypass_v6[cfg->bypass_v6_count]) == 0) {
                            cfg->bypass_v6_count++;
                        }
                    }
                    skip_ws(&p);
                    if (*p == ',') { p++; continue; }
                    if (*p == ']') { p++; break; }
                    goto bad_val;
                }
            } else {
                p++;
            }
        } else {
            if (skip_value(&p) != 0) goto bad_val;
        }

        skip_ws(&p);
        if (*p == ',') {
            p++;
            continue;
        }
        if (*p == '}') {
            break;
        }
        goto bad_val;
    }

    free(raw);
    return 0;

bad_val:
    free(raw);
    snprintf(err, err_sz, "invalid value for key '%s'", key);
    return -1;
}
