import sys, time, resource, zicomm

mode, size, count = sys.argv[1:]
n, N = int(size), int(count)
p = bytes(n)
s = zicomm.Session(1)
s.start_frames()
k = s.open_stream()
now = time.perf_counter_ns
for sample in range(-1, 5):
    times = [0] * N
    cpu = time.process_time_ns()
    start = now()
    for j in range(N):
        t = now()
        if mode == "codec":
            f = zicomm.decode(zicomm.encode(stream_id=1, sequence=j, payload=p))
            assert f["sequence"] == j and len(f["payload"]) == n
        else:
            k.prepare(p)
            wire = s.commit_prepared()
            used, id, length = s.feed(wire, 0)
            s.finish_send(True)
            assert len(s.accept_pending(length)) == n and id == 1
            s.settle_receive()
        times[j] = now() - t
    elapsed = now() - start
    pct = (time.process_time_ns() - cpu) * 100 / elapsed
    times.sort()
    if sample >= 0:
        print(
            "Python",
            mode,
            n,
            N,
            elapsed,
            times[N // 2],
            times[N * 95 // 100],
            times[N * 99 // 100],
            pct,
            resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
            "",
            sep=",",
        )
s.close()
