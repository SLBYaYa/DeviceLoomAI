#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>

NS_ASSUME_NONNULL_BEGIN
@interface SGFramebufferObservation : NSObject
- (void)invalidate;
@end

SGFramebufferObservation *_Nullable SGObserveFramebuffer(id port, dispatch_queue_t queue,
    dispatch_block_t frameReady, void (^surfaceChanged)(IOSurfaceRef _Nullable));
void SGRefreshFramebufferLayer(CALayer *layer);
NS_ASSUME_NONNULL_END
