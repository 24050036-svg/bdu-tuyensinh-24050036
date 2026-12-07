const API_URL = (window.API_URL || "/api").replace(/\/+$/, "");
const MAX_DOC_BYTES = 10 * 1024 * 1024;

const STATUS_LABELS = {
  pending: "Chờ xét duyệt",
  verified: "Hồ sơ hợp lệ",
  supplement: "Cần bổ sung",
  admitted: "Trúng tuyển",
  rejected: "Không đạt",
};

const $ = (id) => document.getElementById(id);

let applications = [];
let uploadTargetAppId = null;

function showAlert(message, type = "success") {
  const box = $("global-alert");
  if (!message) {
    box.hidden = true;
    box.textContent = "";
    return;
  }
  box.className = `alert ${type}`;
  box.textContent = message;
  box.hidden = false;
  if (type === "success") {
    setTimeout(() => {
      if (box.textContent === message) box.hidden = true;
    }, 5000);
  }
}

async function apiRequest(path, options = {}) {
  const headers = options.body instanceof FormData ? {} : { "Content-Type": "application/json" };
  const res = await fetch(`${API_URL}${path}`, { headers, ...options });
  if (!res.ok) {
    let detail = "";
    try {
      const errBody = await res.json();
      if (typeof errBody.detail === "string") detail = ": " + errBody.detail;
      else if (Array.isArray(errBody.detail)) detail = ": Dữ liệu nhập chưa hợp lệ";
    } catch {}
    throw new Error(`HTTP ${res.status}${detail}`);
  }
  return res.status === 204 ? null : res.json();
}

function el(tag, props = {}, children = []) {
  const node = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === "dataset") Object.assign(node.dataset, v);
    else if (v !== undefined) node[k] = v;
  }
  for (const child of children) {
    if (child !== null && child !== undefined) node.append(child);
  }
  return node;
}

function formatDate(iso) {
  if (!iso) return "";
  const d = new Date(iso);
  return isNaN(d.getTime()) ? iso : d.toLocaleString("vi-VN");
}

// ==================== KIỂM TRA HEALTH & NODE LOAD BALANCING ====================
async function refreshInfraHealth() {
  const feChip = $("chip-fe");
  const beChip = $("chip-be");
  const dbChip = $("chip-db");
  const s3Chip = $("chip-s3");

  try {
    const feRes = await fetch("/health", { cache: "no-store" });
    const feHost = feRes.headers.get("X-Frontend-Host") || location.hostname;
    feChip.className = "chip ok";
    feChip.innerHTML = `FE Node: <strong>${escapeHtml(feHost)}</strong>`;
  } catch {
    feChip.className = "chip warn";
    feChip.innerHTML = `FE Node: <strong>local/static</strong>`;
  }

  try {
    const healthRes = await fetch(`${API_URL}/health`, { cache: "no-store" });
    const data = await healthRes.json();
    beChip.className = "chip ok";
    beChip.innerHTML = `BE Node: <strong>${escapeHtml(data.backend_host || "unknown")}</strong>`;

    dbChip.className = data.db_connected ? "chip ok" : "chip err";
    dbChip.innerHTML = `RDS MySQL: <strong>${data.db_connected ? "Đã kết nối" : "Lỗi kết nối"}</strong>`;

    s3Chip.className = data.s3_configured ? "chip ok" : "chip warn";
    s3Chip.innerHTML = `Amazon S3: <strong>${escapeHtml(data.s3_bucket || "Chưa cấu hình")}</strong>`;
  } catch (err) {
    beChip.className = "chip err";
    beChip.innerHTML = `BE Node: <strong>Mất kết nối</strong>`;
    dbChip.className = "chip err";
    dbChip.innerHTML = `RDS MySQL: <strong>Không xác định</strong>`;
  }
}

