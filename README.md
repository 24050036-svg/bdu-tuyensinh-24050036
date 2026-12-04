# Hệ Thống Web Tuyển Sinh Trường Đại Học Bình Dương (BDU) – AWS 3-Tier

* **Học phần:** Điện toán đám mây (`INF1003`)
* **Sinh viên thực hiện:** Nguyễn Trương Anh Khoa – **MSSV:** `24050036` – **Lớp:** `27TH01`
* **Mã cá nhân:** `036` – **Dải mạng VPC:** `10.36.0.0/16`
* **Nguồn gốc phát triển:** Nâng cấp và mở rộng nghiệp vụ Tuyển sinh Đại học từ kiến trúc mẫu 3-Tier FastAPI + Nginx + MySQL + Amazon S3.

---

## 1. Kiến trúc & Chức năng chính
Ứng dụng được thiết kế tách biệt hoàn toàn **3 tầng (3-Tier)** kết hợp **Amazon S3**:

1. **Presentation Tier (`frontend/`):**
   * Phục vụ giao diện bằng **Nginx (`nginx:1.27-alpine`)** tại cổng `80`.
   * Endpoint kiểm tra sức khỏe cho **Internet-facing ALB**: `GET /health` (`200 OK`, kèm header `X-Frontend-Host`).
   * Tự động nhận diện `DNS_RESOLVER` từ `/etc/resolv.conf` (tương thích cả Docker Compose `127.0.0.11` và AWS VPC `10.36.0.2` / `169.254.169.253`) để reverse proxy `/api/` sang **Internal ALB**.
2. **Application Tier (`backend/`):**
   * Xây dựng bằng **Python FastAPI + SQLAlchemy + Boto3** tại cổng `8000`.
   * Endpoint kiểm tra sức khỏe cho **Internal ALB**: `GET /api/health` (`200 OK`, kèm `backend_host`, trạng thái kết nối RDS & S3).
   * Đáp ứng đủ **05 nhóm chức năng theo đề thi (Câu 1a.3)**:
     1. **Đăng ký xét tuyển** (`POST /api/applications` – kèm upload PDF/Ảnh học bạ, CCCD lên S3).
     2. **Quản lý & xét duyệt hồ sơ** (`GET/PATCH/DELETE /api/applications` – lọc, sửa thông tin, duyệt trạng thái, xóa hồ sơ & thu hồi file S3).
     3. **Tải lên / thay thế & truy xuất tài liệu S3** (`POST /api/applications/{id}/document`, `GET /api/documents` sinh **Presigned URL `s3v4`** qua **IAM Role**, không lưu cứng Access Key).
     4. **Tra cứu kết quả xét tuyển** (`GET /api/lookup?q=<CCCD_hoặc_Mã_HS>`).
     5. **Thống kê tuyển sinh** (`GET /api/stats` – tổng hợp theo trạng thái, ngành đăng ký, phương thức và điểm).
3. **Data Tier (`db/init.sql` + Amazon RDS MySQL + Amazon S3):**
   * Tự động khởi tạo database `bdu_admissions`, bảng `applications` và dữ liệu mẫu ban đầu khi Backend kết nối lần đầu.

---

## 2. Chạy thử nhanh ở máy Local (Docker Compose)
```powershell
cd INF1003_CK_27TH01_24050036\source-code
docker compose up -d --build
```
* Mở trình duyệt tại: `http://localhost:8080`
* API Docs (Swagger UI): `http://localhost:8000/docs`
* Dừng hệ thống: `docker compose down`

---

## 3. Triển khai trên AWS theo 2 phương án

### A. Hạ tầng dùng chung (`VPC 10.36.0.0/16` – Region `ap-southeast-1`)
| Tầng Subnet | AZ `ap-southeast-1a` | AZ `ap-southeast-1b` | Route ra Internet | Thành phần đặt bên trong |
| :--- | :--- | :--- | :--- | :--- |
| **Public Subnet** | `10.36.1.0/24` | `10.36.2.0/24` | `0.0.0.0/0 -> IGW` | Internet-facing ALB, NAT Gateway |
| **Private Frontend** | `10.36.11.0/24` | `10.36.12.0/24` | `0.0.0.0/0 -> NAT GW` | EC2 Frontend / ECS Frontend Tasks |
| **Private Backend** | `10.36.21.0/24` | `10.36.22.0/24` | `0.0.0.0/0 -> NAT GW` | Internal ALB, EC2 Backend / ECS Backend Tasks |
| **Private Database** | `10.36.31.0/24` | `10.36.32.0/24` | Chỉ `10.36.0.0/16 -> local` | Amazon RDS MySQL |

### B. Phương án 1: Amazon EC2 + Launch Template + Auto Scaling Group
1. Đẩy thư mục `source-code` lên GitHub repository của bạn.
2. Tạo IAM Role gắn policy trong `aws-deploy/iam-s3-policy.json` + `AmazonSSMManagedInstanceCore`, gắn vào Instance Profile của Backend.
3. Tạo Launch Template Backend (Amazon Linux 2023) dùng script `aws-deploy/ec2-userdata-backend.sh` (điền `REPO_URL`, `DB_HOST`, `DB_PASSWORD`, `S3_BUCKET`). Health check Target Group Backend: cổng `8000`, đường dẫn `/api/health`.
4. Tạo Launch Template Frontend dùng script `aws-deploy/ec2-userdata-frontend.sh` (điền `REPO_URL` và DNS của Internal ALB vào `BACKEND_URL`). Health check Target Group Frontend: cổng `80`, đường dẫn `/health`.

### C. Phương án 2: Docker + Amazon ECR + Amazon ECS (Fargate)
```bash
# Đăng nhập ECR (thay <ACCOUNT_ID>)
aws ecr get-login-password --region ap-southeast-1 | docker login --username AWS --password-stdin <ACCOUNT_ID>.dkr.ecr.ap-southeast-1.amazonaws.com

# Build & Push Backend
docker build -t bdu-backend ./backend
docker tag bdu-backend:latest <ACCOUNT_ID>.dkr.ecr.ap-southeast-1.amazonaws.com/bdu-backend:latest
docker push <ACCOUNT_ID>.dkr.ecr.ap-southeast-1.amazonaws.com/bdu-backend:latest

# Build & Push Frontend
docker build -t bdu-frontend ./frontend
docker tag bdu-frontend:latest <ACCOUNT_ID>.dkr.ecr.ap-southeast-1.amazonaws.com/bdu-frontend:latest
docker push <ACCOUNT_ID>.dkr.ecr.ap-southeast-1.amazonaws.com/bdu-frontend:latest
```
* Cấu hình biến môi trường Task Definition Backend: `DB_HOST`, `DB_PORT=3306`, `DB_NAME=bdu_admissions`, `DB_USER`, `DB_PASSWORD`, `S3_BUCKET=bdu-tuyensinh-24050036`, `S3_PREFIX=ho-so/`, `AWS_REGION=ap-southeast-1`.
* Cấu hình biến môi trường Task Definition Frontend: `BACKEND_URL=http://<DNS-Internal-ALB>:8000`.

---

## 4. Kiểm thử Load Balancing & Auto Scaling
```powershell
python load_test.py <ten-mien-hoac-dns-alb> --threads 150 --minutes 10
```
Công cụ sẽ in ra thông lượng `req/s`, độ trễ trung bình `ms` và số lượng `FE nodes` / `BE nodes` đang chia tải thực tế.
