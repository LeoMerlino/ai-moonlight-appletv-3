#!/usr/bin/env python3
"""Host side of the Moonlight ATV3 test relay.

Listens on TCP 57998-58000 (exposed on the TV via ssh -R) and bridges each
connection's length-prefixed datagrams to/from Sunshine's UDP ports
47998-48000 on localhost.
"""
import select
import socket
import struct
import sys
import threading
import time

PAIRS = [(57998, 47998), (57999, 47999), (58000, 48000)]


def log(msg):
    print(f"{time.strftime('%H:%M:%S')} {msg}", flush=True)


def tcp_send_frame(conn, payload):
    conn.sendall(struct.pack("!H", len(payload)) + payload)


def recv_into(conn, buf):
    data = conn.recv(65536)
    if not data:
        return False
    buf.extend(data)
    return True


def parse_frames(buf):
    frames = []
    off = 0
    while len(buf) - off >= 2:
        n = (buf[off] << 8) | buf[off + 1]
        if len(buf) - off < n + 2:
            break
        frames.append(bytes(buf[off + 2:off + 2 + n]))
        off += n + 2
    if off:
        del buf[:off]
    return frames


def handle_conn(conn, target_port, peer):
    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp.bind(("127.0.0.1", 0))
    udp.setblocking(False)
    target = ("127.0.0.1", target_port)
    conn.setblocking(False)
    try:
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass
    buf = bytearray()
    to_udp = 0
    to_tv = 0
    txbuf = bytearray()
    last_log = time.monotonic()
    log(f"bridge {target_port}: connection from {peer[0]}:{peer[1]} udp={udp.getsockname()[1]}")
    try:
        while True:
            rlist = [conn, udp]
            wlist = [conn] if txbuf else []
            r, w, _ = select.select(rlist, wlist, [], 1.0)
            if conn in r:
                try:
                    if not recv_into(conn, buf):
                        break
                except (ConnectionResetError, OSError):
                    break
                for payload in parse_frames(buf):
                    try:
                        udp.sendto(payload, target)
                        to_udp += 1
                    except OSError:
                        pass
            if udp in r:
                while True:
                    try:
                        payload, _ = udp.recvfrom(65535)
                    except BlockingIOError:
                        break
                    except OSError:
                        break
                    txbuf.extend(struct.pack("!H", len(payload)))
                    txbuf.extend(payload)
                    to_tv += 1
            if conn in w and txbuf:
                try:
                    sent = conn.send(txbuf)
                    del txbuf[:sent]
                except BlockingIOError:
                    pass
                except OSError:
                    break
            now = time.monotonic()
            if now - last_log >= 10:
                last_log = now
                log(f"bridge {target_port}: tv->host={to_udp} host->tv={to_tv} backlog={len(txbuf)}")
    finally:
        try:
            conn.close()
        except OSError:
            pass
        udp.close()
        log(f"bridge {target_port}: closed tv->host={to_udp} host->tv={to_tv}")


def listen_loop(listen_port, target_port):
    ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("127.0.0.1", listen_port))
    ls.listen(4)
    log(f"listening tcp 127.0.0.1:{listen_port} -> udp 127.0.0.1:{target_port}")
    while True:
        conn, peer = ls.accept()
        threading.Thread(target=handle_conn, args=(conn, target_port, peer), daemon=True).start()


def main():
    threads = []
    for listen_port, target_port in PAIRS:
        t = threading.Thread(target=listen_loop, args=(listen_port, target_port), daemon=True)
        t.start()
        threads.append(t)
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
