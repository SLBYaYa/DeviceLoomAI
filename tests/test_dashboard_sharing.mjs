import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {runInNewContext} from 'node:vm';

const script = readFileSync(new URL('../agent/web/dashboard.js', import.meta.url), 'utf8');
const tick = () => new Promise(resolve => setImmediate(resolve));

async function dashboard(active = true) {
    const fields = {};
    const field = id => fields[id] ??= {
        value: '', checked: false, disabled: false, hidden: false,
        classList: {toggle() {}}, setAttribute() {}, showModal() { this.open = true; },
        querySelectorAll: () => [], replaceChildren() {},
    };
    let serial = 0;
    const state = {url: active ? 'http://example.test/#initial' : null, control: false};
    const writes = [];
    async function fetch(path, {method, body}) {
        if (path === '/api/runs') return {ok:true, json:async () => []};
        assert.equal(path, '/api/lan');
        if (method !== 'GET') writes.push(method);
        if (method === 'DELETE') Object.assign(state, {url:null, control:false});
        if (method === 'POST') {
            if (state.url || state.fail) return {ok:false, status:400, json:async () => ({error:'Unavailable'})};
            Object.assign(state, {url:'http://example.test/#link' + ++serial, control:JSON.parse(body).control});
        }
        return {ok:true, json:async () => ({...state})};
    }
    runInNewContext(script, {
        URL, URLSearchParams, fetch, uiText:s => s, Option:class {}, setInterval() {},
        sessionStorage:{getItem:() => 'test'}, location:{search:'',hash:''}, window:{addEventListener() {}},
        document:{getElementById:field, documentElement:{lang:'en', dataset:{}}, body:{dataset:{}}, addEventListener() {}},
    });
    await tick();
    fields.lan.onclick();
    await tick();
    return {fields, state, writes};
}

test('the host can enable and revoke control while sharing, issuing a fresh link each time', async () => {
    const {fields, state, writes} = await dashboard();
    const toggle = fields.lanControl;
    for (const control of [true, false]) {
        assert.equal(toggle.disabled, false);
        const before = fields.lanLink.value;
        toggle.checked = control;
        const pending = toggle.onchange();
        assert.equal(fields.lanCopy.disabled, true);
        await pending;
        assert.equal(state.control, control);
        assert.equal(toggle.checked, control);
        assert.notEqual(fields.lanLink.value, before);
        assert.equal(fields.lanLink.value, state.url.replace('/#', '/?lang=en#'));
        assert.equal(fields.lanCopy.disabled, false);
        assert.equal(fields.lanNotice.hidden, false);
    }
    assert.deepEqual(writes, ['DELETE','POST','DELETE','POST']);
});

test('choosing control before starting does not start sharing by itself', async () => {
    const {fields, state, writes} = await dashboard(false);
    fields.lanControl.checked = true;
    await fields.lanControl.onchange();
    assert.deepEqual(writes, []);
    await fields.lanStart.onclick();
    assert.equal(state.control, true);
    await fields.lanStop.onclick();
    assert.equal(fields.lanControl.checked, false);
    assert.equal(fields.lanLink.value, '');
});

test('if renewing the link fails, the dialog reflects the actual stopped state', async () => {
    const {fields, state} = await dashboard();
    state.fail = true;
    fields.lanControl.checked = true;
    await fields.lanControl.onchange();
    assert.equal(fields.lanControl.checked, false);
    assert.equal(fields.lanControl.disabled, false);
    assert.equal(fields.lanLink.value, '');
    assert.equal(fields.lanActive.hidden, true);
    assert.equal(fields.lanStart.hidden, false);
    assert.match(fields.lanNotice.textContent, /Unavailable/);
});

test('an outdated dialog does not restart a share stopped in another tab', async () => {
    const {fields, state, writes} = await dashboard();
    state.url = null;
    fields.lanControl.checked = true;
    await fields.lanControl.onchange();
    assert.deepEqual(writes, []);
    assert.equal(fields.lanControl.checked, false);
    assert.equal(fields.lanStart.hidden, false);
    assert.equal(fields.lanNotice.hidden, false);
});
