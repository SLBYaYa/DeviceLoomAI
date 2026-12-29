'use strict';

const workspaceRequest = (command, fields = {}) => rpc('workspace', {command, ...fields});
const workspaceDialog = byId('workspace-dialog');
const workspaceBody = byId('workspace-body');
let selectionAnchor;
let workspaceGeneration = 0;
let requestPresets = {};

function openWorkspace(title, {preserve = false} = {}) {
    if (!preserve) workspaceGeneration++;
    byId('workspace-title').textContent = title;
    workspaceBody.replaceChildren();
    if (!workspaceDialog.open) workspaceDialog.showModal();
    workspaceDialog.scrollTop = 0;
    return workspaceBody;
}

workspaceDialog.onclose = () => { workspaceGeneration++; };
byId('workspace-close').onclick = () => workspaceDialog.close();

function dialogAction(parent, label, operation, status) {
    const button = click(parent, label, async () => {
        button.disabled = true;
        try { await operation(); }
        catch (error) { if (status) status.textContent = uiText(error?.message ?? String(error)); else showError(uiText(error?.message ?? String(error))); }
        finally { button.disabled = false; }
    });
    return button;
}

function labeled(parent, title, tag = 'input', value = '') {
    const label = add(parent, 'label', title);
    const field = add(label, tag);
    if (value) field.value = value;
    return field;
}

function showSelection() {
    byId('batch-bar').hidden = !batchSelection.size;
    byId('batch-count').textContent = uiText`选中 ${batchSelection.size} 条请求`;
    for (const tr of byId('requests').querySelectorAll('[data-request]')) {
        tr.dataset.batch = String(batchSelection.has(tr.dataset.request));
    }
}

function selectCaptureRow(row, range) {
    const ordered = [...byId('requests').querySelectorAll('tbody:not([hidden]) [data-request]')].map(entry => entry.dataset.request);
    const a = ordered.indexOf(selectionAnchor), b = ordered.indexOf(row.id);
    if (range && a >= 0 && b >= 0) {
        for (const id of ordered.slice(Math.min(a, b), Math.max(a, b) + 1)) batchSelection.add(id);
    } else if (batchSelection.has(row.id)) batchSelection.delete(row.id);
    else batchSelection.add(row.id);
    selectionAnchor = row.id;
    showSelection();
}

function applyMarks(marks) {
    requestMarks = marks;
    listSignature = undefined;
    renderList();
}

async function readCaptureMarks() {
    batchSelection.clear();
    showSelection();
    try { applyMarks(await workspaceRequest('marks')); }
    catch (error) { if (items.length) showError(uiText(error?.message ?? String(error))); }
}

function ranges(parent, actionForRange) {
    const buttons = add(parent, 'div', '', 'dialog-actions');
    dialogAction(buttons, uiText('全部保留的请求'), () => actionForRange());
    const matches = items.filter(accepts).map(row => row.id);
    dialogAction(buttons, uiText('当前筛选结果'), () => actionForRange(matches)).disabled = !matches.length;
    dialogAction(buttons, uiText('已选请求'), () => actionForRange([...batchSelection])).disabled = !batchSelection.size;
}

function showExport() {
    const view = openWorkspace(uiText('导出 HAR'));
    ranges(view, async ids => { if (await rpc('export', {ids})) workspaceDialog.close(); });
}

byId('export').onclick = showExport;
byId('batch-export').onclick = () => void action('export', {ids: [...batchSelection]});
byId('batch-clear').onclick = () => { batchSelection.clear(); showSelection(); };

async function copyRequestFormat(row, format) {
    const generation = workspaceGeneration;
    const label = {curl: 'cURL', fetch: 'Fetch', python: 'Python', swift: 'Swift'}[format];
    try {
        const output = await workspaceRequest('snippets', {id: row.id});
        if (generation !== workspaceGeneration) return;
        if (!output[format]) throw new Error(uiText('当前请求无法用此格式表达。'));
        if (!output.warnings.length) {
            await rpc('copyText', {text: output[format]});
            const status = workspaceDialog.open ? workspaceBody.querySelector('.dialog-status') : null;
            if (status) status.textContent = uiText`已复制 ${label}。`;
            const button = [...byId('detail').querySelectorAll('button')].find(control => control.textContent === uiText('复制 cURL'));
            if (button && format === 'curl') {
                button.textContent = uiText('已复制 cURL');
                setTimeout(() => { button.textContent = uiText('复制 cURL'); }, 1200);
            }
            return;
        }
        const view = openWorkspace(uiText`复制 ${label}`);
        for (const warning of output.warnings) add(view, 'p', uiText(warning));
        add(view, 'pre', output[format]);
        dialogAction(view, uiText('复制'), async () => {
            await rpc('copyText', {text: output[format]});
            workspaceDialog.close();
        });
    } catch (error) { showError(uiText(error?.message ?? String(error))); }
}

