"""
Backend API - Hệ thống Web Tuyển sinh Trường Đại học Bình Dương (BDU)
Kiến trúc 3-Tier trên AWS (EC2 / ECS + RDS MySQL + Amazon S3)
Phát triển và nâng cấp dựa trên nền tảng FastAPI + SQLAlchemy + Boto3.
"""
import os
import re
import socket
import time
import uuid
from datetime import datetime
from typing import Dict, List, Optional

from dotenv import load_dotenv
from fastapi import Depends, FastAPI, File, Form, HTTPException, Query, Response, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import Column, DateTime, Float, Integer, String, create_engine, func, inspect, or_, text
from sqlalchemy.exc import OperationalError
from sqlalchemy.orm import Session, declarative_base, sessionmaker

# Đọc backend/.env khi chạy trực tiếp trên EC2 hoặc local (không ghi đè biến môi trường đã truyền từ ECS/Docker).
load_dotenv(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".env"))

DB_USER = os.getenv("DB_USER", "root")
DB_PASSWORD = os.getenv("DB_PASSWORD", "123456")
DB_HOST = os.getenv("DB_HOST", "127.0.0.1")
DB_PORT = os.getenv("DB_PORT", "3306")
DB_NAME = os.getenv("DB_NAME", "bdu_admissions")

# Cấu hình Amazon S3 lưu trữ hồ sơ / tài liệu minh chứng (học bạ, CCCD, chứng chỉ).
# Quyền truy cập S3 được cấp qua IAM Role (EC2 Instance Profile hoặc ECS Task Role), không hardcode Access Key.
S3_BUCKET = os.getenv("S3_BUCKET", "").strip()
S3_PREFIX = os.getenv("S3_PREFIX", "ho-so/").strip()
if S3_PREFIX and not S3_PREFIX.endswith("/"):
    S3_PREFIX += "/"
AWS_REGION = os.getenv("AWS_REGION", "ap-southeast-1").strip()
S3_ENDPOINT_URL = os.getenv("S3_ENDPOINT_URL") or f"https://s3.{AWS_REGION}.amazonaws.com"

HOSTNAME = socket.gethostname()

# Cho phép đính kèm ảnh chụp hoặc file PDF hồ sơ (tối đa 10 MB).
ALLOWED_DOC_TYPES = {
    "image/png": ".png",
    "image/jpeg": ".jpg",
    "image/webp": ".webp",
    "image/gif": ".gif",
    "application/pdf": ".pdf",
}
ALLOWED_EXTENSIONS = tuple(ALLOWED_DOC_TYPES.values()) + (".jpeg",)
MAX_DOC_BYTES = 10 * 1024 * 1024

VALID_STATUSES = {
    "pending": "Chờ xét duyệt",
    "verified": "Hồ sơ hợp lệ",
    "supplement": "Cần bổ sung",
    "admitted": "Trúng tuyển",
    "rejected": "Không đạt",
}

DATABASE_URL = f"mysql+pymysql://{DB_USER}:{DB_PASSWORD}@{DB_HOST}:{DB_PORT}/{DB_NAME}?charset=utf8mb4"

engine = create_engine(DATABASE_URL, pool_pre_ping=True, pool_recycle=300)
SessionLocal = sessionmaker(bind=engine, autoflush=False, autocommit=False)
Base = declarative_base()


class Application(Base):
    __tablename__ = "applications"

    id = Column(Integer, primary_key=True, index=True, autoincrement=True)
    app_code = Column(String(32), nullable=False, unique=True, index=True)
    full_name = Column(String(120), nullable=False)
    cccd = Column(String(20), nullable=False, index=True)
    email = Column(String(120), nullable=False)
    phone = Column(String(20), nullable=False)
    major = Column(String(120), nullable=False, index=True)
    admission_method = Column(String(80), nullable=False)
    score = Column(Float, nullable=False)
    status = Column(String(32), nullable=False, default="pending", index=True)
    notes = Column(String(500), nullable=True)
    document_key = Column(String(512), nullable=True)
    document_name = Column(String(255), nullable=True)
    document_type = Column(String(100), nullable=True)
    created_at = Column(DateTime, nullable=False, server_default=func.now())
    updated_at = Column(
        DateTime,
        nullable=False,
        server_default=func.now(),
        onupdate=func.now(),
    )


