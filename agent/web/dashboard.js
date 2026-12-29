"use strict";
const $ = id => document.getElementById(id);
const guest = document.body.dataset.guest;
const token = location.hash.slice(1) || sessionStorage.getItem("simgrid-token");
if (location.hash) { sessionStorage.setItem("simgrid-token", token); history.replaceState(null, "", location.pathname+location.search); }
let sessionHost = "local", controlID = "";
let availableDevices = [];
let sessionTools = new Set(), occupied = false, transferable = false, rotationRequest = null;
let records = [], runID = "", session = "", selected = "", watching = false, controlled = false, generation = 0;
let frameRequest = null, awaitingFrame = false, changingControl = false;
let paused = false, resumePreview = false, checkingLive = false, pendingTap = null, expanded = false;
let confirmedPose = "", currentFrame = "", annotation = null, foldRequest = null, lastPosture = "", stageTimer;
const labels = {passed:uiText("通过"), failed:uiText("失败"), running:uiText("运行中"), cancelled:uiText("已取消"), unknown:uiText("历史记录")};
function node(tag, text, cls) { const e = document.createElement(tag); e.textContent = text; if (cls) e.className = cls; return e; }
function notice(message = "") { $("notice").textContent = message; $("notice").hidden = !message; }
function action(fn) { return async (...args) => { try { notice(); await fn(...args); } catch(e) { notice(e.message); } }; }
async function api(path, method = "GET", body, binary = false, activeSession = session, signal) {
  const headers = {Authorization: "Bearer " + token, "X-SimGrid-Session": activeSession};
  const currentControl = controlID;
  if (currentControl && controlled && path === "call" && activeSession === session &&
      body?.arguments?.device === selected && body.tool !== "claim_device")
    headers["X-SimGrid-Control"] = currentControl;
  if (body !== undefined) headers["Content-Type"] = "application/json";
  const res = await fetch("/api/" + path, {method, headers, signal, body: body === undefined ? undefined : JSON.stringify(body)});
  if (!res.ok) {
    if (res.status === 401) throw Error(uiText(guest ? "请使用主机提供的完整共享链接。" : "请从 DeviceLoomAI 重新打开运行台。"));
    const data = await res.json().catch(() => ({}));
    if (data.interrupted && session === activeSession && currentControl === controlID &&
        (!body?.arguments?.device || body.arguments.device === selected))
      applyLive({paused:data.paused, controlled:false, takenOver:data.takenOver});
    if (res.status === 409 && data.error?.includes("过期")) {
      if (activeSession === cloudSession) {cloudSession = ""; cloudHandle = ""; cloudControls();}
      else if (session === activeSession) {session = ""; controlled = false; stopWatching(); controls(); notice(uiText(data.error));}
    }
    throw Error(uiText(data.error) || ("HTTP " + res.status));
  }
  if (body?.tool === "claim_device" && body.live && activeSession === session && body.arguments.device === selected)
    controlID = res.headers?.get("X-SimGrid-Control") || "";
  if (binary === "stream") return res;
  return res.status === 204 ? null : binary ? res.blob() : res.json();
}
function setupSharing() {
  if (guest) {
    // Guests have only one page and one host. Use the nav row for the live controls.
    $("dashboardNav").after($("liveBar"));
    $("guestMode").hidden = false;
    $("guestMode").textContent = uiText(guest === "view" ? "只读" : "可操作设备");
    return;
  }
  const dialog = $("lanDialog"), link = $("lanLink"), toggle = $("lanControl");
  const message = $("lanNotice");
  const controls = [toggle, $("lanStart"), $("lanStop"), $("lanCopy"), $("lanPause")];
  let sharingPaused = false;
  function render(result) {
    $("lan").classList.toggle("active", !!result.url);
    $("lanStart").hidden = !!result.url;
    $("lanActive").hidden = !result.url;
    toggle.checked = result.control;
    sharingPaused = !!result.paused;
    $("lanPause").textContent = uiText(sharingPaused ? "恢复共享" : "暂停共享");
    $("lan").textContent = uiText(sharingPaused ? "共享已暂停。" : "局域网共享");
    if (result.url && dialog.open) {
      const url = new URL(result.url);
      url.searchParams.set("lang", document.documentElement.lang);
      link.value = url.href;
    } else link.value = "";
    $("lanCopy").textContent = uiText("复制链接");
  }
  async function update(method = "GET") {
    if (toggle.disabled) return;
    const control = toggle.checked;
    const previous = link.value;
    const renew = method === "POST" && !!previous;
    controls.forEach(b => b.disabled = true);
    link.value = "";
    message.hidden = !renew;
    message.classList.toggle("success", false);
    message.textContent = renew ? uiText("正在更新共享链接…") : "";
    try {
      if (renew) {
        // A different tab may have stopped or replaced the share since this dialog opened.
        const current = await api("lan");
        if (!current.url || new URL(current.url).hash !== new URL(previous).hash) {
          throw Error(uiText("共享状态已更改，请确认后重试。"));
        }
        // Revoke the old token and release guest sessions before issuing new permissions.
        await api("lan", "DELETE");
      }
      if (method === "pause" || method === "resume") render(await api("lan/" + method, "POST"));
      else render(await api("lan", method, method === "POST" ? {control} : undefined));
      if (renew) {
        message.classList.toggle("success", true);
        message.textContent = uiText("权限已更新。旧链接已失效，请复制新链接。");
      }
    } catch (error) {
      if (method !== "GET") {
        const current = await api("lan").catch(() => null);
        if (current) render(current);
        else toggle.checked = false;
      }
      message.hidden = false;
      message.textContent = error.message;
    } finally {
      controls.forEach(b => b.disabled = false);
    }
  }
  $("lan").onclick = () => {
    dialog.showModal();
    $("lan").setAttribute("aria-expanded","true");
    update();
  };
  dialog.onclose = () => {link.value = ""; $("lan").setAttribute("aria-expanded","false");};
  toggle.onchange = () => { if (link.value) return update("POST"); };
  $("lanStart").onclick = () => update("POST");
  $("lanStop").onclick = () => update("DELETE");
  $("lanPause").onclick = () => update(sharingPaused ? "resume" : "pause");
  link.onclick = () => link.select();
  $("lanCopy").onclick = async () => {
    try {
      await navigator.clipboard.writeText(link.value);
      $("lanCopy").textContent = uiText("已复制");
    } catch {
      link.select();
      $("lanNotice").hidden = false;
      $("lanNotice").textContent = uiText("请复制选中的链接。");
    }
  };
  if (token) update();
}
const appearance = $("appearance");
let appearanceVersion = 0;
let appearanceWrite = Promise.resolve();
function applyAppearance(mode) {
  if (!["system", "light", "dark"].includes(mode)) return;
  document.documentElement.dataset.appearance = mode;
  appearance.value = mode;
}
applyAppearance(document.documentElement.dataset.appearance);
async function syncAppearance() {
  if (!token || document.hidden) return;
  const version = appearanceVersion;
  try {
    await appearanceWrite;
    const result = await api("appearance");
    if (version === appearanceVersion) applyAppearance(result.mode);
  } catch { /* Keep the current appearance when the local dashboard is offline. */ }
}
appearance.onchange = () => {
  const mode = appearance.value, version = ++appearanceVersion;
  applyAppearance(mode);
  appearanceWrite = appearanceWrite.then(async () => {
    try { await api("appearance", "POST", {mode}); }
    catch (error) {
      if (version === appearanceVersion) {
        notice(error.message);
        try { applyAppearance((await api("appearance")).mode); } catch {}
      }
    }
  });
};
document.addEventListener("visibilitychange", syncAppearance);
window.addEventListener("focus", syncAppearance);
setInterval(syncAppearance, 2500);

