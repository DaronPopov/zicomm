import sys
import csv,statistics,collections
groups=collections.defaultdict(list)
for row in csv.DictReader(open(sys.argv[1] if len(sys.argv)>1 else 'raw.csv')):
    rt,work,size=list(row.values())[:3]
    n,elapsed,p50,p95,p99,cpu,rss,lag=[float(x or 'nan') for x in list(row.values())[3:]]
    groups[rt,work,size].append([1e9*n/elapsed,n*int(size)/elapsed,p50,p95,p99,cpu,rss,lag/1e6])
assert len(groups)==82
print('runtime,work,bytes,ops_s,GB_s,p50_ns,p95_ns,p99_ns,cpu_pct,peak_KiB,lag_ms')
for k,v in groups.items():
    assert len(v)==5
    print(*k,*[round(statistics.median(a),5) for a in zip(*v)],sep=',')