class ApplicationUpdate(BaseModel):
    full_name: Optional[str] = Field(default=None, min_length=2, max_length=120)
    cccd: Optional[str] = Field(default=None, min_length=9, max_length=20)
    email: Optional[str] = Field(default=None, min_length=5, max_length=120)
    phone: Optional[str] = Field(default=None, min_length=8, max_length=20)
    major: Optional[str] = Field(default=None, min_length=2, max_length=120)
    admission_method: Optional[str] = Field(default=None, min_length=2, max_length=80)
    score: Optional[float] = Field(default=None, ge=0.0, le=30.0)
    status: Optional[str] = Field(default=None)
    notes: Optional[str] = Field(default=None, max_length=500)


class ApplicationOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: int
    app_code: str
    full_name: str
    cccd: str
    email: str
    phone: str
    major: str
    admission_method: str
    score: float
    status: str
    notes: Optional[str] = None
    document_key: Optional[str] = None
    document_name: Optional[str] = None
    document_type: Optional[str] = None
    document_url: Optional[str] = None
    created_at: datetime
    updated_at: Optional[datetime] = None


def ensure_database() -> None:
    """Tự động tạo database trên RDS MySQL nếu chưa tồn tại."""
    server = create_engine(
        f"mysql+pymysql://{DB_USER}:{DB_PASSWORD}@{DB_HOST}:{DB_PORT}/?charset=utf8mb4"
    )
    safe_name = DB_NAME.replace("`", "``")
    try:
        with server.begin() as conn:
            conn.execute(
                text(f"CREATE DATABASE IF NOT EXISTS `{safe_name}` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci")
            )
    except OperationalError as exc:
        if exc.orig and exc.orig.args and exc.orig.args[0] == 1044:
            print(f"User {DB_USER} không có quyền CREATE DATABASE, sử dụng DB '{DB_NAME}' tạo sẵn.")
        else:
            raise
    finally:
        server.dispose()


def seed_sample_if_empty() -> None:
    """Tạo dữ liệu mẫu ban đầu nếu bảng hoàn toàn trống để thuận tiện kiểm thử ngay sau khi triển khai."""
    with SessionLocal() as db:
        if db.query(Application).count() > 0:
            return
        samples = [
            Application(
                app_code="BDU2026-0001",
                full_name="Nguyễn Văn An",
                cccd="074208001234",
                email="an.nv@example.com",
                phone="0901234567",
                major="Công nghệ thông tin",
                admission_method="Xét học bạ THPT",
                score=26.5,
                status="admitted",
                notes="Đủ điều kiện trúng tuyển sớm đợt 1",
            ),
            Application(
                app_code="BDU2026-0002",
                full_name="Trần Thị Bình",
                cccd="074308005678",
                email="binh.tt@example.com",
                phone="0912345678",
                major="Logistics và Quản lý chuỗi cung ứng",
                admission_method="Xét điểm thi Tốt nghiệp THPT",
                score=23.75,
                status="verified",
                notes="Đã kiểm tra thông tin hồ sơ",
            ),
            Application(
                app_code="BDU2026-0003",
                full_name="Lê Hoàng Minh",
                cccd="079208009876",
                email="minh.lh@example.com",
                phone="0987654321",
                major="Trí tuệ nhân tạo và Khoa học dữ liệu",
                admission_method="Xét điểm ĐGNL ĐHQG-HCM",
                score=25.0,
                status="pending",
                notes="Chờ bổ sung bản sao học bạ trên S3",
            ),
        ]
        db.add_all(samples)
        db.commit()


