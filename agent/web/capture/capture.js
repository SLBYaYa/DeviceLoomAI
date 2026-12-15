'use strict';

const byId = id => document.getElementById(id);
const rpc = (action, fields = {}) => window.webkit.messageHandlers.networkCapture.postMessage({action, ...fields});
const tabs = ['概览', '请求', '响应', '对比'];
let items = [];
let selected;
let activeTab = '概览';
let alternative;
let version;
let snapshot;
let paint = 0;
let routeSignature = '';
let domainsInitialized = false;
let decryptSignature = '';
let preferredDevice = '';
const expanded = new Set();
const details = new Map();
const httpsActions = new Map();

function add(parent, tag, text = '', className = '') {
    const element = document.createElement(tag);
    element.textContent = text;
    if (className) element.className = className;
    parent.append(element);
    return element;
}

function click(parent, text, action) {
    const control = add(parent, 'button', text);
    control.type = 'button';
    control.onclick = action;
    return control;
}

function badge(parent, row) {
    const label = row.status || (row.kind === 'tunnel' ? 'TLS' : '错误');
    const style = row.kind === 'tunnel' ? 'neutral' : failed(row) ? 'failure' : '';
    add(parent, 'span', String(label), 'badge code ' + style);
}

function isRequest(row) { return row.kind === 'http' || row.kind === 'error'; }
function failed(row) { return row.status >= 400 || row.kind === 'error' || row.kind === 'tls_error'; }
function hostMatches(host, patterns) {
    return patterns.some(pattern => pattern === host || (pattern.startsWith('*.') && host.endsWith(pattern.slice(1))));
}

function certificateFailure(row) {
    return row.kind === 'tls_error' && (row.diagnostic === 'client_certificate' || row.statusText === '客户端未接受调试证书');
}

function nextHTTPSRequest(row) {
    return items.find(item => item.device === row.device && item.host === row.host && item.startedAt >= row.startedAt
        && item.kind === 'http' && item.url.startsWith('https://'));
}

function httpsKey(row) { return row.device + '/' + row.host; }
function httpsAction(row) {
    const action = httpsActions.get(httpsKey(row));
    return action?.session === snapshot?.state.session ? action : undefined;
}

function connectionVersion(row) {
    if (!row || isRequest(row)) return '';
    const action = httpsAction(row);
    const result = action?.id ? snapshot?.state.httpsActions?.[action.id] : undefined;
    return JSON.stringify([nextHTTPSRequest(row)?.id, action, result, snapshot?.running, snapshot?.stopping,
        snapshot?.state.devices?.find(device => device.udid === row.device)?.state]);
}

function openHTTPSRequest(row) {
    byId('device').value = row.device;
    preferredDevice = row.device;
    byId('kind').value = 'api';
    byId('errors').setAttribute('aria-pressed', 'false');
    byId('search').value = row.host;
    expanded.add(row.host);
    selected = row.id;
    activeTab = '响应';
    renderList();
}

async function prepareSimulatorHTTPS(row, retry) {
    const key = httpsKey(row);
    const session = snapshot?.state.session;
    httpsActions.set(key, {session, pending: true});
    if (selected === row.id) void renderDetail();
    try {
        const id = await rpc('prepareSimulatorHTTPS', {device: row.device, host: row.host, retry});
        httpsActions.set(key, {session, id});
        if (httpsActions.size > 32) httpsActions.delete(httpsActions.keys().next().value);
    } catch (error) {
        httpsActions.set(key, {session, error: String(error)});
    }
    if (selected === row.id) void renderDetail();
}
function ms(value) { return value == null ? '—' : value.toFixed(1) + ' ms'; }

function showError(error) {
    byId('alert').hidden = !error;
    byId('alert').textContent = error || '';
}

function accepts(row) {
    const search = byId('search').value.trim().toLowerCase();
    const kind = byId('kind').value;
    return (!byId('device').value || row.device === byId('device').value)
        && (byId('errors').getAttribute('aria-pressed') !== 'true' || failed(row))
        && (!kind || isRequest(row) === (kind === 'api'))
        && row.url.toLowerCase().includes(search);
}