function tool(name, args={}, signal) { return api("call", "POST", {tool:name, arguments:args}, false, session, signal); }
function date(record) { return new Date(record.started_at || record.mtime * 1000).toLocaleString(); }
async function loadRuns() {
  records = await api("runs");
  const project = $("project").value;
  $("project").replaceChildren(new Option(uiText("全部项目"),""), ...[...new Set(records.map(r => r.project).filter(Boolean))].sort().map(p=>new Option(p,p)));
  $("project").value = project;
  renderRuns();
}
function renderRuns() {
  const list = records.filter(r => !$("project").value || r.project === $("project").value);
  $("total").textContent = list.length ? list.length + uiText(" 次运行 · ") + list.filter(r=>r.status==="passed").length + uiText(" 次通过") : uiText("暂无运行记录");
  $("trend").replaceChildren(); $("history").replaceChildren();
  for (const r of list.slice(0,32).reverse()) {
    const b=node("button","",r.status); b.title=r.name+" · "+(labels[r.status]||r.status); b.setAttribute("aria-label", b.title);
    b.onclick=action(()=>detail(r.id)); $("trend").append(b);
  }
  for (const r of list) {
    const b=node("button","","record"); b.append(node("strong",r.name),node("span",labels[r.status]||r.status,r.status),node("small",date(r)+" · "+(r.device||r.kind||r.id)));
    b.onclick=action(()=>detail(r.id)); $("history").append(b);
  }
}
async function detail(id) {
  runID=id;
  const r=await api("runs/"+encodeURIComponent(id));
  if(runID!==id)return;
  $("detailTitle").textContent=r.name;
  const box=$("detail"); box.replaceChildren(node("p",(labels[r.status]||r.status)+" · "+date(r)));
  const form=node("form","","project-form"), field=node("input",""), save=node("button",uiText("保存项目"));
  field.value=records.find(row=>row.id===id)?.project||"";field.placeholder=uiText("项目名称");field.setAttribute("aria-label",uiText("项目名称"));
  form.append(field,save); form.onsubmit=action(async e=>{e.preventDefault();await api("project","POST",{id,project:field.value});await loadRuns();}); box.append(form);
  if(r.summary)box.append(node("pre",r.summary));
  if(r.error)box.append(node("pre",r.error));
  if(r.steps?.length){const ol=node("ol",""); for(const step of r.steps)ol.append(node("li",step.name+" · "+(labels[step.status]||step.status),step.status));box.append(ol);}
  for(const file of r.files){const b=node("button",file.name+" · "+Math.ceil(file.bytes/1024)+" KB","file");
    b.onclick=action(async()=>{const blob=await api("runs/"+encodeURIComponent(id)+"/"+file.name.split("/").map(encodeURIComponent).join("/"),"GET",undefined,true);
      const url=URL.createObjectURL(blob), a=document.createElement("a");a.href=url;a.download=file.name.split("/").pop();a.click();setTimeout(()=>URL.revokeObjectURL(url),1500);}); box.append(b);}
}
function discoveryTimeout() {
  return guest ? AbortSignal.timeout?.(20000) : undefined;
}
async function ensureSession(host="local") {
  if(session && sessionHost!==host){await api("sessions","DELETE");session="";controlled=false;selected="";stopWatching();}
  if (!session) {
    const result = await api("sessions","POST",guest ? {host,includeDevices:true} : {host},
      false,session,discoveryTimeout());
    session = result.session;
    sessionHost = host;
    sessionTools = new Set(result.tools || []);
    if (guest && result.paused) applyLive({paused:true});
    return result.devices;
  }
}
let discovering = false;
async function devices() {
  if (discovering || changingControl || annotation) return;
  discovering = true;
  if (!selected && !paused) $("placeholder").textContent = uiText("正在查找在线设备…");
  controls();
  try {
    await loadDevices();
  } catch (error) {
    if (!selected && !paused) $("placeholder").textContent = uiText("未能获取设备，点「刷新」重试。");
    throw error;
  } finally {
    discovering = false;
    controls();
  }
}
async function loadDevices() {
  const host=$("host").value || "local";
  const available=guest ? ["local"] : await api("hosts");
  $("host").replaceChildren(...available.map(h=>new Option(h==="local"?uiText("本机"):h,h)));
  $("host").value=available.includes(host)?host:"local";
  const initial = await ensureSession($("host").value);
  // Existing sessions and earlier hosts use the standalone inventory call.
  const list = initial ?? await tool("list_devices", {}, discoveryTimeout());
  if ($("devices").hidden || annotation || changingControl) return;
  availableDevices=list;
  $("device").replaceChildren(...list.map(d => {
    const duplicate = list.some(other => other !== d && other.name === d.name);
    const option = new Option(duplicate ? d.name + " · " + d.udid : d.name, d.udid);
    option.title = d.udid;
    return option;
  }));
  if(list.some(d=>d.udid===selected)) $("device").value=selected;
  const dock = $("deviceDock");
  dock.hidden = list.length < 2;
  const shortcuts = dock.hidden ? [] : list.map((device, index) => {
    const duplicate = list.some(other => other !== device && other.name === device.name);
    const button = node("button", duplicate ? device.name + " · " + (index + 1) : device.name);
    button.type = "button";
    button.title = duplicate ? device.name + " · " + device.udid : device.name;
    button.value = device.udid;
    button.dataset.shape = device.profile === "fold" || /duo|fold/i.test(device.name) ? "fold" :
      device.profile === "tablet" || /ipad|tablet/i.test(device.name) ? "tablet" : "phone";
    button.onclick = action(async () => {
      if (button.disabled) return;
      $("device").value = device.udid;
      await selectDevice();
      if (!watching) startWatching();
    });
    return button;
  });
  dock.replaceChildren(...shortcuts);
  await selectDevice();
  if (!list.length && !paused) $("placeholder").textContent = uiText("暂无在线设备，设备上线后将自动显示。");
}
// Only rediscover while empty. Never override an explicit stop on a selected device.
setInterval(() => {
  if (!selected && session && !paused && !document.hidden && !$("devices").hidden) action(devices)();
}, 5000);
function syncDock() {
  for (const button of $("deviceDock").children) {
    const active = button.value === selected;
    if (active && button.getAttribute("aria-pressed") !== "true")
      button.scrollIntoView({block:"nearest", inline:"nearest"});
    button.disabled = changingControl || paused || !!annotation;
    button.setAttribute("aria-pressed", String(active));
    button.classList.toggle("live", active && watching && !awaitingFrame && !$("screen").hidden);
  }
}
function controlStatus(text = "", error = false) {
  const field = $("controlStatus");
  field.textContent = text;
  field.hidden = !text;
  field.classList.toggle("failed", error);
}
// Video and input may finish in either order. Keep the live picture visible
// while claiming, but never make a stale frame an interactive target.
function previewProgress() {
  const claiming = changingControl && !controlled;
  const busy = !paused && ((discovering && !selected) || awaitingFrame || claiming);
  $("stage").setAttribute("aria-busy", String(busy));
  const progress = $("streamProgress");
  progress.hidden = !busy || !watching || $("screen").hidden;
  if (!progress.hidden) {
    progress.textContent = uiText(awaitingFrame ? "正在恢复实时画面…" :
      pendingTap ? "接管中，已收到点击。" : "正在连接触控通道…");
  }
}
function waitForFrame() {
  endTouch();
  pendingTap = null;
  currentFrame = "";
  awaitingFrame = true;
  controls();
}
function stopWatching() {
  endTouch();
  watching = awaitingFrame = false;
  clearAnnotation();
  currentFrame = "";
  finishFold();
  finishRotation();
  stageMessage("");
  $("shell").hidden = true;
  $("annotate").disabled = true;
  pendingTap = null;
  generation++;
  frameRequest?.abort();
  frameRequest = null;
  $("watch").textContent = uiText("观看");
  $("screen").hidden = $("tapMark").hidden = true;
  $("screen").width = 0;
  $("placeholder").hidden = false;
  $("placeholder").textContent = uiText("选择设备并点「观看」。");
  controls();
}
function startWatching() {
  if (watching || !selected || paused) return;
  watching = true;
  $("watch").textContent = uiText("停止观看");
  $("placeholder").textContent = uiText("正在连接设备画面…");
  waitForFrame();
  frames(++generation);
}
function applyLive(state) {
  if (state.posture && !annotation && !foldRequest && state.posture.revision !== lastPosture) {
    lastPosture = state.posture.revision;
    showPosture(state.posture.pose);
  }
  if (!controlled && !state.paused && typeof state.occupied === "boolean" &&
      (state.occupied !== occupied || !!state.transferable !== transferable)) {
    occupied = state.occupied;
    transferable = !!state.transferable;
    if (guest !== "view") controlStatus(uiText(transferable ? "其他人操作中，点「接管」即可接替。" :
      occupied ? "有人操作中，可继续观看。" : "设备已空闲，可以接管。"));
    controls();
  }
  if (state.paused && !paused) {
    paused = true;
    resumePreview = watching;
    occupied = transferable = false;
    controlled = false;
    stopWatching();
    if ($("treeDialog").open) $("treeDialog").close();
    $("outline").textContent = "";
    $("placeholder").textContent = uiText("共享已暂停。");
    controlStatus();
  } else if (!state.paused && paused) {
    paused = false;
    controlStatus();
    notice();
    $("placeholder").textContent = uiText("选择设备并点「观看」。");
    if (resumePreview) startWatching();
    resumePreview = false;
  } else if (controlled && state.controlled === false) {
    endTouch();
    controlled = false;
    finishFold();
    finishRotation();
    pendingTap = null;
    occupied = state.occupied ?? !!state.takenOver;
    transferable = state.transferable ?? !!state.takenOver;
    if ($("treeDialog").open) $("treeDialog").close();
    $("outline").textContent = "";
    controlStatus(uiText(state.takenOver ? "其他人已接管，你可以继续观看。" : "主机已收回控制，仍可观看。"));
  } else return;
  controls();
}
async function syncLive() {
  if (checkingLive || changingControl || !session || document.hidden || $("devices").hidden ||
      (!guest && !controlled && !watching)) return;
  checkingLive = true;
  const device = selected, current = session, hadControl = controlled, identity = controlID;
  try {
    const state = await api("live?device=" + encodeURIComponent(device));
    if (device === selected && current === session && !changingControl && controlled === hadControl && identity === controlID) applyLive(state);
  } catch { /* A transient status failure must not interrupt an active preview. */ }
  finally { checkingLive = false; }
}
setInterval(syncLive, 1000);
// Pause inactive tabs without giving up control on a brief tab switch.
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) syncLive();
  if (!watching || annotation) return;
  waitForFrame();
  generation++;
  frameRequest?.abort();
  if (!document.hidden) frames(generation);
});
function controls() {
  previewProgress();
  $("liveBar").classList.toggle("controlling", controlled);
  $("watch").setAttribute("aria-pressed", String(watching));
  const enabled = controlled && !changingControl && !annotation && !paused && !rotationRequest && !awaitingFrame;
  const current = availableDevices.find(d => d.udid === selected);
  const simulator = ["simulator","emulator"].includes(current?.kind);
  const android = selected.startsWith("android:");
  $("navigationKeys").hidden = !current || guest === "view" || sessionHost !== "local" || !sessionTools.has("press_button");
  $("deviceBack").hidden = !android;
  $("deviceRecents").hidden = !android && !simulator;
  $("deviceRotate").hidden = !simulator || !sessionTools.has("rotate_display");
  $("deviceRotate").classList.toggle("pending", !!rotationRequest);
  for (const button of $("navigationKeys").querySelectorAll("button"))
    button.disabled = !enabled || !!foldRequest || !watching || $("screen").hidden;
  $("claim").classList.toggle("occupied", occupied && !controlled);
  $("duo").hidden = !availableDevices.some(d => d.udid === selected && (/Duo/i.test(d.name + " " + (d.runtime || "")) || d.profile === "fold"));
  for (const b of $("duo").querySelectorAll("button")) b.disabled = !enabled;
  $("webAttach").disabled = !enabled;
  if (!controlled) { controlID = ""; clearWeb(); }
  $("host").disabled = discovering || changingControl || paused || !!annotation;
  $("device").disabled = !selected || changingControl || paused || !!annotation;
  $("claim").disabled = !selected || changingControl || paused || !!annotation;
  $("refresh").disabled = discovering || changingControl || !!annotation;
  syncDock();
  $("annotate").disabled = !currentFrame || changingControl || paused || !!rotationRequest || !!foldRequest || !!annotation?.saving;
  $("annotate").hidden = sessionHost !== "local";
  $("tree").disabled = !enabled;
  $("claim").textContent = changingControl ? uiText(controlled ? "正在释放…" : "正在接管…") : uiText(controlled ? "释放设备" : "接管");
  $("watch").disabled = !selected || changingControl || paused || !!annotation;
  $("screen").classList.toggle("interactive", enabled);
}
async function selectDevice() {
  const next = $("device").value;
  $("device").title = next;
  if (selected !== next) {
    if (controlled) {
      changingControl = true;
      endTouch();
      controls();
      try {
        await tool("release_device", {device:selected});
      } catch (error) {
        $("device").value = selected;
        throw error;
      } finally {
        changingControl = false;
        controls();
      }
    }
    stopWatching();
    selected = next;
    occupied = transferable = false;
    lastPosture = "";
    confirmedPose = "";
    $("shell").classList.toggle("half", false);
    controlled = false;
    controlStatus();
    $("outline").textContent = "";
    for (const b of $("duo").querySelectorAll("button")) b.setAttribute("aria-pressed", "false");
    // Selecting a device opens the preview only. Control always requires a separate action.
    if (paused) {
      resumePreview = !!next;
      $("placeholder").textContent = uiText("共享已暂停。");
    } else if (next) {
      startWatching();
    }
  }
  controls();
}