def init_db(retries: int = 30, delay: float = 2.0) -> None:
    """Chờ MySQL/RDS sẵn sàng và khởi tạo bảng."""
    for attempt in range(1, retries + 1):
        try:
            ensure_database()
            Base.metadata.create_all(bind=engine)
            cols = {c["name"] for c in inspect(engine).get_columns("applications")}
            with engine.begin() as conn:
                if "document_name" not in cols:
                    conn.execute(text("ALTER TABLE applications ADD COLUMN document_name VARCHAR(255) NULL"))
                if "document_type" not in cols:
                    conn.execute(text("ALTER TABLE applications ADD COLUMN document_type VARCHAR(100) NULL"))
            seed_sample_if_empty()
            print(f"[{HOSTNAME}] Đã kết nối MySQL thành công tại {DB_HOST}:{DB_PORT}/{DB_NAME}.")
            return
        except OperationalError as exc:
            print(f"[{attempt}/{retries}] Đang chờ kết nối MySQL ({DB_HOST}:{DB_PORT}): {exc.orig}")
            time.sleep(delay)
    raise RuntimeError("Không thể kết nối tới MySQL/RDS. Vui lòng kiểm tra Security Group và biến môi trường.")


init_db()

app = FastAPI(
    title="BDU Admissions API",
    description="API Hệ thống Tuyển sinh Trường Đại học Bình Dương (3-Tier AWS EC2/ECS + RDS + S3)",
    version="1.0.0",
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.middleware("http")
async def attach_instance_header(request, call_next):
    response = await call_next(request)
    response.headers["X-Backend-Host"] = HOSTNAME
    return response


def get_db():
    db = SessionLocal()
    try:
        yield db
    finally:
        db.close()


_s3 = None


def s3_client():
    """Khởi tạo S3 client dùng IAM Role (EC2 Instance Profile / ECS Task Role)."""
    global _s3
    if _s3 is None:
        import boto3
        from botocore.config import Config

        _s3 = boto3.client(
            "s3",
            region_name=AWS_REGION,
            endpoint_url=S3_ENDPOINT_URL,
            config=Config(signature_version="s3v4"),
        )
    return _s3


def make_presigned_url(key: Optional[str]) -> Optional[str]:
    if not key or not S3_BUCKET:
        return None
    try:
        return s3_client().generate_presigned_url(
            "get_object",
            Params={"Bucket": S3_BUCKET, "Key": key},
            ExpiresIn=3600,
        )
    except Exception as exc:
        print(f"Lỗi tạo presigned URL cho {key}: {exc}")
        return None


def serialize_app(row: Application) -> ApplicationOut:
    out = ApplicationOut.model_validate(row)
    out.document_url = make_presigned_url(row.document_key)
    return out


def upload_document_to_s3(doc: UploadFile, app_code: str) -> tuple[str, str, str]:
    """Tải tài liệu minh chứng (Ảnh hoặc PDF) lên Amazon S3, trả về (key, safe_filename, content_type)."""
    if not S3_BUCKET:
        raise HTTPException(
            status_code=400,
            detail="Chưa cấu hình biến môi trường S3_BUCKET trên Backend nên không thể tải tài liệu lên S3.",
        )
    content_type = (doc.content_type or "").lower()
    ext = ALLOWED_DOC_TYPES.get(content_type)
    if ext is None:
        raise HTTPException(
            status_code=400,
            detail="Định dạng không hỗ trợ. Chỉ nhận file PDF, PNG, JPG, WEBP hoặc GIF.",
        )
    data = doc.file.read(MAX_DOC_BYTES + 1)
    if len(data) > MAX_DOC_BYTES:
        raise HTTPException(status_code=413, detail="Tài liệu vượt quá dung lượng tối đa 10 MB.")
    if not data:
        raise HTTPException(status_code=400, detail="Tập tin tải lên bị rỗng.")

    orig_name = os.path.basename(doc.filename or f"minh-chung{ext}")
    clean_name = re.sub(r"[^a-zA-Z0-9._-]", "_", orig_name)[:120] or f"minh-chung{ext}"
    key = f"{S3_PREFIX}{app_code}_{uuid.uuid4().hex[:8]}_{clean_name}"
    if not key.lower().endswith(ALLOWED_EXTENSIONS):
        key += ext

    try:
        s3_client().put_object(
            Bucket=S3_BUCKET,
            Key=key,
            Body=data,
            ContentType=content_type,
        )
    except Exception as exc:
        raise HTTPException(
            status_code=502,
            detail=f"Không thể ghi tệp lên Amazon S3 ({S3_BUCKET}): {exc}",
        ) from exc

    return key, orig_name[:255], content_type


def delete_s3_key_quietly(key: Optional[str]) -> None:
    if not key or not S3_BUCKET:
        return
    try:
        s3_client().delete_object(Bucket=S3_BUCKET, Key=key)
    except Exception as exc:
        print(f"Không xoá được tệp {key} trên S3: {exc}")


def validate_cccd_and_phone(cccd: str, phone: str) -> tuple[str, str]:
    cccd_clean = re.sub(r"\s+", "", cccd)
    if not re.fullmatch(r"\d{9,12}", cccd_clean):
        raise HTTPException(status_code=422, detail="Số CCCD/CMND phải gồm từ 9 đến 12 chữ số.")
    phone_clean = re.sub(r"[\s.-]+", "", phone)
    if not re.fullmatch(r"\+?\d{9,15}", phone_clean):
        raise HTTPException(status_code=422, detail="Số điện thoại không hợp lệ (9–15 chữ số).")
    return cccd_clean, phone_clean


def generate_next_code(db: Session) -> str:
    max_id = db.query(func.max(Application.id)).scalar() or 0
    for seq in range(max_id + 1, max_id + 100):
        candidate = f"BDU2026-{seq:04d}"
        if not db.query(Application.id).filter(Application.app_code == candidate).first():
            return candidate
    return f"BDU2026-{uuid.uuid4().hex[:6].upper()}"


# ==================== 1. HEALTH CHECK & HẠ TẦNG ====================
@app.get("/api/health")
def health(response: Response, db: Session = Depends(get_db)):
    """Endpoint kiểm tra sức khỏe cho Internal ALB Target Group & hiển thị thông tin node xử lý."""
    try:
        db.execute(text("SELECT 1"))
        db_ok = True
    except Exception:
        db_ok = False
        response.status_code = 503

    return {
        "status": "ok" if db_ok else "degraded",
        "service": "bdu-admissions-backend",
        "backend_host": HOSTNAME,
        "db_connected": db_ok,
        "s3_configured": bool(S3_BUCKET),
        "s3_bucket": S3_BUCKET or None,
        "aws_region": AWS_REGION,
        "timestamp": datetime.utcnow().isoformat() + "Z",
    }


# ==================== 2. ĐĂNG KÝ & QUẢN LÝ HỒ SƠ ====================
@app.get("/api/applications", response_model=List[ApplicationOut])
def list_applications(
    status: Optional[str] = Query(default=None),
    major: Optional[str] = Query(default=None),
    q: Optional[str] = Query(default=None),
    db: Session = Depends(get_db),
):
    query = db.query(Application)
    if status:
        query = query.filter(Application.status == status)
    if major:
        query = query.filter(Application.major == major)
    if q and q.strip():
        kw = f"%{q.strip()}%"
        query = query.filter(
            or_(
                Application.app_code.ilike(kw),
                Application.full_name.ilike(kw),
                Application.cccd.ilike(kw),
                Application.phone.ilike(kw),
            )
        )
    rows = query.order_by(Application.id.desc()).all()
    return [serialize_app(r) for r in rows]


@app.post("/api/applications", response_model=ApplicationOut, status_code=201)
def create_application(
    full_name: str = Form(..., min_length=2, max_length=120),
    cccd: str = Form(..., min_length=9, max_length=20),
    email: str = Form(..., min_length=5, max_length=120),
    phone: str = Form(..., min_length=8, max_length=20),
    major: str = Form(..., min_length=2, max_length=120),
    admission_method: str = Form(..., min_length=2, max_length=80),
    score: float = Form(..., ge=0.0, le=30.0),
    notes: Optional[str] = Form(default=None),
    document: Optional[UploadFile] = File(default=None),
    db: Session = Depends(get_db),
):
    """Đăng ký hồ sơ xét tuyển mới (multipart/form-data), hỗ trợ tải tài liệu minh chứng lên S3."""
    full_name = full_name.strip()
    email = email.strip()
    major = major.strip()
    admission_method = admission_method.strip()
    cccd_clean, phone_clean = validate_cccd_and_phone(cccd, phone)

    app_code = generate_next_code(db)
    doc_key = doc_name = doc_type = None
    if document is not None and document.filename:
        doc_key, doc_name, doc_type = upload_document_to_s3(document, app_code)

    row = Application(
        app_code=app_code,
        full_name=full_name,
        cccd=cccd_clean,
        email=email,
        phone=phone_clean,
        major=major,
        admission_method=admission_method,
        score=round(score, 2),
        status="pending",
        notes=notes.strip() if notes else None,
        document_key=doc_key,
        document_name=doc_name,
        document_type=doc_type,
    )
    db.add(row)
    db.commit()
    db.refresh(row)
    return serialize_app(row)


@app.patch("/api/applications/{app_id}", response_model=ApplicationOut)
def update_application(app_id: int, payload: ApplicationUpdate, db: Session = Depends(get_db)):
    """Cập nhật thông tin thí sinh hoặc duyệt trạng thái hồ sơ."""
    row = db.get(Application, app_id)
    if row is None:
        raise HTTPException(status_code=404, detail="Không tìm thấy hồ sơ xét tuyển.")

    if payload.status is not None and payload.status not in VALID_STATUSES:
        raise HTTPException(status_code=422, detail=f"Trạng thái không hợp lệ: {payload.status}")

    if payload.cccd is not None or payload.phone is not None:
        cccd_clean, phone_clean = validate_cccd_and_phone(
            payload.cccd if payload.cccd is not None else row.cccd,
            payload.phone if payload.phone is not None else row.phone,
        )
        row.cccd = cccd_clean
        row.phone = phone_clean

    if payload.full_name is not None:
        row.full_name = payload.full_name.strip()
    if payload.email is not None:
        row.email = payload.email.strip()
    if payload.major is not None:
        row.major = payload.major.strip()
    if payload.admission_method is not None:
        row.admission_method = payload.admission_method.strip()
    if payload.score is not None:
        row.score = round(payload.score, 2)
    if payload.status is not None:
        row.status = payload.status
    if payload.notes is not None:
        row.notes = payload.notes.strip() or None

    db.commit()
    db.refresh(row)
    return serialize_app(row)


@app.post("/api/applications/{app_id}/document", response_model=ApplicationOut)
def upload_or_replace_document(
    app_id: int,
    document: UploadFile = File(...),
    db: Session = Depends(get_db),
):
    """Tải bổ sung hoặc thay thế tài liệu đính kèm trên S3 cho hồ sơ đã đăng ký."""
    row = db.get(Application, app_id)
    if row is None:
        raise HTTPException(status_code=404, detail="Không tìm thấy hồ sơ xét tuyển.")

    old_key = row.document_key
    new_key, new_name, new_type = upload_document_to_s3(document, row.app_code)
    row.document_key = new_key
    row.document_name = new_name
    row.document_type = new_type
    db.commit()
    db.refresh(row)

    if old_key and old_key != new_key:
        delete_s3_key_quietly(old_key)

    return serialize_app(row)


@app.delete("/api/applications/{app_id}", status_code=204)
def delete_application(app_id: int, db: Session = Depends(get_db)):
    """Xóa hồ sơ xét tuyển và thu hồi tài liệu trên Amazon S3 (nếu có)."""
    row = db.get(Application, app_id)
    if row is None:
        raise HTTPException(status_code=404, detail="Không tìm thấy hồ sơ xét tuyển.")
    old_key = row.document_key
    db.delete(row)
    db.commit()
    delete_s3_key_quietly(old_key)


# ==================== 3. TRA CỨU KẾT QUẢ TUYỂN SINH ====================
@app.get("/api/lookup", response_model=List[ApplicationOut])
def lookup_applications(
    q: str = Query(..., min_length=3, description="Số CCCD hoặc Mã hồ sơ (vd: 074208001234 hoặc BDU2026-0001)"),
    db: Session = Depends(get_db),
):
    """Tra cứu kết quả xét tuyển dành cho thí sinh theo đúng CCCD hoặc Mã hồ sơ."""
    keyword = q.strip()
    rows = (
        db.query(Application)
        .filter(
            or_(
                func.lower(Application.app_code) == keyword.lower(),
                Application.cccd == keyword,
            )
        )
        .order_by(Application.id.desc())
        .all()
    )
    return [serialize_app(r) for r in rows]


# ==================== 4. QUẢN LÝ KHO TÀI LIỆU S3 ====================
@app.get("/api/documents")
def list_s3_documents():
    """Liệt kê trực tiếp các tài liệu hồ sơ đang lưu trong Amazon S3 kèm Presigned URL."""
    if not S3_BUCKET:
        return []
    s3 = s3_client()
    items = []
    try:
        paginator = s3.get_paginator("list_objects_v2")
        for page in paginator.paginate(Bucket=S3_BUCKET, Prefix=S3_PREFIX):
            for obj in page.get("Contents", []):
                key = obj["Key"]
                if key.endswith("/") or not key.lower().endswith(ALLOWED_EXTENSIONS):
                    continue
                name = key.rsplit("/", 1)[-1]
                is_pdf = key.lower().endswith(".pdf")
                items.append(
                    {
                        "key": key,
                        "name": name,
                        "size_kb": round(obj.get("Size", 0) / 1024, 1),
                        "kind": "pdf" if is_pdf else "image",
                        "last_modified": obj.get("LastModified").isoformat() if obj.get("LastModified") else None,
                        "url": s3.generate_presigned_url(
                            "get_object",
                            Params={"Bucket": S3_BUCKET, "Key": key},
                            ExpiresIn=3600,
                        ),
                    }
                )
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"Không đọc được danh sách tệp từ S3: {exc}") from exc
    return items


