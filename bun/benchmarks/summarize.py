import csv, statistics, collections, os, sys


def summary(paths, out):
    groups = collections.defaultdict(list)
    for path in paths:
        for row in csv.DictReader(open(path + ".csv")):
            mode, n, m, b, r, N, dt, p, q, z, cpu, rss, lag, form = list(row.values())[:14]
            rate = 1e9 * int(N) / float(dt)
            groups[mode, n, m, b].append(
                [
                    rate,
                    int(n) * rate / 1e9,
                    *map(float, [p, q, z, cpu, rss, lag or "nan", form]),
                ]
            )
    with open(out + ".csv", "w") as f:
        print(
            "mode,bytes,streams,batch,ops_s,GB_s,p50_ns,p95_ns,p99_ns,cpu_pct,peak_KiB,lag_ns,formation_ns",
            file=f,
        )
        for k, v in groups.items():
            assert len(v) == 5, k
            print(
                *k, *[round(statistics.median(x), 5) for x in zip(*v)], sep=",", file=f
            )
    return groups


if __name__ == "__main__":
    os.chdir(sys.argv[1])
    summary(["measure", "tcp", "direct"], "summary")
    summary(["paired"], "paired-summary")
    summary(["workers"], "workers-summary")
    for source, keys, fields in [("queued", 2, 3), ("cost", 2, 3)]:
        with open(source + ".csv") as f, open(source + "-summary.csv", "w") as out:
            table = csv.reader(f)
            header = next(table)
            groups = collections.defaultdict(list)
            for row in table:
                groups[tuple(row[:keys])].append(list(map(float, row[fields:])))
            if source == "cost":
                print("case,bytes,first_ns,warm_median_ns", file=out)
                for k, v in groups.items():
                    print(
                        *k,
                        v[0][0],
                        statistics.median(x[0] for x in v[1:]),
                        sep=",",
                        file=out,
                    )
            else:
                print(*header[:keys], *header[fields:], sep=",", file=out)
                for k, v in groups.items():
                    print(*k, *map(statistics.median, zip(*v)), sep=",", file=out)