// A 4-byte network-order length precedes each JPEG. A zero is an idle heartbeat.
// Reads may split the header or contain several frames. Only decode the newest waiting frame.
async function readFrames(reader, deliver) {
  const header = new Uint8Array(4);
  let frame = null, used = 0;
  while (true) {
    const {value, done} = await reader.read();
    if (done) return;
    let offset = 0;
    while (offset < value.length) {
      const target = frame || header;
      const count = Math.min(target.length - used, value.length - offset);
      target.set(value.subarray(offset, offset + count), used);
      used += count;
      offset += count;
      if (used < target.length) continue;
      used = 0;
      if (frame) {
        deliver(new Blob([frame], {type:"image/jpeg"}));
        frame = null;
      } else {
        const size = new DataView(header.buffer).getUint32(0);
        if (size > 4 * 1024 * 1024) throw Error("Invalid preview frame");
        if (size) frame = new Uint8Array(size);
      }
    }
  }
}
async function frames(version, retries = 0) {
  const path = "screen?device=" + encodeURIComponent(selected);
  const active = () => watching && generation === version && !document.hidden;
  if (!active()) return;
  const screen = $("screen"), context = screen.getContext("2d", {alpha:false});
  let pending = null, painting = null, displayed = false, live = false;
  function fail(error) {
    stopWatching();
    const timeout = error.name === "AbortError" || error.name === "TimeoutError";
    $("placeholder").textContent = uiText(timeout ? "画面连接超时，点「观看」重试。" : "无法显示画面，点「观看」重试。");
    if (!timeout) notice(error.message);
  }
  async function draw(blob, id) {
    const source = frameRequest;
    const current = () => active() && source === frameRequest && !source.signal.aborted;
    pending = {blob, id};
    if (painting === source) return;
    painting = source;
    try {
      while (pending && current()) {
        const next = pending;
        pending = null;
        const image = await createImageBitmap(next.blob);
        // Decoding continues after fetch is aborted. Never revive stale input
        // with a late bitmap from an old stream or a timed-out first frame.
        if (current()) {
          if (screen.width !== image.width || screen.height !== image.height) {
            const oldRatio = screen.height ? screen.width / screen.height : 0;
            screen.width = image.width;
            screen.height = image.height;
            // Fit the canvas itself, so its hit area never includes letterboxing.
            screen.style.setProperty("--screen-ratio", image.width / image.height);
            const ratio = image.width / image.height;
            if (displayed && (oldRatio > 1) !== (ratio > 1) && Math.abs(oldRatio*ratio - 1) < .04 &&
                !window.matchMedia?.("(prefers-reduced-motion: reduce)").matches) {
              $("shell").animate?.([{transform:"rotate("+(ratio > 1 ? 70 : -70)+"deg) scale(.78)"}, {transform:"none"}],
                {duration:245,easing:"cubic-bezier(.24,.85,.27,1)"});
            }
            if (rotationRequest && (ratio > 1) === rotationRequest.landscape) {
              rotationRequest.observed = true;
              if (rotationRequest.sent) finishRotation("已旋转");
            }
            $("shell").style.setProperty("--screen-ratio", ratio);
            $("shell").classList.toggle("horizontal", ratio < .9);
            if (contact) endTouch();
            if (!foldRequest && !$("duo").hidden) showPosture(Math.min(ratio, 1/ratio) < .62 ? "closed" :
              confirmedPose === "half-open" ? "half-open" : "open");
            screen.classList.toggle("handset", ratio < .58 && !selected.startsWith("android:"));
            screen.classList.toggle("square-corners", selected.startsWith("android:") || (ratio >= .58 && !/Duo/i.test(availableDevices.find(d => d.udid === selected)?.name)));
          }
          context.drawImage(image, 0, 0);
          currentFrame = next.id;
          if (!displayed || awaitingFrame) {
            clearTimeout(timeout);
            displayed = true;
            awaitingFrame = false;
            $("shell").hidden = screen.hidden = false;
            $("placeholder").hidden = true;
            controls();
          }
        }
        image.close();
      }
    } catch (e) {
      if (current()) fail(e);
    } finally { if (painting === source) painting = null; }
  }
  const request = frameRequest = new AbortController();
  const timeout = setTimeout(() => { if (!displayed) request.abort(); }, 5000);
  try {
    const response = await api(path + "&live=1", "GET", undefined, "stream", session, request.signal);
    const prefix = response.headers.get("X-Preview-Id");
    if (response.body?.getReader && response.headers.get("Content-Type")?.startsWith("application/x-deviceloom-jpeg")) {
      live = true;
      let index = 0;
      await readFrames(response.body.getReader(), blob => draw(blob, prefix && prefix + "." + (++index)));
    } else await draw(await response.blob(), prefix);
  } catch (error) {
    if (!active()) return;
    if (error.name !== "AbortError" && error.name !== "TypeError") { fail(error); return; }
  } finally { clearTimeout(timeout); }
  // A video helper can exit on an Android display switch. Try the native
  // stream again before falling back to repeated, high-latency screenshots.
  if (!active()) return;
  const stalled = request.signal.aborted;
  if (live) {
    request.abort();
    waitForFrame();
  }
  // A stalled stream has already spent its first-frame budget. Skip the
  // two retries reserved for fast disconnects (e.g. a panel switch).
  if (live && !stalled && retries < 2) {
    await new Promise(resolve => setTimeout(resolve, retries ? 450 : 120));
    if (active()) frames(++generation, retries + 1);
    return;
  }
  if (awaitingFrame && screen.hidden) $("placeholder").textContent = uiText("正在尝试备用画面…");
  const fallback = frameRequest = new AbortController();
  try {
    while (active()) {
      const timer = setTimeout(() => fallback.abort(), 6000);
      try {
        const response = await api(path, "GET", undefined, "stream", session, fallback.signal);
        if (!active()) break;
        await draw(await response.blob(), response.headers.get("X-Preview-Id"));
      } finally { clearTimeout(timer); }
      await new Promise(resolve => setTimeout(resolve, sessionHost === "local" ? 65 : 180));
    }
  } catch (error) { if (active()) fail(error); }
}
async function changeControl() {
  if (!selected || changingControl || paused || guest === "view") return;
  endTouch();
  const device = selected, take = !controlled;
  const delayed = take && setTimeout(() => {
    if (device === selected && !paused) controlStatus(uiText("正在重新连接触控服务，请稍候…"));
  }, 3600);
  changingControl = true;
  controlStatus();
  controls();
  try {
    if (!session) await ensureSession(sessionHost);
    if (take) startWatching();
    await api("call", "POST", {tool:take ? "claim_device" : "release_device", arguments:{device}, live:true});
    if (selected !== device || paused) return;
    controlled = take;
    occupied = transferable = false;
    if (!take) finishRotation();
    controlStatus(uiText(take ? "已接管" : "已释放设备。"));
  } catch (error) {
    if (error.message.includes("another session")) {
      occupied = true;
      transferable = false;
      controlStatus(uiText("其他任务正在控制这台设备。你可以先观看，待设备释放后再接管。"), true);
    } else controlStatus(uiText(error.message.replace(/^Error executing tool [^:]+: /,"")), true);
  } finally {
    clearTimeout(delayed);
    changingControl = false;
    controls();
    const tap = pendingTap;
    pendingTap = null;
    if (tap && inputReady() && device === selected) {
      if (Date.now() - tap.time < 1200 && generation === tap.version &&
          tap.width === $("screen").width && tap.height === $("screen").height) await sendTap(tap);
      else controlStatus(uiText("接管已完成，请重新点击。"));
    }
  }
}
async function tab(live) {
  hideCloud();hideAgent();
  $("flows").hidden=true;$("flowsTab").setAttribute("aria-pressed","false");
  if(!live){controlStatus();stopWatching();if(session){await api("sessions","DELETE");session="";}selected="";controlled=false;}
  $("runs").hidden=live;$("devices").hidden=!live;
  $("runsTab").setAttribute("aria-pressed",String(!live));$("devicesTab").setAttribute("aria-pressed",String(live));
  if (live) {
    await devices();
    if (!$("devices").hidden && selected && !watching) startWatching();
  } else await loadRuns();
}
$("device").onchange = action(selectDevice);
$("host").onchange = action(devices);
$("watch").onclick = action(async () => {
  if (!watching) return startWatching();
  stopWatching();
  if (controlled) await changeControl();
});
$("fitScreen").onclick = () => {
  expanded = !expanded;
  $("shell").classList.toggle("expanded", expanded);
  if (annotation?.point) layoutEditor();
  $("fitScreen").setAttribute("aria-pressed", String(expanded));
  $("fitScreen").title = uiText(expanded ? "还原画面" : "放大画面");
  $("fitScreen").setAttribute("aria-label", $("fitScreen").title);
};
$("claim").onclick = action(changeControl);
for (const [id, button] of [["deviceHome","home"],["deviceBack","back"],["deviceRecents","recents"]]) {
  $(id).onclick = action(async () => {
    if (!inputReady() || !sessionTools.has("press_button") || $(id).hidden) return;
    endTouch();
    await tool("press_button", {device:selected, button});
  });
}
function finishRotation(message) {
  if (!rotationRequest) return;
  clearTimeout(rotationRequest.timer);
  rotationRequest = null;
  stageMessage(message ? uiText(message) : "", "", 1550);
  controls();
}
$("deviceRotate").onclick = action(async () => {
  if (!inputReady() || !sessionTools.has("rotate_display") || $("deviceRotate").hidden) return;
  endTouch();
  const request = rotationRequest = {landscape:surface.width <= surface.height};
  controls();
  stageMessage(uiText("正在旋转…"), "working");
  try {
    await tool("rotate_display", {device:selected, orientation:request.landscape ? "landscape-left" : "portrait"});
    if (request !== rotationRequest) return;
    request.sent = true;
    if (request.observed) finishRotation("已旋转");
    else request.timer = setTimeout(() => {
      if (rotationRequest === request) finishRotation("画面方向未改变，当前应用可能锁定了方向。");
    }, 2400);
  } catch (error) {
    if (rotationRequest === request) { finishRotation(); controlStatus(error.message, true); }
  }
});
$("tree").onclick = action(async () => {
  const device = selected;
  const outline = await tool("read_ui", {device});
  if (selected !== device || !controlled || $("devices").hidden) return;
  $("outline").textContent = outline;
  $("treeDialog").showModal();
  $("outline").scrollTop = 0;
});
// Coalesce motion, never the contact boundaries. The helper already owns the
// device, so a drag does not launch a new process or measure the display per move.
let contact = null, releasing = null, suppressClick = false;
const surface = $("screen");
const bound = value => Math.min(.999, Math.max(.001, value));
function inputReady() {
  return controlled && watching && !awaitingFrame && !changingControl && !paused && !foldRequest && !rotationRequest && !annotation && !surface.hidden;
}
function touchPoint(event, rect) {
  return {x:bound((event.clientX-rect.left)/rect.width), y:bound((event.clientY-rect.top)/rect.height)};
}
function indicateTouch(c) {
  const mark = $("tapMark");
  mark.hidden = false;
  mark.classList.toggle("touching", true);
  mark.style.left = c.rect.left + c.point.x * c.rect.width + "px";
  mark.style.top = c.rect.top + c.point.y * c.rect.height + "px";
}
function forgetContact(c) {
  clearTimeout(c.timer);
  clearTimeout(c.hold);
  if (c === releasing) {
    releasing = null;
    if (contact?.dragging) {
      if (Date.now() - contact.started > 350 || c.end !== "up") forgetContact(contact);
      else drainTouch(contact);
    }
    return;
  }
  if (contact !== c) return;
  contact = null;
  $("tapMark").classList.toggle("touching", false);
  if (c.id !== undefined && surface.hasPointerCapture?.(c.id)) surface.releasePointerCapture(c.id);
}
async function drainTouch(c) {
  if (c.sending || (releasing && releasing !== c)) return;
  c.sending = true;
  clearTimeout(c.hold);
  try {
    while (c === contact || c === releasing) {
      if (!inputReady() || c.device !== selected || c.session !== session || c.version !== generation) c.end = "cancel";
      if (c.end === "cancel" && !c.down) { forgetContact(c); return; }
      const phase = !c.down ? "down" : c.end === "cancel" ? "cancel" : c.moved ? "move" : c.end;
      if (!phase) break;
      const point = phase === "down" ? c.start : c.point;
      if (phase === "move") c.moved = false;
      if (phase === "down") c.down = true;
      await api("call", "POST", {tool:"touch_fraction",arguments:{device:c.device,phase,...point}},false,c.session);
      if (phase === "up" || phase === "cancel") { forgetContact(c); return; }
    }
    if (c === contact) c.hold = setTimeout(() => {
      if (c === contact) { c.moved = true; drainTouch(c); }
    }, 480);
  } catch (error) {
    c.end = "cancel";
    if ((contact === c || releasing === c) && inputReady()) controlStatus(uiText(error.message.replace(/^Error executing tool [^:]+: /,"")), true);
    forgetContact(c);
  } finally { c.sending = false; }
}
function endTouch(cancel = true) {
  const c = contact;
  if (!c) return;
  clearTimeout(c.timer);
  if (!c.dragging) { forgetContact(c); return; }
  c.end = cancel ? "cancel" : "up";
  if (c.id !== undefined) suppressClick = true;
  drainTouch(c);
}
function moveContact(c, point) {
  if (contact !== c || c.end) return;
  c.dragging = true;
  if (c.id !== undefined) suppressClick = true;
  c.point = point;
  c.moved = true;
  indicateTouch(c);
  drainTouch(c);
}
function createContact(event) {
  const rect = surface.getBoundingClientRect();
  const start = touchPoint(event, rect);
  return contact = {rect,start,point:start,session,device:selected,version:generation,id:event.pointerId,started:Date.now()};
}
// A new pointer can arrive before the last "up" has been acknowledged. Keep
// one successor and its latest position. Never replay a backlog after a stall.
function makeRoomForContact() {
  if (!contact) return true;
  if (releasing || contact.end !== "up") return false;
  releasing = contact;
  contact = null;
  return true;
}
surface.onpointerdown = event => {
  if (event.button !== 0 || event.isPrimary === false) return;
  suppressClick = false;
  if (!inputReady()) return;
  if (contact && contact.id === undefined && !contact.end) endTouch(false);
  if (!makeRoomForContact()) { suppressClick = true; return; }
  const c = createContact(event);
  surface.setPointerCapture?.(c.id);
  // Begin at pointer-down on hosts with the live simulator channel. The browser's
  // synthetic click is swallowed, so presses, long presses and drags share one path.
  const current = availableDevices.find(d => d.udid === selected);
  if (sessionHost === "local" && sessionTools.has("touch_fraction") &&
      ["emulator","simulator"].includes(current?.kind)) {
    c.dragging = true;
    suppressClick = true;
    indicateTouch(c);
    drainTouch(c);
  } else {
    c.timer = setTimeout(() => moveContact(c, c.start), 210);
  }
};
surface.onpointermove = event => {
  const c = contact;
  if (!c || c.id !== event.pointerId || c.end) return;
  const point = touchPoint(event, c.rect);
  if (c.point.x === point.x && c.point.y === point.y) return;
  if (!c.dragging && Math.hypot((point.x-c.start.x)*c.rect.width, (point.y-c.start.y)*c.rect.height) < 4) return;
  clearTimeout(c.timer);
  moveContact(c, point);
};
surface.onpointerup = event => {
  if (contact?.id !== event.pointerId || !contact) return;
  surface.onpointermove(event);
  endTouch(false);
};
surface.onpointercancel = surface.onlostpointercapture = event => {
  if (contact?.id === event.pointerId && !contact?.end) endTouch();
};
surface.oncontextmenu = event => { if (inputReady()) event.preventDefault(); };
surface.onwheel = event => {
  if (!inputReady() || event.ctrlKey || event.altKey || (contact && !contact.end && contact.id !== undefined)) return;
  event.preventDefault();
  if ((!event.deltaX && !event.deltaY) || (contact?.end && !makeRoomForContact())) return;
  const c = contact || createContact(event);
  const scale = event.deltaMode === 1 ? 18 : event.deltaMode === 2 ? c.rect.height*.65 : 1;
  const dx = event.shiftKey && !event.deltaX ? event.deltaY : event.deltaX;
  const dy = event.shiftKey && !event.deltaX ? 0 : event.deltaY;
  // Leave room to scroll near a screen edge without changing the target column.
  if (!c.down) {
    if (Math.abs(dy) >= Math.abs(dx)) c.start.y = Math.max(.12, Math.min(.88, c.start.y));
    else c.start.x = Math.max(.12, Math.min(.88, c.start.x));
  }
  const point = {x:bound(c.point.x-dx*scale/c.rect.width),y:bound(c.point.y-dy*scale/c.rect.height)};
  if (c.point.x === point.x && c.point.y === point.y) { endTouch(false); return; }
  moveContact(c, point);
  clearTimeout(c.timer);
  c.timer = setTimeout(() => { if (contact === c) endTouch(false); }, 86);
};
window.addEventListener("blur", () => endTouch());

