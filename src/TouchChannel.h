#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN
// Owned by one simulator tile. Gesture methods are called on the AppKit thread.
@interface SGTouchChannel : NSObject
- (instancetype)initWithDevice:(id)device NS_SWIFT_NAME(init(device:));
@property(nonatomic, copy, nullable) NSString *displayUUID;
@property(nonatomic, readonly) BOOL readyForTouch;
- (void)prepare;
- (BOOL)beginAt:(CGPoint)point NS_SWIFT_NAME(begin(at:));
- (void)moveTo:(CGPoint)point NS_SWIFT_NAME(move(to:));
- (void)endAt:(CGPoint)point NS_SWIFT_NAME(end(at:));
@end
NS_ASSUME_NONNULL_END

#import "AndroidVideo.h"
