import re, socket, subprocess as sp, time, zicomm
from contextlib import contextmanager

host = "127.0.0.1"


def schedule(n):
    seed = 12345
    for r, size in enumerate([0, 1, 64, 256, 1024, 4096, 16384, 65536]):
        ids = list(range(1, n + 1))
        for i in range(n - 1, 0, -1):
            seed = (seed * 1664525 + 1013904223) & 0xFFFFFFFF
            j = seed % (i + 1)
            ids[i], ids[j] = ids[j], ids[i]
        for k in ids:
            yield k, bytes((k * 31 + r + i) & 255 for i in range(size))


@contextmanager
def peer(mode, port, n, fail=False, slow=False):
    p = sp.Popen(
        ["bun", "examples/tcp.ts", mode, str(port), str(n), "frag"],
        stdout=sp.PIPE,
        stderr=sp.STDOUT,
        text=True,
    )
    try:
        if mode == "server":
            assert p.stdout.readline().strip() == "ready"
        yield
        out = p.communicate(timeout=22)[0]
        assert p.returncode == (1 if fail else 0), out
        if fail:
            assert "native status 7" in out, out
            print("native status 7 at truncated EOF")
        else:
            if mode == "client":
                short, drains = map(int, re.findall(r"(?:short|drains): (\d+)", out))
                assert drains >= short
                if slow:
                    assert short > 0, "backpressure unobserved"
            print(mode, n, out.strip().replace("\n", " "))
    finally:
        if p.poll() is None:
            p.kill()
            p.wait()


for n in [1, 8, 32, 128]:
    with socket.socket() as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind((host, 0))
        port = listener.getsockname()[1]
        listener.listen()
        listener.settimeout(5)
        with peer("client", port, n, slow=n == 128):
            raw, _ = listener.accept()
            raw.settimeout(5)
            with zicomm.adopt_socket(raw, capacity=n) as conn:
                streams = [conn.open_stream() for _ in range(n)]
                time.sleep(0.12)
                for expected in schedule(n):
                    assert conn.recv() == expected
    with socket.socket() as listener:
        listener.bind((host, 0))
        listener.listen()
        listener.settimeout(5)
        with peer("client", listener.getsockname()[1], n):
            with listener.accept()[0] as raw:
                fd = raw.fileno()
                sp.run(
                    ["../zig-out/bun-receiver", str(fd), str(n)],
                    pass_fds=[fd],
                    check=True,
                    timeout=10,
                )
                print("C accepted", n)
    with peer("server", port, n):
        with zicomm.connect(host, port, capacity=n, timeout=5) as conn:
            streams = [conn.open_stream() for _ in range(n)]
            for k, b in schedule(n):
                streams[k - 1].send(b)
            assert conn.recv() is None
    with peer("server", port, n), peer("client", port, n):
        pass
with peer("server", port, 1, True):
    with socket.create_connection((host, port)) as s:
        s.sendall(b"ZCO")
print("truncated disconnect rejected")
