import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {createContext, runInContext} from 'node:vm';

const script = readFileSync(new URL('../agent/web/dashboard.js', import.meta.url), 'utf8');
const tick = () => new Promise(resolve => setImmediate(resolve));

async function dashboard(busy = false, access = 'control', devices = [{name:'Device',udid:'test'}], autoFrame = true, initial = {}) {
    const fields = {}, calls = [], frames = [], requests = [], intervals = [];
    const field = id => fields[id] ??= {
        value:'', children:[], style:{setProperty(name,value) {this[name] = value;}}, hidden:['screen','shell'].includes(id), classList:{toggle() {}}, setAttribute(k,v) {this[k]=v;},
        after(item) {this.nextSibling = item;}, showModal() {this.open = true;},
        querySelectorAll:() => [], replaceChildren(...items) {this.children = items; this.value = items[0]?.value ?? '';},
        getContext:() => ({drawImage() {}}),
    };
    const streams = [];
    const paint = () => streams.at(-1).enqueue(Uint8Array.of(0,0,0,1,5));
    const context = createContext({
        createImageBitmap:async () => ({width:400,height:800,close() {}}),
        URL, URLSearchParams, Blob, AbortController, AbortSignal, setTimeout, clearTimeout, setInterval(fn,ms) {intervals.push(ms);},
        uiText:s => s, Option:class {constructor(_, value) {this.value = value;}},
        location:{search:'',hash:''}, sessionStorage:{getItem:() => 'test'}, window:{addEventListener() {}},
        document:{getElementById:field, createElement:() => ({
            dataset:{},classList:{toggle() {}},setAttribute(k,v) {this[k]=v;},getAttribute(k) {return this[k];},scrollIntoView() {},
        }), documentElement:{lang:'en',dataset:{}}, body:{dataset:{guest:access}}, addEventListener() {}},
        async fetch(path, {body,signal}) {
            requests.push(path);
            const item = JSON.parse(body || '{}');
            const reply = result => ({ok:true,json:async () => result});
            if (path === '/api/runs') return reply([]);
            if (path === '/api/hosts') return reply(['local']);
            if (path === '/api/sessions') {
                assert.equal(item.includeDevices,true);
                return reply({session:'test', ...initial});
            }
            if (path.startsWith('/api/screen?device=') && path.endsWith('&live=1')) {
                frames.push(signal);
                const stream = new ReadableStream({
                    start(controller) {
                        streams.push(controller);
                        signal.addEventListener('abort', () => controller.error(signal.reason));
                    }
                });
                if (autoFrame) paint();
                return {ok:true,body:stream,headers:{get:name => name === 'Content-Type' ? 'application/x-deviceloom-jpeg' : 'shot'}};
            }
            assert.equal(path,'/api/call');
            calls.push(item);
            if (item.tool === 'list_devices') return reply(devices);
            if (item.tool === 'claim_device' && busy) return {ok:false,status:400,json:async () => ({error:'Device is held by another session'})};
            return reply('ok');
        }
    });
    runInContext(script, context);
    await tick();
    return {fields, calls, frames, context, requests, intervals, streams, paint};
}

test('the guest session starts the first stream without a separate inventory round trip', async () => {
    const devices=[{name:'Duo',udid:'one'}];
    const {fields,calls,requests} = await dashboard(false,'view',devices,true,{devices});
    assert.deepEqual(requests,['/api/sessions','/api/screen?device=one&live=1']);
    assert.equal(fields.screen.hidden,false);
    await fields.refresh.onclick();
    assert.deepEqual(calls.map(c=>c.tool),['list_devices']);
    await fields.watch.onclick();
    const paused = await dashboard(false,'control',devices,true,{devices,paused:true});
    assert.equal(paused.fields.stage['aria-busy'],'false');
    assert.equal(paused.frames.length,0);
    paused.context.applyLive({paused:false});
    assert.equal(paused.frames.length,1);
    await paused.fields.watch.onclick();
});

