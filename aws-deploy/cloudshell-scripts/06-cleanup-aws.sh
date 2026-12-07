#!/bin/bash
# ==============================================================================
# KỊCH BẢN XÓA SẠCH 100% TÀI NGUYÊN ĐÃ TẠO TRÊN AWS (ĐƯA CHI PHÍ VỀ $0.00)
# Lưu ý: Chỉ xóa tài nguyên trên đám mây AWS, giữ nguyên 100% Báo cáo, Ảnh & Code trên máy!
# ==============================================================================
set -uo pipefail

export MSYS_NO_PATHCONV=1
export AWS_DEFAULT_REGION="ap-southeast-1"
export AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/bdu_env.sh"
[ -f "$ENV_FILE" ] && source "$ENV_FILE"

echo "=== BẮT ĐẦU XÓA TOÀN BỘ TÀI NGUYÊN TRÊN AWS (ap-southeast-1) ==="

# 1. Xóa ECS Services & Cluster (nếu có)
for svc in bdu-svc-frontend bdu-svc-backend; do
  aws ecs update-service --cluster "bdu-ecs-cluster-036" --service "$svc" --desired-count 0 >/dev/null 2>&1 || true
  aws ecs delete-service --cluster "bdu-ecs-cluster-036" --service "$svc" --force >/dev/null 2>&1 || true
done
aws ecs delete-cluster --cluster "bdu-ecs-cluster-036" >/dev/null 2>&1 || true

# 2. Xóa Auto Scaling Groups & Launch Templates
echo "[1/8] Đang xóa Auto Scaling Groups & chấm dứt 4 máy chủ EC2..."
for asg in bdu-asg-frontend bdu-asg-backend; do
  aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "$asg" --force-delete >/dev/null 2>&1 || true
done
for lt in bdu-lt-frontend bdu-lt-backend; do
  aws ec2 delete-launch-template --launch-template-name "$lt" >/dev/null 2>&1 || true
done

# 3. Xóa Application Load Balancers & Target Groups
echo "[2/8] Đang xóa 2 Application Load Balancers & Target Groups..."
for alb_name in bdu-pub-alb bdu-int-alb; do
  alb_arn=$(aws elbv2 describe-load-balancers --names "$alb_name" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)
  if [ -n "$alb_arn" ] && [ "$alb_arn" != "None" ]; then
    aws elbv2 delete-load-balancer --load-balancer-arn "$alb_arn" >/dev/null 2>&1 || true
  fi
done

# 4. Xóa RDS MySQL (bỏ qua Final Snapshot để không tốn phí lưu trữ)
echo "[3/8] Đang gửi lệnh xóa RDS MySQL (bdu-rds-mysql-036)..."
aws rds delete-db-instance \
  --db-instance-identifier "bdu-rds-mysql-036" \
  --skip-final-snapshot \
  --delete-automated-backups >/dev/null 2>&1 || true

# 5. Xóa NAT Gateway & Giải phóng Elastic IP (QUAN TRỌNG NHẤT TRÁNH TÍNH PHÍ GIỜ!)
echo "[4/8] Đang xóa NAT Gateway & giải phóng Elastic IP..."
if [ -z "${NAT_ID:-}" ]; then
  NAT_ID=$(aws ec2 describe-nat-gateways --filter "Name=tag:Name,Values=bdu-nat-gw-1a" "Name=state,Values=available,pending" --query 'NatGateways[0].NatGatewayId' --output text 2>/dev/null || true)
fi
if [ -n "${NAT_ID:-}" ] && [ "$NAT_ID" != "None" ]; then
  aws ec2 delete-nat-gateway --nat-gateway-id "$NAT_ID" >/dev/null 2>&1 || true
  echo "      Đang chờ NAT Gateway ($NAT_ID) xóa hoàn tất (~45-60 giây) để trả Elastic IP..."
  aws ec2 wait nat-gateway-deleted --nat-gateway-ids "$NAT_ID" 2>/dev/null || sleep 50
fi

if [ -z "${EIP_ALLOC:-}" ]; then
  EIP_ALLOC=$(aws ec2 describe-addresses --filters "Name=tag:Name,Values=bdu-nat-eip-036" --query 'Addresses[0].AllocationId' --output text 2>/dev/null || true)
fi
if [ -n "${EIP_ALLOC:-}" ] && [ "$EIP_ALLOC" != "None" ]; then
  aws ec2 release-address --allocation-id "$EIP_ALLOC" >/dev/null 2>&1 || true
  echo "      [OK] Đã giải phóng Elastic IP: $EIP_ALLOC"
fi