function revealMatches() {
    for (const row of items.filter(accepts)) expanded.add(row.host);
    renderList();
}

function renderList() {
    const filter = items.filter(accepts);
    const groups = new Map();
    for (const item of filter) {
        if (!groups.has(item.host)) groups.set(item.host, []);
        groups.get(item.host).push(item);
    }
    if (!filter.some(item => item.id === selected)) {
        selected = filter[0]?.id;
        if (filter[0]) expanded.add(filter[0].host);
    }
    const device = byId('device').value || filter.find(row => row.id === selected)?.device;
    byId('app-logs').disabled = !snapshot?.state.devices?.some(item => item.udid === device && item.platform === 'ios');
    const table = byId('requests');
    for (const body of [...table.tBodies]) body.remove();
    if (!filter.length) {
        add(add(add(table, 'tbody'), 'tr'), 'td', snapshot?.running ? '等待设备请求…' : '没有匹配的请求', 'empty').colSpan = 5;
    }
    function expansionLabel() {
        byId('expand').disabled = !groups.size;
        byId('expand').textContent = groups.size && [...groups.keys()].every(host => expanded.has(host)) ? '折叠全部' : '展开全部';
    }
    for (const [index, [host, requests]] of [...groups].sort(([a], [b]) => a.localeCompare(b)).entries()) {
        const header = add(add(add(table, 'tbody', '', 'domain'), 'tr'), 'th');
        header.colSpan = 5;
        const body = document.createElement('tbody');
        body.id = 'domain-' + index;
        const toggle = click(header, '', () => {
            if (expanded.has(host)) expanded.delete(host);
            else expanded.add(host);
            sync();
            expansionLabel();
        });
        toggle.setAttribute('aria-controls', body.id);
        const chevron = add(toggle, 'span');
        chevron.setAttribute('aria-hidden', 'true');
        add(toggle, 'span', host, 'host code');
        const apiCount = requests.filter(isRequest).length;
        add(toggle, 'span', apiCount + ' 接口 · ' + (requests.length - apiCount) + ' 连接', 'count');
        const errors = requests.filter(failed).length;
        if (errors) add(toggle, 'span', errors + ' 失败', 'badge failure');
        function sync() {
            const open = expanded.has(host);
            body.hidden = !open;
            toggle.setAttribute('aria-expanded', String(open));
            chevron.textContent = open ? '⌄' : '›';
        }
        table.append(body);
        sync();
        for (const row of requests) {
            const tr = add(body, 'tr');
            tr.dataset.request = row.id;
            tr.tabIndex = 0;
            tr.setAttribute('aria-selected', String(row.id === selected));
            function choose() {
                selected = row.id;
                for (const other of table.querySelectorAll('[data-request]')) {
                    other.setAttribute('aria-selected', String(other.dataset.request === selected));
                }
                const device = byId('device').value || row.device;
                byId('app-logs').disabled = !snapshot?.state.devices?.some(item => item.udid === device && item.platform === 'ios');
                void renderDetail();
            }
            tr.onclick = choose;
            tr.onkeydown = event => {
                if (event.key === 'Enter' || event.key === ' ') { event.preventDefault(); choose(); }
            };
            badge(add(tr, 'td'), row);
            add(tr, 'td', row.method, 'code');
            add(tr, 'td', isRequest(row) ? row.path : (row.kind === 'tls_error' ? row.statusText : '加密连接'), 'code').title = row.url;
            add(tr, 'td', row.deviceName);
            add(tr, 'td', isRequest(row) ? ms(row.durationMs) : '—', 'code');
        }
    }
    expansionLabel();
    const detail = byId('detail');
    if (detail.dataset.selection !== (selected ?? '') || activeTab === '对比' ||
        detail.dataset.connectionVersion !== connectionVersion(items.find(row => row.id === selected))) void renderDetail();
}