test('first paint ends loading, even when control arrives first', async () => {
    const {fields,context,requests,paint} = await dashboard(false,'control',undefined,false);
    assert.equal(requests[0],'/api/sessions');
    assert.equal(fields.stage['aria-busy'],'true');
    assert.match(fields.placeholder.textContent,/连接设备画面/);
    await fields.claim.onclick();
    assert.equal(context.inputReady(),false);
    assert.equal(fields.stage['aria-busy'],'true');
    paint();
    await tick();
    assert.equal(fields.stage['aria-busy'],'false');
    assert.equal(fields.placeholder.hidden,true);
    assert.equal(context.inputReady(),true);
    await fields.watch.onclick();
    assert.equal(fields.stage['aria-busy'],'false');
});

test('a delayed takeover keeps video visible and acknowledges the first tap', async () => {
    const {fields,context,calls} = await dashboard();
    const request = context.fetch;
    let resume;
    const wait = new Promise(resolve => {resume=resolve;});
    context.fetch = async (...args) => {await wait; return request(...args);};
    const claim = fields.claim.onclick();
    assert.equal(fields.screen.hidden,false);
    assert.equal(fields.streamProgress.hidden,false);
    assert.match(fields.streamProgress.textContent,/触控/);
    await fields.screen.onclick({currentTarget:{getBoundingClientRect:()=>({left:0,top:0,width:400,height:800})},clientX:20,clientY:60});
    assert.match(fields.streamProgress.textContent,/收到点击/);
    assert.equal(calls.length,1);
    resume();
    await claim;
    assert.equal(fields.streamProgress.hidden,true);
    assert.equal(fields.stage['aria-busy'],'false');
    assert.equal(calls.at(-1).tool,'tap_fraction');
    await fields.watch.onclick();
});

test('a broken stream prevents interaction with stale video and pause clears loading', async () => {
    const {fields,context,calls,streams} = await dashboard();
    await fields.claim.onclick();
    streams[0].close();
    await tick();
    assert.equal(fields.stage['aria-busy'],'true');
    assert.match(fields.streamProgress.textContent,/恢复/);
    assert.equal(context.inputReady(),false);
    await fields.screen.onclick({});
    assert.equal(calls.at(-1).tool,'claim_device');
    context.applyLive({paused:true,controlled:false});
    assert.equal(fields.stage['aria-busy'],'false');
    assert.equal(fields.streamProgress.hidden,true);
    assert.match(fields.placeholder.textContent,/暂停/);
});

test('stalled first frame switches directly to fallback and a second timeout allows retry', async () => {
    const {fields,context,requests,frames} = await dashboard();
    await fields.watch.onclick();
    const timers = [];
    context.setTimeout = (fn, delay) => timers.push({fn,delay});
    const request = context.fetch;
    context.fetch = (path, options) => {
        if (path.endsWith('&live=1')) return request(path,options);
        requests.push(path);
        return new Promise((_, reject) => options.signal.addEventListener('abort', () => reject(options.signal.reason)));
    };
    let complete;
    context.createImageBitmap = () => new Promise(resolve => {complete=resolve;});
    await fields.watch.onclick();
    await tick();
    assert.equal(timers[0].delay,5000);
    timers[0].fn();
    await tick();
    assert.equal(requests.at(-1),'/api/screen?device=test');
    assert.equal(frames.length,2);
    assert.match(fields.placeholder.textContent,/备用/);
    complete({width:400,height:800,close() {}});
    await tick();
    assert.equal(fields.screen.hidden,true);
    assert.equal(fields.stage['aria-busy'],'true');
    timers[1].fn();
    await tick();
    assert.equal(fields.stage['aria-busy'],'false');
    assert.match(fields.placeholder.textContent,/超时/);
    assert.equal(fields.watch.disabled,false);
    assert.equal(fields.watch.textContent,'观看');
});

test('fallback can paint while a stalled stream decoder is still pending', async () => {
    const {fields,context} = await dashboard();
    await fields.watch.onclick();
    const timers = [];
    context.setTimeout = fn => timers.push(fn);
    const request = context.fetch;
    context.fetch = async (path, options) => path.endsWith('&live=1') ? request(path,options)
        : {ok:true,blob:async () => new Blob(),headers:{get:()=> 'replacement'}};
    let late;
    context.createImageBitmap = blob => blob.size ? new Promise(resolve => {late=resolve;})
        : {width:300,height:600,close() {}};
    await fields.watch.onclick();
    await tick();
    timers[0]();
    await tick();
    assert.equal(fields.screen.width,300);
    assert.equal(fields.stage['aria-busy'],'false');
    late({width:400,height:800,close() {}});
    await tick();
    assert.equal(fields.screen.width,300);
    await fields.watch.onclick();
});

