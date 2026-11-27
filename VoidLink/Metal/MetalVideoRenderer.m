//
//  MetalVideoRenderer.m
//
//  Created by Andy Grundman.
//  Ported to VoidLink by Acaki.
//  Copyright (c) 2025 Moonlight Stream. All rights reserved.
//

#import "MetalVideoRenderer.h"
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <simd/simd.h>
#import "ImGuiPlots.h"

#include <Limelight.h>

#define MAX_VIDEO_PLANES 3

// Layout must match CscParams in Shaders.metal / Shaders-Linear.metal.
struct CscParams {
    vector_float3 matrix[3];
    vector_float3 offsets;
    vector_float2 chromaOffset;
};

struct ParamBuffer {
    struct CscParams cscParams;
};

// What a decoded pixel buffer actually holds. VideoToolbox delivers data in
// the range and depth of the buffer's pixel format, whatever the bitstream
// said, so this (not the format description) decides the conversion.
struct VLPixelLayout {
    int bitDepth;       // significant bits per sample
    int containerBits;  // bits per sample in the Metal texture (8 or 16)
    BOOL fullRange;
};

static BOOL VLPixelLayoutForFormat(OSType format, struct VLPixelLayout *layout) {
    switch (format) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
            *layout = (struct VLPixelLayout){8, 8, NO};
            return YES;
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            *layout = (struct VLPixelLayout){8, 8, YES};
            return YES;
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            *layout = (struct VLPixelLayout){10, 16, NO};
            return YES;
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
            *layout = (struct VLPixelLayout){10, 16, YES};
            return YES;
        default:
            return NO;
    }
}

// YCbCr -> RGB constants for the shaders, which compute
//   rgb = matrix * (sample - offsets)
// on raw texture samples. A sample is code / (2^containerBits - 1) with the
// code left-aligned in the container (10-bit planes arrive as code << 6 in
// R16), so that scale is folded in here instead of being undone per pixel.
// The matrix is derived from the luma coefficients rather than tabulated, so
// 10-bit limited range gets its own 876/896 excursions instead of reusing the
// 8-bit 219/224 ones.
static struct CscParams VLMakeCscParams(int colorspace, struct VLPixelLayout layout) {
    double kr, kb;
    switch (colorspace) {
        case COLORSPACE_REC_709:
            kr = 0.2126; kb = 0.0722;
            break;
        case COLORSPACE_REC_2020:
            kr = 0.2627; kb = 0.0593;
            break;
        case COLORSPACE_REC_601:
        default:
            kr = 0.299; kb = 0.114;
            break;
    }
    double kg = 1.0 - kr - kb;

    int shift = layout.bitDepth - 8;
    double codeMax = (double)((1 << layout.bitDepth) - 1);
    double lumaMin = layout.fullRange ? 0.0 : (double)(16 << shift);
    double lumaRange = layout.fullRange ? codeMax : (double)(219 << shift);
    double chromaRange = layout.fullRange ? codeMax : (double)(224 << shift);
    double chromaMid = (double)(1 << (layout.bitDepth - 1));

    // code = sample * codesPerUnit
    double codesPerUnit = (double)((1 << layout.containerBits) - 1) / (double)(1 << (layout.containerBits - layout.bitDepth));
    double y = codesPerUnit / lumaRange;
    double c = codesPerUnit / chromaRange;

    struct CscParams params;
    params.matrix[0] = simd_make_float3((float)y, 0.0f, (float)(2.0 * (1.0 - kr) * c));
    params.matrix[1] = simd_make_float3((float)y,
                                        (float)(-2.0 * kb * (1.0 - kb) / kg * c),
                                        (float)(-2.0 * kr * (1.0 - kr) / kg * c));
    params.matrix[2] = simd_make_float3((float)y, (float)(2.0 * (1.0 - kb) * c), 0.0f);
    params.offsets = simd_make_float3((float)(lumaMin / codesPerUnit),
                                      (float)(chromaMid / codesPerUnit),
                                      (float)(chromaMid / codesPerUnit));
    params.chromaOffset = simd_make_float2(0.0f, 0.0f);
    return params;
}

// Where chroma samples sit relative to the luma grid, as the shift (in luma
// texels) to add to the chroma lookup. Unspecified means left-sited, which is
// what H.264/HEVC default to and what Sunshine's encoders signal.
static vector_float2 VLChromaSitingShift(CFStringRef location) {
    if (location) {
        if (CFEqual(location, kCVImageBufferChromaLocation_Center)) {
            return simd_make_float2(0.0f, 0.0f);
        } else if (CFEqual(location, kCVImageBufferChromaLocation_TopLeft)) {
            return simd_make_float2(0.5f, 0.5f);
        } else if (CFEqual(location, kCVImageBufferChromaLocation_Top)) {
            return simd_make_float2(0.0f, 0.5f);
        } else if (CFEqual(location, kCVImageBufferChromaLocation_BottomLeft)) {
            return simd_make_float2(0.5f, -0.5f);
        } else if (CFEqual(location, kCVImageBufferChromaLocation_Bottom)) {
            return simd_make_float2(0.0f, -0.5f);
        }
    }
    return simd_make_float2(0.5f, 0.0f);
}

struct Vertex {
    vector_float4 position;
    vector_float2 texCoord;
};

static const NSUInteger MaxFramesInFlight = 3;

// EDR tone-mapping is possible but it's unclear how
// best to tone-map Windows content
static BOOL useEDR = YES;

CFStringRef __currentColorSpace;

