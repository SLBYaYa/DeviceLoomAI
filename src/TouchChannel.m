#import "TouchChannel.h"
#import <xpc/xpc.h>
#import <objc/message.h>
#import <dlfcn.h>

static NSString *const digitizer = @"com.apple.coredevice.feature.remote.hid.digitizer";
static NSString *const universalHID = @"com.apple.coredevice.feature.remote.universalhidservice";
static const uint64_t keyboardService = 0x201;

// The simulator service and event schema are documented by idb's
// SimulatorDigitizerHIDTransport and SimulatorXPCConnection.
static xpc_object_t message(const char *type, BOOL barrier, xpc_object_t payload) {
    xpc_object_t result = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(result, "messageType", type);
    xpc_dictionary_set_string(result, "featureIdentifier", digitizer.UTF8String);
    xpc_dictionary_set_bool(result, "isBarrier", barrier);
    xpc_dictionary_set_value(result, "payload", payload);
    return result;
}

static void touch(xpc_connection_t channel, uint64_t phase, CGPoint point, uint64_t target, SGTouchEdge edge) {
    xpc_object_t position = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_double(position, "x", point.x);
    xpc_dictionary_set_double(position, "y", point.y);
    xpc_object_t payload = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(payload, "pointOne", position);
    xpc_dictionary_set_uint64(payload, "edge", edge);
    xpc_dictionary_set_uint64(payload, "target", target);
    xpc_dictionary_set_uint64(payload, "eventType", phase);
    xpc_connection_send_message(channel, message("IndigoDigitizerEvent", NO, payload));
}

static void homeButton(xpc_connection_t channel, bool down) {
    xpc_object_t payload = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(payload, "usagePage", 0x0c);
    xpc_dictionary_set_uint64(payload, "usageCode", 0x40);
    xpc_dictionary_set_uint64(payload, "state", down ? 1 : 2);
    xpc_connection_send_message(channel, message("IndigoButtonEvent", NO, payload));
}

static void keyboard(xpc_connection_t channel, uint64_t usage, bool pressed) {
    xpc_object_t payload = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(payload, "usageCode", usage);
    xpc_dictionary_set_uint64(payload, "state", pressed ? 1 : 2);
    xpc_connection_send_message(channel, message("IndigoKeyboardButtonEvent", NO, payload));
}

static xpc_object_t tagged(const char *type, xpc_object_t value) {
    xpc_object_t result = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(result, type, value);
    return result;
}

// Universal HID uses the request envelopes and bitmap report documented by idb.
static xpc_object_t keyboardRequest(const char *operation, xpc_object_t arguments) {
    xpc_object_t envelope = tagged("payload", tagged(operation, arguments));
    xpc_dictionary_set_bool(envelope, "isBarrier", false);
    return envelope;
}

static xpc_object_t attachKeyboardRequest(void) {
    xpc_object_t properties = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(properties, "_ServiceID", tagged("uint", xpc_uint64_create(keyboardService)));
    xpc_dictionary_set_value(properties, "Product", tagged("string", xpc_string_create("DeviceLoomAI keyboard")));
    xpc_dictionary_set_value(properties, "Transport", tagged("string", xpc_string_create("CoreDevice")));
    xpc_dictionary_set_value(properties, "DeviceTypeHint", tagged("string", xpc_string_create("Keyboard")));
    xpc_dictionary_set_value(properties, "PrimaryUsagePage", tagged("int", xpc_int64_create(1)));
    xpc_dictionary_set_value(properties, "PrimaryUsage", tagged("int", xpc_int64_create(6)));
    xpc_object_t pair = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(pair, "DeviceUsagePage", tagged("int", xpc_int64_create(1)));
    xpc_dictionary_set_value(pair, "DeviceUsage", tagged("int", xpc_int64_create(6)));
    xpc_object_t pairs = xpc_array_create(NULL, 0);
    xpc_array_append_value(pairs, tagged("dictionary", pair));
    xpc_dictionary_set_value(properties, "DeviceUsagePairs", tagged("array", pairs));
    return keyboardRequest("createService", tagged("_0", tagged("_CoreDevice_codablePropertyStorage", properties)));
}

