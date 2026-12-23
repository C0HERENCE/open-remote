// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

"use strict";

// Server admin console. Signs in through the normal account API (password,
// then the two-factor code) and keeps the session in sessionStorage only.

const $ = (selector) => document.querySelector(selector);
const tokenKey = "openremote-admin-token";
let token = sessionStorage.getItem(tokenKey) || "";
let ticket = "";
let recoveryMode = false;
let tab = "overview";
let eventOffset = 0;
const eventLimit = 50;

const titles = {overview: "概览", accounts: "账号", devices: "设备", sessions: "进行中会话", notifications: "消息推送", events: "审计日志", config: "配置"};
const platforms = {macos: "macOS", windows: "Windows", android: "Android", linux: "Linux", ios: "iOS", web: "网页"};
const eventNames = {
  register: "注册", password_reset: "重置密码", login: "登录成功", login_failed: "登录失败", account_locked: "账号锁定",
  "2fa_enabled": "开启两步验证", "2fa_disabled": "关闭两步验证", "2fa_recovery_regenerated": "重新生成恢复码", "2fa_reset": "两步验证被重置",
  session_start: "会话开始", session_end: "会话结束", device_bind: "绑定设备", device_remove: "删除设备",
  admin_disable: "管理员禁用账号", admin_enable: "管理员启用账号", admin_unlock: "管理员解除锁定", admin_logout: "管理员强制下线",
  admin_reset_2fa: "管理员重置两步验证", admin_kick_device: "管理员踢设备下线", admin_remove_device: "管理员解绑设备", admin_end_session: "管理员断开会话",
  admin_push_notification: "管理员发送消息推送", admin_delete_notification: "管理员删除消息推送",
  admin_wallpaper_upload: "管理员调整壁纸上传"
};
const failureNames = {password: "密码错误", two_factor: "验证码错误", locked: "账号锁定中", disabled: "账号已禁用"};
const modeNames = {control: "远程控制", view: "远程查看", files: "文件传输", terminal: "远程终端"};
const kindNames = {account: "同账号", assist: "远程协助", code: "配对码"};
const notifyCategories = {notice: "公告消息", maintenance: "维护通知", update: "版本更新", event: "活动消息"};

class ApiError extends Error {
  constructor(message, status, code) { super(message); this.status = status; this.code = code; }
}

async function api(path, options = {}) {
  const currentToken = token;
  const headers = {};
  if (options.body !== undefined) headers["Content-Type"] = "application/json";
  if (options.auth !== false && token) headers.Authorization = "Bearer " + token;
  const response = await fetch(path, {
    method: options.method || "GET", cache: "no-store", credentials: "omit", redirect: "error", headers,
    body: options.body === undefined ? undefined : JSON.stringify(options.body)
  });
  if (response.status === 204) return null;
  let result = null;
  try { result = await response.json(); } catch (_) { /* not JSON */ }
  if (currentToken !== token) throw new Error("登录已更换");
  if (!response.ok) {
    throw new ApiError((result && result.error) || "请求失败（HTTP " + response.status + "）", response.status, result && result.code);
  }
  return result;
}

function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (key === "class") node.className = value;
    else if (key === "onclick") node.addEventListener("click", value);
    else if (key === "text") node.textContent = value;
    else node.setAttribute(key, value);
  }
  for (const child of children) {
    if (child === null || child === undefined || child === false) continue;
    node.append(child instanceof Node ? child : document.createTextNode(String(child)));
  }
  return node;
}