@implementation MetalVideoRenderer {
    dispatch_queue_t _sq;
    id<MTLDevice> _device;
    float _framerate;
    id<ConnectionCallbacks> _callbacks;
    id<MTLCommandQueue> _commandQueue;
    id<MTLLibrary> _shaderLibrary;
    // Indexed directly by plane count (1..MAX_VIDEO_PLANES), so the arrays
    // need MAX_VIDEO_PLANES + 1 slots — planes == 3 (triplanar) would write
    // one past a [MAX_VIDEO_PLANES] array.
    id<MTLRenderPipelineState> _videoPipelineState[MAX_VIDEO_PLANES + 1];
    MTLPixelFormat _videoPipelinePixelFormat[MAX_VIDEO_PLANES + 1];
    id<MTLLibrary> _defaultLibrary;
    MTLRenderPassDescriptor *_renderPassDescriptor;
    CVMetalTextureCacheRef _textureCache;

    float _currentEDRHeadroom;
    int _lastColorSpace;
    BOOL _lastFullRange;
    size_t _lastFrameWidth;
    size_t _lastFrameHeight;
    size_t _lastDrawableWidth;
    size_t _lastDrawableHeight;
    id<MTLBuffer> _CscParamsBuffer;
    // Last constants uploaded to _CscParamsBuffer; rebuilt when they change.
    struct CscParams _lastCscParams;
    BOOL _hasCscParams;
    id<MTLBuffer> _VideoVertexBuffer;
    
    CFStringRef _nonFullHdrColorSpace;
    MTLPixelFormat _nonFullHdrPixelFormat;

    // https://developer.apple.com/documentation/metal/synchronizing-cpu-and-gpu-work?language=objc
    dispatch_semaphore_t _inFlightSemaphore;
}

