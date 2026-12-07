#!/bin/bash
set -euo pipefail

export MSYS_NO_PATHCONV=1
export AWS_DEFAULT_REGION="ap-southeast-1"
export AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENV_FILE="$SCRIPT_DIR/bdu_env.sh"
source "$ENV_FILE"

echo "=== [CHẶNG 5] TRIỂN KHAI PHƯƠNG ÁN 2: DOCKER + AMAZON ECR + AMAZON ECS FARGATE ==="

# 0. Hạ Desired/Min của EC2 ASG về 0 để tiết kiệm chi phí và nhường ALB cho ECS
aws autoscaling update-auto-scaling-group --auto-scaling-group-name "bdu-asg-frontend" --min-size 0 --desired-capacity 0 || true
aws autoscaling update-auto-scaling-group --auto-scaling-group-name "bdu-asg-backend" --min-size 0 --desired-capacity 0 || true

# 1. Tạo 2 ECR Repositories & Đẩy Docker Images lên ECR (Câu 3a.4)
ECR_URI="${ACCOUNT_ID}.dkr.ecr.${AWS_DEFAULT_REGION}.amazonaws.com"
for repo in bdu-admissions-backend bdu-admissions-frontend; do
  aws ecr describe-repositories --repository-names "$repo" >/dev/null 2>&1 || \
    aws ecr create-repository --repository-name "$repo" --image-scanning-configuration scanOnPush=true >/dev/null
done

aws ecr get-login-password --region "$AWS_DEFAULT_REGION" | docker login --username AWS --password-stdin "$ECR_URI"

docker build -t bdu-admissions-backend "$SRC_ROOT/backend"
docker tag bdu-admissions-backend:latest "$ECR_URI/bdu-admissions-backend:latest"
docker push "$ECR_URI/bdu-admissions-backend:latest"

docker build -t bdu-admissions-frontend "$SRC_ROOT/frontend"
docker tag bdu-admissions-frontend:latest "$ECR_URI/bdu-admissions-frontend:latest"
docker push "$ECR_URI/bdu-admissions-frontend:latest"
echo "[OK] Đã đóng gói Docker & đẩy thành công 2 image lên Amazon ECR!"

# 2. Tạo 2 Target Groups kiểu IP cho ECS Fargate & Chuyển Listener ALB (Câu 3a.5)
TG_BE_ECS=$(aws elbv2 create-target-group \
  --name "bdu-tg-be-ecs" \
  --protocol HTTP --port 8000 \
  --vpc-id "$VPC_ID" \
  --target-type ip \
  --health-check-path "/api/health" \
  --health-check-interval-seconds 15 \
  --healthy-threshold-count 2 \
  --query 'TargetGroups[0].TargetGroupArn' --output text)

TG_FE_ECS=$(aws elbv2 create-target-group \
  --name "bdu-tg-fe-ecs" \
  --protocol HTTP --port 80 \
  --vpc-id "$VPC_ID" \
  --target-type ip \
  --health-check-path "/health" \
  --health-check-interval-seconds 15 \
  --healthy-threshold-count 2 \
  --query 'TargetGroups[0].TargetGroupArn' --output text)

aws elbv2 modify-listener --listener-arn "$LISTENER_INT_ARN" --default-actions "Type=forward,TargetGroupArn=$TG_BE_ECS" >/dev/null
aws elbv2 modify-listener --listener-arn "$LISTENER_PUB_ARN" --default-actions "Type=forward,TargetGroupArn=$TG_FE_ECS" >/dev/null

# 3. Tạo ECS Cluster (Fargate + Container Insights) & CloudWatch Log Groups
aws logs create-log-group --log-group-name "/ecs/bdu-admissions-backend" 2>/dev/null || true
aws logs create-log-group --log-group-name "/ecs/bdu-admissions-frontend" 2>/dev/null || true

aws ecs create-cluster \
  --cluster-name "bdu-ecs-cluster-036" \
  --capacity-providers FARGATE FARGATE_SPOT \
  --settings name=containerInsights,value=enabled >/dev/null