test('guests start in Live Devices without loading or polling history, including after refresh', async () => {
    for (const access of ['view', 'control']) {
        const {fields, calls, requests, intervals, frames} = await dashboard(false, access);
        assert.equal(fields.devices.hidden, false);
        assert.equal(fields.dashboardNav.nextSibling, fields.liveBar);
        assert.equal(fields.runsTab, undefined);
        assert.equal(fields.runs, undefined);
        assert.equal(fields.device.value, 'test');
        assert.equal(frames.length,1);
        assert.equal(fields.watch.textContent,'停止观看');
        assert.equal(fields.claim.textContent,'接管');
        await fields.refresh.onclick();
        assert.equal(frames.length,1);
        assert.equal(frames[0].aborted,false);
        assert.deepEqual(calls.map(c => c.tool), ['list_devices', 'list_devices']);
        assert.equal(requests.some(path => path.startsWith('/api/runs')), false);
        assert.equal(intervals.includes(8000), false);
    }
});

test('a manual stop survives refresh and explicitly switching devices follows the new one', async () => {
    const {fields, frames, calls, requests} = await dashboard(false,'control',[
        {name:'Phone',udid:'first'}, {name:'Tablet',udid:'second'}]);
    assert.equal(fields.device.value,'first');
    assert.equal(frames.length,1);
    await fields.watch.onclick();
    await fields.refresh.onclick();
    assert.equal(frames.length,1);
    assert.ok(frames[0].aborted);
    await fields.deviceDock.children[1].onclick();
    assert.equal(fields.device.value,'second');
    assert.equal(requests.at(-1),'/api/screen?device=second&live=1');
    assert.equal(fields.deviceDock.children[1]['aria-pressed'],'true');
    await fields.claim.onclick();
    fields.device.value='first';
    await fields.device.onchange();
    assert.equal(calls.at(-1).tool,'release_device');
    assert.equal(calls.at(-1).arguments.device,'second');
    assert.equal(fields.claim.textContent,'接管');
    assert.ok(frames[1].aborted);
    assert.equal(frames.length,3);
    assert.equal(requests.at(-1),'/api/screen?device=first&live=1');
});

test('the first device to arrive after an empty list starts without a claim', async () => {
    const inventory=[];
    const {fields,frames,calls} = await dashboard(false,'view',inventory);
    assert.equal(frames.length,0);
    assert.equal(fields.watch.disabled,true);
    assert.match(fields.placeholder.textContent,/暂无在线设备/);
    assert.equal(fields.stage['aria-busy'],'false');
    inventory.push({name:'First',udid:'first'});
    await fields.refresh.onclick();
    assert.equal(frames.length,1);
    assert.equal(fields.deviceDock.hidden,true);
    assert.ok(calls.every(c=>c.tool==='list_devices'));
});

test('resizing a live device updates the fitted preview when a new frame changes orientation', async () => {
    const {fields, context} = await dashboard();
    await fields.watch.onclick();
    const dimensions = [[1280,904], [590,1280]];
    const ratios = [];
    context.createImageBitmap = async () => {
        const [width,height] = dimensions.shift();
        return {width,height,close() {}};
    };
    fields.screen.getContext = () => ({drawImage() {ratios.push(fields.screen.style['--screen-ratio']);}});
    // Keep the transport open until both bitmaps have actually been decoded.
    // A disconnect deliberately retires the outstanding frame.
    let source;
    const stream = new ReadableStream({
        start(controller) { source = controller; controller.enqueue(Uint8Array.from([0,0,0,1,5,0,0,0,1,6])); }
    });
    context.fetch = async () => ({ok:true,body:stream,headers:{get:()=> 'application/x-deviceloom-jpeg'}});
    fields.watch.onclick();
    await tick();
    fields.watch.onclick();
    source.close();
    assert.deepEqual(ratios, [1280/904,590/1280]);
});

