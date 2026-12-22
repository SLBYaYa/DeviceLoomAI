// SG Shim — bridges ObjC-visible private APIs (CoreSimulator + SimulatorKit).
// Compiled MRC-free style: functions returning retained objects are named
// SGCreate* so Swift's CF naming rules take ownership correctly.
#import <Cocoa/Cocoa.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <IOSurface/IOSurface.h>
#import "SimulatorFramebuffer.h"

typedef id (*Send0)(id, SEL);
typedef id (*SendErr)(id, SEL, id, NSError **);
typedef id (*SendErrOnly)(id, SEL, NSError **);
typedef long (*SendLong)(id, SEL);
typedef id (*SendDevU32)(id, SEL, id, unsigned int);

BOOL SGLoadFrameworks(void) {
    return dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != NULL;
}
static NSString *SGDeveloperDirectory(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSTask *task = [[[NSTask alloc] init] autorelease];
        NSPipe *pipe = [NSPipe pipe];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/xcode-select"];
        task.arguments = @[@"-p"];
        task.standardOutput = pipe;
        if ([task launchAndReturnError:NULL]) {
            NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
            [task waitUntilExit];
            NSString *output = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
            if (!task.terminationStatus) path = [[output stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet] copy];
        }
    });
    return path;
}

static void *SGSimulatorKitHandle(void) {
    static void *handle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *contents = [SGDeveloperDirectory() stringByDeletingLastPathComponent];
        NSString *framework = [contents stringByAppendingPathComponent:
            @"SharedFrameworks/SimulatorKit.framework/SimulatorKit"];
        if (framework) handle = dlopen(framework.fileSystemRepresentation, RTLD_NOW);
    });
    return handle;
}

BOOL SGLoadSimulatorKit(void) { return SGSimulatorKitHandle() != NULL; }

id SGSharedContext(NSError **err) {
    return ((SendErr)objc_msgSend)((id)NSClassFromString(@"SimServiceContext"),
        NSSelectorFromString(@"sharedServiceContextForDeveloperDir:error:"),
        SGDeveloperDirectory(), err);
}

id SGDefaultDeviceSet(id ctx, NSError **err) {
    return ((SendErrOnly)objc_msgSend)(ctx, NSSelectorFromString(@"defaultDeviceSetWithError:"), err);
}

NSArray *SGDevices(id set) {
    return ((Send0)objc_msgSend)(set, NSSelectorFromString(@"devices"));
}

long SGDeviceState(id dev) {
    return ((SendLong)objc_msgSend)(dev, NSSelectorFromString(@"state"));
}

NSString *SGDeviceName(id dev) {
    id n = ((Send0)objc_msgSend)(dev, NSSelectorFromString(@"name"));
    if (n) return n;
    return [(id)((Send0)objc_msgSend)(dev, NSSelectorFromString(@"UDID")) description];
}

NSString *SGDeviceUDID(id dev) {
    id u = ((Send0)objc_msgSend)(dev, NSSelectorFromString(@"UDID"));
    return [u description];
}

NSString *SGDeviceRuntime(id dev) {
    id rt = ((Send0)objc_msgSend)(dev, NSSelectorFromString(@"runtime"));
    id n = rt ? ((Send0)objc_msgSend)(rt, NSSelectorFromString(@"name")) : nil;
    return n ?: @"";
}

id SGCreateDisplayView(NSRect frame) {
    Class DV = NSClassFromString(@"SimulatorKit.SimDisplayView");
    if (!DV) return nil;
    return ((id(*)(id,SEL,NSRect))objc_msgSend)(
        ((Send0)objc_msgSend)((id)DV, NSSelectorFromString(@"alloc")),
        NSSelectorFromString(@"initWithFrame:"), frame);
}

void SGSetDisplayDevice(id view, id dev) {
    ((void(*)(id,SEL,id))objc_msgSend)(view, NSSelectorFromString(@"setDevice:"), dev);
}

id SGCreateScreen(id dev, unsigned int screenID) {
    Class SC = NSClassFromString(@"SimulatorKit.SimDeviceScreen");
    if (!SC) return nil;
    return ((SendDevU32)objc_msgSend)([SC alloc],
        NSSelectorFromString(@"initWithDevice:screenID:"), dev, screenID);
}

