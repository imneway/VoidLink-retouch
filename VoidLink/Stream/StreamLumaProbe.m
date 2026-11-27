//
//  StreamLumaProbe.m
//  VoidLink
//

#import "StreamLumaProbe.h"
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>

static const CFTimeInterval kProbeInterval = 0.1;
// Source samples per output pixel along each axis (grid average).
static const int kSubSamples = 4;

static BOOL ProbeFormatIsWide(OSType fmt) {
    switch (fmt) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            return YES;
        default:
            return NO;
    }
}

static BOOL ProbeFormatIsFullRange(OSType fmt) {
    switch (fmt) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr8PlanarFullRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            return YES;
        default:
            return NO;
    }
}

@implementation StreamLumaProbe {
    dispatch_queue_t _queue;
    atomic_bool _enabledFlag;
    atomic_bool _busy;
    CFTimeInterval _lastOffer;          // @synchronized(self)
    // @synchronized(self)
    uint8_t _px[StreamLumaProbeWidth * StreamLumaProbeMaxHeight];
    int _w, _h;
    uint64_t _seq;
    CFTimeInterval _madeAt;
}

+ (instancetype)shared {
    static StreamLumaProbe *probe;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ probe = [[StreamLumaProbe alloc] init]; });
    return probe;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.voidlink.lumaprobe", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    }
    return self;
}

- (BOOL)enabled { return atomic_load(&_enabledFlag); }
- (void)setEnabled:(BOOL)enabled { atomic_store(&_enabledFlag, enabled); }

- (void)offerPixelBuffer:(CVPixelBufferRef)pixelBuffer {
    if (!pixelBuffer || !atomic_load(&_enabledFlag)) return;
    CFTimeInterval now = CACurrentMediaTime();
    @synchronized (self) {
        if (now - _lastOffer < kProbeInterval) return;
        _lastOffer = now;
    }
    bool expected = false;
    if (!atomic_compare_exchange_strong(&_busy, &expected, true)) return;
    CVPixelBufferRetain(pixelBuffer);
    dispatch_async(_queue, ^{
        [self reduce:pixelBuffer];
        CVPixelBufferRelease(pixelBuffer);
        atomic_store(&self->_busy, false);
    });
}

- (void)reduce:(CVPixelBufferRef)pb {
    if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return;
    OSType fmt = CVPixelBufferGetPixelFormatType(pb);
    BOOL bgra = (fmt == kCVPixelFormatType_32BGRA);
    const uint8_t *base; size_t stride, width, height;
    if (CVPixelBufferIsPlanar(pb)) {
        base = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        width = CVPixelBufferGetWidthOfPlane(pb, 0);
        height = CVPixelBufferGetHeightOfPlane(pb, 0);
    } else {
        base = CVPixelBufferGetBaseAddress(pb);
        stride = CVPixelBufferGetBytesPerRow(pb);
        width = CVPixelBufferGetWidth(pb);
        height = CVPixelBufferGetHeight(pb);
    }
    if (!base || width < 16 || height < 16 || (!bgra && !CVPixelBufferIsPlanar(pb))) {
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        return;
    }
    BOOL wide = ProbeFormatIsWide(fmt), full = bgra || ProbeFormatIsFullRange(fmt);
    int w = StreamLumaProbeWidth;
    int h = (int)lround((double)w * height / width);
    h = h < 3 ? 3 : h > StreamLumaProbeMaxHeight ? StreamLumaProbeMaxHeight : h;
    uint8_t out[StreamLumaProbeWidth * StreamLumaProbeMaxHeight];
    for (int oy = 0; oy < h; oy++) {
        for (int ox = 0; ox < w; ox++) {
            unsigned sum = 0;
            for (int sy = 0; sy < kSubSamples; sy++) {
                size_t y = (size_t)(((oy * kSubSamples + sy) * 2 + 1) * height / (2 * h * kSubSamples));
                const uint8_t *row = base + y * stride;
                for (int sx = 0; sx < kSubSamples; sx++) {
                    size_t x = (size_t)(((ox * kSubSamples + sx) * 2 + 1) * width / (2 * w * kSubSamples));
                    unsigned v;
                    if (bgra) { const uint8_t *p = row + 4 * x; v = (19u * p[0] + 183u * p[1] + 54u * p[2]) >> 8; }
                    else if (wide) v = ((const uint16_t *)row)[x] >> 8;
                    else v = row[x];
                    sum += v;
                }
            }
            int v = (int)(sum / (kSubSamples * kSubSamples));
            if (!full) v = (v - 16) * 255 / 219;     // video range 16..235 -> 0..255
            out[oy * w + ox] = (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    @synchronized (self) {
        memcpy(_px, out, (size_t)(w * h));
        _w = w; _h = h; _seq++; _madeAt = CACurrentMediaTime();
    }
}

- (uint64_t)readInto:(uint8_t *)out capacity:(int)cap width:(int *)w height:(int *)h age:(CFTimeInterval *)age {
    @synchronized (self) {
        uint64_t s = _seq; int n = _w * _h;
        if (s && out && cap >= n) memcpy(out, _px, (size_t)n); else s = 0;
        if (w) *w = _w;
        if (h) *h = _h;
        if (age) *age = s ? CACurrentMediaTime() - _madeAt : 0;
        return s;
    }
}

@end