function escapeHtml(str) {
  return String(str).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

// ==================== CHUYỂN TAB ====================
document.querySelectorAll(".tab").forEach((btn) => {
  btn.addEventListener("click", () => {
    document.querySelectorAll(".tab").forEach((b) => b.classList.remove("active"));
    document.querySelectorAll(".panel").forEach((p) => p.classList.remove("active"));
    btn.classList.add("active");
    const target = btn.dataset.tab;
    $(target).classList.add("active");

    if (target === "tab-manage") loadApplications();
    if (target === "tab-stats") loadStatsAndS3();
  });
});

$("btn-refresh-health").addEventListener("click", refreshInfraHealth);

// ==================== TAB 1: ĐĂNG KÝ HỒ SƠ ====================
const regDocInput = $("reg-doc");
const regDocClear = $("reg-doc-clear");

function clearRegDoc() {
  regDocInput.value = "";
  $("reg-doc-name").textContent = "Chưa chọn tệp (không bắt buộc khi chưa có S3)";
  regDocClear.hidden = true;
}

regDocInput.addEventListener("change", () => {
  const f = regDocInput.files[0];
  if (!f) return clearRegDoc();
  if (f.size > MAX_DOC_BYTES) {
    clearRegDoc();
    return showAlert("Tệp vượt quá giới hạn 10 MB. Vui lòng chọn tệp nhỏ hơn.", "error");
  }
  $("reg-doc-name").textContent = `${f.name} (${(f.size / 1024).toFixed(1)} KB)`;
  regDocClear.hidden = false;
});

regDocClear.addEventListener("click", clearRegDoc);

$("register-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const fd = new FormData();
  fd.append("full_name", $("reg-name").value.trim());
  fd.append("cccd", $("reg-cccd").value.trim());
  fd.append("phone", $("reg-phone").value.trim());
  fd.append("email", $("reg-email").value.trim());
  fd.append("major", $("reg-major").value);
  fd.append("admission_method", $("reg-method").value);
  fd.append("score", $("reg-score").value);
  fd.append("notes", $("reg-notes").value.trim());
  if (regDocInput.files[0]) {
    fd.append("document", regDocInput.files[0]);
  }

  const submitBtn = $("btn-submit-reg");
  submitBtn.disabled = true;
  try {
    const created = await apiRequest("/applications", { method: "POST", body: fd });
    $("register-form").reset();
    clearRegDoc();
    showAlert(
      `Đăng ký thành công! Mã hồ sơ của thí sinh ${created.full_name} là ${created.app_code}. Hãy dùng mã này hoặc CCCD để tra cứu.`,
      "success"
    );
    refreshInfraHealth();
  } catch (err) {
    showAlert(`Không thể nộp hồ sơ (${err.message})`, "error");
  } finally {
    submitBtn.disabled = false;
  }
});