function facts(parent, pairs) {
    const list = add(parent, 'dl');
    for (const [key, value] of pairs) {
        add(list, 'dt', key);
        add(list, 'dd', String(value ?? '—'), 'code');
    }
}

function fields(parent, title, entries) {
    add(parent, 'h3', title);
    if (entries.length) facts(parent, entries.map(entry => [entry.name, entry.value]));
    else add(parent, 'p', '无', 'muted');
}

function payload(parent, data, media) {
    add(parent, 'h3', '正文');
    add(parent, 'p', [media, data.bytes == null ? null : data.bytes + ' B'].filter(Boolean).join(' · '), 'muted');
    if (data.format === 'omitted') {
        add(parent, 'p', data.reason || '正文未采集', 'muted');
    } else {
        add(parent, 'pre', data.format === 'json' ? JSON.stringify(data.json, null, 2) : data.text || '无正文');
    }
}

async function readDetail(row) {
    if (!details.has(row.id)) {
        const detail = await rpc('detail', {id: row.id});
        details.set(row.id, detail);
        if (details.size > 30) details.delete(details.keys().next().value);
    }
    return {...row, ...details.get(row.id)};
}

async function renderDetail() {
    const serial = ++paint;
    const meta = items.find(row => row.id === selected);
    const view = byId('detail');
    view.dataset.selection = meta?.id ?? '';
    view.dataset.connectionVersion = connectionVersion(meta);
    if (!meta) { view.replaceChildren(); add(view, 'p', '选择请求查看详情', 'empty'); return; }
    try {
        const row = await readDetail(meta);
        if (serial !== paint) return;
        view.replaceChildren();
        const head = add(view, 'div', '', 'detail-head');
        const title = add(head, 'h2', isRequest(row) ? row.method + ' ' + row.path : row.host, 'code');
        title.title = row.url;
        badge(head, row);
        if (!isRequest(row)) {
            const content = add(view, 'div', '', 'content');
            facts(content, [['设备', row.deviceName], ['状态', row.statusText]]);
            const later = nextHTTPSRequest(row);
            if (later) {
                add(content, 'p', '此设备随后已抓到该域名的 HTTPS 接口。', 'connection-help muted');
                click(content, '查看最新请求', () => openHTTPSRequest(later));
                return;
            }
            const device = snapshot?.state.devices?.find(item => item.udid === row.device);
            const scoped = snapshot?.state.deviceDecryptDomains?.[row.device] ?? [];
            const alreadyEnabled = hostMatches(row.host, [...(snapshot?.state.decryptDomains ?? []), ...scoped]);
            const live = snapshot?.running && !snapshot?.stopping && device?.state === 'active';
            if (live && device.platform === 'ios' && (certificateFailure(row) || (row.kind === 'tunnel' && !alreadyEnabled))) {
                const action = httpsAction(row);
                const result = action?.id ? snapshot?.state.httpsActions?.[action.id] : undefined;
                const preparing = Boolean(action?.pending || (action?.id && !result));
                const retry = certificateFailure(row) || Boolean(result?.applied);
                const button = click(content, preparing ? '正在准备模拟器…' : retry ? '安装证书并重试' : '在此模拟器解密',
                    () => void prepareSimulatorHTTPS(row, retry));
                button.disabled = preparing;
                if (action?.error || result?.error) {
                    add(content, 'p', action?.error || result.error, 'connection-help muted');
                } else if (result?.applied) {
                    add(content, 'p', '证书已安装，正在等待 App 的新连接。', 'connection-help muted');
                } else if (!preparing) {
                    add(content, 'p', '证书会装到这台模拟器，仅开启此域名的解密。', 'connection-help muted');
                }
                return;
            }
            if (row.kind === 'tls_error') {
                add(content, 'p', '核对当前 App 的调试证书配置。', 'connection-help muted');
            } else {
                add(content, 'p', '此连接仍处于加密状态，暂未读取接口路径和正文。', 'connection-help muted');
                if (live && !alreadyEnabled) {
                    click(content, '解密此域名', async () => {
                        byId('tls-settings').open = true;
                        try {
                            await rpc('decryptDomains', {device: row.device, domains: [...new Set([...scoped, row.host])].join(', ')});
                            byId('trust-status').textContent = '已为 ' + row.deviceName + ' 设置域名，会重新建立相关连接。';
                        } catch (error) {
                            showError(String(error));
                        }
                    });
                }
            }
            return;
        }
        const tabRow = add(view, 'div', '', 'tabs');
        tabRow.setAttribute('role', 'tablist');
        for (const label of tabs) {
            const control = click(tabRow, label, () => { activeTab = label; void renderDetail(); });
            control.setAttribute('role', 'tab');
            control.setAttribute('aria-selected', String(activeTab === label));
        }
        const content = add(view, 'div', '', 'content');
        content.setAttribute('role', 'tabpanel');
        if (activeTab === '概览') {
            facts(content, [['URL', row.url], ['设备', row.deviceName], ['协议', row.httpVersion || 'TLS'],
                ['状态', [row.status || null, row.statusText].filter(Boolean).join(' ')],
                ['开始时间', new Date(row.startedAt * 1000).toLocaleString('zh-CN', {hour12:false})],
                ['正文大小', (row.requestBody.bytes ?? '—') + ' B 请求 / ' + (row.responseBody.bytes ?? '—') + ' B 响应']]);
            if (row.kind !== 'tunnel') {
                add(content, 'h3', '代理侧耗时');
                facts(content, [['收请求', ms(row.timings.receiveRequestMs)], ['等待响应', ms(row.timings.awaitResponseMs)],
                    ['收响应', ms(row.timings.receiveResponseMs)], ['合计', ms(row.durationMs)]]);
            }
        } else if (activeTab === '请求') {
            fields(content, '查询参数', row.query);
            fields(content, '请求头', row.requestHeaders);
            payload(content, row.requestBody, row.requestMediaType);
        } else if (activeTab === '响应') {
            fields(content, '响应头', row.responseHeaders);
            payload(content, row.responseBody, row.responseMediaType);
        } else {
            await compare(content, row);
        }
    } catch (error) {
        if (serial === paint) { view.replaceChildren(); add(view, 'p', String(error), 'empty'); }
    }
}

