#include "rootd.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define BRIDGE_MAX_TCP 4096
#define BRIDGE_MAX_UDP 1024
#define BRIDGE_BUF_SZ 32768
#define BRIDGE_UDP_QUEUE 8
#define BRIDGE_TCP_IDLE_SEC 300
#define BRIDGE_UDP_IDLE_SEC 60
#define BRIDGE_REPLY_CACHE_SZ 64

enum ep_kind {
    EP_LISTEN_TCP_V4 = 1,
    EP_LISTEN_TCP_V6,
    EP_LISTEN_UDP_V4,
    EP_LISTEN_UDP_V6,
    EP_TCP_CLIENT,
    EP_TCP_UPSTREAM,
    EP_UDP_CTRL,
    EP_UDP_RELAY,
    EP_SIGNALFD,
    EP_STDIN,
};

struct ep_tag {
    enum ep_kind kind;
    void *ptr;
};

enum tcp_state {
    TCP_ST_GREET_WAIT = 0,
    TCP_ST_REQ_WAIT,
    TCP_ST_RELAY,
};

struct tcp_conn {
    struct ep_tag client_tag;
    struct ep_tag up_tag;
    int client_fd;
    int up_fd;
    enum tcp_state state;
    bool client_eof;
    bool up_eof;
    bool dead;
    struct sockaddr_storage orig_dst;
    uint8_t c2u_buf[BRIDGE_BUF_SZ];
    size_t c2u_len;
    size_t c2u_off;
    uint8_t u2c_buf[BRIDGE_BUF_SZ];
    size_t u2c_len;
    size_t u2c_off;
    uint8_t hs_buf[512];
    size_t hs_len;
    time_t last_active;
    struct tcp_conn *next;
    struct tcp_conn *free_next;
};

enum udp_state {
    UDP_ST_GREET_WAIT = 0,
    UDP_ST_ASSOC_WAIT,
    UDP_ST_READY,
};

struct queued_dgram {
    struct sockaddr_storage dst;
    size_t len;
    uint8_t *data;
};

struct udp_session {
    struct ep_tag ctrl_tag;
    struct ep_tag relay_tag;
    struct sockaddr_storage client_addr;
    int ctrl_fd;
    int relay_fd;
    enum udp_state state;
    bool dead;
    uint8_t out_buf[16];
    size_t out_len;
    size_t out_off;
    uint8_t hs_buf[512];
    size_t hs_len;
    struct queued_dgram queue[BRIDGE_UDP_QUEUE];
    size_t queue_cnt;
    time_t last_active;
    struct udp_session *next;
    struct udp_session *free_next;
};

struct reply_sock_slot {
    bool used;
    struct sockaddr_storage src_addr;
    int fd;
    time_t last_used;
};

struct bridge_ctx {
    int epfd;
    int sfd;
    int listen_tcp4;
    int listen_tcp6;
    int listen_udp4;
    int listen_udp6;
    struct ep_tag tag_tcp4;
    struct ep_tag tag_tcp6;
    struct ep_tag tag_udp4;
    struct ep_tag tag_udp6;
    struct ep_tag tag_sig;
    struct ep_tag tag_stdin;

    struct rootd_config cfg;
    const char *config_path;
    struct rootd_bpf_runtime *bpf_rt;
    bool bpf_active;
    bool udp_tproxy_active;
    bool dns_nat_active;

    struct tcp_conn *tcp_head;
    size_t tcp_count;
    struct tcp_conn *tcp_free_head;

    struct udp_session *udp_head;
    size_t udp_count;
    struct udp_session *udp_free_head;

    struct reply_sock_slot reply_cache[BRIDGE_REPLY_CACHE_SZ];
    char stdin_buf[256];
    size_t stdin_len;
    bool running;
};

static int set_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static int epoll_mod_fd(int epfd, int fd, uint32_t events, struct ep_tag *tag) {
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = events;
    ev.data.ptr = tag;
    return epoll_ctl(epfd, EPOLL_CTL_MOD, fd, &ev);
}

static int epoll_add_fd(int epfd, int fd, uint32_t events, struct ep_tag *tag) {
    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = events;
    ev.data.ptr = tag;
    return epoll_ctl(epfd, EPOLL_CTL_ADD, fd, &ev);
}