BOOL SGContextConnect(id ctx, NSError **err) {
    return ((BOOL(*)(id,SEL,NSError**))objc_msgSend)(ctx, NSSelectorFromString(@"connectWithError:"), err);
}

void SGDebugDumpNames(id set) {
    NSArray *devs = SGDevices(set);
    fprintf(stderr, "SGDebugDumpNames: %lu devices\n", (unsigned long)devs.count);
    for (id d in devs) {
        if (SGDeviceState(d) != 3) continue;
        id n = ((Send0)objc_msgSend)(d, NSSelectorFromString(@"name"));
        fprintf(stderr, "  obj=%p class=%s name=%p %s\n", (void*)d,
                class_getName(object_getClass(d)), (void*)n,
                n ? [n description].UTF8String : "(nil)");
    }
}

NSArray *SGFetchBooted(void) {
    NSError *e = nil;
    id ctx = SGSharedContext(&e);
    if (!ctx) { fprintf(stderr, "ctx err %s\n", e.description.UTF8String); return nil; }
    id set = SGDefaultDeviceSet(ctx, &e);
    if (!set) { fprintf(stderr, "set err %s\n", e.description.UTF8String); return nil; }
    NSMutableArray *out = [NSMutableArray new];
    for (id d in SGDevices(set)) {
        if (SGDeviceState(d) != 3) continue;
        id n = ((Send0)objc_msgSend)(d, NSSelectorFromString(@"name"));
        id u = ((Send0)objc_msgSend)(d, NSSelectorFromString(@"UDID"));
        id type = ((Send0)objc_msgSend)(d, NSSelectorFromString(@"deviceType"));
        NSString *model = [type respondsToSelector:@selector(identifier)] ? ((Send0)objc_msgSend)(type, @selector(identifier)) : nil;
        [out addObject:@{@"dev": d, @"name": n ?: @"?", @"udid": u ? [u description] : @"?",
                         @"isPad": @([model hasPrefix:@"com.apple.CoreSimulator.SimDeviceType.iPad"]),
                         @"foldable": @([model isEqualToString:@"com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"])}];
    }
    return out;
}

void SGSetDelegate(id view, id delegate) {
    if ([view respondsToSelector:NSSelectorFromString(@"setDelegate:")]) {
        ((void(*)(id,SEL,id))objc_msgSend)(view, NSSelectorFromString(@"setDelegate:"), delegate);
        return;
    }
    Ivar iv = class_getInstanceVariable(object_getClass(view), "delegate");
    if (iv) {
        id *slot = (id *)((char *)(__bridge void *)view + ivar_getOffset(iv));
        objc_storeWeak(slot, delegate);
    }
}

id SGCreateRenderableView(NSRect frame) {
    Class RV = NSClassFromString(@"SimulatorKit.SimDisplayRenderableView");
    if (!RV) return nil;
    return ((id(*)(id,SEL,NSRect))objc_msgSend)(
        ((Send0)objc_msgSend)((id)RV, NSSelectorFromString(@"alloc")),
        NSSelectorFromString(@"initWithFrame:"), frame);
}

void SGDumpIvars(id obj) {
    Class c = object_getClass(obj);
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        const char *nm = ivar_getName(ivs[i]);
        if (!nm) continue;
        if (strstr(nm, "screen") || strstr(nm, "Screen") || strstr(nm, "chrome") || strstr(nm, "Chrome") || strstr(nm, "device") || strstr(nm, "delegate") || strstr(nm, "render") || strstr(nm, "hid") || strstr(nm, "io")) {
            id v = object_getIvar(obj, ivs[i]);
            fprintf(stderr, "  ivar %s = %p (%s)\n", nm, (void*)v, v ? class_getName(object_getClass(v)) : "nil");
        }
    }
    free(ivs);
}

void SGSetIvar(id obj, const char *name, id val) {
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) { fprintf(stderr, "no ivar %s\n", name); return; }
    object_setIvar(obj, iv, val);
    fprintf(stderr, "set ivar %s ok\n", name);
}
id SGGetIvar(id obj, const char *name) {
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return nil;
    return object_getIvar(obj, iv);
}