static void sendKeyboardReport(xpc_connection_t channel, const uint8_t report[31]) {
    xpc_object_t arguments = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_data(arguments, "_0", report, 31);
    xpc_dictionary_set_uint64(arguments, "_1", keyboardService);
    xpc_connection_send_message(channel, keyboardRequest("send", arguments));
}

@implementation SGTouchChannel {
    id _device;
    dispatch_queue_t _queue;
    xpc_connection_t _pending; // accessed only on _queue
    xpc_connection_t _ready;   // published on main, after the service replies
    xpc_connection_t _contact; // same connection from down to up
    CGPoint _lastPoint;
    NSDictionary<NSString *, NSNumber *> *_targets;
    uint64_t _contactTarget;
    SGTouchEdge _contactEdge;
    NSTimeInterval _nextHomePress;
    NSTimeInterval _nextTargetQuery;
    NSTimeInterval _nextAttempt;
    NSUInteger _generation;
    xpc_connection_t _hardwareKeyboard;
    NSUInteger _keyboardGeneration;
    BOOL _keyboardConnecting;
    NSTimeInterval _retryKeyboardAt;
}

@synthesize displayUUID = _displayUUID;

- (instancetype)initWithDevice:(id)device {
    if ((self = [super init])) {
        _device = device;
        _queue = dispatch_queue_create("SimGrid.digitizer", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)setDisplayUUID:(NSString *)displayUUID {
    if (_displayUUID == displayUUID || [_displayUUID isEqualToString:displayUUID]) return;
    if (_contact) [self endAt:_lastPoint];
    _displayUUID = [displayUUID copy];
    // connectedServices returns both Duo touchscreens. Reuse their UUID mappings
    // across hinge changes instead of re-enumerating HID during each transition.
    _nextTargetQuery = 0;
}

- (void)prepare {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (_displayUUID && !_targets[_displayUUID] && now >= _nextTargetQuery) {
        _nextTargetQuery = now + 0.8;
        NSString *display = _displayUUID;
        dispatch_async(_queue, ^{ [self queryTargetsForDisplay:display]; });
    }
    if (_ready || NSProcessInfo.processInfo.systemUptime < _nextAttempt) return;
    _nextAttempt = NSProcessInfo.processInfo.systemUptime + 8;
    NSUInteger generation = ++_generation;
    dispatch_async(_queue, ^{ [self connect:generation]; });
}

- (xpc_connection_t)channelForService:(NSString *)service {
    typedef void *(*MakeEndpoint)(mach_port_t, uint64_t, uint64_t);
    MakeEndpoint endpointFromPort = (MakeEndpoint)dlsym(RTLD_DEFAULT, "xpc_endpoint_create_mach_port_4sim");
    void (*enableHost)(xpc_connection_t) = dlsym(RTLD_DEFAULT, "xpc_connection_enable_sim2host_4sim");
    SEL lookup = NSSelectorFromString(@"lookup:error:");
    if (!endpointFromPort || !enableHost || ![_device respondsToSelector:lookup]) return nil;
    NSError *error = nil;
    mach_port_t port = ((mach_port_t (*)(id,SEL,id,NSError **))objc_msgSend)(_device, lookup, service, &error);
    if (!MACH_PORT_VALID(port)) return nil;
    xpc_endpoint_t endpoint = (__bridge_transfer xpc_endpoint_t)endpointFromPort(port, 0, 0);
    if (!endpoint) return nil;
    xpc_connection_t channel = xpc_connection_create_from_endpoint(endpoint);
    if (!channel) return nil;
    enableHost(channel);
    xpc_connection_set_target_queue(channel, _queue);
    return channel;
}

- (void)queryTargetsForDisplay:(NSString *)display {
    xpc_connection_t channel = [self channelForService:universalHID];
    if (!channel) return;
    xpc_connection_set_event_handler(channel, ^(xpc_object_t event) {});
    xpc_connection_activate(channel);
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_bool(request, "isBarrier", false);
    xpc_object_t payload = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_value(payload, "connectedServices", xpc_dictionary_create(NULL, NULL, 0));
    xpc_dictionary_set_value(request, "payload", payload);
    xpc_connection_send_message_with_reply(channel, request, _queue, ^(xpc_object_t reply) {
        xpc_connection_cancel(channel);
        if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY) return;
        xpc_object_t services = xpc_dictionary_get_array(reply, "connectedServices");
        if (!services) return;
        NSMutableDictionary *targets = [NSMutableDictionary dictionary];
        for (size_t i = 0; i < xpc_array_get_count(services); i++) {
            xpc_object_t service = xpc_array_get_value(services, i);
            if (xpc_get_type(service) != XPC_TYPE_DICTIONARY ||
                xpc_dictionary_get_uint64(service, "PrimaryUsagePage") != 13 ||
                xpc_dictionary_get_uint64(service, "PrimaryUsage") != 4) continue;
            uint64_t serviceID = xpc_dictionary_get_uint64(service, "_ServiceID");
            const char *uuid = xpc_dictionary_get_string(service, "displayUUID");
            if (uuid && (serviceID & ~0xffULL) == 0x100 && (serviceID & 0xff))
                targets[@(uuid).uppercaseString] = @(serviceID & 0xff);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([self->_displayUUID isEqualToString:display]) self->_targets = [targets copy];
        });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), _queue, ^{ xpc_connection_cancel(channel); });
}

