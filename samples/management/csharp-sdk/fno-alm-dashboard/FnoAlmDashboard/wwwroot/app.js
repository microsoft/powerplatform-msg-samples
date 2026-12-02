"use strict";

const DAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"];
const CADENCES = [
  { value: "EveryUpdate", label: "Every service update" },
  { value: "EveryOtherUpdate", label: "Every other service update" },
  { value: "Regulated", label: "Regulated (you schedule each update)" }
];

const state = {
  progress: null,
  access: null,
  fleet: null,
  fleetError: null,
  tab: "fleet",
  releases: null,
  releasesError: null,
  selectedBuild: null,
  artifact: null,
  artifactError: null,
  detail: null,
  pendingApply: null,
  signInTimer: null,
  mt: null,
  tenantFleets: {},
  tenantTimer: null
};

const TABS = ["fleet", "releases", "access", "tenants"];

const $ = (selector, root = document) => root.querySelector(selector);

// ---------------------------------------------------------------- utilities

function esc(value) {
  return String(value ?? "").replace(/[&<>"']/g, ch => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[ch]);
}

function safeUrl(value) {
  try {
    const url = new URL(value);
    return url.protocol === "https:" ? url.href : null;
  } catch {
    return null;
  }
}

function link(href, text, cls = "") {
  const url = safeUrl(href);
  return url ? `<a class="${cls}" href="${esc(url)}" target="_blank" rel="noreferrer">${esc(text)}</a>` : esc(text);
}

async function api(path, options = {}) {
  const init = { method: options.method || "GET", headers: { Accept: "application/json" } };
  if (options.body !== undefined) {
    init.headers["Content-Type"] = "application/json";
    init.body = JSON.stringify(options.body);
  }

  const response = await fetch(path, init);
  const text = await response.text();
  let data = null;
  try { data = text ? JSON.parse(text) : null; } catch { data = { detail: text }; }
  if (!response.ok) {
    const error = new Error(data?.detail || data?.title || `HTTP ${response.status}`);
    error.status = response.status;
    error.title = data?.title;
    throw error;
  }
  return data;
}

const dateFormat = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
const dayFormat = new Intl.DateTimeFormat(undefined, { weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });

function when(value) {
  if (!value) return "—";
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return "—";
  return dateFormat.format(date);
}

function ago(value) {
  if (!value) return "";
  const seconds = (Date.now() - new Date(value).getTime()) / 1000;
  if (Number.isNaN(seconds)) return "";
  const future = seconds < 0;
  const s = Math.abs(seconds);
  const text = s < 90 ? "just now"
    : s < 3600 ? `${Math.round(s / 60)} min`
    : s < 86400 ? `${Math.round(s / 3600)} h`
    : `${Math.round(s / 86400)} d`;
  if (text === "just now") return text;
  return future ? `in ${text}` : `${text} ago`;
}

function duration(start, end) {
  if (!start) return "";
  const ms = (end ? new Date(end) : new Date()) - new Date(start);
  if (!(ms > 0)) return "";
  const minutes = Math.round(ms / 60000);
  return minutes < 60 ? `${minutes} min` : `${Math.floor(minutes / 60)} h ${minutes % 60} min`;
}

function compareVersions(a, b) {
  const pa = String(a || "0").split(".").map(n => parseInt(n, 10) || 0);
  const pb = String(b || "0").split(".").map(n => parseInt(n, 10) || 0);
  for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
    const d = (pa[i] || 0) - (pb[i] || 0);
    if (d) return d;
  }
  return 0;
}

function toast(message, bad = false) {
  const el = $("#toast");
  el.textContent = message;
  el.className = bad ? "toast bad" : "toast";
  el.hidden = false;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => { el.hidden = true; }, bad ? 7000 : 3500);
}

function initials(name) {
  return String(name || "?").split(/\s+/).filter(Boolean).slice(0, 2).map(p => p[0].toUpperCase()).join("");
}

function friendlyType(env) {
  const map = {
    UnifiedDeveloper: "Unified developer",
    UnifiedSandbox: "Unified sandbox",
    UnifiedProduction: "Unified production",
    LCSSandbox: "LCS sandbox",
    LCSProduction: "LCS production",
    Trial: "Trial"
  };
  return map[env.deploymentType] || env.deploymentType || env.type || "Finance and operations";
}

function cadenceLabel(value) {
  return CADENCES.find(c => c.value === value)?.label || value || "Not configured";
}

function healthPill(health) {
  const cls = health === "healthy" ? "pill-good" : health === "attention" ? "pill-warn" : "pill-bad";
  const text = health === "healthy" ? "Healthy" : health === "attention" ? "Needs attention" : "Unavailable";
  return `<span class="pill ${cls}"><span class="dot ${esc(health)}"></span>${text}</span>`;
}

const DEPLOY_TEXT = {
  notDeployed: "Not deployed", queued: "Queued", waiting: "Waiting on checks", running: "Deploying", inProgress: "In progress",
  succeeded: "Deployed", failed: "Deploy failed", canceled: "Canceled", skipped: "Skipped"
};
const SIGNOFF_TEXT = {
  notStarted: "Not requested", pending: "Awaiting sign-off", approved: "Approved", rejected: "Rejected",
  canceled: "Canceled", skipped: "Skipped", timedOut: "Timed out"
};

function humanize(value) {
  const text = String(value ?? "").replace(/([a-z])([A-Z])/g, "$1 $2").toLowerCase();
  return text ? text[0].toUpperCase() + text.slice(1) : "";
}

function formatBytes(bytes) {
  if (typeof bytes !== "number") return "";
  return bytes < 1024 * 1024 ? `${(bytes / 1024).toFixed(1)} KB` : `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

function manifestValue(key, value) {
  if (key === "models" && Array.isArray(value)) {
    return value.map(m => `<div><b>${esc(m.model)}</b> ${esc(m.version || "")}<div class="faint small">${esc(m.package || "")} · ${esc(formatBytes(m.bytes))}</div><div class="faint small mono" title="SHA-256">${esc(String(m.sha256 || "").slice(0, 16))}…</div></div>`).join("");
  }
  if (value !== null && typeof value === "object") return `<span class="mono small">${esc(JSON.stringify(value))}</span>`;
  if (key === "sourceVersion") return `<span class="mono small">${esc(value)}</span>`;
  if (key === "createdOn") return esc(when(value));
  return esc(value);
}

const LANE_ORDER = { Test: 1, PreProd: 2, Prod: 3 };

function fleetOrder(a, b) {
  const la = LANE_ORDER[a.releaseTargetKey] ?? 9;
  const lb = LANE_ORDER[b.releaseTargetKey] ?? 9;
  if (la !== lb) return la - lb;
  const da = a.health === "unavailable" ? 1 : 0;
  const db = b.health === "unavailable" ? 1 : 0;
  if (da !== db) return da - db;
  return a.displayName.localeCompare(b.displayName);
}

function coverageChip(c) {
  let cls = "";
  let text = DEPLOY_TEXT[c.deploy] || c.deploy;
  if (c.signoff === "approved") { cls = "approved"; text = "Approved"; }
  else if (c.signoff === "rejected") { cls = "rejected"; text = "Rejected"; }
  else if (c.signoff === "pending") { cls = "pending"; text = "Awaiting sign-off"; }
  else if (c.deploy === "succeeded") { cls = "deployed"; }
  else if (["running", "waiting", "queued"].includes(c.deploy)) { cls = "pending"; }
  else if (c.deploy === "failed") { cls = "failed"; }
  return `<span class="cov ${cls}"><b>${esc(c.targetName)}</b> ${esc(text)}</span>`;
}

function dotFor(status) {
  const map = { succeeded: "succeeded", approved: "approved", failed: "failed", rejected: "rejected", running: "running", inProgress: "running",
    queued: "queued", waiting: "waiting", pending: "pending", canceled: "", skipped: "", notDeployed: "", notStarted: "" };
  return `<span class="dot ${map[status] ?? ""}"></span>`;
}

// ---------------------------------------------------------------- shell

function signedIn() {
  return Boolean(state.progress?.session?.isSignedIn);
}

function renderAccount() {
  const el = $("#account");
  if (signedIn()) {
    const s = state.progress.session;
    el.innerHTML = `
      <div class="user-chip" title="${esc(s.userName)}">
        <span class="who"><strong>${esc(s.displayName || s.userName)}</strong><span>${esc(state.access?.summary ? "RBAC loaded" : s.userName)}</span></span>
        <span class="avatar">${esc(initials(s.displayName || s.userName))}</span>
      </div>
      <button class="btn btn-ghost btn-sm icon-btn" id="open-settings" title="Settings" aria-label="Settings">⚙</button>
      <button class="btn btn-ghost btn-sm" id="sign-out">Sign out</button>`;
    $("#sign-out").onclick = signOut;
    $("#open-settings").onclick = openSettings;
  } else {
    el.innerHTML = `<button class="btn btn-dark btn-sm" id="sign-in-top">Sign in</button>`;
    $("#sign-in-top").onclick = startSignIn;
  }

  document.querySelectorAll(".tab").forEach(tab => {
    tab.disabled = !signedIn();
    if (tab.dataset.tab === "tenants") tab.hidden = !(signedIn() && state.mt?.enabled);
    if (tab.dataset.tab === state.tab && signedIn()) tab.setAttribute("aria-current", "page");
    else tab.removeAttribute("aria-current");
  });
}

function showView() {
  if (state.tab === "tenants" && !state.mt?.enabled) state.tab = "fleet";
  const views = ["signed-out", ...TABS];
  const active = signedIn() ? state.tab : "signed-out";
  views.forEach(v => { $(`#view-${v}`).hidden = v !== active; });
  if (active === "signed-out") renderLanding();
  if (active === "fleet") renderFleet();
  if (active === "releases") renderReleases();
  if (active === "access") renderAccess();
  if (active === "tenants") renderTenants();
  renderAccount();
}

function setTab(tab) {
  state.tab = tab;
  history.replaceState(null, "", `#${tab}`);
  showView();
  if (tab === "releases" && !state.releases && !state.releasesError) loadReleases();
  if (tab === "tenants") loadTenants();
}

document.querySelectorAll(".tab").forEach(tab => { tab.onclick = () => setTab(tab.dataset.tab); });

// ---------------------------------------------------------------- landing and sign-in