test('UI tree opens separately without interrupting the live preview', async () => {
    const {fields,frames} = await dashboard();
    await fields.claim.onclick();
    await fields.tree.onclick();
    assert.equal(fields.treeDialog.open, true);
    assert.equal(fields.outline.textContent, 'ok');
    assert.equal(frames[0].aborted, false);
    fields.watch.onclick();
});

test('taking control reuses the automatic preview and translates canvas coordinates', async () => {
    const {fields, calls, frames} = await dashboard();
    const claim = fields.claim.onclick();
    assert.equal(fields.claim.disabled, true);
    await fields.claim.onclick();
    await claim;
    assert.equal(frames.length, 1);
    assert.equal(fields.claim.textContent, '释放设备');
    await fields.screen.onclick({currentTarget:{getBoundingClientRect:() => ({left:20,top:30,width:200,height:400})},clientX:70,clientY:230});
    assert.deepEqual(calls.at(-1).arguments,{device:'test',x:.25,y:.5});
    await fields.claim.onclick();
    assert.deepEqual(calls.map(c=>c.tool),['list_devices','claim_device','tap_fraction','release_device']);
    fields.watch.onclick();
    assert.equal(frames[0].aborted, true);
});

test('a busy device remains viewable but cannot be driven', async () => {
    const {fields, calls, frames} = await dashboard(true);
    await fields.claim.onclick();
    assert.match(fields.controlStatus.textContent, /其他任务/);
    assert.equal(frames.length, 1);
    assert.equal(fields.claim.textContent, '接管');
    await fields.screen.onclick({});
    assert.deepEqual(calls.map(c=>c.tool),['list_devices','claim_device']);
    fields.watch.onclick();
});

test('fragmented and coalesced frames, heartbeat and oversized input', async () => {
    const {context} = await dashboard();
    const read = runInContext('readFrames', context);
    const reader = chunks => ({read:async () => chunks.length ? {value:Uint8Array.from(chunks.shift())} : {done:true}});
    const out = [];
    await read(reader([[0,0],[0,2,65],[66,0,0,0,0,0,0,0,1,67]]), frame => out.push(frame.text()));
    assert.deepEqual(await Promise.all(out),['AB','C']);
    await assert.rejects(read(reader([[0,65,0,0]]), () => {}), /Invalid preview/);
});

test('an early tap waits for the claim and a burst is delivered only once', async () => {
    for (const busy of [false, true]) {
        const {fields,calls} = await dashboard(busy);
        const claim = fields.claim.onclick();
        const tap = {currentTarget:{getBoundingClientRect:()=>({left:20,top:40,width:100,height:200})},clientX:45,clientY:190};
        const clicks = [fields.screen.onclick(tap), fields.screen.onclick(tap)];
        await Promise.all([claim,...clicks]);
        const taps = calls.filter(c=>c.tool==='tap_fraction');
        assert.equal(taps.length, busy ? 0 : 1);
        if (!busy) assert.deepEqual(taps[0].arguments,{x:.25,y:.75,device:'test'});
        await fields.watch.onclick();
        if (!busy) assert.equal(calls.at(-1).tool,'release_device');
    }
});

test('pause clears the frame and resumes viewing without silently taking control', async () => {
    const {context,fields,frames,calls} = await dashboard();
    const apply = runInContext('applyLive',context);
    await fields.claim.onclick();
    apply({paused:true,controlled:false});
    assert.equal(frames[0].aborted,true);
    assert.equal(fields.screen.hidden,true);
    assert.equal(fields.claim.disabled,true);
    apply({paused:false,controlled:false});
    assert.equal(frames.length,2);
    assert.equal(fields.claim.textContent,'接管');
    assert.equal(fields.tree.disabled,true);
    assert.equal(calls.filter(c=>c.tool==='claim_device').length,1);
    await fields.watch.onclick();
});

async function interactive() {
    const app = await dashboard();
    await app.fields.claim.onclick();
    const screen = app.fields.screen;
    screen.hidden = false;
    screen.getBoundingClientRect = () => ({left:0,top:0,width:400,height:800});
    return {...app,screen};
}

