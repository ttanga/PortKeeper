import { t, formatDate, phaseLabel, useLanguage } from "./i18n";
import { useEffect, useState, type FormEvent } from "react";

export type Rule = {
  service_name?: string;
  guid: string;
  legacy_enabled?: boolean;
  port: number;
  port_id?: string;
  path?: string;
  allowed_networks?: string[];
  legacy_mode?: "disabled" | "optional" | "required";
  legacy_clients?: string[];
};

type API = (path: string, init?: RequestInit) => Promise<Response>;
type Grant = { ip: string; expires_at: string; comment?: string };
type Client = { id: string; name: string; ports: string[]; revoked: boolean; last_activity?: string; last_ip?: string };
type Clients = { revision: number; clients: Client[] };
type Issued = { id: string; ports: string[]; secret: string };
type Audit = { time: string; method: string; actor?: string; actor_name?: string; client_info?: string; verified: boolean; port?: number; source_ip?: string; target_ip?: string; result: string; reason?: string };

const v2 = "/api/v2/browser";
const json = (method: string, body: unknown): RequestInit => ({ method, body: JSON.stringify(body) });

export function ManualGrants({ api, port, onChange }: { api: API; port: number; onChange: () => void }) {
  useLanguage();
  const [entries, setEntries] = useState<Grant[]>([]);
  const [max, setMax] = useState(0);
  const [ip, setIP] = useState("");
  const [hours, setHours] = useState("24");
  const [customHours, setCustomHours] = useState("24");
  const [comment, setComment] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [status, setStatus] = useState("");
  const path = v2 + "/grants/" + port;

  async function load() {
    const results = await (await api(path)).json() as { entries: Grant[]; max_ttl_seconds: number };
    setEntries(results.entries);
    setMax(results.max_ttl_seconds);
  }

  useEffect(() => {
    void load().catch(e => setError(String(e)));
  }, [port]);

  async function change(action: "grant" | "renew" | "revoke", target: string) {
    if (!window.confirm(t("confirm_grant", {operation: t(action), ip: target, port}))) return;
    setBusy(true);
    setError("");
    setStatus("");
    try {
      const body = action === "grant" ? { ip: target, ttl_seconds: hours ? Math.round(Number(hours === "custom" ? customHours : hours) * 3600) : 0, comment } : action === "renew" ? { ip: target, ttl_seconds: 86400 } : { ip: target };
      const result = await (await api(path + (action === "renew" ? "/renew" : ""), json(action === "revoke" ? "DELETE" : "POST", body))).json() as Grant;
      setStatus(action === "revoke" ? t("temporary_revoked") : t("access_expires", {date: formatDate(result.expires_at)}));
      await load();
      onChange();
    } catch (e) {
      setError(String(e));
    } finally {
      setBusy(false);
    }
  }

  function submit(event: FormEvent) {
    event.preventDefault();
    const target = ip.trim();
    if (!/^[0-9a-f:.]+$/i.test(target) || (!target.includes(".") && !target.includes(":"))) {
      setError(t("enter_one_ipv4_or_ipv6_address"));
      return;
    }
    if (hours === "custom" && (!Number.isFinite(Number(customHours)) || Number(customHours) < 1 || Number(customHours) * 3600 > max)) { setError(t("invalid_duration")); return; }
    void change("grant", target);
  }

  return <div className="cidr-editor">
    <h3>{t("open_for_another_ip")}</h3>
    <p className="muted">{t("anyone_sharing_the_target_ip_can_use_the_port_revoking_removes_the_entire_temporary_port_and_ip_pair_permanent_cidrs_still_apply")}</p>
    <form className="manual-grant-form" onSubmit={submit}>
      <label>{t("target_ip")}<input spellCheck={false} autoComplete="off" required maxLength={45} value={ip} onChange={e => setIP(e.target.value)} /></label>
      <div className="grant-duration-field">
        <label htmlFor={`grant-duration-${port}`}>{t("duration")}</label>
        <div className="grant-duration-controls">
          <select id={`grant-duration-${port}`} value={hours} onChange={e => setHours(e.target.value)}>
            {[1, 3, 24, 168].filter(h => h * 3600 <= max || max === 0).map(h => <option key={h} value={String(h)}>{h === 168 ? t("one_week") : h + " " + t("hour_short")}</option>)}
            <option value="custom">{t("custom_duration")}</option>
          </select>
          {hours === "custom" && <input type="number" inputMode="numeric" aria-label={t("duration_hours")} placeholder={t("duration_hours")} min="1" max={Math.floor(max / 3600)} step="1" required value={customHours} onChange={e => setCustomHours(e.target.value)} />}
        </div>
      </div>
      <label>{t("comment")}<input maxLength={256} value={comment} onChange={e => setComment(e.target.value)} /></label>
      <button disabled={busy || max === 0}>{t("open_access")}</button>
    </form>
    {error && <p role="alert" className="error">{error}</p>}
    {status && <p role="status">{status}</p>}
    <h4>{t("active_temporary_access")}</h4>
    {entries.length === 0 && <p className="muted">{t("no_active_grants")}</p>}
    {entries.length > 0 && <div className="table-scroll"><table className="data-table temporary-grants"><thead><tr><th>IP</th><th>{t("expires_at")}</th><th>{t("comment")}</th><th>{t("actions")}</th></tr></thead><tbody>{entries.map(entry => <tr key={entry.ip}><td>{entry.ip}</td><td>{formatDate(entry.expires_at)}</td><td>{entry.comment || "—"}</td><td><div className="table-actions"><button className="secondary compact" disabled={busy} onClick={() => void change("renew", entry.ip)}>{t("renew_for_24_hours")}</button><button className="secondary compact danger-text" disabled={busy} onClick={() => void change("revoke", entry.ip)}>{t("revoke")}</button></div></td></tr>)}</tbody></table></div>}

  </div>;
}

