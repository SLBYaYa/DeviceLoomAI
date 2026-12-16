"use strict";
const $ = id => document.getElementById(id);
const token = location.hash.slice(1) || sessionStorage.getItem("simgrid-token");
if (location.hash) { sessionStorage.setItem("simgrid-token", token); history.replaceState(null, "", location.pathname+location.search); }
let sessionHost = "local";
let availableDevices = [];
let records = [], runID = "", session = "", selected = "", watching = false, controlled = false, generation = 0, imageURL = "";
const labels = {passed:uiText("通过"), failed:uiText("失败"), running:uiText("运行中"), cancelled:uiText("已取消"), unknown:uiText("历史记录")};
function node(tag, text, cls) { const e = document.createElement(tag); e.textContent = text; if (cls) e.className = cls; return e; }
function notice(message = "") { $("notice").textContent = message; $("notice").hidden = !message; }
function action(fn) { return async (...args) => { try { notice(); await fn(...args); } catch(e) { notice(e.message); } }; }
async function api(path, method = "GET", body, binary = false, activeSession = session) {
  const headers = {Authorization: "Bearer " + token, "X-SimGrid-Session": activeSession};
  if (body !== undefined) headers["Content-Type"] = "application/json";
  const res = await fetch("/api/" + path, {method, headers, body: body === undefined ? undefined : JSON.stringify(body)});
  if (!res.ok) {
    if (res.status === 401) throw Error(uiText("请从 DeviceLoomAI 重新打开运行台。"));
    const data = await res.json().catch(() => ({}));
    if (res.status === 409 && data.error?.includes("过期")) {
      if (activeSession === cloudSession) {cloudSession = ""; cloudHandle = ""; cloudControls();}
      else {session = ""; controlled = false;}
    }
    throw Error(uiText(data.error) || ("HTTP " + res.status));
  }
  return res.status === 204 ? null : binary ? res.blob() : res.json();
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

function tool(name, args={}) { return api("call", "POST", {tool:name, arguments:args}); }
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
async function ensureSession(host="local") {
  if(session && sessionHost!==host){await api("sessions","DELETE");session="";controlled=false;selected="";stopWatching();}
  if(!session){session=(await api("sessions","POST",{host})).session;sessionHost=host;}
}
async function devices() {
  const host=$("host").value || "local";
  const available=await api("hosts");
  $("host").replaceChildren(...available.map(h=>new Option(h==="local"?uiText("本机"):h,h)));
  $("host").value=available.includes(host)?host:"local";
  await ensureSession($("host").value);
  const list=await tool("list_devices"); availableDevices=list; $("device").replaceChildren(...list.map(d=>new Option(d.name+" · "+d.udid,d.udid)));
  if(list.some(d=>d.udid===selected)) $("device").value=selected;
  await selectDevice();
}
function stopWatching() {
  watching=false;generation++;$("watch").textContent=uiText("观看");$("screen").hidden=true;$("screen").removeAttribute("src");
  if(imageURL)URL.revokeObjectURL(imageURL);imageURL="";$("placeholder").hidden=false;
}
function controls() {
  $("duo").hidden = !availableDevices.some(d => d.udid === selected && /Duo/i.test(d.name + " " + (d.runtime || "")));
  for (const b of $("duo").querySelectorAll("button")) b.disabled = !controlled;
  $("webAttach").disabled = !controlled;
  if (!controlled) clearWeb();
 $("claim").disabled=!selected;$("tree").disabled=!controlled;$("claim").textContent=controlled?uiText("释放设备"):uiText("接管");$("watch").disabled=!selected; }
async function selectDevice() {
  const next=$("device").value;
  if(selected!==next) { if(controlled)await tool("release_device",{device:selected});stopWatching();selected=next;controlled=false;$("outline").textContent=""; }
  controls();
}
async function frames(version) {
  try{
    while(watching && generation===version){
      const blob=await api("screen?device="+encodeURIComponent(selected),"GET",undefined,true);
      if(generation!==version)return;
      const old=imageURL; imageURL=URL.createObjectURL(blob);$("screen").src=imageURL;$("screen").hidden=false;$("placeholder").hidden=true;if(old)URL.revokeObjectURL(old);
      await new Promise(r=>setTimeout(r,350));
    }
  }catch(e){if(generation===version){stopWatching();notice(e.message);}}
}
async function tab(live) {
  hideCloud();hideAgent();
  $("flows").hidden=true;$("flowsTab").setAttribute("aria-pressed","false");
  if(!live){stopWatching();if(session){await api("sessions","DELETE");session="";}selected="";controlled=false;}
  $("runs").hidden=live;$("devices").hidden=!live;
  $("runsTab").setAttribute("aria-pressed",String(!live));$("devicesTab").setAttribute("aria-pressed",String(live));
  if(live)await devices();else await loadRuns();
}
$("runsTab").onclick=action(()=>tab(false));$("devicesTab").onclick=action(()=>tab(true));$("project").onchange=renderRuns;
$("refresh").onclick=action(()=>!$("agent").hidden?loadAgent():!$("cloud").hidden?renderCloudScreen():!$("flows").hidden?openEditor():$("devices").hidden?loadRuns():devices());$("device").onchange=action(selectDevice);$("host").onchange=action(devices);
$("watch").onclick=()=>{if(watching){stopWatching();return;}watching=true;$("watch").textContent=uiText("停止观看");frames(++generation);};
$("claim").onclick=action(async()=>{await tool(controlled?"release_device":"claim_device",{device:selected});controlled=!controlled;controls();});
$("tree").onclick=action(async()=>{$("outline").textContent=await tool("read_ui",{device:selected});});
$("screen").onclick=action(async e=>{if(!controlled){notice(uiText("先点「接管」领取这台设备，再点击画面。"));return;}const r=e.target.getBoundingClientRect();await tool("tap_fraction",{device:selected,x:(e.clientX-r.left)/r.width,y:(e.clientY-r.top)/r.height});});
window.addEventListener("pagehide",()=>{if(session)fetch("/api/sessions",{method:"DELETE",keepalive:true,headers:{Authorization:"Bearer "+token,"X-SimGrid-Session":session}}).catch(()=>{});});
action(loadRuns)();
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
for (const b of $("duo").querySelectorAll("button")) b.onclick = action(async () => {
  const result = await tool("set_fold_posture", {device:selected,pose:b.dataset.pose});
  $("outline").textContent = result.pose + " · " + Math.round(result.angleDegrees) + "°";
});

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
$("teamManage").onclick=action(async()=>{if($("teamPanel").hidden)await manageTeam();else{$("teamPanel").hidden=true;$("teamToken").textContent="";}});
$("saveQuota").onclick=action(async()=>{await team("quota",{quota_bytes:Number($("teamQuota").value)*1024**2});await manageTeam();});
$("saveMember").onclick=action(async()=>{
  const result=await team("member",{member:$("teamMember").value,role:$("teamRole").value});
  await manageTeam();
  $("teamToken").textContent=result.token ? uiText("成员凭据（仅此处显示）\n")+result.token : uiText("已更新成员权限");
});

if(new URLSearchParams(location.search).get("panel")==="agent"){
  document.querySelector("header nav").hidden=true;
  $("agentTab").click();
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