- (void)connect:(NSUInteger)generation {
    xpc_connection_t channel = [self channelForService:digitizer];
    if (!channel) return;
    __weak SGTouchChannel *weakSelf = self;
    xpc_connection_set_event_handler(channel, ^(xpc_object_t event) {
        if (xpc_get_type(event) != XPC_TYPE_ERROR) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            SGTouchChannel *owner = weakSelf;
            if (owner && owner->_generation == generation) {
                owner->_ready = nil;
                owner->_contact = nil;
                owner->_targets = nil;
                owner->_nextTargetQuery = 0;
                ++owner->_generation;
            }
        });
    });
    xpc_connection_activate(channel);
    _pending = channel;
    xpc_object_t payload = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(payload, "usageCode", 0);
    xpc_dictionary_set_uint64(payload, "state", 2);
    xpc_connection_send_message_with_reply(channel, message("IndigoKeyboardButtonEvent", YES, payload), _queue, ^(xpc_object_t reply) {
        SGTouchChannel *owner = weakSelf;
        if (!owner || owner->_pending != channel) return;
        owner->_pending = nil;
        if (xpc_get_type(reply) == XPC_TYPE_ERROR) { xpc_connection_cancel(channel); return; }
        // Give the newly activated guest time to open the digitizer before first contact.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (owner->_generation == generation) owner->_ready = channel;
        });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), _queue, ^{
        SGTouchChannel *owner = weakSelf;
        if (owner && owner->_pending == channel) {
            owner->_pending = nil;
            xpc_connection_cancel(channel);
        }
    });
}

- (BOOL)readyForTouch {
    return _ready && (!_displayUUID || _targets[_displayUUID]);
}

- (BOOL)readyForKeyboard { return _ready != nil; }
- (BOOL)hasHardwareKeyboard { return _hardwareKeyboard != nil; }

- (void)prepareHardwareKeyboard {
    if (_hardwareKeyboard || _keyboardConnecting || NSProcessInfo.processInfo.systemUptime < _retryKeyboardAt) return;
    _keyboardConnecting = YES;
    NSUInteger generation = ++_keyboardGeneration;
    __weak SGTouchChannel *weakSelf = self;
    dispatch_async(_queue, ^{
        SGTouchChannel *owner = weakSelf;
        if (!owner) return;
        xpc_connection_t connection = [owner channelForService:universalHID];
        void (^publish)(BOOL) = ^(BOOL available) {
            dispatch_async(dispatch_get_main_queue(), ^{
                SGTouchChannel *current = weakSelf;
                if (current && current->_keyboardGeneration == generation) {
                    current->_keyboardConnecting = NO;
                    current->_hardwareKeyboard = available ? connection : nil;
                    if (!available) current->_retryKeyboardAt = NSProcessInfo.processInfo.systemUptime + 3;
                } else if (available) {
                    xpc_connection_cancel(connection);
                }
            });
        };
        if (!connection) { publish(NO); return; }
        __block BOOL resolved = NO;
        xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
            if (xpc_get_type(event) != XPC_TYPE_ERROR) return;
            resolved = YES;
            xpc_connection_cancel(connection);
            publish(NO);
        });
        xpc_connection_activate(connection);
        xpc_connection_send_message_with_reply(connection, attachKeyboardRequest(), owner->_queue, ^(xpc_object_t reply) {
            if (resolved) return;
            resolved = YES;
            BOOL available = xpc_get_type(reply) == XPC_TYPE_DICTIONARY &&
                             xpc_dictionary_get_uint64(reply, "serviceID") == keyboardService;
            if (!available) xpc_connection_cancel(connection);
            publish(available);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1800 * NSEC_PER_MSEC), owner->_queue, ^{
            if (resolved) return;
            resolved = YES;
            xpc_connection_cancel(connection);
            publish(NO);
        });
    });
}