- (instancetype)initWithMetalDevice:(id<MTLDevice>)device drawablePixelFormat:(MTLPixelFormat)drawablePixelFormat settings:(TemporarySettings* )currentSettings {
    self = [super init];
    if (self) {
        _sq = dispatch_queue_create("com.moonlight.MetalVideoRenderer",
                                    dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _averageGPUTime = (1.0f / currentSettings.framerate.floatValue) / 2;
        _device = device;
        _colorPixelFormat = drawablePixelFormat;
        _framerate = currentSettings.framerate.floatValue;
        _hdrEnabled = currentSettings.enableHdr;
        _commandQueue = [_device newCommandQueue];
        _currentEDRHeadroom = 1.0f;
        _lastColorSpace = -1;
        _lastFullRange = NO;
        
        // Placeholder until the first frame's constants are computed
        struct ParamBuffer defaultParamBuffer;
        defaultParamBuffer.cscParams = VLMakeCscParams(COLORSPACE_REC_601, (struct VLPixelLayout){8, 8, NO});
        MTLResourceOptions bufferOptions = MTLResourceStorageModeShared;
        _CscParamsBuffer = [_device newBufferWithBytes:(void *)&defaultParamBuffer length:sizeof(defaultParamBuffer) options:bufferOptions];
        _lastPresented = 0.0f;
        _inFlightSemaphore = dispatch_semaphore_create(MaxFramesInFlight);
        _isStopping = NO;

        CFStringRef keys[1] = {kCVMetalTextureUsage};
        NSUInteger values[1] = {MTLTextureUsageShaderRead};
        CFDictionaryRef cacheAttributes = CFDictionaryCreate(kCFAllocatorDefault, (const void **)keys, (const void **)values, 1, NULL, NULL);
        CVMetalTextureCacheCreate(kCFAllocatorDefault, cacheAttributes, _device, NULL, &_textureCache);
        CFRelease(cacheAttributes);

        _renderPassDescriptor = [MTLRenderPassDescriptor new];
        _renderPassDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
        _renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        _renderPassDescriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
        
        if (@available(iOS 14.0, *)) _nonFullHdrColorSpace = kCGColorSpaceITUR_2100_PQ;
        else _nonFullHdrColorSpace =  kCGColorSpaceITUR_2020;
        _nonFullHdrPixelFormat = MTLPixelFormatRGBA16Float;

        // Prewarm the expected pipeline while the connection handshake runs
        // (seconds of idle time) so the first frame doesn't stall on shader
        // library load + PSO compilation. Prediction: biplanar YUV into the
        // initial layer format. If the stream turns out different, the first
        // frame just builds the right one lazily — exactly the pre-prewarm
        // behavior.
        dispatch_async(_sq, ^{
            [self ensureVideoPipelineForPlanes:2
                             framebufferFormat:drawablePixelFormat
                                isPackedFormat:NO];
        });
    }
    return self;
}

- (void)dealloc {
    Log(LOG_I, @"MetalVideoRenderer dealloc");

    if (_commandQueue) {
        _commandQueue = nil;
    }
    if (_CscParamsBuffer) {
        _CscParamsBuffer = nil;
    }
    if (_VideoVertexBuffer) {
        _VideoVertexBuffer = nil;
    }
    
    // Clean up pipeline states
    for (int i = 0; i <= MAX_VIDEO_PLANES; i++) {
        if (_videoPipelineState[i]) {
            _videoPipelineState[i] = nil;
        }
        _videoPipelinePixelFormat[i] = MTLPixelFormatInvalid;
    }
    
    // Properly release texture cache
    if (_textureCache) {
        CFRelease(_textureCache);
        _textureCache = NULL;
    }
    
    if (_renderPassDescriptor) {
        _renderPassDescriptor = nil;
    }
    
    if (__currentColorSpace) {
        CFRelease(__currentColorSpace);
        __currentColorSpace = NULL;
    }
}

#if !TARGET_OS_TV
- (void)reportMaxEDRHeadroom {
    if (@available(iOS 16.0, *)) {
        CGFloat maxHeadroom = [[UIScreen mainScreen] potentialEDRHeadroom];
        if (maxHeadroom > 1.0) {
            LogOnce(LOG_I, @"Display supports EDR with a max headroom of %.1f", maxHeadroom);
        } else {
            LogOnce(LOG_I, @"Display does not support EDR");
        }
    } else {
        LogOnce(LOG_I, @"Display does not support EDR (iOS < 16.0)");
    }
}

- (void)pollCurrentEDRHeadroom {
    if (@available(iOS 16.0, *)) {
        CGFloat headroom = [[UIScreen mainScreen] currentEDRHeadroom];
        if (headroom != _currentEDRHeadroom) {
            Log(LOG_I, @"EDR headroom changed to %.1f", headroom);
            _currentEDRHeadroom = (float)headroom;
        }
    }
}

- (void)setInitialEDRMetadata {
}

- (void)applyEDRFromFrame:(Frame *)frame withColorspace:(int)colorspace toLayer:(CAMetalLayer *)layer {
    // Validate input parameters
    if (!frame || !layer) {
        Log(LOG_E, @"applyEDRFromFrame called with nil frame or layer");
        return;
    }
    
    // Shutdown busy-waits on the render thread from the main thread; entering
    // a dispatch_sync(main) here would deadlock until its timeout.
    if (self.isStopping) {
        return;
    }

    [self reportMaxEDRHeadroom];
    [self setInitialEDRMetadata];

    CFDictionaryRef ext = [frame getFormatDescExtensions];
    CFStringRef frame_trc = ext ? CFDictionaryGetValue(ext, kCVImageBufferTransferFunctionKey) : nil;

    // These can only be changed on the main thread
    void (^updateLayerBlock)(void) = ^{
        if (@available(iOS 16.0, *)) {
            layer.wantsExtendedDynamicRangeContent = YES;
        }
        layer.pixelFormat = MTLPixelFormatRGBA16Float;

        CFStringRef name;
        switch (colorspace) {
            case COLORSPACE_REC_2020:
                if (@available(iOS 12.3, *)) {
                    name = kCGColorSpaceExtendedLinearITUR_2020;
                } else {
                    name = kCGColorSpaceExtendedLinearSRGB;
                }
                break;
            case COLORSPACE_REC_601:
                name = kCGColorSpaceExtendedLinearSRGB;
                break;
            case COLORSPACE_REC_709:
            default:
                name = kCGColorSpaceExtendedLinearSRGB;
                break;
        }

        CGColorSpaceRef colorspace = CGColorSpaceCreateWithName(name);
        layer.colorspace = colorspace;
        CGColorSpaceRelease(colorspace);

        // CAEDRMetadata is only available on iOS 16.0+
        if (@available(iOS 16.0, tvOS 16.0, *)) {
            if (frame.pixelBuffer) {
                CFDataRef masteringDisplayColorVolume = CVBufferCopyAttachment(frame.pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil);
                CFDataRef contentLightLevel = CVBufferCopyAttachment(frame.pixelBuffer, kCVImageBufferContentLightLevelInfoKey, nil);
                
                // Configure optical output scale (100.0f is standard for HDR10)
                const float opticalOutputScale = 100.0f;
                
                if (masteringDisplayColorVolume) {
                    // This tone-mapper does receive the host's max nits in MDCV when connecting to Windows,
                    // but I think using this for tone-mapping would break apps not using system calibration (most apps).
                    layer.EDRMetadata = [CAEDRMetadata HDR10MetadataWithDisplayInfo:(__bridge NSData *)masteringDisplayColorVolume
                                                                        contentInfo:contentLightLevel ? (__bridge NSData *)contentLightLevel : nil
                                                                 opticalOutputScale:opticalOutputScale];
                    CFRelease(masteringDisplayColorVolume);
                } else {
                    layer.EDRMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:0.005f
                                                                        maxLuminance:1000.0f
                                                                  opticalOutputScale:opticalOutputScale];
                }
                
                // Clean up contentLightLevel if it was created
                if (contentLightLevel) {
                    CFRelease(contentLightLevel);
                }
                
                LogOnce(LOG_I, @"EDRMetadata set to colorspace %@, transfer function %@, %@", 
                       layer.colorspace, 
                       frame_trc ? (__bridge NSString *)frame_trc : @"<none>", 
                       layer.EDRMetadata);
            }
        } else {
            LogOnce(LOG_I, @"EDRMetadata not available on iOS < 16.0, colorspace %@, transfer function %@", 
                   layer.colorspace, 
                   frame_trc ? (__bridge NSString *)frame_trc : @"<none>");
        }
    };
    
    // Check if we're already on the main thread
    if ([NSThread isMainThread]) {
        updateLayerBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), updateLayerBlock);
    }
}
#endif

