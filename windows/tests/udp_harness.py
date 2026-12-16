"""Offline test harness for ModemBridge --udp. No phone, no usbmux, no admin.

Starts a fake Modem app (SOCKS5 server speaking the private 0x83 UDP-stream command)
and local echo/DNS/HTTP stubs, runs ModemBridge.exe in bridge mode with --direct
pointing at the fake app, and drives it like tun2socks does. Everything stays on
127.0.0.1; no Windows setting is touched.

    python -I udp_harness.py path\\to\\ModemBridge.exe
"""
import os
import socket
import struct
import subprocess
import sys
import threading
import time

HOST = "127.0.0.1"
results = []


def check(name, ok, detail=""):
    results.append((name, bool(ok), detail))
    print(("PASS " if ok else "FAIL ") + name + ((" - " + detail) if detail else ""), flush=True)


def free_port(kind=socket.SOCK_STREAM):
    s = socket.socket(socket.AF_INET, kind)
    s.bind((HOST, 0))
    p = s.getsockname()[1]
    s.close()
    return p


def recv_exact(s, n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise EOFError("closed")
        b += c
    return b


# ------------------------------------------------------------------ stubs

def udp_echo_server():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((HOST, 0))

    def run():
        while True:
            d, a = s.recvfrom(70000)
            s.sendto(b"ECHO:" + d, a)
    threading.Thread(target=run, daemon=True).start()
    return s.getsockname()[1]


def dns_answer(q):
    # NOERROR with one A record (127.0.0.1) for the asked name: enough for the self-tests.
    return (q[:2] + bytes([0x81, 0x80]) + q[4:6] + b"\x00\x01\x00\x00\x00\x00" + q[12:]
            + b"\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04" + socket.inet_aton(HOST))


def udp_dns_server():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((HOST, 0))

    def run():
        while True:
            d, a = s.recvfrom(4096)
            s.sendto(dns_answer(d), a)
    threading.Thread(target=run, daemon=True).start()
    return s.getsockname()[1]


def tcp_server(handler):
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((HOST, 0))
    srv.listen(64)

    def run():
        while True:
            c, _ = srv.accept()
            threading.Thread(target=handler, args=(c,), daemon=True).start()
    threading.Thread(target=run, daemon=True).start()
    return srv.getsockname()[1]


def tcp_echo(c):
    try:
        while True:
            d = c.recv(65536)
            if not d:
                break
            c.sendall(d)
    except OSError:
        pass
    c.close()


def tcp_dns(c):
    try:
        while True:
            l = struct.unpack(">H", recv_exact(c, 2))[0]
            q = recv_exact(c, l)
            a = dns_answer(q)
            c.sendall(struct.pack(">H", len(a)) + a)
    except (OSError, EOFError):
        pass
    c.close()


def tcp_http(c):
    try:
        c.recv(65536)
        c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
    except OSError:
        pass
    c.close()


# --------------------------------------------------------------- fake app

class FakeApp:
    """Speaks the phone side: SOCKS5 CONNECT, 0x83 UDP stream; anything else is echoed."""

    def __init__(self, udp_support, tcp_echo_port, tcp_dns_port, tcp_http_port, udp_dns_port):
        self.udp_support = udp_support
        self.tcp_echo_port = tcp_echo_port
        self.tcp_dns_port = tcp_dns_port
        self.tcp_http_port = tcp_http_port
        self.udp_dns_port = udp_dns_port
        self.udp_streams = 0
        self.port = tcp_server(self.handle)

    def handle(self, c):
        try:
            first = recv_exact(c, 1)
            if first != b"\x05":
                # HTTP proxy traffic: echo verbatim so the test can compare bytes.
                c.sendall(first)
                tcp_echo(c)
                return
            n = recv_exact(c, 1)[0]
            recv_exact(c, n)
            c.sendall(b"\x05\x00")
            head = recv_exact(c, 4)
            atyp = head[3]
            if atyp == 1:
                addr = socket.inet_ntoa(recv_exact(c, 4))
            elif atyp == 4:
                addr = socket.inet_ntop(socket.AF_INET6, recv_exact(c, 16))
            else:
                addr = recv_exact(c, recv_exact(c, 1)[0]).decode()
            port = struct.unpack(">H", recv_exact(c, 2))[0]
            cmd = head[1]
            if cmd == 1:
                target = {53: self.tcp_dns_port, 80: self.tcp_http_port}.get(port, self.tcp_echo_port)
                u = socket.create_connection((HOST, target))
                c.sendall(b"\x05\x00\x00\x01" + bytes(6))
                pipe(c, u)
            elif cmd == 0x83 and self.udp_support:
                c.sendall(b"\x05\x00\x00\x01" + bytes(6))
                self.udp_streams += 1
                self.udp_stream(c)
            else:
                c.sendall(b"\x05\x07\x00\x01" + bytes(6))
                c.close()
        except (OSError, EOFError):
            c.close()

    def udp_stream(self, c):
        socks = {}
        lock = threading.Lock()

        def reader(dest_hdr, u):
            try:
                while True:
                    d, _ = u.recvfrom(70000)
                    body = dest_hdr + d
                    with lock:
                        c.sendall(struct.pack(">H", len(body)) + body)
            except OSError:
                pass

        try:
            while True:
                l = struct.unpack(">H", recv_exact(c, 2))[0]
                body = recv_exact(c, l)
                atyp = body[0]
                if atyp == 1:
                    alen = 1 + 4 + 2
                    host = socket.inet_ntoa(body[1:5])
                elif atyp == 4:
                    alen = 1 + 16 + 2
                    host = "::1"
                else:
                    alen = 1 + 1 + body[1] + 2
                    host = body[2:2 + body[1]].decode()
                hdr = body[:alen]
                port = struct.unpack(">H", body[alen - 2:alen])[0]
                payload = body[alen:]
                # Everything is local in the harness: port 53 goes to the DNS stub,
                # anything else to the address given (resolved to 127.0.0.1).
                if port == 53:
                    real = (HOST, self.udp_dns_port)
                else:
                    real = (HOST if host in ("localhost", "1.1.1.1") else host, port)
                if hdr not in socks:
                    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                    u.bind((HOST, 0))
                    socks[hdr] = (u, real)
                    threading.Thread(target=reader, args=(hdr, u), daemon=True).start()
                u, real = socks[hdr]
                u.sendto(payload, real)
        except (OSError, EOFError):
            pass
        finally:
            for u, _ in socks.values():
                u.close()
            c.close()


def pipe(a, b):
    def one(x, y):
        try:
            while True:
                d = x.recv(65536)
                if not d:
                    break
                y.sendall(d)
            y.shutdown(socket.SHUT_WR)
        except OSError:
            pass
    t = threading.Thread(target=one, args=(b, a), daemon=True)
    t.start()
    one(a, b)
    t.join(5)
    a.close()
    b.close()


# ----------------------------------------------------------- tun2socks-like

def associate(bridge_port):
    """Does what tun2socks does: TCP control connection + UDP ASSOCIATE 0.0.0.0:0."""
    c = socket.create_connection((HOST, bridge_port), timeout=10)
    c.sendall(b"\x05\x01\x00")
    if recv_exact(c, 2) != b"\x05\x00":
        raise RuntimeError("greeting refused")
    c.sendall(b"\x05\x03\x00\x01" + bytes(6))
    rep = recv_exact(c, 10)
    return c, rep


def udp_header(atyp_addr_port):
    return b"\x00\x00\x00" + atyp_addr_port


def v4(host, port):
    return b"\x01" + socket.inet_aton(host) + struct.pack(">H", port)


def name(host, port):
    return b"\x03" + bytes([len(host)]) + host.encode() + struct.pack(">H", port)


def start_bridge(exe, phone_port, local_port, udp=True, extra=()):
    args = [exe, "--mode", "bridge", "--no-elevate", "--direct", "%s:%d" % (HOST, phone_port),
            "--port", str(local_port)] + (["--udp"] if udp else []) + list(extra)
    p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
    lines = []
    threading.Thread(target=lambda: [lines.append(l.rstrip()) for l in p.stdout], daemon=True).start()
    deadline = time.time() + 15
    while time.time() < deadline:
        if any("Phone proxy available" in l for l in lines):
            return p, lines
        if p.poll() is not None:
            break
        time.sleep(0.1)
    raise RuntimeError("bridge did not start:\n" + "\n".join(lines))


def main(exe):
    echo_udp = udp_echo_server()
    dns_udp = udp_dns_server()
    t_echo = tcp_server(tcp_echo)
    t_dns = tcp_server(tcp_dns)
    t_http = tcp_server(tcp_http)
    app = FakeApp(True, t_echo, t_dns, t_http, dns_udp)
    old_app = FakeApp(False, t_echo, t_dns, t_http, dns_udp)

    # ---------------- new bridge (--udp) + new app
    port = free_port()
    p, lines = start_bridge(exe, app.port, port, True, ["--udp-idle", "60"])
    try:
        c, rep = associate(port)
        check("ASSOCIATE accepted", rep[1] == 0, rep.hex())
        bnd = (socket.inet_ntoa(rep[4:8]), struct.unpack(">H", rep[8:10])[0])
        check("BND is 127.0.0.1:<port>", bnd[0] == HOST and bnd[1] > 0, str(bnd))
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        u.bind((HOST, 0))
        u.settimeout(5)

        ok_sizes = []
        for size in (1, 100, 1400, 8000, 60000):
            payload = os.urandom(size)
            u.sendto(udp_header(v4(HOST, echo_udp)) + payload, bnd)
            d, _ = u.recvfrom(70000)
            hdr = udp_header(v4(HOST, echo_udp))
            if d.startswith(hdr) and d[len(hdr):] == b"ECHO:" + payload:
                ok_sizes.append(size)
        check("UDP round trip, IPv4 destination, sizes 1..60000", len(ok_sizes) == 5, str(ok_sizes))

        u.sendto(udp_header(name("localhost", echo_udp)) + b"by-name", bnd)
        d, _ = u.recvfrom(70000)
        check("UDP round trip, domain destination, reply labelled with the same name",
              d == udp_header(name("localhost", echo_udp)) + b"ECHO:by-name", d[:40].hex())

        echo2 = udp_echo_server()
        u.sendto(udp_header(v4(HOST, echo2)) + b"two", bnd)
        d, _ = u.recvfrom(70000)
        check("Second destination in the same association", d == udp_header(v4(HOST, echo2)) + b"ECHO:two")

        q = b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01"
        u.sendto(udp_header(v4("1.1.1.1", 53)) + q, bnd)
        d, _ = u.recvfrom(70000)
        check("UDP DNS query answered", d[len(udp_header(v4("1.1.1.1", 53))):][:2] == b"\x12\x34")

        u.sendto(b"\x00\x00\x01" + v4(HOST, echo_udp)[0:] + b"frag", bnd)
        try:
            u.recvfrom(70000)
            check("Fragmented SOCKS datagram dropped", False)
        except socket.timeout:
            check("Fragmented SOCKS datagram dropped", True)

        u2 = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        u2.bind((HOST, 0))
        u2.settimeout(2)
        u2.sendto(udp_header(v4(HOST, echo_udp)) + b"intruder", bnd)
        try:
            u2.recvfrom(70000)
            check("Datagrams from a second local port ignored", False)
        except socket.timeout:
            check("Datagrams from a second local port ignored", True)

        # TCP paths still work with --udp on
        t = socket.create_connection((HOST, port), timeout=5)
        t.sendall(b"\x05\x01\x00")
        recv_exact(t, 2)
        t.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(HOST) + struct.pack(">H", 4444))
        r = recv_exact(t, 10)
        t.sendall(b"hello-tcp")
        check("SOCKS CONNECT still works with --udp", r[1] == 0 and recv_exact(t, 9) == b"hello-tcp")
        t.close()

        h = socket.create_connection((HOST, port), timeout=5)
        req = b"GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n"
        h.sendall(req)
        check("HTTP proxy bytes pass through verbatim with --udp", recv_exact(h, len(req)) == req)
        h.close()

        # Closing the control connection ends the association
        c.close()
        time.sleep(1.5)
        u.sendto(udp_header(v4(HOST, echo_udp)) + b"after-close", bnd)
        try:
            u.recvfrom(70000)
            check("Association ends when tun2socks closes the control connection", False)
        except (socket.timeout, ConnectionResetError):
            check("Association ends when tun2socks closes the control connection", True)

        # Many concurrent associations
        many = []
        okc = 0
        for i in range(40):
            ci, ri = associate(port)
            bi = (HOST, struct.unpack(">H", ri[8:10])[0])
            ui = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            ui.bind((HOST, 0))
            ui.settimeout(5)
            ui.sendto(udp_header(v4(HOST, echo_udp)) + b"m%d" % i, bi)
            many.append((ci, ui, i))
        for ci, ui, i in many:
            try:
                d, _ = ui.recvfrom(70000)
                if d.endswith(b"ECHO:m%d" % i):
                    okc += 1
            except socket.timeout:
                pass
            ci.close()
            ui.close()
        check("40 concurrent associations", okc == 40, "%d/40" % okc)
    finally:
        p.terminate()
        p.wait(5)

    # ---------------- idle timeout, on its own bridge (--udp-idle 5)
    port = free_port()
    p, lines = start_bridge(exe, app.port, port, True, ["--udp-idle", "5"])
    try:
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        u.bind((HOST, 0))
        u.settimeout(5)
        c3, rep3 = associate(port)
        bnd3 = (HOST, struct.unpack(">H", rep3[8:10])[0])
        u.sendto(udp_header(v4(HOST, echo_udp)) + b"x", bnd3)
        first = u.recvfrom(70000)[0].endswith(b"ECHO:x")
        time.sleep(12)
        try:
            u.sendto(udp_header(v4(HOST, echo_udp)) + b"late", bnd3)
            u.recvfrom(70000)
            closed = False
        except (socket.timeout, ConnectionResetError):
            closed = True
        check("Idle association closes after --udp-idle", first and closed)
        c3.close()
        u.close()
    finally:
        p.terminate()
        p.wait(5)

    # ---------------- new bridge (--udp) + OLD app: clean fallback
    port = free_port()
    p, lines = start_bridge(exe, old_app.port, port, True)
    try:
        c, rep = associate(port)
        check("Old app: ASSOCIATE refused with 07 (same as today)", rep[1] == 7, rep.hex())
        c.close()
        t = socket.create_connection((HOST, port), timeout=5)
        t.sendall(b"\x05\x01\x00")
        recv_exact(t, 2)
        t.sendall(b"\x05\x01\x00\x01" + socket.inet_aton(HOST) + struct.pack(">H", 4444))
        r = recv_exact(t, 10)
        t.sendall(b"x")
        check("Old app: CONNECT works", r[1] == 0 and recv_exact(t, 1) == b"x")
        t.close()
        time.sleep(0.5)
        check("Old app: bridge logs a clear 'app too old' message",
              any("does not support UDP yet" in l for l in lines))
    finally:
        p.terminate()
        p.wait(5)

    # ---------------- bridge WITHOUT --udp: byte-for-byte old behaviour
    port = free_port()
    before = app.udp_streams
    p, lines = start_bridge(exe, app.port, port, False)
    try:
        c, rep = associate(port)
        check("Without --udp: ASSOCIATE goes to the phone unchanged (fake app answers 07 for cmd 03)",
              rep[1] == 7 and app.udp_streams == before, rep.hex())
        c.close()
        h = socket.create_connection((HOST, port), timeout=5)
        req = b"GET http://example.com/ HTTP/1.1\r\n\r\n"
        h.sendall(req)
        check("Without --udp: HTTP bytes pass through", recv_exact(h, len(req)) == req)
        h.close()
    finally:
        p.terminate()
        p.wait(5)

    # ---------------- self-test with --udp, new app and old app
    for label, a, expect in (("new app", app, "UDP check passed"), ("old app", old_app, "does not support UDP yet")):
        r = subprocess.run([exe, "--self-test", "--udp", "--direct", "%s:%d" % (HOST, a.port)],
                           capture_output=True, text=True, timeout=60)
        out = r.stdout + r.stderr
        check("--self-test --udp with %s" % label, r.returncode == 0 and expect in out,
              "rc=%d %s" % (r.returncode, [l for l in out.splitlines() if "UDP" in l][:2]))

    failed = [n for n, ok, _ in results if not ok]
    print("\n%d passed, %d failed" % (len(results) - len(failed), len(failed)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
