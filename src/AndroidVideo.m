#import "AndroidVideo.h"
#import <VideoToolbox/VideoToolbox.h>

static NSUInteger findStart(const uint8_t *bytes, NSUInteger length, NSUInteger from, NSUInteger *header) {
    for (NSUInteger index = from; index + 2 < length; index++) {
        if (bytes[index] || bytes[index + 1]) continue;
        if (bytes[index + 2] == 1) {
            *header = index + 3;
            return index;
        }
        if (bytes[index + 2] == 0 && index + 3 < length && bytes[index + 3] == 1) {
            *header = index + 4;
            return index;
        }
    }
    return NSNotFound;
}

@implementation SGAndroidVideo {
    NSMutableData *_buffer;
    NSMutableData *_sample;
    NSData *_sps;
    NSData *_pps;
    CMVideoFormatDescriptionRef _format;
    VTDecompressionSessionRef _session;
    void (^_output)(CVPixelBufferRef);
}

- (instancetype)initWithOutput:(void (^)(CVPixelBufferRef))output {
    if ((self = [super init])) {
        _buffer = [NSMutableData data];
        _sample = [NSMutableData data];
        _output = [output copy];
    }
    return self;
}

- (void)resetSession {
    if (_session) {
        VTDecompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
    if (_format) {
        CFRelease(_format);
        _format = NULL;
    }
}

- (BOOL)setupSession {
    if (_session) return YES;
    if (!_sps || !_pps) return NO;
    const uint8_t *parameters[] = {_sps.bytes, _pps.bytes};
    size_t sizes[] = {_sps.length, _pps.length};
    OSStatus result = CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, parameters, sizes, 4, &_format);
    if (result != noErr) return NO;
    NSDictionary *pixels = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    result = VTDecompressionSessionCreate(NULL, _format, NULL, (__bridge CFDictionaryRef)pixels, NULL, &_session);
    if (result != noErr) {
        [self resetSession];
        return NO;
    }
    VTSessionSetProperty(_session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    return YES;
}

- (void)decodeSample {
    NSUInteger length = _sample.length;
    if (!length) return;
    if ([self setupSession]) {
        CMBlockBufferRef data = NULL;
        OSStatus result = CMBlockBufferCreateWithMemoryBlock(NULL, NULL, length, NULL, NULL, 0, length,
                                                             kCMBlockBufferAssureMemoryNowFlag, &data);
        if (result == noErr) {
            result = CMBlockBufferReplaceDataBytes(_sample.bytes, data, 0, length);
            CMSampleBufferRef sample = NULL;
            size_t sampleSize = length;
            CMSampleTimingInfo timing = {kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid};
            if (result == noErr && CMSampleBufferCreateReady(NULL, data, _format, 1, 1, &timing,
                                                             1, &sampleSize, &sample) == noErr) {
                void (^output)(CVPixelBufferRef) = _output;
                VTDecompressionSessionDecodeFrameWithOutputHandler(_session, sample,
                   kVTDecodeFrame_EnableAsynchronousDecompression, NULL,
                   ^(OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef buffer, CMTime pts, CMTime duration) {
                       if (status == noErr && buffer) output(buffer);
                   });
                CFRelease(sample);
            }
            CFRelease(data);
        }
    }
    [_sample setLength:0];
}

static BOOL startsPicture(const uint8_t *nal, NSUInteger length) {
    if (length < 2) return NO;
    int type = nal[0] & 0x1f;
    // first_mb_in_slice is unsigned Exp-Golomb. Its one-bit representation is zero.
    return (type == 1 || type == 5) && (nal[1] & 0x80);
}

- (void)consumeNAL:(const uint8_t *)nal length:(NSUInteger)length {
    if (length < 2) return;
    int type = nal[0] & 0x1f;
    if (type == 7 || type == 8) {
        [self decodeSample];
        NSData *parameter = [NSData dataWithBytes:nal length:length];
        if (type == 7 && ![_sps isEqual:parameter]) { _sps = parameter; [self resetSession]; }
        if (type == 8 && ![_pps isEqual:parameter]) { _pps = parameter; [self resetSession]; }
        return;
    }
    if (type == 9 || startsPicture(nal, length)) [self decodeSample];
    if (type == 1 || type == 5) {
        if (_sample.length + length > 8 * 1024 * 1024) {
            [_sample setLength:0];
            return;
        }
        uint32_t size = CFSwapInt32HostToBig((uint32_t)length);
        [_sample appendBytes:&size length:sizeof(size)];
        [_sample appendBytes:nal length:length];
    }
}

- (void)feed:(NSData *)bytes {
    [_buffer appendData:bytes];
    NSUInteger length = _buffer.length;
    const uint8_t *raw = _buffer.bytes;
    NSUInteger header = 0;
    NSUInteger start = findStart(raw, length, 0, &header);
    if (start == NSNotFound) {
        if (length > 3) [_buffer replaceBytesInRange:NSMakeRange(0, length - 3) withBytes:NULL length:0];
        return;
    }
    for (;;) {
        NSUInteger nextHeader = 0;
        NSUInteger next = findStart(raw, length, header, &nextHeader);
        if (next == NSNotFound) break;
        [self consumeNAL:raw + header length:next - header];
        start = next;
        header = nextHeader;
    }
    if (length > header && (startsPicture(raw + header, length - header) || (raw[header] & 0x1f) == 9)) {
        [self decodeSample];
    }
    // Keep at most one unfinished NAL. Limit malformed streams without allocating indefinitely.
    if (length - start > 8 * 1024 * 1024) [_buffer setLength:0];
    else if (start) [_buffer replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
}

- (void)feedAccessUnit:(NSData *)bytes {
    if (bytes.length > 8 * 1024 * 1024) return;
    const uint8_t *raw = bytes.bytes;
    NSUInteger header = 0;
    if (findStart(raw, bytes.length, 0, &header) == NSNotFound) return;
    while (header < bytes.length) {
        NSUInteger nextHeader = 0;
        NSUInteger end = findStart(raw, bytes.length, header, &nextHeader);
        if (end == NSNotFound) {
            [self consumeNAL:raw + header length:bytes.length - header];
            break;
        }
        [self consumeNAL:raw + header length:end - header];
        header = nextHeader;
    }
    // Unlike raw screenrecord output, the packet already delimits the last NAL.
    [self decodeSample];
}

- (void)dealloc {
    [self resetSession];
}
@end