- (int)getFrameColorspaceAndRange:(Frame *)frame isFullRange:(BOOL *)isFullRange {
    CFDictionaryRef ext = [frame getFormatDescExtensions];

    // FQLog(LOG_I, @"%@", ext);

    *isFullRange = NO;

    // Return default values if format description extensions are not available, especially during resizing
    if (!ext) {
        return COLORSPACE_REC_601;
    }

    // Full Range boolean
    CFBooleanRef fullRangeRef = CFDictionaryGetValue(ext, kCMFormatDescriptionExtension_FullRangeVideo);
    if (fullRangeRef && CFGetTypeID(fullRangeRef) == CFBooleanGetTypeID()) {
        *isFullRange = CFBooleanGetValue(fullRangeRef);
    }
    else if (fullRangeRef && CFGetTypeID(fullRangeRef) == CFNumberGetTypeID()) {
        *isFullRange = [(__bridge NSNumber *)fullRangeRef boolValue];
    }

    // Colorspace
    CFStringRef frame_color = CFDictionaryGetValue(ext, kCVImageBufferColorPrimariesKey);
    if (frame_color && CFEqual(frame_color, kCVImageBufferColorPrimaries_ITU_R_709_2)) {
        return COLORSPACE_REC_709;
    } else if (frame_color && CFEqual(frame_color, kCVImageBufferColorPrimaries_ITU_R_2020)) {
        return COLORSPACE_REC_2020;
    }
    return COLORSPACE_REC_601;
}

- (BOOL)updateColorSpaceForFrame:(Frame *)frame toLayer:(CAMetalLayer *)layer layerDidChange:(BOOL *)layerDidChange {
    BOOL fullRange = NO;
    int colorspace = [self getFrameColorspaceAndRange:frame isFullRange:&fullRange];
    if (colorspace != _lastColorSpace || fullRange != _lastFullRange) {
        // Flush texture cache to avoid memory accumulation
        // (in-flight frame textures are owned by their command buffer's
        // completed handler, not by us)
        if (_textureCache) {
            CVMetalTextureCacheFlush(_textureCache, 0);
        }
        CGColorSpaceRef newColorSpace = nil;
        MTLPixelFormat newPixelFormat = layer.pixelFormat;
        BOOL isHDR = NO;

        switch (colorspace) {
            case COLORSPACE_REC_709:
                newColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
                newPixelFormat = MTLPixelFormatBGRA8Unorm;
                break;
            case COLORSPACE_REC_2020: {
                CFDictionaryRef ext = [frame getFormatDescExtensions];
                CFStringRef frame_trc = ext ? CFDictionaryGetValue(ext, kCVImageBufferTransferFunctionKey) : NULL;
                if (frame_trc && CFEqual(frame_trc, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)) {
                    isHDR = YES;
                    newColorSpace = CGColorSpaceCreateWithName(_nonFullHdrColorSpace);
                    newPixelFormat = _nonFullHdrPixelFormat;
                } else {
                    // SDR 2020, I'm not sure it's possible to stream this though
                    newColorSpace = CGColorSpaceCreateWithName(_nonFullHdrColorSpace);
                    newPixelFormat = _nonFullHdrPixelFormat;
                }
                break;
            }
            case COLORSPACE_REC_601:
                newColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                newPixelFormat = MTLPixelFormatBGRA8Unorm;
        }

        // The CAMetalLayer retains the CGColorSpace
        if (newColorSpace || newPixelFormat != layer.pixelFormat) {
            *layerDidChange = YES;
            if (newColorSpace) {
                Log(LOG_I,
                    @"Frame colorspace %@ - changing MetalLayer's colorspace to %@",
                    colorspace == COLORSPACE_REC_709        ? @"REC_709"
                        : colorspace == COLORSPACE_REC_2020 ? @"REC_2020"
                        : colorspace == COLORSPACE_REC_601  ? @"REC_601 (sRGB)"
                                                            : [NSString stringWithFormat:@"Unknown: %d", colorspace],
                    newColorSpace);
            }
            if (newPixelFormat != layer.pixelFormat) {
                Log(LOG_I,
                    @"Frame pixel format %@ - changing MetalLayer's pixel format to %@",
                    layer.pixelFormat == MTLPixelFormatBGRA8Unorm         ? @"MTLPixelFormatBGRA8Unorm"
                        : layer.pixelFormat == MTLPixelFormatBGRA10_XR ? @"MTLPixelFormatBGRA10_XR"
                                                                          : [NSString stringWithFormat:@"Unknown: %lu", layer.pixelFormat],
                    newPixelFormat == MTLPixelFormatBGRA8Unorm         ? @"MTLPixelFormatBGRA8Unorm"
                        : newPixelFormat == MTLPixelFormatBGRA10_XR ? @"MTLPixelFormatBGRA10_XR"
                                                                       : [NSString stringWithFormat:@"Unknown: %lu", (unsigned long)newPixelFormat]);
            }

#if TARGET_OS_TV
            // These can only be changed on the main thread
            dispatch_sync(dispatch_get_main_queue(), ^{
                layer.colorspace = newColorSpace;
                layer.pixelFormat = newPixelFormat;
            });
#else
            // Same rationale as in applyEDRFromFrame: don't enter a
            // dispatch_sync(main) while shutdown may be waiting on this thread.
            if (self.isStopping) {
                CGColorSpaceRelease(newColorSpace);
                return NO;
            }
            BOOL canUseEDR = NO;
            if (@available(iOS 16.0, tvOS 16.0, *)) {
                canUseEDR = useEDR && [CAEDRMetadata isAvailable] && _hdrEnabled && isHDR;
            }
            if (canUseEDR) {
                [self applyEDRFromFrame:frame withColorspace:colorspace toLayer:layer];
            } else {
                // These can only be changed on the main thread
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if (@available(iOS 16.0, *)) {
                        if (isHDR) {
                            layer.wantsExtendedDynamicRangeContent = YES;
                        }
                    }
                    layer.colorspace = newColorSpace;
                    layer.pixelFormat = newPixelFormat;
                });
            }
#endif
            if (__currentColorSpace) {
                CFRelease(__currentColorSpace);
                __currentColorSpace = NULL;
            }
            __currentColorSpace = CGColorSpaceCopyName(newColorSpace);
            CGColorSpaceRelease(newColorSpace);
        }

        _lastColorSpace = colorspace;
        _lastFullRange = fullRange;
    }
    
    
    // NSLog(@"layer.pixelFormat %lu", (unsigned long)layer.pixelFormat);
    

    return YES;
}

