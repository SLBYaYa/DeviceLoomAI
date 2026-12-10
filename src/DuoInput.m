// Host-side helper used by callers that already hold the selected simulator's input lease.
#import "TouchChannel.h"
#import <math.h>

extern BOOL SGLoadFrameworks(void);
extern NSArray *SGFetchBooted(void);

static BOOL SGParseFraction(const char *value, CGFloat *number) {
    char *end = NULL;
    double parsed = strtod(value, &end);
    if (end == value || *end || !isfinite(parsed) || parsed < 0 || parsed > 1) return NO;
    *number = parsed;
    return YES;
}

static void waitFor(NSTimeInterval duration) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:duration]];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if ((argc != 5 && argc != 7) || !SGLoadFrameworks()) return 2;
        NSString *udid = @(argv[1]).uppercaseString;
        NSString *uuid = @(argv[2]).uppercaseString;
        CGPoint start, end;
        if (![[NSUUID alloc] initWithUUIDString:uuid] ||
            !SGParseFraction(argv[3], &start.x) || !SGParseFraction(argv[4], &start.y)) return 2;
        BOOL drag = argc == 7;
        end = start;
        if (drag && (!SGParseFraction(argv[5], &end.x) || !SGParseFraction(argv[6], &end.y))) return 2;
        for (NSDictionary *record in SGFetchBooted()) {
            if (![record[@"udid"] isEqual:udid] || ![record[@"foldable"] boolValue]) continue;
            SGTouchChannel *channel = [[SGTouchChannel alloc] initWithDevice:record[@"dev"]];
            channel.displayUUID = uuid;
            [channel prepare];
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:4];
            while (!channel.readyForTouch && deadline.timeIntervalSinceNow > 0) waitFor(0.02);
            if (![channel beginAt:start]) { fprintf(stderr, "Selected Duo digitizer is unavailable\n"); return 1; }
            if (drag) {
                for (int i = 1; i <= 18; i++) {
                    waitFor(0.3 / 18);
                    [channel moveTo:CGPointMake(start.x + (end.x - start.x) * i / 18,
                                                start.y + (end.y - start.y) * i / 18)];
                }
            } else { waitFor(0.06); }
            [channel endAt:end];
            waitFor(0.05);
            return 0;
        }
        fprintf(stderr, "Selected Duo simulator is not booted\n");
        return 1;
    }
}
