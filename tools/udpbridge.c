// udpbridge.c -- tiny UDP-over-TCP bridge for Moonlight testing on ATV3.
//
// Binds the three GameStream server UDP ports on 127.0.0.1 and tunnels each
// peer's datagrams over a length-prefixed TCP stream to the host-side
// ml_udp_bridge.py (which forwards to Sunshine's UDP sockets). Replies are
// sent back from the same local UDP port, preserving what the Moonlight
// client expects.

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define NS 3
#define TXBUF_SIZE (512 * 1024)
#define RXBUF_SIZE (256 * 1024)

typedef struct {
    unsigned short udp_port;
    unsigned short tcp_port;
    int udp_fd;
    int tcp_fd;
    struct sockaddr_in client;
    socklen_t client_len;
    int have_client;
    unsigned char *tx;
    size_t tx_head;
    size_t tx_tail;
    unsigned char *rx;
    size_t rx_len;
    time_t last_retry;
    unsigned long udp_in_pkts;
    unsigned long udp_out_pkts;
    unsigned long tcp_drops;
    unsigned long reconnects;
} BridgeStream;

static volatile sig_atomic_t gRunning = 1;

static void on_signal(int sig) {
    (void)sig;
    gRunning = 0;
}

static long long now_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (long long)tv.tv_sec * 1000LL + tv.tv_usec / 1000LL;
}

static void close_tcp(BridgeStream *s) {
    if (s->tcp_fd >= 0) {
        close(s->tcp_fd);
        s->tcp_fd = -1;
    }
    s->tx_head = s->tx_tail = 0;
    s->rx_len = 0;
}

static int connect_tcp(BridgeStream *s) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(s->tcp_port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    s->tcp_fd = fd;
    s->tx_head = s->tx_tail = 0;
    s->rx_len = 0;
    s->last_retry = time(NULL);
    return 0;
}

static void enqueue_frame(BridgeStream *s, const unsigned char *data, size_t len) {
    if (len > 65535) return;
    size_t need = len + 2;
    if (s->tx_head > 0 && (TXBUF_SIZE - s->tx_tail) < need) {
        size_t pending = s->tx_tail - s->tx_head;
        memmove(s->tx, s->tx + s->tx_head, pending);
        s->tx_head = 0;
        s->tx_tail = pending;
    }
    if (TXBUF_SIZE - s->tx_tail < need) {
        s->tcp_drops++;
        return;
    }
    s->tx[s->tx_tail++] = (unsigned char)((len >> 8) & 0xff);
    s->tx[s->tx_tail++] = (unsigned char)(len & 0xff);
    memcpy(s->tx + s->tx_tail, data, len);
    s->tx_tail += len;
}

static void handle_tcp_read(BridgeStream *s) {
    for (;;) {
        if (s->rx_len >= RXBUF_SIZE) {
            // A peer that cannot speak the framing protocol; reset.
            close_tcp(s);
            return;
        }
        ssize_t n = recv(s->tcp_fd, s->rx + s->rx_len, RXBUF_SIZE - s->rx_len, 0);
        if (n > 0) {
            s->rx_len += (size_t)n;
            // Parse as many complete frames as possible.
            size_t off = 0;
            while (s->rx_len - off >= 2) {
                size_t len = ((size_t)s->rx[off] << 8) | s->rx[off + 1];
                if (s->rx_len - off < len + 2) break;
                if (s->have_client && len > 0) {
                    ssize_t sent = sendto(s->udp_fd, s->rx + off + 2, len, 0,
                                          (struct sockaddr *)&s->client, s->client_len);
                    if (sent > 0) s->udp_out_pkts++;
                }
                off += len + 2;
            }
            if (off > 0) {
                memmove(s->rx, s->rx + off, s->rx_len - off);
                s->rx_len -= off;
            }
            if (n == 0) break;
            // Continue reading until EAGAIN.
            continue;
        } else if (n == 0) {
            close_tcp(s);
            return;
        } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK) return;
            if (errno == EINTR) continue;
            close_tcp(s);
            return;
        }
    }
}

static void handle_tcp_write(BridgeStream *s) {
    while (s->tx_head < s->tx_tail) {
        ssize_t n = send(s->tcp_fd, s->tx + s->tx_head, s->tx_tail - s->tx_head, 0);
        if (n > 0) {
            s->tx_head += (size_t)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            close_tcp(s);
            return;
        }
    }
    s->tx_head = s->tx_tail = 0;
}

