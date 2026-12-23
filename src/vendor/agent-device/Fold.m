#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <math.h>
#import <objc/message.h>

// Simulator HID entry points. fold-apply subscribes to CoreMotion before dispatch
// so a short hinge update cannot be lost between two simctl launches.
extern CFDataRef IOCFSerialize(CFTypeRef object, CFOptionFlags options);
extern CFTypeRef IOHIDEventCreateVendorDefinedEvent(CFAllocatorRef allocator, uint64_t timestamp,
    uint32_t usagePage, uint32_t usage, uint32_t version, const uint8_t *data,
    CFIndex length, uint32_t options);
extern CFTypeRef IOHIDEventCreateKeyboardEvent(CFAllocatorRef allocator, uint64_t timestamp,
    uint32_t usagePage, uint32_t usage, Boolean down, uint32_t options);
extern CFTypeRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
extern void IOHIDEventSystemClientDispatchEvent(CFTypeRef client, CFTypeRef event);

static BOOL sendControl(CFTypeRef client, NSString *source, NSString *type, id value) {
  NSDictionary *payload = @{
    @"provider": @"com.apple.Virtualization.VirtualMachines",
    @"source": source, @"type": type, @"value": value,
  };
  CFDataRef data = IOCFSerialize((__bridge CFTypeRef)payload, 1);
  if (!data) return NO;
  CFTypeRef event = IOHIDEventCreateVendorDefinedEvent(kCFAllocatorDefault,
      mach_absolute_time(), 0xff61, 0x5b, 0, CFDataGetBytePtr(data), CFDataGetLength(data), 0);
  if (event) IOHIDEventSystemClientDispatchEvent(client, event);
  CFRelease(data);
  if (!event) return NO;
  CFRelease(event);
  return YES;
}

static BOOL sendAngle(CFTypeRef client, double angle) {
  return sendControl(client, @"hinge-slider-control", @"range", @(angle));
}

static BOOL validNumber(id value) {
  return [value isKindOfClass:NSNumber.class] &&
      CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() && isfinite([value doubleValue]);
}

static NSArray *readFrames(NSString *argument) {
  NSNumber *preset = (@{@"closed": @0, @"half-open": @130, @"open": @180})[argument];
  if (preset) return @[@{@"atMs": @0, @"angle": preset}];
  id frames = [NSJSONSerialization JSONObjectWithData:[argument dataUsingEncoding:NSUTF8StringEncoding]
      options:0 error:NULL];
  if (![frames isKindOfClass:NSArray.class] || [frames count] < 2 || [frames count] > 64) return nil;
  double previous = -1;
  for (id frame in frames) {
    if (![frame isKindOfClass:NSDictionary.class] || [frame count] != 2 ||
        !validNumber(frame[@"atMs"]) || !validNumber(frame[@"angle"])) return nil;
    double time = [frame[@"atMs"] doubleValue], angle = [frame[@"angle"] doubleValue];
    if (time < 0 || time > 60000 || floor(time) != time || time <= previous ||
        (previous == -1 && time != 0) || angle < 0 || angle > 180) return nil;
    previous = time;
  }
  return frames;
}

static double angleAtTime(NSArray *frames, double elapsed) {
  NSUInteger segment = 0;
  while (segment + 1 < frames.count && [frames[segment + 1][@"atMs"] doubleValue] <= elapsed) segment++;
  double angle = [frames[segment][@"angle"] doubleValue];
  if (segment + 1 < frames.count) {
    double from = [frames[segment][@"atMs"] doubleValue];
    double to = [frames[segment + 1][@"atMs"] doubleValue];
    angle += ([frames[segment + 1][@"angle"] doubleValue] - angle) * (elapsed - from) / (to - from);
  }
  return angle;
}