// Find the framebuffer.display port descriptor (SimScreen proxy)
id SGFramebufferDesc(id dev) {
    id io = ((Send0)objc_msgSend)(dev, NSSelectorFromString(@"io"));
    if (!io) return nil;
    for (id p in ((Send0)objc_msgSend)(io, NSSelectorFromString(@"ioPorts"))) {
        id pid2 = ((Send0)objc_msgSend)(p, NSSelectorFromString(@"portIdentifier"));
        if ([[pid2 description] containsString:@"framebuffer.display"])
            return [((Send0)objc_msgSend)(p, NSSelectorFromString(@"descriptor")) retain];
    }
    return nil;
}

id SGFramebufferSurface(id desc) {
    id s = ((Send0)objc_msgSend)(desc, NSSelectorFromString(@"framebufferSurface"));
    if (!s) return nil;
    // re-resolve the surface locally in case the XPC proxy object isn't directly usable
    IOSurfaceID sid = IOSurfaceGetID((IOSurfaceRef)s);
    IOSurfaceRef local = IOSurfaceLookup(sid);
    return local ? (id)local : (id)CFRetain((CFTypeRef)s);
}

// Cache the port, since the screen descriptor can be replaced as surfaces change.
id SGFramebufferPortForSize(id dev, int width, int height) {
    id io = ((Send0)objc_msgSend)(dev, NSSelectorFromString(@"io"));
    id screen = nil;
    for (id port in ((Send0)objc_msgSend)(io, NSSelectorFromString(@"ioPorts"))) {
        id identifier = ((Send0)objc_msgSend)(port, NSSelectorFromString(@"portIdentifier"));
        if (![[identifier description] containsString:@"framebuffer.display"]) continue;
        id desc = ((Send0)objc_msgSend)(port, NSSelectorFromString(@"descriptor"));
        IOSurfaceRef surface = (IOSurfaceRef)((Send0)objc_msgSend)(desc, NSSelectorFromString(@"framebufferSurface"));
        if (!surface) continue;
        if (width > 0 && height > 0 &&
            (IOSurfaceGetWidth(surface) != (size_t)width || IOSurfaceGetHeight(surface) != (size_t)height)) continue;
        if (screen) return nil;
        screen = port;
    }
    return [screen retain];
}

id SGFrameFromPort(id port) {
    id desc = ((Send0)objc_msgSend)(port, NSSelectorFromString(@"descriptor"));
    return [((Send0)objc_msgSend)(desc, NSSelectorFromString(@"framebufferSurface")) retain];
}

@implementation SGFramebufferObservation {
    id _descriptor;
    NSUUID *_identifier;
}
- (instancetype)initWithDescriptor:(id)descriptor queue:(dispatch_queue_t)queue
    frameReady:(dispatch_block_t)frameReady surfaceChanged:(void (^)(IOSurfaceRef))surfaceChanged {
    SEL registerCallbacks = NSSelectorFromString(@"registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:");
    SEL unregisterCallbacks = NSSelectorFromString(@"unregisterScreenCallbacksWithUUID:");
    if (![descriptor respondsToSelector:registerCallbacks] || ![descriptor respondsToSelector:unregisterCallbacks]) {
        [self release];
        return nil;
    }
    if ((self = [super init])) {
        _descriptor = [descriptor retain];
        _identifier = [NSUUID new];
        ((void(*)(id, SEL, NSUUID *, dispatch_queue_t, dispatch_block_t, id, id))objc_msgSend)(
            _descriptor, registerCallbacks, _identifier, queue, frameReady,
            ^(id surface, __unused id maskedSurface) { surfaceChanged((IOSurfaceRef)surface); },
            ^(__unused id properties) {});
    }
    return self;
}
- (void)invalidate {
    if (!_descriptor) return;
    ((void(*)(id, SEL, NSUUID *))objc_msgSend)(_descriptor,
        NSSelectorFromString(@"unregisterScreenCallbacksWithUUID:"), _identifier);
    [_descriptor release];
    _descriptor = nil;
    [_identifier release];
    _identifier = nil;
}
- (void)dealloc {
    [self invalidate];
    [super dealloc];
}
@end