// ==================== TAB 2: QUẢN LÝ & DUYỆT HỒ SƠ ====================
function buildApplicationCard(app, readOnly = false) {
  const statusText = STATUS_LABELS[app.status] || app.status;
  const top = el("div", { className: "app-card-top" }, [
    el("div", { className: "app-title" }, [
      el("span", { className: "code-pill", textContent: app.app_code }),
      el("strong", { textContent: app.full_name }),
      el("span", { className: `badge ${app.status}`, textContent: statusText }),
    ]),
    el("span", { className: "muted", textContent: `Nộp lúc: ${formatDate(app.created_at)}` }),
  ]);

  const meta = el("div", { className: "app-meta" }, [
    el("div", { textContent: `🪪 CCCD: ${app.cccd}` }),
    el("div", { textContent: `📞 SĐT: ${app.phone}` }),
    el("div", { textContent: `✉️ Email: ${app.email}` }),
    el("div", { textContent: `🎓 Ngành: ${app.major}` }),
    el("div", { textContent: `📋 Phương thức: ${app.admission_method}` }),
    el("div", { textContent: `⭐ Điểm xét tuyển: ${Number(app.score).toFixed(2)} / 30` }),
  ]);

  const notesNode = app.notes
    ? el("div", { className: "muted", textContent: `💬 Ghi chú: ${app.notes}` })
    : null;

  const docBoxChildren = [];
  if (app.document_url) {
    const isPdf = (app.document_key || "").toLowerCase().endsWith(".pdf");
    docBoxChildren.push(
      el(
        "a",
        {
          className: "doc-link",
          href: app.document_url,
          target: "_blank",
          rel: "noopener",
          textContent: `${isPdf ? "📄 Xem PDF S3:" : "🖼️ Xem ảnh S3:"} ${app.document_name || "Tài liệu minh chứng"}`,
        }
      )
    );
  } else if (app.document_key) {
    docBoxChildren.push(el("span", { className: "muted", textContent: `Tệp S3: ${app.document_key}` }));
  } else {
    docBoxChildren.push(el("span", { className: "muted", textContent: "Chưa có tài liệu đính kèm trên S3" }));
  }

  if (readOnly) {
    return el("div", { className: "app-card" }, [
      top,
      meta,
      notesNode,
      el("div", { className: "app-actions" }, [el("div", { className: "doc-box" }, docBoxChildren)]),
    ]);
  }

  const quickSelect = el(
    "select",
    {
      className: "status-quick",
      onchange: async (ev) => {
        try {
          await apiRequest(`/applications/${app.id}`, {
            method: "PATCH",
            body: JSON.stringify({ status: ev.target.value }),
          });
          showAlert(`Đã cập nhật trạng thái hồ sơ ${app.app_code}.`, "success");
          loadApplications();
        } catch (err) {
          showAlert(`Cập nhật thất bại (${err.message})`, "error");
          loadApplications();
        }
      },
    },
    Object.entries(STATUS_LABELS).map(([val, label]) =>
      el("option", { value: val, textContent: label, selected: app.status === val })
    )
  );

  const actions = el("div", { className: "app-actions" }, [
    el("div", { className: "doc-box" }, docBoxChildren),
    el("div", { className: "btn-group" }, [
      quickSelect,
      el("button", {
        type: "button",
        className: "btn-secondary small",
        textContent: app.document_key ? "☁️ Đổi tệp S3" : "☁️ Tải tệp S3",
        onclick: () => triggerUploadDoc(app.id),
      }),
      el("button", {
        type: "button",
        className: "btn-secondary small",
        textContent: "✏️ Sửa",
        onclick: () => openEditModal(app),
      }),
      el("button", {
        type: "button",
        className: "btn-danger small",
        textContent: "🗑️ Xóa",
        onclick: () => removeApplication(app),
      }),
    ]),
  ]);

  return el("div", { className: "app-card" }, [top, meta, notesNode, actions]);
}

async function loadApplications() {
  $("manage-loading").hidden = false;
  $("manage-empty").hidden = true;

  const params = new URLSearchParams();
  const q = $("filter-q").value.trim();
  const major = $("filter-major").value;
  const st = $("filter-status").value;
  if (q) params.set("q", q);
  if (major) params.set("major", major);
  if (st) params.set("status", st);

  try {
    const qs = params.toString() ? `?${params.toString()}` : "";
    applications = await apiRequest(`/applications${qs}`);
    $("app-list").replaceChildren(...applications.map((a) => buildApplicationCard(a, false)));
    $("manage-empty").hidden = applications.length > 0;
  } catch (err) {
    showAlert(`Không tải được danh sách hồ sơ (${err.message})`, "error");
  } finally {
    $("manage-loading").hidden = true;
  }
}

$("btn-reload-list").addEventListener("click", loadApplications);
$("filter-major").addEventListener("change", loadApplications);
$("filter-status").addEventListener("change", loadApplications);
let filterTimer = null;
$("filter-q").addEventListener("input", () => {
  clearTimeout(filterTimer);
  filterTimer = setTimeout(loadApplications, 300);
});

// Upload bổ sung tài liệu S3
function triggerUploadDoc(appId) {
  uploadTargetAppId = appId;
  $("replace-doc-input").value = "";
  $("replace-doc-input").click();
}

$("replace-doc-input").addEventListener("change", async () => {
  const file = $("replace-doc-input").files[0];
  if (!file || !uploadTargetAppId) return;
  if (file.size > MAX_DOC_BYTES) {
    return showAlert("Tệp vượt quá 10 MB.", "error");
  }
  const fd = new FormData();
  fd.append("document", file);
  try {
    await apiRequest(`/applications/${uploadTargetAppId}/document`, { method: "POST", body: fd });
    showAlert("Đã tải tài liệu minh chứng lên Amazon S3 thành công!", "success");
    loadApplications();
  } catch (err) {
    showAlert(`Lỗi tải tệp lên S3 (${err.message})`, "error");
  } finally {
    uploadTargetAppId = null;
  }
});

