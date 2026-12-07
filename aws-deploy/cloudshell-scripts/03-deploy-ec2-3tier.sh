#!/bin/bash
set -euo pipefail

export MSYS_NO_PATHCONV=1
export AWS_DEFAULT_REGION="ap-southeast-1"
export AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/bdu_env.sh"

if [ ! -f "$ENV_FILE" ]; then
  echo "[ERROR] Không tìm thấy $ENV_FILE!"
  exit 1
fi
source "$ENV_FILE"

echo "=== [CHẶNG 3] TRIỂN KHAI PHƯƠNG ÁN 1: 2 ALB + ROUTE 53 + EC2 LAUNCH TEMPLATE + ASG ==="

# 1. Lấy AMI Amazon Linux 2023 mới nhất tại ap-southeast-1
AMI_ID=$(aws ssm get-parameters \
  --names "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64" \
  --query "Parameters[0].Value" --output text)
EC2_TYPE="t3.micro"
echo "[INFO] Sử dụng Amazon Linux 2023 AMI: $AMI_ID | Instance type: $EC2_TYPE"

# 2. Tạo 2 Target Groups (kiểu instance cho EC2) & 2 Application Load Balancers (Câu 3a.3)
TG_BE_EC2=$(aws elbv2 create-target-group \
  --name "bdu-tg-be-ec2" \
  --protocol HTTP --port 8000 \
  --vpc-id "$VPC_ID" \
  --target-type instance \
  --health-check-protocol HTTP \
  --health-check-port "8000" \
  --health-check-path "/api/health" \
  --health-check-interval-seconds 15 \
  --healthy-threshold-count 2 \
  --unhealthy-threshold-count 3 \
  --query 'TargetGroups[0].TargetGroupArn' --output text)

ALB_INT_ARN=$(aws elbv2 create-load-balancer \
  --name "bdu-int-alb" \
  --subnets "$SUB_BE_1A" "$SUB_BE_1B" \
  --security-groups "$SG_INT_ALB" \
  --scheme internal \
  --type application \
  --ip-address-type ipv4 \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text)

ALB_INT_DNS=$(aws elbv2 describe-load-balancers \
  --load-balancer-arns "$ALB_INT_ARN" \
  --query 'LoadBalancers[0].DNSName' --output text)

LISTENER_INT_ARN=$(aws elbv2 create-listener \
  --load-balancer-arn "$ALB_INT_ARN" \
  --protocol HTTP --port 8000 \
  --default-actions "Type=forward,TargetGroupArn=$TG_BE_EC2" \
  --query 'Listeners[0].ListenerArn' --output text)
echo "[OK] Đã tạo Internal ALB (Backend): $ALB_INT_DNS:8000"

TG_FE_EC2=$(aws elbv2 create-target-group \
  --name "bdu-tg-fe-ec2" \
  --protocol HTTP --port 80 \
  --vpc-id "$VPC_ID" \
  --target-type instance \
  --health-check-protocol HTTP \
  --health-check-port "80" \
  --health-check-path "/health" \
  --health-check-interval-seconds 15 \
  --healthy-threshold-count 2 \
  --unhealthy-threshold-count 3 \
  --query 'TargetGroups[0].TargetGroupArn' --output text)

ALB_PUB_ARN=$(aws elbv2 create-load-balancer \
  --name "bdu-pub-alb" \
  --subnets "$SUB_PUB_1A" "$SUB_PUB_1B" \
  --security-groups "$SG_PUB_ALB" \
  --scheme internet-facing \
  --type application \
  --ip-address-type ipv4 \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text)

ALB_PUB_DNS=$(aws elbv2 describe-load-balancers \
  --load-balancer-arns "$ALB_PUB_ARN" \
  --query 'LoadBalancers[0].DNSName' --output text)

ALB_PUB_ZONE=$(aws elbv2 describe-load-balancers \
  --load-balancer-arns "$ALB_PUB_ARN" \
  --query 'LoadBalancers[0].CanonicalHostedZoneId' --output text)

LISTENER_PUB_ARN=$(aws elbv2 create-listener \
  --load-balancer-arn "$ALB_PUB_ARN" \
  --protocol HTTP --port 80 \
  --default-actions "Type=forward,TargetGroupArn=$TG_FE_EC2" \
  --query 'Listeners[0].ListenerArn' --output text)