export function AutomationAdmin({ api, rules, origin, initialPort }: { api: API; rules: Rule[]; origin: string; initialPort: string }) {
  useLanguage();
  const [registry, setRegistry] = useState<Clients>();
  const [clientID, setClientID] = useState("");
  const [name, setName] = useState("");
  const [ports, setPorts] = useState<string[]>([]);
  const [portID, setPortID] = useState(initialPort);
  const [portClients, setPortClients] = useState<string[]>([]);
  const [issued, setIssued] = useState<Issued>();
  const [credentialPort, setCredentialPort] = useState("");
  const [exportTab, setExportTab] = useState("all");
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [editing, setEditing] = useState(false);
  const unique = [...new Map(rules.filter(r => r.port_id).map(rule => [rule.port_id!, rule])).values()];
  const active = registry?.clients.filter(client => !client.revoked) ?? [];

  function selectClient(client?: Client) {
    setClientID(client?.id ?? "");
    setName(client?.name ?? "");
    setPorts(client?.ports ?? []);
  }

  function selectPort(id: string, data = registry) {
    setPortID(id);
    setPortClients(data?.clients.filter(c => !c.revoked && c.ports.includes(id)).map(c => c.id) ?? []);
  }

  async function load(id = clientID) {
    const data = await (await api(v2 + "/clients")).json() as Clients;
    setRegistry(data);
    selectClient(data.clients.find(client => client.id === id && !client.revoked));
    selectPort(portID, data);
  }

  useEffect(() => {
    void load().catch(e => setError(String(e)));
  }, []);

  async function mutate(action: "save" | "rotate" | "revoke" | "assign") {
    if (!registry) return;
    if ((action === "rotate" || action === "revoke") && !window.confirm(t("this_invalidates_the_previous_secret_existing_grants_can_last_until_expiry_continue"))) return;
    setIssued(undefined);
    setError("");
    setBusy(true);
    try {
      const revision = registry.revision;
      if (action === "assign") {
        await api(v2 + "/ports/" + portID + "/clients", json("PUT", { revision, clients: portClients }));
        await load();
        return;
      }
      const route = v2 + "/clients" + (clientID ? "/" + clientID : "");
      const result = await (await api(
        route + (action === "rotate" ? "/rotate" : ""),
        action === "save" ? json(clientID ? "PUT" : "POST", { revision, name, ports }) :
          json(action === "revoke" ? "DELETE" : "POST", { revision })
      )).json() as { client: Client; secret?: string };
      if (result.secret) {
        setIssued({ id: result.client.id, ports: result.client.ports, secret: result.secret });
        setCredentialPort(result.client.ports[0] ?? "");
        setExportTab("all");
      }
      await load(result.client.id);
      if (action === "revoke" || action === "save") setEditing(false);
    } catch (e) {
      setError(String(e));
    } finally {
      setBusy(false);
    }
  }

  function toggle(items: string[], id: string): string[] {
    return items.includes(id) ? items.filter(x => x !== id) : [...items, id];
  }

  const url = credentialPort && origin.startsWith("https://") ? origin.replace(/\/+$/, "") + "/api/v2/automation/grant/" + credentialPort : "";
  const credentials = issued ? `digest\nrequest = "POST"\nuser = "${issued.id}:${issued.secret}"\n` : "";
  const configEntry = (p: typeof unique[number], u: string) => {
    const service = (p.service_name || "").replace(/[\r\n\x00-\x1f\x7f]/g, " ").trim();
    const label = service ? service + " - TCP " + p.port : "TCP " + p.port;
    return '\n# ' + label + '\nurl = "' + u + '"\n';
  };
  const fullConfig = credentials + (issued && origin.startsWith("https://") ? unique.filter(p => issued.ports.includes(p.port_id!)).map(p => configEntry(p, origin.replace(/\/+$/, "") + "/api/v2/automation/grant/" + p.port_id)).join("") : "");
  const selectedExportPort = unique.find(p => p.port_id === credentialPort);
  const command = issued && url ? `curl --digest --request POST --user "${issued.id}:${issued.secret}" "${url}"` : "";

  function download(content: string, filename: string) {
    const href = URL.createObjectURL(new Blob([content], { type: "text/plain" }));
    const anchor = document.createElement("a");
    anchor.href = href;
    anchor.download = filename;
    anchor.click();
    URL.revokeObjectURL(href);
  }

  return <section className="panel">
    <h2>{t("automation_clients")}</h2>
    {error && <p role="alert" className="error">{error}</p>}
    <div className="section-title"><p className="muted">{t("programmatic_access_to_selected_ports")}</p><button onClick={() => { selectClient(); setIssued(undefined); setEditing(true); }}>{t("add_client")}</button></div>
    <div className="table-scroll"><table className="data-table"><thead><tr><th>{t("client")}</th><th>{t("ports")}</th><th>{t("last_request")}</th><th>{t("actions")}</th></tr></thead><tbody>{active.map(client => <tr key={client.id}><td>{client.name}</td><td>{unique.filter(p => client.ports.includes(p.port_id!)).map(p => p.port).join(", ") || "—"}</td><td>{client.last_activity ? formatDate(client.last_activity) : "—"}</td><td><button className={editing && clientID === client.id ? "compact active" : "secondary compact"} aria-pressed={editing && clientID === client.id} disabled={busy} onClick={() => { if (editing && clientID === client.id) { setEditing(false); return; } selectClient(client); setEditing(true); }}>{t("edit")}</button></td></tr>)}</tbody></table></div>
    {active.length === 0 && <p className="muted">{t("no_automation_clients")}</p>}
    {editing && <form className="editor-form" onSubmit={e => { e.preventDefault(); void mutate("save"); }}>
      <label>{t("name")}<input maxLength={120} required value={name} onChange={e => setName(e.target.value)} /></label>
      {active.find(c => c.id === clientID)?.last_activity && <p>{t("last_request")} {formatDate(active.find(c => c.id === clientID)?.last_activity ?? "")} · {active.find(c => c.id === clientID)?.last_ip}</p>}
      <fieldset className="allowed-port-picker"><legend>{t("allowed_ports")}</legend>
        <button type="button" className="secondary compact" onClick={() => setPorts(unique.map(p => p.port_id!))}>{t("select_all_ports")}</button>
        <div className="allowed-port-options">{unique.map(rule => <label key={rule.port_id}><input type="checkbox" checked={ports.includes(rule.port_id!)} onChange={() => setPorts(toggle(ports, rule.port_id!))} /> {rule.service_name || rule.port} · TCP {rule.port}</label>)}</div>
      </fieldset>
      <div className="table-actions">
        <button className="compact" disabled={busy || !registry}>{t("save_client")}</button>
        {clientID && <><button type="button" className="secondary compact" disabled={busy} onClick={() => void mutate("rotate")}>{t("rotate_secret")}</button>
        <button type="button" className="secondary compact danger-text" disabled={busy} onClick={() => void mutate("revoke")}>{t("remove_client")}</button></>}
        <button type="button" className="secondary compact" disabled={busy} onClick={() => setEditing(false)}>{t("close")}</button>
      </div>
    </form>}
    {issued && <section className="credential-export">
      <h3>{t("save_this_secret_now")}</h3><p>{t("it_is_shown_once_protect_the_curl_config_like_a_password")}</p>
      <div className="credential-tabs" role="tablist">{["all","credentials","port","command"].map(tab => <button type="button" role="tab" aria-selected={exportTab === tab} className={exportTab === tab ? "active compact" : "secondary compact"} key={tab} onClick={() => setExportTab(tab)}>{t("export_tab_" + tab)}</button>)}</div>
      {(exportTab === "port" || exportTab === "command" || exportTab === "credentials") && <div className="styled-port-picker"><label>{t("port")}</label><details><summary>{unique.find(p => p.port_id === credentialPort)?.service_name || credentialPort || t("choose_a_permitted_port")}</summary><div className="styled-port-options">{unique.filter(p => issued.ports.includes(p.port_id!)).map(p => <button type="button" className="secondary compact" key={p.port_id} onClick={e => {setCredentialPort(p.port_id!); e.currentTarget.closest("details")?.removeAttribute("open");}}>{p.service_name || p.port} · TCP {p.port}</button>)}</div></details></div>}
      <p>{t("export_help_" + exportTab)}</p>
      {(() => {
        const content = exportTab === "credentials" ? credentials : exportTab === "all" ? fullConfig : exportTab === "port" ? (url && selectedExportPort ? credentials + configEntry(selectedExportPort, url) : "") : command;
        const filename = exportTab === "all" ? "portkeeper-all.curl" : exportTab === "port" ? "portkeeper-port.curl" : "portkeeper.curl";
        const usage = exportTab === "command" ? "" : 'chmod 600 ~/' + filename + '\ncurl --config ~/' + filename + (exportTab === "credentials" ? ' "' + (url || "HTTPS_URL") + '"' : "");
        return <><textarea rows={5} readOnly value={content} aria-label={t("export_tab_" + exportTab)} /><div className="table-actions"><button className="secondary compact" disabled={!content} onClick={() => void navigator.clipboard.writeText(content).catch(e => setError(String(e)))}>{t("copy")}</button>{exportTab !== "command" && <button className="secondary compact" disabled={!content || (exportTab === "all" && fullConfig === credentials)} onClick={() => download(content, filename)}>{t("download_curl_config")}</button>}{url && <button className="secondary compact" onClick={() => void navigator.clipboard.writeText(url).catch(e => setError(String(e)))}>{t("copy_url")}</button>}</div>{usage && <><p>{t("export_file_permissions")}</p><textarea rows={2} readOnly value={usage} /><button className="secondary compact" onClick={() => void navigator.clipboard.writeText(usage).catch(e => setError(String(e)))}>{t("copy_usage")}</button></>}</>;
      })()}
      <button className="secondary compact" onClick={() => setIssued(undefined)}>{t("hide_secret")}</button>
    </section>}
    <details className="port-permissions" open={Boolean(portID)}><summary>{t("permissions_by_port")}</summary>
    <div className="styled-port-picker"><label>{t("port")}</label><details><summary>{portID ? unique.find(p => p.port_id === portID)?.service_name || portID : t("choose_a_port")}</summary><div className="styled-port-options">{unique.map(p => <button type="button" key={p.port_id} className="secondary compact" aria-pressed={portID === p.port_id} onClick={e => { selectPort(p.port_id!); e.currentTarget.closest("details")?.removeAttribute("open"); }}>{p.service_name || p.port} · TCP {p.port}</button>)}</div></details></div>
    {portID && <fieldset><legend>{t("allowed_clients")}</legend>
      <button className="secondary compact" onClick={() => setPortClients(active.map(c => c.id))}>{t("select_all_clients")}</button>
      {active.map(c => <label key={c.id}><input type="checkbox" checked={portClients.includes(c.id)} onChange={() => setPortClients(toggle(portClients, c.id))} /> {c.name}</label>)}
      <button className="compact" disabled={busy} onClick={() => void mutate("assign")}>{t("save_permissions")}</button>
    </fieldset>}
  </details>
  </section>;
}