function showRequestActions(row) {
    const view = openWorkspace(uiText('请求操作'));
    add(view, 'p', `${row.method} ${row.host}${row.path}`, 'code');
    const tools = add(view, 'div', '', 'dialog-actions');
    const status = add(view, 'p', '', 'dialog-status');
    if (isRequest(row)) {
        click(tools, uiText('复制 cURL'), () => void copyRequestFormat(row, 'curl'));
        click(tools, uiText('复制 Fetch'), () => void copyRequestFormat(row, 'fetch'));
        click(tools, uiText('复制 Swift'), () => void copyRequestFormat(row, 'swift'));
        click(tools, uiText('复制 Python'), () => void copyRequestFormat(row, 'python'));
        dialogAction(tools, uiText('复制请求头'), async () => {
            const detail = await readDetail(row);
            const text = detail.requestHeaders.map(header => `${header.name}: ${header.value}`).join('\n');
            if (text) { await rpc('copyText', {text}); status.textContent = uiText('已复制请求头。'); }
        }, status);
        dialogAction(tools, uiText('在 Mac 编辑并发送'), async () => {
            const generation = workspaceGeneration;
            const [draft, original] = await Promise.all([workspaceRequest('snippets', {id: row.id}), readDetail(row)]);
            if (generation === workspaceGeneration) showComposer({...draft, original});
        }, status);
        if (typeof showRuleEditor === 'function') click(tools, uiText('从此接口创建规则'), () => showRuleEditor(row));
        dialogAction(tools, uiText('关联到问题标注'), () => showIssueLink(row), status);
    }
    dialogAction(tools, uiText('导出这条请求'), () => rpc('export', {ids: [row.id]}), status);
    dialogAction(tools, requestMarks[row.id]?.pinned ? uiText('取消固定') : uiText('固定请求'), async () => {
        const changes = await workspaceRequest('mark', {ids: [row.id], pinned: !requestMarks[row.id]?.pinned});
        applyMarks(changes);
        workspaceDialog.close();
    }, status);
    click(tools, uiText('只看此域名'), () => { workspaceDialog.close(); focusedHost = row.host; applyFilters(); });
    const note = labeled(view, uiText('备注'), 'textarea', requestMarks[row.id]?.note);
    note.maxLength = 1000;
    dialogAction(view, uiText('保存备注'), async () => {
        applyMarks(await workspaceRequest('mark', {ids: [row.id], note: note.value}));
        workspaceDialog.close();
    }, status);
}

async function showIssueLink(row) {
    const view = openWorkspace(uiText('关联到问题标注'));
    const status = add(view, 'p', '', 'dialog-status');
    try {
        const issues = await workspaceRequest('nearbyIssues', {device: row.device});
        if (!view.isConnected || byId('workspace-title').textContent !== uiText('关联到问题标注')) return;
        if (!issues.length) add(view, 'p', uiText('这台设备还没有问题标注。'), 'empty');
        for (const issue of issues) {
            dialogAction(view, issue.issue_number ? `#${issue.issue_number} · ${issue.note}` : issue.note, async () => {
                await workspaceRequest('linkIssue', {id: row.id, issue: issue.id});
                status.textContent = uiText('已关联。以后领取此问题时会附带此请求。');
            }, status);
        }
    } catch (error) { status.textContent = uiText(error?.message ?? String(error)); }
}