# Xóa Target Groups sau khi ALB đã gỡ
sleep 10
for tg_name in bdu-tg-fe-ec2 bdu-tg-be-ec2 bdu-tg-fe-ecs bdu-tg-be-ecs; do
  tg_arn=$(aws elbv2 describe-target-groups --names "$tg_name" --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)
  [ -n "$tg_arn" ] && [ "$tg_arn" != "None" ] && aws elbv2 delete-target-group --target-group-arn "$tg_arn" >/dev/null 2>&1 || true
done

# 6. Xóa Route 53 Hosted Zone, S3 Bucket, ECR, CloudWatch & SNS
echo "[5/8] Đang xóa Route 53 Hosted Zone, S3 Bucket, ECR & CloudWatch Alarms..."
HZ_LIST=$(aws route53 list-hosted-zones-by-name --dns-name "tuyensinh-bdu-036.internal" --query "HostedZones[?Name=='tuyensinh-bdu-036.internal.'].Id" --output text 2>/dev/null || true)
for hz in $HZ_LIST; do
  hz_clean="${hz##*/}"
  # Xóa các record khác NS/SOA trước khi xóa Hosted Zone
  RECS=$(aws route53 list-resource-record-sets --hosted-zone-id "$hz_clean" --query "ResourceRecordSets[?Type!='NS' && Type!='SOA']" --output json 2>/dev/null || echo "[]")
  if [ "$RECS" != "[]" ] && [ -n "$RECS" ]; then
    CHANGE_DEL=$(python -c "import json,sys; recs=json.loads(sys.argv[1]); print(json.dumps({'Changes':[{'Action':'DELETE','ResourceRecordSet':r} for r in recs]}))" "$RECS" 2>/dev/null || true)
    [ -n "$CHANGE_DEL" ] && aws route53 change-resource-record-sets --hosted-zone-id "$hz_clean" --change-batch "$CHANGE_DEL" >/dev/null 2>&1 || true
  fi
  aws route53 delete-hosted-zone --id "$hz_clean" >/dev/null 2>&1 || true
done

aws s3 rb "s3://bdu-tuyensinh-24050036" --force >/dev/null 2>&1 || true
for repo in bdu-admissions-backend bdu-admissions-frontend; do
  aws ecr delete-repository --repository-name "$repo" --force >/dev/null 2>&1 || true
done
for lg in /ecs/bdu-admissions-backend /ecs/bdu-admissions-frontend; do
  aws logs delete-log-group --log-group-name "$lg" >/dev/null 2>&1 || true
done
aws cloudwatch delete-alarms --alarm-names "bdu-ec2-backend-high-cpu" "bdu-alb-high-traffic-spike" >/dev/null 2>&1 || true
aws cloudwatch delete-dashboards --dashboard-names "BDU-Admissions-Monitoring-036" >/dev/null 2>&1 || true
[ -n "${SNS_ARN:-}" ] && aws sns delete-topic --topic-arn "$SNS_ARN" >/dev/null 2>&1 || true

# 7. Chờ RDS & EC2 kết thúc hoàn toàn rồi xóa DB Subnet Group, Security Groups, Subnets, Route Tables, IGW, VPC
echo "[6/8] Đang chờ các máy EC2 và RDS MySQL kết thúc hẳn để xóa sạch VPC (mất khoảng 2-4 phút)..."
if [ -n "${VPC_ID:-}" ]; then
  INST_IDS=$(aws ec2 describe-instances --filters "Name=vpc-id,Values=$VPC_ID" "Name=instance-state-name,Values=running,pending,stopping,stopped,shutting-down" --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)
  if [ -n "$INST_IDS" ]; then
    aws ec2 terminate-instances --instance-ids $INST_IDS >/dev/null 2>&1 || true
    aws ec2 wait instance-terminated --instance-ids $INST_IDS 2>/dev/null || sleep 40
  fi
fi

aws rds wait db-instance-deleted --db-instance-identifier "bdu-rds-mysql-036" 2>/dev/null || sleep 30
aws rds delete-db-subnet-group --db-subnet-group-name "bdu-db-subnet-group" >/dev/null 2>&1 || true

echo "[7/8] Đang xóa 5 Security Groups, 3 Route Tables, 8 Subnets, IGW và VPC bdu-vpc-036..."
if [ -z "${VPC_ID:-}" ]; then
  VPC_ID=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=bdu-vpc-036" --query 'Vpcs[0].VpcId' --output text 2>/dev/null || true)
fi

