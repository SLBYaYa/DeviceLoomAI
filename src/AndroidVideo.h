#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

// Decodes the Annex B stream emitted by Android's screenrecord. Feed from one queue.
@interface SGAndroidVideo : NSObject
- (instancetype)initWithOutput:(void (^)(CVPixelBufferRef))output NS_SWIFT_NAME(init(output:));
- (void)feed:(NSData *)bytes;
- (void)feedAccessUnit:(NSData *)bytes;
@end

NS_ASSUME_NONNULL_END
