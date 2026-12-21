import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {createContext, runInContext} from 'node:vm';

const script = readFileSync(new URL('../agent/web/capture/capture.js', import.meta.url), 'utf8');

function panel() {
    const controls = new Map();
    const context = createContext({
        uiText: value => value,
        matchMedia: () => ({}),
        document: {
            documentElement: {lang: 'zh'},
            addEventListener() {},
            getElementById(id) {
                if (!controls.has(id)) controls.set(id, {addEventListener() {}});
                return controls.get(id);
            },
        },
    });
    runInContext(script, context);
    return source => runInContext(source, context);
}

test('the default comparison pairs the nearest request per device', () => {
    const evaluate = panel();
    const choice = evaluate(`
        const base = {id: 'base', host: 'example.test', method: 'GET', path: '/items', startedAt: 100,
                      kind: 'http', device: 'ios'};
        items = [{...base, id: 'newest', device: 'android', startedAt: 160},
                 {...base, id: 'closest', device: 'android', startedAt: 98},
                 {...base, id: 'different', device: 'android', path: '/other'}];
        comparisonChoices(base)[0].id;
    `);
    assert.equal(choice, 'closest');
});

test('an empty Android interface list explains a rejected certificate', () => {
    const evaluate = panel();
    const message = evaluate(`captureEmptyMessage({running: true, state: {active: true, devices: [
        {udid: 'android', state: 'active', check: 'passed'}]}},
        [{device: 'android', kind: 'tls_error', diagnostic: 'client_certificate'}], 'android')`);
    assert.match(message, /未接受调试证书/);
});

test('an empty filtered list reports the selected device proxy conflict', () => {
    const evaluate = panel();
    const message = evaluate(`captureEmptyMessage({running: true, state: {active: true, devices: [
        {udid: 'android', state: 'blocked', message: '设备已有代理设置'}, {udid: 'ios', state: 'active'}]}}, [], 'android')`);
    assert.equal(message, '设备已有代理设置');
});

test('empty capture states distinguish waiting from a visible TLS tunnel or failed self-check', () => {
    const evaluate = panel();
    evaluate(`const state = {running: true, state: {active: true, devices: [
        {udid: 'android', state: 'active', check: 'passed', platform: 'android'},
        {udid: 'ios', state: 'active', platform: 'ios'}]}};`);
    assert.match(evaluate("captureEmptyMessage(state, [], 'ios')"), /分流已就绪/);
    assert.match(evaluate("captureEmptyMessage(state, [{device: 'android', kind: 'tunnel'}], 'android')"), /已看到 TLS 连接/);
    assert.match(evaluate("captureEmptyMessage(state, [{device: 'android', kind: 'error', diagnostic: 'refused', statusText: '上游拒绝连接'}], 'android')"), /上游拒绝连接/);
    assert.match(evaluate("state.state.devices[0].check = 'failed'; captureEmptyMessage(state, [], 'android')"), /自检未通过/);
});

test('built-in Android profiles have distinct names and share capture support', () => {
    const evaluate = panel();
    for (const [prefix, name] of [['', '内置 Android 16'], ['tablet_', '内置 Pixel Tablet'], ['fold_', '内置 Pixel 9 Pro Fold']]) {
        const device = JSON.stringify({avdName: 'DeviceLoomAI_Android_16_' + prefix + 'abc123de'});
        assert.equal(evaluate('isBuiltInAndroid(' + device + ')'), true);
        assert.equal(evaluate('androidCaptureName(' + device + ')'), name);
    }
    assert.equal(evaluate("isBuiltInAndroid({avdName:'DeviceLoomAI_Android_16_unknown_abc123de'})"), false);
});