echo "[OK] Đã tạo Internet-facing ALB (Frontend): http://$ALB_PUB_DNS"

# 3. Tích hợp Amazon Route 53 Hosted Zone + Alias Record trỏ về Public ALB (Câu 3a.6)
HZ_RAW=$(aws route53 create-hosted-zone \
  --name "tuyensinh-bdu-036.internal" \
  --vpc "VPCRegion=ap-southeast-1,VPCId=${VPC_ID}" \
  --caller-reference "bdu-036-$(date +%s)" \
  --hosted-zone-config "Comment=Route53 Hosted Zone for BDU Admissions 24050036,PrivateZone=true" \
  --query 'HostedZone.Id' --output text)
HOSTED_ZONE_ID="${HZ_RAW##*/}"

R53_CHANGE=$(cat <<R53EOF
{
  "Comment": "Point tuyensinh.tuyensinh-bdu-036.internal to Public ALB",
  "Changes": [
    {
      "Action": "UPSERT",
      "ResourceRecordSet": {
        "Name": "tuyensinh.tuyensinh-bdu-036.internal.",
        "Type": "A",
        "AliasTarget": {
          "HostedZoneId": "${ALB_PUB_ZONE}",
          "DNSName": "${ALB_PUB_DNS}.",
          "EvaluateTargetHealth": true
        }
      }
    }
  ]
}
R53EOF
)
aws route53 change-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" --change-batch "$R53_CHANGE" >/dev/null
echo "[OK] Đã cấu hình Route 53 Hosted Zone ($HOSTED_ZONE_ID): tuyensinh.tuyensinh-bdu-036.internal -> $ALB_PUB_DNS"

# 4. Tạo Launch Template cho Backend & Frontend (Câu 3a.2)
UD_BE_SCRIPT=$(cat <<UBEEOF
#!/bin/bash
exec > /var/log/user-data-backend.log 2>&1
set -eux

dnf install -y git python3 python3-pip

rm -rf /opt/bdu-app
mkdir -p /opt/bdu-app
git clone https://github.com/24050036-svg/bdu-tuyensinh-24050036.git /opt/bdu-app/repo

cd /opt/bdu-app/repo/backend
python3 -m venv .venv
.venv/bin/pip install --no-cache-dir -r requirements.txt

cat > /opt/bdu-app/repo/backend/.env <<'ENVEOF'
DB_HOST=${DB_HOST}
DB_PORT=3306
DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASSWORD}
S3_BUCKET=${S3_BUCKET}
S3_PREFIX=ho-so/
AWS_REGION=ap-southeast-1
S3_ENDPOINT_URL=https://s3.ap-southeast-1.amazonaws.com
ENVEOF
chmod 600 /opt/bdu-app/repo/backend/.env

# Khởi tạo bảng trước khi mở service
.venv/bin/python -c "import main" || (sleep 3 && .venv/bin/python -c "import main")

cat > /etc/systemd/system/bdu-backend.service <<'SVCEOF'
[Unit]
Description=BDU Admissions FastAPI Backend
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/bdu-app/repo/backend
EnvironmentFile=/opt/bdu-app/repo/backend/.env
ExecStart=/opt/bdu-app/repo/backend/.venv/bin/uvicorn main:app --host 0.0.0.0 --port 8000
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SVCEOF

systemctl daemon-reload
systemctl enable --now bdu-backend.service
UBEEOF
)