function changes(left, right, path = '') {
    if (left === right) return [];
    if (left && right && typeof left === 'object' && typeof right === 'object' && Array.isArray(left) === Array.isArray(right)) {
        const keys = [...new Set([...Object.keys(left), ...Object.keys(right)])].sort();
        return keys.flatMap(key => changes(left[key], right[key], path + '/' + key.replaceAll('~', '~0').replaceAll('/', '~1')));
    }
    return [[path || '正文', JSON.stringify(left) ?? '—', JSON.stringify(right) ?? '—']];
}

async function compare(content, row) {
    const candidates = items.filter(next => next.device !== row.device && next.host === row.host
        && next.method === row.method && next.path === row.path && isRequest(next));
    const choices = [...new Map(candidates.toReversed().map(next => [next.device, next])).values()];
    const match = choices.find(next => next.device === alternative) ?? choices[0];
    if (!match) { add(content, 'p', '其他设备还没有同一接口的请求', 'empty'); return; }
    const heading = add(content, 'div', '', 'compare-options');
    add(heading, 'h3', '跨设备对比');
    const picker = add(heading, 'select');
    picker.setAttribute('aria-label', '对比设备');
    picker.append(...choices.map(next => new Option(next.deviceName, next.device)));
    picker.value = match.device;
    picker.onchange = () => { alternative = picker.value; void renderDetail(); };
    const other = await readDetail(match);
    if (!content.isConnected) return;
    const table = add(content, 'table', '', 'diff');
    const head = add(add(table, 'thead'), 'tr');
    for (const heading of ['字段', row.deviceName, other.deviceName]) add(head, 'th', heading);
    const body = add(table, 'tbody');
    const status = add(body, 'tr');
    add(status, 'td', 'HTTP 状态');
    badge(add(status, 'td'), row);
    badge(add(status, 'td'), other);
    const rows = [['耗时', ms(row.durationMs), ms(other.durationMs)],
        ...changes(row.query, other.query).map(([path, left, right]) => ['查询' + path, left, right])];
    for (const [label, key] of [['请求', 'requestBody'], ['响应', 'responseBody']]) {
        if (row[key].format === 'omitted' || other[key].format === 'omitted') {
            rows.push([label + '正文', row[key].format === 'omitted' ? '未采集' : '已采集', other[key].format === 'omitted' ? '未采集' : '已采集']);
        } else {
            rows.push(...changes(row[key].json ?? row[key].text, other[key].json ?? other[key].text)
                .map(([path, left, right]) => [label + path, left, right]));
        }
    }
    for (const [field, left, right] of rows) {
        const tr = add(body, 'tr');
        add(tr, 'td', field, 'code');
        add(tr, 'td', left, field !== '耗时' && left !== right ? 'code changed' : 'code');
        add(tr, 'td', right, field !== '耗时' && left !== right ? 'code changed' : 'code');
    }
}