async function sendTap({device,x,y}) {
  try { await tool("tap_fraction", {device,x,y}); }
  catch (error) { if (device === selected && controlled) controlStatus(error.message, true); }
}
$("screen").onclick = action(async event => {
  if (suppressClick) { suppressClick = false; return; }
  if (awaitingFrame || paused || foldRequest || rotationRequest || (changingControl && controlled)) return;
  if (annotation) { placeIssue(event); return; }
  if (guest === "view") return;
  if (!controlled && !changingControl) { controlStatus(uiText("先点「接管」领取这台设备，再点击画面。"), true); return; }
  const r = event.currentTarget.getBoundingClientRect();
  const x = (event.clientX-r.left)/r.width, y = (event.clientY-r.top)/r.height;
  const mark = $("tapMark");
  mark.hidden = false;
  mark.style.left = event.clientX + "px";
  mark.style.top = event.clientY + "px";
  mark.animate?.([{opacity:1,transform:"scale(.5)"},{opacity:0,transform:"scale(1.8)"}],{duration:280});
  if (changingControl) {
    // Only buffer the first intent during an explicit takeover. Never replay a burst.
    pendingTap ??= {device:selected, x, y, time:Date.now(), version:generation,
                    width:$("screen").width, height:$("screen").height};
    previewProgress();
    return;
  }
  await sendTap({device:selected,x,y});
});
window.addEventListener("pagehide", () => {
  stopWatching();
  if(session)fetch("/api/sessions?leaving=1",{method:"DELETE",keepalive:true,headers:{Authorization:"Bearer "+token,"X-SimGrid-Session":session}}).catch(()=>{});
});
let proposed = "";
async function openEditor(){
  hideCloud();hideAgent();
  stopWatching();
  if(controlled){await tool("release_device",{device:selected});controlled=false;controls();}
  $("flows").hidden=false;$("devices").hidden=true;$("runs").hidden=true;
  for(const [id,pressed] of [["flowsTab",true],["runsTab",false],["devicesTab",false]])$(id).setAttribute("aria-pressed",String(pressed));
  await ensureSession();
  const [names,targets,runs]=await Promise.all([api("workflows"),tool("list_devices"),api("runs")]);
  $("library").replaceChildren(new Option(uiText("打开已保存的测试"),""),...names.map(n=>new Option(n,n)));
  $("target").replaceChildren(...targets.map(t=>new Option(t.name+" · "+t.udid,t.udid)));
  $("failed").replaceChildren(new Option(uiText("新测试"),""),...runs.filter(r=>r.status==="failed").map(r=>new Option(r.name+" · "+date(r),r.id)));
}
$("flowsTab").onclick=action(openEditor);
$("library").onchange=action(async()=>{const name=$("library").value;if(!name)return;$("flowName").value=name;$("source").value=(await api("workflows/"+encodeURIComponent(name))).source;$("steps").replaceChildren();});
async function saveFlow(){await api("workflows","POST",{name:$("flowName").value,source:$("source").value});}
$("saveFlow").onclick=action(async()=>{await saveFlow();await openEditor();$("library").value=$("flowName").value;});
function editSteps(){
  const lines=$("source").value.split("\n");$("steps").replaceChildren();
  lines.forEach((line,i)=>{const row=node("li",""),field=node("input","");field.value=line;field.setAttribute("aria-label",uiText("步骤 ")+(i+1));
    field.oninput=()=>{lines[i]=field.value;$("source").value=lines.join("\n");};row.append(field);
    for(const [label,offset] of [[uiText("上移"),-1],[uiText("下移"),1]]){const b=node("button",label),j=i+offset;b.disabled=j<0||j>=lines.length;b.onclick=()=>{[lines[i],lines[j]]=[lines[j],lines[i]];$("source").value=lines.join("\n");editSteps();};row.append(b);}
    $("steps").append(row);});
}
$("source").oninput=()=>$("steps").replaceChildren();
$("asSteps").onclick=editSteps;
$("execute").onclick=action(async()=>{const device=$("target").value;if(!device)throw Error(uiText("请选择设备"));await saveFlow();
  const button=$("execute");button.disabled=true;button.textContent=uiText("正在运行…");
  try{await tool("claim_device",{device});try{const result=await api("execute","POST",{name:$("flowName").value,device,planner:$("usePlanner").value||null});
    $("diff").textContent=(labels[result.status]||result.status)+" · "+result.directory;}finally{await tool("release_device",{device});}}
  finally{button.disabled=false;button.textContent=uiText("领取设备并运行");}});