function codeCard(lines) {
  const body = lines.map(line => {
    if (line.startsWith("//")) return `<span class="c">${esc(line)}</span>`;
    return esc(line)
      .replace(/^(await |var |GET |PUT |POST |PATCH )/, m => `<span class="k">${m}</span>`)
      .replace(/(\.[A-Z][A-Za-z]+(?=[.(\[]))/g, m => `<span class="k">${m}</span>`)
      .replace(/(&quot;[^&]*&quot;)/g, m => `<span class="s">${m}</span>`);
  }).join("\n");
  return `<div class="code-card"><div class="dots"><i></i><i></i><i></i></div><pre>${body}</pre></div>`;
}

const LANDING_CODE = [
  "// Power Platform Management SDK for .NET",
  "var client = new ServiceClient(adapter);",
  "await client.Environmentmanagement.Environments.GetAsync();",
  "await client.Dynamics.Environments[id].Finopsproperties.GetAsync();",
  "await client.Dynamics.Environments[id].Finopsadminsettings.PutAsync(settings);",
  "await client.Dynamics.Environments[id].Finopsversions[v].Apply.PostAsync();",
  "// Role-based access control",
  "await client.Authorization.RoleAssignments.GetAsync();",
  "// Azure DevOps: pac package deploy, approvals",
  "GET _apis/pipelines/approvals?$expand=steps"
];

function renderLanding() {
  const p = state.progress;
  const busy = p && ["starting", "waitingForUser", "loadingAccess"].includes(p.session.authenticationState);
  $("#view-signed-out").innerHTML = `
    <div class="landing">
      <div>
        <div class="eyebrow">Finance and operations · Unified ALM</div>
        <h1>Every environment, one release story.</h1>
        <p class="lead">Track health and versions across your finance and operations fleet, manage service-update maintenance, and follow every unified package from build to production sign-off.</p>
        <div class="hero-actions">
          <button class="btn btn-primary" id="landing-sign-in">${busy ? "Continue sign-in" : "Sign in with Microsoft"}</button>
          <span class="muted small">Device code sign-in · your Power Platform role assignments decide what you see.</span>
        </div>
        ${p?.session?.authenticationError ? `<div class="error-box" style="margin-top:16px">${esc(p.session.authenticationError)}</div>` : ""}
        <div class="feature-list">
          ${feature(1, "Fleet health and versions", "finopsproperties, operation errors, and lifecycle operations for every environment you can read.")}
          ${feature(2, "Maintenance you can change", "View and set service-update cadence and days when your role allows it.")}
          ${feature(3, "Build to production", "Pick a pac package build and see where it landed and who signed it off.")}
        </div>
      </div>
      ${codeCard(LANDING_CODE)}
    </div>`;
  $("#landing-sign-in").onclick = startSignIn;
}

function feature(n, title, text) {
  return `<div class="feature"><span class="num">${n}</span><div><strong>${esc(title)}</strong><span>${esc(text)}</span></div></div>`;
}

function openModal(html) {
  $("#modal").innerHTML = html;
  $("#modal-backdrop").hidden = false;
}

function closeModal() {
  $("#modal-backdrop").hidden = true;
  $("#modal").innerHTML = "";
  state.addTarget = null;
  clearInterval(state.signInTimer);
  state.signInTimer = null;
  clearInterval(state.tenantTimer);
  state.tenantTimer = null;
}

function renderSignInModal(prompt) {
  const p = state.progress;
  const steps = p?.steps || [];
  const st = p?.session?.authenticationState;
  const loadingAccess = st === "loadingAccess" || st === "signedIn";
  openModal(`
    <div class="modal-head">
      <div class="eyebrow on-dark">Microsoft identity platform</div>
      <h2 id="modal-title">Connect to Power Platform</h2>
    </div>
    <div class="modal-body">
      ${prompt && !loadingAccess ? `
        <p class="muted">Open the sign-in page and enter this one-time code. Use an account with a Power Platform role assignment.</p>
        <div class="device-code"><code>${esc(prompt.userCode)}</code><button class="btn btn-ghost btn-sm" id="copy-code">Copy</button></div>
        ${link(prompt.verificationUri, "Continue to Microsoft sign-in", "btn btn-primary")}
        <div class="loading"><span class="spinner"></span><span>Waiting for you to finish signing in…</span></div>` : ""}
      ${!prompt && !loadingAccess ? `<div class="loading"><span class="spinner"></span><span>Requesting a device code…</span></div>` : ""}
      ${loadingAccess ? `
        <div class="eyebrow">Initializing Power Platform RBAC</div>
        <div class="rbac-steps">${steps.map((s, i) => rbacStep(s, i)).join("")}</div>` : ""}
      ${p?.session?.authenticationError ? `<div class="error-box">${esc(p.session.authenticationError)}</div>` : ""}
      <div style="display:flex;justify-content:flex-end"><button class="btn btn-ghost btn-sm" id="modal-cancel">Close</button></div>
    </div>`);
  const copy = $("#copy-code");
  if (copy) copy.onclick = () => navigator.clipboard?.writeText(prompt.userCode).then(() => toast("Code copied."));
  $("#modal-cancel").onclick = closeModal;
}

function rbacStep(step, index) {
  return `<div class="rbac-step ${esc(step.status)}"><span class="num">${step.status === "passed" ? "✓" : index + 1}</span>
    <div><strong>${esc(step.label)}</strong><span>${esc(step.detail)}</span></div></div>`;
}

async function startSignIn() {
  let prompt = state.progress?.deviceCode || null;
  renderSignInModal(prompt);
  try {
    if (!prompt) {
      prompt = await api("/api/auth/signin", { method: "POST" });
      state.progress = await api("/api/auth/progress");
      renderSignInModal(prompt);
    }
  } catch (error) {
    if (error.status === 500 && /Already signed in/i.test(error.message)) {
      await refreshSession();
      closeModal();
      return;
    }
    toast(`Sign-in couldn't start: ${error.message}`, true);
    closeModal();
    return;
  }

  clearInterval(state.signInTimer);
  state.signInTimer = setInterval(async () => {
    try {
      state.progress = await api("/api/auth/progress");
      const st = state.progress.session.authenticationState;
      if (state.progress.session.isSignedIn) {
        closeModal();
        await afterSignIn();
      } else if (st === "failed") {
        clearInterval(state.signInTimer);
        renderSignInModal(null);
      } else {
        renderSignInModal(state.progress.deviceCode || prompt);
      }
    } catch (error) {
      console.warn(error);
    }
  }, 2000);
}

async function signOut() {
  await api("/api/auth/signout", { method: "POST" });
  Object.assign(state, { access: null, fleet: null, releases: null, artifact: null, selectedBuild: null, detail: null, mt: null, tenantFleets: {} });
  await refreshSession();
}

async function refreshSession() {
  state.progress = await api("/api/session");
  if (signedIn()) await afterSignIn();
  else showView();
}

async function afterSignIn() {
  state.tab = TABS.includes(location.hash.slice(1)) ? location.hash.slice(1) : "fleet";
  try { state.mt = await api("/api/multitenant"); } catch { state.mt = null; }
  showView();
  try { state.access = await api("/api/access"); } catch (error) { toast(error.message, true); }
  await loadFleet(false);
  if (state.tab === "releases") loadReleases();
  if (state.tab === "tenants") loadTenants();
}

// ---------------------------------------------------------------- fleet

async function loadFleet(refresh) {
  state.fleetError = null;
  if (refresh) { state.fleet = null; renderFleet(); }
  try {
    state.fleet = await api(`/api/fleet${refresh ? "?refresh=true" : ""}`);
    $("#footer-meta").textContent = `Fleet loaded ${when(state.fleet.loadedAt)} · ${state.fleet.accessSummary}`;
  } catch (error) {
    state.fleetError = error.message;
  }
  if (state.tab === "fleet") renderFleet();
  if (state.tab === "releases" && state.artifact) renderReleases();
}

function renderFleet() {
  const root = $("#view-fleet");
  const fleet = state.fleet;
  if (!fleet) {
    root.innerHTML = state.fleetError
      ? `<div class="error-box">${esc(state.fleetError)}</div>`
      : `<div class="loading"><span class="spinner"></span>Reading your finance and operations fleet with the Power Platform Management SDK…</div>`;
    return;
  }

  const envs = fleet.environments.slice().sort(fleetOrder);
  const healthy = envs.filter(e => e.health === "healthy").length;
  const attention = envs.filter(e => e.health !== "healthy").length;
  const releases = [...new Set(envs.map(e => e.application?.release || e.application?.build).filter(Boolean))];
  const latest = envs.map(e => e.application).filter(Boolean).sort((a, b) => compareVersions(b.build, a.build))[0];
  const scheduled = envs.filter(e => e.nextUpdate).length;

  root.innerHTML = `
    <div class="hero">
      <div>
        <div class="eyebrow">Finance and operations fleet</div>
        <h1>Every environment, one release story.</h1>
        <p class="lead">${envs.length} environment${envs.length === 1 ? "" : "s"} visible to you. ${esc(fleet.accessSummary)}</p>
        <div class="hero-actions">
          <button class="btn btn-dark" id="fleet-refresh">Refresh fleet</button>
          <button class="btn btn-ghost" id="go-releases">Follow a build →</button>
          <span class="faint small">Loaded ${esc(ago(fleet.loadedAt))}</span>
        </div>
      </div>
      ${codeCard(["// Calls behind this page", ...fleet.sdkCalls.map(c => `await ${c};`)])}
    </div>

    <div class="kpis">
      ${kpi(envs.length, "Environments you can read")}
      ${kpi(healthy, "Healthy")}
      ${kpi(attention, "Need attention")}
      ${kpi(latest?.release || latest?.build || "—", "Newest version in fleet", true)}
      ${kpi(scheduled, "Service updates scheduled")}
      ${kpi(fleet.hiddenByRbac, "Hidden by your role assignments")}
    </div>

    <section class="card">
      <div class="card-pad section-head" style="padding-bottom:0">
        <div><div class="eyebrow">Version spread</div><h2>Where each environment sits</h2></div>
        <span class="muted small">${releases.length} version${releases.length === 1 ? "" : "s"} running across the fleet</span>
      </div>
      <div class="lanes">${versionLanes(envs)}</div>
    </section>

    <div class="section-head">
      <div><div class="eyebrow">Environments</div><h2>Health, versions, and maintenance</h2></div>
    </div>
    <div class="env-grid">${envs.map(e => envCard(e)).join("") || `<div class="empty">No finance and operations environments are visible to you.</div>`}</div>`;

  $("#fleet-refresh").onclick = () => loadFleet(true);
  $("#go-releases").onclick = () => setTab("releases");
  root.querySelectorAll("[data-env]").forEach(el => { el.onclick = () => openEnvironment(el.dataset.env); });
}

function kpi(value, label, accent = false) {
  return `<div class="card kpi ${accent ? "accent" : ""}"><div class="value">${esc(value)}</div><div class="label">${esc(label)}</div></div>`;
}

function versionLanes(envs) {
  const groups = new Map();
  envs.forEach(e => {
    const key = e.application?.build ? e.application.build.split(".").slice(0, 3).join(".") : "unknown";
    if (!groups.has(key)) groups.set(key, { app: e.application, envs: [] });
    groups.get(key).envs.push(e);
  });
  const keys = [...groups.keys()].sort((a, b) => a === "unknown" ? 1 : b === "unknown" ? -1 : compareVersions(b, a));
  return keys.map((key, i) => {
    const g = groups.get(key);
    const label = key === "unknown"
      ? `<strong>Version unavailable</strong><span>Linked or not readable</span>`
      : `<strong>${esc(g.app?.release || key)}</strong><span>${esc([g.app?.platformUpdate, key].filter(Boolean).join(" · "))}</span>`;
    return `<div class="lane ${i === 0 && key !== "unknown" ? "latest" : ""}"><div class="lane-label">${label}</div>
      <div class="lane-track">${g.envs.map(e => `<button class="env-chip" data-env="${esc(e.id)}"><span class="dot ${esc(e.health)}"></span>${esc(e.displayName)}<small>${esc(e.releaseTargetName || friendlyType(e))}</small></button>`).join("")}</div></div>`;
  }).join("");
}

function meter(observed, max) {
  if (max == null) return "—";
  const n = Math.min(Math.max(max, 0), 12);
  const on = Math.min(observed ?? 0, n);
  return `${esc(observed ?? 0)} of ${esc(max)}<div class="meter">${Array.from({ length: n }, (_, i) => `<i class="${i < on ? "on" : ""}"></i>`).join("")}</div>`;
}

function envCard(e, opts = {}) {
  const v = e.application;
  const m = e.maintenance;
  const remote = opts.tenant || null;
  const firstSignal = e.signals.find(s => s.level !== "good" && s.level !== "info") || e.signals[0];
  const open = remote ? `data-remote-env="${esc(e.id)}" data-remote-tenant="${esc(opts.tenantId)}"` : `data-env="${esc(e.id)}"`;
  return `
    <button class="card env-card ${esc(e.health)} ${remote ? "remote" : ""}" ${open}>
      <div class="top">
        <div><h3>${esc(e.displayName)}</h3><div class="sub">${esc(friendlyType(e))} · ${esc(e.region || "—")}</div></div>
        ${healthPill(e.health)}
      </div>
      <div class="version">
        <strong>${esc(v?.release || (v?.build ? v.build : "Version unavailable"))}</strong>
        ${v?.platformUpdate ? `<span class="pill pill-teal">${esc(v.platformUpdate)}</span>` : ""}
        ${v?.build ? `<span class="faint small mono">${esc(v.build)}</span>` : ""}
      </div>
      <dl class="facts">
        <div><dt>Maintenance</dt><dd>${m?.configured ? `${esc(cadenceLabel(m.cadence))}${m.days?.length ? `<br><span class="muted">${esc(m.days.join(", "))}</span>` : ""}` : `<span class="muted">${esc(m ? "Not configured" : "—")}</span>`}</dd></div>
        <div><dt>Next update</dt><dd>${e.nextUpdate ? `${esc(when(e.nextUpdate.scheduledTime))}<br><span class="muted">${esc(e.nextUpdate.targetApplication || e.nextUpdate.type)}</span>` : `<span class="muted">None scheduled</span>`}</dd></div>
        <div><dt>Interactive AOS</dt><dd>${meter(e.aosObserved, e.aosMax)}</dd></div>
        <div><dt>Batch AOS</dt><dd>${meter(e.batchAosObserved, e.batchAosMax)}</dd></div>
      </dl>
      ${firstSignal ? `<div class="signal"><span class="dot ${esc(firstSignal.level)}"></span><span>${esc(firstSignal.text)}</span></div>` : ""}
      <div class="tags">
        ${remote ? `<span class="pill pill-info">${esc(remote)}</span>` : ""}
        ${e.releaseTargetName ? `<span class="pill pill-info">${remote ? "In FnO-Release" : `Release: ${esc(e.releaseTargetName)}`}</span>` : ""}
        <span class="pill">${esc(e.linkType)}</span>
        ${e.canManage ? `<span class="pill pill-teal">Can manage</span>` : `<span class="pill">Read only</span>`}
        ${e.recentErrorCount ? `<span class="pill pill-bad">${esc(e.recentErrorCount)} errors · 30 d</span>` : ""}
      </div>
    </button>`;
}

// ---------------------------------------------------------------- environment drawer

function openDrawer(html) {
  $("#drawer").innerHTML = html;
  $("#drawer-backdrop").hidden = false;
  document.body.style.overflow = "hidden";
}

function closeDrawer() {
  $("#drawer-backdrop").hidden = true;
  document.body.style.overflow = "";
  state.detail = null;
  state.detailTenant = null;
  state.pendingApply = null;
}

$("#drawer-backdrop").addEventListener("click", event => { if (event.target.id === "drawer-backdrop") closeDrawer(); });
document.addEventListener("keydown", event => {
  if (event.key !== "Escape") return;
  if (!$("#modal-backdrop").hidden) closeModal();
  else if (!$("#drawer-backdrop").hidden) closeDrawer();
});

// tenantId set means an environment in a connected tenant: same panel, read with that tenant's token, read-only.
async function openEnvironment(id, tenantId = null) {
  const summary = tenantId
    ? state.tenantFleets[tenantId]?.data?.environments.find(e => e.id === id)
    : state.fleet?.environments.find(e => e.id === id);
  state.pendingApply = null;
  state.detailTenant = tenantId;
  openDrawer(drawerHead(summary) + `<div class="drawer-body"><div class="loading"><span class="spinner"></span>Loading properties, maintenance, errors, packages, and deployments…</div></div>`);
  wireDrawerClose();
  try {
    state.detail = await api(tenantId
      ? `/api/tenants/${encodeURIComponent(tenantId)}/environments/${encodeURIComponent(id)}`
      : `/api/environments/${encodeURIComponent(id)}`);
    if (state.detailTenant === tenantId) renderDrawer();
  } catch (error) {
    $("#drawer .drawer-body").innerHTML = `<div class="error-box">${esc(error.message)}</div>`;
  }
}

function detailTenantDomain() {
  return state.mt?.tenants.find(t => t.tenantId === state.detailTenant)?.domain || "the other tenant";
}

function drawerHead(e) {
  if (!e) return `<div class="drawer-head"><div class="row"><h2 id="drawer-title">Environment</h2><button class="close" aria-label="Close">×</button></div></div>`;
  const remote = Boolean(state.detailTenant);
  return `
    <div class="drawer-head">
      <div class="row">
        <div>
          <div class="eyebrow on-dark">${esc(friendlyType(e))}${remote ? ` · ${esc(detailTenantDomain())}` : e.releaseTargetName ? ` · ${esc(e.releaseTargetName)} lane` : ""}</div>
          <h2 id="drawer-title">${esc(e.displayName)}</h2>
          <div class="muted small">${e.finOpsUrl ? link(e.finOpsUrl, e.finOpsUrl.replace(/^https:\/\//, "")) : ""}</div>
        </div>
        <button class="close" aria-label="Close">×</button>
      </div>
      <div class="tags">
        ${healthPill(e.health)}
        ${e.application?.release ? `<span class="pill pill-dark">${esc(e.application.release)} · ${esc(e.application.platformUpdate || "")}</span>` : ""}
        <span class="pill pill-dark">${esc(e.linkType)}</span>
        ${remote ? `<span class="pill pill-dark">Other tenant · read only</span>` : `<span class="pill pill-dark">${e.canManage ? "You can manage" : "Read only"}</span>`}
        ${remote && e.releaseTargetKey ? `<span class="pill pill-dark">In FnO-Release</span>` : ""}
      </div>
    </div>`;
}

function wireDrawerClose() {
  $("#drawer .close").onclick = closeDrawer;
}

function renderDrawer() {
  const d = state.detail;
  const e = d.environment;
  const v = e.application;
  openDrawer(drawerHead(e) + `
    <div class="drawer-body">
      <section class="drawer-section">
        <h3>Health signals</h3>
        <div class="signals">${e.signals.map(s => `<div class="signal-row"><span class="dot ${esc(s.level)}"></span><span>${esc(s.text)}</span></div>`).join("")}</div>
      </section>

      ${releaseSection(e)}

      <section class="drawer-section">
        <h3>Finance and operations properties <span class="api">Dynamics.Environments[id].Finopsproperties</span></h3>
        <dl class="props">
          ${prop("Release", v?.release)}
          ${prop("Application build", v?.build, true)}
          ${prop("Platform", [v?.platformUpdate, v?.platformBuild].filter(Boolean).join(" · "), true)}
          ${prop("Deployment type", friendlyType(e))}
          ${prop("Environment type", e.type)}
          ${prop("State", e.state)}
          ${prop("Region", e.region)}
          ${prop("Interactive AOS", e.aosMax != null ? `${e.aosObserved ?? 0} of ${e.aosMax}` : null)}
          ${prop("Batch AOS", e.batchAosMax != null ? `${e.batchAosObserved ?? 0} of ${e.batchAosMax}` : null)}
          ${prop("Environment ID", e.id, true)}
          <div><dt>Dataverse</dt><dd>${e.dataverseUrl ? link(e.dataverseUrl, e.dataverseUrl.replace(/^https:\/\//, "")) : "—"}</dd></div>
          ${prop("Environment group", e.environmentGroupId, true)}
        </dl>
      </section>

      ${maintenanceSection(e)}
      ${updatesSection(d)}
      ${deploymentsSection(d)}
      ${packagesSection(d)}
      ${errorsSection(d)}
      ${operationsSection(d)}
    </div>`);
  wireDrawerClose();
  wireMaintenance(e);
  wireUpdates(e);
  wireReleaseSection(e);
}

function releaseSection(e) {
  if (!state.detailTenant) return "";
  const inRelease = Boolean(e.releaseTargetKey);
  const canChange = state.mt?.canToggle;
  return `
    <section class="drawer-section">
      <h3>Release pipeline <span class="api">FnO-Release · Azure DevOps</span></h3>
      <p class="muted small" style="margin-bottom:12px">${inRelease
        ? `In FnO-Release as <b>${esc(e.releaseTargetName)}</b>, after your home tenant's lanes. Deployments to this environment appear below.`
        : `Add this environment to the end of FnO-Release, after Production. The dashboard creates a service connection to ${esc(detailTenantDomain())}, the deploy and sign-off environments in Azure DevOps, and commits the stage. It doesn't run the pipeline.`}</p>
      <div class="drawer-actions">
        ${!canChange ? `<div class="locked">🔒<span>Only home tenant admins can change the release pipeline.</span></div>`
          : inRelease ? `<button class="btn btn-ghost btn-sm" id="drawer-remove-target">Remove from FnO-Release</button>`
          : `<button class="btn btn-dark btn-sm" id="drawer-add-target">Add to FnO-Release</button>`}
        ${inRelease ? `<button class="btn btn-ghost btn-sm" id="drawer-go-releases">Open Releases</button>` : ""}
      </div>
    </section>`;
}

function wireReleaseSection(e) {
  const tenantId = state.detailTenant;
  const add = $("#drawer-add-target");
  if (add) add.onclick = () => openAddTargetModal({ tenantId, environmentId: e.id });
  const remove = $("#drawer-remove-target");
  if (remove) remove.onclick = () => removeTarget(e.releaseTargetKey, e.displayName);
  const go = $("#drawer-go-releases");
  if (go) go.onclick = () => { closeDrawer(); setTab("releases"); };
}

function prop(label, value, mono = false) {
  return `<div><dt>${esc(label)}</dt><dd class="${mono ? "mono small" : ""}">${value ? esc(value) : "—"}</dd></div>`;
}

function maintenanceSection(e) {
  const m = e.maintenance;
  const days = new Set(m?.days || []);
  const locked = !e.canManage;
  return `
    <section class="drawer-section">
      <h3>Service update maintenance <span class="api">Finopsadminsettings</span></h3>
      ${m && !m.configured ? `<p class="muted small" style="margin-bottom:10px">${esc(m.message || "Maintenance preferences haven't been configured for this environment yet.")}</p>` : ""}
      <div class="form-row">
        <label class="field">Update cadence
          <select id="m-cadence" ${locked ? "disabled" : ""}>
            ${CADENCES.map(c => `<option value="${c.value}" ${m?.cadence === c.value ? "selected" : ""}>${esc(c.label)}</option>`).join("")}
          </select>
        </label>
      </div>
      <div style="margin-top:12px">
        <div class="field" style="margin-bottom:6px">Preferred days</div>
        <div class="day-chips">${DAYS.map(day => `<label class="day-chip"><input type="checkbox" value="${day}" ${days.has(day) ? "checked" : ""} ${locked ? "disabled" : ""}><span>${day.slice(0, 3)}</span></label>`).join("")}</div>
      </div>
      <div style="margin-top:14px">
        ${locked
          ? `<div class="locked">🔒<span>${state.detailTenant
              ? `Read only. Environments in ${esc(detailTenantDomain())} can't be changed from this dashboard.`
              : `Read only. Saving maintenance needs a Power Platform role with environment write permission at this environment, its group, or the tenant${state.access?.honorEntraAdminRoles ? ", or an Entra admin role" : ""}.`}</span></div>`
          : `<button class="btn btn-dark" id="m-save">Save maintenance</button>`}
      </div>
    </section>`;
}

function wireMaintenance(e) {
  const save = $("#m-save");
  if (!save) return;
  save.onclick = async () => {
    const cadence = $("#m-cadence").value;
    const days = [...document.querySelectorAll(".day-chip input:checked")].map(i => i.value);
    if (!days.length) { toast("Choose at least one day.", true); return; }
    save.disabled = true;
    save.innerHTML = `<span class="spinner"></span> Saving`;
    try {
      const result = await api(`/api/environments/${encodeURIComponent(e.id)}/maintenance`, { method: "PUT", body: { cadence, days } });
      toast(`Maintenance saved: ${cadenceLabel(result.cadence)} on ${(result.days || []).join(", ")}.`);
      await loadFleet(false);
      await openEnvironment(e.id);
    } catch (error) {
      toast(error.message, true);
      save.disabled = false;
      save.textContent = "Save maintenance";
    }
  };
}

function updatesSection(d) {
  const e = d.environment;
  const scheduled = d.scheduledUpdates || [];
  const versions = (d.availableVersions || []).slice().sort((a, b) => compareVersions(b.version, a.version));
  return `
    <section class="drawer-section">
      <h3>Service updates <span class="api">Finopsversions</span></h3>
      ${scheduled.length ? `<div class="signals" style="margin-bottom:12px">${scheduled.map(s => `<div class="signal-row"><span class="dot info"></span><span><b>${esc(s.type)}${s.subType ? ` · ${esc(s.subType)}` : ""}</b> scheduled ${esc(s.scheduledTime ? dayFormat.format(new Date(s.scheduledTime)) : "—")}${s.window ? ` (${esc(s.window)})` : ""}${s.targetApplication ? ` → ${esc(s.targetApplication)}` : ""}</span></div>`).join("")}</div>` : ""}
      <div class="version-list">
        ${versions.length ? versions.map(v => `
          <div class="version-row">
            <strong class="mono">${esc(v.version)}</strong>
            <span class="grow">${v.releaseStage ? `<span class="pill">${esc(v.releaseStage)}</span>` : ""}</span>
            ${e.canManage ? `<button class="btn btn-ghost btn-sm" data-apply="${esc(v.version)}">Apply…</button>` : ""}
          </div>
          ${state.pendingApply === v.version ? `
            <div class="confirm-box">
              <span class="small">Type <b>${esc(e.displayName)}</b> to schedule ${esc(v.version)} now.</span>
              <input type="text" id="apply-confirm" autocomplete="off" aria-label="Environment name">
              <button class="btn btn-dark btn-sm" id="apply-go">Apply update</button>
            </div>` : ""}`).join("") : `<div class="empty">No newer versions are offered for this environment.</div>`}
      </div>
    </section>`;
}

function wireUpdates(e) {
  document.querySelectorAll("[data-apply]").forEach(btn => {
    btn.onclick = () => { state.pendingApply = btn.dataset.apply; renderDrawer(); $("#apply-confirm")?.focus(); };
  });
  const go = $("#apply-go");
  if (!go) return;
  go.onclick = async () => {
    go.disabled = true;
    try {
      const result = await api(`/api/environments/${encodeURIComponent(e.id)}/versions/${encodeURIComponent(state.pendingApply)}/apply`,
        { method: "POST", body: { confirm: $("#apply-confirm").value } });
      toast(`Update requested${result.operationId ? ` (operation ${result.operationId})` : ""}.`);
      state.pendingApply = null;
      await openEnvironment(e.id);
    } catch (error) {
      toast(error.message, true);
      go.disabled = false;
    }
  };
}

function deploymentsSection(d) {
  const rows = d.deployments || [];
  return `
    <section class="drawer-section">
      <h3>Azure DevOps deployments <span class="api">environmentdeploymentrecords</span></h3>
      ${d.deploymentsError ? `<div class="error-box">${esc(d.deploymentsError)}</div>` : ""}
      ${rows.length ? `<div class="table-wrap"><table>
        <thead><tr><th>Stage</th><th>Artifact</th><th>Result</th><th>When</th><th>Run</th></tr></thead>
        <tbody>${rows.map(r => `<tr>
          <td>${esc(r.stageName)}<div class="faint small">${esc(r.adoEnvironment)}</div></td>
          <td class="mono">${esc(r.artifactVersion || "—")}</td>
          <td>${dotFor(r.result)} ${esc(r.role === "signoff" ? (SIGNOFF_TEXT[r.approval?.status] || r.result) : (DEPLOY_TEXT[r.result] || r.result))}
            ${r.approval?.approver ? `<div class="faint small">by ${esc(r.approval.approver)}</div>` : ""}</td>
          <td class="nowrap">${esc(when(r.started))}<div class="faint small">${esc(duration(r.started, r.finished))}</div></td>
          <td>${link(r.runUrl, r.runName)}</td></tr>`).join("")}</tbody></table></div>`
        : (d.deploymentsError ? "" : `<div class="empty">No pipeline deployments target this environment yet.</div>`)}
    </section>`;
}

function packagesSection(d) {
  const rows = d.packages || [];
  return `
    <section class="drawer-section">
      <h3>Unified package history <span class="api">Dataverse msprov_fnopackages</span></h3>
      ${d.packagesError ? `<div class="error-box">${esc(d.packagesError)}</div>` : ""}
      ${rows.length ? `<div class="table-wrap"><table>
        <thead><tr><th>Package</th><th>Status</th><th>Type</th><th>Created</th></tr></thead>
        <tbody>${rows.map(p => `<tr>
          <td>${esc(p.name)}<div class="faint small">${esc(p.createdBy || "")}</div></td>
          <td>${dotFor(/success|complete/i.test(p.status) ? "succeeded" : /fail|error/i.test(p.status) ? "failed" : "running")} ${esc(p.status)}</td>
          <td>${esc([p.releaseType, p.buildType].filter(Boolean).join(" · ") || "—")}</td>
          <td class="nowrap">${esc(when(p.createdOn))}<div class="faint small">${esc(ago(p.modifiedOn))}</div></td></tr>`).join("")}</tbody></table></div>`
        : (d.packagesError ? "" : `<div class="empty">No pac package deployments recorded in Dataverse.</div>`)}
    </section>`;
}

function errorsSection(d) {
  const rows = d.errors || [];
  return `
    <section class="drawer-section">
      <h3>Operation errors <span class="api">Operationerrors</span></h3>
      ${rows.length ? `<div class="table-wrap"><table>
        <thead><tr><th>Operation</th><th>Error</th><th>When</th></tr></thead>
        <tbody>${rows.slice(0, 15).map(r => `<tr>
          <td>${esc(r.operationType)}<div class="faint small">${esc(r.failedAction || "")}</div></td>
          <td><b>${esc(r.errorCode || "")}</b><div class="small muted">${esc((r.message || "").slice(0, 280))}</div></td>
          <td class="nowrap">${esc(when(r.failedAt))}</td></tr>`).join("")}</tbody></table></div>`
        : `<div class="empty">No failed operations reported.</div>`}
    </section>`;
}

function operationsSection(d) {
  const rows = d.operations || [];
  return `
    <section class="drawer-section">
      <h3>Lifecycle operations <span class="api">Environmentmanagement…Operations</span></h3>
      ${d.operationsError ? `<div class="error-box">${esc(d.operationsError)}</div>` : ""}
      ${rows.length ? `<div class="table-wrap"><table>
        <thead><tr><th>Operation</th><th>Status</th><th>Started</th><th>Requested by</th></tr></thead>
        <tbody>${rows.slice(0, 15).map(o => `<tr>
          <td>${esc(o.name)}</td>
          <td>${dotFor(/succeed/i.test(o.status) ? "succeeded" : /fail/i.test(o.status) ? "failed" : /run|progress/i.test(o.status) ? "running" : "")} ${esc(o.status)}</td>
          <td class="nowrap">${esc(when(o.started))}<div class="faint small">${esc(duration(o.started, o.ended))}</div></td>
          <td>${esc(o.requestedBy || "—")}</td></tr>`).join("")}</tbody></table></div>`
        : (d.operationsError ? "" : `<div class="empty">No lifecycle operations returned.</div>`)}
    </section>`;
}

// ---------------------------------------------------------------- releases

async function loadReleases() {
  state.releasesError = null;
  state.releases = null;
  renderReleases();
  try {
    state.releases = await api("/api/artifacts");
    const remoteTenants = new Set(state.releases.targets.filter(t => t.managed).map(t => t.tenantId));
    (state.mt?.tenants || [])
      .filter(t => remoteTenants.has(t.tenantId) && t.state === "connected" && !state.tenantFleets[t.tenantId])
      .forEach(t => loadTenantFleet(t.tenantId, false));
    const first = state.releases.artifacts.find(a => a.buildId === state.selectedBuild) || state.releases.artifacts[0];
    if (first) await selectArtifact(first.buildId);
  } catch (error) {
    state.releasesError = error.message;
  }
  renderReleases();
}

async function selectArtifact(buildId) {
  state.selectedBuild = buildId;
  state.artifact = null;
  state.artifactError = null;
  renderReleases();
  try {
    state.artifact = await api(`/api/artifacts/${buildId}`);
  } catch (error) {
    state.artifactError = error.message;
  }
  if (state.selectedBuild === buildId) renderReleases();
}

function renderReleases() {
  const root = $("#view-releases");
  if (!root || state.tab !== "releases") return;
  const r = state.releases;
  const canAdd = state.mt?.enabled && state.mt?.canToggle;
  root.innerHTML = `
    <div class="section-head">
      <div>
        <div class="eyebrow">Azure DevOps · pac package build and deploy</div>
        <h2>Follow a unified package from build to production</h2>
        <p class="muted" style="margin-top:6px;max-width:72ch">Select a build artifact to see every environment it was deployed to with <code>pac package deploy</code>, and whether the post-deployment sign-off was approved.</p>
      </div>
      <div class="actions">
        ${canAdd ? `<button class="btn btn-dark" id="rel-add-target" title="Add an environment from a connected tenant to the end of the release">Add environment</button>` : ""}
        <button class="btn btn-ghost" id="rel-refresh">Refresh</button>
      </div>
    </div>
    ${state.releasesError ? `<div class="error-box">${esc(state.releasesError)}</div>` : ""}
    ${!r && !state.releasesError ? `<div class="loading"><span class="spinner"></span>Reading FnO-Build runs and FnO-Release timelines…</div>` : ""}
    ${r ? `
      <div class="releases-layout">
        <section class="card">
          <div class="card-pad" style="padding-bottom:10px"><div class="eyebrow">Build artifacts</div><div class="muted small">${r.artifacts.length} recent FnO-Build runs</div></div>
          <div class="artifact-list" role="listbox" aria-label="Build artifacts">
            ${r.artifacts.map(artifactItem).join("") || `<div class="empty card-pad">No builds yet.</div>`}
          </div>
        </section>
        <div style="display:flex;flex-direction:column;gap:16px">${artifactDetail()}</div>
      </div>` : ""}`;
  $("#rel-refresh").onclick = loadReleases;
  const addTarget = $("#rel-add-target");
  if (addTarget) addTarget.onclick = () => openAddTargetModal();
  root.querySelectorAll("[data-build]").forEach(el => { el.onclick = () => selectArtifact(parseInt(el.dataset.build, 10)); });
  root.querySelectorAll("[data-approve]").forEach(el => { el.onclick = () => decide(el.dataset.approve, el.dataset.decision, el.dataset.target); });
  root.querySelectorAll("[data-open-env]").forEach(el => { el.onclick = () => openEnvironment(el.dataset.openEnv, el.dataset.openTenant || null); });
  root.querySelectorAll("[data-remove-target]").forEach(el => { el.onclick = () => removeTarget(el.dataset.removeTarget, el.dataset.label); });
}

function artifactItem(a) {
  const ok = a.result === "succeeded" || a.result === "partiallySucceeded";
  const status = a.status === "completed" ? (a.result || "completed") : a.status;
  return `
    <button class="artifact" role="option" data-build="${a.buildId}" aria-selected="${a.buildId === state.selectedBuild}">
      <div class="line1"><strong>${esc(a.buildNumber)}</strong><span class="pill ${ok ? "pill-good" : a.result === "failed" ? "pill-bad" : "pill-info"}">${esc(humanize(status))}</span></div>
      <div class="meta">
        <span>${esc((a.sourceBranch || "").replace("refs/heads/", ""))} · <span class="mono">${esc((a.sourceVersion || "").slice(0, 7))}</span></span>
        <span>${esc(a.requestedFor || "")}</span>
        <span>${esc(ago(a.finishTime || a.queueTime))}</span>
      </div>
      ${a.compiledAgainst ? `<div class="meta"><span>Compiled against ${esc(a.compiledAgainst)}</span>${a.models?.length ? `<span>${esc(a.models.join(", "))}</span>` : ""}</div>` : ""}
      ${ok ? `<div class="coverage">${a.coverage.map(coverageChip).join("")}</div>` : ""}
    </button>`;
}

function artifactDetail() {
  if (state.artifactError) return `<div class="error-box">${esc(state.artifactError)}</div>`;
  const d = state.artifact;
  if (!d) return state.selectedBuild ? `<div class="loading"><span class="spinner"></span>Following build ${esc(state.selectedBuild)} through release runs, approvals, and environments…</div>` : "";
  const a = d.artifact;
  const manifest = d.manifest || {};
  return `
    <section class="promotion">
      <div class="head">
        <div>
          <div class="eyebrow on-dark">Build ${esc(a.buildNumber)}</div>
          <h2>Where this artifact is deployed</h2>
          <div class="sub">${esc(a.models?.join(", ") || "Unified package")}${a.compiledAgainst ? ` · compiled against ${esc(a.compiledAgainst)}` : ""}</div>
        </div>
        ${link(a.webUrl, "Open build in Azure DevOps", "btn btn-cyan btn-sm")}
      </div>
      <div class="stages" style="--stage-cols:${Math.min(Math.max(d.targets.length, 1), 4)}">${d.targets.map((t, i) => stageCard(t, i)).join("")}</div>
    </section>
    <div class="detail-grid">
      <section class="card card-pad">
        <div class="eyebrow">Build manifest</div>
        <h3 style="margin:4px 0 12px">build-manifest.json</h3>
        ${Object.keys(manifest).length ? `<dl class="manifest">${Object.entries(manifest).map(([k, v]) => `<dt>${esc(k)}</dt><dd>${manifestValue(k, v)}</dd>`).join("")}</dl>` : `<div class="empty">No manifest found in the UnifiedPackage artifact.</div>`}
      </section>
      <section class="card card-pad">
        <div class="eyebrow">FnO-Release runs</div>
        <h3 style="margin:4px 0 12px">Runs that consumed this build</h3>
        ${d.releaseRuns.length ? `<div class="table-wrap"><table><thead><tr><th>Run</th><th>State</th><th>Created</th></tr></thead><tbody>
          ${d.releaseRuns.map(run => `<tr><td>${link(run.url, run.name)}</td><td>${dotFor(run.result === "succeeded" ? "succeeded" : run.result === "failed" ? "failed" : run.state === "inProgress" ? "running" : "")} ${esc(humanize(run.result || run.state))}</td><td class="nowrap">${esc(when(run.created))}</td></tr>`).join("")}
        </tbody></table></div>` : `<div class="empty">No release runs have used this build yet.</div>`}
      </section>
    </div>`;
}

function stageCard(t, index) {
  const target = (state.releases?.targets || []).find(x => x.key === t.targetKey);
  const remote = Boolean(target?.managed);
  const env = remote
    ? state.tenantFleets[target.tenantId]?.data?.environments.find(e => e.id === t.powerPlatformEnvironmentId)
    : state.fleet?.environments.find(e => e.id === t.powerPlatformEnvironmentId);
  const tenantConnected = remote && state.mt?.tenants.some(x => x.tenantId === target.tenantId && x.state === "connected");
  const approval = t.approval;
  const pending = t.signoff === "pending" && approval?.approvalId;
  const stateClass = t.signoff === "approved" ? "state-approved" : pending ? "state-pending" : "";
  return `
    <div class="stage ${stateClass} ${remote ? "cross-tenant" : ""}">
      <div class="title"><span class="num">${index + 1}</span><div><strong>${esc(t.targetName)}</strong><span>${esc(env?.displayName || target?.environmentName || t.powerPlatformEnvironmentId)}${env?.application?.release ? ` · now on ${esc(env.application.release)}` : ""}</span></div></div>
      ${remote ? `<span class="pill pill-cross" title="${esc(target.tenantDomain || target.tenantId)}">Cross-tenant</span>` : ""}
      <div class="step">${dotFor(t.deploy)}<div><b>${esc(DEPLOY_TEXT[t.deploy] || t.deploy)}</b>
        <div class="detail">${t.deployStarted ? `${esc(when(t.deployStarted))}${t.deployFinished ? ` · ${esc(duration(t.deployStarted, t.deployFinished))}` : ` · ${esc(duration(t.deployStarted))} so far`}` : "pac package deploy"}</div>
        ${t.deployDetail ? `<div class="detail">${esc(t.deployDetail)}</div>` : ""}</div></div>
      <div class="step">${dotFor(t.signoff)}<div><b>${esc(SIGNOFF_TEXT[t.signoff] || t.signoff)}</b>
        <div class="detail">${approval?.decidedOn ? `${esc(approval.approver || "")} · ${esc(when(approval.decidedOn))}` : approval?.createdOn ? `Requested ${esc(ago(approval.createdOn))}${approval.approver ? ` · ${esc(approval.approver)}` : ""}` : "Post-deployment approval"}</div>
        ${approval?.comment ? `<div class="detail">“${esc(approval.comment)}”</div>` : ""}</div></div>
      ${pending ? `
        <textarea id="comment-${esc(t.targetKey)}" placeholder="Comment for the approval record (optional)"></textarea>
        <div class="actions">
          <button class="btn btn-cyan btn-sm" data-approve="${esc(approval.approvalId)}" data-decision="approved" data-target="${esc(t.targetKey)}">Approve</button>
          <button class="btn btn-ghost btn-sm" data-approve="${esc(approval.approvalId)}" data-decision="rejected" data-target="${esc(t.targetKey)}">Reject</button>
        </div>` : ""}
      ${t.releaseRunUrl ? `<div class="detail small">${link(t.releaseRunUrl, `Release ${t.releaseRunName || t.releaseRunId}`)}</div>` : ""}
      ${remote ? `
        <div class="actions">
          ${tenantConnected
            ? `<button class="btn btn-ghost btn-sm" data-open-env="${esc(t.powerPlatformEnvironmentId)}" data-open-tenant="${esc(target.tenantId)}">Environment details</button>`
            : `<span class="detail small">Connect ${esc(target.tenantDomain || "the tenant")} on the Tenants tab to see details.</span>`}
          ${state.mt?.canToggle ? `<button class="btn btn-ghost btn-sm" data-remove-target="${esc(target.key)}" data-label="${esc(target.environmentName || target.key)}">Remove</button>` : ""}
        </div>`
        : env ? `<div><button class="btn btn-ghost btn-sm" data-open-env="${esc(env.id)}">Environment details</button></div>` : ""}
    </div>`;
}

async function decide(approvalId, status, targetKey) {
  const comment = $(`#comment-${CSS.escape(targetKey)}`)?.value || null;
  document.querySelectorAll(`[data-approve="${CSS.escape(approvalId)}"]`).forEach(b => { b.disabled = true; });
  try {
    await api(`/api/approvals/${encodeURIComponent(approvalId)}`, { method: "POST", body: { status, comment } });
    toast(status === "approved" ? "Sign-off approved in Azure DevOps." : "Sign-off rejected in Azure DevOps.");
    state.releases = await api("/api/artifacts").catch(() => state.releases);
    await selectArtifact(state.selectedBuild);
  } catch (error) {
    toast(error.message, true);
    document.querySelectorAll(`[data-approve="${CSS.escape(approvalId)}"]`).forEach(b => { b.disabled = false; });
  }
}

// ---------------------------------------------------------------- cross-tenant release targets

function findRemoteEnv(tenantId, environmentId) {
  const tenant = state.mt?.tenants.find(t => t.tenantId === tenantId);
  const env = state.tenantFleets[tenantId]?.data?.environments.find(e => e.id === environmentId);
  return tenant && env ? { tenant, env } : null;
}

async function openAddTargetModal(preselect = null) {
  state.addTarget = { selected: preselect, busy: false, result: null, error: null };
  renderAddTargetModal();
  try { state.mt = await api("/api/multitenant"); } catch { /* keep the last view */ }
  const connected = (state.mt?.tenants || []).filter(t => t.state === "connected");
  await Promise.all(connected.filter(t => !state.tenantFleets[t.tenantId]?.data).map(t => loadTenantFleet(t.tenantId, false)));
  renderAddTargetModal();
}

function renderAddTargetModal() {
  const a = state.addTarget;
  if (!a) return;
  const pipeline = state.releases?.releasePipeline || "FnO-Release";
  const last = (state.releases?.targets || []).slice(-1)[0];
  let body;
  if (a.result) {
    body = `
      <div class="signals result-steps">${a.result.steps.map(s => `<div class="signal-row"><span class="dot good"></span><span><b>${esc(s.title)}.</b> ${esc(s.detail)}${s.url ? ` ${link(s.url, "Open")}` : ""}</span></div>`).join("")}</div>
      <div style="display:flex;justify-content:flex-end;gap:8px">
        ${a.result.commitUrl ? link(a.result.commitUrl, "View commit", "btn btn-ghost btn-sm") : ""}
        <button class="btn btn-dark btn-sm" id="modal-cancel">Done</button>
      </div>`;
  } else {
    const connected = (state.mt?.tenants || []).filter(t => t.state === "connected");
    const groups = !state.mt?.enabled ? `<div class="empty">Turn on multi-tenant mode in Settings, then connect a tenant.</div>`
      : !connected.length ? `<div class="empty">No connected tenants yet. Connect one on the Tenants tab first.</div>`
      : connected.map(t => {
          const f = state.tenantFleets[t.tenantId];
          const rows = !f || f.loading ? `<div class="loading"><span class="spinner"></span>Reading environments in ${esc(t.domain)}…</div>`
            : f.error ? `<div class="error-box">${esc(f.error)}</div>`
            : f.data.environments.map(e => {
                const added = Boolean(e.releaseTargetKey);
                const pressed = a.selected?.tenantId === t.tenantId && a.selected?.environmentId === e.id;
                return `
                  <button class="pick" data-pick-env="${esc(e.id)}" data-pick-tenant="${esc(t.tenantId)}" aria-pressed="${pressed}" ${added || a.busy ? "disabled" : ""}>
                    <span><strong>${esc(e.displayName)}</strong><small>${esc(friendlyType(e))} · ${esc(e.application?.release || e.application?.build || "version unavailable")}</small></span>
                    ${added ? `<span class="pill pill-info">In ${esc(pipeline)}</span>` : pressed ? `<span class="pill pill-teal">Selected</span>` : ""}
                  </button>`;
              }).join("") || `<div class="empty">No finance and operations environments in ${esc(t.domain)}.</div>`;
          return `<div class="pick-group">${esc(t.domain)}</div>${rows}`;
        }).join("");
    const selected = a.selected && findRemoteEnv(a.selected.tenantId, a.selected.environmentId);
    body = `
      <p class="muted small">Pick an environment discovered in a connected tenant. It's added to the end of ${esc(pipeline)}${last ? `, after ${esc(last.environmentName || last.displayName)}` : ""}. Nothing runs.</p>
      <div class="pick-list">${groups}</div>
      ${selected ? `
        <div class="signals">
          <div class="signal-row"><span class="dot info"></span><span>A <b>PowerPlatform-*</b> service connection to ${esc(selected.tenant.domain)} using workload identity federation.</span></div>
          <div class="signal-row"><span class="dot info"></span><span>Azure DevOps environments for the deployment and your post-deployment sign-off.</span></div>
          <div class="signal-row"><span class="dot info"></span><span>A stage for <b>${esc(selected.env.displayName)}</b> after ${esc(last?.signoffStage || "the last sign-off")}, compiled with a preview run, then committed.</span></div>
        </div>` : ""}
      ${a.error ? `<div class="error-box">${esc(a.error)}</div>` : ""}
      <div style="display:flex;justify-content:flex-end;gap:8px">
        <button class="btn btn-ghost btn-sm" id="modal-cancel" ${a.busy ? "disabled" : ""}>Cancel</button>
        <button class="btn btn-dark btn-sm" id="add-target-go" ${selected && !a.busy ? "" : "disabled"}>${a.busy ? `<span class="spinner"></span> Adding to ${esc(pipeline)}` : `Add to ${esc(pipeline)}`}</button>
      </div>`;
  }

  openModal(`
    <div class="modal-head">
      <div class="eyebrow on-dark">Releases · cross-tenant</div>
      <h2 id="modal-title">${a.result ? esc(a.result.summary) : "Add an environment to the release"}</h2>
    </div>
    <div class="modal-body">${body}</div>`);
  $("#modal-cancel").onclick = async () => {
    const changed = Boolean(a.result);
    state.addTarget = null;
    closeModal();
    if (changed) await refreshAfterTargetChange();
  };
  document.querySelectorAll("[data-pick-env]").forEach(b => {
    b.onclick = () => { a.selected = { tenantId: b.dataset.pickTenant, environmentId: b.dataset.pickEnv }; a.error = null; renderAddTargetModal(); };
  });
  const go = $("#add-target-go");
  if (go) go.onclick = async () => {
    a.busy = true;
    a.error = null;
    renderAddTargetModal();
    try {
      a.result = await api("/api/release/targets", { method: "POST", body: a.selected });
    } catch (error) {
      a.error = error.message;
    }
    a.busy = false;
    if (state.addTarget === a) renderAddTargetModal();
    else if (a.result) await refreshAfterTargetChange();
  };
}

async function removeTarget(key, label) {
  if (!confirm(`Remove ${label} from FnO-Release? This commits the stage removal, then deletes its Azure DevOps environments and service connection.`)) return;
  try {
    const result = await api(`/api/release/targets/${encodeURIComponent(key)}`, { method: "DELETE" });
    toast(result.summary);
    await refreshAfterTargetChange();
  } catch (error) {
    toast(error.message, true);
  }
}

async function refreshAfterTargetChange() {
  const jobs = Object.keys(state.tenantFleets).map(id => loadTenantFleet(id, false));
  if (state.tab === "releases") jobs.push(loadReleases());
  else { state.releases = null; state.artifact = null; }
  if (state.detail && state.detailTenant) jobs.push(openEnvironment(state.detail.environment.id, state.detailTenant));
  await Promise.all(jobs);
}

async function resetDemo(turnOffMultiTenant, button) {
  if (!confirm("Reset the demo? This removes the stages added from other tenants, deletes the Azure DevOps environments and service connections the dashboard created, and forgets every added tenant.")) return;
  button.disabled = true;
  button.innerHTML = `<span class="spinner"></span> Resetting`;
  try {
    const result = await api("/api/demo/reset", { method: "POST", body: { turnOffMultiTenant } });
    state.tenantFleets = {};
    state.releases = null;
    state.artifact = null;
    try { state.mt = await api("/api/multitenant"); } catch { state.mt = null; }
    closeDrawer();
    openModal(`
      <div class="modal-head"><div class="eyebrow on-dark">Demo reset</div><h2 id="modal-title">${esc(result.summary)}</h2></div>
      <div class="modal-body">
        <div class="signals result-steps">${result.steps.map(s => `<div class="signal-row"><span class="dot good"></span><span><b>${esc(s.title)}.</b> ${esc(s.detail)}${s.url ? ` ${link(s.url, "Open")}` : ""}</span></div>`).join("")}</div>
        <div style="display:flex;justify-content:flex-end"><button class="btn btn-dark btn-sm" id="modal-cancel">Done</button></div>
      </div>`);
    $("#modal-cancel").onclick = closeModal;
    showView();
    if (state.tab === "releases") loadReleases();
  } catch (error) {
    toast(error.message, true);
    button.disabled = false;
    button.textContent = "Reset demo";
  }
}

// ---------------------------------------------------------------- access

function renderAccess() {
  const root = $("#view-access");
  const a = state.access;
  if (!a) {
    root.innerHTML = `<div class="loading"><span class="spinner"></span>Loading your role assignments…</div>`;
    return;
  }
  const steps = state.progress?.steps || [];
  root.innerHTML = `
    <div class="section-head">
      <div>
        <div class="eyebrow">Role-based access control</div>
        <h2>What you can see and change</h2>
        <p class="muted" style="margin-top:6px;max-width:72ch">${esc(a.summary)}</p>
      </div>
    </div>
    <div class="access-grid">
      <section class="card card-pad">
        <div style="display:flex;gap:14px;align-items:center">
          <span class="avatar" style="width:46px;height:46px;font-size:16px">${esc(initials(a.user.displayName))}</span>
          <div><h3>${esc(a.user.displayName)}</h3><div class="muted small">${esc(a.user.userName)}</div></div>
        </div>
        <div class="tags" style="display:flex;gap:6px;flex-wrap:wrap;margin:16px 0">
          ${a.canReadTenant ? `<span class="pill pill-teal">Reads every environment</span>` : `<span class="pill">Scoped read</span>`}
          ${a.canManageTenant ? `<span class="pill pill-teal">Manages every environment</span>` : `<span class="pill">Scoped or no manage</span>`}
        </div>
        <label class="switch"><input type="checkbox" id="honor-entra" ${a.honorEntraAdminRoles ? "checked" : ""}> Honor Microsoft Entra admin roles</label>
        <p class="muted small" style="margin-top:8px">Turn off to gate maintenance and update actions purely on Power Platform role assignments, exactly like the admin center's RBAC preview.</p>
        ${a.directoryRoles.length ? `<div style="margin-top:14px;display:flex;gap:6px;flex-wrap:wrap">${a.directoryRoles.map(r => `<span class="pill ${r.grantsManage ? "pill-info" : ""}">${esc(r.name)}${r.grantsManage ? " · manage" : ""}</span>`).join("")}</div>` : ""}
        ${a.warnings.length ? `<div class="signals" style="margin-top:14px">${a.warnings.map(w => `<div class="signal-row"><span class="dot warn"></span><span>${esc(w)}</span></div>`).join("")}</div>` : ""}
      </section>
      <section class="card card-pad">
        <div class="eyebrow">How access was resolved</div>
        <h3 style="margin:4px 0 14px">RBAC initialization at sign-in</h3>
        <div class="rbac-steps">${steps.map((s, i) => rbacStep(s, i)).join("")}</div>
      </section>
    </div>
    <section class="card">
      <div class="card-pad" style="padding-bottom:6px"><div class="eyebrow">Role assignments</div><h3 style="margin-top:4px">Authorization.RoleAssignments for you</h3></div>
      <div class="table-wrap" style="padding:0 12px 12px">
        ${a.assignments.length ? `<table><thead><tr><th>Role</th><th>Scope</th><th>Read</th><th>Manage</th><th>Permissions</th></tr></thead><tbody>
          ${a.assignments.map(x => `<tr>
            <td><b>${esc(x.roleName)}</b><div class="faint small mono">${esc(x.roleDefinitionId)}</div></td>
            <td>${esc(x.scopeKind)}<div class="faint small mono">${esc(x.scope)}</div></td>
            <td>${x.canRead ? `<span class="pill pill-good">Yes</span>` : `<span class="pill">No</span>`}</td>
            <td>${x.canManage ? `<span class="pill pill-good">Yes</span>` : `<span class="pill">No</span>`}</td>
            <td class="small mono">${esc(x.permissions.slice(0, 6).join(", "))}${x.permissions.length > 6 ? ` +${x.permissions.length - 6}` : ""}</td></tr>`).join("")}
        </tbody></table>` : `<div class="empty card-pad">No Power Platform role assignments found for you.</div>`}
      </div>
    </section>`;
  $("#honor-entra").onchange = async event => {
    try {
      state.access = await api(`/api/access/entra-roles?honor=${event.target.checked}`, { method: "POST" });
      toast(event.target.checked ? "Entra admin roles now grant manage." : "Manage now comes from Power Platform RBAC only.");
      renderAccess();
      loadFleet(false);
    } catch (error) {
      toast(error.message, true);
      event.target.checked = !event.target.checked;
    }
  };
}

// ---------------------------------------------------------------- settings and multi-tenant mode (preview)

function openSettings() {
  const mt = state.mt;
  openModal(`
    <div class="modal-head">
      <div class="eyebrow on-dark">Dashboard</div>
      <h2 id="modal-title">Settings</h2>
    </div>
    <div class="modal-body">
      ${!mt?.configured ? `<div class="error-box">Multi-tenant mode needs MultiTenant:ClientId in appsettings.json.</div>` : `
        <label class="switch"><input type="checkbox" id="mt-toggle" ${mt.enabled ? "checked" : ""} ${mt.canToggle ? "" : "disabled"}> Multi-tenant mode <span class="pill pill-info" style="margin-left:6px">Preview</span></label>
        <p class="muted small">Connect other Microsoft Entra tenants and read their finance and operations environments next to your own. Other tenants are read-only.</p>
        <div class="eyebrow">How it stays secure</div>
        <div class="signals">
          ${[
            ["One multi-tenant app, no secrets", `App ID ${mt.clientId}. Power Platform API read permissions, plus Dataverse sign-in so the details panel can read package history. The dashboard only reads other tenants.`],
            ["Each tenant decides", "A tenant admin approves the app once, and you sign in with an account from that tenant. Their roles decide what you see."],
            ["Tokens stay in their tenant", "Every token's tenant ID is checked against the tenant you added. One tenant's token is never used for another."],
            ["Release changes stay home", "Adding an environment to the release creates resources and a commit in your home Azure DevOps project only."],
            ["You control the list", "Only tenants added here can be connected. Turning this off or signing out disconnects every tenant."]
          ].map(([t, d]) => `<div class="signal-row"><span class="dot good"></span><span><b>${esc(t)}.</b> ${esc(d)}</span></div>`).join("")}
        </div>
        ${mt.canToggle ? `
          <div class="eyebrow" style="margin-top:4px">Demo</div>
          <p class="muted small" style="margin:0">Start the cross-tenant demo over. This removes the stages added from other tenants (one commit), deletes the Azure DevOps environments and service connections the dashboard created, and forgets every added tenant. Admin consent in those tenants stays in place.</p>
          <label class="muted small" style="display:flex;gap:8px;align-items:center"><input type="checkbox" id="reset-mt-off" checked> Also turn multi-tenant mode off</label>
          <div><button class="btn btn-ghost btn-sm" id="reset-demo">Reset demo</button></div>`
          : `<div class="signal-row"><span class="dot warn"></span><span>Only people who can manage every environment in your home tenant can change this setting.</span></div>`}`}
      <div style="display:flex;justify-content:flex-end"><button class="btn btn-ghost btn-sm" id="modal-cancel">Close</button></div>
    </div>`);
  $("#modal-cancel").onclick = closeModal;
  const reset = $("#reset-demo");
  if (reset) reset.onclick = () => resetDemo($("#reset-mt-off").checked, reset);
  const toggle = $("#mt-toggle");
  if (toggle) toggle.onchange = async event => {
    toggle.disabled = true;
    try {
      state.mt = await api("/api/multitenant", { method: "POST", body: { enabled: event.target.checked } });
      state.tenantFleets = {};
      toast(state.mt.enabled ? "Multi-tenant mode is on. Open the Tenants tab to connect a tenant." : "Multi-tenant mode is off. Every tenant was disconnected.");
      showView();
      openSettings();
    } catch (error) {
      toast(error.message, true);
      event.target.checked = !event.target.checked;
      toggle.disabled = false;
    }
  };
}

async function loadTenants() {
  try {
    state.mt = await api("/api/multitenant");
  } catch (error) {
    toast(error.message, true);
  }
  if (state.tab === "tenants") showView();
  (state.mt?.tenants || []).filter(t => t.state === "connected" && !state.tenantFleets[t.tenantId]).forEach(t => loadTenantFleet(t.tenantId, false));
}

async function loadTenantFleet(tenantId, refresh) {
  state.tenantFleets[tenantId] = { loading: true };
  if (state.tab === "tenants") renderTenants();
  try {
    state.tenantFleets[tenantId] = { data: await api(`/api/tenants/${tenantId}/fleet${refresh ? "?refresh=true" : ""}`) };
  } catch (error) {
    state.tenantFleets[tenantId] = { error: error.message };
  }
  if (state.tab === "tenants") renderTenants();
  if (state.tab === "releases") renderReleases();
  if (state.addTarget && !state.addTarget.busy && !state.addTarget.result) renderAddTargetModal();
}

function tenantStatePill(t) {
  const map = {
    connected: ["pill-good", "Connected"], waitingForUser: ["pill-warn", "Waiting for sign-in"], starting: ["pill-warn", "Starting"],
    verifying: ["pill-warn", "Verifying"], restoring: ["pill-warn", "Restoring"], failed: ["pill-bad", "Couldn't connect"], notConnected: ["", "Not connected"]
  };
  const [cls, label] = map[t.state] || ["", t.state];
  return `<span class="pill ${cls}">${esc(label)}</span>`;
}

function homeTenantCard() {
  const s = state.progress?.session;
  const envs = state.fleet?.environments || [];
  return `
    <section class="card card-pad tenant-card home">
      <div class="tenant-head">
        <div>
          <div class="eyebrow">Home tenant</div>
          <h3>${esc((s?.userName || "").split("@")[1] || "Home tenant")}</h3>
          <div class="faint small mono">${esc(state.mt?.homeTenantId || s?.tenantId || "")}</div>
        </div>
        <div class="tenant-actions"><span class="pill pill-good">Signed in</span><span class="pill pill-teal">Full dashboard</span></div>
      </div>
      <p class="muted small" style="margin-top:10px">Signed in as ${esc(s?.userName)}. ${esc(envs.length)} finance and operations environment${envs.length === 1 ? "" : "s"} with health, maintenance, and releases on the other tabs.</p>
    </section>`;
}

function tenantCard(t) {
  const fleet = state.tenantFleets[t.tenantId];
  const busy = ["starting", "waitingForUser", "verifying", "restoring"].includes(t.state);
  const canChange = state.mt?.canToggle;
  let environments = "";
  if (t.state === "connected") {
    if (!fleet || fleet.loading) environments = `<div class="loading"><span class="spinner"></span>Reading finance and operations environments in ${esc(t.domain)}…</div>`;
    else if (fleet.error) environments = `<div class="error-box">${esc(fleet.error)}</div>`;
    else environments = `
      <div class="section-head" style="margin-top:6px">
        <div><div class="eyebrow">Environments in ${esc(t.domain)}</div><h3>${esc(fleet.data.environments.length)} finance and operations environment${fleet.data.environments.length === 1 ? "" : "s"}</h3></div>
        <span class="faint small">${esc(fleet.data.otherEnvironments)} other environment${fleet.data.otherEnvironments === 1 ? "" : "s"} · loaded ${esc(ago(fleet.data.loadedAt))}</span>
      </div>
      <div class="env-grid">${fleet.data.environments.map(e => envCard(e, { tenant: t.domain, tenantId: t.tenantId })).join("") || `<div class="empty">No finance and operations environments are visible to you in this tenant.</div>`}</div>`;
  }

  return `
    <section class="card card-pad tenant-card" data-tenant="${esc(t.tenantId)}">
      <div class="tenant-head">
        <div>
          <div class="eyebrow">${t.isHomeTenant ? "Home tenant (via multi-tenant app)" : "Connected tenant"}</div>
          <h3>${esc(t.domain)}</h3>
          <div class="faint small mono">${esc(t.tenantId)}</div>
        </div>
        <div class="tenant-actions">
          ${tenantStatePill(t)}
          ${t.state === "connected"
            ? `<button class="btn btn-ghost btn-sm" data-tenant-refresh="${esc(t.tenantId)}">Refresh</button>
               <button class="btn btn-ghost btn-sm" data-tenant-disconnect="${esc(t.tenantId)}">Disconnect</button>`
            : `<button class="btn btn-dark btn-sm" data-tenant-connect="${esc(t.tenantId)}">${busy ? "Continue sign-in" : "Connect"}</button>`}
          ${canChange ? `<button class="btn btn-ghost btn-sm" data-tenant-remove="${esc(t.tenantId)}" title="Remove from the list">Remove</button>` : ""}
        </div>
      </div>
      <div class="tenant-body">
        <div>
          <div class="eyebrow">Readiness</div>
          <div class="rbac-steps">${t.checks.map((c, i) => rbacStep(c, i)).join("")}</div>
        </div>
        <div>
          <div class="eyebrow">Identity</div>
          ${t.userName
            ? `<div style="display:flex;gap:12px;align-items:center;margin:8px 0">
                 <span class="avatar">${esc(initials(t.userDisplayName || t.userName))}</span>
                 <div><strong>${esc(t.userDisplayName || t.userName)}</strong><div class="muted small">${esc(t.userName)}</div></div>
               </div>
               <div class="tags" style="display:flex;gap:6px;flex-wrap:wrap">${t.directoryRoles.map(r => `<span class="pill pill-info">${esc(r)}</span>`).join("") || `<span class="pill">No Entra admin role</span>`}</div>`
            : `<p class="muted small" style="margin-top:8px">Not signed in to this tenant yet.</p>`}
          <div class="eyebrow" style="margin-top:16px">First time for this tenant?</div>
          <p class="muted small" style="margin:6px 0">A tenant admin approves the app's read-only permissions once. They can use this link, or select <b>Consent on behalf of your organization</b> while connecting. The link returns to this dashboard; on another device, a "can't reach localhost" page at the end is expected and consent is still recorded.</p>
          <div style="display:flex;gap:8px;flex-wrap:wrap">
            ${link(t.adminConsentUrl, "Open admin consent", "btn btn-ghost btn-sm")}
            <button class="btn btn-ghost btn-sm" data-copy-consent="${esc(t.adminConsentUrl)}">Copy link</button>
          </div>
          ${t.error ? `<div class="error-box" style="margin-top:12px">${esc(t.error)}</div>` : ""}
        </div>
      </div>
      ${environments}
    </section>`;
}

function renderTenants() {
  const root = $("#view-tenants");
  const mt = state.mt;
  if (!mt) {
    root.innerHTML = `<div class="loading"><span class="spinner"></span>Loading tenants…</div>`;
    return;
  }

  const connected = mt.tenants.filter(t => t.state === "connected").length;
  root.innerHTML = `
    <div class="hero">
      <div>
        <div class="eyebrow">Multi-tenant · preview</div>
        <h1>Every tenant, one view.</h1>
        <p class="lead">Connect another Microsoft Entra tenant with a delegated sign-in through one multi-tenant app, then read its finance and operations environments here. Other tenants are read-only.</p>
        ${mt.canToggle ? `
          <form class="add-tenant" id="add-tenant">
            <input id="add-tenant-input" type="text" placeholder="Tenant domain or ID, such as contoso.onmicrosoft.com" autocomplete="off" spellcheck="false" required>
            <button class="btn btn-dark" type="submit">Add tenant</button>
          </form>` : `<p class="muted small">Only home tenant admins can add tenants.</p>`}
        <div class="hero-actions"><span class="faint small">${esc(mt.tenants.length)} tenant${mt.tenants.length === 1 ? "" : "s"} added · ${esc(connected)} connected</span></div>
      </div>
      ${codeCard(["// Calls behind this page, per tenant", "var credential = new DeviceCodeCredential(new() {", "    TenantId = tenant, ClientId = multiTenantApp });", "await client.Environmentmanagement.Environments.GetAsync();", "await client.Dynamics.Environments[id].Finopsproperties.GetAsync();", "await client.Dynamics.Environments[id].Finopsadminsettings.GetAsync();", "// Guardrail: token tid must equal the tenant you added"])}
    </div>
    <div class="tenant-list">
      ${homeTenantCard()}
      ${mt.tenants.map(tenantCard).join("") || `<div class="empty card card-pad">Add a tenant to get started. You'll need an account in that tenant, and its admin approves the app once.</div>`}
    </div>`;

  const form = $("#add-tenant");
  if (form) form.onsubmit = async event => {
    event.preventDefault();
    const input = $("#add-tenant-input");
    const button = form.querySelector("button");
    button.disabled = true;
    try {
      const added = await api("/api/tenants", { method: "POST", body: { tenant: input.value } });
      toast(`Added ${added.domain}. Select Connect to sign in.`);
      await loadTenants();
    } catch (error) {
      toast(error.message, true);
      button.disabled = false;
    }
  };
  root.querySelectorAll("[data-tenant-connect]").forEach(b => { b.onclick = () => connectTenant(b.dataset.tenantConnect); });
  root.querySelectorAll("[data-remote-env]").forEach(b => { b.onclick = () => openEnvironment(b.dataset.remoteEnv, b.dataset.remoteTenant); });
  root.querySelectorAll("[data-tenant-refresh]").forEach(b => { b.onclick = () => loadTenantFleet(b.dataset.tenantRefresh, true); });
  root.querySelectorAll("[data-tenant-disconnect]").forEach(b => {
    b.onclick = async () => {
      await api(`/api/tenants/${b.dataset.tenantDisconnect}/disconnect`, { method: "POST" }).catch(error => toast(error.message, true));
      delete state.tenantFleets[b.dataset.tenantDisconnect];
      await loadTenants();
    };
  });
  root.querySelectorAll("[data-tenant-remove]").forEach(b => {
    b.onclick = async () => {
      const t = mt.tenants.find(x => x.tenantId === b.dataset.tenantRemove);
      if (!confirm(`Remove ${t?.domain || "this tenant"} and end its session?`)) return;
      await api(`/api/tenants/${b.dataset.tenantRemove}`, { method: "DELETE" }).catch(error => toast(error.message, true));
      delete state.tenantFleets[b.dataset.tenantRemove];
      await loadTenants();
    };
  });
  root.querySelectorAll("[data-copy-consent]").forEach(b => {
    b.onclick = () => navigator.clipboard?.writeText(b.dataset.copyConsent).then(() => toast("Admin consent link copied."));
  });
}

function renderTenantConnectModal(t, prompt) {
  const steps = t?.checks || [];
  const verifying = ["verifying", "connected"].includes(t?.state);
  openModal(`
    <div class="modal-head">
      <div class="eyebrow on-dark">Microsoft identity platform · multi-tenant app</div>
      <h2 id="modal-title">Connect to ${esc(t?.domain || "tenant")}</h2>
    </div>
    <div class="modal-body">
      ${prompt && !verifying ? `
        <p class="muted">Sign in with an account from <b>${esc(t.domain)}</b>. The first time, a tenant admin approves the app's read-only permissions. Select <b>Consent on behalf of your organization</b> if you see it.</p>
        <div class="device-code"><code>${esc(prompt.userCode)}</code><button class="btn btn-ghost btn-sm" id="copy-code">Copy</button></div>
        ${link(prompt.verificationUri, "Continue to Microsoft sign-in", "btn btn-primary")}
        <div class="loading"><span class="spinner"></span><span>Waiting for you to finish signing in…</span></div>` : ""}
      ${!prompt && !verifying && t?.state !== "failed" ? `<div class="loading"><span class="spinner"></span><span>Requesting a device code from ${esc(t?.domain || "the tenant")}…</span></div>` : ""}
      ${verifying || t?.state === "failed" ? `
        <div class="eyebrow">Checking this tenant</div>
        <div class="rbac-steps">${steps.map((s, i) => rbacStep(s, i)).join("")}</div>` : ""}
      ${t?.error ? `<div class="error-box">${esc(t.error)}</div>` : ""}
      <div style="display:flex;justify-content:flex-end"><button class="btn btn-ghost btn-sm" id="modal-cancel">Close</button></div>
    </div>`);
  const copy = $("#copy-code");
  if (copy) copy.onclick = () => navigator.clipboard?.writeText(prompt.userCode).then(() => toast("Code copied."));
  $("#modal-cancel").onclick = () => { closeModal(); loadTenants(); };
}

async function connectTenant(tenantId) {
  let t = state.mt?.tenants.find(x => x.tenantId === tenantId);
  let prompt = t?.deviceCode || null;
  renderTenantConnectModal(t, prompt);
  try {
    if (!prompt) prompt = await api(`/api/tenants/${tenantId}/connect`, { method: "POST" });
    t = await api(`/api/tenants/${tenantId}`);
    renderTenantConnectModal(t, prompt);
  } catch (error) {
    toast(`Couldn't start sign-in: ${error.message}`, true);
    closeModal();
    return;
  }

  clearInterval(state.tenantTimer);
  state.tenantTimer = setInterval(async () => {
    try {
      t = await api(`/api/tenants/${tenantId}`);
      if (t.state === "connected") {
        clearInterval(state.tenantTimer);
        renderTenantConnectModal(t, null);
        setTimeout(async () => {
          closeModal();
          toast(`Connected to ${t.domain}.`);
          delete state.tenantFleets[tenantId];
          await loadTenants();
        }, 1200);
      } else if (t.state === "failed") {
        clearInterval(state.tenantTimer);
        renderTenantConnectModal(t, null);
      } else {
        renderTenantConnectModal(t, t.deviceCode || prompt);
      }
    } catch (error) {
      console.warn(error);
    }
  }, 2000);
}

// ---------------------------------------------------------------- boot

function consentResultFromUrl() {
  const params = new URLSearchParams(location.search);
  const result = params.get("consent");
  if (!result) return null;
  history.replaceState(null, "", location.pathname + location.hash);
  return result === "granted"
    ? { message: "Admin consent recorded for that tenant. Select Connect to sign in with an account from that tenant.", bad: false }
    : { message: `Admin consent wasn't completed: ${params.get("message") || "no details returned"}`, bad: true };
}

(async function boot() {
  const consent = consentResultFromUrl();
  const hash = location.hash.slice(1);
  if (TABS.includes(hash)) state.tab = hash;
  showView();
  try {
    await refreshSession();
  } catch (error) {
    toast(`Couldn't reach the dashboard API: ${error.message}`, true);
  }
  if (consent) toast(consent.message, consent.bad);
})();