static BOOL runFrames(CFTypeRef client, NSArray *frames) {
  mach_timebase_info_data_t clock;
  mach_timebase_info(&clock);
  uint64_t start = mach_absolute_time();
  double duration = [frames.lastObject[@"atMs"] doubleValue];
  double elapsed = 0;
  while (YES) {
    @autoreleasepool {
      if (!sendAngle(client, angleAtTime(frames, elapsed))) return NO;
    }
    if (elapsed >= duration) return YES;
    double now = (mach_absolute_time() - start) * clock.numer / (double)clock.denom / 1e6;
    // Absolute deadlines skip missed frames instead of extending the user's timeline.
    double next = fmin(duration, (floor(now * 60 / 1000) + 1) * 1000 / 60);
    mach_wait_until(start + (uint64_t)(next * 1e6 * clock.denom / clock.numer));
    elapsed = fmin(duration, (mach_absolute_time() - start) * clock.numer / (double)clock.denom / 1e6);
  }
}

static int dispatchEvents(BOOL (^send)(CFTypeRef client)) {
  CFTypeRef client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
  if (!client) return 1;
  BOOL dispatched = send(client);
  CFRelease(client);
  if (!dispatched) fprintf(stderr, "Unable to create simulator HID event\n");
  return dispatched ? 0 : 1;
}

static int runSet(NSString *argument) {
  NSArray *frames = readFrames(argument);
  if (!frames) {
    fprintf(stderr, "Expected a pose or 2-64 {atMs,angle} keyframes spanning 0 to at most 60000ms\n");
    return 2;
  }
  return dispatchEvents(^BOOL(CFTypeRef client) { return runFrames(client, frames); });
}

// The upside-down picker value is spelled "pud" on the wire; "portrait-upside-down" is
// ignored by the guest. It matters because each picker event rotates the display by
// (new - previous) picker value: without a 180 value, one of the four display orientations
// can never be landed (measured on iPhone Duo).
static int runRotate(NSString *orientation) {
  NSString *value = [orientation isEqualToString:@"portrait-upside-down"] ? @"pud" : orientation;
  if (![@[@"portrait", @"landscape-left", @"landscape-right", @"pud"] containsObject:value]) {
    fprintf(stderr, "Expected orientation portrait, landscape-left, landscape-right or portrait-upside-down\n");
    return 2;
  }
  return dispatchEvents(^BOOL(CFTypeRef client) {
    return sendControl(client, @"orientation-picker-control", @"enum", value);
  });
}

static BOOL sendHomeKey(CFTypeRef client, Boolean down) {
  // Consumer page Menu is the Home button. XCUIDevice's home press never reaches SpringBoard on
  // a foldable simulator (measured on iPhone Duo), while this key does.
  CFTypeRef event = IOHIDEventCreateKeyboardEvent(kCFAllocatorDefault, mach_absolute_time(),
      0x0c, 0x40, down, 0);
  if (!event) return NO;
  IOHIDEventSystemClientDispatchEvent(client, event);
  CFRelease(event);
  return YES;
}

// One press goes home; two quick presses open the app switcher.
static int runHome(NSString *argument) {
  int presses = [argument isEqualToString:@"1"] ? 1 : [argument isEqualToString:@"2"] ? 2 : 0;
  if (presses == 0) {
    fprintf(stderr, "Expected 1 or 2 home presses\n");
    return 2;
  }
  return dispatchEvents(^BOOL(CFTypeRef client) {
    for (int press = 0; press < presses; press++) {
      if (press > 0) usleep(150000);
      if (!sendHomeKey(client, true)) return NO;
      usleep(80000);
      if (!sendHomeKey(client, false)) return NO;
    }
    return YES;
  });
}

static BOOL responds(id target, SEL selector) {
  return target != nil && [target respondsToSelector:selector];
}

static id sendObject(id target, SEL selector) {
  return responds(target, selector) ? ((id (*)(id, SEL))objc_msgSend)(target, selector) : nil;
}