function showComposer(draft = {}) {
    const view = openWorkspace(uiText('请求编辑器 · 从 Mac 发送'));
    const methods = add(view, 'div', '', 'editor-line');
    const method = labeled(methods, uiText('方法'), 'input', draft.method || 'GET');
    method.size = 8;
    const url = labeled(methods, 'URL', 'input', draft.url);
    url.placeholder = 'https://api.example.com/resource';
    url.parentElement.classList.add('grow');
    const headers = labeled(view, uiText('请求头，每行一项'), 'textarea', draft.headers?.map(h => `${h.name}: ${h.value}`).join('\n'));
    const body = labeled(view, uiText('正文'), 'textarea', draft.body);
    const buttons = add(view, 'div', '', 'dialog-actions');
    const status = add(view, 'p', (draft.warnings ?? []).map(warning => uiText(warning)).join(' '), 'dialog-status');
    const result = add(view, 'div');
    const send = dialogAction(buttons, uiText('发送'), async () => {
        status.textContent = uiText('正在从 Mac 发送…');
        result.replaceChildren();
        const response = await workspaceRequest('send', {method: method.value.trim(), url: url.value.trim(), headers: headers.value, body: body.value});
        status.textContent = `HTTP ${response.status} · ${ms(response.durationMs)}`;
        fields(result, uiText('响应头'), response.headers);
        payload(result, response.body, '');
        if (draft.original) {
            const before = draft.original;
            add(result, 'h3', uiText('与原响应对比'));
            facts(result, [[uiText('状态码'), `${before.status} → ${response.status}`], [uiText('耗时'), `${ms(before.durationMs)} → ${ms(response.durationMs)}`]]);
            const headers = entries => Object.fromEntries(entries.map(item => [item.name, item.value]));
            const difference = changes(headers(before.responseHeaders), headers(response.headers)).map(row => [uiText('响应头') + row[0], row[1], row[2]]);
            if ([before.responseBody, response.body].every(item => item.format !== 'omitted')) {
                difference.push(...changes(before.responseBody.json ?? before.responseBody.text, response.body.json ?? response.body.text)
                    .map(row => [uiText('正文') + row[0], row[1], row[2]]));
            } else add(result, 'p', uiText('一侧正文不可读取，正文比较已跳过。'), 'muted');
            if (!difference.length) add(result, 'p', uiText('已比较的字段没有变化。'), 'muted');
            else {
                const table = add(result, 'table', '', 'diff');
                const head = add(add(table, 'thead'), 'tr');
                for (const column of [uiText('字段'), uiText('原响应'), uiText('本次响应')]) add(head, 'th', column);
                const rows = add(table, 'tbody');
                for (const values of difference.slice(0, 50)) {
                    const tr = add(rows, 'tr');
                    for (const value of values) add(tr, 'td', value.length > 1024 ? value.slice(0, 1024) + '…' : value, 'code');
                }
            }
        }
    }, status);
    send.title = uiText('从 Mac 发送一次，结果显示在此窗口');
    click(buttons, uiText('导入 cURL'), () => {
        const importer = openWorkspace(uiText('导入 cURL'));
        const value = labeled(importer, uiText('粘贴 cURL 命令'), 'textarea');
        const message = add(importer, 'p', '', 'dialog-status');
        dialogAction(importer, uiText('打开草稿'), async () => showComposer(await workspaceRequest('importCurl', {text: value.value})), message);
    });
}

function showSaveSession() {
    const view = openWorkspace(uiText('保存抓包会话'));
    const name = labeled(view, uiText('会话名称'), 'input', uiText('抓包 ') + new Date().toLocaleString(document.documentElement.lang));
    name.maxLength = 120;
    const status = add(view, 'p', '', 'dialog-status');
    ranges(view, async ids => {
        try {
            await workspaceRequest('saveSession', {name: name.value, ids});
            await showSessions();
        } catch (error) { status.textContent = uiText(error?.message ?? String(error)); }
    });
}