$("draft").onclick=action(async()=>{const button=$("draft");button.disabled=true;$("adopt").disabled=true;
  try{const r=await api("draft","POST",{provider:$("draftProvider").value,instruction:$("instruction").value,source:$("source").value,failed_run:$("failed").value});
    proposed=r.source;$("diff").textContent=r.diff||r.source;$("adopt").disabled=false;}finally{button.disabled=false;}});
$("adopt").onclick=()=>{$("source").value=proposed;$("steps").replaceChildren();$("adopt").disabled=true;};
function stageMessage(text, kind = "", hold = 0) {
  clearTimeout(stageTimer);
  const message = $("stageMessage");
  message.textContent = text;
  message.className = kind;
  message.hidden = !text;
  if (hold) stageTimer = setTimeout(() => { message.hidden = true; }, hold);
}
function showPosture(pose) {
  confirmedPose = pose;
  for (const button of $("duo").querySelectorAll("button"))
    button.setAttribute("aria-pressed", String(button.dataset.pose === pose));
  $("shell").classList.toggle("half", pose === "half-open");
}
function finishFold() {
  foldRequest = null;
  $("duo").setAttribute("aria-busy", "false");
  $("shell").classList.toggle("moving", false);
  for (const button of $("duo").querySelectorAll("button")) button.classList.toggle("pending", false);
  if (!annotation && $("stageMessage").className === "working") stageMessage("");
}
function pendingPose(button) {
  for (const item of $("duo").querySelectorAll("button")) item.classList.toggle("pending", item === button);
  $("duo").setAttribute("aria-busy", "true");
  $("shell").classList.toggle("moving", true);
  const labels = {"closed":"正在合上…","half-open":"正在半开…","open":"正在展开…"};
  stageMessage(uiText(labels[button.dataset.pose]), "working");
}
async function requestPose(button) {
  if (!controlled || paused || changingControl || annotation || rotationRequest) return;
  if (foldRequest) {
    // Fold commands change real hardware state. Finish the issued command, then
    // apply only the most recent intent from a burst of clicks.
    foldRequest.next = button;
    pendingPose(button);
    return;
  }
  endTouch();
  const request = foldRequest = {next:button};
  const device = selected;
  controls();
  try {
    while (request.next) {
      const item = request.next;
      request.next = null;
      pendingPose(item);
      const result = await tool("set_fold_posture", {device,pose:item.dataset.pose});
      if (foldRequest !== request || device !== selected || !controlled || paused) return;
      if (result.pose !== item.dataset.pose) throw Error(uiText("设备未确认姿态，请重试。"));
      showPosture(result.pose);
      if (request.next && request.next !== item) continue;
      const angle = Number.isFinite(result.angleDegrees) ? " · " + Math.round(result.angleDegrees) + "°" : "";
      stageMessage(item.title + angle, "", 1300);
      controlStatus(uiText("已接管") + " · " + item.title + angle);
      break;
    }
  } catch (error) {
    if (foldRequest !== request) return;
    stageMessage(uiText("切换失败"), "failed", 1900);
    controlStatus(error.message, true);
  } finally {
    if (foldRequest === request) { finishFold(); controls(); }
  }
}
for (const button of $("duo").querySelectorAll("button")) button.onclick = () => requestPose(button);

