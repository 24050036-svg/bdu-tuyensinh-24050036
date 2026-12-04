"""
Công cụ tạo tải HTTP đa luồng để kiểm thử Load Balancing & Auto Scaling (Câu 3b.3)
Hệ thống Web Tuyển sinh BDU - SV: Nguyễn Trương Anh Khoa (24050036)

Cách chạy:
    python load_test.py <ten-mien-hoac-dns-alb>
    python load_test.py bdu-alb-xxxx.ap-southeast-1.elb.amazonaws.com --threads 150 --minutes 10

Nhấn Ctrl+C để dừng sớm. Chỉ sử dụng trên hệ thống lab AWS của chính bạn.
"""
import argparse
import http.client
import itertools
import threading
import time
from collections import Counter
from urllib.parse import urlparse


def parse_args():
    p = argparse.ArgumentParser(description="Tạo tải HTTP để kiểm thử Auto Scaling cho Web Tuyển sinh BDU")
    p.add_argument("domain", nargs="?", help="Tên miền Route 53 hoặc DNS của Internet-facing ALB")
    p.add_argument("--threads", type=int, default=120, help="Số luồng gửi song song (mặc định 120)")
    p.add_argument("--minutes", type=float, default=12, help="Thời gian chạy tính bằng phút (mặc định 12)")
    p.add_argument(
        "--paths",
        default="/,/api/applications,/api/stats,/api/health",
        help="Các đường dẫn gọi luân phiên, phân tách bằng dấu phẩy",
    )
    p.add_argument("--timeout", type=float, default=15, help="Timeout mỗi request (giây)")
    return p.parse_args()


class Stats:
    def __init__(self):
        self.lock = threading.Lock()
        self.codes = Counter()
        self.errors = Counter()
        self.fe_hosts = Counter()
        self.be_hosts = Counter()
        self.count = 0
        self.latency_sum = 0.0

    def ok(self, code, latency, fe_host, be_host):
        with self.lock:
            self.codes[code] += 1
            if fe_host:
                self.fe_hosts[fe_host] += 1
            if be_host:
                self.be_hosts[be_host] += 1
            self.count += 1
            self.latency_sum += latency

    def fail(self, name):
        with self.lock:
            self.errors[name] += 1
            self.count += 1

    def snapshot_and_reset(self):
        with self.lock:
            snap = (
                self.count,
                self.latency_sum,
                dict(self.codes),
                dict(self.errors),
                dict(self.fe_hosts),
                dict(self.be_hosts),
            )
            self.count, self.latency_sum = 0, 0.0
            self.codes.clear()
            self.errors.clear()
            self.fe_hosts.clear()
            self.be_hosts.clear()
        return snap


def worker(scheme, host, port, paths, timeout, stop, stats):
    conn_cls = http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
    conn = None
    for path in itertools.cycle(paths):
        if stop.is_set():
            break
        try:
            if conn is None:
                conn = conn_cls(host, port, timeout=timeout)
            start = time.perf_counter()
            conn.request("GET", path, headers={"User-Agent": "bdu-admissions-loadtest/1.0"})
            resp = conn.getresponse()
            resp.read()
            fe_host = resp.getheader("X-Frontend-Host")
            be_host = resp.getheader("X-Backend-Host")
            stats.ok(resp.status, time.perf_counter() - start, fe_host, be_host)
            if resp.getheader("Connection", "").lower() == "close":
                conn.close()
                conn = None
        except Exception as exc:  # noqa: BLE001
            stats.fail(type(exc).__name__)
            if conn is not None:
                conn.close()
            conn = None
            time.sleep(0.2)
    if conn is not None:
        conn.close()


def main():
    args = parse_args()
    domain = args.domain or input("Nhập tên miền hoặc DNS ALB: ").strip()
    if "://" not in domain:
        domain = "http://" + domain
    url = urlparse(domain)
    scheme = url.scheme or "http"
    host = url.hostname
    port = url.port or (443 if scheme == "https" else 80)
    paths = [
        p.strip() if p.strip().startswith("/") else "/" + p.strip()
        for p in args.paths.split(",")
        if p.strip()
    ]

    print(f"Gửi tải tới {scheme}://{host}:{port} | paths={paths}")
    print(f"Cấu hình: {args.threads} luồng song song trong {args.minutes:g} phút. Nhấn Ctrl+C để dừng.\n")

    stats = Stats()
    stop = threading.Event()
    threads = [
        threading.Thread(
            target=worker,
            daemon=True,
            args=(scheme, host, port, paths, args.timeout, stop, stats),
        )
        for _ in range(args.threads)
    ]
    for t in threads:
        t.start()

    started = time.time()
    end = started + args.minutes * 60
    total = 0
    try:
        while time.time() < end:
            time.sleep(5)
            count, lat_sum, codes, errors, fe_hosts, be_hosts = stats.snapshot_and_reset()
            total += count
            ok_count = sum(codes.values())
            avg_ms = (lat_sum / ok_count * 1000) if ok_count else 0
            elapsed = int(time.time() - started)
            code_text = " ".join(f"{c}:{n}" for c, n in sorted(codes.items())) or "-"
            err_text = " ".join(f"{e}:{n}" for e, n in errors.items()) or "-"
            print(
                f"[{elapsed // 60:02d}:{elapsed % 60:02d}] {count / 5:6.1f} req/s | "
                f"TB {avg_ms:6.1f} ms | HTTP {code_text} | Lỗi {err_text} | "
                f"FE nodes: {len(fe_hosts)} | BE nodes: {len(be_hosts)}"
            )
    except KeyboardInterrupt:
        print("\nĐang dừng kiểm thử tải...")
    stop.set()
    for t in threads:
        t.join(timeout=args.timeout + 1)
    print(f"Hoàn tất. Tổng cộng đã gửi {total} request.")


if __name__ == "__main__":
    main()