async function showSessions() {
    const view = openWorkspace(uiText('抓包会话'));
    const generation = workspaceGeneration;
    const tools = add(view, 'div', '', 'dialog-actions');
    const status = add(view, 'p', '', 'dialog-status');
    click(tools, uiText('保存当前会话'), showSaveSession).disabled = !items.length;
    dialogAction(tools, uiText('导入 HAR'), async () => { if (await rpc('importHAR')) await showSessions(); }, status);
    try {
        const saved = await workspaceRequest('sessions');
        if (generation !== workspaceGeneration) return;
        click(tools, uiText('对比会话'), () => showBatchCompare(saved)).disabled = !saved.length;
        if (!saved.length) add(view, 'p', uiText('还没有保存的会话。'), 'empty');
        for (const session of saved) {
            const line = add(view, 'div', '', 'archive-row');
            dialogAction(line, session.name, () => showSavedSession(session), status);
            add(line, 'span', uiText` ${session.count} 条 · ${session.devices.length} 台设备 · ${new Date(session.createdAt * 1000).toLocaleString(document.documentElement.lang)}`, 'muted');
        }
    } catch (error) { status.textContent = uiText(error?.message ?? String(error)); }
}

async function showSavedSession(session) {
    const view = openWorkspace(session.name);
    const generation = workspaceGeneration;
    const tools = add(view, 'div', '', 'dialog-actions');
    click(tools, uiText('返回会话列表'), () => void showSessions());
    const status = add(view, 'p', '', 'dialog-status');
    dialogAction(tools, uiText('导出会话 HAR'), () => rpc('export', {session: session.id}), status);
    const search = labeled(view, uiText('搜索已保存请求'), 'input');
    const list = add(view, 'div', '', 'archive-results');
    try {
        const rows = await workspaceRequest('sessionRows', {session: session.id});
        if (generation !== workspaceGeneration) return;
        function render() {
            list.replaceChildren();
            const matches = rows.filter(row => `${row.method} ${row.url} ${row.mark?.note || ''}`.toLowerCase().includes(search.value.trim().toLowerCase()));
            add(list, 'p', uiText`显示 ${Math.min(matches.length, 100)} / ${matches.length} 条`, 'muted');
            for (const row of matches.slice(0, 100)) {
                const entry = add(list, 'details');
                add(entry, 'summary', [row.status, row.method, row.url, row.deviceName].join(' · '));
                if (row.mark?.note) add(entry, 'p', row.mark.note, 'muted');
                entry.ontoggle = async () => {
                    if (!entry.open || entry.dataset.loaded) return;
                    entry.dataset.loaded = 'true';
                    try {
                        const detail = await workspaceRequest('sessionDetail', {session: session.id, id: row.id});
                        fields(entry, uiText('请求头'), detail.requestHeaders);
                        payload(entry, detail.requestBody, detail.requestMediaType);
                        fields(entry, uiText('响应头'), detail.responseHeaders);
                        payload(entry, detail.responseBody, detail.responseMediaType);
                    } catch (error) { add(entry, 'p', uiText(error?.message ?? String(error)), 'dialog-status'); }
                };
            }
        }
        search.oninput = render;
        render();
    } catch (error) { status.textContent = uiText(error?.message ?? String(error)); }
}