static void handle_udp_read(BridgeStream *s, unsigned char *tmp, size_t tmpsz) {
    struct sockaddr_in from;
    socklen_t fromlen = sizeof(from);
    ssize_t n = recvfrom(s->udp_fd, tmp, tmpsz, 0, (struct sockaddr *)&from, &fromlen);
    if (n <= 0) return;
    s->client = from;
    s->client_len = fromlen;
    s->have_client = 1;
    s->udp_in_pkts++;
    if (s->tcp_fd < 0) {
        // Drop until the tunnel is back (client will retry pings).
        s->tcp_drops++;
        return;
    }
    enqueue_frame(s, tmp, (size_t)n);
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    (void)argc; (void)argv;

    static const unsigned short udp_ports[NS] = { 47998, 47999, 48000 };
    static const unsigned short tcp_ports[NS] = { 57998, 57999, 58000 };
    BridgeStream streams[NS];
    memset(streams, 0, sizeof(streams));

    for (int i = 0; i < NS; i++) {
        BridgeStream *s = &streams[i];
        s->udp_port = udp_ports[i];
        s->tcp_port = tcp_ports[i];
        s->tcp_fd = -1;
        s->tx = (unsigned char *)malloc(TXBUF_SIZE);
        s->rx = (unsigned char *)malloc(RXBUF_SIZE);
        if (!s->tx || !s->rx) return 1;

        s->udp_fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (s->udp_fd < 0) {
            perror("socket udp");
            return 1;
        }
        int one = 1;
        setsockopt(s->udp_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        int rcv = 512 * 1024, snd = 512 * 1024;
        setsockopt(s->udp_fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));
        setsockopt(s->udp_fd, SOL_SOCKET, SO_SNDBUF, &snd, sizeof(snd));

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_port = htons(s->udp_port);
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (bind(s->udp_fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            perror("bind udp");
            return 1;
        }
        int fl = fcntl(s->udp_fd, F_GETFL, 0);
        if (fl >= 0) fcntl(s->udp_fd, F_SETFL, fl | O_NONBLOCK);
    }

    unsigned char *tmp = (unsigned char *)malloc(65536);
    if (!tmp) return 1;
    long long last_report = now_ms();

    while (gRunning) {
        time_t now = time(NULL);
        for (int i = 0; i < NS; i++) {
            BridgeStream *s = &streams[i];
            if (s->tcp_fd < 0 && now != s->last_retry) {
                s->last_retry = now;
                if (connect_tcp(s) == 0) s->reconnects++;
            }
        }

        fd_set rfds, wfds;
        FD_ZERO(&rfds);
        FD_ZERO(&wfds);
        int maxfd = -1;
        for (int i = 0; i < NS; i++) {
            BridgeStream *s = &streams[i];
            if (s->udp_fd >= 0) {
                FD_SET(s->udp_fd, &rfds);
                if (s->udp_fd > maxfd) maxfd = s->udp_fd;
            }
            if (s->tcp_fd >= 0) {
                FD_SET(s->tcp_fd, &rfds);
                if (s->tx_head < s->tx_tail) FD_SET(s->tcp_fd, &wfds);
                if (s->tcp_fd > maxfd) maxfd = s->tcp_fd;
            }
        }
        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 200000;
        int rc = select(maxfd + 1, &rfds, &wfds, NULL, &tv);
        if (rc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (rc > 0) {
            for (int i = 0; i < NS; i++) {
                BridgeStream *s = &streams[i];
                if (s->udp_fd >= 0 && FD_ISSET(s->udp_fd, &rfds)) {
                    handle_udp_read(s, tmp, 65536);
                }
                if (s->tcp_fd >= 0) {
                    if (FD_ISSET(s->tcp_fd, &wfds)) handle_tcp_write(s);
                    if (s->tcp_fd >= 0 && FD_ISSET(s->tcp_fd, &rfds)) handle_tcp_read(s);
                }
            }
        }

        long long t = now_ms();
        if (t - last_report >= 10000) {
            last_report = t;
            for (int i = 0; i < NS; i++) {
                BridgeStream *s = &streams[i];
                fprintf(stderr, "udpbridge %u: in=%lu out=%lu drops=%lu reconnects=%lu tcp=%d\n",
                        s->udp_port, s->udp_in_pkts, s->udp_out_pkts, s->tcp_drops,
                        s->reconnects, s->tcp_fd);
            }
            fflush(stderr);
        }
    }

    for (int i = 0; i < NS; i++) {
        close_tcp(&streams[i]);
        if (streams[i].udp_fd >= 0) close(streams[i].udp_fd);
        free(streams[i].tx);
        free(streams[i].rx);
    }
    free(tmp);
    return 0;
}