test('motion keeps contact boundaries, coalesces moves, and suppresses the following click', async () => {
    const {screen,calls} = await interactive();
    const event = {pointerId:1,button:0,clientX:100,clientY:600,currentTarget:screen};
    screen.onpointerdown(event);
    for (const clientY of [530,510,360,200]) screen.onpointermove({...event,clientY});
    screen.onpointerup({...event,clientY:200});
    await tick();
    await screen.onclick(event);
    assert.deepEqual(calls.slice(2).map(c => [c.tool,c.arguments.phase,c.arguments.y]),[
        ['touch_fraction','down',.75],['touch_fraction','move',.25],['touch_fraction','up',.25]]);
});

test('wheel events drive a short drag, with no accidental tap', async () => {
    const {screen,calls} = await interactive();
    let prevented = false;
    const event = {clientX:200,clientY:400,deltaMode:0,deltaX:0,deltaY:80,preventDefault(){prevented=true;}};
    screen.onwheel({...event,ctrlKey:true});
    assert.equal(prevented,false);
    screen.onwheel(event);
    screen.onwheel(event);
    assert.equal(prevented,true);
    await new Promise(resolve=>setTimeout(resolve,120));
    assert.deepEqual(calls.slice(2).map(c=>c.arguments.phase),['down','move','up']);
    assert.ok(Math.abs(calls.at(-1).arguments.y - .3)<.001);
});

