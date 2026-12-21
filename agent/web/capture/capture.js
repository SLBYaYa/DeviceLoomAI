'use strict';

const byId = id => document.getElementById(id);
const rpc = (action, fields = {}) => window.webkit.messageHandlers.networkCapture.postMessage(
    {action, ...Object.fromEntries(Object.entries(fields).filter(([, value]) => value !== undefined))});
const tabs = {overview: uiText('概览'), request: uiText('请求'), response: uiText('响应'), compare: uiText('对比'), messages: uiText('消息')};
let items = [];
let selected;
let activeTab = 'overview';
let alternative;
let alternativeRequest;
let version;
let snapshot;
let paint = 0;
let routeSignature = '';
let domainsInitialized = false;
let decryptSignature = '';
let preferredDevice = '';
let focusedHost = '';
let timeline = false;
let listSignature;
let messageView;
let requestMarks = {};
let batchSelection = new Set();
let networkTarget = '*';
let networkDirty = false;
const pageSize = 250;
let visibleLimit = pageSize;
let coverageSignature;
const expanded = new Set();
const hostActivity = new Map();
const details = new Map();
const httpsActions = new Map();
const attemptedAndroidCertificateSettings = new Set();
const openingAndroidCertificateSettings = new Set();
const clock = new Intl.DateTimeFormat(document.documentElement.lang, {hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false});
const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
const pulseLength = 1500;
const scrollTimers = new WeakMap();
document.addEventListener('scroll', event => {
    const target = event.target === document ? document.scrollingElement : event.target;
    if (!(target instanceof Element)) return;
    target.classList.add('scrolling');
    clearTimeout(scrollTimers.get(target));
    scrollTimers.set(target, setTimeout(() => target.classList.remove('scrolling'), 700));
}, {capture: true, passive: true});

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
    const label = row.status || (row.kind === 'tunnel' ? 'TLS' : row.kind === 'tls_error' ? uiText('TLS 失败') : uiText('无状态码'));
    const style = row.kind === 'tunnel' ? 'neutral' : failed(row) ? 'failure' : '';
    const badge = add(parent, 'span', String(label), 'badge code ' + style);
    if (failed(row)) badge.title = uiText(row.statusText || '网络失败');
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

function builtInAndroidProfile(device) {
    const match = /^DeviceLoomAI_Android_16_(?:(tablet|fold)_)?[0-9a-f]{8}$/.exec(device?.avdName ?? '');
    return match ? match[1] || 'phone' : undefined;
}

function isBuiltInAndroid(device) {
    return !!builtInAndroidProfile(device);
}

function androidCaptureName(device) {
    switch (builtInAndroidProfile(device)) {
    case 'phone': return uiText('内置 Android 16');
    case 'tablet': return uiText('内置 Pixel Tablet');
    case 'fold': return uiText('内置 Pixel 9 Pro Fold');
    default: return device.name;
    }
}

function httpsKey(row) { return row.device + '/' + row.host; }
function httpsAction(row) {
    const action = httpsActions.get(httpsKey(row));
    return action?.session === snapshot?.state.session ? action : undefined;
}

function automaticHTTPSStatus(row) {
    const scopes = snapshot?.state.automaticHTTPS;
    if (scopes?.passthrough?.[row.device]?.includes(row.host)) return 'passthrough';
    if (snapshot?.automaticHTTPS && scopes?.remembered?.[row.device]?.includes(row.host)) return 'remembered';
    return '';
}

function connectionVersion(row) {
    if (!row || isRequest(row)) return '';
    const action = httpsAction(row);
    const result = action?.id ? snapshot?.state.httpsActions?.[action.id] : undefined;
    return JSON.stringify([nextHTTPSRequest(row)?.id, action, result, automaticHTTPSStatus(row), snapshot?.running, snapshot?.stopping,
        snapshot?.automaticHTTPS, snapshot?.state.devices?.find(device => device.udid === row.device)?.state,
        snapshot?.state.iosCertificate?.[row.device], snapshot?.state.androidCertificate?.[row.device]]);
}

function openHTTPSRequest(row) {
    byId('device').value = row.device;
    preferredDevice = row.device;
    byId('kind').value = 'api';
    byId('method').value = '';
    byId('status').value = '';
    byId('errors').setAttribute('aria-pressed', 'false');
    byId('search').value = '';
    focusedHost = row.host;
    activeTab = 'response';
    revealRequest(row);
}

async function retrySimulatorCertificate(row) {
    const key = httpsKey(row);
    const session = snapshot?.state.session;
    const startedAt = Date.now() / 1000;
    httpsActions.set(key, {session, startedAt, pending: true});
    if (selected === row.id) void renderDetail();
    try {
        const id = await rpc('prepareSimulatorHTTPS', {device: row.device, host: row.host, retry: true});
        httpsActions.set(key, {session, startedAt, id});
        if (httpsActions.size > 32) httpsActions.delete(httpsActions.keys().next().value);
    } catch (error) {
        httpsActions.set(key, {session, startedAt, error: String(error)});
    }
    if (selected === row.id) void renderDetail();
}

function openHTTPSSettings() {
    byId('tls-settings').open = true;
    byId('auto-https').focus();
}

function showHTTPSDecrypted(controls) {
    const state = add(controls, 'button', uiText('已解密'));
    state.type = 'button';
    state.disabled = true;
}

