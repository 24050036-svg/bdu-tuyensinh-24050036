#!/bin/bash
# ==============================================================================
# EC2 User Data - TẦNG FRONTEND NGINX (Amazon Linux 2023)
# Đặt trong Launch Template của Private Frontend Subnet (10.36.11.0/24, 10.36.12.0/24)
# Proxy /api/ sang DNS của Internal ALB tầng Backend.
# ==============================================================================
set -euxo pipefail
exec > >(tee /var/log/user-data-frontend.log | logger -t user-data -s 2>/dev/console) 2>&1

# -------- THAY THÔNG SỐ THỰC TẾ CỦA BẠN TRƯỚC KHI TẠO LAUNCH TEMPLATE --------
REPO_URL="https://github.com/24050036-svg/bdu-tuyensinh-24050036.git"
APP_SUBDIR="frontend"

# Điền DNS của Internal ALB (lắng nghe cổng 80 hoặc 8000 tuỳ cấu hình Listener của bạn)
BACKEND_URL="http://internal-bdu-be-alb-xxxxxxxxx.ap-southeast-1.elb.amazonaws.com:8000"
# ------------------------------------------------------------------------------

dnf update -y
dnf install -y git nginx gettext

mkdir -p /opt/bdu-app
cd /opt/bdu-app
if [ ! -d repo ]; then
  git clone "$REPO_URL" repo
fi

SRC_DIR="/opt/bdu-app/repo/$APP_SUBDIR"
rm -rf /usr/share/nginx/html/*
cp "$SRC_DIR/index.html" "$SRC_DIR/style.css" "$SRC_DIR/app.js" /usr/share/nginx/html/

# Lấy VPC DNS Resolver (169.254.169.253 trên AWS VPC)
DNS_RESOLVER="$(awk '/^nameserver[ \t]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/{print $2; exit}' /etc/resolv.conf || true)"
[ -z "$DNS_RESOLVER" ] && DNS_RESOLVER="169.254.169.253"
export BACKEND_URL="${BACKEND_URL%/}"
export DNS_RESOLVER

envsubst '${BACKEND_URL} ${DNS_RESOLVER}' < "$SRC_DIR/nginx.conf" > /etc/nginx/conf.d/bdu-admissions.conf
# Vô hiệu hoá default server trùng cổng 80 trong /etc/nginx/nginx.conf nếu cần
sed -i '/^[[:space:]]*server[[:space:]]*{/,/^[[:space:]]*}/ s/^/#/' /etc/nginx/nginx.conf || true
# Khôi phục nếu sed làm hỏng cú pháp: dùng bản nginx.conf chuẩn chỉ nạp conf.d/*.conf
if ! nginx -t; then
  cat >/etc/nginx/nginx.conf <<'NGX'
user nginx;
worker_processes auto;
error_log /var/log/nginx/error.log notice;
pid /run/nginx.pid;
events { worker_connections 1024; }
http {
    include       /etc/nginx/mime.types;
    default_type  application/octet-stream;
    sendfile      on;
    keepalive_timeout 65;
    include /etc/nginx/conf.d/*.conf;
}
NGX
fi

nginx -t
systemctl enable --now nginx