function update(state) {
    const first = !snapshot;
    snapshot = state;
    items = state.items;
    const devices = state.state.devices ?? [];
    const active = state.running && state.state.active;
    const api = items.filter(isRequest).length;
    const connections = items.length - api;
    const recording = state.stopping ? '正在恢复设备代理' : active ? '抓包中' : state.running ? '正在连接模拟器' : '已停止';
    const connected = devices.filter(device => device.state === 'active').length;
    const summary = [recording, active ? connected + '/' + devices.length + ' 台已连接' : devices.length + ' 台设备',
        api + ' 条接口', connections + ' 条 HTTPS 连接'];
    byId('summary').textContent = summary.join(' · ');
    byId('record').textContent = state.running ? '停止' : items.length ? '继续' : '开始';
    byId('record').disabled = state.stopping;
    byId('close').textContent = state.running ? '隐藏' : '关闭';
    byId('close').setAttribute('aria-label', state.running ? '隐藏抓包面板' : '关闭抓包面板');
    byId('close').title = state.running ? '收起面板并继续抓包' : '关闭面板并恢复设备工作台';
    byId('export').disabled = !items.length;
    byId('apply-tls').disabled = state.running && !active;
    if (!domainsInitialized) {
        byId('domains').value = state.configuredDomains ?? '';
        domainsInitialized = true;
    }
    const decrypt = state.state.decryptDomains ?? [];
    const decryptNow = JSON.stringify([decrypt, state.state.deviceDecryptDomains]);
    if (decryptSignature !== decryptNow) {
        decryptSignature = decryptNow;
        byId('detail').dataset.selection = '';
    }
    byId('tls-status').textContent = state.state.decryptError || (active && decrypt.length
        ? '已启用 ' + decrypt.length + ' 个调试域名，新连接会尝试解密。'
        : '应用调试域名后，新建的 HTTPS 连接会尝试解密。');
    const routes = JSON.stringify(devices);
    if (routeSignature !== routes) {
        routeSignature = routes;
        const scopes = Object.keys(state.state.deviceDecryptDomains ?? {});
        if (state.showResponse && !preferredDevice && scopes.length === 1) preferredDevice = scopes[0];
        byId('device').replaceChildren(new Option('全部设备', ''), ...devices.map(d => new Option(d.name, d.udid)));
        if (devices.some(d => d.udid === preferredDevice)) byId('device').value = preferredDevice;
        else if (first && state.showResponse && devices.length === 1) byId('device').value = devices[0].udid;
        const oldTrust = byId('trust-device').value;
        const ios = devices.filter(d => d.platform === 'ios' && d.state === 'active');
        byId('trust-device').replaceChildren(new Option('选择 iOS 模拟器', ''), ...ios.map(d => new Option(d.name, d.udid)));
        if (ios.some(d => d.udid === oldTrust)) byId('trust-device').value = oldTrust;
    }
    byId('trust-ios').disabled = !byId('trust-device').value;
    const notices = [];
    const awaitingApproval = active && devices.some(device => device.state === 'approval');
    if (active) {
        if (awaitingApproval) notices.push('iOS 等待 macOS 首次授权，批准后自动接入。');
        else if (devices.some(device => device.state === 'connecting')) notices.push('正在自动连接其余模拟器。');
        if (devices.some(device => ['blocked', 'unavailable'].includes(device.state))) notices.push('部分模拟器暂未接入。');
    }
    if (state.state.unrestored?.length) notices.push('仍有离线设备的网络设置待恢复。');
    byId('connection-status').hidden = !notices.length;
    byId('connection-note').textContent = notices.join(' ');
    byId('authorization').hidden = !awaitingApproval;
    showError(state.error);
    if (first && state.showResponse && items.some(isRequest)) {
        byId('kind').value = 'api';
        const row = items.find(item => isRequest(item) && accepts(item));
        if (row) {
            selected = row.id;
            expanded.add(row.host);
            activeTab = '响应';
        }
    }
    renderList();
}