// Modal sửa hồ sơ
function openEditModal(app) {
  $("edit-id").value = app.id;
  $("edit-modal-title").textContent = `Cập nhật hồ sơ ${app.app_code}`;
  $("edit-name").value = app.full_name;
  $("edit-cccd").value = app.cccd;
  $("edit-phone").value = app.phone;
  $("edit-email").value = app.email;
  $("edit-major").value = app.major;
  $("edit-method").value = app.admission_method;
  $("edit-score").value = app.score;
  $("edit-status").value = app.status;
  $("edit-notes").value = app.notes || "";
  $("edit-modal").hidden = false;
}

function closeEditModal() {
  $("edit-modal").hidden = true;
}

$("btn-close-modal").addEventListener("click", closeEditModal);
$("btn-cancel-edit").addEventListener("click", closeEditModal);

$("edit-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const id = $("edit-id").value;
  const payload = {
    full_name: $("edit-name").value.trim(),
    cccd: $("edit-cccd").value.trim(),
    phone: $("edit-phone").value.trim(),
    email: $("edit-email").value.trim(),
    major: $("edit-major").value,
    admission_method: $("edit-method").value,
    score: parseFloat($("edit-score").value),
    status: $("edit-status").value,
    notes: $("edit-notes").value.trim(),
  };
  try {
    await apiRequest(`/applications/${id}`, { method: "PATCH", body: JSON.stringify(payload) });
    closeEditModal();
    showAlert("Đã lưu thông tin cập nhật hồ sơ.", "success");
    loadApplications();
  } catch (err) {
    showAlert(`Lỗi cập nhật (${err.message})`, "error");
  }
});

async function removeApplication(app) {
  if (!confirm(`Bạn chắc chắn muốn xóa hồ sơ ${app.app_code} (${app.full_name})?`)) return;
  try {
    await apiRequest(`/applications/${app.id}`, { method: "DELETE" });
    showAlert(`Đã xóa hồ sơ ${app.app_code}.`, "success");
    loadApplications();
  } catch (err) {
    showAlert(`Không thể xóa hồ sơ (${err.message})`, "error");
  }
}

// ==================== TAB 3: TRA CỨU KẾT QUẢ ====================
async function runLookup(query) {
  const container = $("lookup-results");
  container.replaceChildren(el("p", { className: "muted", textContent: "Đang tra cứu..." }));
  try {
    const rows = await apiRequest(`/lookup?q=${encodeURIComponent(query)}`);
    if (!rows.length) {
      container.replaceChildren(
        el("p", {
          className: "muted",
          textContent: `Không tìm thấy hồ sơ nào với mã / CCCD "${query}". Vui lòng kiểm tra lại.`,
        })
      );
      return;
    }
    container.replaceChildren(...rows.map((r) => buildApplicationCard(r, true)));
  } catch (err) {
    container.replaceChildren();
    showAlert(`Lỗi tra cứu (${err.message})`, "error");
  }
}

$("lookup-form").addEventListener("submit", (e) => {
  e.preventDefault();
  const q = $("lookup-input").value.trim();
  if (q) runLookup(q);
});

document.querySelectorAll(".quick-code").forEach((codeEl) => {
  codeEl.addEventListener("click", () => {
    $("lookup-input").value = codeEl.dataset.q;
    runLookup(codeEl.dataset.q);
  });
});

// ==================== TAB 4: THỐNG KÊ & KHO TÀI LIỆU S3 ====================
function renderBars(container, items, total) {
  if (!items.length) {
    container.replaceChildren(el("p", { className: "muted", textContent: "Chưa có dữ liệu." }));
    return;
  }
  container.replaceChildren(
    ...items.map((item) => {
      const pct = total > 0 ? Math.round((item.count / total) * 100) : 0;
      const track = el("div", { className: "bar-track" }, [
        el("div", { className: "bar-fill" }),
      ]);
      track.firstChild.style.width = `${pct}%`;
      return el("div", {}, [
        el("div", { className: "bar-item-top" }, [
          el("span", { textContent: item.label }),
          el("strong", { textContent: `${item.count} (${pct}%)` }),
        ]),
        track,
      ]);
    })
  );
}