# ==================== 5. THỐNG KÊ TUYỂN SINH ====================
@app.get("/api/stats")
def get_statistics(db: Session = Depends(get_db)):
    """Tổng hợp số liệu thống kê hồ sơ theo trạng thái, ngành đăng ký, phương thức và điểm."""
    total = db.query(func.count(Application.id)).scalar() or 0
    with_doc = (
        db.query(func.count(Application.id))
        .filter(Application.document_key.isnot(None), Application.document_key != "")
        .scalar()
        or 0
    )
    avg_score = db.query(func.avg(Application.score)).scalar()
    max_score = db.query(func.max(Application.score)).scalar()

    status_rows = (
        db.query(Application.status, func.count(Application.id))
        .group_by(Application.status)
        .all()
    )
    by_status: Dict[str, int] = {k: 0 for k in VALID_STATUSES}
    for st, cnt in status_rows:
        by_status[st] = cnt

    major_rows = (
        db.query(Application.major, func.count(Application.id), func.avg(Application.score))
        .group_by(Application.major)
        .order_by(func.count(Application.id).desc())
        .all()
    )
    by_major = [
        {
            "major": m,
            "count": cnt,
            "avg_score": round(float(avg_s or 0), 2),
        }
        for m, cnt, avg_s in major_rows
    ]

    method_rows = (
        db.query(Application.admission_method, func.count(Application.id))
        .group_by(Application.admission_method)
        .order_by(func.count(Application.id).desc())
        .all()
    )
    by_method = [{"method": meth, "count": cnt} for meth, cnt in method_rows]

    return {
        "total_applications": total,
        "with_s3_document": with_doc,
        "avg_score": round(float(avg_score or 0), 2),
        "max_score": round(float(max_score or 0), 2),
        "by_status": by_status,
        "by_major": by_major,
        "by_method": by_method,
        "backend_host": HOSTNAME,
    }


if __name__ == "__main__":
    import uvicorn

    uvicorn.run("main:app", host="0.0.0.0", port=int(os.getenv("PORT", "8000")), reload=True)