export function AuditAdmin({ api }: { api: API }) {
  useLanguage();
  const [events, setEvents] = useState<Audit[]>([]);
  const [before, setBefore] = useState("");
  const [filters, setFilters] = useState({ port: "", actor: "", method: "", result: "" });
  const [error, setError] = useState("");
  async function search(cursor = "") {
    setError("");
    const query = new URLSearchParams(Object.entries(filters).filter(([, value]) => value));
    if (cursor) query.set("before", cursor);
    try {
      const result = await (await api(v2 + "/audit?" + query)).json() as { events: Audit[]; next_before: string };
      setEvents(result.events);
      setBefore(result.next_before);
    } catch (e) {
      setError(String(e));
    }
  }
  useEffect(() => { void search(); }, []);
  return <section className="panel">
    <h2>{t("access_log")}</h2>
    <form className="form-grid audit-filters" onSubmit={e => { e.preventDefault(); void search(); }}>
      {(Object.keys(filters) as (keyof typeof filters)[]).map(key => <label key={key}>{t(key)}<input value={filters[key]} onChange={e => setFilters({ ...filters, [key]: e.target.value })} /></label>)}
      <div><button>{t("filter")}</button></div>
    </form>
    {error && <p role="alert" className="error">{error}</p>}
    <div className="table-scroll"><table className="data-table"><thead><tr><th>{t("time")}</th><th>{t("method")}</th><th>{t("client")}</th><th>{t("source_ip")}</th><th>{t("target_ip_address")}</th><th>TCP</th><th>{t("result")}</th></tr></thead><tbody>{events.map((event, i) => <tr key={i}><td>{formatDate(event.time)}</td><td>{event.method}</td><td>{event.actor_name || event.actor || "—"}{event.actor && !event.verified ? t("unverified") : ""}{event.client_info && <div className="muted">{event.client_info}</div>}</td><td>{event.source_ip}</td><td>{event.target_ip}</td><td>{event.port || "—"}</td><td>{event.result} {event.reason}</td></tr>)}</tbody></table></div>
    {before && <button className="secondary" onClick={() => void search(before)}>{t("older_events")}</button>}
  </section>;
}