async function loadStatsAndS3() {
  try {
    const stats = await apiRequest("/stats");
    const total = stats.total_applications || 0;
    $("kpi-total").textContent = total;
    $("kpi-admitted").textContent = (stats.by_status && stats.by_status.admitted) || 0;
    $("kpi-s3").textContent = stats.with_s3_document || 0;
    $("kpi-score").textContent = `${Number(stats.avg_score || 0).toFixed(2)} / ${Number(stats.max_score || 0).toFixed(2)}`;

    renderBars(
      $("chart-major"),
      (stats.by_major || []).map((m) => ({
        label: `${m.major} (TB: ${m.avg_score})`,
        count: m.count,
      })),
      total
    );

    const statusItems = Object.entries(STATUS_LABELS).map(([k, label]) => ({
      label,
      count: (stats.by_status && stats.by_status[k]) || 0,
    }));
    renderBars($("chart-status"), statusItems, total);
  } catch (err) {
    showAlert(`Không tải được thống kê (${err.message})`, "error");
  }

  try {
    const docs = await apiRequest("/documents");
    $("s3-gallery-title").textContent = `Kho tài liệu minh chứng trên Amazon S3 (${docs.length} tệp)`;
    $("s3-gallery-empty").hidden = docs.length > 0;
    $("s3-gallery").replaceChildren(
      ...docs.map((d) => {
        const preview =
          d.kind === "pdf"
            ? el("div", { className: "pdf-thumb", textContent: "PDF" })
            : el("img", { src: d.url, alt: d.name, loading: "lazy" });
        return el("div", { className: "s3-card" }, [
          preview,
          el("div", { className: "s3-name", title: d.name, textContent: d.name }),
          el("div", { className: "row-between" }, [
            el("span", { className: "muted", textContent: `${d.size_kb} KB` }),
            el("a", {
              className: "doc-link",
              href: d.url,
              target: "_blank",
              rel: "noopener",
              textContent: "Mở tệp",
            }),
          ]),
        ]);
      })
    );
  } catch (err) {
    $("s3-gallery-empty").hidden = false;
    $("s3-gallery-empty").textContent = `Không đọc được danh sách S3 (${err.message})`;
  }
}

$("btn-reload-stats").addEventListener("click", loadStatsAndS3);

// Khởi động ban đầu
refreshInfraHealth();

// Hỗ trợ mở nhanh tab hoặc trình diễn tự động các chức năng qua tham số URL (?tab=... hoặc ?demo=1)
(function initUrlFlow() {
  const params = new URLSearchParams(location.search);
  const tabParam = params.get("tab");
  const activateTab = (tabId) => {
    const btn = document.querySelector(`.tab[data-tab="${tabId}"]`);
    if (btn) btn.click();
  };
  if (tabParam) {
    activateTab(`tab-${tabParam}`);
    if (tabParam === "lookup" && params.get("q")) {
      $("lookup-input").value = params.get("q");
      runLookup(params.get("q"));
    }
  }
  if (params.get("demo") === "1") {
    // Xóa ?demo=1 trên thanh địa chỉ để URL hiển thị sạch đẹp như người dùng thao tác trực tiếp
    try {
      history.replaceState(null, "", location.pathname);
    } catch {}
    setTimeout(() => $("btn-refresh-health").click(), 2200);
    setTimeout(() => $("btn-refresh-health").click(), 4200);
    setTimeout(() => activateTab("tab-manage"), 6500);
    setTimeout(() => {
      activateTab("tab-lookup");
      $("lookup-input").value = "074206003636";
      runLookup("074206003636");
    }, 11500);
    setTimeout(() => {
      activateTab("tab-stats");
      setTimeout(() => window.scrollTo({ top: 360, behavior: "smooth" }), 1800);
    }, 16500);
  }
})();