SGFramebufferObservation *SGObserveFramebuffer(id port, dispatch_queue_t queue,
    dispatch_block_t frameReady, void (^surfaceChanged)(IOSurfaceRef)) {
    id desc = ((Send0)objc_msgSend)(port, NSSelectorFromString(@"descriptor"));
    return [[[SGFramebufferObservation alloc] initWithDescriptor:desc queue:queue
        frameReady:frameReady surfaceChanged:surfaceChanged] autorelease];
}

void SGRefreshFramebufferLayer(CALayer *layer) {
    SEL changed = NSSelectorFromString(@"setContentsChanged");
    if ([layer respondsToSelector:changed]) {
        ((void(*)(id, SEL))objc_msgSend)(layer, changed);
    } else {
        id surface = [[layer.contents retain] autorelease];
        layer.contents = nil;
        layer.contents = surface;
    }
}

CGSize SGDisplaySize(id desc) {
    return ((CGSize(*)(id,SEL))objc_msgSend)(desc, NSSelectorFromString(@"displaySize"));
}

id SGHIDClient(id dev, NSError **err) {
    Class HC = NSClassFromString(@"SimulatorKit.SimDeviceLegacyHIDClient");
    if (!HC) return nil;
    id a = ((Send0)objc_msgSend)((id)HC, NSSelectorFromString(@"alloc"));
    id r = ((id(*)(id,SEL,id,id,NSError**,id))objc_msgSend)(a,
        NSSelectorFromString(@"initWithDevice:sessionResetQueue:error:sessionResetHandler:"),
        dev, nil, err, nil);
    fprintf(stderr,"HC init=%p err=%p\n", (void*)r, err ? (void*)*err : 0);
    return r;
}

void SGSendMouseEvent(id client, NSEvent *ev, id context) {
    static void (*builder)(NSEvent *, int, int) = NULL;
    static void *sym = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = SGSimulatorKitHandle();
        if (h) sym = dlsym(h, "IndigoHIDMessageForMouseNSEvent");
        builder = (void(*)(NSEvent*,int,int))sym;
    });
    if (!builder) { fprintf(stderr, "no IndigoHIDMessageForMouseNSEvent\n"); return; }
    // signature guess: (NSEvent*, windowNumber, displayID/eventSource) -> IndigoHIDMessageStruct*
    void *msg = ((void*(*)(NSEvent*,int,int))sym)(ev, (int)ev.window.windowNumber, 0);
    if (!msg) { fprintf(stderr, "msg build failed\n"); return; }
    ((void(*)(id,SEL,void*,BOOL,id,id))objc_msgSend)(client,
        NSSelectorFromString(@"sendWithMessage:freeWhenDone:completionQueue:completion:"),
        msg, YES, nil, nil);
}

id SGCaptureSvc(id dev) {
    id io = ((Send0)objc_msgSend)(dev, NSSelectorFromString(@"io"));
    if (!io) return nil;
    for (id p in ((Send0)objc_msgSend)(io, NSSelectorFromString(@"ioPorts"))) {
        id pid2 = ((Send0)objc_msgSend)(p, NSSelectorFromString(@"portIdentifier"));
        if ([[pid2 description] containsString:@"captureservice"])
            return [((Send0)objc_msgSend)(p, NSSelectorFromString(@"descriptor")) retain];
    }
    return nil;
}

void SGCaptureShot(id svc, id screenDesc, NSString *path, dispatch_block_t cb) {
    ((void(*)(id,SEL,id,long,long,id,id,id))objc_msgSend)(svc,
        NSSelectorFromString(@"captureScreenshotFromScreen:maskPolicy:imageType:outputFile:completionQueue:completionHandler:"),
        screenDesc, 0, 0, path, dispatch_get_main_queue(),
        ^(id r){ if (cb) cb(); });
    fprintf(stderr, "shot: sent\n");
}