static id sendObjectWith(id target, SEL selector, id argument) {
  return responds(target, selector) ? ((id (*)(id, SEL, id))objc_msgSend)(target, selector, argument) : nil;
}

static BOOL printJSON(NSDictionary *payload) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
  if (!data) return NO;
  fwrite(data.bytes, 1, data.length, stdout);
  fputc('\n', stdout);
  return YES;
}

// One fresh CoreMotion observation, the source devicectl's hinge-angle stream relays. The manager
// delivers the current angle on subscription and then each change, so after `windowMs` the latest
// sample is where the hinge is now. A window spaces two reads of a moving hinge apart in time.
static int readHinge(NSString *windowArgument) {
  NSInteger windowMs = windowArgument ? windowArgument.integerValue : 0;
  if (windowArgument && (windowMs < 0 || windowMs > 5000 ||
      ![[@(windowMs) stringValue] isEqualToString:windowArgument])) {
    fprintf(stderr, "Expected a hinge read window from 0 to 5000ms\n");
    return 2;
  }
  dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_NOW);
  Class managerClass = NSClassFromString(@"CMAngleManager");
  SEL start = @selector(startAngleUpdatesToQueue:handler:);
  if (!managerClass || !responds(managerClass, @selector(isAvailable)) ||
      !((BOOL (*)(id, SEL))objc_msgSend)(managerClass, @selector(isAvailable)) ||
      ![managerClass instancesRespondToSelector:start]) {
    fprintf(stderr, "CMAngleManager is not available in this simulator runtime\n");
    return 3;
  }
  id manager = [managerClass new];
  NSOperationQueue *queue = [NSOperationQueue new];
  queue.maxConcurrentOperationCount = 1;
  dispatch_semaphore_t sampled = dispatch_semaphore_create(0);
  __block BOOL received = NO;
  __block double angle = NAN;
  __block BOOL valid = NO;
  // The handler's second argument is not an object; the block declares only the sample.
  void (^handler)(id) = ^(id sample) {
    if (!responds(sample, @selector(angleDegrees))) return;
    angle = ((float (*)(id, SEL))objc_msgSend)(sample, @selector(angleDegrees));
    valid = responds(sample, @selector(isAngleValid)) &&
        ((BOOL (*)(id, SEL))objc_msgSend)(sample, @selector(isAngleValid));
    if (!received) dispatch_semaphore_signal(sampled);
    received = YES;
  };
  ((void (*)(id, SEL, NSOperationQueue *, id))objc_msgSend)(manager, start, queue, handler);
  long timedOut = dispatch_semaphore_wait(sampled, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
  if (!timedOut && windowMs > 0) [NSThread sleepForTimeInterval:windowMs / 1000.0];
  if (responds(manager, @selector(stopAngleUpdates))) {
    ((void (*)(id, SEL))objc_msgSend)(manager, @selector(stopAngleUpdates));
  }
  [queue waitUntilAllOperationsAreFinished];
  if (timedOut) {
    fprintf(stderr, "CMAngleManager delivered no hinge sample within 3 seconds\n");
    return 4;
  }
  return printJSON(@{@"version": @1, @"angleDegrees": @(angle), @"angleValid": @(valid)}) ? 0 : 1;
}

// BacklightServices BLSBacklightState, named as CoreDevice's BacklightState union names it.
static NSString *backlightStateName(long state) {
  switch (state) {
    case 0: return @"off";
    case 1: return @"inactiveOn";
    case 2: return @"activeOn";
    case 3: return @"activeDimmed";
    default: return @"unknown";
  }
}