function renderConnection(content, row) {
    facts(content, [[uiText('设备'), row.deviceName], [uiText('状态'), uiText(row.statusText)]]);
    const help = message => add(content, 'p', message, 'connection-help muted');
    const later = nextHTTPSRequest(row);
    if (later) {
        help(uiText('此设备随后已抓到该域名的 HTTPS 接口。'));
        showHTTPSDecrypted(content);
        click(content, uiText('查看最新请求'), () => openHTTPSRequest(later));
        return;
    }
    const state = snapshot?.state;
    const device = state?.devices?.find(item => item.udid === row.device);
    const live = snapshot?.running && !snapshot.stopping && device?.state === 'active';
    const configured = hostMatches(row.host, [...(state?.decryptDomains ?? []), ...(state?.deviceDecryptDomains?.[row.device] ?? [])]);
    const automatic = automaticHTTPSStatus(row);
    const rejected = certificateFailure(row) || row.diagnostic === 'https_certificate_passthrough' ||
        (automatic === 'passthrough' && items.some(item => item.device === row.device && item.host === row.host && certificateFailure(item)));
    const installFailed = state?.iosCertificate?.[row.device] === 'failed' &&
        (configured || (snapshot.automaticHTTPS && row.diagnostic !== 'tls_non_http'));
    if (live && device.platform === 'ios' && (rejected || installFailed)) {
        const action = httpsAction(row);
        const result = action?.id ? state.httpsActions?.[action.id] : undefined;
        if (action?.pending || (action?.id && !result)) {
            help(uiText('正在重新安装模拟器调试证书…'));
        } else if (result?.applied && row.startedAt <= action.startedAt) {
            help(uiText('证书已重新安装，正在等待 App 的新连接。'));
        } else {
            help(action?.error || result?.error || (rejected ? uiText('App 未接受调试证书。') : uiText('自动安装模拟器调试证书失败。')));
            click(content, uiText('重试模拟器证书'), () => void retrySimulatorCertificate(row));
        }
        return;
    }
    if (live && isBuiltInAndroid(device) && automatic === 'passthrough' && !rejected) {
        help(uiText('内置 Android 将在后续新连接上自动重试。首次调试时，请在 Android 设置中信任调试证书。'));
        click(content, uiText('打开 Android 证书设置'), () => void openAndroidCertificateSettings(device));
        return;
    }
    if (live && device.avdName && rejected) {
        const certificate = state.androidCertificate?.[row.device];
        const staged = certificate?.avd === device.avdName && certificate.status === 'ready';
        help(staged ? uiText('Android 未接受调试证书。证书已放到模拟器下载目录，可在系统设置中安装。')
            : uiText('Android App 未接受调试证书。请检查模拟器证书和 App 的 Debug 信任设置。'));
        click(content, uiText('打开 Android 证书设置'), () => void openAndroidCertificateSettings(device));
        return;
    }
    if (!configured && automatic === 'passthrough') {
        help(uiText('自动解密握手失败，后续连接保持加密透传。'));
    } else if (row.kind === 'tls_error') {
        help(uiText('此连接未获得可读取的 HTTPS 请求。'));
    } else if (automatic === 'remembered') {
        help(uiText('域名已自动记住，新连接会尝试解密。'));
    } else if (live && configured && !rejected) {
        help(uiText('域名已配置解密，等待 App 建立新连接。'));
    } else {
        const reasons = {
            https_auto_disabled: uiText('连接建立时自动解密已关闭，保持加密透传。'),
            https_ios_certificate: uiText('连接建立时模拟器调试证书尚未就绪。'),
            https_certificate_passthrough: uiText('客户端未接受调试证书，后续连接保持加密透传。'),
            auto_tls_passthrough: uiText('自动解密握手失败，后续连接保持加密透传。'),
            tls_non_http: uiText('连接协商的协议未识别为 HTTPS，保持加密透传。'),
        };
        help(reasons[row.diagnostic] ?? (live && snapshot.automaticHTTPS
            ? uiText('此记录尚未解密。App 建立新的 HTTPS 连接时会自动尝试。')
            : uiText('此记录只有加密连接信息。')));
    }
    if (live && (row.kind === 'tls_error' || automatic === 'passthrough')) click(content, uiText('HTTPS 设置'), openHTTPSSettings);
}
function ms(value) { return value == null ? '—' : value.toFixed(1) + ' ms'; }

function showError(error) {
    byId('alert').hidden = !error;
    byId('alert').textContent = uiText(error?.message ?? error ?? '');
}

function accepts(row) {
    const search = byId('search').value.trim().toLowerCase();
    const kind = byId('kind').value;
    const method = byId('method').value;
    const status = byId('status').value;
    return (!byId('device').value || row.device === byId('device').value)
        && (byId('errors').getAttribute('aria-pressed') !== 'true' || failed(row))
        && (!kind || isRequest(row) === (kind === 'api'))
        && (!focusedHost || row.host === focusedHost)
        && (!method || (isRequest(row) && row.method === method))
        && (!status || (status === 'no-http' ? failed(row) && !row.status
            : isRequest(row) && Math.floor(row.status / 100) === Number(status[0])))
        && row.url.toLowerCase().includes(search);
}

function applyFilters() {
    visibleLimit = pageSize;
    if (byId('search').value.trim() || focusedHost) {
        for (const row of items.filter(accepts)) expanded.add(row.host);
    }
    byId('request-list').scrollTop = 0;
    renderList();
}

function chooseRequest(row) {
    selected = row.id;
    for (const entry of byId('requests').querySelectorAll('[data-request]')) {
        entry.setAttribute('aria-selected', String(entry.dataset.request === selected));
    }
    updateLogButton(row);
    void renderDetail();
}

function revealRequest(row) {
    expanded.add(row.host);
    const index = items.filter(accepts).findIndex(item => item.id === row.id);
    if (index >= visibleLimit) visibleLimit = Math.ceil((index + 1) / pageSize) * pageSize;
    chooseRequest(row);
    renderList();
    byId('requests').querySelector(`[data-request="${CSS.escape(row.id)}"]`)?.scrollIntoView({block: 'nearest'});
}

function updateLogButton(row) {
    const device = byId('device').value || row?.device;
    byId('app-logs').disabled = !snapshot?.state.devices?.some(item => item.udid === device && item.platform === 'ios');
}

function animateActivity(button, started, now) {
    const elapsed = now - started;
    if (!Number.isFinite(elapsed) || elapsed >= pulseLength) return;
    const still = reducedMotion.matches;
    const keyframes = still ? [{backgroundColor: 'var(--activity)'}, {backgroundColor: 'var(--activity)'}]
        : [{backgroundColor: 'transparent'}, {backgroundColor: 'var(--activity)', offset: .24}, {backgroundColor: 'transparent'}];
    const animation = button.animate(keyframes, {duration: still ? pulseLength : pulseLength / 3, iterations: still ? 1 : 3});
    animation.currentTime = elapsed;
}

function renderRequest(body, row) {
    const tr = add(body, 'tr');
    tr.dataset.request = row.id;
    tr.dataset.anchor = row.id;
    tr.tabIndex = 0;
    tr.setAttribute('aria-selected', String(row.id === selected));
    tr.dataset.batch = String(batchSelection.has(row.id));
    tr.onclick = event => {
        if ((event.metaKey || event.ctrlKey || event.shiftKey) && typeof selectCaptureRow === 'function') selectCaptureRow(row, event.shiftKey);
        else chooseRequest(row);
    };
    tr.oncontextmenu = event => {
        if (typeof showRequestActions !== 'function') return;
        event.preventDefault();
        showRequestActions(row);
    };
    tr.onkeydown = event => {
        if (event.key === 'Enter' || event.key === ' ') {
            event.preventDefault();
            chooseRequest(row);
        } else if (event.key === 'ArrowUp' || event.key === 'ArrowDown') {
            const visible = [...byId('requests').querySelectorAll('tbody:not([hidden]) [data-request]')];
            const next = visible[visible.indexOf(tr) + (event.key === 'ArrowDown' ? 1 : -1)];
            if (next) { event.preventDefault(); next.focus(); chooseRequest(items.find(item => item.id === next.dataset.request)); }
        }
    };
    badge(add(tr, 'td'), row);
    add(tr, 'td', row.method, 'code');
    const endpoint = add(tr, 'td', isRequest(row) ? row.path : uiText(row.kind === 'tls_error' ? row.statusText : '加密连接'), 'code');
    endpoint.title = row.url;
    if (requestMarks[row.id]?.pinned) add(endpoint, 'span', uiText('已固定'), 'badge neutral protocol-badge');
    if (requestMarks[row.id]?.note) endpoint.title += '\n' + requestMarks[row.id].note;
    if (row.websocket) add(endpoint, 'span', 'WS', 'badge neutral protocol-badge');
    if (row.eventStream) add(endpoint, 'span', 'SSE', 'badge neutral protocol-badge');
    if (row.mocked) add(endpoint, 'span', uiText('本地响应'), 'badge neutral protocol-badge');
    if (timeline) add(endpoint, 'span', row.host, 'request-host');
    add(tr, 'td', row.deviceName);
    add(tr, 'td', isRequest(row) ? ms(row.durationMs) : '—', 'code');
    if (timeline) add(tr, 'td', clock.format(row.startedAt * 1000), 'code time');
}

