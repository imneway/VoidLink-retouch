//
//  OSCAnchorOverlay.h
//  VoidLink
//
//  Reference dots while the OSC is hidden (translucent but tappable): one
//  still dot at the d-pad centre and one at the ABXY centre, so the thumbs can
//  find them blind. Two styles (flip / glass), dims after a few idle seconds,
//  stays off on flat fades. Tuned with a floating bar over the live stream,
//  opened from the sidebar's On-Screen Controls row. Ported from S2Arm's
//  DmPad anchor (2026-11-25); the maths lives in OSCAnchorLogic.h.
//
//  The dots are process-wide (one stream at a time); the stream's
//  OnScreenControls instance drives them. Main thread only.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const OSCAnchorStyleDefaultsKey;   // 0 off / 2 flip / 5 glass

@interface OSCAnchorOverlay : NSObject

// From OnScreenControls on every layout / presentation change. Points are in
// `view` coordinates; bit 0 of `have` = d-pad present, bit 1 = ABXY present.
// hidden: the OSC is translucent; off: nothing to mark (suspended).
+ (void)updateOwner:(id)owner view:(UIView *)view dpad:(CGPoint)dpad abxy:(CGPoint)abxy have:(unsigned)have hidden:(BOOL)hidden off:(BOOL)off;
+ (void)ownerGone:(id)owner;
// Layout editor open: no dots, tuner tucked away.
+ (void)setEditing:(BOOL)editing;
// A finger landed (kind = OSC_ANCHOR_TOUCH_*, key = which button); a finger
// is / isn't on a stick or the d-pad.
+ (void)noteTouchKind:(int)kind key:(int)key;
+ (void)noteHeld:(BOOL)held;
// Where the decoded frame sits in the OSC view, for the luma probe. nil = the whole view.
+ (void)setVideoRectProvider:(nullable CGRect (^)(void))provider;
// Re-place the dots (after the stream view re-stacks or the video moves).
+ (void)refresh;

// Settings row.
+ (BOOL)glassAvailable;
+ (NSInteger)effectiveStyle;
+ (void)setStyle:(NSInteger)style;
+ (NSString *)localizedTitleForStyle:(NSInteger)style;
// The sidebar asks for the tuner; the stream opens it once the sidebar has closed.
+ (void)requestTuner;
+ (void)openTunerIfRequested;

@end

NS_ASSUME_NONNULL_END
