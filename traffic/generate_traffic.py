#!/usr/bin/env python3
"""Synthetic traffic for the Orders API behind the ALB. Standard library only.

    python3 traffic/generate_traffic.py --url http://<alb-dns> --rps 10 --duration 600

Mix: 55% list orders, 30% create order, 10% fetch an order, 5% bad SKU (expected 404).
"""

import argparse
import json
import random
import threading
import time
import urllib.error
import urllib.request
from collections import Counter
from concurrent.futures import ThreadPoolExecutor

SKUS = ["SKU-1001", "SKU-1002", "SKU-1003", "SKU-1004", "SKU-1005"]

stats = Counter()
order_ids: list[str] = []
lock = threading.Lock()


def call(method: str, url: str, body: dict | None = None) -> tuple[int, dict | list | None]:
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, json.loads(resp.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, None
    except Exception:
        return 0, None  # connection error / timeout


def one_request(base: str) -> None:
    r = random.random()
    if r < 0.55:
        name, (status, _) = "GET /orders", call("GET", f"{base}/orders?limit=10")
    elif r < 0.85:
        name = "POST /orders"
        status, body = call("POST", f"{base}/orders", {"sku": random.choice(SKUS), "quantity": random.randint(1, 5)})
        if status == 201 and isinstance(body, dict):
            with lock:
                order_ids.append(body["id"])
                del order_ids[:-500]
    elif r < 0.95:
        with lock:
            oid = random.choice(order_ids) if order_ids else "missing"
        name, (status, _) = "GET /orders/{id}", call("GET", f"{base}/orders/{oid}")
    else:
        name, (status, _) = "POST /orders (bad sku)", call("POST", f"{base}/orders", {"sku": "SKU-NOPE", "quantity": 1})
    with lock:
        stats[(name, status)] += 1


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--url", required=True, help="Base URL, e.g. http://orders-alb-123.us-east-1.elb.amazonaws.com")
    p.add_argument("--rps", type=float, default=5, help="requests per second")
    p.add_argument("--duration", type=int, default=300, help="seconds; 0 = run forever")
    args = p.parse_args()
    base = args.url.rstrip("/")

    print(f"Sending ~{args.rps} req/s to {base} " + (f"for {args.duration}s" if args.duration else "until Ctrl+C"))
    start = last_report = time.time()
    interval = 1.0 / args.rps
    with ThreadPoolExecutor(max_workers=max(4, int(args.rps * 2))) as pool:
        try:
            while not args.duration or time.time() - start < args.duration:
                pool.submit(one_request, base)
                time.sleep(interval)
                if time.time() - last_report >= 10:
                    last_report = time.time()
                    with lock:
                        snapshot = dict(stats)
                    summary = "  ".join(f"{n} [{s}]: {c}" for (n, s), c in sorted(snapshot.items()))
                    print(f"[{int(time.time() - start):>5}s] {summary}")
        except KeyboardInterrupt:
            print("\nstopping...")
    print("Final:", {f"{n} [{s}]": c for (n, s), c in sorted(stats.items())})


if __name__ == "__main__":
    main()