function clearAnnotation() {
  annotation = null;
  $("issueEditor").hidden = $("issuePin").hidden = $("issueError").hidden = true;
  $("issueNote").value = "";
  $("annotate").setAttribute("aria-pressed", "false");
  $("shell").classList.toggle("marking", false);
  $("issueNote").disabled = $("issueCancel").disabled = false;
  $("refresh").disabled = false;
}
function resumeAfterMark() {
  clearAnnotation();
  stageMessage("");
  if (watching && !paused) {
    waitForFrame();
    frames(++generation);
  } else controls();
}
$("annotate").onclick = () => {
  if (annotation && !annotation.saving) return resumeAfterMark();
  if (!watching || paused || !currentFrame || changingControl || foldRequest || annotation) return;
  // Pin the bitmap the user actually saw. Do not forward any click to the device.
  endTouch();
  annotation = {device:selected, frame:currentFrame};
  generation++;
  frameRequest?.abort();
  pendingTap = null;
  $("annotate").setAttribute("aria-pressed", "true");
  $("shell").classList.toggle("marking", true);
  stageMessage(uiText("画面已定格，点击要标注的位置"), "editing");
  controls();
};
function layoutEditor() {
  if (!annotation?.point) return;
  const {x,y} = annotation.point, stage = $("stage").getBoundingClientRect();
  const screen = $("screen").getBoundingClientRect(), form = $("issueEditor");
  const px = screen.left + x * screen.width - stage.left, py = screen.top + y * screen.height - stage.top;
  const top = py + form.offsetHeight + 26 < stage.height ? py + 18 : py - form.offsetHeight - 18;
  form.style.left = Math.max(8, Math.min(px - form.offsetWidth / 2, stage.width - form.offsetWidth - 8)) + "px";
  form.style.top = Math.max(8, Math.min(top, stage.height - form.offsetHeight - 8)) + "px";
}
function placeIssue(event) {
  if (annotation.saving) return;
  const box = event.currentTarget.getBoundingClientRect();
  const x = (event.clientX-box.left)/box.width, y = (event.clientY-box.top)/box.height;
  annotation.point = {x,y};
  const pin = $("issuePin");
  pin.style.left = x*100 + "%";
  pin.style.top = y*100 + "%";
  stageMessage("");
  pin.hidden = $("issueEditor").hidden = false;
  $("issueNote").oninput();
  layoutEditor();
  $("issueNote").focus({preventScroll:true});
}
window.addEventListener("resize", layoutEditor);
$("issueNote").oninput = () => {
  const text = $("issueNote").value;
  $("issueSave").disabled = !text.trim() || text.length > 120 || !!annotation?.saving;
  $("issueCount").textContent = text.length + " / 120";
};
$("issueCancel").onclick = resumeAfterMark;
document.addEventListener("keydown", event => {
  if (!annotation || annotation.saving || event.isComposing) return;
  if (event.key === "Escape") { event.preventDefault(); resumeAfterMark(); }
  if (event.key === "Enter" && (event.metaKey || event.ctrlKey) && !$("issueSave").disabled && annotation.point) {
    event.preventDefault();
    $("issueEditor").requestSubmit();
  }
});
$("issueEditor").onsubmit = async event => {
  event.preventDefault();
  const draft = annotation;
  const note = $("issueNote").value.trim();
  if (!draft?.point || draft.saving || !note || paused) return;
  draft.saving = true;
  $("issueError").hidden = true;
  $("issueNote").disabled = $("issueSave").disabled = $("issueCancel").disabled = true;
  $("issueSave").textContent = uiText("提交中…");
  controls();
  try {
    const result = await api("annotations", "POST", {device:draft.device, frame:draft.frame, note, ...draft.point});
    if (annotation !== draft) return;
    resumeAfterMark();
    const number = result?.issue_number ? `#${result.issue_number} · ` : "";
    stageMessage(number + uiText("已同步到 DeviceLoomAI 问题清单"), "", 4000);
  } catch (error) {
    if (annotation !== draft) return;
    draft.saving = false;
    $("issueNote").disabled = $("issueSave").disabled = $("issueCancel").disabled = false;
    $("issueError").textContent = error.message;
    $("issueError").hidden = false;
    layoutEditor();
    controls();
  } finally { $("issueSave").textContent = uiText("提交标注"); }
};
let cloudSession = "", cloudHandle = "", cloudImage = "", cloudRows = [];
function hideCloud() { $("cloud").hidden = true; $("cloudTab").setAttribute("aria-pressed","false"); }
async function cloudTool(name, args = {}) {
  if (!cloudSession) cloudSession = (await api("sessions","POST",{host:"local"})).session;
  return api("call","POST",{tool:name,arguments:args},false,cloudSession);
}
$("cloudTab").onclick = action(async () => {
  hideAgent();stopWatching();
  if (controlled) { await tool("release_device",{device:selected}); controlled = false; controls(); }
  for (const id of ["runs","devices","flows"]) $(id).hidden = true;
  for (const id of ["runsTab","devicesTab","flowsTab"]) $(id).setAttribute("aria-pressed","false");
  $("cloud").hidden = false; $("cloudTab").setAttribute("aria-pressed","true");
  await renderCloudScreen();
});
function cloudFields() {
  const aws = $("cloudProvider").value === "aws";
  $("cloudProjectLabel").hidden = $("cloudAppLabel").hidden = !aws;
  cloudRows = []; $("cloudCatalog").hidden = true;
}
$("cloudProvider").onchange = cloudFields;
$("cloudList").onclick = action(async () => {
  cloudRows = await cloudTool("cloud_device_catalog",{provider:$("cloudProvider").value});
  $("cloudCatalog").replaceChildren(new Option(uiText("选择设备"),""), ...cloudRows.map((row,i) =>
    new Option([row.device || row.name || row.id, row.os_version || row.osVersion || row.os].filter(Boolean).join(" · "),i)));
  $("cloudCatalog").hidden = false;
});
$("cloudCatalog").onchange = action(() => {
  const row = cloudRows[$("cloudCatalog").value];
  if (!row || $("cloudProvider").value === "aws") return;
  const capabilities = JSON.parse($("cloudCaps").value);
  capabilities.platformName = row.os || row.platform || row.platformName || capabilities.platformName;
  if ($("cloudProvider").value === "sauce") capabilities["appium:deviceName"] = row.id || row.name;
  else capabilities["appium:deviceName"] = row.device;
  const version = row.os_version || row.osVersion;
  if (version) capabilities["appium:platformVersion"] = version;
  $("cloudCaps").value = JSON.stringify(capabilities,null,2);
});
function cloudControls(busy = false) {
  $("cloudStart").disabled = busy || Boolean(cloudHandle);
  $("cloudStop").disabled = $("cloudTree").disabled = busy || !cloudHandle;
  $("cloudProvider").disabled = busy || Boolean(cloudHandle);
}
$("cloudForm").onsubmit = action(async event => {
  event.preventDefault();
  if (cloudHandle || !confirm(uiText("服务商可能对此云设备会话收费。启动会话？"))) return;
  const capabilities = JSON.parse($("cloudCaps").value);
  const provider = $("cloudProvider").value;
  let args = {provider, capabilities}, method = "cloud_device_start";
  if (provider === "aws") {
    const device_arn = cloudRows[$("cloudCatalog").value]?.arn, project_arn = $("cloudProject").value.trim();
    if (!device_arn || !project_arn) throw Error(uiText("请选择 AWS 设备并输入项目 ARN"));
    args = {device_arn, project_arn, capabilities, app_arn:$("cloudApp").value.trim()}; method = "aws_device_start";
  }
  cloudControls(true); $("cloudStatus").textContent = uiText("正在启动云设备…");
  try {
    const result = await cloudTool(method, args);
    cloudHandle = result.handle; $("cloudStatus").textContent = uiText("会话已启动");
    if (result.interactive_url) {
      const url = new URL(result.interactive_url);
      if (url.protocol === "https:") {
        const link = node("a",uiText("打开服务商控制台")); link.href = url.href; link.target = "_blank"; link.rel = "noopener noreferrer";
        $("cloudStatus").append(" · ",link);
      }
    }
    await renderCloudScreen();
  } catch (error) {
    if (!cloudHandle) $("cloudStatus").textContent = uiText("启动失败");
    throw error;
  } finally { cloudControls(); }
});
async function renderCloudScreen() {
  if (!cloudHandle || $("cloud").hidden) return;
  const handle = cloudHandle;
  const contents = await cloudTool("cloud_device_screenshot",{handle});
  if (handle !== cloudHandle) return;
  const png = contents.find(item => item.type === "image");
  if (!png) throw Error(uiText("云设备没有返回截图"));
  const bytes = Uint8Array.from(atob(png.data), c => c.charCodeAt(0));
  if (cloudImage) URL.revokeObjectURL(cloudImage);
  cloudImage = URL.createObjectURL(new Blob([bytes],{type:"image/png"}));
  $("cloudScreen").src = cloudImage; $("cloudScreen").hidden = false; $("cloudPlaceholder").hidden = true;
}
$("cloudStop").onclick = action(async () => {
  cloudControls(true);
  try {
    await cloudTool("cloud_device_stop",{handle:cloudHandle}); cloudHandle = "";
    $("cloudStatus").textContent = uiText("会话已结束"); $("cloudOutline").textContent = "";
    $("cloudScreen").removeAttribute("src"); $("cloudScreen").hidden = true; $("cloudPlaceholder").hidden = false;
    if (cloudImage) URL.revokeObjectURL(cloudImage); cloudImage = "";
  } finally {cloudControls();}
});
$("cloudTree").onclick = action(async () => { $("cloudOutline").textContent = await cloudTool("cloud_device_ui",{handle:cloudHandle}); });
$("cloudScreen").onclick = action(async event => {
  const r = event.target.getBoundingClientRect();
  await cloudTool("cloud_device_tap",{handle:cloudHandle,x:(event.clientX-r.left)/r.width,y:(event.clientY-r.top)/r.height});
  await renderCloudScreen();
});
window.addEventListener("pagehide", () => {
  if (cloudSession) fetch("/api/sessions",{method:"DELETE",keepalive:true,headers:{Authorization:"Bearer "+token,"X-SimGrid-Session":cloudSession}}).catch(()=>{});
});
let cloudPolling = false;
setInterval(async () => {
  if (document.hidden || $("cloud").hidden || !cloudHandle || cloudPolling) return;
  cloudPolling = true;
  try { await renderCloudScreen(); } catch (error) { notice(error.message); } finally { cloudPolling = false; }
}, 1400);