// Matrix coefficients the stream was encoded with. Falls back to the
// primaries-derived colorspace when the format description doesn't say.
- (int)matrixColorspaceForFrame:(Frame *)frame {
    CFDictionaryRef ext = [frame getFormatDescExtensions];
    CFStringRef matrix = ext ? CFDictionaryGetValue(ext, kCVImageBufferYCbCrMatrixKey) : NULL;
    if (matrix) {
        if (CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)) {
            return COLORSPACE_REC_709;
        } else if (CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_2020)) {
            return COLORSPACE_REC_2020;
        } else if (CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4)) {
            return COLORSPACE_REC_601;
        }
    }
    BOOL unused = NO;
    return [self getFrameColorspaceAndRange:frame isFullRange:&unused];
}

// Recompute the shader's conversion constants when the frame's matrix, range,
// bit depth, chroma siting or size changes. Range and depth come from the
// decoded buffer itself.
- (BOOL)updateCscParamsForFrame:(Frame *)frame {
    CVPixelBufferRef pixelBuffer = frame.pixelBuffer;
    struct VLPixelLayout layout;
    if (!VLPixelLayoutForFormat(CVPixelBufferGetPixelFormatType(pixelBuffer), &layout)) {
        // Unknown layouts are rejected by the texture setup below
        return YES;
    }

    struct CscParams params = VLMakeCscParams([self matrixColorspaceForFrame:frame], layout);

    // Subsampled directions only; 4:4:4 chroma is already on the luma grid
    size_t lumaWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0);
    size_t lumaHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0);
    if (CVPixelBufferGetPlaneCount(pixelBuffer) > 1 && lumaWidth > 0 && lumaHeight > 0) {
        CFDictionaryRef ext = [frame getFormatDescExtensions];
        CFStringRef location = ext ? CFDictionaryGetValue(ext, kCVImageBufferChromaLocationTopFieldKey) : NULL;
        vector_float2 shift = VLChromaSitingShift(location);
        if (CVPixelBufferGetWidthOfPlane(pixelBuffer, 1) < lumaWidth) {
            params.chromaOffset.x = shift.x / (float)lumaWidth;
        }
        if (CVPixelBufferGetHeightOfPlane(pixelBuffer, 1) < lumaHeight) {
            params.chromaOffset.y = shift.y / (float)lumaHeight;
        }
    }

    if (_hasCscParams &&
        simd_equal(params.matrix[0], _lastCscParams.matrix[0]) &&
        simd_equal(params.matrix[1], _lastCscParams.matrix[1]) &&
        simd_equal(params.matrix[2], _lastCscParams.matrix[2]) &&
        simd_equal(params.offsets, _lastCscParams.offsets) &&
        simd_equal(params.chromaOffset, _lastCscParams.chromaOffset)) {
        return YES;
    }

    struct ParamBuffer paramBuffer;
    memset(&paramBuffer, 0, sizeof(paramBuffer));
    paramBuffer.cscParams = params;
    // A fresh buffer each time: in-flight frames still reference the old one
    id<MTLBuffer> newCscParamsBuffer = [_device newBufferWithBytes:&paramBuffer length:sizeof(paramBuffer) options:MTLResourceStorageModeShared];
    if (!newCscParamsBuffer) {
        Log(LOG_E, @"Failed to create CSC parameters buffer");
        return NO;
    }
    _CscParamsBuffer = newCscParamsBuffer;
    _lastCscParams = params;
    _hasCscParams = YES;

    Log(LOG_I, @"Video CSC: matrix %d, %d-bit %@ range, chroma offset (%.5f, %.5f)",
        [self matrixColorspaceForFrame:frame], layout.bitDepth, layout.fullRange ? @"full" : @"limited",
        params.chromaOffset.x, params.chromaOffset.y);
    return YES;
}

- (void)scaleSource:(CGRect *)src toDest:(CGRect *)dst {
    int dstH = ceilf((float)dst->size.width * src->size.height / src->size.width);
    int dstW = ceilf((float)dst->size.height * src->size.width / src->size.height);

    if (dstH > dst->size.height) {
        dst->origin.x += (dst->size.width - dstW) / 2;
        dst->size.width = dstW;
    } else {
        dst->origin.y += (dst->size.height - dstH) / 2;
        dst->size.height = dstH;
    }
}

- (void)screenSpace:(CGRect *)src toNormalizedDeviceCoords:(CGRect *)dst withDrawableWidth:(int)viewportWidth drawableHeight:(int)viewportHeight {
    dst->origin.x = ((float)src->origin.x / (viewportWidth / 2.0f)) - 1.0f;
    dst->origin.y = ((float)src->origin.y / (viewportHeight / 2.0f)) - 1.0f;
    dst->size.width = (float)src->size.width / (viewportWidth / 2.0f);
    dst->size.height = (float)src->size.height / (viewportHeight / 2.0f);
}