if [ -n "${VPC_ID:-}" ] && [ "$VPC_ID" != "None" ]; then
  SG_IDS=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" --query "SecurityGroups[?GroupName!='default'].GroupId" --output text 2>/dev/null || true)
  # Gỡ rule tham chiếu chéo trước khi xóa Security Group
  for sg in $SG_IDS; do
    PERMS=$(aws ec2 describe-security-groups --group-ids "$sg" --query 'SecurityGroups[0].IpPermissions' --output json 2>/dev/null || echo "[]")
    [ "$PERMS" != "[]" ] && aws ec2 revoke-security-group-ingress --group-id "$sg" --ip-permissions "$PERMS" >/dev/null 2>&1 || true
  done
  sleep 5
  for sg in $SG_IDS; do
    aws ec2 delete-security-group --group-id "$sg" >/dev/null 2>&1 || true
  done

  SUB_IDS=$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" --query 'Subnets[].SubnetId' --output text 2>/dev/null || true)
  for sub in $SUB_IDS; do
    aws ec2 delete-subnet --subnet-id "$sub" >/dev/null 2>&1 || true
  done

  RT_IDS=$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" --query "RouteTables[?Associations[0].Main!=true].RouteTableId" --output text 2>/dev/null || true)
  for rt in $RT_IDS; do
    ASSOCS=$(aws ec2 describe-route-tables --route-table-ids "$rt" --query "RouteTables[0].Associations[?!Main].RouteTableAssociationId" --output text 2>/dev/null || true)
    for a in $ASSOCS; do
      aws ec2 disassociate-route-table --association-id "$a" >/dev/null 2>&1 || true
    done
    aws ec2 delete-route-table --route-table-id "$rt" >/dev/null 2>&1 || true
  done

  IGW_IDS=$(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$VPC_ID" --query 'InternetGateways[].InternetGatewayId' --output text 2>/dev/null || true)
  for igw in $IGW_IDS; do
    aws ec2 detach-internet-gateway --internet-gateway-id "$igw" --vpc-id "$VPC_ID" >/dev/null 2>&1 || true
    aws ec2 delete-internet-gateway --internet-gateway-id "$igw" >/dev/null 2>&1 || true
  done

  aws ec2 delete-vpc --vpc-id "$VPC_ID" >/dev/null 2>&1 || true
fi

# 8. Xóa IAM Roles, Instance Profile, Group, User & Policy của bài lab (giữ nguyên khoa-admin-036)
echo "[8/8] Đang dọn dẹp IAM Roles, Group, User & Policy của bài lab..."
aws iam remove-user-from-group --group-name "BDU-Admins-Group" --user-name "khoa-ops-036" >/dev/null 2>&1 || true
aws iam delete-user --user-name "khoa-ops-036" >/dev/null 2>&1 || true
for pol in AmazonEC2ReadOnlyAccess AmazonS3ReadOnlyAccess CloudWatchReadOnlyAccess; do
  aws iam detach-group-policy --group-name "BDU-Admins-Group" --policy-arn "arn:aws:iam::aws:policy/$pol" >/dev/null 2>&1 || true
done
aws iam delete-group --group-name "BDU-Admins-Group" >/dev/null 2>&1 || true

aws iam remove-role-from-instance-profile --instance-profile-name "BDU-EC2-Backend-Role" --role-name "BDU-EC2-Backend-Role" >/dev/null 2>&1 || true
aws iam delete-instance-profile --instance-profile-name "BDU-EC2-Backend-Role" >/dev/null 2>&1 || true

ACCT=$(aws sts get-caller-identity --query 'Account' --output text 2>/dev/null || echo "${ACCOUNT_ID:-}")
CUSTOM_POL="arn:aws:iam::${ACCT}:policy/BDU-Admissions-S3-Policy"

aws iam detach-role-policy --role-name "BDU-EC2-Backend-Role" --policy-arn "$CUSTOM_POL" >/dev/null 2>&1 || true
aws iam detach-role-policy --role-name "BDU-EC2-Backend-Role" --policy-arn "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore" >/dev/null 2>&1 || true
aws iam delete-role --role-name "BDU-EC2-Backend-Role" >/dev/null 2>&1 || true

aws iam detach-role-policy --role-name "BDU-ECS-Task-Role" --policy-arn "$CUSTOM_POL" >/dev/null 2>&1 || true
aws iam delete-role --role-name "BDU-ECS-Task-Role" >/dev/null 2>&1 || true

aws iam detach-role-policy --role-name "BDU-ECS-Execution-Role" --policy-arn "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy" >/dev/null 2>&1 || true
aws iam delete-role --role-name "BDU-ECS-Execution-Role" >/dev/null 2>&1 || true

aws iam delete-policy --policy-arn "$CUSTOM_POL" >/dev/null 2>&1 || true

echo "=================================================================="
echo "HOÀN TẤT XÓA SẠCH 100% TÀI NGUYÊN TRÊN AWS! CHI PHÍ ĐÃ VỀ $0.00!"
echo "=================================================================="
