import { t, formatDate, useLanguage, LanguageSelector } from "./i18n";
import { Fragment, useEffect, useState, useRef, type FormEvent } from "react";

import { AuditAdmin, AutomationAdmin, ManualGrants, PortCreator, ServerAdmin, type Rule } from "./V2Admin";

type AccessEntry = { port: number; ip: string; expires_at: string };
type AccessStatus = { ip: string; entries: AccessEntry[] };

function remainingTime(expiresAt: string, now: number) {
  const seconds = Math.max(0, Math.ceil((Date.parse(expiresAt) - now) / 1000));
  if (!seconds) return "";
  const hours = Math.floor(seconds / 3600);
  const minutes = Math.floor((seconds % 3600) / 60);
  const secs = seconds % 60;
  return hours ? `${hours} ${t("hour_short")} ${minutes} ${t("minute_short")}` : `${minutes} ${t("minute_short")} ${secs} ${t("second_short")}`;
}

type Config = {
  trusted_proxies?: string[];
  firewall?: { protected_interfaces?: string[] };
  listen_addr: string;
  public_base_url: string;
  default_ttl: string;
  state_file: string;
  rate_limit_requests: number;
  rate_limit_window: string;
  access: Rule[];
  admin: { enabled: boolean; listen_addr: string; https: boolean; tls_cert_file: string; tls_key_file: string };
};

async function api(path: string, init: RequestInit = {}) {
  const headers = new Headers(init.headers);
  headers.set("X-PortKeeper-Request", "1");
  if (init.body) headers.set("Content-Type", "application/json");
  const response = await fetch(path, { ...init, headers, credentials: "same-origin" });
  if (!response.ok) {
    const message = await response.text();
    throw new Error(message || `HTTP ${response.status}`);
  }
  return response;
}

function newGuid() {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
  return hex.toUpperCase();
}

function ChangePassword({ onChanged }: { onChanged: () => void }) {
  const [next, setNext] = useState("");
  const [confirm, setConfirm] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  async function submit(e: FormEvent) {
    e.preventDefault();
    if (next !== confirm) { setError(t("passwords_do_not_match")); return; }
    setBusy(true); setError("");
    try {
      await api("/api/password", { method: "POST", body: JSON.stringify({ new_password: next }) });
      setNext(""); setConfirm(""); onChanged();
    } catch (e) { setError(String(e)); }
    finally { setBusy(false); }
  }
  return <section className="panel"><h2>{t("change_admin_password")}</h2>
    <p className="muted">{t("password_change_help")}</p>
    <form onSubmit={submit}><div className="form-grid">
      <label>{t("new_password")}<input type="password" autoComplete="new-password" required minLength={12} maxLength={1024} value={next} onChange={e => setNext(e.target.value)} disabled={busy} /></label>
      <label>{t("confirm_new_password")}<input type="password" autoComplete="new-password" required value={confirm} onChange={e => setConfirm(e.target.value)} disabled={busy} /></label>
    </div>{error && <p role="alert" className="error">{error}</p>}<div className="footer-actions"><button disabled={busy}>{t("change_admin_password")}</button></div></form>
  </section>;
}