function clearWeb() {
  $("webActions").hidden = true;
  $("webContext").replaceChildren();
  $("webWindow").replaceChildren();
}
function webPort() {
  const port = Number($("webPort").value);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw Error(uiText("Appium 端口无效"));
  return port;
}
async function webWindows(device) {
  const context = $("webContext").value;
  $("webWindow").replaceChildren(new Option(uiText("当前标签页"),""));
  if (!context) return;
  const windows = await tool("browser_windows",{device,context});
  if (selected === device) windows.forEach((w,i) => $("webWindow").append(new Option(uiText("标签页 ")+(i+1),w)));
}
$("browserReady").onclick = action(async () => {
  const result = await tool("ios_device_readiness",{appium_port:webPort()});
  $("webResult").textContent = JSON.stringify(result,null,2);
});
$("webAttach").onclick = action(async () => {
  if (!controlled) throw Error(uiText("先接管设备"));
  const device = selected, button = $("webAttach");
  button.disabled = true;
  clearWeb();
  $("webResult").textContent = uiText("正在连接本机 Appium…");
  try {
    const contexts = (await tool("connect_browser",{device,appium_port:webPort()})).filter(c => c !== "NATIVE_APP");
    if (selected !== device || !controlled) return;
    $("webContext").replaceChildren(...contexts.map(c => new Option(c,c)));
    if (contexts.length) {
      $("webResult").textContent = uiText("已连接");
      $("webActions").hidden = false;
      await webWindows(device);
    } else $("webResult").textContent = uiText("浏览器没有暴露网页上下文。请打开待测页面和 Web 检查器，再连接。");
  } catch (error) {
    $("webResult").textContent = error.message;
  } finally { button.disabled = !controlled; }
});
$("webContext").onchange = action(() => webWindows(selected));
for (const [id, name, field, key] of [
  ["webNavigate","browser_navigate","webURL","url"], ["webFind","browser_find","webCSS","css"],
  ["webTap","browser_tap","webCSS","css"], ["webSource","browser_source",null,null],
]) $(id).onclick = action(async () => {
  const device = selected, context = $("webContext").value, window = $("webWindow").value || null;
  if (!controlled || !context) throw Error(uiText("请先连接浏览器"));
  const args = {device,context,window};
  if (field) args[key] = $(field).value;
  const result = await tool(name,args);
  if (selected === device) $("webResult").textContent = typeof result === "string" ? result : JSON.stringify(result,null,2);
});