function showBatchCompare(saved) {
    const view = openWorkspace(uiText('批量对比请求'));
    const choices = add(view, 'div', '', 'editor-line');
    function side(title, index) {
        const section = add(choices, 'div', '', 'grow');
        const session = labeled(section, title, 'select');
        session.append(...saved.map(entry => new Option(entry.name, entry.id)));
        session.selectedIndex = index;
        const device = labeled(section, uiText('设备'), 'select');
        function deviceOptions() {
            const archive = saved.find(entry => entry.id === session.value);
            device.replaceChildren(new Option(uiText('全部设备'), ''), ...archive.devices.map(item => new Option(item.name, item.id)));
        }
        session.onchange = deviceOptions;
        deviceOptions();
        return {session, device};
    }
    const left = side(uiText('基线会话'), Math.min(1, saved.length - 1));
    const right = side(uiText('对照会话'), 0);
    const ignored = labeled(view, uiText('忽略字段，多个字段用逗号分隔'), 'input');
    ignored.placeholder = uiText('例如 requestId, timestamp');
    const actions = add(view, 'div', '', 'dialog-actions');
    const status = add(view, 'p', '', 'dialog-status');
    const report = add(view, 'div', '', 'batch-report');
    dialogAction(actions, uiText('比较'), async () => {
        const data = await workspaceRequest('compareSessions', {left: left.session.value, right: right.session.value,
            leftDevice: left.device.value, rightDevice: right.device.value,
            ignored: ignored.value.split(',').map(word => word.trim()).filter(Boolean)});
        report.replaceChildren();
        const counters = add(report, 'p', '', 'report-summary');
        for (const [name, key] of [[uiText('配对'), 'matched'], [uiText('新增'), 'added'], [uiText('缺失'), 'missing'], [uiText('变化'), 'changed'], [uiText('变慢'), 'slow']]) {
            add(counters, 'span', `${name} ${data.summary[key]}`);
        }
        byCopy.disabled = false;
        byCopy.onclick = () => void action('copyText', {text: JSON.stringify(data, null, 2)});
        if (!data.endpoints.length) add(report, 'p', uiText('没有发现接口差异。'), 'empty');
        for (const row of data.endpoints) {
            const entry = add(report, 'details', '', 'archive-row');
            add(entry, 'summary', uiText`${row.method} ${row.host}${row.path}${row.operation ? ' · ' + row.operation : ''} · ${row.leftCount} → ${row.rightCount} 次`);
            for (const pair of row.changes) {
                add(entry, 'p', `HTTP ${pair.left.status} → ${pair.right.status} · ${ms(pair.left.durationMs)} → ${ms(pair.right.durationMs)}`);
                if (pair.fieldCount || pair.availabilityChanged.length) add(entry, 'pre', JSON.stringify({fields: pair.fields, unavailable: pair.availabilityChanged}, null, 2));
            }
        }
        if (data.endpointCount > data.endpoints.length) add(report, 'p', uiText`展示前 ${data.endpoints.length} 个差异接口。`, 'muted');
    }, status);
    const byCopy = click(actions, uiText('复制 JSON 报告'), () => {});
    byCopy.disabled = true;
}

function renderRequestPerformance(parent, row) {
    const parts = [[uiText('收请求'), row.timings.receiveRequestMs], [uiText('等待响应'), row.timings.awaitResponseMs], [uiText('收响应'), row.timings.receiveResponseMs]];
    const total = parts.reduce((sum, entry) => sum + (entry[1] || 0), 0);
    if (!total) return;
    add(parent, 'h3', uiText('耗时分布'));
    const chart = add(parent, 'div', '', 'timing-waterfall');
    for (const [name, value] of parts) {
        add(chart, 'span', name);
        const meter = add(chart, 'meter');
        meter.max = total;
        meter.value = value || 0;
        meter.setAttribute('aria-label', name + ' ' + ms(value));
        add(chart, 'span', ms(value), 'code');
    }
}

async function showPerformance() {
    const view = openWorkspace(uiText('接口耗时排行'));
    const generation = workspaceGeneration;
    const status = add(view, 'p', uiText('正在计算当前筛选结果…'), 'dialog-status');
    try {
        const data = await workspaceRequest('performance', {ids: items.filter(accepts).map(row => row.id)});
        if (generation !== workspaceGeneration) return;
        status.textContent = uiText`按 P95 排序，显示 ${data.endpoints.length} / ${data.total} 个设备接口组合`;
        const table = add(view, 'table');
        const header = add(add(table, 'thead'), 'tr');
        for (const name of [uiText('接口 / 设备'), uiText('次数'), uiText('失败'), 'P95', uiText('最慢')]) add(header, 'th', name);
        const rows = add(table, 'tbody');
        for (const item of data.endpoints) {
            const tr = add(rows, 'tr');
            add(tr, 'td', `${item.method} ${item.host}${item.path} · ${item.device}`, 'code archive-row');
            add(tr, 'td', String(item.count));
            add(tr, 'td', String(item.failures));
            add(tr, 'td', ms(item.p95Ms));
            add(tr, 'td', ms(item.maxMs));
        }
    } catch (error) { status.textContent = uiText(error?.message ?? String(error)); }
}