type Device = { id: string; name: string; created_at: string; revoked: boolean };
type Update = { phase: string; installed: string; available?: string; message?: string; notes?: string; time?: string; last_checked?: string };

export function ServerAdmin({ api, section = "server" }: { api: API; section?: "server" | "devices" | "history" }) {
  useLanguage();
  const [devices, setDevices] = useState<Device[]>([]);
  const [capabilities, setCapabilities] = useState<string[]>([]);
  const [update, setUpdate] = useState<Update>();
  const [history, setHistory] = useState<Update[]>([]);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);

  async function refresh() {
    const info = await (await api(v2 + "/info")).json() as { capabilities: string[] };
    setCapabilities(info.capabilities);
    const result = await (await api(v2 + "/devices")).json() as { devices: Device[] };
    setDevices(result.devices);
    if (info.capabilities.includes("updater")) {
      const [status, recent] = await Promise.all([
        api(v2 + "/update/status").then(response => response.json() as Promise<Update>),
        api(v2 + "/update/history").then(response => response.json() as Promise<{ entries: Update[] }>),
      ]);
      setUpdate(status);
      setHistory(recent.entries);
    }
  }

  async function run(action: () => Promise<void>) {
    setError("");
    setBusy(true);
    try { await action(); }
    catch (e) { setError(String(e)); }
    finally { setBusy(false); }
  }

  useEffect(() => { void run(refresh); }, []);

  const [updateAction, setUpdateAction] = useState<"check" | "install" | "">("");
  const updateBusy = ["queued", "checking", "installing", "recovering"].includes(update?.phase ?? "");
  const [queuedInstall, setQueuedInstall] = useState(false);
  const installing = updateAction === "install" || (queuedInstall && update?.phase === "queued") || ["installing", "recovering"].includes(update?.phase ?? "");
  const checking = !installing && (updateAction === "check" || ["queued", "checking"].includes(update?.phase ?? ""));
  useEffect(() => {
    if (!capabilities.includes("updater") || busy || updateAction) return;
    let active = true;
    let pending = false;
    const poll = async () => {
      if (pending) return;
      pending = true;
      try {
        const status = await (await api(v2 + "/update/status")).json() as Update;
        if (active) {
          setUpdate(status);
          if (status.phase !== "queued") setQueuedInstall(false);
          if (!["queued", "checking", "installing", "recovering"].includes(status.phase)) {
            const recent = await (await api(v2 + "/update/history")).json() as { entries: Update[] };
            if (active) setHistory(recent.entries);
          }
        }
      } catch { /* Retry on next tick. */ }
      finally { pending = false; }
    };
    const timer = window.setInterval(() => void poll(), 3000);
    return () => { active = false; window.clearInterval(timer); };
  }, [capabilities, busy, updateAction]);
  async function requestUpdate(install: boolean) {
    if (install && !window.confirm(t("confirm_update", {version: update?.available ?? ""}))) return;
    setUpdateAction(install ? "install" : "check");
    try {
      await api(v2 + "/update/" + (install ? "start" : "check"), { method: "POST" });
      setQueuedInstall(install);
      setUpdate(previous => previous && { ...previous, phase: "queued" });
    } finally { setUpdateAction(""); }
  }

  return <section className="panel">
    <div className="section-title"><h2>{t("server")}</h2><button className="secondary compact" disabled={busy} onClick={() => void run(refresh)}>{t("refresh")}</button></div>
    {error && <p role="alert" className="error">{error}</p>}
    {section === "server" && capabilities.includes("updater") && <section className="server-block">
      <h3>{t("server_update")}</h3>
      {update && <div className="server-metrics"><div><small>{t("installed")}</small><strong>{update.installed}</strong></div><div><small>{t("available")}</small><strong>{update.available || "—"}</strong></div><div><small>{t("status")}</small><strong className={update.phase === "current" || (update.phase === "succeeded" && update.available === update.installed) ? "update-current" : update.phase === "available" ? "update-available" : ""}>{update.phase === "current" || (update.phase === "succeeded" && update.available === update.installed) ? t("server_up_to_date") : update.phase === "available" ? t("new_update_available") : phaseLabel(update.phase)}</strong></div></div>}
      {update?.last_checked && <p>{t("last_checked")}: {formatDate(update.last_checked)}</p>}
      {update?.message && ["failed", "rolled_back"].includes(update.phase) && <p className="error">{update.message}</p>}
      <div className="table-actions update-buttons">
        <button className="secondary" disabled={busy || updateBusy || !!updateAction || !update} aria-busy={checking} onClick={() => void run(() => requestUpdate(false))}>{checking ? <><span className="update-spinner" aria-hidden="true" />{t("checking_for_updates")}</> : t("check_for_updates")}</button>
        <button disabled={busy || updateBusy || !!updateAction || update?.phase !== "available"} aria-busy={installing} onClick={() => void run(() => requestUpdate(true))}>{installing ? <><span className="update-spinner" aria-hidden="true" />{t("installing_update")}</> : t("install_update")}</button>
      </div>


    </section>}
    {section === "history" && <section className="server-block"><h3>{t("update_history_last_10")}</h3>      {history.length > 0 && <><div className="table-scroll"><table className="data-table"><thead><tr><th>{t("version")}</th><th>{t("time")}</th></tr></thead><tbody>{[...history].reverse().filter(entry => entry.phase === "succeeded").slice(0, 10).map((entry, i) => <tr key={i}><td>{entry.installed}</td><td>{entry.time ? formatDate(entry.time) : "—"}</td></tr>)}</tbody></table></div></>}</section>}
    {section === "devices" && <section className="server-block"><h3>{t("administrator_devices")}</h3>    {devices.length === 0 && <p className="muted">{t("no_enrolled_devices")}</p>}
    <div className="table-scroll"><table className="data-table"><thead><tr><th>{t("name")}</th><th>{t("time")}</th><th>{t("actions")}</th></tr></thead><tbody>{devices.map(device => <tr key={device.id}>
      <td><strong>{device.name}</strong><details><summary>ID</summary><code>{device.id}</code></details></td><td>{formatDate(device.created_at)}</td><td className="device-actions">{device.revoked ? "· " + t("revoked") :
        <><button className="secondary compact" disabled={busy} onClick={() => { const name = window.prompt(t("device_name"), device.name)?.trim(); if (name && name !== device.name) void run(async () => { await api(v2 + "/devices/" + device.id, { method: "PUT", body: JSON.stringify({ name }) }); await refresh(); }); }}>{t("rename_device")}</button><button className="secondary compact danger-text" disabled={busy} onClick={() => {
          if (window.confirm(t("revoke_this_device_s_signed_api_access"))) void run(async () => {
            await api(v2 + "/devices/" + device.id, { method: "DELETE" });
            await refresh();
          });
        }}>{t("revoke")}</button></>}
    </td></tr>)}</tbody></table></div>
</section>}
  </section>;
}

