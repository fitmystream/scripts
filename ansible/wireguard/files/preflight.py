"""Read-only IPv4 checks run on the managed VPS with the system Python."""
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPResponse, HTTPException
from ipaddress import IPv4Address
import socket
import ssl
import sys

# Two distinct providers also report the public address. Never follow redirects.
TARGETS = [
    ("http", "example.com", False),
    ("http", "deb.debian.org", False),
    ("https", "example.com", False),
    ("https", "api.ipify.org", True),
    ("https", "checkip.amazonaws.com", True),
]


def probe(target):
    scheme, host, reports_ip = target
    port = 443 if scheme == "https" else 80
    stage = "DNS"
    address = ""
    try:
        # Keep the original name for both Host and TLS certificate validation.
        address = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
        stage = "TCP"
        with socket.create_connection((address, port), timeout=6) as sock:
            stream = sock
            if scheme == "https":
                stage = "TLS"
                stream = ssl.create_default_context().wrap_socket(sock, server_hostname=host)
            with stream:
                stage = "HTTP"
                stream.sendall(("GET / HTTP/1.1\r\nHost: " + host +
                                "\r\nConnection: close\r\n\r\n").encode("ascii"))
                with HTTPResponse(stream) as response:
                    response.begin()
                    status = response.status
                    external = None
                    if reports_ip and status == 200:
                        stage = "IPv4"
                        try:
                            ip = IPv4Address(response.read(64).decode("ascii").strip())
                            if ip.is_global and not ip.is_multicast:
                                external = str(ip)
                        except (ValueError, OSError, HTTPException):
                            pass
                    return address, 200 <= status < 400, "HTTP %d" % status, external
    except (OSError, HTTPException) as exc:
        return address, False, "%s — %s" % (stage, exc), None


def main():
    # Minimal Debian images may not have iproute2 until the installation step.
    with open("/proc/net/route", encoding="ascii") as routes:
        interfaces = [row[0] for row in map(str.split, routes)
                      if len(row) >= 8 and row[1] == row[7] == "00000000"
                      and int(row[3], 16) & 1 and row[0] not in ("lo", "wg0")]
    if not interfaces:
        print("Нет активного маршрута IPv4 по умолчанию вне wg0.")
        return 2
    print("Маршрут IPv4 по умолчанию через " + ", ".join(sorted(set(interfaces))))
    counts = {"http": 0, "https": 0}
    ips = set()
    resolved = set()
    with ThreadPoolExecutor(max_workers=len(TARGETS)) as pool:
        for (scheme, host, _), (address, ok, detail, ip) in zip(TARGETS, pool.map(probe, TARGETS)):
            if address:
                resolved.add(host)
            if ip:
                ips.add(ip)
            counts[scheme] += int(ok)
            print("%s://%s [%s] — %s" % (scheme, host, address or "нет IPv4", detail))
    print("DNS — разрешено имён: %d из %d" % (len(resolved), len({t[1] for t in TARGETS})))
    print("Внешний IPv4 — " + (", ".join(sorted(ips)) or "определить не удалось"))
    print("HTTP — %d/2 (минимум 1), HTTPS — %d/3 (минимум 2)" %
          (counts["http"], counts["https"]))
    return 0 if counts["http"] >= 1 and counts["https"] >= 2 else 2


if __name__ == "__main__":
    sys.exit(main())