UD_FE_SCRIPT=$(cat <<UFEEOF
#!/bin/bash
exec > /var/log/user-data-frontend.log 2>&1
set -eux

dnf install -y git nginx gettext
setsebool -P httpd_can_network_connect 1 2>/dev/null || true

rm -rf /opt/bdu-app
mkdir -p /opt/bdu-app
git clone https://github.com/24050036-svg/bdu-tuyensinh-24050036.git /opt/bdu-app/repo

rm -rf /usr/share/nginx/html/*
cp /opt/bdu-app/repo/frontend/index.html /opt/bdu-app/repo/frontend/style.css /opt/bdu-app/repo/frontend/app.js /usr/share/nginx/html/
chmod 644 /usr/share/nginx/html/*

DNS_RESOLVER="\$(awk '/^nameserver[ \t]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/{print \$2; exit}' /etc/resolv.conf || true)"
[ -z "\$DNS_RESOLVER" ] && DNS_RESOLVER="169.254.169.253"
export BACKEND_URL="http://${ALB_INT_DNS}:8000"
export DNS_RESOLVER

cat > /etc/nginx/nginx.conf <<'NGXMAIN'
user nginx;
worker_processes auto;
error_log /var/log/nginx/error.log notice;
pid /run/nginx.pid;
events {
    worker_connections 1024;
}
http {
    include       /etc/nginx/mime.types;
    default_type  application/octet-stream;
    sendfile      on;
    keepalive_timeout 65;
    include /etc/nginx/conf.d/*.conf;
}
NGXMAIN

rm -f /etc/nginx/conf.d/*.conf
envsubst '\${BACKEND_URL} \${DNS_RESOLVER}' < /opt/bdu-app/repo/frontend/nginx.conf > /etc/nginx/conf.d/bdu-admissions.conf

nginx -t
systemctl enable --now nginx
UFEEOF
)

UD_BE_B64=$(printf "%s" "$UD_BE_SCRIPT" | base64 | tr -d '\r\n')
UD_FE_B64=$(printf "%s" "$UD_FE_SCRIPT" | base64 | tr -d '\r\n')

LT_BE_DATA=$(cat <<LTBEEOF
{
  "ImageId": "${AMI_ID}",
  "InstanceType": "${EC2_TYPE}",
  "SecurityGroupIds": ["${SG_BE}"],
  "IamInstanceProfile": {"Name": "BDU-EC2-Backend-Role"},
  "MetadataOptions": {"HttpEndpoint": "enabled", "HttpTokens": "required", "HttpPutResponseHopLimit": 2},
  "TagSpecifications": [{"ResourceType": "instance", "Tags": [{"Key": "Name", "Value": "bdu-ec2-backend"}]}],
  "UserData": "${UD_BE_B64}"
}
LTBEEOF
)

LT_FE_DATA=$(cat <<LTFEEOF
{
  "ImageId": "${AMI_ID}",
  "InstanceType": "${EC2_TYPE}",
  "SecurityGroupIds": ["${SG_FE}"],
  "IamInstanceProfile": {"Name": "BDU-EC2-Backend-Role"},
  "MetadataOptions": {"HttpEndpoint": "enabled", "HttpTokens": "required", "HttpPutResponseHopLimit": 2},
  "TagSpecifications": [{"ResourceType": "instance", "Tags": [{"Key": "Name", "Value": "bdu-ec2-frontend"}]}],
  "UserData": "${UD_FE_B64}"
}
LTFEEOF
)

aws ec2 delete-launch-template --launch-template-name "bdu-lt-backend" >/dev/null 2>&1 || true
aws ec2 delete-launch-template --launch-template-name "bdu-lt-frontend" >/dev/null 2>&1 || true

LT_BE_ID=$(aws ec2 create-launch-template \
  --launch-template-name "bdu-lt-backend" \
  --version-description "Backend FastAPI RDS S3 v1" \
  --launch-template-data "$LT_BE_DATA" \
  --query 'LaunchTemplate.LaunchTemplateId' --output text)

LT_FE_ID=$(aws ec2 create-launch-template \
  --launch-template-name "bdu-lt-frontend" \
  --version-description "Frontend Nginx Reverse Proxy v1" \
  --launch-template-data "$LT_FE_DATA" \
  --query 'LaunchTemplate.LaunchTemplateId' --output text)
echo "[OK] Đã tạo 02 Launch Templates: Backend ($LT_BE_ID) & Frontend ($LT_FE_ID)."

# 5. Tạo 2 Auto Scaling Groups + Chính sách Target Tracking CPU 50% (Câu 3a.3)
aws autoscaling create-auto-scaling-group \
  --auto-scaling-group-name "bdu-asg-backend" \
  --launch-template "LaunchTemplateId=${LT_BE_ID},Version=1" \
  --min-size 2 --max-size 4 --desired-capacity 2 \
  --vpc-zone-identifier "${SUB_BE_1A},${SUB_BE_1B}" \
  --target-group-arns "$TG_BE_EC2" \
  --health-check-type ELB \
  --health-check-grace-period 240 >/dev/null

aws autoscaling put-scaling-policy \
  --auto-scaling-group-name "bdu-asg-backend" \
  --policy-name "bdu-be-cpu-target-50" \
  --policy-type "TargetTrackingScaling" \
  --target-tracking-configuration '{"PredefinedMetricSpecification":{"PredefinedMetricType":"ASGAverageCPUUtilization"},"TargetValue":50.0}' >/dev/null || \
  (sleep 10 && aws autoscaling put-scaling-policy \
    --auto-scaling-group-name "bdu-asg-backend" \
    --policy-name "bdu-be-cpu-target-50" \
    --policy-type "TargetTrackingScaling" \
    --target-tracking-configuration '{"PredefinedMetricSpecification":{"PredefinedMetricType":"ASGAverageCPUUtilization"},"TargetValue":50.0}' >/dev/null)

aws autoscaling create-auto-scaling-group \
  --auto-scaling-group-name "bdu-asg-frontend" \
  --launch-template "LaunchTemplateId=${LT_FE_ID},Version=1" \
  --min-size 2 --max-size 4 --desired-capacity 2 \
  --vpc-zone-identifier "${SUB_FE_1A},${SUB_FE_1B}" \
  --target-group-arns "$TG_FE_EC2" \
  --health-check-type ELB \
  --health-check-grace-period 180 >/dev/null

aws autoscaling put-scaling-policy \
  --auto-scaling-group-name "bdu-asg-frontend" \
  --policy-name "bdu-fe-cpu-target-50" \
  --policy-type "TargetTrackingScaling" \
  --target-tracking-configuration '{"PredefinedMetricSpecification":{"PredefinedMetricType":"ASGAverageCPUUtilization"},"TargetValue":50.0}' >/dev/null
echo "[OK] Đã tạo 02 Auto Scaling Groups (2 Frontend EC2 + 2 Backend EC2 trải đều 2 AZ)."

# Lưu thông tin vào bdu_env.sh
cat >> "$ENV_FILE" <<EOF
export AMI_ID="$AMI_ID"
export TG_BE_EC2="$TG_BE_EC2"
export TG_FE_EC2="$TG_FE_EC2"
export ALB_INT_ARN="$ALB_INT_ARN"
export ALB_INT_DNS="$ALB_INT_DNS"
export LISTENER_INT_ARN="$LISTENER_INT_ARN"
export ALB_PUB_ARN="$ALB_PUB_ARN"
export ALB_PUB_DNS="$ALB_PUB_DNS"
export ALB_PUB_ZONE="$ALB_PUB_ZONE"
export LISTENER_PUB_ARN="$LISTENER_PUB_ARN"
export HOSTED_ZONE_ID="$HOSTED_ZONE_ID"
export LT_BE_ID="$LT_BE_ID"
export LT_FE_ID="$LT_FE_ID"
EOF

echo "[WAIT] Đang chờ 2 Load Balancers kích hoạt Active..."
aws elbv2 wait load-balancer-available --load-balancer-arns "$ALB_PUB_ARN" "$ALB_INT_ARN"

echo "[WAIT] Đang chờ 4 máy chủ EC2 cài đặt tự động qua NAT Gateway và vượt qua Health Check (khoảng 2-3 phút)..."
for i in $(seq 1 20); do
  FE_HEALTHY=$(aws elbv2 describe-target-health --target-group-arn "$TG_FE_EC2" --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
  BE_HEALTHY=$(aws elbv2 describe-target-health --target-group-arn "$TG_BE_EC2" --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
  echo "  -> Đợt kiểm tra $i/20: Frontend Healthy = $FE_HEALTHY/2 | Backend Healthy = $BE_HEALTHY/2"
  if [ "$FE_HEALTHY" -ge 1 ] && [ "$BE_HEALTHY" -ge 1 ]; then
    if [ "$FE_HEALTHY" -ge 2 ] && [ "$BE_HEALTHY" -ge 2 ]; then
      break
    fi
  fi
  sleep 15
done

echo "=================================================================="
echo "HOÀN TẤT CHẶNG 3 (PHƯƠNG ÁN 1 - EC2 3-TIER)!"
echo "👉 Mở trình duyệt truy cập ngay Web Tuyển sinh BDU tại:"
echo "   http://$ALB_PUB_DNS"
echo "=================================================================="