function formatTime(unix) {
  if (!unix) return "—";
  const date = new Date(unix * 1000);
  const pad = (n) => String(n).padStart(2, "0");
  return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(date.getHours())}:${pad(date.getMinutes())}`;
}

function formatDuration(seconds) {
  seconds = Math.max(0, Math.floor(seconds));
  const d = Math.floor(seconds / 86400), h = Math.floor(seconds % 86400 / 3600), m = Math.floor(seconds % 3600 / 60);
  if (d) return `${d} 天 ${h} 小时`;
  if (h) return `${h} 小时 ${m} 分`;
  if (m) return `${m} 分 ${seconds % 60} 秒`;
  return `${seconds} 秒`;
}

function setStatus(message, ok = false) {
  const status = $("#status");
  status.textContent = message || "";
  status.classList.toggle("ok", ok);
}

function emptyRow(tbody, columns, message) {
  tbody.replaceChildren(el("tr", {}, el("td", {class: "empty", colspan: String(columns)}, message)));
}

// ---- Sign-in ----

function showSignIn(message = "") {
  $("#app").hidden = true;
  // A signed-out page must not retain IP rows or filters in the DOM.
  sessionRequest++;
  eventRequest++;
  sessionIP = "";
  pendingRows = null;
  eventOffset = 0;
  for (const name of Object.keys(columns)) $("#" + name).replaceChildren();
  for (const input of document.querySelectorAll(".filters input")) input.value = "";
  $("#event-filter").elements.type.value = "";
  $("#who").textContent = "";
  tab = "overview";
  $("#signin").hidden = false;
  $("#password-form").hidden = false;
  $("#code-form").hidden = true;
  $("#signin-status").textContent = message;
}

function setRecoveryMode(on) {
  recoveryMode = on;
  const input = $("#code-form").elements.code;
  $("#code-label").textContent = on ? "恢复码" : "两步验证码";
  $("#code-mode").textContent = on ? "改用验证码" : "改用恢复码";
  input.value = "";
  input.setAttribute("inputmode", on ? "text" : "numeric");
  input.setAttribute("placeholder", on ? "xxxxx-xxxxx" : "6 位数字");
  input.focus();
}

$("#password-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const form = event.currentTarget;
  const button = form.querySelector("button");
  button.disabled = true;
  $("#signin-status").textContent = "";
  try {
    const result = await api("/api/accounts/login", {method: "POST", auth: false, body: {user: form.elements.user.value, password: form.elements.password.value}});
    form.elements.password.value = "";
    if (result.twoFactorRequired) {
      ticket = result.ticket;
      form.hidden = true;
      $("#code-form").hidden = false;
      setRecoveryMode(false);
    } else {
      await finishSignIn(result.token);
    }
  } catch (error) {
    $("#signin-status").textContent = error.message;
  } finally {
    button.disabled = false;
  }
});

$("#code-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const form = event.currentTarget;
  const button = form.querySelector("button[type=submit]");
  button.disabled = true;
  $("#signin-status").textContent = "";
  try {
    const session = await api("/api/accounts/login/2fa", {method: "POST", auth: false, body: {ticket, code: form.elements.code.value.trim()}});
    ticket = "";
    await finishSignIn(session.token);
  } catch (error) {
    if (error.code === "two_factor_expired" || error.code === "account_locked") showSignIn(error.message);
    else $("#signin-status").textContent = error.message;
  } finally {
    button.disabled = false;
  }
});

$("#code-mode").addEventListener("click", () => setRecoveryMode(!recoveryMode));
$("#code-back").addEventListener("click", () => { ticket = ""; showSignIn(); });

async function finishSignIn(newToken) {
  token = newToken;
  try {
    await enter();
    sessionStorage.setItem(tokenKey, token);
  } catch (error) {
    // Not an admin (or no 2FA): drop the session we just made.
    await api("/api/account/session", {method: "DELETE"}).catch(() => {});
    token = "";
    showSignIn(error.message);
  }
}

async function enter() {
  const me = await api("/admin/api/me");
  $("#who").textContent = me.user;
  $("#privacy").textContent = "IP 是服务器看到的来源地址，审计记录保留 " + (me.auditDays || 90) + " 天";
  $("#signin").hidden = true;
  $("#app").hidden = false;
  await show(tab);
}

$("#signout").addEventListener("click", async () => {
  await api("/api/account/session", {method: "DELETE"}).catch(() => {});
  token = "";
  sessionStorage.removeItem(tokenKey);
  showSignIn("已退出。");
});

// ---- Panels ----

for (const button of document.querySelectorAll("#tabs button")) {
  button.addEventListener("click", () => show(button.dataset.tab));
}
$("#refresh").addEventListener("click", () => show(tab));

// Columns in DOM order. Action headers are deliberately absent.
const columns = {
  accounts: ["email", "createdAt", "registrationIp", "lastLogin", "lastLoginIp", "devices", "online", "twoFactor", "status"],
  devices: ["name", "platform", "user", "status", "connectionIp", "connectedAt", "lastSeen"],
  sessions: ["viewerName", "viewerIp", "hostName", "hostIp", "kind", "path", "upBps", "downBps", "rttMs", "started", "duration"],
  notifications: ["category", "title", "body", "author", "createdAt"],
  events: ["time", "type", "user", "actor", "device", "detail", "duration", "ip", "viewerIp", "hostIp"]
};
const descendingFirst = new Set(["createdAt", "lastLogin", "devices", "online", "connectedAt", "lastSeen", "upBps", "downBps", "rttMs", "started", "duration", "time"]);
const orders = {};
function ordered(name, rows) {
  const state = orders[name];
  if (!state) return rows;
  const now = Date.now() / 1000;
  return adminSort.sort(rows, state, row => {
    const field = state.field;
    switch (field) {
      case "status": return name === "devices" ? (row.busy ? 0 : row.online ? 1 : 2)
        : row.disabled ? 0 : row.lockedUntil > now ? 1 : 2;
      case "twoFactor": return Number(row.twoFactor);
      case "duration": return row.started ? now - row.started : null;
      case "kind": return row.kind + "/" + row.mode;
      case "upBps": case "downBps": return row.source && !row.rateMissing ? row[field] : null;
      case "lastLogin": case "createdAt": case "connectedAt": case "started": case "lastSeen": case "rttMs":
        return row[field] || null;
      default: return row[field];
    }
  });
}
for (const [name, fields] of Object.entries(columns)) {
  const headers = $("#" + name).closest("table").querySelectorAll("th");
  fields.forEach((field, index) => {
    const th = headers[index];
    th.replaceChildren(el("button", {class: "sort", type: "button", onclick: () => {
      const state = orders[name] = adminSort.next(orders[name], field, descendingFirst.has(field));
      for (const header of headers) header.removeAttribute("aria-sort");
      if (state) th.setAttribute("aria-sort", state.order === "asc" ? "ascending" : "descending");
      if (name === "events") eventOffset = 0;
      show(name);
    }}, th.textContent));
  });
}

let sessionIP = "";
let eventRequest = 0, sessionRequest = 0;
function ipCell(ip, panel = "events") {
  if (!ip) return el("td", {}, "—");
  return el("td", {}, el("button", {type: "button", class: "link ip", title: "筛选同一 IP", onclick: () => {
    if (panel === "sessions") {
      $("#session-filter").elements.ip.value = sessionIP = ip;
    } else {
      $("#event-filter").elements.ip.value = ip;
      eventOffset = 0;
    }
    show(panel);
  }}, ip));
}
$("#session-filter").addEventListener("submit", event => {
  event.preventDefault();
  sessionIP = event.target.elements.ip.value.trim();
  show("sessions");
});
for (const [form, panel] of [["#session-filter", "sessions"], ["#event-filter", "events"]]) {
  $(form).addEventListener("reset", () => queueMicrotask(() => {
    if (panel === "sessions") sessionIP = "";
    else eventOffset = 0;
    show(panel);
  }));
}

function sessionRow(s, now) {
  return el("tr", {"data-id": s.id},
    el("td", {}, s.viewerName || (s.kind === "code" ? "配对码访客" : "未知设备"), el("span", {class: "sub"}, s.viewerUser || "—")),
    ipCell(s.viewerIp, "sessions"),
    el("td", {}, s.hostName || "—", el("span", {class: "sub"}, s.hostUser || "—")),
    ipCell(s.hostIp, "sessions"),
    el("td", {}, (kindNames[s.kind] || s.kind) + " · " + (modeNames[s.mode] || s.mode)),
    ...trafficCells(s),
    el("td", {}, formatTime(s.started)),
    el("td", {}, formatDuration(now - s.started)),
    el("td", {class: "actions"}, el("button", {class: "small danger", onclick: () => act("已断开会话", () => api("/admin/api/sessions/" + s.id, {method: "DELETE"}), "强制断开这个会话？")}, "强制断开")));
}
const sessionTable = $("#sessions").closest("table");
const pinned = () => sessionTable.matches(":hover") || sessionTable.contains(document.activeElement);
let pendingRows = null;
function renderSessions(rows, automatic) {
  const tbody = $("#sessions");
  const now = Date.now() / 1000;
  if (automatic && pinned() && tbody.querySelector("tr[data-id]")) {
    // Keep actual button nodes, focus and hit targets attached to their IDs.
    pendingRows = rows;
    const byID = new Map(rows.map(row => [row.id, row]));
    for (const tr of tbody.rows) {
      const current = byID.get(tr.dataset.id);
      tr.querySelector(".danger").disabled = !current;
      if (!current) continue;
      trafficCells(current).forEach((cell, i) => tr.cells[5 + i].replaceWith(cell));
      tr.cells[10].textContent = formatDuration(now - current.started);
    }
    return;
  }
  pendingRows = null;
  if (!rows.length) return emptyRow(tbody, 12, "没有符合条件的会话");
  tbody.replaceChildren(...ordered("sessions", rows).map(row => sessionRow(row, now)));
}
function releaseRows() {
  requestAnimationFrame(() => {
    if (!pinned() && pendingRows && tab === "sessions") renderSessions(pendingRows, false);
  });
}
sessionTable.addEventListener("pointerleave", releaseRows);
sessionTable.addEventListener("focusout", releaseRows);

let refreshing = false;
async function refreshTraffic() {
  if (refreshing || document.hidden || $("#app").hidden || !["sessions", "overview"].includes(tab)) return;
  refreshing = true;
  try { await show(tab, true); } finally { refreshing = false; }
}
setInterval(refreshTraffic, 5000);
document.addEventListener("visibilitychange", refreshTraffic);

function quantity(n, unit) {
  if (!Number.isFinite(n)) return "—";
  let i = 0;
  while (n >= 1000 && i < 4) { n /= 1000; i++; }
  return Number(n.toFixed(2)) + " " + ["", "k", "M", "G", "T"][i] + unit;
}
function trafficCells(s) {
  const source = s.source === "server" ? "服务器实测" : s.source === "client" ? "客户端上报" : "暂无数据";
  const path = {lan: "局域网直连", wan: "公网直连", relay: "中继"}[s.path] || "未知";
  const tag = s.path === "relay" ? "tag warn" : ["lan", "wan"].includes(s.path) ? "tag on" : "tag";
  const age = s.confirmedAgoSec ?? 0;
  const ago = age < 60 ? age + " 秒前" : age < 3600 ? Math.floor(age / 60) + " 分钟前" : formatDuration(age) + "前";
  const title = s.source === "server" && s.path === "relay"
    ? source + " · 最近确认于 " + ago : source;
  const bandwidth = value => s.rateMissing
    ? el("td", {title: "暂未取得中继统计"}, "—")
    : el("td", {title: source}, s.source ? quantity(value, "bps") : "—");
  return [
    el("td", {title}, el("span", {class: tag}, path)),
    bandwidth(s.upBps),
    bandwidth(s.downBps),
    el("td", {title: s.rttMs ? "客户端上报" : "暂无数据"}, s.rttMs ? s.rttMs + " ms" : "—")
  ];
}

async function show(next, automatic = false) {
  tab = next;
  $("#privacy").hidden = !["accounts", "devices", "sessions", "events"].includes(tab);
  for (const button of document.querySelectorAll("#tabs button")) button.classList.toggle("active", button.dataset.tab === tab);
  for (const panel of document.querySelectorAll("[data-panel]")) panel.hidden = panel.dataset.panel !== tab;
  $("#title").textContent = titles[tab];
  setStatus("");
  try {
    await loaders[tab](automatic);
  } catch (error) {
    if (error.status === 401 || error.code === "admin_2fa_required" || error.code === "not_admin") {
      token = "";
      sessionStorage.removeItem(tokenKey);
      showSignIn(error.message);
      return;
    }
    setStatus(error.message);
  }
}

async function act(message, request, confirmText) {
  if (confirmText && !confirm(confirmText)) return;
  try {
    await request();
    setStatus(message, true);
    await loaders[tab](true);
  } catch (error) {
    setStatus(error.message);
  }
}

function stat(label, value, small = false) {
  return el("div", {class: "stat"}, el("div", {class: "label"}, label), el("div", {class: small ? "value small" : "value"}, value));
}

const smtpNames = {smtp: "已配置", log: "未配置（验证码写入日志）", none: "未配置"};

const loaders = {
  async overview() {
    const data = await api("/admin/api/overview");
    const paths = data.paths || {};
    $("#stats").replaceChildren(
      stat("账号数", `${data.accounts} / ${data.accountLimit}`),
      stat("长连接", `${data.connections} / ${data.connectionLimit}`),
      stat("在线设备", data.onlineDevices),
      stat("进行中会话", data.activeSessions),
      stat("直连会话", paths.direct ?? "—"),
      stat("中继会话", paths.relay ?? "—"),
      stat("中继入口带宽", quantity(paths.ingressBps, "bps"), true),
      stat("中继出口带宽", quantity(paths.egressBps, "bps"), true),
      stat("今日中继流量", quantity(paths.todayBytes, "B"), true),
      stat("运行时长", formatDuration(data.uptime), true),
      stat("TURN 中继", data.turn ? "已配置" : "未配置", true),
      stat("邮件（SMTP）", smtpNames[data.smtp] || data.smtp, true)
    );
  },

  async accounts() {
    const list = ordered("accounts", await api("/admin/api/accounts"));
    const tbody = $("#accounts");
    if (!list.length) return emptyRow(tbody, 10, "暂无账号");
    const me = $("#who").textContent;
    const now = Date.now() / 1000;
    tbody.replaceChildren(...list.map((a) => {
      const target = "/admin/api/accounts/" + encodeURIComponent(a.email) + "/";
      const self = a.email === me;
      const state = a.disabled ? el("span", {class: "tag off"}, "已禁用")
        : a.lockedUntil > now ? el("span", {class: "tag warn"}, "锁定至 " + formatTime(a.lockedUntil).slice(11))
        : el("span", {class: "tag on"}, "正常");
      const actions = el("td", {class: "actions"});
      if (!self) {
        actions.append(a.disabled
          ? el("button", {class: "small plain", onclick: () => act("已启用 " + a.email, () => api(target + "enable", {method: "POST"}))}, "启用")
          : el("button", {class: "small danger", onclick: () => act("已禁用 " + a.email, () => api(target + "disable", {method: "POST"}), `禁用 ${a.email}？该账号会立即下线且无法登录。`)}, "禁用"));
        actions.append(el("button", {class: "small plain", onclick: () => act("已强制下线 " + a.email, () => api(target + "logout", {method: "POST"}), `让 ${a.email} 在所有设备上退出登录？`)}, "强制下线"));
        if (a.twoFactor) actions.append(el("button", {class: "small danger", onclick: () => act("已重置两步验证", () => api(target + "reset-2fa", {method: "POST"}), `重置 ${a.email} 的两步验证？该账号会下线，之后只需密码即可登录。`)}, "重置两步验证"));
        if (a.lockedUntil > now) actions.append(el("button", {class: "small plain", onclick: () => act("已解除锁定", () => api(target + "unlock", {method: "POST"}))}, "解除锁定"));
      } else {
        actions.append(el("span", {class: "sub"}, "当前账号"));
      }
      return el("tr", {},
        el("td", {}, a.email, a.admin ? el("span", {class: "sub"}, "管理员") : null),
        el("td", {}, formatTime(a.createdAt)),
        ipCell(a.registrationIp),
        el("td", {}, formatTime(a.lastLogin)),
        ipCell(a.lastLoginIp),
        el("td", {}, a.devices),
        el("td", {}, a.online),
        el("td", {}, el("span", {class: a.twoFactor ? "tag on" : "tag"}, a.twoFactor ? "已开启" : "未开启")),
        el("td", {}, state),
        actions);
    }));
  },

  async devices() {
    const list = ordered("devices", await api("/admin/api/devices"));
    const tbody = $("#devices");
    if (!list.length) return emptyRow(tbody, 8, "暂无设备");
    tbody.replaceChildren(...list.map((d) => {
      const target = "/admin/api/devices/" + encodeURIComponent(d.user) + "/" + d.id;
      const actions = el("td", {class: "actions"});
      if (d.online) actions.append(el("button", {class: "small plain", onclick: () => act("已踢下线 " + d.name, () => api(target + "/kick", {method: "POST"}), `让 ${d.name} 断开连接？它的 App 稍后会自动重连。`)}, "踢下线"));
      actions.append(el("button", {class: "small danger", onclick: () => act("已解绑 " + d.name, () => api(target, {method: "DELETE"}), `从 ${d.user} 解绑 ${d.name}？该设备上的登录会失效。`)}, "解绑"));
      return el("tr", {},
        el("td", {}, d.name, el("span", {class: "sub"}, d.assistId ? "设备码 " + d.assistId : d.id.slice(0, 12))),
        el("td", {}, platforms[d.platform] || d.platform),
        el("td", {}, d.user),
        el("td", {}, el("span", {class: d.online ? "dot on" : "dot"}), d.busy ? "会话中" : d.online ? "在线" : "离线"),
        ipCell(d.connectionIp),
        el("td", {}, formatTime(d.connectedAt)),
        el("td", {}, formatTime(d.lastSeen)),
        actions);
    }));
  },

  async sessions(automatic = false) {
    const request = ++sessionRequest;
    const rows = await api("/admin/api/sessions" + (sessionIP ? "?ip=" + encodeURIComponent(sessionIP) : ""));
    if (request === sessionRequest) renderSessions(rows, automatic);
  },

  async notifications() {
    const list = ordered("notifications", await api("/admin/api/notifications"));
    const tbody = $("#notifications");
    if (!list.length) return emptyRow(tbody, 6, "暂无已推送的系统消息");
    tbody.replaceChildren(...list.map((n) => {
      const cat = notifyCategories[n.category] || "公告消息";
      const contentCell = el("td", {class: "wrap pre"}, n.body);
      if (n.url) {
        contentCell.append(el("span", {class: "sub"}, (n.linkLabel ? `[${n.linkLabel}] ` : "") + n.url));
      }
      return el("tr", {},
        el("td", {}, el("span", {class: "tag"}, cat)),
        el("td", {class: "wrap"}, n.title),
        contentCell,
        el("td", {}, n.author || "—"),
        el("td", {}, formatTime(n.createdAt)),
        el("td", {class: "actions"}, el("button", {class: "small danger", onclick: () => act("已删除通知", () => api("/admin/api/notifications/" + n.id, {method: "DELETE"}), `删除通知「${n.title}」？`)}, "删除"))
      );
    }));
  },

  async events() {
    const form = $("#event-filter");
    const query = new URLSearchParams({offset: String(eventOffset), limit: String(eventLimit)});
    if (form.elements.user.value.trim()) query.set("user", form.elements.user.value.trim());
    if (form.elements.type.value) query.set("type", form.elements.type.value);
    if (form.elements.ip.value.trim()) query.set("ip", form.elements.ip.value.trim());
    if (orders.events) {
      query.set("sort", orders.events.field);
      query.set("order", orders.events.order);
    }
    const request = ++eventRequest;
    const data = await api("/admin/api/events?" + query);
    if (request !== eventRequest) return;
    const select = form.elements.type;
    if (select.options.length === 1) {
      for (const type of data.types) select.append(el("option", {value: type}, eventNames[type] || type));
    }
    const tbody = $("#events");
    if (!data.events.length) emptyRow(tbody, 10, "没有符合条件的记录");
    else tbody.replaceChildren(...data.events.map((e) => {
      let detail = e.type === "login_failed" ? (failureNames[e.detail] || e.detail) : (e.detail || "");

      if (e.type === "admin_wallpaper_upload") detail = e.detail === "true" ? "已开启" : "已关闭";
      return el("tr", {},
        el("td", {}, formatTime(e.time)),
        el("td", {}, eventNames[e.type] || e.type),
        el("td", {}, e.user || "—"),
        el("td", {}, e.actor || "—"),
        el("td", {}, e.device ? e.device.slice(0, 12) : "—"),
        el("td", {class: "wrap"}, detail || "—"),
        el("td", {}, e.type === "session_end" || e.duration ? formatDuration(e.duration || 0) : "—"),
        ipCell(e.ip), ipCell(e.viewerIp), ipCell(e.hostIp));
    }));
    const pages = Math.max(1, Math.ceil(data.total / eventLimit));
    $("#page").textContent = `第 ${Math.floor(eventOffset / eventLimit) + 1} / ${pages} 页，共 ${data.total} 条`;
    $("#prev").disabled = eventOffset === 0;
    $("#next").disabled = eventOffset + eventLimit >= data.total;
  },

  async config() {
    const c = await api("/admin/api/config");
    let enabled = c.wallpaperUploadEnabled === true;
    const toggle = el("button", {
      type: "button", role: "switch", "aria-checked": String(enabled),
      "aria-label": "允许账号设备上传壁纸缩略图", class: enabled ? "small" : "small ghost"
    }, enabled ? "已开启" : "已关闭");
    toggle.addEventListener("click", async () => {
      if (!enabled && !confirm("开启后，已登录的桌面客户端可能自动上传壁纸缩略图供同账号设备查看。请确认已告知用户并取得授权。")) return;
      toggle.disabled = true;
      try {
        await api("/admin/api/config/wallpaper-upload", {method: "PUT", body: {enabled: !enabled}});
        enabled = !enabled;
        toggle.setAttribute("aria-checked", String(enabled));
        toggle.classList.toggle("ghost", !enabled);
        toggle.textContent = enabled ? "已开启" : "已关闭";
        if (toggle.isConnected) setStatus(enabled ? "已允许上传壁纸缩略图" : "已停止接收新壁纸，已有壁纸保留", true);
      } catch (error) {
        if (toggle.isConnected) setStatus(error.message + "，请刷新配置确认当前状态");
      } finally {
        toggle.disabled = false;
      }
    });
    const rows = [
      [el("span", {}, "允许账号设备上传壁纸缩略图", el("small", {class: "policy-note"}, "默认关闭。关闭后已有壁纸仍可读取和删除，不影响局域网配对。")), toggle],
      ["禁用中继（disable-relay）", c.relayDisabled ? "是" : "否"],
      ["仅中继（relay-only）", c.relayOnly ? "是" : "否"],
      ["中继视频码率上限", c.relayVideoBitrate ? Math.round(c.relayVideoBitrate / 1000) + " kbps" : "按画质档位"],
      ["最长会话时长", formatDuration(c.maxSession)],
      ["TURN 地址", c.turnURLs.length ? c.turnURLs.join("\n") : "未配置"],
      ["STUN 地址", c.stunURLs.length ? c.stunURLs.join("\n") : "未配置"],
      ["邮件（SMTP）", smtpNames[c.smtp] || c.smtp],
      ["账号上限", c.accountLimit],
      ["每账号设备上限", c.deviceLimit],
      ["主机密钥（OPENREMOTE_HOST_KEY）", c.hostKey ? "已设置" : "未设置"],
      ["网页版客户端", c.flutterWeb ? "已启用" : "未启用"],
      ["管理员", c.admins.join("、")]
    ];
    $("#config").replaceChildren(...rows.map(([k, v]) => el("div", {}, el("dt", {}, k), el("dd", {}, v))));
  }
};

$("#notify-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const form = event.currentTarget;
  const button = form.querySelector("button[type=submit]");
  const category = form.elements.category.value;
  const title = form.elements.title.value.trim();
  const body = form.elements.body.value.trim();
  const url = form.elements.url.value.trim();
  const linkLabel = form.elements.linkLabel.value.trim();
  if (!title || !body) return;
  button.disabled = true;
  try {
    await api("/admin/api/notifications", {method: "POST", body: {category, title, body, url, linkLabel}});
    form.reset();
    setStatus("消息已推送给当前服务器所有用户", true);
    await loaders.notifications();
  } catch (error) {
    setStatus(error.message);
  } finally {
    button.disabled = false;
  }
});

$("#event-filter").addEventListener("submit", (event) => { event.preventDefault(); eventOffset = 0; show("events"); });
$("#prev").addEventListener("click", () => { eventOffset = Math.max(0, eventOffset - eventLimit); show("events"); });
$("#next").addEventListener("click", () => { eventOffset += eventLimit; show("events"); });

if (token) {
  enter().catch((error) => {
    token = "";
    sessionStorage.removeItem(tokenKey);
    showSignIn(error.status === 401 ? "" : error.message);
  });
} else {
  showSignIn();
}
