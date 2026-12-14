#import <Cocoa/Cocoa.h>
#import "SimulatorFramebuffer.h"

NS_ASSUME_NONNULL_BEGIN
typedef NS_ENUM(uint64_t, SGTouchEdge) {
    SGTouchEdgeNone = 0,
    SGTouchEdgeTop = 1,
    SGTouchEdgeLeft = 2,
    SGTouchEdgeBottom = 3,
    SGTouchEdgeRight = 4,
};

// Owned by one simulator tile. Gesture methods are called on the AppKit thread.
@interface SGTouchChannel : NSObject
- (instancetype)initWithDevice:(id)device NS_SWIFT_NAME(init(device:));
@property(nonatomic, copy, nullable) NSString *displayUUID;
@property(nonatomic, readonly) BOOL readyForTouch;
@property(nonatomic, readonly) BOOL readyForKeyboard;
@property(nonatomic, readonly) BOOL hasHardwareKeyboard;
- (void)prepare;
- (void)prepareHardwareKeyboard;
- (void)detachHardwareKeyboard;
- (BOOL)beginAt:(CGPoint)point NS_SWIFT_NAME(begin(at:));
- (BOOL)beginAt:(CGPoint)point edge:(SGTouchEdge)edge NS_SWIFT_NAME(begin(at:edge:));
- (void)moveTo:(CGPoint)point NS_SWIFT_NAME(move(to:));
- (void)endAt:(CGPoint)point NS_SWIFT_NAME(end(at:));
- (BOOL)pressHomeCount:(NSUInteger)count completion:(dispatch_block_t)completion NS_SWIFT_NAME(pressHome(count:completion:));
- (void)pressKeyboardUsage:(NSUInteger)usage modifiers:(NSArray<NSNumber *> *)modifiers
    NS_SWIFT_NAME(pressKeyboard(usage:modifiers:));
- (void)pasteWithHardwareKeyboard;
@end
NS_ASSUME_NONNULL_END

#import "AndroidVideo.h"
