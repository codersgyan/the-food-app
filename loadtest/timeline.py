#!/usr/bin/env python3
"""timeline.py turns k6's raw results (k6 run --out csv=...csv.gz) into one
row for every few minutes and every kind of request: how many there were, how
many failed, and p50, p95 and p99 in milliseconds. It shows whether anything
crept up during a long run, which k6's summary for the whole run can't.

    python3 timeline.py k6-01-1x.csv.gz timeline.csv --minutes 10
"""

import argparse
import csv
import gzip
from collections import defaultdict


def percentile(sorted_values, p):
    if not sorted_values:
        return ''
    i = min(len(sorted_values) - 1, max(0, round(p / 100 * len(sorted_values) + 0.5) - 1))
    return f'{sorted_values[i]:.1f}'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('raw', help="k6's CSV output, gzipped")
    parser.add_argument('out')
    parser.add_argument('--minutes', type=int, default=10)
    args = parser.parse_args()
    width = args.minutes * 60

    times = defaultdict(list)  # (bucket, name) -> durations in ms
    failed = defaultdict(int)  # (bucket, name) -> failed requests
    start = None
    with gzip.open(args.raw, 'rt', newline='') as f:
        for row in csv.DictReader(f):
            metric = row['metric_name']
            if metric not in ('http_req_duration', 'http_req_failed'):
                continue
            t = int(float(row['timestamp']))
            start = t if start is None else min(start, t)
            key = (t, row.get('name') or 'other')
            if metric == 'http_req_duration':
                times[key].append(float(row['metric_value']))
            elif float(row['metric_value']) > 0:
                failed[key] += 1

    buckets = defaultdict(list)
    bucket_failed = defaultdict(int)
    for (t, name), values in times.items():
        b = (t - start) // width
        buckets[(b, name)].extend(values)
        buckets[(b, 'ALL')].extend(values)
    for (t, name), n in failed.items():
        b = (t - start) // width
        bucket_failed[(b, name)] += n
        bucket_failed[(b, 'ALL')] += n

    with open(args.out, 'w', newline='') as f:
        w = csv.writer(f)
        w.writerow(['minutes_from', 'minutes_to', 'request', 'count', 'failed', 'p50_ms', 'p95_ms', 'p99_ms', 'max_ms'])
        for (b, name) in sorted(buckets, key=lambda k: (k[0], k[1] != 'ALL', k[1])):
            v = sorted(buckets[(b, name)])
            w.writerow([b * args.minutes, (b + 1) * args.minutes, name, len(v), bucket_failed[(b, name)],
                        percentile(v, 50), percentile(v, 95), percentile(v, 99), f'{v[-1]:.1f}'])


if __name__ == '__main__':
    main()