// The integrated panels in the shape of `devicectl device info displays`, read from the same guest
// sources dtdeviceinfod uses: CADisplay for identity and geometry, BLSBacklight for panel power.
// Every built-in panel gets an entry; a fact that cannot be read is omitted from its entry, so the
// host sees a partial panel instead of a missing one.
static NSDictionary *panelsSnapshot(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_NOW);
    dlopen("/System/Library/PrivateFrameworks/BacklightServices.framework/BacklightServices", RTLD_NOW);
  });
  Class displayClass = NSClassFromString(@"CADisplay");
  NSArray *displays = sendObject(displayClass, @selector(displays));
  if (![displays isKindOfClass:NSArray.class]) {
    fprintf(stderr, "CADisplay is not available in this simulator runtime\n");
    return nil;
  }
  Class backlightClass = NSClassFromString(@"BLSBacklight");
  Class referenceClass = NSClassFromString(@"BLSDisplayReference");
  id mainDisplay = sendObject(displayClass, @selector(mainDisplay));
  NSMutableArray *panels = [NSMutableArray array];
  for (id display in displays) {
    if (!responds(display, @selector(displayType))) {
      fprintf(stderr, "CADisplay cannot classify its displays in this simulator runtime\n");
      return nil;
    }
    // displayType 0 is a built-in panel; TVOut, wireless and resizable ports are not.
    if (((long (*)(id, SEL))objc_msgSend)(display, @selector(displayType)) != 0) continue;
    if (responds(display, @selector(isExternal)) &&
        ((BOOL (*)(id, SEL))objc_msgSend)(display, @selector(isExternal))) continue;
    NSMutableDictionary *panel = [@{
      @"type": @{@"integrated": @{}},
      @"primary": @([display isEqual:mainDisplay]),
    } mutableCopy];
    NSString *name = sendObject(display, @selector(name));
    if ([name isKindOfClass:NSString.class]) panel[@"name"] = name;
    NSString *identity = [sendObject(display, @selector(uniqueId)) description];
    if (identity.length) panel[@"uniqueId"] = identity;
    if (responds(display, @selector(displayId))) {
      panel[@"displayId"] = @(((unsigned (*)(id, SEL))objc_msgSend)(display, @selector(displayId)));
    }
    if (responds(display, @selector(nativeSize))) {
      CGSize size = ((CGSize (*)(id, SEL))objc_msgSend)(display, @selector(nativeSize));
      panel[@"nativeSize"] = @[@(size.width), @(size.height)];
    }
    if (responds(display, @selector(pointScale))) {
      panel[@"pointScale"] = @(((unsigned long (*)(id, SEL))objc_msgSend)(display, @selector(pointScale)));
    }
    NSString *orientation = sendObject(display, @selector(currentOrientation));
    if ([orientation isKindOfClass:NSString.class]) panel[@"currentOrientation"] = orientation;
    id reference = sendObjectWith(referenceClass, @selector(referenceForCADisplay:), display);
    id backlight = reference ? sendObjectWith(backlightClass, @selector(sharedBacklightForDisplay:), reference) : nil;
    panel[@"backlightState"] = responds(backlight, @selector(backlightState))
        ? backlightStateName(((long (*)(id, SEL))objc_msgSend)(backlight, @selector(backlightState)))
        : @"unknown";
    [panels addObject:panel];
  }
  return @{@"version": @1, @"displays": panels};
}

static NSArray *duoDisplays(void) {
  NSArray *panels = panelsSnapshot()[@"displays"];
  BOOL cover = NO, inner = NO;
  for (NSDictionary *panel in panels) {
    if ([panel[@"primary"] boolValue]) cover = YES;
    else inner = YES;
  }
  return cover && inner ? panels : nil;
}

static NSDictionary *litPanel(NSArray *panels) {
  NSDictionary *active = nil;
  for (NSDictionary *panel in panels) {
    NSString *state = panel[@"backlightState"];
    if (![@[@"activeOn", @"activeDimmed"] containsObject:state ?: @""]) continue;
    if (active) return nil;
    active = panel;
  }
  return active;
}

static BOOL validPose(NSString *pose) {
  return [@[@"closed", @"half-open", @"open"] containsObject:pose];
}