- (BOOL)updateVideoRegionSizeForFrame:(Frame *)frame toLayer:(CAMetalLayer *)layer {
    int drawableWidth = layer.drawableSize.width;
    int drawableHeight = layer.drawableSize.height;

    // Check if anything has changed since the last vertex buffer upload
    if (_VideoVertexBuffer && [frame width] == _lastFrameWidth && [frame height] == _lastFrameHeight && drawableWidth == _lastDrawableWidth &&
        drawableHeight == _lastDrawableHeight) {
        // Nothing to do
        return YES;
    }

    // Determine the correct scaled size for the video region
    CGRect src = CGRectMake(0.0, 0.0, [frame width], [frame height]);
    CGRect dst = CGRectMake(0.0, 0.0, drawableWidth, drawableHeight);
    [self scaleSource:&src toDest:&dst];

    // Convert screen space to normalized device coordinates
    CGRect renderRect;
    [self screenSpace:&dst toNormalizedDeviceCoords:&renderRect withDrawableWidth:drawableWidth drawableHeight:drawableHeight];

    struct Vertex verts[] = {
        {{renderRect.origin.x, renderRect.origin.y, 0.0f, 1.0f}, {0.0f, 1.0f}},
        {{renderRect.origin.x, renderRect.origin.y + renderRect.size.height, 0.0f, 1.0f}, {0.0f, 0}},
        {{renderRect.origin.x + renderRect.size.width, renderRect.origin.y, 0.0f, 1.0f}, {1.0f, 1.0f}},
        {{renderRect.origin.x + renderRect.size.width, renderRect.origin.y + renderRect.size.height, 0.0f, 1.0f}, {1.0f, 0}},
    };

    MTLResourceOptions bufferOptions = MTLResourceStorageModeShared;
    id<MTLBuffer> newVideoVertexBuffer = [_device newBufferWithBytes:verts length:sizeof(verts) options:bufferOptions];
    if (!newVideoVertexBuffer) {
        Log(LOG_E, @"Failed to create video vertex buffer");
        return NO;
    }
    
    // Replace old buffer with new one
    _VideoVertexBuffer = newVideoVertexBuffer;

    _lastFrameWidth = [frame width];
    _lastFrameHeight = [frame height];
    _lastDrawableWidth = drawableWidth;
    _lastDrawableHeight = drawableHeight;

    return YES;
}

// Build (or reuse) the render pipeline for a plane-count / framebuffer-format
// combination. Input bit depth is not part of the key: the shaders take it
// through the CSC constants. Shared by the first-frame path and the init-time
// prewarm; @synchronized because the prewarm runs off the render thread.
- (BOOL)ensureVideoPipelineForPlanes:(size_t)planes
                   framebufferFormat:(MTLPixelFormat)framebufferPixelFormat
                      isPackedFormat:(BOOL)isPackedFormat {
    if (planes < 1 || planes > MAX_VIDEO_PLANES) {
        return NO;
    }
    @synchronized (self) {
        if (_videoPipelineState[planes] &&
            _videoPipelinePixelFormat[planes] == framebufferPixelFormat) {
            return YES;
        }
        if (_videoPipelineState[planes]) {
            Log(LOG_I, @"Recreating pipeline state for %zu planes due to format change: fb %lu -> %lu",
                planes, (unsigned long)_videoPipelinePixelFormat[planes], (unsigned long)framebufferPixelFormat);
        }

        if (!_defaultLibrary) {
            _defaultLibrary = [_device newDefaultLibrary];
        }
        id<MTLLibrary> defaultLibrary = _defaultLibrary;

        NSString *fragmentShaderName;
        if (isPackedFormat) {
            // BGRA/ARGB packed formats don't need color space conversion
            fragmentShaderName = @"ps_draw_bgra";
        } else if (planes == 2) {
            fragmentShaderName = @"ps_draw_biplanar";
        } else {
            fragmentShaderName = @"ps_draw_triplanar";
        }

        Log(LOG_I, @"Creating Metal pipeline state: planes %zu, shader %@, framebuffer format %lu",
            planes, fragmentShaderName, (unsigned long)framebufferPixelFormat);

        MTLRenderPipelineDescriptor *pipelineDesc = [MTLRenderPipelineDescriptor new];
        pipelineDesc.colorAttachments[0].pixelFormat = framebufferPixelFormat;
        pipelineDesc.vertexBuffers[0].mutability = MTLMutabilityImmutable;
        pipelineDesc.vertexFunction = [defaultLibrary newFunctionWithName:@"vs_draw"];
        if (framebufferPixelFormat == MTLPixelFormatRGBA16Float) {
            // 4:2:0 or 4:4:4 YUV -> BT.2020 RGB -> linear float
            pipelineDesc.fragmentFunction = [defaultLibrary newFunctionWithName:@"yuvToLinear"];
        } else {
            // 4:2:0 or 4:4:4 YUV -> BT.2020 RGB
            pipelineDesc.fragmentFunction = [defaultLibrary newFunctionWithName:fragmentShaderName];
        }

        NSError *error = nil;
        _videoPipelineState[planes] = [_device newRenderPipelineStateWithDescriptor:pipelineDesc error:&error];
        if (!_videoPipelineState[planes]) {
            Log(LOG_E, @"Failed to create video pipeline state: %@", error);
            return NO;
        }

        _videoPipelinePixelFormat[planes] = framebufferPixelFormat;
        return YES;
    }
}