// Whole screenshot flow inside ObjC: fresh descriptor lookup each call —
// ROCK proxies die if held across calls (session generation invalidates them).
void SGDoScreenshot(id dev, NSString *path, dispatch_block_t cb) {
    fprintf(stderr, "shot: dev=%p\n", (void*)dev);
    id io = ((Send0)objc_msgSend)(dev, NSSelectorFromString(@"io"));
    fprintf(stderr, "shot: io=%p\n", (void*)io);
    id svc = nil, screenDesc = nil;
    for (id p in ((Send0)objc_msgSend)(io, NSSelectorFromString(@"ioPorts"))) {
        NSString *pn = [((Send0)objc_msgSend)(p, NSSelectorFromString(@"portIdentifier")) description];
        if ([pn containsString:@"captureservice"])
            svc = ((Send0)objc_msgSend)(p, NSSelectorFromString(@"descriptor"));
        if ([pn containsString:@"framebuffer.display"])
            screenDesc = ((Send0)objc_msgSend)(p, NSSelectorFromString(@"descriptor"));
    }
    fprintf(stderr, "shot: svc=%p screen=%p\n", (void*)svc, (void*)screenDesc);
    if (!svc || !screenDesc) { if (cb) cb(); return; }
    ((void(*)(id,SEL,id,long,long,id,id,id))objc_msgSend)(svc,
        NSSelectorFromString(@"captureScreenshotFromScreen:maskPolicy:imageType:outputFile:completionQueue:completionHandler:"),
        screenDesc, 0, 0, path, dispatch_get_main_queue(),
        ^(id r){ if (cb) cb(); });
    fprintf(stderr, "shot: sent\n");
}

// Fresh framebuffer surface lookup per call — keeps proxy lifetimes safe.
static int sg_lit(id surf) {
    IOSurfaceRef s = (IOSurfaceRef)surf;
    if (IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL) != kIOReturnSuccess) return 0;
    unsigned char *base = IOSurfaceGetBaseAddress(s);
    size_t bpr = IOSurfaceGetBytesPerRow(s);
    size_t w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s);
    int lit = 0;
    for (int y = 0; y < 5; y++) for (int x = 0; x < 5; x++) {
        unsigned char *px = base + (size_t)((y + 1) * h / 6) * bpr + (size_t)((x + 1) * w / 6) * 4;
        if (px[0] + px[1] + px[2] > 30) lit++;
    }
    IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
    return lit;
}

id SGFrameForSize(id dev, int wantedWidth, int wantedHeight) {
    id io = ((Send0)objc_msgSend)(dev, NSSelectorFromString(@"io"));
    if (!io) return nil;
    id firstSurf = nil, litSurf = nil, darkSurf = nil;
    double firstArea = 0;
    double litArea = 1e18, darkArea = 1e18;
    for (id p in ((Send0)objc_msgSend)(io, NSSelectorFromString(@"ioPorts"))) {
        NSString *pn = [((Send0)objc_msgSend)(p, NSSelectorFromString(@"portIdentifier")) description];
        if (![pn containsString:@"framebuffer.display"]) continue;
        id desc = ((Send0)objc_msgSend)(p, NSSelectorFromString(@"descriptor"));
        CGSize sz = ((CGSize(*)(id,SEL))objc_msgSend)(desc, NSSelectorFromString(@"displaySize"));
        if (sz.width <= 0 || sz.height <= 0) continue;
        id surf = ((Send0)objc_msgSend)(desc, NSSelectorFromString(@"framebufferSurface"));
        if (!surf) continue;
        if (wantedWidth > 0 && wantedHeight > 0) {
            IOSurfaceRef candidate = (IOSurfaceRef)surf;
            if (IOSurfaceGetWidth(candidate) == (size_t)wantedWidth && IOSurfaceGetHeight(candidate) == (size_t)wantedHeight)
                return (id)CFRetain((CFTypeRef)surf);
            continue;
        }
        int portrait = sz.height > sz.width;
        double area = (portrait ? 0.25 : 1.0) * sz.width * sz.height;
        if (!firstSurf) {
            firstSurf = surf;
            firstArea = area;
            continue;
        }
        // Most simulators expose one screen. Sample pixels only when choosing
        // among multiple displays, such as on a foldable during startup.
        if (!litSurf && !darkSurf) {
            if (sg_lit(firstSurf) > 0) { litSurf = firstSurf; litArea = firstArea; }
            else { darkSurf = firstSurf; darkArea = firstArea; }
        }
        int lit = sg_lit(surf);
        // lit surfaces always win (foldables may run landscape)
        if (lit > 0) { if (litSurf == nil || area < litArea) { litArea = area; litSurf = surf; } }
        else if (lit == 0 && area < darkArea) { darkArea = area; darkSurf = surf; }
    }
    id pick = litSurf ?: darkSurf ?: firstSurf;
    return pick ? (id)CFRetain((CFTypeRef)pick) : nil;
}