static int startFold(NSString *pose) {
  if (!validPose(pose)) return 2;
  if (duoDisplays()) return runSet(pose);
  fprintf(stderr, "This simulator does not report both an outer and an inner integrated display\n");
  return 3;
}

static int confirmFold(NSString *pose, BOOL apply) {
  if (!validPose(pose)) return 2;
  if (!duoDisplays()) {
    fprintf(stderr, "This simulator does not report both an outer and an inner integrated display\n");
    return 3;
  }
  dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_NOW);
  Class managerClass = NSClassFromString(@"CMAngleManager");
  SEL start = @selector(startAngleUpdatesToQueue:handler:);
  if (![managerClass instancesRespondToSelector:start] || !responds(managerClass, @selector(isAvailable)) ||
      !((BOOL (*)(id, SEL))objc_msgSend)(managerClass, @selector(isAvailable))) {
    fprintf(stderr, "CMAngleManager is not available in this simulator runtime\n");
    return 3;
  }

  id manager = [managerClass new];
  NSOperationQueue *queue = [NSOperationQueue new];
  queue.maxConcurrentOperationCount = 1;
  NSObject *lock = [NSObject new];
  __block double angle = NAN;
  __block double lastChangedAngle = NAN;
  __block NSTimeInterval lastChange = NSProcessInfo.processInfo.systemUptime;
  void (^observe)(id) = ^(id sample) {
    if (!responds(sample, @selector(angleDegrees)) || !responds(sample, @selector(isAngleValid)) ||
        !((BOOL (*)(id, SEL))objc_msgSend)(sample, @selector(isAngleValid))) return;
    double next = ((float (*)(id, SEL))objc_msgSend)(sample, @selector(angleDegrees));
    if (!isfinite(next)) return;
    @synchronized(lock) {
      if (!isfinite(lastChangedAngle) || fabs(lastChangedAngle - next) > 0.35) {
        lastChangedAngle = next;
        lastChange = NSProcessInfo.processInfo.systemUptime;
      }
      angle = next;
    }
  };
  ((void (*)(id, SEL, NSOperationQueue *, id))objc_msgSend)(manager, start, queue, observe);

  int status = apply ? runSet(pose) : 0;
  BOOL closed = [pose isEqualToString:@"closed"];
  BOOL open = [pose isEqualToString:@"open"];
  NSTimeInterval settleWindow = closed || open ? 0.12 : 0.20;
  NSDictionary *result = nil;
  NSNumber *coverID = nil;
  NSTimeInterval coverSince = 0;
  NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 3;
  double measured = NAN;
  while (!status && NSProcessInfo.processInfo.systemUptime < deadline) {
    @autoreleasepool {
      double quietFor;
      @synchronized(lock) {
        measured = angle;
        quietFor = NSProcessInfo.processInfo.systemUptime - lastChange;
      }
      BOOL within = closed ? measured <= 1 : open ? measured >= 179 : measured >= 115 && measured <= 145;
      if (within && quietFor >= settleWindow) {
        NSArray *panels = duoDisplays();
        NSDictionary *active = litPanel(panels);
        // Duo keeps the outgoing inner panel lit for several seconds. With
        // a settled 0° sensor, verify the same fully lit cover over multiple
        // samples instead of waiting for the inner backlight to time out.
        if (!active && closed) {
          NSDictionary *cover = nil;
          for (NSDictionary *panel in panels) {
            if ([panel[@"primary"] boolValue] && [panel[@"backlightState"] isEqual:@"activeOn"]) cover = panel;
          }
          NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
          if (![coverID isEqual:cover[@"displayId"]]) {
            coverID = cover[@"displayId"];
            coverSince = now;
          } else if (now - coverSince >= 0.16) {
            active = cover;
          }
        } else {
          coverID = nil;
        }
        if (active[@"displayId"] && [active[@"primary"] boolValue] == closed) {
          result = @{@"pose": pose, @"angleDegrees": @(measured), @"activePanel": active};
          break;
        }
      } else {
        coverID = nil;
      }
      [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.04]];
    }
  }
  if (responds(manager, @selector(stopAngleUpdates))) {
    ((void (*)(id, SEL))objc_msgSend)(manager, @selector(stopAngleUpdates));
  }
  [queue waitUntilAllOperationsAreFinished];
  if (status) return status;
  if (result) return printJSON(result) ? 0 : 1;
  fprintf(stderr, "Hinge change dispatched, but angle and lit panel did not settle in %s; last angle %.1f\n",
          pose.UTF8String, measured);
  return 4;
}