function hideAgent(){ $("agent").hidden = true; $("agentTab").setAttribute("aria-pressed","false"); }
let agentRun = sessionStorage.getItem("simgrid-agent-run") || "", agentTimer = 0;
async function loadAgent(){
  await ensureSession();
  const [devices, editors] = await Promise.all([tool("list_devices"),api("editor/setup")]);
  const checked = new Set([...$("agentDevices").querySelectorAll(":checked")].map(input => input.value));
  $("agentDevices").replaceChildren(...devices.map(d => {
    const label=node("label",""), item=node("input","");
    item.type="checkbox";item.value=d.udid;item.checked=checked.has(d.udid);
    label.append(item,d.name);return label;
  }));
  const names = {codex:"Codex",claude:"Claude Code",cursor:"Cursor",vscode:"VS Code"};
  $("editorTarget").replaceChildren(...editors.map(e => new Option(names[e.id]+(e.detected?uiText("（已检测）"):""),e.id)));
  if (agentRun) await agentProgress(agentRun);
}
$("agentTab").onclick=action(async()=>{
  hideCloud();stopWatching();
  if(controlled){await tool("release_device",{device:selected});controlled=false;controls();}
  for(const id of ["runs","devices","flows"])$(id).hidden=true;
  for(const id of ["runsTab","devicesTab","flowsTab"])$(id).setAttribute("aria-pressed","false");
  $("agent").hidden=false;$("agentTab").setAttribute("aria-pressed","true");
  await loadAgent();
});
function agentButtons(running){$("agentStart").disabled=running;$("agentStop").disabled=!running;}
async function agentProgress(id){
  clearTimeout(agentTimer);
  if(agentRun!==id)return;
  try{
    const record = await api("runs/"+encodeURIComponent(id));
    $("agentStatus").textContent=labels[record.status]||record.status;
    $("agentAnswer").textContent=record.summary||record.error||"";
    $("agentSteps").replaceChildren(...(record.steps||[]).map(step=>
      node("li", step.name+" · "+(labels[step.status]||step.status),step.status)));
    if(record.status==="running"){agentButtons(true);agentTimer=setTimeout(()=>agentProgress(id),1200);}
    else agentButtons(false);
  }catch(error){notice(error.message);agentButtons(false);}
}
$("agentForm").onsubmit=action(async e=>{
  e.preventDefault(); agentButtons(true);
  try{
    const devices=[...$("agentDevices").querySelectorAll(":checked")].map(item=>item.value);
    const data=await api("device-agent","POST",{devices,task:$("agentTask").value,provider:$("agentProvider").value,
      project:$("agentProject").value,scheme:$("agentScheme").value,package:$("agentPackage").value});
    agentRun=data.id;sessionStorage.setItem("simgrid-agent-run",agentRun);$("agentSteps").replaceChildren();$("agentAnswer").textContent="";await agentProgress(agentRun);
  }catch(error){agentButtons(false);throw error;}
});
$("agentStop").onclick=action(async()=>{if(agentRun){await api("device-agent/"+encodeURIComponent(agentRun),"DELETE");await agentProgress(agentRun);}});
$("editorForm").onsubmit=action(async e=>{
  e.preventDefault();const name=$("editorTarget").value;
  const result=await api("editor/setup","POST",{project:$("editorProject").value,editor:name});
  $("editorResult").textContent=(result.status==="installed"?uiText("配置已写入"):uiText("项目已有 DeviceLoomAI 配置"))+" · "+result.path;
});
async function team(operation, params={}){
  return api("team/manage","POST",{project:$("store").value, operation, ...params});
}
async function manageTeam(){
  $("teamPanel").hidden=false;$("teamToken").textContent="";
  try{
    const result=await team("status");
    const owner=result.role==="owner";
    const roles={viewer:uiText("只读"),writer:uiText("可上传"),owner:uiText("所有者")};
    $("teamUsage").textContent=roles[result.role]+uiText(" · 已用 ")+(result.used_bytes/1024**2).toFixed(1)+" / "+(result.quota_bytes/1024**2).toFixed(1)+" MiB";
    $("teamQuota").value=Math.ceil(result.quota_bytes/1024**2);
    $("teamOwner").hidden=!owner;$("teamMembers").replaceChildren();
    for(const person of result.members||[]){
      const item=node("li",person.name+" · "+roles[person.role]);
      if(person.role!=="owner"){
        const revoke=node("button",uiText("撤销"));
        revoke.onclick=action(async()=>{if(confirm(uiText("撤销 ")+person.name+uiText(" 的项目访问权限？"))){await team("revoke",{member:person.name});await manageTeam();}});
        item.append(revoke);
      }
      $("teamMembers").append(item);
    }
  }catch(error){$("teamOwner").hidden=true;$("teamMembers").replaceChildren();$("teamUsage").textContent=error.message;}
}
function setupRunHistory() {
  $("runsTab").onclick = action(() => tab(false));
  $("project").onchange = renderRuns;
  action(loadRuns)();
  setInterval(()=>{if(!document.hidden && !$("runs").hidden)loadRuns().catch(e=>notice(e.message));}, 8000);

  $("sharing").ontoggle=action(async()=>{if(!$("sharing").open)return;await ensureSession();const projects=await tool("shared_projects");
    $("store").replaceChildren(...projects.map(p=>new Option(p,p)));$("shared").textContent=projects.length?"":uiText("在 projects.json 配置团队存储后即可共享。");
    $("sharedList").disabled=$("share").disabled=!projects.length;await updateSync();});
  $("share").onclick=action(async()=>{if(!runID)throw Error(uiText("先选择一次已结束的运行"));await ensureSession();const project=$("store").value;
    if(!confirm(uiText("将这次运行的日志、截图和录像上传到 ")+project+"？"))return;
    const r=await tool("share_run",{project,run_id:runID});$("shared").textContent=uiText("已上传 ")+r.bytes+uiText(" 字节");});
  $("sharedList").onclick=action(async()=>{await ensureSession();const project=$("store").value, list=await tool("shared_runs",{project});$("shared").replaceChildren();
    if(!list.length)$("shared").textContent=uiText("还没有共享运行");
    for(const r of list){const b=node("button",uiText("导入 ")+r.uploaded+" · "+Math.ceil(r.bytes/1024)+" KB","file");b.onclick=action(async()=>{
      const added=await tool("import_shared_run",{project,key:r.key});await loadRuns();await detail(added.id);});$("shared").append(b);}});

  async function updateSync() {
    const projects = await api("sync");
    const status = projects[$("store").value];
    if (!status || (!status.push && !status.pull)) { $("syncState").textContent = ""; return; }
    const time = status.updated ? new Date(1000 * status.updated).toLocaleTimeString() : uiText("尚未运行");
    $("syncState").textContent = uiText("自动同步 · ") + time + (status.errors?.length ? " · " + status.errors[0] : "");
  }
  $("store").onchange = action(async () => { await updateSync(); if (!$("teamPanel").hidden) await manageTeam(); });
  $("teamManage").onclick=action(async()=>{if($("teamPanel").hidden)await manageTeam();else{$("teamPanel").hidden=true;$("teamToken").textContent="";}});
  $("saveQuota").onclick=action(async()=>{await team("quota",{quota_bytes:Number($("teamQuota").value)*1024**2});await manageTeam();});
  $("saveMember").onclick=action(async()=>{
    const result=await team("member",{member:$("teamMember").value,role:$("teamRole").value});
    await manageTeam();
    $("teamToken").textContent=result.token ? uiText("成员凭据（仅此处显示）\n")+result.token : uiText("已更新成员权限");
  });
}

setupSharing();
if (guest) {
  $("devices").hidden = false;
  controls();
  $("devicesTab").setAttribute("aria-pressed", "true");
  $("devicesTab").onclick = $("refresh").onclick = action(devices);
  action(devices)();
} else {
  setupRunHistory();
  $("devicesTab").onclick = action(() => tab(true));
  $("refresh").onclick = action(() => !$("agent").hidden ? loadAgent() : !$("cloud").hidden ? renderCloudScreen()
    : !$("flows").hidden ? openEditor() : $("devices").hidden ? loadRuns() : devices());
  if (new URLSearchParams(location.search).get("panel") === "agent") {
    document.querySelector("header nav").hidden = true;
    $("agentTab").click();
  }
}

$("e2eStart").onclick=action(async()=>{
  const device=$("target").value, project=$("e2eProject").value.trim(), bundle_id=$("e2eBundle").value.trim();
  const files=$("e2eFiles").value.split("\n").map(s=>s.trim()).filter(Boolean);
  if(!device||!project||!bundle_id||!files.length)throw Error(uiText("选择设备并填写项目、Bundle ID 和测试文件"));
  const button=$("e2eStart"), status=$("e2eStatus");
  button.disabled=true;status.textContent=uiText("正在运行…");
  try{
    await tool("claim_device",{device});
    try{
      const run=await tool("run_e2e_project",{device,project,bundle_id,files});
      status.textContent=(labels[run.status]||run.status)+" · "+run.directory;
    }finally{await tool("release_device",{device});}
  }catch(error){status.textContent=error.message;throw error;}
  finally{button.disabled=false;}
});
