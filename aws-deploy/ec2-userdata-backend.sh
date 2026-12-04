#!/bin/bash
# ==============================================================================
# EC2 User Data - TẦNG BACKEND (Amazon Linux 2023)
# Đặt trong Launch Template của Private Backend Subnet (10.36.21.0/24, 10.36.22.0/24)
# Lưu ý: Cần có NAT Gateway ở Public Subnet để tải package & Git repo lúc khởi tạo,
#        và gắn IAM Instance Profile có quyền S3 + SSM Session Manager.
# ==============================================================================
set -euxo pipefail
exec > >(tee /var/log/user-data-backend.log | logger -t user-data -s 2>/dev/console) 2>&1

# -------- THAY THÔNG SỐ THỰC TẾ CỦA BẠN TRƯỚC KHI TẠO LAUNCH TEMPLATE --------
REPO_URL="https://github.com/24050036-svg/bdu-tuyensinh-24050036.git"
APP_SUBDIR="backend"

DB_HOST="bdu-rds-mysql.xxxxxxxxxxxx.ap-southeast-1.rds.amazonaws.com"
DB_PORT="3306"
DB_NAME="bdu_admissions"
DB_USER="admin"
DB_PASSWORD="CHANGE_ME_STRONG_PASSWORD"

S3_BUCKET="bdu-tuyensinh-24050036"
S3_PREFIX="ho-so/"
AWS_REGION="ap-southeast-1"
# ------------------------------------------------------------------------------

dnf update -y
dnf install -y git python3 python3-pip

mkdir -p /opt/bdu-app
cd /opt/bdu-app
if [ ! -d repo ]; then
  git clone "$REPO_URL" repo
fi

cd "/opt/bdu-app/repo/$APP_SUBDIR"
python3 -m venv .venv
.venv/bin/pip install --upgrade pip
.venv/bin/pip install --no-cache-dir -r requirements.txt

cat >/opt/bdu-app/repo/$APP_SUBDIR/.env <<EOF
DB_HOST=${DB_HOST}
DB_PORT=${DB_PORT}
DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASSWORD}
S3_BUCKET=${S3_BUCKET}
S3_PREFIX=${S3_PREFIX}
AWS_REGION=${AWS_REGION}
S3_ENDPOINT_URL=https://s3.${AWS_REGION}.amazonaws.com
EOF
chmod 600 /opt/bdu-app/repo/$APP_SUBDIR/.env

cat >/etc/systemd/system/bdu-backend.service <<EOF
[Unit]
Description=BDU Admissions FastAPI Backend
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/bdu-app/repo/${APP_SUBDIR}
EnvironmentFile=/opt/bdu-app/repo/${APP_SUBDIR}/.env
ExecStart=/opt/bdu-app/repo/${APP_SUBDIR}/.venv/bin/uvicorn main:app --host 0.0.0.0 --port 8000 --workers 2
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now bdu-backend.service