# 4. Đăng ký Task Definitions cho Backend & Frontend
TD_BE=$(cat <<TDBEEOF
{
  "family": "bdu-td-backend",
  "networkMode": "awsvpc",
  "requiresCompatibilities": ["FARGATE"],
  "cpu": "256",
  "memory": "512",
  "executionRoleArn": "arn:aws:iam::${ACCOUNT_ID}:role/BDU-ECS-Execution-Role",
  "taskRoleArn": "arn:aws:iam::${ACCOUNT_ID}:role/BDU-ECS-Task-Role",
  "containerDefinitions": [
    {
      "name": "backend",
      "image": "${ECR_URI}/bdu-admissions-backend:latest",
      "essential": true,
      "portMappings": [{"containerPort": 8000, "protocol": "tcp"}],
      "environment": [
        {"name": "DB_HOST", "value": "${DB_HOST}"},
        {"name": "DB_PORT", "value": "3306"},
        {"name": "DB_NAME", "value": "${DB_NAME}"},
        {"name": "DB_USER", "value": "${DB_USER}"},
        {"name": "DB_PASSWORD", "value": "${DB_PASSWORD}"},
        {"name": "S3_BUCKET", "value": "${S3_BUCKET}"},
        {"name": "S3_PREFIX", "value": "ho-so/"},
        {"name": "AWS_REGION", "value": "ap-southeast-1"}
      ],
      "logConfiguration": {
        "logDriver": "awslogs",
        "options": {
          "awslogs-group": "/ecs/bdu-admissions-backend",
          "awslogs-region": "ap-southeast-1",
          "awslogs-stream-prefix": "ecs"
        }
      }
    }
  ]
}
TDBEEOF
)

TD_FE=$(cat <<TDFEEOF
{
  "family": "bdu-td-frontend",
  "networkMode": "awsvpc",
  "requiresCompatibilities": ["FARGATE"],
  "cpu": "256",
  "memory": "512",
  "executionRoleArn": "arn:aws:iam::${ACCOUNT_ID}:role/BDU-ECS-Execution-Role",
  "containerDefinitions": [
    {
      "name": "frontend",
      "image": "${ECR_URI}/bdu-admissions-frontend:latest",
      "essential": true,
      "portMappings": [{"containerPort": 80, "protocol": "tcp"}],
      "environment": [
        {"name": "BACKEND_URL", "value": "http://${ALB_INT_DNS}:8000"}
      ],
      "logConfiguration": {
        "logDriver": "awslogs",
        "options": {
          "awslogs-group": "/ecs/bdu-admissions-frontend",
          "awslogs-region": "ap-southeast-1",
          "awslogs-stream-prefix": "ecs"
        }
      }
    }
  ]
}
TDFEEOF
)

aws ecs register-task-definition --cli-input-json "$TD_BE" >/dev/null
aws ecs register-task-definition --cli-input-json "$TD_FE" >/dev/null

# 5. Tạo 2 ECS Services & Bật ECS Service Auto Scaling (2..4 Tasks, CPU 50%)
aws ecs create-service \
  --cluster "bdu-ecs-cluster-036" \
  --service-name "bdu-svc-backend" \
  --task-definition "bdu-td-backend" \
  --desired-count 2 \
  --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[${SUB_BE_1A},${SUB_BE_1B}],securityGroups=[${SG_BE}],assignPublicIp=DISABLED}" \
  --load-balancers "targetGroupArn=${TG_BE_ECS},containerName=backend,containerPort=8000" \
  --health-check-grace-period-seconds 60 >/dev/null

aws ecs create-service \
  --cluster "bdu-ecs-cluster-036" \
  --service-name "bdu-svc-frontend" \
  --task-definition "bdu-td-frontend" \
  --desired-count 2 \
  --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[${SUB_FE_1A},${SUB_FE_1B}],securityGroups=[${SG_FE}],assignPublicIp=DISABLED}" \
  --load-balancers "targetGroupArn=${TG_FE_ECS},containerName=frontend,containerPort=80" \
  --health-check-grace-period-seconds 60 >/dev/null

for svc in bdu-svc-backend bdu-svc-frontend; do
  aws application-autoscaling register-scalable-target \
    --service-namespace ecs \
    --scalable-dimension ecs:service:DesiredCount \
    --resource-id "service/bdu-ecs-cluster-036/${svc}" \
    --min-capacity 2 --max-capacity 4

  aws application-autoscaling put-scaling-policy \
    --service-namespace ecs \
    --scalable-dimension ecs:service:DesiredCount \
    --resource-id "service/bdu-ecs-cluster-036/${svc}" \
    --policy-name "${svc}-cpu-50" \
    --policy-type TargetTrackingScaling \
    --target-tracking-scaling-policy-configuration '{"PredefinedMetricSpecification":{"PredefinedMetricType":"ECSServiceAverageCPUUtilization"},"TargetValue":50.0,"ScaleInCooldown":60,"ScaleOutCooldown":60}' >/dev/null
done

echo "[WAIT] Đang chờ ECS Fargate Tasks khởi động (chỉ mất ~45-60 giây)..."
aws ecs wait services-stable --cluster "bdu-ecs-cluster-036" --services "bdu-svc-backend" "bdu-svc-frontend"

echo "=================================================================="
echo "HOÀN TẤT CHẶNG 5 (PHƯƠNG ÁN 2 - ECS FARGATE 3-TIER)!"
echo "👉 Truy cập Web Tuyển sinh BDU chạy trên ECS tại: http://$ALB_PUB_DNS"
echo "=================================================================="
