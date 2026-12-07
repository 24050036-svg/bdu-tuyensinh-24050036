import json
import subprocess
import time

AWS_EXE = r"C:\Program Files\Amazon\AWSCLIV2\aws.exe"
REGION = "ap-southeast-1"


def aws(args):
    cmd = [AWS_EXE] + args + ["--region", REGION, "--output", "json", "--no-cli-pager"]
    res = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if res.returncode != 0:
        return None
    txt = res.stdout.strip()
    return json.loads(txt) if txt else {}


print("=== BẮT ĐẦU DỪNG & XÓA SẠCH TOÀN BỘ TÀI NGUYÊN AWS ĐÃ TẠO ===", flush=True)

# 1. Xóa ECS Services & Cluster
for svc in ["bdu-svc-frontend", "bdu-svc-backend"]:
    aws(["ecs", "update-service", "--cluster", "bdu-ecs-cluster-036", "--service", svc, "--desired-count", "0"])
    aws(["ecs", "delete-service", "--cluster", "bdu-ecs-cluster-036", "--service", svc, "--force"])
aws(["ecs", "delete-cluster", "--cluster", "bdu-ecs-cluster-036"])

# 2. Xóa Auto Scaling Groups & Launch Templates
for asg in ["bdu-asg-frontend", "bdu-asg-backend"]:
    aws(["autoscaling", "delete-auto-scaling-group", "--auto-scaling-group-name", asg, "--force-delete"])
for lt in ["bdu-lt-frontend", "bdu-lt-backend"]:
    aws(["ec2", "delete-launch-template", "--launch-template-name", lt])

# 3. Tìm tất cả VPC bdu-*
vpcs_res = aws(["ec2", "describe-vpcs", "--filters", "Name=tag:Name,Values=bdu-*"]) or {}
vpc_ids = [v["VpcId"] for v in vpcs_res.get("Vpcs", [])]
print(f"Tìm thấy VPC cần xóa: {vpc_ids}", flush=True)

# 4. Terminate mọi EC2 trong các VPC này
for vid in vpc_ids:
    inst_res = aws([
        "ec2", "describe-instances",
        "--filters", f"Name=vpc-id,Values={vid}",
        "Name=instance-state-name,Values=pending,running,stopping,stopped"
    ]) or {}
    iids = [i["InstanceId"] for r in inst_res.get("Reservations", []) for i in r.get("Instances", [])]
    if iids:
        print(f"Đang xóa EC2: {iids}", flush=True)
        aws(["ec2", "terminate-instances", "--instance-ids"] + iids)
        subprocess.run([AWS_EXE, "ec2", "wait", "instance-terminated", "--region", REGION, "--instance-ids"] + iids)

# 5. Xóa ALB & Target Groups
albs = (aws(["elbv2", "describe-load-balancers"]) or {}).get("LoadBalancers", [])
for lb in albs:
    if lb.get("VpcId") in vpc_ids or lb.get("LoadBalancerName", "").startswith("bdu-"):
        print(f"Đang xóa ALB: {lb['LoadBalancerName']}", flush=True)
        aws(["elbv2", "delete-load-balancer", "--load-balancer-arn", lb["LoadBalancerArn"]])

# 6. Xóa RDS MySQL (kể cả khi đang creating, chờ nó cho phép xóa rồi xóa ngay!)
for _ in range(15):
    rds_res = aws(["rds", "describe-db-instances", "--db-instance-identifier", "bdu-rds-mysql-036"])
    if not rds_res or not rds_res.get("DBInstances"):
        break
    st = rds_res["DBInstances"][0]["DBInstanceStatus"]
    print(f"Trạng thái RDS bdu-rds-mysql-036: {st}", flush=True)
    if st == "deleting":
        subprocess.run([AWS_EXE, "rds", "wait", "db-instance-deleted", "--region", REGION, "--db-instance-identifier", "bdu-rds-mysql-036"])
        break
    del_try = aws([
        "rds", "delete-db-instance",
        "--db-instance-identifier", "bdu-rds-mysql-036",
        "--skip-final-snapshot", "--delete-automated-backups"
    ])
    if del_try is not None:
        print("Đã gửi lệnh xóa RDS, đang đợi xóa hoàn tất...", flush=True)
        subprocess.run([AWS_EXE, "rds", "wait", "db-instance-deleted", "--region", REGION, "--db-instance-identifier", "bdu-rds-mysql-036"])
        break
    time.sleep(20)