function captureEmptyMessage(state, rows, deviceId) {
    const records = deviceId ? rows.filter(row => row.device === deviceId) : rows;
    if (state?.preparing) return uiText('正在准备抓包组件');
    if (state?.stopping) return uiText('正在恢复设备代理');
    if (!state?.running) return records.length ? uiText('没有匹配的请求') : uiText('尚未抓到请求');
    const devices = (state.state?.devices ?? []).filter(device => !deviceId || device.udid === deviceId);
    const ready = devices.filter(device => device.state === 'active');
    if (!ready.length) {
        const blocked = devices.find(device => device.state === 'blocked' && device.message);
        if (blocked) return uiText(blocked.message);
        if (devices.some(device => device.state === 'approval')) return uiText('等待系统授权');
        if (devices.some(device => device.state === 'unavailable')) return uiText('当前无法接入');
        if (devices.length && devices.every(device => device.state === 'stopped')) return uiText('模拟器已下线');
        return uiText('正在连接模拟器');
    }
    if (records.some(row => isRequest(row) && row.status)) return uiText('没有匹配的请求');
    if (records.some(certificateFailure)) return uiText('应用未接受调试证书，连接详情中可查看原因。');
    const upstream = records.find(row => ['dns', 'refused', 'timeout', 'tls'].includes(row.diagnostic)
        || (row.kind === 'tls_error' && row.statusText === '上游 TLS 握手失败'));
    if (upstream?.statusText) return uiText(upstream.statusText);
    if (records.some(row => !isRequest(row))) return uiText('已看到 TLS 连接，暂无可查看的 HTTP 请求。');
    if (records.length) return uiText('没有匹配的请求');
    if (ready.every(device => device.check === 'failed')) return uiText('代理已接入，自检未通过，正在重试。');
    if (ready.every(device => device.platform === 'ios')) return uiText('分流已就绪，等待 App 发出请求。');
    return uiText('代理已接入，等待 App 发出请求。');
}

function renderTable(filter, groups, emptyMessage) {
    const table = byId('requests');
    const list = byId('request-list');
    const scroll = list.scrollTop;
    const header = byId('time-heading');
    const top = list.getBoundingClientRect().top + table.tHead.offsetHeight;
    const previous = [...table.querySelectorAll('tbody:not([hidden]) [data-anchor]')];
    const anchor = scroll > 0 ? previous.find(row => row.getBoundingClientRect().bottom > top) : null;
    const offset = anchor?.getBoundingClientRect().top;
    const focus = document.activeElement.closest('[data-anchor]');
    header.hidden = !timeline;
    table.setAttribute('aria-label', timeline ? uiText('按开始时间排列的请求') : uiText('按域名分组的请求'));
    for (const body of [...table.tBodies]) body.remove();
    if (!filter.length) {
        const cell = add(add(add(table, 'tbody'), 'tr'), 'td', emptyMessage, 'empty');
        cell.colSpan = timeline ? 6 : 5;
    } else if (timeline) {
        const body = add(table, 'tbody');
        for (const row of [...filter].sort((a, b) => b.startedAt - a.startedAt)) renderRequest(body, row);
    } else {
        const now = performance.now();
        for (const [index, [host, requests]] of [...groups].sort(([a], [b]) => a.localeCompare(b)).entries()) {
            const heading = add(add(table, 'tbody', '', 'domain'), 'tr');
            heading.dataset.anchor = 'host:' + host;
            const cell = add(heading, 'th');
            cell.colSpan = 5;
            const body = add(table, 'tbody');
            body.id = 'domain-' + index;
            const toggle = click(cell, '', () => {
                if (expanded.has(host)) expanded.delete(host);
                else expanded.add(host);
                renderList();
            });
            toggle.setAttribute('aria-controls', body.id);
            toggle.setAttribute('aria-expanded', String(expanded.has(host)));
            const chevron = add(toggle, 'span', expanded.has(host) ? '⌄' : '›');
            chevron.setAttribute('aria-hidden', 'true');
            add(toggle, 'span', host, 'host code');
            const api = requests.filter(isRequest).length;
            add(toggle, 'span', api + uiText(' 接口 · ') + (requests.length - api) + uiText(' 连接'), 'count');
            const errors = requests.filter(failed).length;
            if (errors) add(toggle, 'span', errors + uiText(' 失败'), 'badge failure');
            body.hidden = !expanded.has(host);
            if (!body.hidden) for (const row of requests) renderRequest(body, row);
            animateActivity(toggle, hostActivity.get(host), now);
        }
    }
    const locate = key => key && table.querySelector(`tbody:not([hidden]) [data-anchor="${CSS.escape(key)}"]`);
    const nextAnchor = locate(anchor?.dataset.anchor);
    list.scrollTop = scroll;
    if (nextAnchor) list.scrollTop += nextAnchor.getBoundingClientRect().top - offset;
    const nextFocus = locate(focus?.dataset.anchor);
    (nextFocus?.querySelector('button') ?? nextFocus)?.focus({preventScroll: true});
}

function renderList() {
    const matching = items.filter(accepts);
    const filter = matching.slice(0, visibleLimit);
    const groups = new Map();
    for (const item of filter) {
        if (!groups.has(item.host)) groups.set(item.host, []);
        groups.get(item.host).push(item);
    }
    if (!matching.some(item => item.id === selected)) {
        selected = (filter.find(isRequest) ?? filter[0])?.id;
        const initial = filter.find(item => item.id === selected);
        if (initial) expanded.add(initial.host);
    }
    const row = items.find(item => item.id === selected);
    const open = [...groups.keys()].filter(host => expanded.has(host));
    const emptyMessage = filter.length ? '' : captureEmptyMessage(snapshot, items, byId('device').value);
    const key = JSON.stringify([timeline, filter.map(item => item.id), open, emptyMessage]);
    if (key !== listSignature) {
        listSignature = key;
        renderTable(filter, groups, emptyMessage);
    }
    const filtering = focusedHost || byId('search').value.trim() || ['device', 'kind', 'method', 'status'].some(id => byId(id).value)
        || byId('errors').getAttribute('aria-pressed') === 'true';
    byId('active-filters').hidden = !filtering && !items.length;
    byId('reset-filters').hidden = !filtering;
    byId('more-results').hidden = matching.length <= filter.length;
    byId('filter-count').textContent = uiText`显示 ${filter.length} / ${matching.length} 条${filtering ? uiText` · 全部 ${items.length} 条` : ''}`;
    byId('host-filter').hidden = !focusedHost;
    byId('host-filter').textContent = focusedHost + ' ×';
    byId('host-filter').setAttribute('aria-label', uiText('取消域名筛选 ') + focusedHost);
    byId('expand').hidden = timeline;
    byId('expand').disabled = !groups.size;
    byId('expand').textContent = groups.size && open.length === groups.size ? uiText('折叠全部') : uiText('展开全部');
    byId('latest').disabled = !matching.some(isRequest);
    updateLogButton(row);
    const detail = byId('detail');
    if (detail.dataset.selection !== (selected ?? '') || detail.dataset.connectionVersion !== connectionVersion(row) ||
        (['overview', 'compare'].includes(activeTab) && detail.dataset.comparisonVersion !== comparisonVersion(row))) void renderDetail();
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
    else add(parent, 'p', uiText('无'), 'muted');
}