export function PortCreator({ api, onSave, onCancel }: { api: API; onSave: () => void; onCancel: () => void }) {
  useLanguage();
  const [source, setSource] = useState<{ revision: string }>();
  const [registry, setRegistry] = useState<Clients>();
  const [port, setPort] = useState("");
  const [name, setName] = useState("");
  const [path, setPath] = useState("/");
  const [cidrs, setCIDRs] = useState("");
  const [selected, setSelected] = useState<string[]>([]);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const active = registry?.clients.filter(c => !c.revoked) ?? [];

  async function refresh() {
    setError("");
    setBusy(true);
    try {
      const [rules, clients] = await Promise.all([
        api(v2 + "/ports").then(response => response.json() as Promise<{ revision: string }>),
        api(v2 + "/clients").then(response => response.json() as Promise<Clients>),
      ]);
      setSource(rules);
      setRegistry(clients);
      setSelected(current => current.filter(id => clients.clients.some(c => c.id === id && !c.revoked)));
    } catch (e) { setError(String(e)); }
    finally { setBusy(false); }
  }

  useEffect(() => { void refresh(); }, []);

  async function save(event: FormEvent) {
    event.preventDefault();
    if (!source || !registry) return;
    setBusy(true);
    setError("");
    try {
      await api(v2 + "/ports", json("POST", {
        revision: source.revision, client_revision: registry.revision, initial_clients: selected,
        rules: [{ port: Number(port), service_name: name, path, allowed_networks: cidrs.split(/\r?\n/).map(x => x.trim()).filter(Boolean) }],
      }));
      onSave();
    } catch (e) { setError(String(e)); }
    finally { setBusy(false); }
  }

  return <form className="cidr-editor" onSubmit={save}>
    <h3>{t("add_protected_port")}</h3>
    {error && <p role="alert" className="error">{error}</p>}
    <div className="form-grid">
      <label>{t("tcp_port")}<input type="number" min="1" max="65535" value={port} onChange={e => setPort(e.target.value)} required /></label>
      <label>{t("service")}<input maxLength={120} value={name} onChange={e => setName(e.target.value)} /></label>
      <label>{t("service_path")}<input value={path} onChange={e => setPath(e.target.value)} /></label>
      <label>{t("permanent_cidrs")}<textarea rows={3} value={cidrs} onChange={e => setCIDRs(e.target.value)} /></label>
    </div>
    <fieldset><legend>{t("initial_automation_clients")}</legend>
      <button type="button" className="secondary compact" disabled={busy || active.length === 0} onClick={() => setSelected(active.map(c => c.id))}>{t("add_all_active_clients")}</button>
      {active.map(client => <label key={client.id}><input type="checkbox" checked={selected.includes(client.id)}
        onChange={e => setSelected(current => e.target.checked ? [...current, client.id] : current.filter(id => id !== client.id))} /> {client.name}</label>)}
    </fieldset>
    <div className="table-actions">
      <button disabled={busy || !source || !registry}>{t("create_port")}</button>
      <button type="button" className="secondary compact" disabled={busy} onClick={() => void refresh()}>{t("reload_revisions")}</button>
      <button type="button" className="secondary compact" disabled={busy} onClick={onCancel}>{t("cancel")}</button>
    </div>
  </form>;
}
