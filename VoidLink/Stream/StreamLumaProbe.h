//
//  StreamLumaProbe.h
//  VoidLink
//
//  Shrinks the decoded video frame to a tiny luma map (96 px wide, frame
//  aspect) about ten times a second while enabled, for the OSC reference dots
//  (OSCAnchorOverlay): the glass dot reads the brightness around itself, and
//  both styles stay off on flat fades / loading screens. Only fed when the
//  decoder hands out frames (Metal or paced AVSB path); in the legacy pacing
//  modes nothing arrives and readers see "no probe".
//

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

enum { StreamLumaProbeWidth = 96, StreamLumaProbeMaxHeight = 128 };

@interface StreamLumaProbe : NSObject

+ (instancetype)shared;

// Off by default; while off, offerPixelBuffer: returns after one atomic read.
@property (atomic, assign) BOOL enabled;

// Any thread, typically the decoder output. Throttled to ~10 Hz; the
// reduction runs on a utility queue.
- (void)offerPixelBuffer:(CVPixelBufferRef)pixelBuffer;

// Copies the latest map (w x h bytes, rows top to bottom, 0 = black, 255 =
// white, video range expanded) into out. Returns its sequence number (bumps
// per map; 0 = none yet or cap too small). age = seconds since it was made.
- (uint64_t)readInto:(uint8_t *)out capacity:(int)cap width:(int *)w height:(int *)h age:(CFTimeInterval *)age;

@end

NS_ASSUME_NONNULL_END