async function action(name, fields) {
    try { await rpc(name, fields); } catch (error) { showError(String(error)); }
}

byId('search').oninput = revealMatches;
byId('device').onchange = event => { preferredDevice = event.currentTarget.value; revealMatches(); };
byId('kind').onchange = revealMatches;
byId('authorization').onclick = () => void action('showAuthorization');
async function applyTLS() {
    try {
        await rpc('decryptDomains', {domains: byId('domains').value});
        byId('tls-status').textContent = snapshot?.running ? '已应用到当前会话，在 App 中重新发起请求。' : '已保存，下次抓包生效。';
    } catch (error) {
        showError(String(error));
    }
}
byId('apply-tls').onclick = () => void applyTLS();
byId('trust-device').onchange = () => { byId('trust-ios').disabled = !byId('trust-device').value; };
byId('trust-ios').onclick = async () => {
    const target = byId('trust-device').value;
    const label = byId('trust-device').selectedOptions[0]?.text;
    byId('trust-ios').disabled = true;
    try {
        await rpc('trustSimulator', {device: target});
        byId('trust-status').textContent = label + ' 已安装调试证书，重新发起 HTTPS 请求即可验证。';
    } catch (error) {
        byId('trust-status').textContent = String(error);
    } finally {
        byId('trust-ios').disabled = !byId('trust-device').value;
    }
};
byId('errors').onclick = event => {
    const control = event.currentTarget;
    control.setAttribute('aria-pressed', String(control.getAttribute('aria-pressed') !== 'true'));
    revealMatches();
};
byId('expand').onclick = () => {
    const hosts = [...new Set(items.filter(accepts).map(row => row.host))];
    const open = hosts.some(host => !expanded.has(host));
    for (const host of hosts) { if (open) expanded.add(host); else expanded.delete(host); }
    renderList();
};
byId('record').onclick = () => void action(snapshot?.running ? 'stop' : 'start', {domains: byId('domains').value, resume: items.length > 0});
byId('app-logs').onclick = () => {
    const device = byId('device').value || items.find(row => row.id === selected)?.device;
    if (device) void action('appLogs', {device});
};
for (const id of ['close', 'export', 'ca']) byId(id).onclick = () => void action(id === 'ca' ? 'certificate' : id);

async function poll() {
    try {
        if ((!document.hidden && window.capturePanelVisible !== false) || !snapshot) {
            const state = await rpc('snapshot', {version: version ?? ''});
            if (state.items) {
                version = state.version;
                update(state);
            }
        }
    } catch (error) {
        showError(String(error));
    }
    setTimeout(poll, 800);
}
void poll();
