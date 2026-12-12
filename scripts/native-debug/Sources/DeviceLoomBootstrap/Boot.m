#import "DeviceLoomBootstrap.h"
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>

#if TARGET_OS_SIMULATOR
__attribute__((constructor)) static void Bootstrap(void) {
    if (getenv("DEVICELOOM_NATIVE_DEBUG")) deviceLoomStart();
}
#endif