static int create_tcp_listener(bool v6, uint16_t port, bool transparent) {
    int fam = v6 ? AF_INET6 : AF_INET;
    int fd = socket(fam, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    if (v6) {
        (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof(one));
        if (transparent) {
            if (setsockopt(fd, SOL_IPV6, IPV6_TRANSPARENT, &one, sizeof(one)) != 0) {
                close(fd);
                return -1;
            }
        }
    } else {
        if (transparent) {
            if (setsockopt(fd, SOL_IP, IP_TRANSPARENT, &one, sizeof(one)) != 0) {
                close(fd);
                return -1;
            }
        }
    }
    struct sockaddr_storage ss;
    memset(&ss, 0, sizeof(ss));
    socklen_t slen = 0;
    if (!v6) {
        struct sockaddr_in *s4 = (struct sockaddr_in *)&ss;
        s4->sin_family = AF_INET;
        s4->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        s4->sin_port = htons(port);
        slen = sizeof(*s4);
    } else {
        struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&ss;
        s6->sin6_family = AF_INET6;
        s6->sin6_addr = in6addr_loopback;
        s6->sin6_port = htons(port);
        slen = sizeof(*s6);
    }
    if (bind(fd, (struct sockaddr *)&ss, slen) != 0 || listen(fd, 256) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int create_udp_listener(bool v6, uint16_t port) {
    int fam = v6 ? AF_INET6 : AF_INET;
    int fd = socket(fam, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    if (v6) {
        (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof(one));
        if (setsockopt(fd, SOL_IPV6, IPV6_TRANSPARENT, &one, sizeof(one)) != 0 ||
            setsockopt(fd, SOL_IPV6, IPV6_RECVORIGDSTADDR, &one, sizeof(one)) != 0) {
            close(fd);
            return -1;
        }
    } else {
        if (setsockopt(fd, SOL_IP, IP_TRANSPARENT, &one, sizeof(one)) != 0 ||
            setsockopt(fd, SOL_IP, IP_RECVORIGDSTADDR, &one, sizeof(one)) != 0) {
            close(fd);
            return -1;
        }
    }
    struct sockaddr_storage ss;
    memset(&ss, 0, sizeof(ss));
    socklen_t slen = 0;
    if (!v6) {
        struct sockaddr_in *s4 = (struct sockaddr_in *)&ss;
        s4->sin_family = AF_INET;
        s4->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        s4->sin_port = htons(port);
        slen = sizeof(*s4);
    } else {
        struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&ss;
        s6->sin6_family = AF_INET6;
        s6->sin6_addr = in6addr_loopback;
        s6->sin6_port = htons(port);
        slen = sizeof(*s6);
    }
    if (bind(fd, (struct sockaddr *)&ss, slen) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int connect_local_socks(uint16_t socks_port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int one = 1;
    uint32_t mark = TACHYON_FWMARK_BYPASS;
    (void)setsockopt(fd, SOL_SOCKET, SO_MARK, &mark, sizeof(mark));
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

    struct sockaddr_in s4;
    memset(&s4, 0, sizeof(s4));
    s4.sin_family = AF_INET;
    s4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    s4.sin_port = htons(socks_port);
    int rc = connect(fd, (struct sockaddr *)&s4, sizeof(s4));
    if (rc < 0 && errno != EINPROGRESS) {
        close(fd);
        return -1;
    }
    return fd;
}

static size_t encode_socks5_connect(const struct sockaddr_storage *dst, uint8_t *out) {
    out[0] = 0x05;
    out[1] = 0x01;
    out[2] = 0x00;
    if (dst->ss_family == AF_INET) {
        const struct sockaddr_in *s4 = (const struct sockaddr_in *)dst;
        out[3] = 0x01;
        memcpy(out + 4, &s4->sin_addr, 4);
        memcpy(out + 8, &s4->sin_port, 2);
        return 10;
    }
    const struct sockaddr_in6 *s6 = (const struct sockaddr_in6 *)dst;
    out[3] = 0x04;
    memcpy(out + 4, &s6->sin6_addr, 16);
    memcpy(out + 20, &s6->sin6_port, 2);
    return 22;
}

static int parse_socks5_reply(const uint8_t *buf, size_t len, size_t *consumed,
                              struct sockaddr_storage *bnd_out) {
    if (len < 4) return 0;
    if (buf[0] != 0x05 || buf[1] != 0x00) return -1;
    uint8_t atyp = buf[3];
    size_t need = 0;
    if (atyp == 0x01) need = 4 + 4 + 2;
    else if (atyp == 0x04) need = 4 + 16 + 2;
    else if (atyp == 0x03) {
        if (len < 5) return 0;
        need = 5 + (size_t)buf[4] + 2;
    } else {
        return -1;
    }
    if (len < need) return 0;
    if (bnd_out) {
        memset(bnd_out, 0, sizeof(*bnd_out));
        if (atyp == 0x01) {
            struct sockaddr_in *s4 = (struct sockaddr_in *)bnd_out;
            s4->sin_family = AF_INET;
            memcpy(&s4->sin_addr, buf + 4, 4);
            memcpy(&s4->sin_port, buf + 8, 2);
            if (s4->sin_addr.s_addr == 0) s4->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        } else if (atyp == 0x04) {
            struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)bnd_out;
            s6->sin6_family = AF_INET6;
            memcpy(&s6->sin6_addr, buf + 4, 16);
            memcpy(&s6->sin6_port, buf + 20, 2);
            struct in6_addr zero6;
            memset(&zero6, 0, sizeof(zero6));
            if (memcmp(&s6->sin6_addr, &zero6, 16) == 0) s6->sin6_addr = in6addr_loopback;
        }
    }
    *consumed = need;
    return 1;
}

static void mark_tcp_dead(struct bridge_ctx *ctx, struct tcp_conn *c) {
    if (c->dead) return;
    c->dead = true;
    if (c->client_fd >= 0) {
        epoll_ctl(ctx->epfd, EPOLL_CTL_DEL, c->client_fd, NULL);
        close(c->client_fd);
        c->client_fd = -1;
    }
    if (c->up_fd >= 0) {
        epoll_ctl(ctx->epfd, EPOLL_CTL_DEL, c->up_fd, NULL);
        close(c->up_fd);
        c->up_fd = -1;
    }
    c->free_next = ctx->tcp_free_head;
    ctx->tcp_free_head = c;
}

static void flush_dead_tcp(struct bridge_ctx *ctx) {
    struct tcp_conn *dead_list = ctx->tcp_free_head;
    ctx->tcp_free_head = NULL;
    if (!dead_list) return;

    struct tcp_conn **pp = &ctx->tcp_head;
    while (*pp) {
        struct tcp_conn *cur = *pp;
        if (cur->dead) {
            *pp = cur->next;
            ctx->tcp_count--;
            free(cur);
        } else {
            pp = &cur->next;
        }
    }
}

static void update_tcp_epoll(struct bridge_ctx *ctx, struct tcp_conn *c) {
    if (c->dead) return;
    uint32_t cev = EPOLLRDHUP;
    uint32_t uev = EPOLLRDHUP;

    if (c->state == TCP_ST_RELAY) {
        if (!c->client_eof && c->c2u_len < sizeof(c->c2u_buf)) cev |= EPOLLIN;
        if (c->u2c_off < c->u2c_len) cev |= EPOLLOUT;
        if (!c->up_eof && c->u2c_len < sizeof(c->u2c_buf)) uev |= EPOLLIN;
        if (c->c2u_off < c->c2u_len) uev |= EPOLLOUT;
    } else {
        uev |= EPOLLIN;
        if (c->c2u_off < c->c2u_len) uev |= EPOLLOUT;
    }
    (void)epoll_mod_fd(ctx->epfd, c->client_fd, cev, &c->client_tag);
    (void)epoll_mod_fd(ctx->epfd, c->up_fd, uev, &c->up_tag);
}

static void handle_tcp_accept(struct bridge_ctx *ctx, int lfd, bool v6) {
    while (1) {
        struct sockaddr_storage peer;
        socklen_t plen = sizeof(peer);
        int cfd = accept4(lfd, (struct sockaddr *)&peer, &plen, SOCK_NONBLOCK | SOCK_CLOEXEC);
        if (cfd < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            break;
        }
        if (ctx->tcp_count >= BRIDGE_MAX_TCP) {
            close(cfd);
            continue;
        }
        int one = 1;
        (void)setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

        struct sockaddr_storage orig_dst;
        memset(&orig_dst, 0, sizeof(orig_dst));
        bool dst_ok = false;

        if (ctx->bpf_active) {
            uint16_t peer_port = v6 ? ntohs(((struct sockaddr_in6 *)&peer)->sin6_port)
                                    : ntohs(((struct sockaddr_in *)&peer)->sin_port);
            uint32_t fam = v6 ? TACHYON_AF_INET6 : TACHYON_AF_INET;
            struct tachyon_orig_dst bdst;
            memset(&bdst, 0, sizeof(bdst));
            if (rootd_bpf_lookup_tcp_nat(ctx->bpf_rt, fam, peer_port, &bdst) != 0) {
                sched_yield();
                (void)rootd_bpf_lookup_tcp_nat(ctx->bpf_rt, fam, peer_port, &bdst);
            }
            if (bdst.family == TACHYON_AF_INET) {
                struct sockaddr_in *d4 = (struct sockaddr_in *)&orig_dst;
                d4->sin_family = AF_INET;
                memcpy(&d4->sin_addr, &bdst.addr[0], 4);
                d4->sin_port = bdst.port_be;
                dst_ok = true;
            } else if (bdst.family == TACHYON_AF_INET6) {
                struct sockaddr_in6 *d6 = (struct sockaddr_in6 *)&orig_dst;
                d6->sin6_family = AF_INET6;
                memcpy(&d6->sin6_addr, bdst.addr, 16);
                d6->sin6_port = bdst.port_be;
                dst_ok = true;
            }
        } else {
            socklen_t dlen = sizeof(orig_dst);
            if (getsockname(cfd, (struct sockaddr *)&orig_dst, &dlen) == 0) {
                dst_ok = true;
            }
        }

        if (!dst_ok) {
            close(cfd);
            continue;
        }

        int ufd = connect_local_socks(ctx->cfg.socks_port);
        if (ufd < 0) {
            close(cfd);
            continue;
        }

        struct tcp_conn *c = calloc(1, sizeof(*c));
        if (!c) {
            close(cfd);
            close(ufd);
            continue;
        }
        c->client_fd = cfd;
        c->up_fd = ufd;
        c->state = TCP_ST_GREET_WAIT;
        c->orig_dst = orig_dst;
        c->last_active = time(NULL);
        c->client_tag.kind = EP_TCP_CLIENT;
        c->client_tag.ptr = c;
        c->up_tag.kind = EP_TCP_UPSTREAM;
        c->up_tag.ptr = c;

        /* Отправляем приветствие SOCKS5 no-auth */
        c->c2u_buf[0] = 0x05;
        c->c2u_buf[1] = 0x01;
        c->c2u_buf[2] = 0x00;
        c->c2u_len = 3;
        c->c2u_off = 0;

        if (epoll_add_fd(ctx->epfd, cfd, EPOLLRDHUP, &c->client_tag) != 0 ||
            epoll_add_fd(ctx->epfd, ufd, EPOLLIN | EPOLLOUT | EPOLLRDHUP, &c->up_tag) != 0) {
            if (c->client_fd >= 0) { epoll_ctl(ctx->epfd, EPOLL_CTL_DEL, c->client_fd, NULL); close(c->client_fd); }
            if (c->up_fd >= 0) { epoll_ctl(ctx->epfd, EPOLL_CTL_DEL, c->up_fd, NULL); close(c->up_fd); }
            free(c);
            continue;
        }

        c->next = ctx->tcp_head;
        ctx->tcp_head = c;
        ctx->tcp_count++;
    }
}

static void pump_write(int fd, uint8_t *buf, size_t *len, size_t *off, bool *err_out) {
    while (*off < *len) {
        ssize_t n = send(fd, buf + *off, *len - *off, MSG_NOSIGNAL);
        if (n > 0) {
            *off += (size_t)n;
            if (*off == *len) {
                *off = 0;
                *len = 0;
                break;
            }
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else {
            *err_out = true;
            break;
        }
    }
}

static void handle_tcp_event(struct bridge_ctx *ctx, struct tcp_conn *c, bool is_client, uint32_t ev) {
    if (c->dead) return;
    c->last_active = time(NULL);

    if (ev & EPOLLERR) {
        mark_tcp_dead(ctx, c);
        return;
    }

    if (is_client) {
        if (ev & EPOLLOUT) {
            bool werr = false;
            pump_write(c->client_fd, c->u2c_buf, &c->u2c_len, &c->u2c_off, &werr);
            if (werr) { mark_tcp_dead(ctx, c); return; }
            if (c->up_eof && c->u2c_off == c->u2c_len) {
                shutdown(c->client_fd, SHUT_WR);
            }
        }
        if ((ev & (EPOLLIN | EPOLLHUP | EPOLLRDHUP)) && c->state == TCP_ST_RELAY) {
            while (!c->client_eof && c->c2u_len < sizeof(c->c2u_buf)) {
                ssize_t n = recv(c->client_fd, c->c2u_buf + c->c2u_len, sizeof(c->c2u_buf) - c->c2u_len, 0);
                if (n > 0) {
                    c->c2u_len += (size_t)n;
                } else if (n == 0) {
                    c->client_eof = true;
                    break;
                } else if (errno == EINTR) {
                    continue;
                } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    break;
                } else {
                    mark_tcp_dead(ctx, c);
                    return;
                }
            }
            if (c->c2u_off < c->c2u_len) {
                bool werr = false;
                pump_write(c->up_fd, c->c2u_buf, &c->c2u_len, &c->c2u_off, &werr);
                if (werr) { mark_tcp_dead(ctx, c); return; }
            }
            if (c->client_eof && c->c2u_off == c->c2u_len) {
                shutdown(c->up_fd, SHUT_WR);
            }
        }
    } else {
        if (ev & EPOLLOUT) {
            bool werr = false;
            pump_write(c->up_fd, c->c2u_buf, &c->c2u_len, &c->c2u_off, &werr);
            if (werr) { mark_tcp_dead(ctx, c); return; }
            if (c->state == TCP_ST_RELAY && c->client_eof && c->c2u_off == c->c2u_len) {
                shutdown(c->up_fd, SHUT_WR);
            }
        }
        if (ev & (EPOLLIN | EPOLLHUP | EPOLLRDHUP)) {
            if (c->state != TCP_ST_RELAY) {
                while (c->hs_len < sizeof(c->hs_buf)) {
                    ssize_t n = recv(c->up_fd, c->hs_buf + c->hs_len, sizeof(c->hs_buf) - c->hs_len, 0);
                    if (n > 0) c->hs_len += (size_t)n;
                    else if (n == 0) { mark_tcp_dead(ctx, c); return; }
                    else if (errno == EINTR) continue;
                    else if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                    else { mark_tcp_dead(ctx, c); return; }
                }
                if (c->state == TCP_ST_GREET_WAIT && c->hs_len >= 2) {
                    if (c->hs_buf[0] != 0x05 || c->hs_buf[1] != 0x00) {
                        mark_tcp_dead(ctx, c);
                        return;
                    }
                    memmove(c->hs_buf, c->hs_buf + 2, c->hs_len - 2);
                    c->hs_len -= 2;
                    c->c2u_off = 0;
                    c->c2u_len = encode_socks5_connect(&c->orig_dst, c->c2u_buf);
                    c->state = TCP_ST_REQ_WAIT;
                    bool werr = false;
                    pump_write(c->up_fd, c->c2u_buf, &c->c2u_len, &c->c2u_off, &werr);
                    if (werr) { mark_tcp_dead(ctx, c); return; }
                }
                if (c->state == TCP_ST_REQ_WAIT && c->hs_len >= 4) {
                    size_t consumed = 0;
                    int pr = parse_socks5_reply(c->hs_buf, c->hs_len, &consumed, NULL);
                    if (pr < 0) {
                        mark_tcp_dead(ctx, c);
                        return;
                    }
                    if (pr > 0) {
                        size_t rem = c->hs_len - consumed;
                        if (rem > 0) {
                            size_t copy = rem < sizeof(c->u2c_buf) ? rem : sizeof(c->u2c_buf);
                            memcpy(c->u2c_buf, c->hs_buf + consumed, copy);
                            c->u2c_len = copy;
                            c->u2c_off = 0;
                        }
                        c->hs_len = 0;
                        c->state = TCP_ST_RELAY;
                    }
                }
            }
            if (c->state == TCP_ST_RELAY) {
                while (!c->up_eof && c->u2c_len < sizeof(c->u2c_buf)) {
                    ssize_t n = recv(c->up_fd, c->u2c_buf + c->u2c_len, sizeof(c->u2c_buf) - c->u2c_len, 0);
                    if (n > 0) {
                        c->u2c_len += (size_t)n;
                    } else if (n == 0) {
                        c->up_eof = true;
                        break;
                    } else if (errno == EINTR) {
                        continue;
                    } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
                        break;
                    } else {
                        mark_tcp_dead(ctx, c);
                        return;
                    }
                }
                if (c->u2c_off < c->u2c_len) {
                    bool werr = false;
                    pump_write(c->client_fd, c->u2c_buf, &c->u2c_len, &c->u2c_off, &werr);
                    if (werr) { mark_tcp_dead(ctx, c); return; }
                }
                if (c->up_eof && c->u2c_off == c->u2c_len) {
                    shutdown(c->client_fd, SHUT_WR);
                }
            }
        }
    }

    if (c->client_eof && c->up_eof && c->c2u_off == c->c2u_len && c->u2c_off == c->u2c_len) {
        mark_tcp_dead(ctx, c);
        return;
    }
    update_tcp_epoll(ctx, c);
}

static bool sockaddr_equal(const struct sockaddr_storage *a, const struct sockaddr_storage *b) {
    if (a->ss_family != b->ss_family) return false;
    if (a->ss_family == AF_INET) {
        const struct sockaddr_in *a4 = (const struct sockaddr_in *)a;
        const struct sockaddr_in *b4 = (const struct sockaddr_in *)b;
        return a4->sin_port == b4->sin_port && a4->sin_addr.s_addr == b4->sin_addr.s_addr;
    }
    if (a->ss_family == AF_INET6) {
        const struct sockaddr_in6 *a6 = (const struct sockaddr_in6 *)a;
        const struct sockaddr_in6 *b6 = (const struct sockaddr_in6 *)b;
        return a6->sin6_port == b6->sin6_port &&
               memcmp(&a6->sin6_addr, &b6->sin6_addr, 16) == 0;
    }
    return false;
}

static void mark_udp_dead(struct bridge_ctx *ctx, struct udp_session *s) {
    if (s->dead) return;
    s->dead = true;
    if (s->ctrl_fd >= 0) {
        epoll_ctl(ctx->epfd, EPOLL_CTL_DEL, s->ctrl_fd, NULL);
        close(s->ctrl_fd);
        s->ctrl_fd = -1;
    }
    if (s->relay_fd >= 0) {
        epoll_ctl(ctx->epfd, EPOLL_CTL_DEL, s->relay_fd, NULL);
        close(s->relay_fd);
        s->relay_fd = -1;
    }
    for (size_t i = 0; i < s->queue_cnt; i++) {
        free(s->queue[i].data);
        s->queue[i].data = NULL;
    }
    s->queue_cnt = 0;
    s->free_next = ctx->udp_free_head;
    ctx->udp_free_head = s;
}

static void flush_dead_udp(struct bridge_ctx *ctx) {
    struct udp_session *dead_list = ctx->udp_free_head;
    ctx->udp_free_head = NULL;
    if (!dead_list) return;

    struct udp_session **pp = &ctx->udp_head;
    while (*pp) {
        struct udp_session *cur = *pp;
        if (cur->dead) {
            *pp = cur->next;
            ctx->udp_count--;
            free(cur);
        } else {
            pp = &cur->next;
        }
    }
}

static void send_socks_udp(struct udp_session *s, const struct sockaddr_storage *dst,
                           const uint8_t *payload, size_t plen) {
    if (s->relay_fd < 0 || plen > 65000) return;
    static uint8_t pkt[65536];
    size_t hdr_len = 0;
    pkt[0] = 0x00;
    pkt[1] = 0x00;
    pkt[2] = 0x00;
    if (dst->ss_family == AF_INET) {
        const struct sockaddr_in *d4 = (const struct sockaddr_in *)dst;
        pkt[3] = 0x01;
        memcpy(pkt + 4, &d4->sin_addr, 4);
        memcpy(pkt + 8, &d4->sin_port, 2);
        hdr_len = 10;
    } else if (dst->ss_family == AF_INET6) {
        const struct sockaddr_in6 *d6 = (const struct sockaddr_in6 *)dst;
        pkt[3] = 0x04;
        memcpy(pkt + 4, &d6->sin6_addr, 16);
        memcpy(pkt + 20, &d6->sin6_port, 2);
        hdr_len = 22;
    } else {
        return;
    }
    memcpy(pkt + hdr_len, payload, plen);
    (void)send(s->relay_fd, pkt, hdr_len + plen, MSG_NOSIGNAL);
}

static int get_reply_socket(struct bridge_ctx *ctx, const struct sockaddr_storage *src) {
    time_t now = time(NULL);
    int free_idx = -1;
    int oldest_idx = 0;
    for (int i = 0; i < BRIDGE_REPLY_CACHE_SZ; i++) {
        if (ctx->reply_cache[i].used) {
            if (sockaddr_equal(&ctx->reply_cache[i].src_addr, src)) {
                ctx->reply_cache[i].last_used = now;
                return ctx->reply_cache[i].fd;
            }
            if (ctx->reply_cache[i].last_used < ctx->reply_cache[oldest_idx].last_used) {
                oldest_idx = i;
            }
        } else if (free_idx < 0) {
            free_idx = i;
        }
    }
    int slot = (free_idx >= 0) ? free_idx : oldest_idx;
    if (ctx->reply_cache[slot].used && ctx->reply_cache[slot].fd >= 0) {
        close(ctx->reply_cache[slot].fd);
        ctx->reply_cache[slot].fd = -1;
        ctx->reply_cache[slot].used = false;
    }

    int fam = (src->ss_family == AF_INET6) ? AF_INET6 : AF_INET;
    int fd = socket(fam, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int one = 1;
    uint32_t mark = TACHYON_FWMARK_BYPASS;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    (void)setsockopt(fd, SOL_SOCKET, SO_MARK, &mark, sizeof(mark));
    if (fam == AF_INET6) {
        if (setsockopt(fd, SOL_IPV6, IPV6_TRANSPARENT, &one, sizeof(one)) != 0) {
            close(fd);
            return -1;
        }
    } else {
        if (setsockopt(fd, SOL_IP, IP_TRANSPARENT, &one, sizeof(one)) != 0) {
            close(fd);
            return -1;
        }
    }
    socklen_t slen = (fam == AF_INET6) ? sizeof(struct sockaddr_in6) : sizeof(struct sockaddr_in);
    if (bind(fd, (const struct sockaddr *)src, slen) != 0) {
        close(fd);
        return -1;
    }
    ctx->reply_cache[slot].used = true;
    ctx->reply_cache[slot].src_addr = *src;
    ctx->reply_cache[slot].fd = fd;
    ctx->reply_cache[slot].last_used = now;
    return fd;
}

static void handle_udp_listen_read(struct bridge_ctx *ctx, int lfd, bool v6) {
    static uint8_t buf[65536];
    uint8_t cbuf[256];
    while (1) {
        struct sockaddr_storage client_addr;
        struct iovec iov = { .iov_base = buf, .iov_len = sizeof(buf) };
        struct msghdr msg;
        memset(&msg, 0, sizeof(msg));
        msg.msg_name = &client_addr;
        msg.msg_namelen = sizeof(client_addr);
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        msg.msg_control = cbuf;
        msg.msg_controllen = sizeof(cbuf);

        ssize_t n = recvmsg(lfd, &msg, 0);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) continue;

        struct sockaddr_storage orig_dst;
        memset(&orig_dst, 0, sizeof(orig_dst));
        bool has_dst = false;
        for (struct cmsghdr *cm = CMSG_FIRSTHDR(&msg); cm; cm = CMSG_NXTHDR(&msg, cm)) {
            if (!v6 && cm->cmsg_level == SOL_IP && cm->cmsg_type == IP_ORIGDSTADDR &&
                cm->cmsg_len >= CMSG_LEN(sizeof(struct sockaddr_in))) {
                memcpy(&orig_dst, CMSG_DATA(cm), sizeof(struct sockaddr_in));
                has_dst = true;
                break;
            }
            if (v6 && cm->cmsg_level == SOL_IPV6 && cm->cmsg_type == IPV6_ORIGDSTADDR &&
                cm->cmsg_len >= CMSG_LEN(sizeof(struct sockaddr_in6))) {
                memcpy(&orig_dst, CMSG_DATA(cm), sizeof(struct sockaddr_in6));
                has_dst = true;
                break;
            }
        }
        if (!has_dst) continue;

        /* Если на IPv6 сокет пришёл v4-mapped, разворачиваем в IPv4 */
        if (orig_dst.ss_family == AF_INET6) {
            struct sockaddr_in6 *d6 = (struct sockaddr_in6 *)&orig_dst;
            if (IN6_IS_ADDR_V4MAPPED(&d6->sin6_addr)) {
                struct sockaddr_in d4;
                memset(&d4, 0, sizeof(d4));
                d4.sin_family = AF_INET;
                memcpy(&d4.sin_addr, &d6->sin6_addr.s6_addr[12], 4);
                d4.sin_port = d6->sin6_port;
                memcpy(&orig_dst, &d4, sizeof(d4));
            }
        }

        struct udp_session *s = NULL;
        for (struct udp_session *it = ctx->udp_head; it; it = it->next) {
            if (!it->dead && sockaddr_equal(&it->client_addr, &client_addr)) {
                s = it;
                break;
            }
        }
        if (!s) {
            if (ctx->udp_count >= BRIDGE_MAX_UDP) continue;
            int cfd = connect_local_socks(ctx->cfg.socks_port);
            if (cfd < 0) continue;
            s = calloc(1, sizeof(*s));
            if (!s) { close(cfd); continue; }
            s->client_addr = client_addr;
            s->ctrl_fd = cfd;
            s->relay_fd = -1;
            s->state = UDP_ST_GREET_WAIT;
            s->last_active = time(NULL);
            s->ctrl_tag.kind = EP_UDP_CTRL;
            s->ctrl_tag.ptr = s;
            s->relay_tag.kind = EP_UDP_RELAY;
            s->relay_tag.ptr = s;
            s->out_buf[0] = 0x05;
            s->out_buf[1] = 0x01;
            s->out_buf[2] = 0x00;
            s->out_len = 3;
            s->out_off = 0;
            if (epoll_add_fd(ctx->epfd, cfd, EPOLLIN | EPOLLOUT | EPOLLRDHUP, &s->ctrl_tag) != 0) {
                close(cfd);
                free(s);
                continue;
            }
            s->next = ctx->udp_head;
            ctx->udp_head = s;
            ctx->udp_count++;
        }

        s->last_active = time(NULL);
        if (s->state == UDP_ST_READY) {
            send_socks_udp(s, &orig_dst, buf, (size_t)n);
        } else if (s->queue_cnt < BRIDGE_UDP_QUEUE) {
            uint8_t *copy = malloc((size_t)n);
            if (copy) {
                memcpy(copy, buf, (size_t)n);
                s->queue[s->queue_cnt].dst = orig_dst;
                s->queue[s->queue_cnt].len = (size_t)n;
                s->queue[s->queue_cnt].data = copy;
                s->queue_cnt++;
            }
        }
    }
}

static void handle_udp_ctrl(struct bridge_ctx *ctx, struct udp_session *s, uint32_t ev) {
    if (s->dead) return;
    s->last_active = time(NULL);
    if (ev & (EPOLLERR | EPOLLHUP | EPOLLRDHUP)) {
        mark_udp_dead(ctx, s);
        return;
    }
    if (ev & EPOLLOUT) {
        bool werr = false;
        if (s->out_off < s->out_len) {
            pump_write(s->ctrl_fd, s->out_buf, &s->out_len, &s->out_off, &werr);
        }
        if (werr) {
            mark_udp_dead(ctx, s);
            return;
        }
        uint32_t next_ev = EPOLLIN | EPOLLRDHUP | ((s->out_off < s->out_len) ? EPOLLOUT : 0U);
        (void)epoll_mod_fd(ctx->epfd, s->ctrl_fd, next_ev, &s->ctrl_tag);
    }
    if (ev & EPOLLIN) {
        while (s->hs_len < sizeof(s->hs_buf)) {
            ssize_t n = recv(s->ctrl_fd, s->hs_buf + s->hs_len, sizeof(s->hs_buf) - s->hs_len, 0);
            if (n > 0) s->hs_len += (size_t)n;
            else if (n == 0) { mark_udp_dead(ctx, s); return; }
            else if (errno == EINTR) continue;
            else if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            else { mark_udp_dead(ctx, s); return; }
        }
        if (s->state == UDP_ST_GREET_WAIT && s->hs_len >= 2) {
            if (s->hs_buf[0] != 0x05 || s->hs_buf[1] != 0x00) {
                mark_udp_dead(ctx, s);
                return;
            }
            memmove(s->hs_buf, s->hs_buf + 2, s->hs_len - 2);
            s->hs_len -= 2;
            static const uint8_t assoc[10] = { 0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0 };
            memcpy(s->out_buf, assoc, sizeof(assoc));
            s->out_len = sizeof(assoc);
            s->out_off = 0;
            bool werr = false;
            pump_write(s->ctrl_fd, s->out_buf, &s->out_len, &s->out_off, &werr);
            if (werr) {
                mark_udp_dead(ctx, s);
                return;
            }
            uint32_t next_ev = EPOLLIN | EPOLLRDHUP | ((s->out_off < s->out_len) ? EPOLLOUT : 0U);
            (void)epoll_mod_fd(ctx->epfd, s->ctrl_fd, next_ev, &s->ctrl_tag);
            s->state = UDP_ST_ASSOC_WAIT;
        }
        if (s->state == UDP_ST_ASSOC_WAIT && s->hs_len >= 4) {
            size_t consumed = 0;
            struct sockaddr_storage relay_addr;
            int pr = parse_socks5_reply(s->hs_buf, s->hs_len, &consumed, &relay_addr);
            if (pr < 0) { mark_udp_dead(ctx, s); return; }
            if (pr > 0) {
                s->hs_len = 0;
                int fam = (relay_addr.ss_family == AF_INET6) ? AF_INET6 : AF_INET;
                int rfd = socket(fam, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
                if (rfd < 0) { mark_udp_dead(ctx, s); return; }
                uint32_t mark = TACHYON_FWMARK_BYPASS;
                (void)setsockopt(rfd, SOL_SOCKET, SO_MARK, &mark, sizeof(mark));
                socklen_t rlen = (fam == AF_INET6) ? sizeof(struct sockaddr_in6) : sizeof(struct sockaddr_in);
                if (connect(rfd, (struct sockaddr *)&relay_addr, rlen) != 0) {
                    close(rfd);
                    mark_udp_dead(ctx, s);
                    return;
                }
                s->relay_fd = rfd;
                if (epoll_add_fd(ctx->epfd, rfd, EPOLLIN, &s->relay_tag) != 0) {
                    mark_udp_dead(ctx, s);
                    return;
                }
                s->state = UDP_ST_READY;
                for (size_t i = 0; i < s->queue_cnt; i++) {
                    send_socks_udp(s, &s->queue[i].dst, s->queue[i].data, s->queue[i].len);
                    free(s->queue[i].data);
                    s->queue[i].data = NULL;
                }
                s->queue_cnt = 0;
            }
        }
    }
}

static void handle_udp_relay(struct bridge_ctx *ctx, struct udp_session *s, uint32_t ev) {
    if (s->dead) return;
    s->last_active = time(NULL);
    if (ev & EPOLLERR) {
        mark_udp_dead(ctx, s);
        return;
    }
    if (ev & EPOLLIN) {
        static uint8_t buf[65536];
        while (1) {
            ssize_t n = recv(s->relay_fd, buf, sizeof(buf), 0);
            if (n < 0) {
                if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                if (errno == EINTR) continue;
                break;
            }
            if (n < 10 || buf[2] != 0x00) continue;
            uint8_t atyp = buf[3];
            struct sockaddr_storage src;
            memset(&src, 0, sizeof(src));
            size_t hdr = 0;
            if (atyp == 0x01 && n >= 10) {
                struct sockaddr_in *s4 = (struct sockaddr_in *)&src;
                s4->sin_family = AF_INET;
                memcpy(&s4->sin_addr, buf + 4, 4);
                memcpy(&s4->sin_port, buf + 8, 2);
                hdr = 10;
            } else if (atyp == 0x04 && n >= 22) {
                struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&src;
                s6->sin6_family = AF_INET6;
                memcpy(&s6->sin6_addr, buf + 4, 16);
                memcpy(&s6->sin6_port, buf + 20, 2);
                hdr = 22;
            } else {
                continue;
            }

            /* Приводим family reply-сокета к client_addr (если клиент v4-mapped на v6) */
            struct sockaddr_storage send_src = src;
            if (s->client_addr.ss_family == AF_INET6 && src.ss_family == AF_INET) {
                const struct sockaddr_in *s4 = (const struct sockaddr_in *)&src;
                struct sockaddr_in6 s6;
                memset(&s6, 0, sizeof(s6));
                s6.sin6_family = AF_INET6;
                s6.sin6_port = s4->sin_port;
                s6.sin6_addr.s6_addr[10] = 0xff;
                s6.sin6_addr.s6_addr[11] = 0xff;
                memcpy(&s6.sin6_addr.s6_addr[12], &s4->sin_addr, 4);
                memcpy(&send_src, &s6, sizeof(s6));
            }
            int rsock = get_reply_socket(ctx, &send_src);
            if (rsock >= 0) {
                socklen_t clen = (s->client_addr.ss_family == AF_INET6)
                                     ? sizeof(struct sockaddr_in6)
                                     : sizeof(struct sockaddr_in);
                (void)sendto(rsock, buf + hdr, (size_t)n - hdr, MSG_NOSIGNAL,
                             (const struct sockaddr *)&s->client_addr, clen);
            }
        }
    }
}

static void sweep_idle(struct bridge_ctx *ctx) {
    time_t now = time(NULL);
    for (struct tcp_conn *c = ctx->tcp_head; c; c = c->next) {
        if (!c->dead && now - c->last_active > BRIDGE_TCP_IDLE_SEC) {
            mark_tcp_dead(ctx, c);
        }
    }
    for (struct udp_session *s = ctx->udp_head; s; s = s->next) {
        if (!s->dead && now - s->last_active > BRIDGE_UDP_IDLE_SEC) {
            mark_udp_dead(ctx, s);
        }
    }
    flush_dead_tcp(ctx);
    flush_dead_udp(ctx);
}

static void handle_reload(struct bridge_ctx *ctx) {
    struct rootd_config next;
    char err[256] = {0};
    if (rootd_load_config(ctx->config_path, &next, err, sizeof(err)) != 0) {
        fprintf(stderr, "reload config error: %s\n", err);
        return;
    }
    ctx->cfg = next;
    if (ctx->bpf_active) {
        if (rootd_bpf_sync_config(ctx->bpf_rt, &ctx->cfg, err, sizeof(err)) != 0) {
            fprintf(stderr, "reload bpf sync error: %s\n", err);
        }
    }
    if (!ctx->bpf_active || ctx->udp_tproxy_active || ctx->dns_nat_active) {
        bool need_tcp_tp = !ctx->bpf_active;
        if (rootd_iptables_apply(&ctx->cfg, need_tcp_tp, ctx->udp_tproxy_active,
                                 ctx->dns_nat_active, err, sizeof(err)) != 0) {
            fprintf(stderr, "reload iptables error: %s\n", err);
        }
    }
}

static void handle_stdin(struct bridge_ctx *ctx, uint32_t ev) {
    if (ev & EPOLLIN) {
        while (ctx->stdin_len + 1 < sizeof(ctx->stdin_buf)) {
            ssize_t n = read(STDIN_FILENO, ctx->stdin_buf + ctx->stdin_len,
                             sizeof(ctx->stdin_buf) - 1 - ctx->stdin_len);
            if (n > 0) {
                ctx->stdin_len += (size_t)n;
                ctx->stdin_buf[ctx->stdin_len] = '\0';
            } else if (n == 0) {
                ctx->running = false;
                return;
            } else if (errno == EINTR) {
                continue;
            } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
                break;
            } else {
                ctx->running = false;
                return;
            }
        }
        char *nl = NULL;
        while ((nl = strchr(ctx->stdin_buf, '\n')) != NULL) {
            *nl = '\0';
            if (strncmp(ctx->stdin_buf, "RELOAD", 6) == 0) {
                handle_reload(ctx);
            } else if (strncmp(ctx->stdin_buf, "STOP", 4) == 0) {
                ctx->running = false;
            }
            size_t tail = strlen(nl + 1);
            memmove(ctx->stdin_buf, nl + 1, tail + 1);
            ctx->stdin_len = tail;
        }
    }
    if (ev & (EPOLLHUP | EPOLLERR)) {
        ctx->running = false;
    }
}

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
    bool ready_bpf_link) {

    struct bridge_ctx *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return -1;

    ctx->epfd = epoll_create1(EPOLL_CLOEXEC);
    ctx->sfd = -1;
    ctx->listen_tcp4 = -1;
    ctx->listen_tcp6 = -1;
    ctx->listen_udp4 = -1;
    ctx->listen_udp6 = -1;
    ctx->cfg = *cfg_init;
    ctx->config_path = config_path;
    ctx->bpf_rt = bpf_rt;
    ctx->bpf_active = bpf_active;
    ctx->udp_tproxy_active = udp_tproxy_active;
    ctx->dns_nat_active = dns_nat_active;
    ctx->running = true;

    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGTERM);
    sigaddset(&mask, SIGINT);
    sigaddset(&mask, SIGHUP);
    sigprocmask(SIG_BLOCK, &mask, NULL);
    ctx->sfd = signalfd(-1, &mask, SFD_NONBLOCK | SFD_CLOEXEC);

    bool tcp_transparent = !bpf_active;
    ctx->listen_tcp4 = create_tcp_listener(false, cfg_init->bridge_tcp_port, tcp_transparent);
    if (ctx->listen_tcp4 < 0 || ctx->epfd < 0 || ctx->sfd < 0) {
        fprintf(stderr, "bridge tcp4 listen failed: %s\n", strerror(errno));
        if (ctx->listen_tcp4 >= 0) close(ctx->listen_tcp4);
        if (ctx->sfd >= 0) close(ctx->sfd);
        if (ctx->epfd >= 0) close(ctx->epfd);
        free(ctx);
        return -1;
    }

    if (cfg_init->ipv6) {
        ctx->listen_tcp6 = create_tcp_listener(true, cfg_init->bridge_tcp_port, tcp_transparent);
    }
    if (udp_tproxy_active) {
        ctx->listen_udp4 = create_udp_listener(false, cfg_init->bridge_udp_port);
        if (ctx->listen_udp4 < 0) {
            fprintf(stderr, "bridge udp4 listen failed: %s\n", strerror(errno));
            if (ctx->listen_tcp6 >= 0) close(ctx->listen_tcp6);
            close(ctx->listen_tcp4);
            close(ctx->sfd);
            close(ctx->epfd);
            free(ctx);
            return -1;
        }
        if (cfg_init->ipv6) {
            ctx->listen_udp6 = create_udp_listener(true, cfg_init->bridge_udp_port);
        }
    }

    ctx->tag_tcp4.kind = EP_LISTEN_TCP_V4;
    ctx->tag_tcp6.kind = EP_LISTEN_TCP_V6;
    ctx->tag_udp4.kind = EP_LISTEN_UDP_V4;
    ctx->tag_udp6.kind = EP_LISTEN_UDP_V6;
    ctx->tag_sig.kind = EP_SIGNALFD;
    ctx->tag_stdin.kind = EP_STDIN;

    (void)epoll_add_fd(ctx->epfd, ctx->listen_tcp4, EPOLLIN, &ctx->tag_tcp4);
    if (ctx->listen_tcp6 >= 0) (void)epoll_add_fd(ctx->epfd, ctx->listen_tcp6, EPOLLIN, &ctx->tag_tcp6);
    if (ctx->listen_udp4 >= 0) (void)epoll_add_fd(ctx->epfd, ctx->listen_udp4, EPOLLIN, &ctx->tag_udp4);
    if (ctx->listen_udp6 >= 0) (void)epoll_add_fd(ctx->epfd, ctx->listen_udp6, EPOLLIN, &ctx->tag_udp6);
    (void)epoll_add_fd(ctx->epfd, ctx->sfd, EPOLLIN, &ctx->tag_sig);
    (void)set_nonblock(STDIN_FILENO);
    (void)epoll_add_fd(ctx->epfd, STDIN_FILENO, EPOLLIN | EPOLLHUP, &ctx->tag_stdin);

    printf("{\"status\":\"ready\",\"mode\":\"%s\",\"udp\":\"%s\",\"dns\":%s,\"dns_backend\":\"%s\",\"bpf_link\":%s,\"pid\":%d}\n",
           ready_mode, ready_udp_mode, ready_dns ? "true" : "false",
           ready_dns_backend, ready_bpf_link ? "true" : "false", (int)getpid());
    fflush(stdout);

    struct epoll_event events[128];
    time_t last_sweep = time(NULL);
    while (ctx->running) {
        int n = epoll_wait(ctx->epfd, events, 128, 15000);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        for (int i = 0; i < n && ctx->running; i++) {
            struct ep_tag *tag = (struct ep_tag *)events[i].data.ptr;
            uint32_t ev = events[i].events;
            switch (tag->kind) {
                case EP_LISTEN_TCP_V4:
                    handle_tcp_accept(ctx, ctx->listen_tcp4, false);
                    break;
                case EP_LISTEN_TCP_V6:
                    handle_tcp_accept(ctx, ctx->listen_tcp6, true);
                    break;
                case EP_LISTEN_UDP_V4:
                    handle_udp_listen_read(ctx, ctx->listen_udp4, false);
                    break;
                case EP_LISTEN_UDP_V6:
                    handle_udp_listen_read(ctx, ctx->listen_udp6, true);
                    break;
                case EP_TCP_CLIENT:
                    handle_tcp_event(ctx, (struct tcp_conn *)tag->ptr, true, ev);
                    break;
                case EP_TCP_UPSTREAM:
                    handle_tcp_event(ctx, (struct tcp_conn *)tag->ptr, false, ev);
                    break;
                case EP_UDP_CTRL:
                    handle_udp_ctrl(ctx, (struct udp_session *)tag->ptr, ev);
                    break;
                case EP_UDP_RELAY:
                    handle_udp_relay(ctx, (struct udp_session *)tag->ptr, ev);
                    break;
                case EP_SIGNALFD: {
                    struct signalfd_siginfo si;
                    if (read(ctx->sfd, &si, sizeof(si)) > 0) {
                        ctx->running = false;
                    }
                    break;
                }
                case EP_STDIN:
                    handle_stdin(ctx, ev);
                    break;
            }
        }
        flush_dead_tcp(ctx);
        flush_dead_udp(ctx);
        time_t now = time(NULL);
        if (now - last_sweep >= 15) {
            sweep_idle(ctx);
            last_sweep = now;
        }
    }

    for (struct tcp_conn *c = ctx->tcp_head; c; c = c->next) {
        if (!c->dead) {
            if (c->client_fd >= 0) close(c->client_fd);
            if (c->up_fd >= 0) close(c->up_fd);
        }
    }
    while (ctx->tcp_head) {
        struct tcp_conn *next = ctx->tcp_head->next;
        free(ctx->tcp_head);
        ctx->tcp_head = next;
    }
    for (struct udp_session *s = ctx->udp_head; s; s = s->next) {
        if (!s->dead) {
            if (s->ctrl_fd >= 0) close(s->ctrl_fd);
            if (s->relay_fd >= 0) close(s->relay_fd);
            for (size_t i = 0; i < s->queue_cnt; i++) free(s->queue[i].data);
        }
    }
    while (ctx->udp_head) {
        struct udp_session *next = ctx->udp_head->next;
        free(ctx->udp_head);
        ctx->udp_head = next;
    }
    for (int i = 0; i < BRIDGE_REPLY_CACHE_SZ; i++) {
        if (ctx->reply_cache[i].used && ctx->reply_cache[i].fd >= 0) {
            close(ctx->reply_cache[i].fd);
        }
    }

    if (ctx->listen_tcp4 >= 0) close(ctx->listen_tcp4);
    if (ctx->listen_tcp6 >= 0) close(ctx->listen_tcp6);
    if (ctx->listen_udp4 >= 0) close(ctx->listen_udp4);
    if (ctx->listen_udp6 >= 0) close(ctx->listen_udp6);
    if (ctx->sfd >= 0) close(ctx->sfd);
    if (ctx->epfd >= 0) close(ctx->epfd);
    free(ctx);
    return 0;
}