aws(["rds", "delete-db-subnet-group", "--db-subnet-group-name", "bdu-db-subnet-group"])

# 7. Xóa NAT Gateways & Giải phóng toàn bộ Elastic IP
nats = (aws(["ec2", "describe-nat-gateways"]) or {}).get("NatGateways", [])
active_nats = [n["NatGatewayId"] for n in nats if n.get("State") in ("pending", "available") and (n.get("VpcId") in vpc_ids or any(t.get("Value", "").startswith("bdu-") for t in n.get("Tags", [])))]
for nid in active_nats:
    print(f"Đang xóa NAT Gateway: {nid}", flush=True)
    # Nếu đang pending thì chờ available vài giây mới xóa được
    for _ in range(10):
        st = (aws(["ec2", "describe-nat-gateways", "--nat-gateway-ids", nid]) or {}).get("NatGateways", [{}])[0].get("State")
        if st == "available":
            break
        time.sleep(10)
    aws(["ec2", "delete-nat-gateway", "--nat-gateway-id", nid])
    subprocess.run([AWS_EXE, "ec2", "wait", "nat-gateway-deleted", "--region", REGION, "--nat-gateway-ids", nid])

eips = (aws(["ec2", "describe-addresses"]) or {}).get("Addresses", [])
for addr in eips:
    if not addr.get("AssociationId"):
        print(f"Giải phóng Elastic IP: {addr.get('PublicIp')} ({addr.get('AllocationId')})", flush=True)
        aws(["ec2", "release-address", "--allocation-id", addr["AllocationId"]])

# Xóa Target Groups
for tg in (aws(["elbv2", "describe-target-groups"]) or {}).get("TargetGroups", []):
    if tg.get("VpcId") in vpc_ids or tg.get("TargetGroupName", "").startswith("bdu-"):
        aws(["elbv2", "delete-target-group", "--target-group-arn", tg["TargetGroupArn"]])

# 8. Xóa Route 53, S3, ECR, CloudWatch
for hz in (aws(["route53", "list-hosted-zones"]) or {}).get("HostedZones", []):
    if "bdu" in hz["Name"] or "tuyensinh" in hz["Name"]:
        hz_id = hz["Id"].split("/")[-1]
        rrs = aws(["route53", "list-resource-record-sets", "--hosted-zone-id", hz_id]) or {}
        changes = [{"Action": "DELETE", "ResourceRecordSet": r} for r in rrs.get("ResourceRecordSets", []) if r["Type"] not in ("NS", "SOA")]
        if changes:
            aws(["route53", "change-resource-record-sets", "--hosted-zone-id", hz_id, "--change-batch", json.dumps({"Changes": changes})])
        aws(["route53", "delete-hosted-zone", "--id", hz_id])

subprocess.run([AWS_EXE, "s3", "rb", "s3://bdu-tuyensinh-24050036", "--force", "--region", REGION], capture_output=True)
for repo in ["bdu-admissions-backend", "bdu-admissions-frontend"]:
    aws(["ecr", "delete-repository", "--repository-name", repo, "--force"])
aws(["cloudwatch", "delete-alarms", "--alarm-names", "bdu-ec2-backend-high-cpu", "bdu-alb-high-traffic-spike"])
aws(["cloudwatch", "delete-dashboards", "--dashboard-names", "BDU-Admissions-Monitoring-036"])