- (void)detachHardwareKeyboard {
    ++_keyboardGeneration;
    _keyboardConnecting = NO;
    if (_hardwareKeyboard) xpc_connection_cancel(_hardwareKeyboard);
    _hardwareKeyboard = nil;
}

- (void)pasteWithHardwareKeyboard {
    if (!_hardwareKeyboard) return;
    const NSUInteger command = 227, v = 25;
    uint8_t report[31] = {1};
    report[1 + command / 8] = 1 << (command % 8);
    sendKeyboardReport(_hardwareKeyboard, report);
    report[1 + v / 8] = 1 << (v % 8);
    sendKeyboardReport(_hardwareKeyboard, report);
    report[1 + v / 8] = 0;
    sendKeyboardReport(_hardwareKeyboard, report);
    report[1 + command / 8] = 0;
    sendKeyboardReport(_hardwareKeyboard, report);
}

- (void)pressKeyboardUsage:(NSUInteger)usage modifiers:(NSArray<NSNumber *> *)modifiers {
    xpc_connection_t channel = _ready;
    if (!channel) return;
    for (NSNumber *modifier in modifiers) keyboard(channel, modifier.unsignedLongLongValue, true);
    keyboard(channel, usage, true);
    keyboard(channel, usage, false);
    for (NSNumber *modifier in modifiers.reverseObjectEnumerator) {
        keyboard(channel, modifier.unsignedLongLongValue, false);
    }
}

- (BOOL)beginAt:(CGPoint)point {
    return [self beginAt:point edge:SGTouchEdgeNone];
}

- (BOOL)beginAt:(CGPoint)point edge:(SGTouchEdge)edge {
    NSNumber *target = _displayUUID ? _targets[_displayUUID] : @0;
    if (!_ready || !target) return NO;
    if (_contact) [self endAt:_lastPoint];
    _contact = _ready;
    _contactTarget = target.unsignedLongLongValue;
    _contactEdge = edge;
    _lastPoint = point;
    touch(_contact, 0, point, _contactTarget, _contactEdge);
    return YES;
}
- (void)moveTo:(CGPoint)point {
    if (!_contact) return;
    _lastPoint = point;
    touch(_contact, 1, point, _contactTarget, _contactEdge);
}
- (void)endAt:(CGPoint)point {
    if (!_contact) return;
    touch(_contact, 2, point, _contactTarget, _contactEdge);
    _contact = nil;
}

- (BOOL)pressHomeCount:(NSUInteger)count completion:(dispatch_block_t)completion {
    xpc_connection_t channel = _ready;
    if (!channel || count < 1 || count > 2) return NO;
    const NSTimeInterval pulse = 0.045, spacing = 0.135;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSTimeInterval start = MAX(0, _nextHomePress - now);
    _nextHomePress = now + start + (count - 1) * spacing + pulse + 0.020;
    for (NSUInteger i = 0; i < count; i++) {
        NSTimeInterval downAt = start + i * spacing;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(downAt * NSEC_PER_SEC)), _queue, ^{
            homeButton(channel, true);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((downAt + pulse) * NSEC_PER_SEC)), _queue, ^{
            homeButton(channel, false);
            if (i + 1 == count) {
                // Retain the channel owner until the final release has been sent.
                dispatch_async(dispatch_get_main_queue(), ^{ (void)self; completion(); });
            }
        });
    }
    return YES;
}

- (void)dealloc {
    if (_contact) touch(_contact, 2, _lastPoint, _contactTarget, _contactEdge);
    if (_ready) xpc_connection_cancel(_ready);
    if (_pending) xpc_connection_cancel(_pending);
    if (_hardwareKeyboard) xpc_connection_cancel(_hardwareKeyboard);
}
@end
