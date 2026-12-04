SET NAMES utf8mb4;

CREATE DATABASE IF NOT EXISTS bdu_admissions
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;

USE bdu_admissions;

CREATE TABLE IF NOT EXISTS applications (
  id INT AUTO_INCREMENT PRIMARY KEY,
  app_code VARCHAR(32) NOT NULL UNIQUE,
  full_name VARCHAR(120) NOT NULL,
  cccd VARCHAR(20) NOT NULL,
  email VARCHAR(120) NOT NULL,
  phone VARCHAR(20) NOT NULL,
  major VARCHAR(120) NOT NULL,
  admission_method VARCHAR(80) NOT NULL,
  score DECIMAL(5,2) NOT NULL,
  status VARCHAR(32) NOT NULL DEFAULT 'pending',
  notes VARCHAR(500) NULL,
  document_key VARCHAR(512) NULL,
  document_name VARCHAR(255) NULL,
  document_type VARCHAR(100) NULL,
  created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  INDEX idx_cccd (cccd),
  INDEX idx_status (status),
  INDEX idx_major (major)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

INSERT INTO applications (
  app_code, full_name, cccd, email, phone, major, admission_method, score, status, notes
) VALUES
  ('BDU2026-0001', 'Nguyễn Văn An', '074208001234', 'an.nv@example.com', '0901234567', 'Công nghệ thông tin', 'Xét học bạ THPT', 26.50, 'admitted', 'Đủ điều kiện trúng tuyển sớm'),
  ('BDU2026-0002', 'Trần Thị Bình', '074308005678', 'binh.tt@example.com', '0912345678', 'Logistics và Quản lý chuỗi cung ứng', 'Xét điểm thi Tốt nghiệp THPT', 23.75, 'verified', 'Đã đối chiếu học bạ'),
  ('BDU2026-0003', 'Lê Hoàng Minh', '079208009876', 'minh.lh@example.com', '0987654321', 'Trí tuệ nhân tạo và Khoa học dữ liệu', 'Xét điểm ĐGNL ĐHQG-HCM', 25.00, 'pending', 'Chờ kiểm tra minh chứng đính kèm')
ON DUPLICATE KEY UPDATE full_name = VALUES(full_name);
