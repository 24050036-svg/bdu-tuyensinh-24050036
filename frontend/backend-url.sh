#!/bin/sh
# Chuẩn hoá BACKEND_URL và tự phát hiện DNS_RESOLVER phù hợp cho cả Docker Compose, EC2 và AWS ECS.
set -e

raw="${BACKEND_URL:-http://backend:8000}"
url="$raw"

case "$url" in
  http://*|https://*) ;;
  *) url="http://$url" ;;
esac

scheme="${url%%://*}"
hostport="${url#*://}"
hostport="${hostport%%/*}"
host="${hostport%:*}"
port=""
[ "$host" != "$hostport" ] && port="${hostport##*:}"

case "$host" in
  127.0.0.1|localhost|0.0.0.0)
    host="host.docker.internal"
    ip="$(getent hosts host.docker.internal 2>/dev/null | awk '{print $1; exit}')"
    [ -n "$ip" ] && host="$ip"
    ;;
esac

[ -z "$port" ] && { [ "$scheme" = https ] && port=443 || port=80; }
BACKEND_URL="$scheme://$host:$port"
export BACKEND_URL

# Tự động đọc IPv4 nameserver từ /etc/resolv.conf (trên AWS ECS/EC2 nhận VPC DNS 10.x.0.2 / 169.254.169.253).
if [ -z "${DNS_RESOLVER:-}" ]; then
  DNS_RESOLVER="$(awk '/^nameserver[ \t]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/{print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
fi
[ -z "$DNS_RESOLVER" ] && DNS_RESOLVER="169.254.169.253"
export DNS_RESOLVER

envsubst '${BACKEND_URL} ${DNS_RESOLVER}' < /etc/nginx/backend.conf.template > /etc/nginx/conf.d/default.conf
echo "frontend: /api/ -> $BACKEND_URL | resolver=$DNS_RESOLVER"

if wget -q -T 3 -O /dev/null "$BACKEND_URL/api/health" 2>/dev/null; then
  echo "frontend: kết nối Backend API thành công."
else
  echo "frontend: LƯU Ý - chưa kết nối được $BACKEND_URL/api/health lúc khởi động (Backend có thể đang khởi tạo)."
fi