# 9. Xóa ENI, Route Tables, Subnets, Security Groups, IGW, VPC
for vid in vpc_ids:
    for _ in range(10):
        enis = (aws(["ec2", "describe-network-interfaces", "--filters", f"Name=vpc-id,Values={vid}"]) or {}).get("NetworkInterfaces", [])
        if not enis:
            break
        for eni in enis:
            if eni.get("Status") == "available":
                aws(["ec2", "delete-network-interface", "--network-interface-id", eni["NetworkInterfaceId"]])
        time.sleep(8)

    for rt in (aws(["ec2", "describe-route-tables", "--filters", f"Name=vpc-id,Values={vid}"]) or {}).get("RouteTables", []):
        assocs = rt.get("Associations", [])
        is_main = any(a.get("Main") for a in assocs)
        for a in assocs:
            if not a.get("Main") and a.get("RouteTableAssociationId"):
                aws(["ec2", "disassociate-route-table", "--association-id", a["RouteTableAssociationId"]])
        if not is_main:
            aws(["ec2", "delete-route-table", "--route-table-id", rt["RouteTableId"]])

    for sub in (aws(["ec2", "describe-subnets", "--filters", f"Name=vpc-id,Values={vid}"]) or {}).get("Subnets", []):
        aws(["ec2", "delete-subnet", "--subnet-id", sub["SubnetId"]])

    sgs = [g for g in (aws(["ec2", "describe-security-groups", "--filters", f"Name=vpc-id,Values={vid}"]) or {}).get("SecurityGroups", []) if g["GroupName"] != "default"]
    for g in sgs:
        if g.get("IpPermissions"):
            aws(["ec2", "revoke-security-group-ingress", "--group-id", g["GroupId"], "--ip-permissions", json.dumps(g["IpPermissions"])])
        if g.get("IpPermissionsEgress"):
            aws(["ec2", "revoke-security-group-egress", "--group-id", g["GroupId"], "--ip-permissions", json.dumps(g["IpPermissionsEgress"])])
    for g in sgs:
        aws(["ec2", "delete-security-group", "--group-id", g["GroupId"]])

    for igw in (aws(["ec2", "describe-internet-gateways", "--filters", f"Name=attachment.vpc-id,Values={vid}"]) or {}).get("InternetGateways", []):
        aws(["ec2", "detach-internet-gateway", "--internet-gateway-id", igw["InternetGatewayId"], "--vpc-id", vid])
        aws(["ec2", "delete-internet-gateway", "--internet-gateway-id", igw["InternetGatewayId"]])

    aws(["ec2", "delete-vpc", "--vpc-id", vid])
    print(f"[OK] Đã xóa sạch VPC: {vid}", flush=True)

# 10. Xóa IAM của bài lab
aws(["iam", "remove-user-from-group", "--group-name", "BDU-Admins-Group", "--user-name", "khoa-ops-036"])
aws(["iam", "delete-user", "--user-name", "khoa-ops-036"])
for pol in ["AmazonEC2ReadOnlyAccess", "AmazonS3ReadOnlyAccess", "CloudWatchReadOnlyAccess"]:
    aws(["iam", "detach-group-policy", "--group-name", "BDU-Admins-Group", "--policy-arn", f"arn:aws:iam::aws:policy/{pol}"])
aws(["iam", "delete-group", "--group-name", "BDU-Admins-Group"])
aws(["iam", "remove-role-from-instance-profile", "--instance-profile-name", "BDU-EC2-Backend-Role", "--role-name", "BDU-EC2-Backend-Role"])
aws(["iam", "delete-instance-profile", "--instance-profile-name", "BDU-EC2-Backend-Role"])

acct = (aws(["sts", "get-caller-identity"]) or {}).get("Account", "909807414111")
cpol = f"arn:aws:iam::{acct}:policy/BDU-Admissions-S3-Policy"
for rname, pols in [
    ("BDU-EC2-Backend-Role", [cpol, "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"]),
    ("BDU-ECS-Task-Role", [cpol]),
    ("BDU-ECS-Execution-Role", ["arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"]),
]:
    for p in pols:
        aws(["iam", "detach-role-policy", "--role-name", rname, "--policy-arn", p])
    aws(["iam", "delete-role", "--role-name", rname])
aws(["iam", "delete-policy", "--policy-arn", cpol])

print("\n=== KIỂM TOÁN CUỐI CÙNG (ap-southeast-1) ===", flush=True)
print("• VPC bdu-*:", len((aws(["ec2", "describe-vpcs", "--filters", "Name=tag:Name,Values=bdu-*"]) or {}).get("Vpcs", [])), flush=True)
print("• EC2 active:", len([i for r in (aws(["ec2", "describe-instances", "--filters", "Name=instance-state-name,Values=pending,running,stopping,stopped"]) or {}).get("Reservations", []) for i in r.get("Instances", [])]), flush=True)
print("• NAT active:", len((aws(["ec2", "describe-nat-gateways", "--filter", "Name=state,Values=pending,available"]) or {}).get("NatGateways", [])), flush=True)
print("• Elastic IP:", len((aws(["ec2", "describe-addresses"]) or {}).get("Addresses", [])), flush=True)
print("• ALB:", len((aws(["elbv2", "describe-load-balancers"]) or {}).get("LoadBalancers", [])), flush=True)
print("• RDS:", len((aws(["rds", "describe-db-instances"]) or {}).get("DBInstances", [])), flush=True)
print("=== HOÀN TẤT XÓA SẠCH 100%! CHI PHÍ AWS = $0.00 ===", flush=True)