function payload(parent, data, media) {
    const heading = add(parent, 'div', '', 'payload-heading');
    add(heading, 'h3', uiText('正文'));
    add(parent, 'p', [media, data.bytes == null ? null : data.bytes + ' B'].filter(Boolean).join(' · '), 'muted');
    if (data.format === 'omitted') {
        add(parent, 'p', uiText(data.reason || '正文未采集'), 'muted');
        if (data.protocolDetails?.length) facts(parent, data.protocolDetails.map(item => [item.name, item.value]));
    } else {
        const value = data.format === 'json' ? JSON.stringify(data.json, null, 2) : data.text;
        if (value) copyButton(heading, uiText('复制正文'), value);
        add(parent, 'pre', value || uiText('无正文'));
    }
}

function copyButton(parent, label, text) {
    const button = click(parent, label, async () => {
        try {
            await rpc('copyText', {text});
            button.textContent = uiText('已复制');
            setTimeout(() => { button.textContent = label; }, 1100);
        } catch (error) { showError(error); }
    });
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
    if (activeTab === 'messages' && !meta?.websocket && !meta?.eventStream) activeTab = 'overview';
    messageView = undefined;
    const same = view.dataset.selection === (meta?.id ?? '') && view.dataset.tab === activeTab;
    const scroll = same ? view.scrollTop : 0;
    view.dataset.selection = meta?.id ?? '';
    view.dataset.tab = activeTab;
    view.dataset.connectionVersion = connectionVersion(meta);
    view.dataset.comparisonVersion = ['overview', 'compare'].includes(activeTab) ? comparisonVersion(meta) : '';
    if (!meta) { view.replaceChildren(); add(view, 'p', uiText('选择请求查看详情'), 'empty'); return; }
    try {
        const row = await readDetail(meta);
        if (serial !== paint) return;
        view.replaceChildren();
        const top = add(view, 'div', '', 'detail-top');
        const head = add(top, 'div', '', 'detail-head');
        const title = add(head, 'h2', isRequest(row) ? row.method + ' ' + row.path : row.host, 'code');
        title.title = row.url;
        const controls = add(head, 'div', '', 'detail-actions');
        if (isRequest(row)) {
            if (row.kind === 'http' && row.url.startsWith('https://')) showHTTPSDecrypted(controls);
            copyButton(controls, uiText('复制 URL'), row.url);
            if (typeof copyRequestFormat === 'function') {
                click(controls, uiText('复制 cURL'), () => void copyRequestFormat(row, 'curl'));
                click(controls, uiText('请求操作'), () => showRequestActions(row));
            }
        }
        click(controls, uiText('只看此域名'), () => { focusedHost = row.host; applyFilters(); });
        badge(controls, row);
        if (!isRequest(row)) {
            renderConnection(add(view, 'div', '', 'content'), row);
            return;
        }
        const tabRow = add(top, 'div', '', 'tabs');
        tabRow.setAttribute('role', 'tablist');
        for (const [key, label] of Object.entries(tabs)) {
            if (key === 'messages' && !row.websocket && !row.eventStream) continue;
            const control = click(tabRow, label, () => { activeTab = key; void renderDetail(); });
            control.setAttribute('role', 'tab');
            control.setAttribute('aria-selected', String(activeTab === key));
        }
        const content = add(view, 'div', '', 'content');
        content.setAttribute('role', 'tabpanel');
        if (row.kind === 'error' && ['overview', 'response'].includes(activeTab)) {
            const status = row.status ? uiText`已收到 HTTP ${row.status}，响应传输中断。` : uiText('代理未收到 HTTP 响应头，因此没有状态码。');
            const separator = document.documentElement.lang === 'en' ? '. ' : '。';
            add(content, 'p', uiText(row.statusText) + separator + status + (row.diagnostic ? '' : uiText(' 此条旧记录未保存更具体的原因。')), 'failure-detail');
        }
        if (activeTab === 'overview') {
            facts(content, [['URL', row.url], [uiText('设备'), row.deviceName], [uiText('协议'), row.httpVersion || 'TLS'],
                [uiText('状态'), [row.status || uiText('无 HTTP 状态码'), uiText(row.statusText)].filter(Boolean).join(' ')],
                [uiText('开始时间'), new Date(row.startedAt * 1000).toLocaleString(document.documentElement.lang, {hour12:false})],
                [uiText('正文大小'), (row.requestBody.bytes ?? '—') + uiText(' B 请求 / ') + (row.responseBody.bytes ?? '—') + uiText(' B 响应')]]);
            if (comparisonChoices(row).length) {
                const shortcut = add(content, 'div', '', 'compare-options');
                click(shortcut, uiText('对比同一接口'), () => { activeTab = 'compare'; void renderDetail(); });
            }
            if (row.kind !== 'tunnel') {
                add(content, 'h3', uiText('代理侧耗时'));
                facts(content, [[uiText('收请求'), ms(row.timings.receiveRequestMs)], [uiText('等待响应'), ms(row.timings.awaitResponseMs)],
                    [uiText('收响应'), ms(row.timings.receiveResponseMs)], [uiText('合计'), ms(row.durationMs)],
                    ...(row.simulatedDelayMs ? [[uiText('模拟额外延迟'), ms(row.simulatedDelayMs)]] : [])]);
                if (typeof renderRequestPerformance === 'function') renderRequestPerformance(content, row);
            }
        } else if (activeTab === 'request') {
            fields(content, uiText('查询参数'), row.query);
            fields(content, uiText('请求头'), row.requestHeaders);
            if (row.requestBody.json?.operationName) facts(content, [[uiText('GraphQL 操作'), row.requestBody.json.operationName]]);
            payload(content, row.requestBody, row.requestMediaType);
        } else if (activeTab === 'response') {
            if (row.kind !== 'error' || row.status) {
                fields(content, uiText('响应头'), row.responseHeaders);
                payload(content, row.responseBody, row.responseMediaType);
            }
        } else if (activeTab === 'messages') {
            showWebSocketMessages(content, row);
        } else {
            await compare(content, row);
        }
        if (serial === paint) view.scrollTop = scroll;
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
    return [[path || uiText('正文'), JSON.stringify(left) ?? '—', JSON.stringify(right) ?? '—']];
}

function comparisonMatches(row) {
    if (!row || !isRequest(row)) return [];
    return items.filter(item => item.device !== row.device && item.host === row.host && item.method === row.method && item.path === row.path
        && isRequest(item)).sort((left, right) => Math.abs(left.startedAt - row.startedAt) - Math.abs(right.startedAt - row.startedAt));
}

function comparisonChoices(row, matches = comparisonMatches(row)) {
    const choices = new Map();
    for (const item of matches) if (!choices.has(item.device)) choices.set(item.device, item);
    return [...choices.values()];
}

function comparisonVersion(row) {
    const matches = comparisonMatches(row);
    return activeTab === 'overview' ? String(matches.length > 0) : matches.map(item => item.id).join(',');
}

function renderMessages(view) {
    const direction = view.direction.value;
    const text = view.search.value.trim().toLowerCase();
    const rows = view.messages.filter(message => (!direction || message.fromClient === (direction === 'sent'))
        && (!text || message.text.toLowerCase().includes(text)));
    const open = new Set([...view.list.querySelectorAll('details[open]')].map(entry => entry.dataset.sequence));
    view.list.replaceChildren();
    view.status.textContent = view.messages.length ? uiText`显示 ${rows.length} / ${view.messages.length} 条消息` : uiText('等待消息…');
    for (const message of rows) {
        const entry = add(view.list, 'details', '', 'message');
        entry.dataset.sequence = message.sequence;
        entry.open = open.has(entry.dataset.sequence);
        const type = {text: uiText('文本'), binary: uiText('二进制'), event: uiText('事件'), close: uiText('关闭')}[message.type] ?? message.type;
        add(entry, 'summary', [clock.format(message.timestamp * 1000), message.fromClient ? uiText('发送 ↑') : uiText('接收 ↓'), type,
            message.bytes + ' B'].join(' · '));
        if (message.format === 'omitted') add(entry, 'p', uiText('二进制或超过预览上限的正文只显示大小。'), 'empty');
        else add(entry, 'pre', message.format === 'json' ? JSON.stringify(JSON.parse(message.text), null, 2) : message.text);
    }
}

async function refreshMessages(view) {
    if (!view || view.pending) return;
    view.pending = true;
    try {
        const messages = await rpc('webSocketMessages', {id: view.id});
        if (messageView !== view) return;
        const version = messages.map(message => message.sequence).join(',');
        if (view.version === version) return;
        view.version = version;
        view.messages = messages.reverse();
        renderMessages(view);
    } catch (error) {
        if (messageView === view) view.status.textContent = String(error);
    } finally { view.pending = false; }
}

function showWebSocketMessages(content, row) {
    const controls = add(content, 'div', '', 'message-controls');
    const direction = add(controls, 'select');
    direction.setAttribute('aria-label', uiText('WebSocket 消息方向'));
    direction.append(new Option(uiText('全部消息'), ''), new Option(uiText('只看发送'), 'sent'), new Option(uiText('只看接收'), 'received'));
    direction.hidden = Boolean(row.eventStream);
    const search = add(controls, 'input');
    search.type = 'search';
    search.placeholder = uiText('搜索消息');
    search.setAttribute('aria-label', uiText('搜索消息'));
    const status = add(controls, 'span', uiText('正在读取消息…'), 'muted');
    const list = add(content, 'div');
    const view = {id: row.id, direction, search, status, list, messages: []};
    messageView = view;
    direction.onchange = () => renderMessages(view);
    search.oninput = () => renderMessages(view);
    void refreshMessages(view);
}

async function compare(content, row) {
    const matches = comparisonMatches(row);
    const choices = comparisonChoices(row, matches);
    const target = choices.find(next => next.device === alternative) ?? choices[0];
    if (!target) { add(content, 'p', uiText('其他设备还没有同一接口的请求'), 'empty'); return; }
    const requests = matches.filter(next => next.device === target.device);
    const match = requests.find(next => alternativeRequest?.source === row.id && next.id === alternativeRequest.id) ?? requests[0];
    const heading = add(content, 'div', '', 'compare-options');
    const picker = add(heading, 'select');
    picker.setAttribute('aria-label', uiText('对比设备'));
    picker.append(...choices.map(next => new Option(next.deviceName, next.device)));
    picker.value = match.device;
    picker.onchange = () => { alternative = picker.value; alternativeRequest = undefined; void renderDetail(); };
    if (requests.length > 1) {
        const request = add(heading, 'select');
        request.setAttribute('aria-label', uiText('对比请求'));
        request.append(...requests.map(next => new Option([
            clock.format(next.startedAt * 1000), next.status || uiText('无状态码'), ms(next.durationMs),
        ].join(' · '), next.id)));
        request.value = match.id;
        request.onchange = () => {
            alternative = match.device;
            alternativeRequest = {source: row.id, id: request.value};
            void renderDetail();
        };
    }
    const other = await readDetail(match);
    if (!content.isConnected) return;
    const table = add(content, 'table', '', 'diff');
    const head = add(add(table, 'thead'), 'tr');
    for (const heading of [uiText('字段'), row.deviceName, other.deviceName]) add(head, 'th', heading);
    const body = add(table, 'tbody');
    const status = add(body, 'tr');
    add(status, 'td', uiText('HTTP 状态'));
    const statusStyle = row.status === other.status && row.kind === other.kind ? '' : 'changed';
    badge(add(status, 'td', '', statusStyle), row);
    badge(add(status, 'td', '', statusStyle), other);
    const delta = Number.isFinite(row.durationMs) && Number.isFinite(other.durationMs) ? other.durationMs - row.durationMs : null;
    const timing = delta == null ? ms(other.durationMs) : `${ms(other.durationMs)} (${delta >= 0 ? '+' : '−'}${ms(Math.abs(delta))})`;
    const rows = [[uiText('开始时间'), clock.format(row.startedAt * 1000), clock.format(other.startedAt * 1000)],
        [uiText('耗时'), ms(row.durationMs), timing],
        ...changes(row.query, other.query).map(([path, left, right]) => [uiText('查询') + path, left, right])];
    for (const [label, key] of [[uiText('请求'), 'requestBody'], [uiText('响应'), 'responseBody']]) {
        if (row[key].format === 'omitted' || other[key].format === 'omitted') {
            rows.push([label + uiText('正文'), row[key].format === 'omitted' ? uiText('未采集') : uiText('已采集'), other[key].format === 'omitted' ? uiText('未采集') : uiText('已采集')]);
        } else {
            const diff = changes(row[key].format === 'json' ? row[key].json : row[key].text,
                other[key].format === 'json' ? other[key].json : other[key].text);
            if (diff.length) rows.push(...diff.map(([path, left, right]) => [label + path, left, right]));
            else if (key === 'responseBody') rows.push([label + uiText('正文'), uiText('一致'), uiText('一致')]);
        }
    }
    for (const [field, left, right] of rows) {
        const tr = add(body, 'tr');
        add(tr, 'td', field, 'code');
        const style = ![uiText('耗时'), uiText('开始时间')].includes(field) && left !== right ? 'code changed' : 'code';
        add(tr, 'td', left, style);
        add(tr, 'td', right, style);
    }
}

function refreshNetworkControls() {
    const active = snapshot?.running && snapshot.state.active && !snapshot.stopping;
    const profiles = snapshot?.state.networkProfiles ?? {};
    const profile = byId('network-profile');
    if (!networkDirty) profile.value = profiles[networkTarget] ?? profiles['*'] ?? 'normal';
    byId('network-badge').textContent = active && Object.values(profiles).some(value => value !== 'normal') ? uiText('· 已启用') : '';
    byId('apply-network').disabled = !active;
    byId('network-device').disabled = !active;
    profile.disabled = !active;
}

async function openAndroidCertificateSettings(device) {
    if (!device?.avdName || openingAndroidCertificateSettings.has(device.avdName)) return;
    const key = device.udid;
    openingAndroidCertificateSettings.add(device.avdName);
    attemptedAndroidCertificateSettings.add(device.avdName);
    byId('tls-settings').open = true;
    byId('android-https-device').value = key;
    updateAndroidHTTPSControls();
    try {
        await rpc('prepareAndroidCertificate', {device: key});
        if (byId('android-https-device').value === key) {
            byId('android-https-status').textContent = uiText('在 Android 中打开更多安全和隐私设置 → 加密与凭据 → 安装证书 → CA 证书。确认后点击文件选择器左上角菜单，切到 Downloads 并选择 DeviceLoomAI-Capture.crt。');
        }
    } catch (error) { showError(error); }
    finally {
        openingAndroidCertificateSettings.delete(device.avdName);
        updateAndroidHTTPSControls();
    }
}

function updateAndroidCertificateNotice(devices) {
    const {running, stopping, automaticHTTPS, state} = snapshot;
    const android = running && !stopping ? devices.filter(device => device.avdName && device.state === 'active') : [];
    const readHTTPS = new Map();
    const readingDevices = new Set();
    for (const row of items) {
        if (row.kind !== 'http' || !row.url.startsWith('https://')) continue;
        const key = httpsKey(row);
        readHTTPS.set(key, Math.max(row.startedAt, readHTTPS.get(key) ?? 0));
        readingDevices.add(row.device);
    }
    const unresolved = items.filter(row => (readHTTPS.get(httpsKey(row)) ?? 0) < row.startedAt);
    const rejections = unresolved.filter(certificateFailure);
    const needsCertificate = android.filter(device => rejections.some(row => row.device === device.udid)
        || (isBuiltInAndroid(device) && !readingDevices.has(device.udid)
            && unresolved.some(row => row.device === device.udid && row.kind === 'tunnel' && row.diagnostic === 'auto_tls_passthrough')));
    const selectedDevice = byId('android-https-device').value;
    const target = needsCertificate.find(device => device.udid === selectedDevice) ?? needsCertificate[0];
    byId('android-trust-notice').hidden = !target;
    byId('android-trust-message').textContent = rejections.some(row => row.device === target?.udid)
        ? uiText('Android App 未接受调试证书。') : uiText('Android HTTPS 仍在加密透传。');
    byId('android-trust-action').onclick = () => void openAndroidCertificateSettings(target);
    const fresh = Date.now() / 1000 - 15;
    const automaticTarget = automaticHTTPS && needsCertificate.find(device => isBuiltInAndroid(device)
        && state.automaticHTTPS?.androidDisabled?.[device.udid] !== device.avdName
        && !attemptedAndroidCertificateSettings.has(device.avdName) && !readingDevices.has(device.udid)
        && rejections.some(row => row.device === device.udid && row.startedAt >= fresh));
    if (automaticTarget) void openAndroidCertificateSettings(automaticTarget);
}

function updateAndroidHTTPSControls() {
    const key = byId('android-https-device').value;
    const device = snapshot?.state.devices?.find(item => item.udid === key);
    const active = Boolean(device?.avdName && device.state === 'active' && snapshot.running && !snapshot.stopping);
    const automatic = active && snapshot.automaticHTTPS;
    const enabled = automatic && snapshot.state.automaticHTTPS?.androidDisabled?.[key] !== device.avdName;
    const button = byId('android-enable-https');
    button.textContent = enabled ? uiText('暂停此设备自动解密') : uiText('恢复此设备自动解密');
    button.disabled = !automatic;
    byId('android-certificate').disabled = !active || openingAndroidCertificateSettings.has(device.avdName);
    byId('android-retry-https').disabled = !automatic;
    const help = byId('android-https-status');
    if (help.dataset.device !== key || help.dataset.enabled !== String(enabled)) {
        help.dataset.device = key;
        help.dataset.enabled = String(enabled);
        help.textContent = enabled ? uiText('新 HTTPS 连接会自动尝试解密。安装或更新调试证书后，可重试先前失败的连接。') :
            uiText('此模拟器的自动解密已暂停。');
    }
    return enabled;
}

function renderCoverage(devices, running) {
    const list = byId('coverage-list');
    const totals = new Map();
    for (const row of items) {
        if (!totals.has(row.device)) totals.set(row.device, {api: 0, connections: 0, failed: 0, certificate: 0, latest: 0});
        const count = totals.get(row.device);
        if (isRequest(row)) count.api++;
        else count.connections++;
        if (failed(row)) count.failed++;
        if (certificateFailure(row)) count.certificate++;
        count.latest = Math.max(count.latest, row.startedAt);
    }
    const key = JSON.stringify([devices, running, [...totals]]);
    if (coverageSignature === key) return;
    coverageSignature = key;
    list.replaceChildren();
    const states = {active: uiText('代理已接入'), connecting: uiText('正在接入'), approval: uiText('等待系统授权'),
        blocked: uiText('代理未接入'), unavailable: uiText('当前无法接入'), stopped: uiText('模拟器已下线')};
    if (!devices.length) add(list, 'p', uiText('开启抓包后显示各模拟器的接入情况。'));
    for (const device of devices) {
        const row = add(list, 'div', '', 'coverage-row');
        const name = androidCaptureName(device);
        click(row, name, () => {
            byId('reset-filters').click();
            preferredDevice = device.udid;
            byId('device').value = device.udid;
            applyFilters();
        }).title = uiText('筛选 ') + name;
        const count = totals.get(device.udid);
        const checked = device.state === 'active' && device.check === 'passed' ? uiText('本地自检通过') : states[device.state];
        add(row, 'span', (running ? checked : uiText('会话已停止')) ?? uiText('等待接入'));
        const notes = count
            ? [uiText`${count.api} 条接口 · ${count.connections} 条连接 · ${count.failed} 条失败`, uiText('最近 ') + clock.format(count.latest * 1000)]
            : [uiText('尚无抓包记录')];
        if (!count?.api && count?.connections) notes.push(uiText('只收到连接记录'));
        if (device.message) notes.push(uiText(device.message));
        if (running && device.state === 'active' && device.check === 'failed') notes.push(uiText('代理已接入，自检未通过，正在重试。'));
        if (running && device.state === 'active' && device.platform === 'ios' && !count) notes.push(uiText('分流已就绪，等待 App 发出请求。'));
        if (count?.certificate) notes.push(uiText`${count.certificate} 条连接未接受调试证书`);
        if (snapshot?.state.iosCertificate?.[device.udid] === 'failed') notes.push(uiText('调试证书安装失败'));
        if (device.platform === 'android' && !count?.api) notes.push(uiText('仅采集经过 Android 系统代理的流量'));
        add(row, 'p', notes.join(' · '));
    }
}

function update(state) {
    const first = !snapshot;
    const sameSession = snapshot?.state.session === state.state.session;
    const previous = new Set(items.map(row => row.id));
    snapshot = state;
    items = state.items;
    if (batchSelection.size) {
        const present = new Set(items.map(row => row.id));
        batchSelection = new Set([...batchSelection].filter(id => present.has(id)));
        if (typeof showSelection === 'function') showSelection();
    }
    if (!first && !sameSession) {
        hostActivity.clear();
        expanded.clear();
        details.clear();
        networkDirty = false;
        visibleLimit = pageSize;
        if (typeof readCaptureMarks === 'function') void readCaptureMarks();
    }
    const devices = state.state.devices ?? [];
    const active = state.running && state.state.active;
    const api = items.filter(isRequest).length;
    const connections = items.length - api;
    const recording = state.preparing ? uiText('正在准备抓包组件') : state.stopping ? uiText('正在恢复设备代理') : active ? uiText('抓包中') : state.running ? uiText('正在连接模拟器') : uiText('已停止');
    const online = devices.filter(device => device.state !== 'stopped');
    const connected = online.filter(device => device.state === 'active').length;
    const summary = [recording, active ? connected + '/' + online.length + uiText(' 台代理已接入') : devices.length + uiText(' 台设备'),
        api + uiText(' 条接口'), connections + uiText(' 条连接'), items.filter(failed).length + uiText(' 条失败')];
    byId('summary').textContent = summary.join(' · ');
    renderCoverage(devices, active);
    byId('record').textContent = state.running ? uiText('停止') : items.length ? uiText('继续') : uiText('开始');
    byId('record').disabled = state.stopping || state.preparing;
    byId('close').textContent = state.running ? uiText('隐藏') : uiText('关闭');
    byId('close').setAttribute('aria-label', state.running ? uiText('隐藏抓包面板') : uiText('关闭抓包面板'));
    byId('close').title = state.running ? uiText('收起面板并继续抓包') : uiText('关闭面板并恢复设备工作台');
    byId('export').disabled = !items.length;
    byId('clear-requests').disabled = !items.length || state.stopping;
    byId('apply-tls').disabled = state.running && !active;
    if (!domainsInitialized) {
        byId('domains').value = state.configuredDomains ?? '';
        domainsInitialized = true;
    }
    const decrypt = state.state.decryptDomains ?? [];
    const decryptNow = JSON.stringify([decrypt, state.state.deviceDecryptDomains, state.state.iosCertificate]);
    if (decryptSignature !== decryptNow) {
        decryptSignature = decryptNow;
        byId('detail').dataset.selection = '';
    }
    const remembered = Object.keys(state.state.deviceDecryptDomains ?? {}).length;
    byId('tls-status').textContent = uiText(state.state.decryptError) || (decrypt.length || remembered
        ? uiText`已保存 ${decrypt.length} 个通用域名，${remembered} 台设备有专属域名。抓包时自动启用。`
        : uiText('调试域名会保存，下次抓包自动启用。'));
    const automatic = byId('auto-https');
    if (!automatic.disabled) automatic.checked = state.automaticHTTPS ?? true;
    byId('manual-tls').hidden = automatic.checked;
    const automaticScopes = state.state.automaticHTTPS;
    const learned = Object.values(automaticScopes?.remembered ?? {}).reduce((count, hosts) => count + hosts.length, 0);
    byId('auto-https-status').textContent = uiText(automaticScopes?.error) || (automatic.checked
        ? uiText`发现 HTTPS 连接时自动尝试解密，已记住 ${learned} 项。`
        : uiText('自动发现已关闭，手动指定的域名仍可解密。'));
    const routes = JSON.stringify(devices);
    if (routeSignature !== routes) {
        routeSignature = routes;
        byId('device').replaceChildren(new Option(uiText('全部设备'), ''), ...devices.map(d => new Option(androidCaptureName(d), d.udid)));
        if (devices.some(d => d.udid === preferredDevice)) byId('device').value = preferredDevice;
        const oldTrust = byId('trust-device').value;
        const ios = devices.filter(d => d.platform === 'ios' && d.state === 'active');
        byId('trust-device').replaceChildren(new Option(uiText('选择 iOS 模拟器'), ''), ...ios.map(d => new Option(d.name, d.udid)));
        if (ios.some(d => d.udid === oldTrust)) byId('trust-device').value = oldTrust;
        byId('ios-https-controls').hidden = !ios.length;
        byId('trust-status').hidden = !ios.length;
        const android = devices.filter(d => d.avdName && d.state === 'active');
        const androidSelect = byId('android-https-device');
        const androidPrevious = androidSelect.value;
        androidSelect.replaceChildren(...android.map(d => new Option(androidCaptureName(d), d.udid)));
        if (android.some(d => d.udid === androidPrevious)) androidSelect.value = androidPrevious;
        androidSelect.hidden = android.length === 1;
        const androidName = byId('android-https-name');
        androidName.hidden = android.length !== 1;
        androidName.textContent = android.length === 1 ? androidCaptureName(android[0]) : '';
        byId('android-https-controls').hidden = !android.length;
        byId('android-https-status').hidden = !android.length;
        const connectedDevices = devices.filter(d => d.state === 'active');
        byId('network-device').replaceChildren(new Option(uiText('全部模拟器'), '*'), ...connectedDevices.map(d => new Option(d.name, d.udid)));
        if (!connectedDevices.some(d => d.udid === networkTarget)) networkTarget = '*';
        byId('network-device').value = networkTarget;
    }
    byId('trust-ios').disabled = !byId('trust-device').value;
    updateAndroidHTTPSControls();
    const notices = [];
    const awaitingApproval = active && devices.some(device => device.state === 'approval');
    const blocked = active ? devices.filter(device => ['blocked', 'unavailable'].includes(device.state) || device.check === 'failed') : [];
    if (active) {
        if (awaitingApproval) notices.push(uiText('iOS 等待 macOS 首次授权，批准后自动接入。'));
        else if (devices.some(device => device.state === 'connecting')) notices.push(uiText('正在自动连接其余模拟器。'));
        for (const device of blocked) {
            const reason = device.message || (device.check === 'failed' ? '代理已接入，自检未通过，正在重试。' : '当前无法接入');
            notices.push(uiText`${androidCaptureName(device)} · ${uiText(reason)}`);
        }
        if (!api && connections && !blocked.length) notices.push(captureEmptyMessage(state, items, ''));
    }
    if (state.state.unrestored?.length) notices.push(uiText('仍有离线设备的网络设置待恢复。'));
    if (active && Object.values(state.state.iosCertificate ?? {}).includes('failed')) notices.push(uiText('部分模拟器证书安装失败，可在对应连接详情重试。'));
    byId('connection-status').hidden = !notices.length;
    byId('connection-note').textContent = notices.join(' ');
    byId('authorization').hidden = !awaitingApproval;
    byId('show-coverage').hidden = !blocked.length;
    showError(state.error);
    updateAndroidCertificateNotice(devices);
    if (first && state.showResponse && items.some(isRequest)) {
        const row = items.find(item => isRequest(item) && accepts(item));
        if (row) {
            selected = row.id;
            expanded.add(row.host);
            activeTab = 'response';
        }
    }
    const apiMethods = [...new Set(items.filter(isRequest).map(row => row.method))].sort();
    const method = byId('method');
    if ([...method.options].slice(1).map(option => option.value).join(',') !== apiMethods.join(',')) {
        const old = method.value;
        method.replaceChildren(new Option(uiText('方法'), ''), ...apiMethods.map(name => new Option(name, name)));
        if (old && apiMethods.includes(old)) method.value = old;
    }
    const now = performance.now();
    for (const [host, time] of hostActivity) {
        if (now - time >= pulseLength) hostActivity.delete(host);
    }
    if (!first && sameSession && state.running) {
        for (const row of items) {
            if (!previous.has(row.id) && isRequest(row) && accepts(row) && !hostActivity.has(row.host)) hostActivity.set(row.host, now);
        }
    }
    refreshNetworkControls();
    if (typeof updateWorkspaceState === 'function') updateWorkspaceState();
    renderList();
}

async function action(name, fields) {
    try { await rpc(name, fields); } catch (error) { showError(error); }
}

byId('search').oninput = applyFilters;
byId('more-results').onclick = () => { visibleLimit += pageSize; renderList(); };
byId('clear-requests').onclick = async () => {
    try {
        const result = await rpc('clearRequests');
        if (result) {
            visibleLimit = pageSize;
            if (typeof readCaptureMarks === 'function') void readCaptureMarks();
        }
    } catch (error) { showError(error); }
};
byId('device').onchange = event => { preferredDevice = event.currentTarget.value; applyFilters(); };
for (const id of ['kind', 'method', 'status']) byId(id).onchange = applyFilters;
byId('host-filter').onclick = () => { focusedHost = ''; applyFilters(); };
byId('reset-filters').onclick = () => {
    focusedHost = '';
    preferredDevice = '';
    for (const id of ['search', 'device', 'kind', 'method', 'status']) byId(id).value = '';
    byId('errors').setAttribute('aria-pressed', 'false');
    applyFilters();
};
function setTimeline(enabled) {
    if (enabled === timeline) return;
    timeline = enabled;
    byId('timeline').setAttribute('aria-pressed', String(enabled));
    byId('by-domain').setAttribute('aria-pressed', String(!enabled));
    const row = items.find(item => item.id === selected && accepts(item));
    if (row && !enabled) expanded.add(row.host);
    renderList();
    if (row) byId('requests').querySelector(`[data-request="${CSS.escape(row.id)}"]`)?.scrollIntoView({block: 'nearest'});
}
byId('timeline').onclick = () => setTimeline(true);
byId('by-domain').onclick = () => setTimeline(false);
byId('latest').onclick = () => {
    const row = items.find(item => isRequest(item) && accepts(item));
    if (row) revealRequest(row);
};

const splitter = byId('splitter');
function resizeList(value) {
    const percent = Math.max(25, Math.min(Math.round(value), 78));
    splitter.parentElement.style.setProperty('--list-size', percent + '%');
    splitter.setAttribute('aria-valuenow', String(percent));
}
splitter.onpointerdown = event => {
    if (event.button === 0) splitter.setPointerCapture(event.pointerId);
};
splitter.onpointermove = event => {
    if (!splitter.hasPointerCapture(event.pointerId)) return;
    const {top, height} = splitter.parentElement.getBoundingClientRect();
    resizeList((event.clientY - top) * 100 / height);
};
splitter.onkeydown = event => {
    const direction = {ArrowUp: -1, ArrowDown: 1}[event.key];
    if (direction) {
        event.preventDefault();
        resizeList(Number(splitter.getAttribute('aria-valuenow')) + direction * 3);
    }
};
byId('authorization').onclick = () => void action('showAuthorization');
byId('show-coverage').onclick = () => { byId('device-coverage').open = true; };
byId('network-device').onchange = event => {
    networkTarget = event.currentTarget.value;
    networkDirty = false;
    refreshNetworkControls();
};
byId('network-profile').onchange = () => { networkDirty = true; };
byId('apply-network').onclick = async () => {
    const control = byId('network-profile');
    try {
        await rpc('networkProfile', {device: networkTarget, profile: control.value});
        networkDirty = false;
        byId('network-status').textContent = uiText('已应用。对代理可读取的请求生效，停止抓包后恢复。');
    } catch (error) { showError(error); }
};
async function applyTLS() {
    try {
        await rpc('decryptDomains', {domains: byId('domains').value});
        byId('tls-status').textContent = snapshot?.running ? uiText('已保存，正在准备模拟器证书。新连接会使用最新设置。') : uiText('已保存，下次抓包生效。');
    } catch (error) {
        showError(error);
    }
}
byId('apply-tls').onclick = () => void applyTLS();
byId('auto-https').onchange = async event => {
    const control = event.currentTarget;
    control.disabled = true;
    try {
        await rpc('automaticHTTPS', {enabled: control.checked});
    } catch (error) {
        control.checked = snapshot?.automaticHTTPS ?? true;
        showError(error);
    } finally {
        byId('manual-tls').hidden = control.checked;
        control.disabled = false;
    }
};
byId('android-https-device').onchange = updateAndroidHTTPSControls;
byId('android-certificate').onclick = () => {
    const device = snapshot?.state.devices?.find(item => item.udid === byId('android-https-device').value);
    void openAndroidCertificateSettings(device);
};
byId('android-retry-https').onclick = async () => {
    try {
        await rpc('retryAndroidHTTPS', {device: byId('android-https-device').value});
        byId('android-https-status').textContent = uiText('等待 App 建立新的 HTTPS 连接。');
    } catch (error) { showError(error); }
};
byId('android-enable-https').onclick = async () => {
    const device = byId('android-https-device').value;
    const enabled = !updateAndroidHTTPSControls();
    try {
        await rpc('androidAutomaticHTTPS', {device, enabled});
        byId('android-https-status').textContent = enabled
            ? uiText('已恢复。新的 HTTPS 连接会自动尝试解密。') : uiText('已暂停此模拟器的自动解密。');
    } catch (error) { showError(error); }
};
byId('trust-device').onchange = () => { byId('trust-ios').disabled = !byId('trust-device').value; };
byId('trust-ios').onclick = async () => {
    const target = byId('trust-device').value;
    const label = byId('trust-device').selectedOptions[0]?.text;
    byId('trust-ios').disabled = true;
    try {
        await rpc('trustSimulator', {device: target});
        byId('trust-status').textContent = label + uiText(' 已安装调试证书，重新发起 HTTPS 请求即可验证。');
    } catch (error) {
        byId('trust-status').textContent = String(error);
    } finally {
        byId('trust-ios').disabled = !byId('trust-device').value;
    }
};
byId('errors').onclick = event => {
    const control = event.currentTarget;
    control.setAttribute('aria-pressed', String(control.getAttribute('aria-pressed') !== 'true'));
    applyFilters();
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
for (const id of ['close', 'ca']) byId(id).onclick = () => void action(id === 'ca' ? 'certificate' : id);

async function poll() {
    try {
        if ((!document.hidden && window.capturePanelVisible !== false) || !snapshot) {
            const state = await rpc('snapshot', {version: version ?? ''});
            if (state.items) {
                version = state.version;
                update(state);
            }
            if (activeTab === 'messages') void refreshMessages(messageView);
        }
    } catch (error) {
        showError(error);
    }
    setTimeout(poll, 800);
}
document.addEventListener('DOMContentLoaded', () => void poll(), {once: true});
