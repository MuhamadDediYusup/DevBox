#!/usr/bin/env python3
"""Read-only CLI latency measurements; does not start, stop or install services."""
import argparse
import json
import math
import os
import platform
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--devbox', default='build/DevBox.app/Contents/MacOS/devboxctl')
parser.add_argument('--herd', default=shutil.which('herd'))
parser.add_argument('--baseline', help='optional older devboxctl binary for a before/after comparison')
parser.add_argument('--process', action='append', default=[], metavar='NAME=PID',
                    help='include a point-in-time RSS/CPU sample of a running process')
parser.add_argument('--runs', type=int, default=20)
parser.add_argument('--warmups', type=int, default=2)
parser.add_argument('--timeout', type=float, default=10)
args = parser.parse_args()
if args.runs < 1 or args.warmups < 0 or args.timeout <= 0:
    parser.error('runs must be positive, warmups nonnegative, and timeout positive')

def measure(label, command):
    times = []
    for i in range(args.warmups + args.runs):
        start = time.perf_counter_ns()
        try:
            result = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                                    timeout=args.timeout, check=False)
        except (OSError, subprocess.TimeoutExpired) as exc:
            return {'status': 'unavailable', 'reason': str(exc)}
        elapsed_ms = (time.perf_counter_ns() - start) / 1_000_000
        if result.returncode:
            detail = result.stderr.decode('utf-8', 'replace').strip()
            return {'status': 'unavailable', 'reason': f'exit {result.returncode}: {detail[:400]}'}
        if i >= args.warmups:
            times.append(elapsed_ms)
    ordered = sorted(times)
    return {'status': 'ok', 'samples': len(times), 'median_ms': round(statistics.median(times), 2),
            'p95_ms': round(ordered[math.ceil(.95 * len(ordered)) - 1], 2),
            'min_ms': round(ordered[0], 2), 'max_ms': round(ordered[-1], 2)}

result = {'platform': platform.platform(), 'architecture': platform.machine(),
          'note': 'CLI status commands only; workload and returned details differ. Not an application, HTTP, or database benchmark.',
          'warmups': args.warmups, 'measurements': {}}
result['measurements']['devbox_status'] = measure('devbox_status', [str(Path(args.devbox).resolve()), 'serve', 'status'])
if args.baseline:
    result['measurements']['devbox_baseline_status'] = measure('devbox_baseline_status', [str(Path(args.baseline).resolve()), 'serve', 'status'])
if args.herd:
    result['measurements']['herd_status'] = measure('herd_status', [args.herd, 'status'])
else:
    result['measurements']['herd_status'] = {'status': 'unavailable', 'reason': 'herd executable not found'}
result['measurements']['dbngin_status'] = {'status': 'unavailable', 'reason': 'no equivalent DBngin CLI configured'}
result['process_samples'] = {}
for spec in args.process:
    label, separator, pid = spec.partition('=')
    if not separator or not label or not pid.isdecimal() or int(pid) < 1:
        parser.error('--process must be NAME=PID with a positive numeric PID')
    try:
        sample = subprocess.run(['/bin/ps', '-p', pid, '-o', 'rss=', '-o', '%cpu='],
                                text=True, capture_output=True, timeout=args.timeout, check=True)
        rss, cpu = sample.stdout.split()
        result['process_samples'][label] = {'pid': int(pid), 'rss_kib': int(rss),
                                             'cpu_percent_snapshot': float(cpu)}
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        result['process_samples'][label] = {'status': 'unavailable', 'reason': str(exc)}
print(json.dumps(result, indent=2))
sys.exit(0 if result['measurements']['devbox_status']['status'] == 'ok' else 1)