static int confirmOrientation(NSString *orientation) {
  NSString *expected = (@{@"portrait": @"rot0", @"landscape-left": @"rot270", @"landscape-right": @"rot90"})[orientation];
  if (!expected) return 2;
  NSString *innerPicker = (@{@"portrait": @"landscape-left", @"landscape-left": @"portrait-upside-down",
                              @"landscape-right": @"portrait"})[orientation];
  NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 8;
  NSNumber *dispatched = nil;
  while (NSProcessInfo.processInfo.systemUptime < deadline) {
    @autoreleasepool {
      NSDictionary *panel = litPanel(duoDisplays());
      if ([panel[@"currentOrientation"] isEqual:expected]) {
        return printJSON(@{@"orientation": orientation, @"activePanel": panel}) ? 0 : 1;
      }
      NSNumber *display = panel[@"displayId"];
      if (display && ![display isEqual:dispatched]) {
        int sent = runRotate([panel[@"primary"] boolValue] ? orientation : innerPicker);
        if (sent) return sent;
        dispatched = display;
      }
      [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.08]];
    }
  }
  fprintf(stderr, "The lit panel did not confirm %s. The foreground app may not support it.\n", orientation.UTF8String);
  return 4;
}

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    NSString *mode = argc >= 2 ? @(argv[1]) : nil;
    if ([mode isEqualToString:@"set"] && argc == 3) return runSet(@(argv[2]));
    if ([mode isEqualToString:@"rotate"] && argc == 3) return runRotate(@(argv[2]));
    if ([mode isEqualToString:@"home"] && argc == 3) return runHome(@(argv[2]));
    if ([mode isEqualToString:@"hinge"] && (argc == 2 || argc == 3)) {
      return readHinge(argc == 3 ? @(argv[2]) : nil);
    }
    if ([mode isEqualToString:@"panels"] && argc == 2) {
      NSDictionary *panels = panelsSnapshot();
      return panels && printJSON(panels) ? 0 : 1;
    }
    if ([mode isEqualToString:@"panels-watch"] && argc == 2) {
      // Reuse the simulator process across taps. Keep pumping display notifications
      // so a rotation or an inner/outer panel switch updates the next sample.
      for (;;) {
        @autoreleasepool {
          NSDictionary *panels = panelsSnapshot();
          if (!panels || !printJSON(panels) || fflush(stdout) != 0) return 1;
          NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.1];
          [NSRunLoop.currentRunLoop runUntilDate:deadline];
          [NSThread sleepUntilDate:deadline];
        }
      }
    }
    if ([mode isEqualToString:@"fold-start"] && argc == 3) return startFold(@(argv[2]));
    if ([mode isEqualToString:@"fold-apply"] && argc == 3) return confirmFold(@(argv[2]), YES);
    if ([mode isEqualToString:@"fold-confirm"] && argc == 3) return confirmFold(@(argv[2]), NO);
    if ([mode isEqualToString:@"orient"] && argc == 3) return confirmOrientation(@(argv[2]));
    fprintf(stderr,
        "Usage: fold-helper set <pose|keyframes-json> | fold-apply <pose> | fold-start <pose> | fold-confirm <pose> | rotate <orientation> | orient <orientation> | home <1|2> | hinge [window-ms] | panels | panels-watch\n");
    return 2;
  }
}