async function showFilters() {
    const view = openWorkspace(uiText('筛选预设'));
    const generation = workspaceGeneration;
    const status = add(view, 'p', '', 'dialog-status');
    const name = labeled(view, uiText('预设名称'), 'input');
    const current = () => Object.fromEntries(['search', 'device', 'kind', 'method', 'status'].map(id => [id, byId(id).value]).concat(
        [['host', focusedHost], ['errors', byId('errors').getAttribute('aria-pressed')]]));
    const list = add(view, 'div');
    function present() {
        list.replaceChildren();
        for (const [key, settings] of Object.entries(requestPresets)) {
            const line = add(list, 'div', '', 'dialog-actions archive-row');
            click(line, key, () => {
                for (const id of ['search', 'device', 'kind', 'method', 'status']) {
                    const field = byId(id);
                    field.value = settings[id] || '';
                    if (field.tagName === 'SELECT' && field.selectedIndex < 0) field.value = '';
                }
                preferredDevice = byId('device').value;
                focusedHost = settings.host || '';
                byId('errors').setAttribute('aria-pressed', String(settings.errors === 'true'));
                applyFilters();
                workspaceDialog.close();
            });
            dialogAction(line, uiText('移除预设'), async () => {
                requestPresets = await workspaceRequest('savePreset', {name: key, remove: true});
                present();
            }, status);
        }
    }
    dialogAction(view, uiText('保存当前筛选'), async () => {
        requestPresets = await workspaceRequest('savePreset', {name: name.value, filters: current()});
        name.value = '';
        present();
    }, status);
    try {
        requestPresets = await workspaceRequest('presets');
        if (generation === workspaceGeneration) present();
    } catch (error) { status.textContent = uiText(error?.message ?? String(error)); }
}

const ruleLabels = {mock: uiText('本地响应'), delay: uiText('增加延迟'), requestPause: uiText('请求断点'), responsePause: uiText('响应断点')};

function responseFields(parent, defaults = {}) {
    const line = add(parent, 'div', '', 'editor-line');
    const status = labeled(line, uiText('状态码'), 'input', String(defaults.status || 200));
    status.type = 'number';
    status.min = 200;
    status.max = 599;
    const media = labeled(line, 'Content-Type', 'input', 'application/json');
    media.parentElement.classList.add('grow');
    const body = labeled(parent, uiText('本地响应正文'), 'textarea', defaults.body || '');
    dialogAction(parent, uiText('打开本地文件'), async () => {
        const text = await rpc('openFixture');
        if (typeof text === 'string') body.value = text;
    });
    return () => ({status: Number(status.value), media: media.value, body: body.value});
}

function showRuleEditor(initial = {}) {
    const view = openWorkspace(uiText('本地响应与断点'));
    const status = add(view, 'p', '', 'dialog-status');
    const connected = (snapshot?.state.devices ?? []).filter(device => device.state === 'active');
    if (!snapshot?.running || !connected.length) {
        status.textContent = uiText('开始抓包并接入设备后，即可添加调试规则。');
        return;
    }
    const existing = add(view, 'div');
    const heading = add(view, 'div', '', 'editor-line');
    const device = labeled(heading, uiText('模拟器'), 'select');
    device.append(...connected.map(item => new Option(item.name, item.udid)));
    if (connected.some(item => item.udid === initial.device)) device.value = initial.device;
    const kind = labeled(heading, uiText('操作'), 'select');
    kind.append(...Object.entries(ruleLabels).map(([value, title]) => new Option(title, value)));
    const endpoint = add(view, 'div', '', 'editor-line');
    const method = labeled(endpoint, uiText('HTTP 方法'), 'input', initial.method || 'GET');
    method.size = 8;
    const host = labeled(endpoint, uiText('域名'), 'input', initial.host);
    host.parentElement.classList.add('grow');
    const path = labeled(view, uiText('路径'), 'input', initial.path || '/');
    const fixture = add(view, 'div', '', 'dialog-body');
    const response = responseFields(fixture);
    const delay = labeled(view, uiText('额外延迟（毫秒）'), 'input', '500');
    delay.type = 'number';
    delay.parentElement.hidden = true;
    kind.onchange = () => {
        fixture.hidden = kind.value !== 'mock';
        delay.parentElement.hidden = kind.value !== 'delay';
    };
    function present(rules) {
        existing.replaceChildren();
        for (const rule of rules) {
            const line = add(existing, 'div', '', 'dialog-actions archive-row');
            add(line, 'span', `${ruleLabels[rule.kind]} · ${rule.method} ${rule.host}${rule.path}`, 'code');
            dialogAction(line, uiText('移除'), async () => present((await rpc('captureRule', {remove: rule.id})).rules), status);
        }
    }
    present(snapshot.state.debugRules ?? []);
    dialogAction(view, uiText('添加规则'), async () => {
        const rule = {device: device.value, kind: kind.value, method: method.value.trim(), host: host.value, path: path.value,
            ...response(), delayMs: Number(delay.value)};
        present((await rpc('captureRule', {rule})).rules);
        status.textContent = uiText('已保存到本次抓包。匹配设备、域名、方法和路径时生效。');
    }, status);
}