test('read-only guests annotate the frozen preview without sending input or acquiring control', async () => {
    const {fields,context,calls} = await dashboard(false,'view');
    runInContext('currentFrame="shot.2"',context);
    const box = () => ({left:10,top:20,width:400,height:800});
    fields.screen.getBoundingClientRect = box;
    fields.screen.hidden = false;
    context.document.getElementById('stage').getBoundingClientRect = box;
    fields.issueNote.focus = () => {};
    fields.annotate.onclick();
    const point = {clientX:110,clientY:420,currentTarget:fields.screen};
    fields.screen.onpointerdown({...point,pointerId:2,button:0});
    await fields.screen.onclick(point);
    fields.issueNote.value = '  列表超出屏幕  ';
    fields.issueNote.oninput();
    const before = context.fetch;
    let post;
    context.fetch = async (path,options) => {
        if (path !== '/api/annotations') return before(path,options);
        post = JSON.parse(options.body);
        return {ok:true,json:async()=>({saved:true,issue_number:42})};
    };
    await fields.issueEditor.onsubmit({preventDefault(){}});
    assert.deepEqual(post,{device:'test',frame:'shot.2',x:.25,y:.5,note:'列表超出屏幕'});
    assert.match(fields.stageMessage.textContent, /^#42 /);
    assert.deepEqual(calls.map(c=>c.tool),['list_devices']);
    assert.equal(fields.issueEditor.hidden,true);
    fields.watch.onclick();
});

test('a burst of posture choices executes only the in-flight and last requested posture',async()=>{
    const {fields,context} = await interactive();
    const states=['closed','half-open','open'].map(pose=>({dataset:{pose},title:pose,
        setAttribute(k,v){this[k]=v;},classList:{toggle(){}}}));
    fields.duo.querySelectorAll=()=>states;
    const requested=[];
    context.fetch=async(path,{body})=>{
        const pose=JSON.parse(body).arguments.pose;
        requested.push(pose);
        await tick();
        return {ok:true,json:async()=>({pose,angleDegrees:pose==='open'?180:0})};
    };
    const closing=context.requestPose(states[0]);
    context.requestPose(states[1]);
    context.requestPose(states[2]);
    await closing;
    assert.deepEqual(requested,['closed','open']);
    assert.equal(states[2]['aria-pressed'],'true');
    assert.match(fields.stageMessage.textContent,/180°/);
    context.stopWatching();
});

test('simulator touch starts on pointer down and never repeats as a click', async () => {
    const {screen, context, calls} = await interactive();
    runInContext('availableDevices[0].kind="simulator"; sessionTools.add("touch_fraction")', context);
    const event = {pointerId:2,button:0,clientX:150,clientY:520,currentTarget:screen};
    screen.onpointerdown(event);
    assert.equal(calls.at(-1).arguments.phase,'down');
    screen.onpointerup(event);
    await screen.onclick(event);
    await tick();
    assert.deepEqual(calls.slice(2).map(x=>x.arguments.phase),['down','up']);
});

test('a second press while the first is in flight is delivered once, in order', async () => {
    const {screen,context,calls} = await interactive();
    runInContext('availableDevices[0].kind="emulator"; sessionTools.add("touch_fraction")', context);
    for (const clientX of [100,300]) {
        const event = {pointerId:1,button:0,clientX,clientY:200,currentTarget:screen};
        screen.onpointerdown(event);
        screen.onpointerup(event);
        screen.onclick(event);
    }
    await tick();
    assert.deepEqual(calls.slice(2).map(x=>[x.arguments.phase,x.arguments.x]),
        [['down',.25],['up',.25],['down',.75],['up',.75]]);
});

test('a queued press never crosses a change of control', async () => {
    const {screen,context,calls} = await interactive();
    runInContext('availableDevices[0].kind="emulator"; sessionTools.add("touch_fraction")', context);
    for (const clientX of [100,300]) {
        const event = {pointerId:1,button:0,clientX,clientY:200,currentTarget:screen};
        screen.onpointerdown(event);
        screen.onpointerup(event);
    }
    runInContext('applyLive({controlled:false,paused:false})', context);
    await tick();
    assert.deepEqual(calls.slice(2).map(x=>x.arguments.phase), ['down','cancel']);
});

test('live toolbar respects the connected host capabilities and blocks taps during rotation', async () => {
    const {fields,context,screen,calls} = await interactive();
    assert.ok(fields.navigationKeys.hidden);
    runInContext('availableDevices[0].kind="simulator"; sessionTools=new Set(["press_button","rotate_display"]); controls()',context);
    assert.equal(fields.navigationKeys.hidden,false);
    assert.equal(fields.deviceBack.hidden,true);
    await fields.deviceHome.onclick();
    assert.deepEqual(calls.at(-1).arguments,{device:'test',button:'home'});
    screen.width=402;screen.height=874;
    await fields.deviceRotate.onclick();
    await screen.onclick({clientX:5,clientY:5,currentTarget:screen});
    assert.equal(calls.at(-1).tool,'rotate_display');
    assert.equal(calls.at(-1).arguments.orientation,'landscape-left');
    runInContext('applyLive({controlled:false,paused:false})',context);
    assert.equal(runInContext('rotationRequest',context),null);
    await fields.deviceHome.onclick();
    assert.equal(calls.at(-1).tool,'rotate_display');
});

test('busy notices clear when the controller leaves and never claim automatically', async () => {
    const {context,fields,calls}=await dashboard();
    runInContext('applyLive({occupied:true,paused:false})',context);
    assert.match(fields.controlStatus.textContent,/操作中/);
    runInContext('applyLive({occupied:false,paused:false})',context);
    assert.match(fields.controlStatus.textContent,/空闲/);
    assert.equal(calls.some(x=>x.tool==='claim_device'),false);
});

test('guest takeover keeps video, drops pending input and never starts a takeover loop', async () => {
    const {context,fields,calls,frames}=await dashboard();
    context.applyLive({occupied:true,transferable:true,paused:false,controlled:false});
    assert.match(fields.controlStatus.textContent,/接替/);
    assert.equal(fields.claim.disabled,false);
    await fields.claim.onclick();
    runInContext('pendingTap = {device:selected,x:.4,y:.5}',context);
    context.applyLive({occupied:true,transferable:true,takenOver:true,paused:false,controlled:false});
    assert.match(fields.controlStatus.textContent,/其他人已接管/);
    assert.equal(fields.claim.textContent,'接管');
    assert.equal(fields.claim.disabled,false);
    assert.equal(fields.tree.disabled,true);
    assert.equal(runInContext('pendingTap',context),null);
    assert.equal(frames.length,1);
    assert.equal(frames[0].aborted,false);
    await fields.screen.onclick({});
    assert.deepEqual(calls.map(i=>i.tool),['list_devices','claim_device']);
    await fields.claim.onclick();
    assert.deepEqual(calls.map(i=>i.tool),['list_devices','claim_device','claim_device']);
    assert.equal(frames.length,1);
    fields.watch.onclick();
});