export default function App() {
  useLanguage();
  const [authenticated, setAuthenticated] = useState(false);
  const [checking, setChecking] = useState(true);
  const [username, setUsername] = useState("admin");
  const [password, setPassword] = useState("");
  const [config, setConfig] = useState<Config | null>(null);
  const [configTag, setConfigTag] = useState("");
  const [busy, setBusy] = useState(false);
  const [accessStatus, setAccessStatus] = useState<AccessStatus | null>(null);
  const [now, setNow] = useState(Date.now());
  const [page, setPage] = useState<"rules" | "settings" | "automation" | "legacy" | "audit" | "server" | "devices" | "history" | "tls" | "transfer">("rules");
  const [visibleGUIDs, setVisibleGUIDs] = useState<Set<string>>(new Set());
  const [createPort, setCreatePort] = useState(false);
  const [expandedRule, setExpandedRule] = useState<number | null>(null);
  const importInput = useRef<HTMLInputElement>(null);
  const [message, setMessage] = useState("");
  const [error, setError] = useState("");
  const [availableUpdate, setAvailableUpdate] = useState<string | null>(null);

  useEffect(() => {
    fetch("/api/session", { credentials: "same-origin" })
      .then((r) => setAuthenticated(r.ok))
      .catch(() => setAuthenticated(false))
      .finally(() => setChecking(false));
  }, []);

  useEffect(() => {
    if (authenticated) loadConfig();
  }, [authenticated]);

  useEffect(() => {
    if (!authenticated) return;
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [authenticated]);

  useEffect(() => {
    if (!authenticated) return;
    void loadAccessStatus();
    const timer = window.setInterval(() => { void loadAccessStatus(); }, 30000);
    return () => window.clearInterval(timer);
  }, [authenticated]);

  useEffect(() => {
    if (!authenticated) { setAvailableUpdate(null); return; }
    let active = true;
    let pending = false;

    async function inspectUpdate() {
      if (pending) return;
      pending = true;
      try {
        const info = await (await api("/api/v2/browser/info")).json();
        const update = info.update;
        if (active) setAvailableUpdate(update?.phase === "available" && typeof update.available === "string" ? update.available : null);
      } catch { /* Status discovery must not block administration. */ }
      finally { pending = false; }
    }
    void inspectUpdate();
    const timer = window.setInterval(() => void inspectUpdate(), 30000);
    return () => { active = false; window.clearInterval(timer); };
  }, [authenticated]);

  async function loadAccessStatus() {
    try {
      const response = await api("/api/access/current-ip/status");
      setAccessStatus(await response.json() as AccessStatus);
    } catch { setAccessStatus(null); }
  }

  async function loadConfig() {
    setError("");
    try {
      const response = await api("/api/config");
      setConfig(await response.json());
      setConfigTag(response.headers.get("ETag") ?? "");
    } catch (e) { setError(String(e)); }
  }

  async function login(event: FormEvent) {
    event.preventDefault(); setBusy(true); setError("");
    try {
      await api("/api/login", { method: "POST", body: JSON.stringify({ username, password }) });
      setPassword(""); setAuthenticated(true);
    } catch (e) { setError(String(e)); }
    finally { setBusy(false); }
  }

  async function saveConfig() {
    if (!config) return;
    setBusy(true); setError(""); setMessage("");
    try {
      const response = await api("/api/config", { method: "PUT", headers: configTag ? { "If-Match": configTag } : {}, body: JSON.stringify({ ...config, access: config.access, trusted_proxies: (config.trusted_proxies ?? []).map(x => x.trim()).filter(Boolean) }) });
      const result = await response.json();
      setConfig(result.config);
      setConfigTag(response.headers.get("ETag") ?? "");
      setMessage(t("configuration_saved_and_firewall_rules_updated") + (result.restart_required ? " " + t("tls_restart_help") : ""));
    } catch (e) { setError(String(e)); }
    finally { setBusy(false); }
  }

  async function exportSettings() {
    setError(""); setMessage("");
    try {
      const secure = window.location.protocol === "https:";
      const response = await api(secure ? "/api/v2/browser/transfer" : "/api/config");
      const result = await response.json();
      const saved = (secure ? result.config : result) as Config;
      const portable = { ...saved, access: saved.access.map(({ guid: _, ...rule }) => rule) };
      const blob = new Blob([JSON.stringify({ format: "portkeeper-settings", version: 2, config: portable }, null, 2) + "\n"], { type: "application/json" });
      const url = URL.createObjectURL(blob);
      const anchor = document.createElement("a");
      anchor.href = url; anchor.download = "portkeeper-settings.json";
      document.body.appendChild(anchor); anchor.click(); anchor.remove();
      URL.revokeObjectURL(url);
      setMessage(t("saved_configuration_exported"));
    } catch (e) { setError(String(e)); }
  }

  async function importSettings(file: File) {
    setError(""); setMessage("");
    try {
      if (file.size > 1024 * 1024) throw new Error(t("json_file_too_large_maximum_1_mb"));
      const payload: unknown = JSON.parse(await file.text());
      if (!payload || typeof payload !== "object") throw new Error(t("invalid_json_format"));
      const envelope = payload as Record<string, unknown>;
      if (envelope.format !== "portkeeper-settings" || (envelope.version !== 1 && envelope.version !== 2) || !envelope.config || typeof envelope.config !== "object")
        throw new Error(t("unsupported_portkeeper_export_format_or_version"));
      const imported = envelope.config as Config;
      if (!Array.isArray(imported.access) || !imported.admin || typeof imported.default_ttl !== "string" || typeof imported.public_base_url !== "string")
        throw new Error(t("the_file_does_not_contain_a_valid_configuration"));
      if (!window.confirm(t("import_replaces_current_settings_and_access_rules_and_applies_them_immediately_continue"))) return;
      setBusy(true);
      if (envelope.version === 2 && window.location.protocol === "https:") {
        const saved = await (await api("/api/v2/browser/transfer")).json() as { revision: string };
        await api("/api/v2/browser/transfer", { method: "PUT", body: JSON.stringify({
          revision: saved.revision,
          config: imported,
        }) });
        await loadConfig();
        setExpandedRule(null); 
        setMessage(t("settings_imported_and_applied"));
        return;
      }
      const savedResponse = await api("/api/config");
      const savedTag = savedResponse.headers.get("ETag");
      const saved = await savedResponse.json() as Config;
      if (envelope.version === 2) {
        const aliases = new Map<number, Rule[]>();
        for (const rule of saved.access) aliases.set(rule.port, [...(aliases.get(rule.port) ?? []), rule]);
        imported.access = imported.access.map(rule => {
          const old = aliases.get(rule.port)?.shift();
          return { ...rule, guid: old?.guid || "" };
        });
      }
      const response = await api("/api/config", { method: "PUT", headers: savedTag ? { "If-Match": savedTag } : {}, body: JSON.stringify({ ...imported, trusted_proxies: imported.trusted_proxies ?? saved.trusted_proxies ?? [] }) });
      const result = await response.json();
      setConfig(result.config); setExpandedRule(null); 
      setConfigTag(response.headers.get("ETag") ?? "");
      setMessage(t("settings_imported_and_applied") + (result.restart_required ? t("restart_portkeeper_to_apply_tls_settings") : ""));
    } catch (e) { setError(String(e)); }
    finally { setBusy(false); if (importInput.current) importInput.current.value = ""; }
  }

  async function togglePortPaused(index: number) {
    if (!config || busy) return;
    const selected = config.access[index];
    const paused = !selected.paused;
    setBusy(true); setError(""); setMessage("");
    try {
      const response = await api("/api/config");
      const tag = response.headers.get("ETag") ?? "";
      if (!tag || tag !== configTag) throw new Error(t("legacy_reload_required"));
      const saved = await response.json() as Config;
      const matches = saved.access.map((item, i) => ({item, i})).filter(({item}) =>
        selected.port_id ? item.port_id === selected.port_id : item.port === selected.port);
      if (matches.length === 0) throw new Error(t("legacy_reload_required"));
      for (const {item, i} of matches) saved.access[i] = {...item, paused};
      const result = await api("/api/config", {method: "PUT", headers: {"If-Match": tag}, body: JSON.stringify(saved)});
      const applied = await result.json() as {config: Config};
      setConfig(applied.config);
      setConfigTag(result.headers.get("ETag") ?? "");
    } catch (e) { setError(String(e)); }
    finally { setBusy(false); }
  }

  async function toggleLegacy(index: number) {
    if (!config || busy) return;
    const rule = config.access[index];
    setBusy(true); setError(""); setMessage("");
    try {
      const response = await api("/api/config");
      const tag = response.headers.get("ETag") ?? "";
      if (!tag || tag !== configTag) throw new Error(t("legacy_reload_required"));
      const saved = await response.json() as Config;
      const matches = saved.access.map((item, i) => ({item, i})).filter(({item}) =>
        rule.guid ? item.guid === rule.guid : !item.guid && item.port === rule.port && item.service_name === rule.service_name);
      if (matches.length !== 1) throw new Error(t("legacy_reload_required"));
      const {item, i} = matches[0];
      const patch = { legacy_enabled: !Boolean(item.guid && item.legacy_enabled !== false), guid: item.guid || newGuid() };
      saved.access[i] = {...item, ...patch};
      const result = await api("/api/config", {method: "PUT", headers: {"If-Match": tag}, body: JSON.stringify(saved)});
      const applied = await result.json() as {config: Config};
      const updated = applied.config.access[i];
      setConfig(previous => previous ? {...previous, access: previous.access.map((entry, n) => n === index ? {...entry, guid: updated.guid, legacy_enabled: updated.legacy_enabled} : entry)} : previous);
      setConfigTag(result.headers.get("ETag") ?? "");
    } catch (e) { setError(String(e)); }
    finally { setBusy(false); }
  }

  async function copyGuidURL(guid: string) {
    if (!config?.public_base_url) {
      setError(t("set_the_public_api_url_in_general_settings_first"));
      return;
    }
    if (config.public_base_url.startsWith("http://") && !window.confirm(t("this_legacy_url_uses_http_the_guid_can_be_exposed_in_transit_copy_it"))) return;
    const url = `${config.public_base_url.replace(/\/+$/, "")}/${encodeURIComponent(guid)}?client_id=`;
    try {
      await navigator.clipboard.writeText(url);
      setError("");
      setMessage(t("guid_url_copied"));
    } catch {
      setError(t("could_not_copy_url_check_https_and_clipboard_permissions"));
    }
  }

  function openService(port: number, path = "/") {
    if (!Number.isInteger(port) || port < 1 || port > 65535) { setError(t("invalid_tcp_port")); return; }
    const url = `https://${window.location.hostname.includes(":") ? `[${window.location.hostname}]` : window.location.hostname}:${port}${path || "/"}`;
    window.open(url, "_blank", "noopener,noreferrer");
  }

  async function grantCurrentIP(port: number) {
    setBusy(true); setError(""); setMessage("");
    try {
      const response = await api("/api/access/current-ip", { method: "POST", body: JSON.stringify({ port }) });
      const result = await response.json();
      setAccessStatus(previous => ({ ip: result.ip, entries: [...(previous && previous.ip === result.ip ? previous.entries.filter(entry => entry.port !== result.port) : []), { port: result.port, ip: result.ip, expires_at: result.expires_at }] }));
      setNow(Date.now());
      setMessage(t("access_granted", {port: result.port, ip: result.ip, date: formatDate(result.expires_at)}));
    } catch (e) { setError(String(e)); }
    finally { setBusy(false); }
  }

  async function logout() {
    try { await api("/api/logout", { method: "POST" }); } finally { setAuthenticated(false); setConfig(null); setAccessStatus(null); }
  }

  function updateRule(index: number, patch: Partial<Rule>) {
    if (!config) return;
    const access = config.access.map((rule, i) => i === index ? { ...rule, ...patch } : rule);
    setConfig({ ...config, access });
  }

  if (checking) return <main className="center"><div className="loader" /></main>;
  if (!authenticated) return (
    <main className="center">
      <form className="login panel" onSubmit={login}>
        <div className="brand"><span className="brand-icon">P</span><div><b>PortKeeper</b><small>{t("administration")}</small></div></div>
        <h1>{t("sign_in")}</h1>
        {message && <p className="success">{message}</p>}
        <label>{t("username")}<input value={username} onChange={(e) => setUsername(e.target.value)} autoComplete="username" required /></label>
        <label>{t("password")}<input type="password" value={password} onChange={(e) => setPassword(e.target.value)} autoComplete="current-password" required /></label>
        {error && <p className="error">{error}</p>}
        <button disabled={busy}>{busy ? t("signing_in") : t("log_in")}</button>
        <p className="muted">{t("only_the_local_portkeeper_administrator_can_sign_in")}</p>
      </form>
    </main>
  );

  if (!config) return <main className="center"><div className="panel">{error || t("loading_configuration")}</div></main>;
  

  return (
    <div className="app-shell">
      <header className="topbar">
        <div className="brand"><span className="brand-icon">P</span><div><b>PortKeeper</b><small>{t("administration")}</small></div></div>
        <div className="top-actions"><span className="status"><i />{t("local_instance")}</span><LanguageSelector /><button className="secondary compact" onClick={logout}>{t("sign_out")}</button></div>
      </header>
      {availableUpdate && <div className="update-banner" role="status"><span>{t("update_available_banner", {version: availableUpdate})}</span><button className="secondary compact" onClick={() => setPage("server")}>{t("server_update")}</button></div>}
      <main className="content">
        <nav className="page-nav" aria-label={t("sections")}>{([{id:"rules",label:"access",pages:["rules","automation","legacy"]},{id:"settings",label:"settings",pages:["settings","tls","transfer"]},{id:"server",label:"server",pages:["server","devices","history","audit"]}] as const).map(group => <button key={group.id} className={(group.pages as readonly string[]).includes(page) ? "active" : "secondary"} onClick={() => setPage(group.id)}>{t(group.label)}</button>)}</nav>
        <nav className="sub-nav">{(page === "rules" || page === "automation" || page === "legacy" ? [["rules","access_rules"],["automation","automation_clients"],["legacy","legacy_guid"]] : page === "settings" || page === "tls" || page === "transfer" ? [["settings","general_settings"],["tls","tls_certificates"],["transfer","export_and_import"]] : [["server","overview"],["devices","administrator_devices"],["history","update_history_last_10"],["audit","audit"]]).map(([id,label]) => <button key={id} className={page === id ? "active" : "secondary"} onClick={() => setPage(id as typeof page)}>{t(label)}</button>)}</nav>
        {(page === "rules" || page === "settings") && <div className="page-heading"><div><p className="eyebrow">{t("server_control")}</p><h1>{page === "rules" ? t("access_rules") : t("settings")}</h1><p className="muted">{page === "rules" ? t("manage_access_to_tcp_ports") : t("portkeeper_and_firewall_settings")}</p></div></div>}
        {error && <div className="notice error">{error}</div>}
        {message && <div className="notice success">{message}</div>}
        {page === "automation" && <AutomationAdmin api={api} rules={config.access} origin={config.public_base_url} initialPort="" />}
        {page === "audit" && <AuditAdmin api={api} />}
        {(page === "server" || page === "devices" || page === "history") && <ServerAdmin api={api} section={page} />}
        {(page === "settings" || page === "tls" || page === "transfer") && <>
          {page === "transfer" && <section className="panel settings-transfer">
            <div><h2>{t("export_and_import")}</h2><p className="muted">{t("json_includes_settings_access_rules_cidr_and_paths_guids_and_credentials_are_excluded_import_applies_rules_immediately")}</p></div>
            <div className="transfer-actions">
              <button className="secondary compact" disabled={busy} onClick={exportSettings}>{t("export_json")}</button>
              <button className="secondary compact" disabled={busy} onClick={() => importInput.current?.click()}>{t("import_json")}</button>
              <input ref={importInput} className="hidden-file" type="file" accept=".json,application/json" aria-label={t("portkeeper_import_file")} onChange={e => { const file = e.target.files?.[0]; if (file) void importSettings(file); }} />
            </div>
          </section>}
          {page === "settings" && <ChangePassword onChanged={() => { setAuthenticated(false); setConfig(null); setAccessStatus(null); setPassword(""); setError(""); setMessage(t("password_changed_sign_in")); }} />}
          {page === "settings" && <section className="panel">
          <div className="section-title"><div><h2>{t("general_settings")}</h2><p className="muted">{t("api_settings_and_rate_limits")}</p></div></div>
          <div className="form-grid general-settings-grid">
            <label><span>{t("api_listen_address")}</span><input value={config.listen_addr} disabled /></label>
            <label><span>{t("public_api_url")}</span><input value={config.public_base_url || ""} placeholder="https://vpn.example.com:8787" onChange={(e) => setConfig({ ...config, public_base_url: e.target.value })} /><small className="muted">{t("public_api_address_with_protocol_and_port_without_a_trailing_slash_used_to_create_url_guid_links")}</small></label>
            <label><span>{t("protected_network_interfaces")}</span><input value={(config.firewall?.protected_interfaces ?? []).join(",")} placeholder="eth0" onChange={e => setConfig({ ...config, firewall: { protected_interfaces: e.target.value === "" ? [] : e.target.value.split(",") } })} /><small className="muted">{t("comma_separated_interface_names_without_spaces_empty_means_all_interfaces_other_interfaces_are_controlled_by_the_system_firewall")}</small></label>
            <label><span>{t("default_ttl")}</span><input value={config.default_ttl} onChange={(e) => setConfig({ ...config, default_ttl: e.target.value })} /></label>
            <label><span>{t("rate_limit_requests")}</span><input type="number" min="1" value={config.rate_limit_requests} onChange={(e) => setConfig({ ...config, rate_limit_requests: Number(e.target.value) })} /></label>
            <label><span>{t("rate_limit_window")}</span><input value={config.rate_limit_window} onChange={(e) => setConfig({ ...config, rate_limit_window: e.target.value })} /></label>
            <label className="wide">{t("trusted_proxies")}<textarea rows={3} spellCheck={false} placeholder={"127.0.0.1/32\n::1/128"} value={(config.trusted_proxies ?? []).join("\n")} onChange={e => setConfig({ ...config, trusted_proxies: e.target.value.split(/\r?\n/) })} /><small className="muted">{t("trusted_proxies_one_cidr_per_line_empty_ignores_x_real_ip_example_local_nginx_only_specify_proxies_you_control")}</small><small className="muted">{t("nginx_location_header")} <code style={{overflowWrap: "anywhere"}}>proxy_set_header X-Real-IP $remote_addr;</code></small></label>
            <label className="wide">{t("state_file")}<input value={config.state_file} disabled /></label>
          </div>
        </section>}
          {page === "tls" && <section className="panel"><h2>{t("tls_certificates")}</h2><label className="tls-toggle"><button type="button" className="tls-switch" role="switch" aria-label={t("use_tls")} aria-checked={config.admin.https} onClick={() => setConfig({...config, admin:{...config.admin,https:!config.admin.https}})}><span /></button>{t("use_tls")}</label><p className="muted">{t("tls_restart_help")}</p><div className="restart-command"><code>sudo systemctl restart portkeeper</code><button type="button" title={t("copy_restart_command")} aria-label={t("copy_restart_command")} onClick={async () => { try { await navigator.clipboard.writeText("sudo systemctl restart portkeeper"); setError(""); setMessage(t("restart_command_copied")); } catch { setError(t("restart_command_copy_failed")); } }}><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7" aria-hidden="true"><rect x="8" y="8" width="12" height="12" rx="2"/><path d="M16 8V6a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v8a2 2 0 0 0 2 2h2"/></svg></button></div><p className="muted">{t("tls_shared_reload_help")}</p><div className="form-grid"><label className="wide">{t("tls_cert_path")}<input value={config.admin.tls_cert_file} disabled={!config.admin.https} onChange={e => setConfig({...config, admin:{...config.admin,tls_cert_file:e.target.value}})} /></label><label className="wide">{t("tls_key_path")}<input value={config.admin.tls_key_file} disabled={!config.admin.https} onChange={e => setConfig({...config, admin:{...config.admin,tls_key_file:e.target.value}})} /></label></div></section>}
          {page !== "transfer" && <div className="footer-actions"><button className="secondary" onClick={loadConfig} disabled={busy}>{t("discard_changes")}</button><button onClick={saveConfig} disabled={busy}>{t("save_settings")}</button></div>}
        </>}
        {page === "legacy" && <section className="panel"><h2>{t("legacy_guid")}</h2><p className="muted">{t("legacy_guid_help")}</p><div className="table-scroll"><table className="data-table"><thead><tr><th>{t("service")}</th><th>TCP</th><th>{t("legacy_enabled")}</th><th>GUID</th><th>{t("actions")}</th></tr></thead><tbody>{config.access.map((rule,index) => <tr key={index}><td>{rule.service_name || "—"}</td><td>{rule.port}</td><td><button type="button" className="tls-switch" role="switch" aria-label={t("legacy_enabled")} aria-checked={Boolean(rule.guid && rule.legacy_enabled !== false)} disabled={busy} onClick={() => void toggleLegacy(index)}><span /></button></td>              <td className="guid-cell"><div className="guid-field legacy-guid-field"><input className="guid-input" aria-label="GUID" value={rule.guid} type={visibleGUIDs.has(rule.guid) ? "text" : "password"} spellCheck={false} readOnly /><button type="button" className="secondary compact" aria-label={visibleGUIDs.has(rule.guid) ? t("hide_guid") : t("show_guid")} title={visibleGUIDs.has(rule.guid) ? t("hide_guid") : t("show_guid")} disabled={!rule.guid} onClick={() => setVisibleGUIDs(old => { const next = new Set(old); if (next.has(rule.guid)) next.delete(rule.guid); else next.add(rule.guid); return next; })}><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7" aria-hidden="true"><path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7-10-7-10-7Z"/><circle cx="12" cy="12" r="3"/>{visibleGUIDs.has(rule.guid) && <path d="M3 3l18 18"/>}</svg></button><button type="button" className="secondary compact guid-refresh" aria-label={t("rotate_guid")} title={t("rotate_guid")} disabled={busy || !rule.guid} onClick={() => { if (window.confirm(t("rotate_this_guid_the_old_link_stops_working_after_save"))) updateRule(index, { guid: newGuid() }); }}>↻</button></div></td><td><button className="secondary compact" onClick={() => copyGuidURL(rule.guid)} disabled={busy || !config.public_base_url || !rule.guid} title={t("copy_guid_url")}>{t("copy_url")}</button></td></tr>)}</tbody></table></div><div className="footer-actions"><button className="secondary" onClick={loadConfig} disabled={busy}>{t("discard_changes")}</button><button onClick={saveConfig} disabled={busy}>{t("save_configuration")}</button></div></section>}
        {page === "rules" && <section className="panel">
          <div className="section-title"><div><h2>{t("access_rules")}</h2><p className="muted">{t("changes_take_effect_after_saving_the_configuration")}</p></div><button className="secondary compact" onClick={() => { if (window.location.protocol === "https:") { setCreatePort(true); return; } setConfig({ ...config, access: [...config.access, { service_name: "", guid: "", legacy_enabled: false, port: 8080, path: "/", allowed_networks: [] }] }); setExpandedRule(config.access.length); }}>{t("add_rule")}</button></div>
          {createPort && <PortCreator api={api} onSave={() => { setCreatePort(false); void loadConfig(); }} onCancel={() => setCreatePort(false)} />}
          <div className="table-scroll"><table className="access-table"><thead><tr><th>{t("service")}</th><th>{t("status")}</th><th>{t("tcp_port")}</th><th>CIDR</th><th>{t("actions")}</th></tr></thead><tbody>
            {config.access.map((rule, index) => <Fragment key={index}><tr><td className="service-cell"><input aria-label={t("service_name")} value={rule.service_name ?? ""} maxLength={120} placeholder={t("name")} onChange={e => updateRule(index, { service_name: e.target.value })}/></td><td className="access-status-cell"><div className="port-status-control"><button type="button" className="secondary compact pause-toggle" disabled={busy} onClick={() => void togglePortPaused(index)} title={t(rule.paused ? "unpause_port" : "pause_port")} aria-label={t(rule.paused ? "unpause_port" : "pause_port")}>{rule.paused ? "▶" : "Ⅱ"}</button>{rule.paused ? <span className="access-paused">{t("paused")}</span> : (() => { const entry = accessStatus?.entries.find(item => item.port === rule.port && Date.parse(item.expires_at) > now); return entry ? <span className="access-remaining" title={t("current_ip_until", {ip: entry.ip, date: formatDate(entry.expires_at)})}>{t("available_for_my_ip")} {remainingTime(entry.expires_at, now)}</span> : <span className="access-unavailable" title={t("no_active_temporary_grant_for_the_current_ip")}>{t("unavailable_for_my_ip")}</span>; })()}</div></td>

              <td><input className="port-input" aria-label={t("tcp_port")} type="number" min="1" max="65535" value={rule.port} onChange={e => updateRule(index, { port: Number(e.target.value) })}/></td>
              <td><span className="cidr-count">{(rule.allowed_networks ?? []).length || "—"}</span></td>
              <td className="actions-cell"><div className="table-actions"><button className="secondary compact" onClick={() => grantCurrentIP(rule.port)} disabled={busy} title={t("open_for_my_current_ip")}>{t("open_for_my_ip")}</button><button className="secondary compact" onClick={() => openService(rule.port, rule.path)}>{t("open_in_browser")}</button><button className="secondary compact more-rule" aria-label={t("edit")} aria-expanded={expandedRule === index} onClick={() => setExpandedRule(expandedRule === index ? null : index)}>⋯</button></div></td></tr>
              {expandedRule === index && <tr className="cidr-detail-row"><td colSpan={5}><div className="cidr-editor rule-details"><div className="section-title"><h3>{rule.service_name || t("port_number", {port: rule.port})}</h3><button className="secondary compact" onClick={() => setExpandedRule(null)}>{t("collapse")}</button></div><div className="rule-detail-fields"><label>CIDR<small className="muted">{t("permanently_allowed_networks_one_per_line_temporary_guid_access_is_separate")}</small><textarea rows={2} className="compact-cidr" spellCheck={false} value={(rule.allowed_networks ?? []).join("\n")} onChange={e => updateRule(index, { allowed_networks: e.target.value.split(/\r?\n/).map(x => x.trim()).filter(Boolean) })}/></label><label>URL Path<small className="muted">{t("path_after_the_port_starts_with_default")}</small><input aria-label={t("service_url_path")} value={rule.path ?? "/"} placeholder="/" onChange={e => updateRule(index, { path: e.target.value })} /></label></div>{rule.port_id && <ManualGrants api={api} port={rule.port} onChange={() => void loadAccessStatus()} />}<div className="table-actions"><button className="secondary compact danger-text" disabled={busy} onClick={() => { setConfig({ ...config, access: config.access.filter((_, i) => i !== index) }); setExpandedRule(null); }}>{t("delete_rule")}</button></div></div></td></tr>}
            </Fragment>)}
          </tbody></table></div>
          <div className="footer-actions"><button className="secondary" onClick={() => {loadConfig();setExpandedRule(null);}} disabled={busy}>{t("discard_changes")}</button><button onClick={async () => {await saveConfig();}} disabled={busy}>{busy ? t("saving") : t("save_configuration")}</button></div>
        </section>}
      </main>
    </div>
  );
}