function showBreakpoints() {
    const view = openWorkspace(uiText('等待处理的断点'));
    const pending = snapshot?.state.breakpoints ?? [];
    if (!pending.length) add(view, 'p', uiText('当前没有暂停的请求。'), 'empty');
    for (const pause of pending) {
        const block = add(view, 'div', '', 'archive-row');
        add(block, 'p', `${pause.device} · ${pause.stage === 'request' ? uiText('请求') : uiText('响应')} · ${pause.method} ${pause.url}`, 'code');
        const buttons = add(block, 'div', '', 'dialog-actions');
        const status = add(block, 'p', uiText('30 秒内未处理会自动放行。'), 'dialog-status');
        if (pause.preview) add(block, 'pre', pause.preview);
        for (const [label, decision] of [[uiText('放行'), 'continue'], [uiText('返回 503'), 'reject']]) {
            dialogAction(buttons, label, async () => {
                await rpc('resolveBreakpoint', {id: pause.id, decision});
                block.remove();
            }, status);
        }
        click(buttons, uiText('替换响应…'), () => {
            const editor = openWorkspace(uiText('返回本地响应'));
            const response = responseFields(editor);
            const output = add(editor, 'p', '', 'dialog-status');
            dialogAction(editor, uiText('返回给模拟器'), async () => {
                await rpc('resolveBreakpoint', {id: pause.id, decision: 'mock', ...response()});
                workspaceDialog.close();
            }, output);
        });
        if (pause.stage === 'request') click(buttons, uiText('修改请求正文…'), () => {
            const editor = openWorkspace(uiText('修改请求正文'));
            const media = labeled(editor, 'Content-Type', 'input', pause.media || 'application/json');
            const body = labeled(editor, uiText('新正文'), 'textarea', pause.preview.includes('[redacted]') ? '' : pause.preview);
            const status = add(editor, 'p', '', 'dialog-status');
            dialogAction(editor, uiText('修改并放行'), async () => {
                await rpc('resolveBreakpoint', {id: pause.id, decision: 'editRequest', body: body.value, media: media.value});
                workspaceDialog.close();
            }, status);
        });
    }
}

function updateWorkspaceState() {
    const pending = snapshot?.state.breakpoints?.length || 0;
    byId('paused').hidden = !pending;
    byId('paused').textContent = uiText`断点 (${pending})`;
}

function showWorkspaceTools() {
    const view = openWorkspace(uiText('会话与调试工具'));
    const tools = add(view, 'div', '', 'dialog-actions');
    click(tools, uiText('抓包会话'), () => void showSessions());
    click(tools, uiText('请求编辑器'), () => showComposer());
    click(tools, uiText('本地响应与断点'), () => showRuleEditor());
    click(tools, uiText('筛选预设'), () => void showFilters());
    click(tools, uiText('接口耗时排行'), () => void showPerformance()).disabled = !items.length;
    click(tools, uiText('全选当前结果'), () => {
        batchSelection = new Set(items.filter(accepts).map(row => row.id));
        showSelection();
        workspaceDialog.close();
    }).disabled = !items.length;
    const status = add(view, 'p', '', 'dialog-status');
    for (const [label, pinned] of [[uiText('固定选中请求'), true], [uiText('取消选中请求固定'), false]]) {
        dialogAction(tools, label, async () => {
            applyMarks(await workspaceRequest('mark', {ids: [...batchSelection], pinned}));
            status.textContent = uiText`已处理 ${batchSelection.size} 条请求。`;
        }, status).disabled = !batchSelection.size;
    }
}

byId('workspace').onclick = showWorkspaceTools;
byId('paused').onclick = showBreakpoints;
void readCaptureMarks();