id SGFrame(id dev) { return SGFrameForSize(dev, 0, 0); }

// MARK: - HID injection

// extract mach send right from the OS_xpc_mach_send object
static mach_port_t sg_extract_port(id xpcsend) {
    static mach_port_t (*get_right)(id) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/system/libxpc.dylib", RTLD_NOW);
        get_right = (mach_port_t(*)(id))dlsym(h, "xpc_mach_send_get_right");
    });
    if (!get_right) return MACH_PORT_NULL;
    return get_right(xpcsend);
}

mach_port_t SGHIDPort(id dev) {
    id io = ((Send0)objc_msgSend)(dev, NSSelectorFromString(@"io"));
    if (!io) return MACH_PORT_NULL;
    for (id p in ((Send0)objc_msgSend)(io, NSSelectorFromString(@"ioPorts"))) {
        NSString *pn = [((Send0)objc_msgSend)(p, NSSelectorFromString(@"portIdentifier")) description];
        if (![pn containsString:@"LegacyHID"]) continue;
        id desc = ((Send0)objc_msgSend)(p, NSSelectorFromString(@"descriptor"));
        id ep = ((Send0)objc_msgSend)(desc, NSSelectorFromString(@"legacyHIDEventPort"));
        if (ep) return sg_extract_port(ep);
    }
    return MACH_PORT_NULL;
}

// IndigoHIDMessageStruct is a mach message; header at offset 0.
static void sg_send_struct(mach_port_t port, void *msg) {
    if (!msg || port == MACH_PORT_NULL) return;
    mach_msg_header_t *hdr = (mach_msg_header_t *)msg;
    hdr->msgh_remote_port = port;
    hdr->msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    mach_msg(hdr, MACH_SEND_MSG, hdr->msgh_size, 0, MACH_PORT_NULL,
             MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    free(msg);
}

// Create pointer+mouse services once per device so digitizer events are accepted.
void SGHIDInit(mach_port_t port) {
    static void *(*mkPtr)(int) = NULL, *(*mkMouse)(int) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = SGSimulatorKitHandle();
        if (h) {
            mkPtr = (void*(*)(int))dlsym(h, "IndigoHIDMessageToCreatePointerService");
            mkMouse = (void*(*)(int))dlsym(h, "IndigoHIDMessageToCreateMouseService");
        }
    });
    fprintf(stderr, "hidinit mkPtr=%p mkMouse=%p\\n", mkPtr, mkMouse);
    if (mkPtr) sg_send_struct(port, mkPtr(0));
    if (mkMouse) sg_send_struct(port, mkMouse(0));
}

// type: 0=down 1=drag 2=up; ev = real NSEvent; pt = device logical points
void SGSendTouch(id client, NSEvent *ev, CGPoint pt) {
    static void *(*mkMouseEv)(NSEvent *, int, int, int, int, double, double) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = SGSimulatorKitHandle();
        if (h) mkMouseEv = (void*(*)(NSEvent*,int,int,int,int,double,double))dlsym(h, "IndigoHIDMessageForMouseNSEvent");
    });
    if (!mkMouseEv || !client) return;
    void *msg = mkMouseEv(ev, (int)ev.windowNumber, 0, 0, 0, pt.x, pt.y);
    if (!msg) { fprintf(stderr, "mkEv null\n"); return; }
    ((void(*)(id,SEL,void*,BOOL,id,id))objc_msgSend)(client,
        NSSelectorFromString(@"sendWithMessage:freeWhenDone:completionQueue:completion:"),
        msg, YES, nil, nil);
}