- (BOOL)renderFrame:(Frame *)frame toLayer:(CAMetalLayer *)layer {
    @autoreleasepool {
        if (self.isStopping) {
            Log(LOG_I, @"[MetalVideoRenderer] isStopping");
            return NO;
        }

        // Handle changes to the frame's colorspace from last time we rendered
        BOOL layerDidChange = NO;
        if (![self updateColorSpaceForFrame:frame toLayer:layer layerDidChange:&layerDidChange]) {
            return NO;
        }

        // Handle changes to the video size or drawable size
        if (![self updateVideoRegionSizeForFrame:frame toLayer:layer]) {
            return NO;
        }

        FQLog(LOG_I, @"[%d / %.3f ms] Metal frame rendering", frame.frameNumber, frame.pts);

        if (!frame.pixelBuffer) {
            Log(LOG_W, @"Frame pixelBuffer is NULL, skipping render");
            return NO;
        }

        if (![self updateCscParamsForFrame:frame]) {
            return NO;
        }

        size_t planes = CVPixelBufferGetPlaneCount(frame.pixelBuffer);

        // For packed formats like BGRA, plane count is 0 but we treat it as 1 plane
        OSType pixelFormatType = CVPixelBufferGetPixelFormatType(frame.pixelBuffer);
        BOOL isPackedFormat = (pixelFormatType == kCVPixelFormatType_32BGRA ||
                               pixelFormatType == kCVPixelFormatType_32ARGB);
        if (isPackedFormat) {
            planes = 1;  // Treat packed formats as single plane
        }

        assert(planes <= MAX_VIDEO_PLANES);

        if (layerDidChange && frame.frameNumber > 1) {
            Log(LOG_I, @"Metal frame changed layer's colorspace and/or pixel format");
            // Invalidate all pipeline states since pixel format affects all of them
            @synchronized (self) {
                for (int i = 0; i <= MAX_VIDEO_PLANES; i++) {
                    if (_videoPipelineState[i]) {
                        _videoPipelineState[i] = nil;
                    }
                    _videoPipelinePixelFormat[i] = MTLPixelFormatInvalid;
                }
            }
        }

        // Get the next drawable early to get its pixel format
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable) {
            Log(LOG_E, @"Failed to get nextDrawable");
            return NO;
        }

        // Get the framebuffer pixel format for pipeline creation
        MTLPixelFormat framebufferPixelFormat = drawable.texture.pixelFormat;

        // Usually a no-op: the pipeline for this combination was prewarmed
        // during init, so the first frame doesn't stall on shader-library
        // load + PSO compilation.
        if (![self ensureVideoPipelineForPlanes:planes
                              framebufferFormat:framebufferPixelFormat
                                 isPackedFormat:isPackedFormat]) {
            return NO;
        }

        // Per-frame textures are held locally and handed to the command
        // buffer's completed handler (ARC via CFBridgingRelease), so they stay
        // alive exactly until the GPU is done with them — no shared ivar, no
        // cross-frame races, and early returns can't leak them.
        NSMutableArray *frameTextures = [NSMutableArray arrayWithCapacity:MAX_VIDEO_PLANES];

        if (isPackedFormat) {
            // Handle packed BGRA format - iOS/macOS uses BGRA internally
            // Check if the pixel buffer has IOSurface backing
            CFTypeRef ioSurface = CVPixelBufferGetIOSurface(frame.pixelBuffer);
            if (!ioSurface) {
                Log(LOG_E, @"CVPixelBuffer does not have IOSurface backing - cannot create Metal texture");
                return NO;
            }

            CVMetalTextureRef cvTexture = NULL;
            CVReturn err = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                     _textureCache,
                                                                     frame.pixelBuffer,
                                                                     NULL,
                                                                     MTLPixelFormatBGRA8Unorm,
                                                                     CVPixelBufferGetWidth(frame.pixelBuffer),
                                                                     CVPixelBufferGetHeight(frame.pixelBuffer),
                                                                     0,  // planeIndex must be 0 for non-planar
                                                                     &cvTexture);
            if (err != kCVReturnSuccess) {
                Log(LOG_E, @"CVMetalTextureCacheCreateTextureFromImage() failed for BGRA: %d", err);
                Log(LOG_E, @"PixelBuffer info - format: 0x%X, width: %zu, height: %zu, IOSurface: %p",
                    pixelFormatType,
                    CVPixelBufferGetWidth(frame.pixelBuffer),
                    CVPixelBufferGetHeight(frame.pixelBuffer),
                    ioSurface);
                return NO;
            }
            [frameTextures addObject:CFBridgingRelease(cvTexture)];
        } else {
            // Handle planar YUV formats
            size_t actualPlanes = CVPixelBufferGetPlaneCount(frame.pixelBuffer);
            for (size_t i = 0; i < actualPlanes; i++) {
                MTLPixelFormat fmt;

                switch (CVPixelBufferGetPixelFormatType(frame.pixelBuffer)) {
                    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
                    case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
                    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
                    case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
                        fmt = (i == 0) ? MTLPixelFormatR8Unorm : MTLPixelFormatRG8Unorm;
                        break;

                    case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
                    case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
                    case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
                    case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
                        fmt = (i == 0) ? MTLPixelFormatR16Unorm : MTLPixelFormatRG16Unorm;
                        break;

                    default:
                        Log(LOG_E, @"Unknown pixel format: %@", CVPixelBufferGetPixelFormatType(frame.pixelBuffer));
                        return NO;
                }

                CVMetalTextureRef cvTexture = NULL;
                CVReturn err = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                         _textureCache,
                                                                         frame.pixelBuffer,
                                                                         NULL,
                                                                         fmt,
                                                                         CVPixelBufferGetWidthOfPlane(frame.pixelBuffer, i),
                                                                         CVPixelBufferGetHeightOfPlane(frame.pixelBuffer, i),
                                                                         i,
                                                                         &cvTexture);
                if (err != kCVReturnSuccess) {
                    Log(LOG_E, @"CVMetalTextureCacheCreateTextureFromImage() failed: %d", err);
                    return NO;
                }
                [frameTextures addObject:CFBridgingRelease(cvTexture)];
            }
        }

        _renderPassDescriptor.colorAttachments[0].texture = drawable.texture;

        id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
        id<MTLRenderCommandEncoder> renderEncoder = [commandBuffer renderCommandEncoderWithDescriptor:_renderPassDescriptor];

        [renderEncoder setRenderPipelineState:_videoPipelineState[planes]];

        for (NSUInteger i = 0; i < frameTextures.count; i++) {
            [renderEncoder setFragmentTexture:CVMetalTextureGetTexture((__bridge CVMetalTextureRef)frameTextures[i]) atIndex:i];
        }

        [renderEncoder setVertexBuffer:_VideoVertexBuffer offset:0 atIndex:0];

        // Only set CSC params buffer for YUV formats that need color space conversion
        if (!isPackedFormat) {
            [renderEncoder setFragmentBuffer:_CscParamsBuffer offset:0 atIndex:0];
        }
#if !TARGET_OS_TV
        if (layer.pixelFormat == MTLPixelFormatRGBA16Float) {
            [self pollCurrentEDRHeadroom];
            [renderEncoder setFragmentBytes:&_currentEDRHeadroom length:sizeof(float) atIndex:1];
        }
#endif
        [renderEncoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [renderEncoder endEncoding];

        __block MetalVideoRenderer *strongSelf = self;
#if !TARGET_OS_SIMULATOR
        [drawable addPresentedHandler:^(id<MTLDrawable> d) {
            if (strongSelf.lastPresented > 0.0f) {
                CFTimeInterval frametime = d.presentedTime - strongSelf.lastPresented;
                [[ImGuiPlots sharedInstance] observeFloat:PLOT_FRAMETIME value:(frametime * 1000.0)];
            }
            strongSelf.lastPresented = d.presentedTime;
        }];
#endif

        // signal semaphore, compute GPU time average, and release this frame's textures
        __block dispatch_semaphore_t block_semaphore = _inFlightSemaphore;
        [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            dispatch_semaphore_signal(block_semaphore);

            const CFTimeInterval GPUTime = cb.GPUEndTime - cb.GPUStartTime;
            const double alpha = 0.25f;
            // Atomic accessors: without waitUntilCompleted, completion
            // handlers can run concurrently with render-thread reads.
            self.averageGPUTime = (GPUTime * alpha) + (self.averageGPUTime * (1.0 - alpha));

            // The capture of frameTextures keeps this frame's CVMetalTextures
            // alive until the GPU has consumed them; they are released with
            // the handler block right here.
            (void)frameTextures;

            CVMetalTextureCacheFlush(self->_textureCache, 0);
        }];

#if TARGET_OS_SIMULATOR
        [commandBuffer presentDrawable:drawable];
#else
        // present for a minimum duration for best frame pacing
        [commandBuffer presentDrawable:drawable afterMinimumDuration:1.0f / _framerate];
#endif

        [commandBuffer commit];
        // NB: no waitUntilCompleted here — it serialized CPU and GPU per
        // frame, defeating the MaxFramesInFlight triple buffering. Pacing is
        // enforced by _inFlightSemaphore (waitToRenderTo), nextDrawable's own
        // backpressure, and presentDrawable:afterMinimumDuration:.

        return YES;
    }
}

- (void)releaseInFlightFrameSlot {
    dispatch_semaphore_signal(_inFlightSemaphore);
}

- (BOOL)waitToRenderTo:(nonnull CAMetalLayer *)layer {
    // Wait to ensure only `MaxFramesInFlight` number of frames are getting processed
    // by any stage in the Metal pipeline (CPU, GPU, Metal, Drivers, etc.).
    if (self.isStopping) {
        return NO;
    }

    dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1f * NSEC_PER_SEC));  // 100ms
    if (dispatch_semaphore_wait(_inFlightSemaphore, timeout) != 0) {
        Log(LOG_W, @"Timed out waiting for in-flight frame slot");
        return NO;
    }

    return YES;
}

- (void)requestStop {
    if (!self.isStopping) {
        self.isStopping = YES;
        Log(LOG_I, @"[MetalVideoRenderer] requestStop");

        // Ensure no rendering is left blocked on the in-flight semaphore
        for (NSUInteger i = 0; i < MaxFramesInFlight; i++) {
            dispatch_semaphore_signal(_inFlightSemaphore);
        }
    }
}

- (void)shutdown {
    [self requestStop];

    // From here on we tear down state the render loop reads (pipeline
    // states); the caller guarantees the render thread has been joined.
    Log(LOG_I, @"[MetalVideoRenderer] shutdown");

    // Flush texture cache to free memory
    if (_textureCache) {
        CVMetalTextureCacheFlush(_textureCache, 0);
    }

    // Clear pipeline states
    for (int i = 0; i < MAX_VIDEO_PLANES; i++) {
        if (_videoPipelineState[i]) {
            _videoPipelineState[i] = nil;
        }
        _videoPipelinePixelFormat[i] = MTLPixelFormatInvalid;
    }
}

/// Responds to the drawable's size or orientation changes.
- (void)drawableResize:(CGSize)drawableSize {
    [self resize:drawableSize];
}

- (void)resize:(CGSize)size {
}

+ (NSString *)currentColorSpace {
    if (__currentColorSpace) {
        return (__bridge NSString *)__currentColorSpace;
    }
    return nil;
}

@end
