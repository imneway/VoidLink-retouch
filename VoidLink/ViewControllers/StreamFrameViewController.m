//
//  StreamFrameViewController.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/18/14.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//
//  Modified by True砖家 since 2024.6.1
//  Copyright © 2024 True砖家 @ Bilibili. All rights reserved.
//

#import <AVKit/AVKit.h>
#import "StreamFrameViewController.h"
#import "MainFrameViewController.h"
#import "VideoDecoderRenderer.h"
#import "StreamLetterboxDetector.h"
#import "HostStateClient.h"
#import "GameAspectMemory.h"
#import "GameProfile.h"
#import "FrameQueue.h"
#import "StreamManager.h"
#import "SceneDelegate.h"
#import "ControllerSupport.h"
#import "DataManager.h"
#import "PaddedLabel.h"
#import "ImGuiRenderer.h"
#import "RelativeTouchHandler.h"
#import "MetalVideoRenderer.h"
#import "CustomEdgeSlideGestureRecognizer.h"
#import "CustomTapGestureRecognizer.h"
#import "MultiFingerHoldGestureRecognizer.h"
#import "StreamGestureBindings.h"
#import "LocalizationHelper.h"
#import "VoidLink-Swift.h"
#import "OSCProfilesManager.h"
#import "OSCSceneManager.h"
#import "Connection.h"
#import "ThemeManager.h"
#import "HttpManager.h"
#import "ServerInfoResponse.h"
#import "HttpRequest.h"
#import "OSCAnchorOverlay.h"
#include <errno.h>

#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <Limelight.h>

#if TARGET_OS_TV
#import <AVFoundation/AVDisplayCriteria.h>
#import <AVKit/AVDisplayManager.h>
#import <AVKit/UIWindow.h>
#endif

@interface AVDisplayCriteria()
@property(readonly) int videoDynamicRange;
@property(readonly, nonatomic) float refreshRate;
- (id)initWithRefreshRate:(float)arg1 videoDynamicRange:(int)arg2;
@end

#if !TARGET_OS_TV
@interface StreamFrameViewController () <UIPickerViewDataSource, UIPickerViewDelegate>
@end
#endif


@interface StreamFrameViewController () <StreamLetterboxDetectorDelegate, HostStateClientDelegate>
@end

// What "hide the OSC" means. Auto follows the letterbox detector (game ->
// translucent but tappable, desktop -> fully off so touch drives the mouse);
// Game / Desk are per-session manual overrides from the bottom-right button.
typedef NS_ENUM(NSInteger, OscHideMode) {
    OscHideModeAuto = 0,
    OscHideModeGame,
    OscHideModeDesk,
};

typedef NS_ENUM(NSInteger, StreamCountdownState) {
    StreamCountdownStateIdle = 0,
    StreamCountdownStateRunning,
    StreamCountdownStatePaused,
    StreamCountdownStateFinished,
};

static NSString* VLTerminationHintForErrorCode(int errorCode) {
    switch (errorCode) {
        case ML_ERROR_CONTROL_DISCONNECT_TIMEOUT:
            return @"Timeout type: control disconnect timeout.\nThe control stream started disconnecting, but the final disconnect event never arrived before the timeout expired.";
        case ML_ERROR_CONTROL_UNEXPECTED_DISCONNECT:
            return @"Timeout type: enet peer timeout disconnect / unexpected control stream disconnect.\nThe established control stream was dropped by ENet or the host/network unexpectedly.";
        case -1:
            return @"Possible causes:\n- control disconnect timeout\n- enet peer timeout disconnect\n- unexpected control stream disconnect\n- video receive socket failure\n- audio receive socket failure\n- input send socket failure\n- control message send/ack failure\n- loss stats/control buffer malloc failure\n- video buffer malloc failure\n- audio packet malloc failure\n- unknown socket failure";
        case ETIMEDOUT:
            return @"Timeout type: socket or control channel timeout.";
        case ECONNRESET:
            return @"Possible cause: the host or network reset the connection.";
        case EPIPE:
            return @"Possible cause: write failed because the peer closed the connection.";
        case ECONNABORTED:
            return @"Possible cause: the local network stack aborted the connection.";
        case ENETDOWN:
            return @"Possible cause: the local network interface went down.";
        case ENETUNREACH:
            return @"Possible cause: the network became unreachable.";
        case EHOSTUNREACH:
            return @"Possible cause: the host became unreachable.";
        case ENOBUFS:
            return @"Possible cause: the network stack ran out of buffer space.";
        case ENOMEM:
            return @"Possible cause: memory allocation failed.";
        default:
            return nil;
    }
}


// Bottom chrome capsule: an optional low-rate blurred backdrop image (from
// StreamBackdropBlur) under a fixed black tint. Without an image it is just
// the tint, which is also what it looks like over black letterbox bars.
@interface VoidBackdropCapsuleView : UIView
// NO for an opaque fill: nothing would show through, so it is never sampled.
@property (nonatomic, assign) BOOL backdropEnabled;
- (void)setFillColor:(UIColor *)color;
- (void)setBackdropImage:(nullable CGImageRef)image;
@end

@implementation VoidBackdropCapsuleView {
    CALayer *_imageLayer;
    CALayer *_tintLayer;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _backdropEnabled = YES;
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = YES;
        _imageLayer = [CALayer layer];
        // The image is a few pixels per capsule; linear magnification is the
        // last smoothing step of the blur.
        _imageLayer.contentsGravity = kCAGravityResize;
        _imageLayer.magnificationFilter = kCAFilterLinear;
        _imageLayer.actions = @{@"bounds": [NSNull null], @"position": [NSNull null]};
        [self.layer addSublayer:_imageLayer];
        _tintLayer = [CALayer layer];
        _tintLayer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.4].CGColor;
        _tintLayer.actions = @{@"bounds": [NSNull null], @"position": [NSNull null]};
        [self.layer addSublayer:_tintLayer];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = self.bounds.size.height / 2.0f;
    _imageLayer.frame = self.bounds;
    _tintLayer.frame = self.bounds;
}

- (void)setFillColor:(UIColor *)color {
    _tintLayer.backgroundColor = color.CGColor;
}

// contents keeps its implicit animation: about once a second the new sample
// cross-fades in instead of popping.
- (void)setBackdropImage:(CGImageRef)image {
    _imageLayer.contents = (__bridge id)image;
}
@end

@implementation StreamFrameViewController {
    ControllerSupport *_controllerSupport;
    StreamManager *_streamMan;
    TemporarySettings *_settings;
    CADisplayLink *_dummyEventLink;
    NSTimer *_inactivityTimer;
    NSTimer *_statsUpdateTimer;
    NSTimer *_timeBatteryUpdateTimer;
    PaddedLabel *_overlayView;
    UITapGestureRecognizer *_menuTapGestureRecognizer;
    UITapGestureRecognizer *_menuDoubleTapGestureRecognizer;
    UITapGestureRecognizer *_playPauseTapGestureRecognizer;
    uint16_t overlayLevel;
    UILabel *_stageLabel;
    UILabel *_tipLabel;
    UIActivityIndicatorView *_spinner;
    UILabel *_timeLabel;
    UILabel *_batteryLabel;
    UIView *_countdownHitAreaView;
    PaddedLabel *_countdownLabel;
    NSTimer *_streamCountdownUpdateTimer;
    StreamCountdownState _streamCountdownState;
    NSTimeInterval _streamCountdownDurationSeconds;
    NSTimeInterval _streamCountdownRemainingSeconds;
    NSDate *_streamCountdownEndDate;
    BOOL _streamCountdownFinishFeedbackShown;
    UIView *_streamCountdownEdgeGlowView;
    // Session stopwatch shown while the countdown is idle. Only time spent
    // streaming counts; a break shorter than kStreamSessionResetGapSeconds
    // keeps the same session.
    NSTimeInterval _streamSessionBankedSeconds;   // streamed time before the current stretch
    CFTimeInterval _streamSessionActiveSince;     // monotonic start of the current stretch; 0 while away
    BOOL _streamSessionConnectionLive;            // connection up and not yet terminated
    BOOL _streamGamepadsReady;                    // ControllerSupport: this connection's pads are up and settled
    NSDate *_streamSessionLastPersistDate;
#if !TARGET_OS_TV
    UIPickerView *_streamCountdownDurationPicker;
#endif
    StreamView *_streamView;
    UIScrollView *_scrollView;
    BOOL _userIsInteracting;
    bool viewJustLoaded;
    bool viewIsBeingResized;
    CGSize _keyboardSize;
    PlotMetrics _decodeMetrics;
    PlotMetrics _frameDropMetrics;
    PlotMetrics _frameQueueMetrics;
    UIWindow *_extWindow;
    UIView *_streamVideoRenderView;
    // Main-like toast UI (reuse from Main page style)
    UIView *_autoEnterToast;
    UILabel *_autoEnterLabel;
    UIButton *_autoEnterCancelButton;
    // Self-heal reconnect guard
    NSTimer *_reconnectTimer;
    double _reconnectElapsedSeconds;
    NSInteger _reconnectProbeTick;
    // Set once the user leaves the stream page (returnToMainFrame / teardown).
    // Async probe completions check this so they never start a StreamManager or
    // a self-heal loop on a popped view controller (zombie session).
    BOOL _hasLeftStreamPage;
    BOOL _hasConnectionStarted;
    // Set when connectionTerminated/stageFailed reported an abnormal end. Blocks
    // clearing the dirty-session flag at teardown: after an abnormal end the host
    // may hold a zombie gamepad slot, so the next session must still reattach.
    BOOL _connectionEndedAbnormally;
    // Background graceful-stop machinery. Once iOS suspends the app, the ENet
    // disconnect can never be delivered: the host keeps a zombie session (and
    // its gamepad slot) alive for the full ping timeout, and a quick resume
    // then streams into the wrong pad slot. So after entering background we
    // keep the stream alive briefly (seamless quick switch-back), then tear it
    // down gracefully while the background task still grants us CPU.
    UIBackgroundTaskIdentifier _bgGracefulStopTask;
    NSUInteger _bgStopEpoch;
    // Writes VoidStreamLastAliveAt every 2s while the connection is healthy.
    // The next session reads it to compute when the host's zombie-session
    // window (ping timeout) ends, so gamepad reattach can fire at the
    // earliest moment slot 0 is winnable instead of on a blind schedule.
    NSTimer *_sessionHeartbeatTimer;
    /*
     * View architecture of this viewController:
     * self.view (named `streamFrameTopLayerView` in StreamView.m, where slide & tap gestures, and onScreenControls & OnScreenWidgetView buttons are registered)
     *   - streamView (where touchHandlers are registered)
     *     - streamVideoRenderView (where stream view is rendered)
     */
    UIWindow *_deviceWindow;
    dispatch_block_t _delayedRemoveExtScreen;
    VideoDecoderRenderer *_videoRenderer;
    BOOL _isRestoringFromPiP;
#if !TARGET_OS_TV
    // Stream gesture table (StreamGestureBindings), rebuilt by configGestures.
    // Edge recognizer -> the StreamGestureAction it performs.
    NSMapTable<UIGestureRecognizer *, NSNumber *> *_edgeGestureActions;
    // Short (~15pt) edge pairs, see configGestures: passive observer + the one
    // that withholds touches landing on a tap-style OSC control.
    NSHashTable<UIGestureRecognizer *> *_shortEdgePassiveRecognizers;
    NSHashTable<UIGestureRecognizer *> *_shortEdgeOverControlRecognizers;
    MultiFingerHoldGestureRecognizer *_holdGestureRecognizer;
    LayoutOnScreenControlsViewController *_layoutOnScreenControlsVC;
    ToolboxViewController* toolBoxViewController;
    UIControl *_toolboxOverlay;
#pragma mark Snap ratio button
    UIButton *_snapRatioButton;
    UIButton *_oscModeButton;
    UIButton *_rotationLockToggleButton;
    UIButton *_gyroToggleButton;
    // Bottom-right quick menu: a blank capsule in the corner that pops a
    // horizontal panel of host shortcuts above itself.
    UIButton *_quickMenuButton;
    UIButton *_modeSwitchButton;                 // bottom-left corner, invisible: GAME <-> DESK in one tap
    VoidBackdropCapsuleView *_toggleRowBackground; // one capsule behind OSC/snap/gyro/rot
    VoidBackdropCapsuleView *_quickMenuBackdrop;   // behind the quick menu button
    UIView *_quickMenuPanel;
    UIControl *_quickMenuDismissCatcher;
    // Logical open state (the panel may still be attached while fading out);
    // the token invalidates a stale close-animation completion on reopen.
    BOOL _quickMenuOpen;
    NSUInteger _quickMenuToken;
    NSArray<RemoteCommand *> *_quickMenuCommands; // snapshot behind the panel's items
    // Agent-driven parking: the game on top is behind one of its dialogs or
    // in its launcher ("transient desk"). Same suspension as the hold, so
    // nothing the user chose (mode, visibility) is touched.
    BOOL _oscAgentSuspended;
    BOOL _oscAgentSuspendOptOut;             // user acted during the park: stay out until the game returns
    NSUInteger _oscAgentSuspendToken;        // settle timer generation
    BOOL _oscAgentParkPending;               // settle timer armed (one per transient episode)
    // The agent's process on top (any mode) and its per-game profile.
    NSString *_hostProcess;
    GameProfile *_gameProfile;
    // Audio follows Game/Desk (see audio_update).
    BOOL _audioFollowSession;          // this connection launched with host audio on for it
    NSString *_audioRouteSent;         // last "ipad"/"host" sent to the live agent, nil = none
    CFTimeInterval _audioRouteSentAt;
    BOOL _audioHostKnown;              // the live agent has given a (non-transient) verdict
    BOOL _audioHostGame;               // ...and it says a game is what's on the streamed display
    NSUInteger _audioHostToken;        // pending game -> desk hold
    BOOL _audioLeavePending;           // that hold is running (repeated desk lines don't restart it)
    NSString *_audioHostProcess;       // top process of the last non-transient agent state
    BOOL _audioOverrideTracked;        // a manual GAME is in force...
    NSString *_audioOverrideProcess;   // ...for the process that was on top when it was set
    NSUInteger _audioRetryCount;
    NSInteger _audioManual;            // AudioOutputAuto / iPad / PC (command manager "Audio Output")
    UILabel *_audioToast;
    NSString *_audioShownStatus;       // last status the visible indicators were built with
    NSUInteger _audioToastToken;
    NSUInteger _nudgeGeneration;             // bumped by every mode switch and by stream stop: queued nudges die
    // OSC visibility model — see "OSC visibility & hide mode".
    BOOL _oscHidden;                         // right-edge swipe / detector
    OscHideMode _oscModeOverride;            // Auto unless the mode button was tapped this session
    BOOL _oscManualVisibility;               // right-edge swipe used since the last real scene change
    HostStateClient *_hostStateClient;       // host agent link; outranks the pixel detector while live
    BOOL _hostAgentLive;
    NSString *_emuSessionSent;               // last {"cmd":"session"} sent on this agent link (nil: none yet):
                                             // "away" | "active-hold" (active, resume:false) | "active" (resume:true) | "off"
    // Exit held until the agent acked the final "away" (see
    // returnToMainFrameAllowingBackgroundAutoResume:). While set, further exit
    // requests only fold into the one pending teardown.
    BOOL _exitAwaitingAgentAck;
    BOOL _exitAllowBackgroundResume;
    // Keeps the process running through that wait (the user may background
    // right after exiting); ended a few seconds after the teardown.
    UIBackgroundTaskIdentifier _exitAckTask;
    // Run once the (possibly deferred) exit teardown has actually happened.
    NSMutableArray<dispatch_block_t> *_afterExitTeardown;
    BOOL _dummyEventPausedForBackground;     // keep-alive paused by didEnterBackground, resumed by didBecomeActive
    BOOL _detectorFits;                      // detector's own 16:9 verdict, kept apart from the applied one
    // The agent's game on top (lower-cased exe; nil unless the agent says
    // game) and what the per-process ratio memory needs about it.
    NSString *_hostGameProcess;
    BOOL _hostGameForeground;
    BOOL _hostGameCovers;                    // the game's window covers the display
    BOOL _hostGameExclusive169;              // covers the display and its client area is 16:9 (mode change)
    CFTimeInterval _hostGameSince;           // CACurrentMediaTime of the last change of the above
    NSUInteger _learn169Token;               // pending "fit held long enough" check
    // Layout slot: YES while the full-display-game layout should be on.
    BOOL _layoutFullSlotActive;
    NSUInteger _layoutToken;
    StreamContentClass _oscDetectedContent;  // last debounced detector verdict
    // YES from viewDidLoad until osc_configureForStream: the OSC stays fully
    // Off (not translucent) while connecting, whatever the hide mode says.
    BOOL _oscAwaitingStream;
    BOOL _oscAutoDetectApplicable;           // stream aspect matches the screen (iPad-size host display)
    // Auto snap ratio — see "Snap ratio (16:9 / FULL)". Shares the detector
    // and its applicability with the OSC hide mode.
    BOOL _snapDetectedFits;                  // detector: content sits inside the centred 16:9 region
    SnapRatioOverride _snapRatioOverride;    // None unless the ratio button was tapped this session
    // Opaque black sheet behind the Metal video view. The Metal view is
    // shifted (snap-to-top / keyboard lift), and whatever it uncovers is
    // self.view's theme background — this keeps those regions letterbox-black
    // like the AVSampleBuffer path, where a full-screen video surface always
    // covered the back. Hidden until streaming is configured so the themed
    // loading screen keeps its look.
    UIView *_metalBackdropView;
#else
    UITapGestureRecognizer *_menuTapGestureRecognizer;
    UITapGestureRecognizer *_menuDoubleTapGestureRecognizer;
    UITapGestureRecognizer *_playPauseTapGestureRecognizer;
#endif

}

static NSString * const kStreamOrientationLockEnabledKey = @"streamOrientationLockEnabled";

BOOL gStreamOrientationLocked = NO;
UIInterfaceOrientationMask gStreamOrientationLockedMask = UIInterfaceOrientationMaskLandscape;

static NSString * const kStreamCountdownDurationSecondsKey = @"StreamCountdownDurationSeconds";
static NSString * const kStreamCountdownStateKey = @"StreamCountdownState";
static NSString * const kStreamCountdownEndDateKey = @"StreamCountdownEndDate";
static NSString * const kStreamCountdownRemainingSecondsKey = @"StreamCountdownRemainingSeconds";
static const NSTimeInterval kStreamCountdownDefaultDurationSeconds = 5 * 60;
static const NSTimeInterval kStreamCountdownMinimumDurationSeconds = 10;
static const NSTimeInterval kStreamCountdownMaximumDurationSeconds = (23 * 60 * 60) + (59 * 60);
static const NSInteger kStreamCountdownMaximumPickerMinutes = (23 * 60) + 59;
static const NSInteger kStreamCountdownPickerSecondStep = 10;
static const NSInteger kStreamCountdownPickerSecondRows = 6;
static NSString * const kStreamSessionElapsedSecondsKey = @"StreamSessionElapsedSeconds";
static NSString * const kStreamSessionLastActiveDateKey = @"StreamSessionLastActiveDate";
static const NSTimeInterval kStreamSessionResetGapSeconds = 15 * 60;

// 根据当前视图 bounds 判断是否横屏
- (BOOL)osc_isCurrentLandscapeInViewBounds {
    return self.view.bounds.size.width > self.view.bounds.size.height;
}

// The scene the stream is in right now: portrait, landscape, or landscape with a
// full-display game on (see layout_update).
- (OSCScene)osc_currentScene {
    if (![self osc_isCurrentLandscapeInViewBounds]) return OSCScenePortrait;
    return _layoutFullSlotActive ? OSCSceneLandscapeFullGame : OSCSceneLandscape;
}

// Make the layout bound to the current scene the selected one (falls back to the
// landscape layout / Default, never to "nothing"). Returns YES when it changed;
// the caller reloads.
- (BOOL)osc_selectSceneLayout {
    // While the editor is open the selected layout is the one being edited; switching
    // it underneath would make the next save write those widgets into another layout.
    // oscLayoutClosed re-runs this once the editor is gone.
    if (self->_streamView.widgetToolOpened) return NO;
    [OSCSceneManager migrateIfNeeded];
    OSCProfilesManager *pm = [OSCProfilesManager sharedManager:self.view.bounds];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (OSCProfile *p in [pm getAllProfiles]) if (p.name) [names addObject:p.name];
    if (names.count == 0) return NO;   // profiles not readable right now; keep what is showing
    NSString *wanted = [OSCSceneManager resolvedProfileNameForScene:[self osc_currentScene] existingNames:names];
    if (![names containsObject:wanted]) return NO;
    NSString *current = [[pm getSelectedProfile] name];
    if ([current isEqualToString:wanted]) return NO;
    [pm setProfileToSelected:wanted];
    return YES;
}

// Show the scene's layout, reloading OSC + widgets only when it changes.
- (void)osc_applyLockForCurrentOrientationInStreamingIfNeeded {
    if ([self osc_selectSceneLayout]) {
        // 刷新串流界面上的 OSC 与键盘控件
        if (self->_controllerSupport && self->_streamConfig) {
            [self->_streamView reloadOnScreenControlsRealtimeWith:(ControllerSupport*)self->_controllerSupport
                                                         andConfig:(StreamConfiguration*)self->_streamConfig];
        }
        [self->_streamView reloadOnScreenWidgetViews];
    }
}

// 应用当前屏幕方向的方向锁定
- (void)osc_applyLockForCurrentOrientation {
    [self osc_applyLockForCurrentOrientationInStreamingIfNeeded];
}

- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    _streamView.hidden = YES;
    if (self.imguiView) {
        self.imguiView.mtkView.hidden = YES;
        Log(LOG_I, @"Hiding ImGui view for PiP start.");
    }
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController failedToStartPictureInPictureWithError:(NSError *)error {
    Log(LOG_E, @"PiP Failed to Start: %@", error);
    _streamView.hidden = NO;
}

- (void)pictureInPictureControllerWillStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    _streamView.hidden = NO;
    if (self.imguiView) {
        self.imguiView.mtkView.hidden = NO;
        Log(LOG_I, @"Showing ImGui view after PiP stop.");
    }

    if (!_isRestoringFromPiP) {
        [self returnToMainFrame];
    }
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL restored))completionHandler {
    _isRestoringFromPiP = YES;
    _streamView.hidden = NO;
    if (self.imguiView) {
        self.imguiView.mtkView.hidden = NO;
        Log(LOG_I, @"Showing ImGui view for PiP restore.");
    }
    completionHandler(YES);
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController
           didTransitionToRenderSize:(CMVideoDimensions)newRenderSize API_AVAILABLE(ios(15.0)){
    Log(LOG_I, @"PiP transitioned to size: %d x %d", newRenderSize.width, newRenderSize.height);
 }

// Indicate that playback is never paused for a live stream
- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)pictureInPictureController API_AVAILABLE(ios(14.0)) {
    return NO;
}

// Return an indefinite time range for a live stream
- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)pictureInPictureController API_AVAILABLE(ios(14.0)) {
    return CMTimeRangeMake(kCMTimeZero, kCMTimePositiveInfinity);
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController setPlaying:(BOOL)playing API_AVAILABLE(ios(14.0)) {
}

// Live streams typically can't skip, so just call the completion handler.
- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController skipByInterval:(CMTime)skipInterval completionHandler:(void (^)(void))completionHandler API_AVAILABLE(ios(14.0)) {
    if (completionHandler) {
        completionHandler();
    }
}

- (BOOL)isFirstStreaming {
    NSString *key = @"hasStreamedBefore";
    BOOL streamedBefore = [[NSUserDefaults standardUserDefaults] boolForKey:key];

    if (!streamedBefore) {
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:key];
        [[NSUserDefaults standardUserDefaults] synchronize]; // iOS 12+ 可省略
        return YES;
    }
    return NO;
}


- (bool)isOscLayoutToolEnabled{
    return (_settings.touchMode.intValue == RelativeTouch || _settings.touchMode.intValue == NativeTouch || _settings.touchMode.intValue == AbsoluteTouch) && _settings.onscreenControls.intValue == OnScreenControlsLevelCustom;
}

- (void)setupPiPControllerWithRenderer:(VideoDecoderRenderer *)videoRenderer {    // Ensure we have the renderer and its layer
    if (self.pipController) {
        return;
    }
    Log(LOG_I, @"Setting up PiP controller...");

    if (!videoRenderer || !videoRenderer.displayLayer) {
        Log(LOG_E, @"PiP setup failed: Video renderer or display layer not ready.");
        return;
    }

    AVSampleBufferDisplayLayer *streamLayer = videoRenderer.displayLayer;

    if ([AVPictureInPictureController isPictureInPictureSupported]) {
        if (@available(iOS 15.0, *)) {
            self.pipContentSource = [[AVPictureInPictureControllerContentSource alloc] initWithSampleBufferDisplayLayer:streamLayer playbackDelegate:(id<AVPictureInPictureSampleBufferPlaybackDelegate>)self];
            self.pipController = [[AVPictureInPictureController alloc] initWithContentSource:self.pipContentSource];
            self.pipController.canStartPictureInPictureAutomaticallyFromInline = YES;
        } else {
            Log(LOG_E, @"PiP not fully supported on this device.");
            return;
        }

        if (self.pipController) {
            self.pipController.delegate = self;
            Log(LOG_I, @"PiP controller created successfully.");
        } else {
            Log(LOG_E, @"Failed to create PiP controller.");
        }
    } else {
        Log(LOG_E, @"PiP not supported on this device.");
    }
}

- (void)cleanupPiPController {
    if (self.pipController) {
        self.pipController.delegate = nil;
        self.pipController = nil;
        if (@available(iOS 15.0, *)) {
            self.pipContentSource = nil;
        }

        Log(LOG_I, @"PiP controller cleaned up.");
    }
}

- (void)updateToolboxSpecialEntries{
    if([self isOscLayoutToolEnabled]){
        if(![toolBoxViewController.specialEntries containsObject:@"widgetLayoutTool"]) [toolBoxViewController.specialEntries insertObject:@"widgetLayoutTool" atIndex:0];
        if(![toolBoxViewController.specialEntries containsObject:@"widgetSwitchTool"]) [toolBoxViewController.specialEntries insertObject:@"widgetSwitchTool" atIndex:1];
    }
    else{
        [toolBoxViewController.specialEntries removeObject:@"widgetLayoutTool"];
        [toolBoxViewController.specialEntries removeObject:@"widgetSwitchTool"];
    }
    // PiP is only functional on the AVSB backend (see videoContentShown)
    if(_settings.enablePIP && [_settings.renderingBackend intValue] == RENDER_AVSB){
        if(![toolBoxViewController.specialEntries containsObject:@"enterPip"]) [toolBoxViewController.specialEntries addObject:@"enterPip"];
    }
    else [toolBoxViewController.specialEntries removeObject:@"enterPip"];
    
    NSLog(@"toolBoxViewController.specialEntries %@", toolBoxViewController.specialEntries);
}

- (void)configOscLayoutTool{

    if([self isOscLayoutToolEnabled]){
        // Never rebuild the editor VC while it is being shown: replacing the ivar
        // mid-edit orphans the presented editor, and (worse) loading the new
        // instance's view would run its viewDidLoad, which repoints the
        // process-wide OSCProfilesManager widget set to the new instance's EMPTY
        // set — every subsequent save (including the auto-save on app resign)
        // would then silently drop all widgets from the profile.
        if (_layoutOnScreenControlsVC != nil && _layoutOnScreenControlsVC.presentingViewController != nil) {
            return;
        }
        /* sets a reference to the correct 'LayoutOnScreenControlsViewController' depending on whether the user is on an iPhone or iPad */
        // _layoutOnScreenControlsVC = [[LayoutOnScreenControlsViewController alloc] init];
        BOOL isIPhone = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone);
        if (isIPhone) {
            UIStoryboard *storyboard = [UIStoryboard storyboardWithName:@"iPhone" bundle:nil];
            _layoutOnScreenControlsVC = [storyboard instantiateViewControllerWithIdentifier:@"LayoutOnScreenControlsViewController"];
        }
        else {
            UIStoryboard *storyboard = [UIStoryboard storyboardWithName:@"iPad" bundle:nil];
            _layoutOnScreenControlsVC = [storyboard instantiateViewControllerWithIdentifier:@"LayoutOnScreenControlsViewController"];
            _layoutOnScreenControlsVC.modalPresentationStyle = UIModalPresentationFullScreen;
        }
        // NOTE: do NOT touch _layoutOnScreenControlsVC.view here. Accessing .view
        // force-loads the view and runs viewDidLoad immediately (repointing the
        // static widget set, see above). The clear background this line used to set
        // now lives in the editor's own viewDidLoad.
        _layoutOnScreenControlsVC.modalPresentationStyle = UIModalPresentationOverCurrentContext;
    }
    //NSLog(@"in osc frameview gestures: %d", (uint32_t)[self.view.gestureRecognizers count]);
    //NSLog(@"in osc streamview gestures: %d", (uint32_t)[_streamView.gestureRecognizers count]);
}

- (void)presentToolboxViewController{
    [self quickMenu_dismissAnimated:NO];
    [self configOscLayoutTool];
    ToolboxViewController* oldToolboxVC = toolBoxViewController;
    toolBoxViewController = [[ToolboxViewController alloc] init];
    toolBoxViewController.specialEntryDelegate = self;
    toolBoxViewController.specialEntries = oldToolboxVC.specialEntries;
    toolBoxViewController.modalPresentationStyle = UIModalPresentationOverCurrentContext;
    toolBoxViewController.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    // delegate will be set again in completion when presentationController is ready

    [self presentViewController:toolBoxViewController animated:YES completion:^{
        // Ensure delegate is set after presentation
        self->toolBoxViewController.presentationController.delegate = self;
        //[self->toolBoxViewController setupConstraints];
    }];

    id<UIViewControllerTransitionCoordinator> presentationCoordinator = self.transitionCoordinator ?: toolBoxViewController.transitionCoordinator;
    if (presentationCoordinator) {
        [presentationCoordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
            UIView *container = self->toolBoxViewController.view.superview ?: self.view;
            if (self->_toolboxOverlay == nil) {
                CGRect frame = container.bounds;
                self->_toolboxOverlay = [[UIControl alloc] initWithFrame:frame];
                self->_toolboxOverlay.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.4];
                self->_toolboxOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                [self->_toolboxOverlay addTarget:self action:@selector(_toolboxOverlayTapped) forControlEvents:UIControlEventTouchDown];
                self->_toolboxOverlay.alpha = 0.0;
            }
            if (self->_toolboxOverlay.superview != container) {
                [self->_toolboxOverlay removeFromSuperview];
                [container insertSubview:self->_toolboxOverlay belowSubview:self->toolBoxViewController.view];
            }
            self->_toolboxOverlay.alpha = 1.0; // will animate alongside transition
        } completion:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
            if ([context isCancelled]) {
                // Rollback overlay if presentation cancelled
                [self _removeToolboxOverlayIfNeeded];
            }
        }];
    } else {
        // Fallback: insert on next runloop to minimize latency
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *container = self->toolBoxViewController.view.superview ?: self.view;
            if (self->_toolboxOverlay == nil) {
                CGRect frame = container.bounds;
                self->_toolboxOverlay = [[UIControl alloc] initWithFrame:frame];
                self->_toolboxOverlay.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.4];
                self->_toolboxOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                [self->_toolboxOverlay addTarget:self action:@selector(_toolboxOverlayTapped) forControlEvents:UIControlEventTouchDown];
                self->_toolboxOverlay.alpha = 0.0;
            }
            if (self->_toolboxOverlay.superview != container) {
                [self->_toolboxOverlay removeFromSuperview];
                [container insertSubview:self->_toolboxOverlay belowSubview:self->toolBoxViewController.view];
            }
            [UIView animateWithDuration:0.2 animations:^{ self->_toolboxOverlay.alpha = 1.0; }];
        });
    }
}

- (void)_toolboxOverlayTapped {
    [UIView animateWithDuration:0.2 animations:^{ self->_toolboxOverlay.alpha = 0.0; }];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)presentationControllerWillDismiss:(UIPresentationController *)presentationController {
    // Fade out overlay alongside dismissal
    [UIView animateWithDuration:0.2 animations:^{ self->_toolboxOverlay.alpha = 0.0; }];
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    [self _removeToolboxOverlayIfNeeded];
}

- (void)_removeToolboxOverlayIfNeeded {
    if (_toolboxOverlay && _toolboxOverlay.superview) {
        [_toolboxOverlay removeFromSuperview];
    }
}

- (void)configGestures{
    _edgeGestureActions = [NSMapTable weakToStrongObjectsMapTable];
    _shortEdgePassiveRecognizers = [NSHashTable weakObjectsHashTable];
    _shortEdgeOverControlRecognizers = [NSHashTable weakObjectsHashTable];

    // Edge swipes: one action per edge, from the gesture table.
    for (NSNumber *triggerNumber in @[@(StreamGestureTriggerLeftEdge), @(StreamGestureTriggerRightEdge)]) {
        StreamGestureTrigger trigger = triggerNumber.integerValue;
        StreamGestureAction action = [StreamGestureBindings actionForTrigger:trigger];
        if (action == StreamGestureActionNone) continue; // unbound edge: no recognizer
        UIRectEdge edge = trigger == StreamGestureTriggerLeftEdge ? UIRectEdgeLeft : UIRectEdgeRight;
        if (action == StreamGestureActionSettings || action == StreamGestureActionToolbox) {
            [self configSheetEdgeGesture:edge action:action];
        } else {
            [self configShortEdgeGesture:edge action:action];
        }
    }

    // 3/4/5-finger holds. One recognizer serves every hold binding; it decides
    // per finger count whether to time at all (fingerCountEnabled).
    _holdGestureRecognizer = [[MultiFingerHoldGestureRecognizer alloc] initWithTarget:self action:@selector(handleHoldGesture:)];
    _holdGestureRecognizer.streamView = _streamView;
    __weak typeof(self) weakSelf = self;
    _holdGestureRecognizer.fingerCountEnabled = ^BOOL(NSInteger fingers) {
        return [weakSelf holdGestureEnabledForFingers:fingers];
    };
    // On self.view (streamFrameTopLayerView): every stream touch passes it in all
    // touch modes — the bare StreamView (native / relative), the StreamView inside
    // the zoom scroll view (absolute), and fingers the OSC touch block withholds
    // (they still hit-test to the StreamView). OSC widgets and controls are
    // siblings under the same view, so the recognizer can see and skip them.
    [self.view addGestureRecognizer:_holdGestureRecognizer];
}

// Settings / toolbox: the long slide (slideToSettingsDistance of the width),
// passive — it never delays or cancels the view's touches.
- (void)configSheetEdgeGesture:(UIRectEdge)edge action:(StreamGestureAction)action {
    CustomEdgeSlideGestureRecognizer *recognizer = [[CustomEdgeSlideGestureRecognizer alloc] initWithTarget:self action:@selector(handleSheetEdgeGesture:)];
    recognizer.edges = edge;
    recognizer.normalizedThresholdDistance = _settings.slideToSettingsDistance.floatValue;
    recognizer.delaysTouchesBegan = NO;
    recognizer.delaysTouchesEnded = NO;
    // Finger-only: Apple Pencil must stay fully interactive across the whole
    // screen, including the edge zones — it never opens the settings sidebar.
    recognizer.allowedTouchTypes = @[@(UITouchTypeDirect)];
    [_edgeGestureActions setObject:@(action) forKey:recognizer];
    [self.view addGestureRecognizer:recognizer];
}

// Quick actions (the OSC toggle, and keyboard / editor / command when bound to
// an edge): a short ~15pt slide, split over two recognizers by what sits under
// the finger — see gestureRecognizer:shouldReceiveTouch:.
- (void)configShortEdgeGesture:(UIRectEdge)edge action:(StreamGestureAction)action {
    CGFloat smallThreshold = 15.0f / self.view.frame.size.width; // ~15pt swipe distance

    CustomEdgeSlideGestureRecognizer *passive = [[CustomEdgeSlideGestureRecognizer alloc] initWithTarget:self action:@selector(handleShortEdgeGesture:)];
    passive.edges = edge;
    passive.normalizedThresholdDistance = smallThreshold;
    passive.delaysTouchesBegan = NO;
    passive.delaysTouchesEnded = NO;
    passive.cancelsTouchesInView = NO;
    // Finger-only: pencil never toggles the OSC, and — since shouldReceiveTouch is
    // what arms the edge gesture suppression — pencil touches near the edge can no
    // longer freeze OSC/stream input either.
    passive.allowedTouchTypes = @[@(UITouchTypeDirect)];
    passive.delegate = self;
    passive.edgeDelegate = self;
    [_edgeGestureActions setObject:@(action) forKey:passive];
    [_shortEdgePassiveRecognizers addObject:passive];
    [self.view addGestureRecognizer:passive];

    // Second recognizer for touches that land ON a tap-style OSC control
    // (button widgets, legacy A/B/X/Y/L*/R*/start/select layers) inside the edge
    // strip. The passive recognizer above can't take those: it never cancels the
    // view's touches, so a swipe starting on R2 would both press R2 and fire the
    // gesture. This one uses UIKit's delaysTouchesBegan — the control's touchesBegan
    // is withheld until the recognizer decides — and decides fast (see
    // CustomEdgeSlideGestureRecognizer.earlyDecision): a finger that starts sliding
    // inward at once is the edge gesture and the control never sees it; a finger
    // that rests, taps, or moves vertically hands the control its normal touch
    // sequence ~70ms late at most. Tap → control, drag → gesture, never both.
    CustomEdgeSlideGestureRecognizer *overControl = [[CustomEdgeSlideGestureRecognizer alloc] initWithTarget:self action:@selector(handleShortEdgeGesture:)];
    overControl.edges = edge;
    overControl.normalizedThresholdDistance = smallThreshold;
    overControl.earlyDecision = YES;
    overControl.delaysTouchesBegan = YES;
    overControl.delaysTouchesEnded = NO;
    overControl.cancelsTouchesInView = YES;
    overControl.allowedTouchTypes = @[@(UITouchTypeDirect)];
    overControl.delegate = self;
    overControl.edgeDelegate = self;
    [_edgeGestureActions setObject:@(action) forKey:overControl];
    [_shortEdgeOverControlRecognizers addObject:overControl];
    [self.view addGestureRecognizer:overControl];
}

- (void)handleSheetEdgeGesture:(UIGestureRecognizer *)recognizer {
    NSNumber *action = [_edgeGestureActions objectForKey:recognizer];
    if (action) [self performStreamGestureAction:action.integerValue fromHold:nil];
}

- (void)handleShortEdgeGesture:(UIGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateEnded) return;
    NSNumber *action = [_edgeGestureActions objectForKey:recognizer];
    if (action) [self performStreamGestureAction:action.integerValue fromHold:nil];
}

- (BOOL)holdGestureEnabledForFingers:(NSInteger)fingers {
    StreamGestureAction action = [StreamGestureBindings actionForTrigger:[StreamGestureBindings holdTriggerForFingerCount:fingers]];
    if (action == StreamGestureActionNone) return NO;
    // Not while the layout editor, the settings sidebar, the toolbox or the
    // quick menu is up.
    if (_streamView.widgetToolOpened) return NO;
    if (self.presentedViewController != nil) return NO;
    if ([self quickMenu_isOpen]) return NO;
    if (self.revealViewController && self.revealViewController.frontViewPosition != FrontViewPositionLeft) return NO;
    if (action == StreamGestureActionLayoutEditor && ![self isOscLayoutToolEnabled]) return NO;
    if (action == StreamGestureActionGestureCommand && [StreamGestureBindings commandString].length == 0) return NO;
    return YES;
}

- (void)handleHoldGesture:(MultiFingerHoldGestureRecognizer *)recognizer {
    StreamGestureAction action = [StreamGestureBindings actionForTrigger:[StreamGestureBindings holdTriggerForFingerCount:recognizer.recognizedFingerCount]];
    if (action == StreamGestureActionNone) return;
    [self performStreamGestureAction:action fromHold:recognizer];
}

// Single dispatch point for every stream gesture binding.
- (void)performStreamGestureAction:(StreamGestureAction)action fromHold:(MultiFingerHoldGestureRecognizer *)hold {
    switch (action) {
        case StreamGestureActionSettings:
            [self expandSettingsView];
            break;
        case StreamGestureActionToolbox:
            if (self.presentedViewController == nil && !_streamView.widgetToolOpened) [self presentToolboxViewController];
            break;
        case StreamGestureActionSoftKeyboard:
            if (_streamView.widgetToolOpened) break;
            // An edge swipe has no finger over the picture: keep its middle visible.
            [_streamView toggleKeyboardFromTouchPointHeight:hold ? hold.lowestTouchPointHeight : CGRectGetHeight(self.view.bounds) * 0.5];
            break;
        case StreamGestureActionLayoutEditor:
            if (![self isOscLayoutToolEnabled] || _streamView.widgetToolOpened || self.presentedViewController != nil) break;
            [self handleWidgetLayoutGesture];
            break;
        case StreamGestureActionToggleOsc:
            [self toggleOscVisibility];
            break;
        case StreamGestureActionGestureCommand:
            [self performGestureCommand];
            break;
        default:
            break;
    }
}

// The gesture command: toolbox built-ins are performed by the stream (as the
// quick menu does); everything else goes out as a one-shot press like the
// fullscreen widget's double tap.
- (void)performGestureCommand {
    if (_streamView.widgetToolOpened) return;
    NSString *cmd = [StreamGestureBindings commandString];
    if (cmd.length == 0) return;
    if ([cmd.uppercaseString isEqualToString:CommandManager.softKeyboardCommand]) {
        [self toggleSoftKeyboard];
        return;
    }
    if ([cmd.uppercaseString isEqualToString:CommandManager.audioOutputCommand]) {
        [self cycleAudioOutput];
        return;
    }
    [_streamView sendOneShotCommand:cmd];
}

- (void)configZoomGestureAndAddStreamView{
    if (_settings.touchMode.intValue == AbsoluteTouch) {
        if(!_scrollView) _scrollView = [[UIScrollView alloc] initWithFrame:self.view.frame];
#if !TARGET_OS_TV
        [_scrollView.panGestureRecognizer setMinimumNumberOfTouches:2];
        [_scrollView.panGestureRecognizer setMaximumNumberOfTouches:2]; // reduce competing with keyboardToggleRecognizer in StreamView.
#endif
        [_scrollView setShowsHorizontalScrollIndicator:NO];
        [_scrollView setShowsVerticalScrollIndicator:NO];
        [_scrollView setDelegate:self];
        [_scrollView setMaximumZoomScale:10.0f];
        if(!_mainFrameViewcontroller.settingsExpandedInStreamView){
            // Add StreamView inside a UIScrollView for absolute mode
            [_scrollView addSubview:_streamView];
            // Insert at index 0 to ensure it doesn't cover OSC controls (CALayers)
            [self.view insertSubview:_scrollView atIndex:0];
        }
    }
    else{
        // Add streamView directly to self.view in other touch modes
        // Insert at index 0 to ensure it doesn't cover OSC controls (CALayers)
        if([_streamView.superview isKindOfClass:[UIScrollView class]]){
            [_streamView removeFromSuperview];
        }
        [self.view insertSubview:_streamView atIndex:0];
    }
}

- (void)reConfigStreamViewRealtime {
    [self reConfigStreamViewRealtimeAndReloadSettings:YES];
}

// key implementation of reconfiguring streamview after realtime setting menu is closed.
- (void)reConfigStreamViewRealtimeAndReloadSettings:(BOOL)reloadSettings{
    //[self.view removeGestureRecognizer:]
    //first, remove all gesture recognizers:
    if (self->_streamView) {
        [self->_streamView endRightEdgeGestureSuppression];
    }
    for (UIGestureRecognizer *recognizer in _streamView.gestureRecognizers) {
        // The pencil hover recognizer lives for the whole stream: removing it
        // mid-hover loses the hover until the pencil leaves and re-enters range.
        if ([recognizer isKindOfClass:[UIHoverGestureRecognizer class]]) continue;
        [_streamView removeGestureRecognizer:recognizer];
    }
    for (UIGestureRecognizer *recognizer in self.view.gestureRecognizers) {
        [self.view removeGestureRecognizer:recognizer];
    }
    
    if (reloadSettings) {
        _settings = [[[DataManager alloc] init] getSettings];  //StreamFrameViewController retrieve the settings here.
    }
    overlayLevel = _settings.statsOverlayLevel.intValue;
    self->_streamView.blockStreamTouchesWhileOscActive = VoidStreamTouchBlockEnabled(); // sidebar switch
    if(viewIsBeingResized) viewIsBeingResized = false;
    else [self configOscLayoutTool];
    [self updateToolboxSpecialEntries];
    [self configGestures];
    [self configZoomGestureAndAddStreamView];
    [self->_streamView disableOnScreenControls]; //don't know why but this must be called outside the streamview class, just put it here. execute in streamview class cause hang
    [self.mainFrameViewcontroller reloadStreamConfig]; // reload streamconfig
    
    NSLog(@"viewJustloaded: %d", viewJustLoaded);
    if(!viewJustLoaded) [_controllerSupport updateControllerSupport:self.streamConfig delegate:self];
    else viewJustLoaded = false;
    // reload controllerSupport obj, this is mandatory for OSC reload,especially when the stream view is launched without OSC
    [_streamView setupStreamView:_controllerSupport interactionDelegate:self config:self.streamConfig streamFrameTopLayerView:self.view]; //reinitiate setupStreamView process.
        // we got self.view passed to streamView class as the topLayerView, will be useful in many cases
    [self->_streamView reloadOnScreenControlsRealtimeWith:(ControllerSupport*)_controllerSupport
                                        andConfig:(StreamConfiguration*)_streamConfig]; //reload OSC here.
    [self->_streamView reloadOnScreenWidgetViews]; //reload keyboard buttons here. the keyboard widget view will be added to the streamframe view instead streamview, the highest layer, which saves a lot of reengineering

    // The reloads above re-apply the OSC presentation inside StreamView; bring
    // the bottom chrome and the mode button back in sync with it.
    [self osc_applyPresentation];
    [self reloadAirPlayConfig];
    [self mousePresenceChanged];
    [self applySnapToTopIfNeeded];
    
    // Invalidate the old timer to prevent duplicates
    if (self->_statsUpdateTimer) {
        [self->_statsUpdateTimer invalidate];
        self->_statsUpdateTimer = nil;
    }
    // Re-schedule the timer only if the overlay is enabled
    if (_settings.statsOverlayEnabled) {
        self->_statsUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0f
                                                                 target:self
                                                               selector:@selector(updateStatsOverlay)
                                                               userInfo:nil
                                                                repeats:YES];
    } else {
        // Ensure the overlay is removed when disabled
        [_overlayView removeFromSuperview];
    }
    
    // Restart time and battery update timer
    [self restartTimeBatteryUpdateTimer];
    
    // Re-create the ImGui view to properly apply the 'enableGraphs' setting
    if (self.imguiView && self.imguiView.mtkView) {
        [self.imguiView stop];
        [self.imguiView.mtkView removeFromSuperview];
        self.imguiView = nil;
    }
    self.imguiView = [[ImGuiRenderer alloc] initWithFrame:self.view.bounds
                                                streamFps:[_settings.framerate intValue]
                                             enableGraphs:_settings.enableGraphs
                                             graphOpacity:[_settings.graphOpacity intValue]];
    self.imguiView.mtkView.userInteractionEnabled = NO;
    [self.view addSubview:self.imguiView.mtkView];

    // Ensure views are layered correctly
    // Metal view should be at the bottom for video rendering
    if (self.metalViewController && self.metalViewController.view.superview) {
        [self.view sendSubviewToBack:self.metalViewController.view];
    }
    // StreamView should also be at the back so OSC CALayers on self.view show
    if (self->_streamView && self->_streamView.superview) {
        [self.view sendSubviewToBack:self->_streamView];
    }
    // Black backdrop goes bottom-most; streaming is configured now, so it can
    // take over from the themed loading background.
    if (_metalBackdropView && _metalBackdropView.superview) {
        [self.view sendSubviewToBack:_metalBackdropView];
        _metalBackdropView.hidden = NO;
    }
    // ImGui view should be on top for debug graphs
    if (self.imguiView && self.imguiView.mtkView.superview) {
        [self.view bringSubviewToFront:self.imguiView.mtkView];
    }

    [self startDummyEventLinkIfEnabled];

    NSLog(@"frameview gestures: %d", (uint32_t)[self.view.gestureRecognizers count]);
    NSLog(@"streamview gestures: %d", (uint32_t)[_streamView.gestureRecognizers count]);
    // Ensure ratio button is created/updated after reconfig
    [self updateSnapRatioButton];
    [self audio_update];   // the follow switch may have been turned off
    if (_timeLabel && _batteryLabel) {
        [self updateTimeBatteryDisplay];
    }
    // Hidden-OSC reference dots: re-place them now that the video is
    // re-stacked / snapped, then open their tuner if the sidebar asked for it.
    [OSCAnchorOverlay refresh];
    [OSCAnchorOverlay openTunerIfRequested];
}

- (void)applySnapToTopIfNeeded {
    [self snap_syncOverrideToStreamView];
    BOOL isPad = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad;
    // An open keyboard's lift rides on top of whatever base is applied here;
    // originalFrame stays the unlifted frame so keyboardWillHide restores it.
    CGFloat keyboardLift = [_streamView activeKeyboardLift];
    if (!isPad || !_settings.snapScreenToTop) {
        // Restore to original position
        CGRect f = _streamView.frame;
        f.origin.y = -keyboardLift;
        _streamView.frame = f;
        f.origin.y = 0;
        _streamView.originalFrame = f;
        // Restore Metal view (currentSnapOffset is 0 when snap is off)
        [_streamView liftMetalVideoViewIfNeeded:keyboardLift];
        // Re-evaluate button visibility/layout (ratio button hides, the
        // OSC/ROT/GYRO toggles stay — they are not snap-specific)
        [self updateSnapRatioButton];
        return;
    }

    // Single source of truth for the offset — the same formula
    // liftMetalVideoViewIfNeeded uses as its base, so StreamView and the
    // Metal video view always shift by the exact same amount. (Passing the
    // offset into liftMetalVideoViewIfNeeded would double-apply it: its
    // parameter is the EXTRA lift on top of the snap base, e.g. keyboard.)
    CGFloat topBlackBar = [_streamView currentSnapOffset];

    // Move the entire StreamView up
    CGRect f = self.view.bounds;
    f.origin.y = -topBlackBar;
    _streamView.originalFrame = f; // so keyboard lift restores correctly
    f.origin.y = -topBlackBar - keyboardLift;
    _streamView.frame = f;

    // Metal view picks up the snap base internally; only the keyboard lift is extra
    [_streamView liftMetalVideoViewIfNeeded:keyboardLift];

    // Show/update ratio button
    [self updateSnapRatioButton];
}

// Fixed button width = widest candidate title + horizontal content insets.
// Keeps the bottom-right toggles from shifting when their title text changes
// (e.g. "OSC ON" <-> "OSC OFF"), while staying snug — no extra padding.
static CGFloat VoidFixedToggleWidth(UIButton *button, NSArray<NSString *> *titles) {
    CGFloat maxTextW = 0;
    NSDictionary *attrs = @{NSFontAttributeName: button.titleLabel.font};
    for (NSString *t in titles) {
        CGFloat w = [t sizeWithAttributes:attrs].width;
        if (w > maxTextW) maxTextW = w;
    }
    return ceil(maxTextW) + button.contentEdgeInsets.left + button.contentEdgeInsets.right;
}

static BOOL VoidGyroToggleEnabled(void) {
    id storedValue = [[NSUserDefaults standardUserDefaults] objectForKey:@"forceGyroEnabled"];
    return storedValue == nil ? YES : [storedValue boolValue];
}

static BOOL VoidStreamTouchBlockEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:StreamViewBlockStreamTouchDefaultsKey];
}

static BOOL VoidStreamOrientationLockEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kStreamOrientationLockEnabledKey];
}

- (BOOL)stream_orientationLockActive {
    return VoidStreamOrientationLockEnabled() && !self->_streamView.widgetToolOpened;
}

- (UIViewController *)stream_orientationRootViewController {
    UIViewController *root = self.view.window.rootViewController;
    if (!root) {
        root = self.navigationController.view.window.rootViewController;
    }
    if (!root) {
        root = self.presentingViewController;
    }
    return root ?: self;
}

- (void)stream_requestOrientationRefresh {
    UIViewController *root = [self stream_orientationRootViewController];
    if (@available(iOS 16.0, *)) {
        [root setNeedsUpdateOfSupportedInterfaceOrientations];
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
    } else {
        [UIViewController attemptRotationToDeviceOrientation];
    }
}

- (void)stream_publishOrientationLockAndRefresh {
    gStreamOrientationLocked = [self stream_orientationLockActive];
    if (gStreamOrientationLocked) {
        gStreamOrientationLockedMask = [self osc_lockedOrientationMask];
    }
    [self stream_requestOrientationRefresh];
}

- (void)stream_suspendOrientationLockAndRefresh {
    gStreamOrientationLocked = NO;
    [self stream_requestOrientationRefresh];
}

- (void)stream_updateOrientationLockButton {
    BOOL locked = VoidStreamOrientationLockEnabled();
    [_rotationLockToggleButton setTitle:(locked ? @"ROT LOCK" : @"ROT FREE") forState:UIControlStateNormal];
    _rotationLockToggleButton.accessibilityLabel = locked ? @"屏幕方向已锁定" : @"屏幕方向已解锁";
}

- (void)updateSnapRatioButton {
    if (!_snapRatioButton) {
        // Custom (not System) buttons: System buttons cross-fade their title
        // on setTitle:, which looks sluggish for these instant on/off toggles.
        _snapRatioButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _snapRatioButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        [_snapRatioButton setTitleColor:[[UIColor whiteColor] colorWithAlphaComponent:0.20] forState:UIControlStateNormal];
        [_snapRatioButton setTitleColor:[[UIColor whiteColor] colorWithAlphaComponent:0.10] forState:UIControlStateHighlighted];
        _snapRatioButton.contentEdgeInsets = UIEdgeInsetsMake(4, 8, 4, 8);
        [_snapRatioButton addTarget:self action:@selector(toggleSnapRatio) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:_snapRatioButton];
    }
    
    // OSC hide-mode button (AUTO / GAME / DESK). Visibility itself is driven by
    // the right-edge swipe and the letterbox detector; this only picks what
    // "hidden" means.
    if (!_oscModeButton) {
        _oscModeButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _oscModeButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        [_oscModeButton setTitleColor:[[UIColor whiteColor] colorWithAlphaComponent:0.20] forState:UIControlStateNormal];
        [_oscModeButton setTitleColor:[[UIColor whiteColor] colorWithAlphaComponent:0.10] forState:UIControlStateHighlighted];
        _oscModeButton.contentEdgeInsets = UIEdgeInsetsMake(4, 10, 4, 10);
        [_oscModeButton addTarget:self action:@selector(cycleOscHideMode) forControlEvents:UIControlEventTouchUpInside];
        // The finger on the button must not count toward the stream's multi-finger
        // detection (2-finger right click / scroll, 3-finger keyboard, ...).
        [StreamView setMultiTouchExemptView:_oscModeButton];
        [self.view addSubview:_oscModeButton];
    }

    // Hidden bottom-left GAME/DESK corner. Opt-in (settings, OSC group): it sits
    // above the OSC and catches touches near the left stick.
    if (!_modeSwitchButton) {
        _modeSwitchButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _modeSwitchButton.accessibilityLabel = @"切换手柄 / 键鼠模式";
        [_modeSwitchButton addTarget:self action:@selector(modeSwitch_tapped) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:_modeSwitchButton];
    }

    if (!_quickMenuButton) {
        _quickMenuButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _quickMenuButton.accessibilityLabel = @"快捷菜单";
        [_quickMenuButton addTarget:self action:@selector(quickMenu_toggle) forControlEvents:UIControlEventTouchUpInside];
        _quickMenuBackdrop = [[VoidBackdropCapsuleView alloc] initWithFrame:CGRectZero];
        // #B3B3B3 at 8% opacity: a faint marker; the hit area does the work.
        [_quickMenuBackdrop setFillColor:[UIColor colorWithRed:0xB3/255.0 green:0xB3/255.0 blue:0xB3/255.0 alpha:0.08]];
        _quickMenuBackdrop.backdropEnabled = NO;
        [self.view addSubview:_quickMenuBackdrop];
        [self.view addSubview:_quickMenuButton];
    }

    if (!_rotationLockToggleButton) {
        _rotationLockToggleButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _rotationLockToggleButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        [_rotationLockToggleButton setTitleColor:[[UIColor whiteColor] colorWithAlphaComponent:0.20] forState:UIControlStateNormal];
        [_rotationLockToggleButton setTitleColor:[[UIColor whiteColor] colorWithAlphaComponent:0.10] forState:UIControlStateHighlighted];
        _rotationLockToggleButton.contentEdgeInsets = UIEdgeInsetsMake(4, 8, 4, 8);
        [_rotationLockToggleButton addTarget:self action:@selector(toggleStreamOrientationLock) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:_rotationLockToggleButton];
    }

    // Persistent gyro on/off toggle — independent of any GYRO widget hold
    // gate. Stored in NSUserDefaults so the choice survives app restart.
    if (!_gyroToggleButton) {
        _gyroToggleButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _gyroToggleButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        [_gyroToggleButton setTitleColor:[[UIColor whiteColor] colorWithAlphaComponent:0.20] forState:UIControlStateNormal];
        [_gyroToggleButton setTitleColor:[[UIColor whiteColor] colorWithAlphaComponent:0.10] forState:UIControlStateHighlighted];
        _gyroToggleButton.contentEdgeInsets = UIEdgeInsetsMake(4, 8, 4, 8);
        [_gyroToggleButton addTarget:self action:@selector(toggleGyroOnOff) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:_gyroToggleButton];
    }

    if (!_toggleRowBackground) {
        _toggleRowBackground = [[VoidBackdropCapsuleView alloc] initWithFrame:CGRectZero];
        _toggleRowBackground.backdropEnabled = NO;   // plain tint: the blurred backdrop lagged behind the picture
        [self.view insertSubview:_toggleRowBackground belowSubview:_snapRatioButton];
    }

    // Update titles
    NSString *snapTitle = [self snap_effectiveRatioMode] == 0 ? @"16:9" : @"FULL";
    [_snapRatioButton setTitle:snapTitle forState:UIControlStateNormal];

    [_oscModeButton setTitle:[self osc_modeButtonTitle] forState:UIControlStateNormal];

    [self stream_updateOrientationLockButton];

    BOOL gyroForceOn = VoidGyroToggleEnabled();
    [_gyroToggleButton setTitle:(gyroForceOn ? @"GYRO ON" : @"GYRO OFF") forState:UIControlStateNormal];

    // The ratio button is snap-specific (it picks the snap target aspect),
    // so it hides when snap is off. The whole cluster is iPad-only, matching
    // the snap feature, and the toggles follow the OSC: when the OSC is hidden
    // (so the video can own the whole iPad-size screen) they go too.
    BOOL isPad = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad;
    // A full-display game owns the whole screen: no chrome at all (the two
    // corner hit areas stay, invisible as they already are).
    BOOL fullGame = [self osc_fullDisplayGame];
    BOOL chromeHidden = !isPad || _oscHidden || fullGame;
    _snapRatioButton.hidden = chromeHidden || !_settings.snapScreenToTop;
    _oscModeButton.hidden = chromeHidden;
    _rotationLockToggleButton.hidden = chromeHidden;
    _gyroToggleButton.hidden = chromeHidden;
    _toggleRowBackground.hidden = chromeHidden;
    // The two corner capsules stay put whatever the OSC does.
    _quickMenuButton.hidden = !isPad;
    _quickMenuBackdrop.hidden = !isPad || fullGame;
    _modeSwitchButton.hidden = !isPad || ![[NSUserDefaults standardUserDefaults] boolForKey:StreamModeSwitchCornerDefaultsKey];
    if (!isPad) [self quickMenu_dismissAnimated:NO];

    if (!isPad) {
        [self backdrop_updateRegions];
        return;
    }

    // Layout all buttons at bottom-right. Each gets a fixed width sized
    // to its widest possible title so toggling text never shifts neighbours.
    // Order, right -> left: quick menu (corner), osc mode, snap ratio (when
    // visible), gyro, rotation lock.
    CGFloat snapW = VoidFixedToggleWidth(_snapRatioButton, @[@"16:9", @"FULL"]);
    CGFloat oscW  = VoidFixedToggleWidth(_oscModeButton,  @[@"AUTO·GAME", @"AUTO·DESK", @"GAME", @"DESK"]);
    CGFloat rotationW = VoidFixedToggleWidth(_rotationLockToggleButton, @[@"ROT LOCK", @"ROT FREE"]);
    CGFloat gyroW = VoidFixedToggleWidth(_gyroToggleButton, @[@"GYRO ON", @"GYRO OFF"]);
    CGFloat btnH  = [self stream_bottomRowHeight];

    CGFloat baseY = [self stream_bottomRowCenterY] + btnH / 2.0f;
    CGFloat gap = 8;
    CGFloat rowPad = 4; // capsule overhang past the outermost toggles

    // The toggle row keeps its own anchor (where the menu's left edge used to
    // be) so menu size/inset tweaks don't drag it around.
    CGFloat rowRight = self.view.bounds.size.width - 15 - round(btnH * 1.5) - gap;

    // The capsule is only the visual; the button covers the whole corner
    // (halfway to the toggle row, a bit above the capsule, out to the right
    // and bottom screen edges) so it can be hit blind.
    CGFloat menuW = round(btnH * 1.5) - 2;
    CGFloat menuX = self.view.bounds.size.width - 13 - menuW;
    _quickMenuBackdrop.frame = CGRectMake(menuX, baseY - btnH, menuW, btnH);
    CGFloat hitX = round((rowRight + menuX) / 2.0);
    CGFloat hitY = baseY - btnH - gap;
    _quickMenuButton.frame = CGRectMake(hitX, hitY,
                                        self.view.bounds.size.width - hitX,
                                        self.view.bounds.size.height - hitY);
    [self quickMenu_layoutPanel];

    // Hidden bottom-left corner: same footprint as the quick-menu hit area
    // mirrored (an invisible capsule at x=13 plus half the 16pt gap), from the
    // left and bottom screen edges. Nothing is drawn; the time label sits over
    // it and passes touches through.
    CGFloat switchHitRight = 13 + menuW + 8;
    _modeSwitchButton.frame = CGRectMake(0, hitY, switchHitRight, self.view.bounds.size.height - hitY);
    [self layoutTimeBatteryCountdownDisplay];
    CGFloat rightEdge = rowRight - rowPad;

    CGFloat oscX = rightEdge - oscW;
    _oscModeButton.frame = CGRectMake(oscX, baseY - btnH, oscW, btnH);
    _oscModeButton.layer.cornerRadius = btnH / 2.0f;
    rightEdge = oscX - gap;

    if (!_snapRatioButton.hidden) {
        CGFloat snapX = rightEdge - snapW;
        _snapRatioButton.frame = CGRectMake(snapX, baseY - btnH, snapW, btnH);
        rightEdge = snapX - gap;
    }

    CGFloat gyroX = rightEdge - gyroW;
    _gyroToggleButton.frame = CGRectMake(gyroX, baseY - btnH, gyroW, btnH);

    CGFloat rotationX = gyroX - gap - rotationW;
    _rotationLockToggleButton.frame = CGRectMake(rotationX, baseY - btnH, rotationW, btnH);

    CGFloat rowLeft = rotationX - rowPad;
    _toggleRowBackground.frame = CGRectMake(rowLeft, baseY - btnH, rowRight - rowLeft, btnH);
    [self backdrop_updateRegions];
}

// Shared geometry of the bottom chrome row: the right-hand toggles and the
// left-hand time/battery/countdown labels are centred on the same line.
- (CGFloat)stream_bottomRowHeight {
    UIFont *font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    return ceil(font.lineHeight) + 8; // toggle content insets: 4 top + 4 bottom
}

- (CGFloat)stream_bottomRowCenterY {
    return self.view.bounds.size.height - 12 - [self stream_bottomRowHeight] / 2.0f;
}

#pragma mark - Capsule backdrop blur

enum { kBackdropSlotToggleRow = 0, kBackdropSlotQuickMenu = 1 };

// Where the decoded picture is drawn, in self.view coordinates. AVSB: the
// display layer itself. Metal: the Metal view (shifted by snap / keyboard
// lift) with the picture aspect-fitted inside it.
- (CGRect)backdrop_videoRectInView {
    VideoDecoderRenderer *renderer = self->_streamMan.videoRenderer;
    if (!renderer) return CGRectNull;
    if ([_settings.renderingBackend intValue] == RENDER_METAL) {
        UIView *metalView = self.metalViewController.view;
        if (!metalView.superview) return CGRectNull;
        CGRect base = [self.view convertRect:metalView.bounds fromView:metalView];
        CGFloat aspect = renderer.streamAspectRatio;
        if (aspect <= 0 || base.size.width <= 0 || base.size.height <= 0) return CGRectNull;
        CGSize fit = (base.size.width / base.size.height > aspect)
            ? CGSizeMake(base.size.height * aspect, base.size.height)
            : CGSizeMake(base.size.width, base.size.width / aspect);
        return CGRectMake(CGRectGetMidX(base) - fit.width / 2.0f, CGRectGetMidY(base) - fit.height / 2.0f,
                          fit.width, fit.height);
    }
    CALayer *layer = renderer.displayLayer;
    if (!layer.superlayer) return CGRectNull;
    return [self.view.layer convertRect:layer.bounds fromLayer:layer];
}

// Recomputed on every bottom-chrome layout and detector verdict. A slot is
// sampled only while its capsule is on screen over the picture; over black
// letterbox bars (a game) the blurred result would be black anyway, so
// sampling pauses and the capsule falls back to the plain tint.
- (void)backdrop_updateRegions {
    VideoDecoderRenderer *renderer = self->_streamMan.videoRenderer;
    StreamBackdropBlur *blur = renderer.backdropBlur;
    if (!blur) return;
    if (!blur.imageHandler) {
        __weak typeof(self) weakSelf = self;
        __weak StreamBackdropBlur *weakBlur = blur;
        blur.imageHandler = ^(NSUInteger slot, CGImageRef image) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || weakBlur != self->_streamMan.videoRenderer.backdropBlur) return;
            [[self backdrop_viewForSlot:slot] setBackdropImage:image];
        };
    }

    BOOL letterboxed = (self->_streamMan.videoRenderer.letterboxDetector.currentContentClass == StreamContentClassGame);
    BOOL onScreen = [UIApplication sharedApplication].applicationState != UIApplicationStateBackground;
    CGRect video = [self backdrop_videoRectInView];
    BOOL anyActive = NO;
    for (NSUInteger slot = kBackdropSlotToggleRow; slot <= kBackdropSlotQuickMenu; slot++) {
        VoidBackdropCapsuleView *view = [self backdrop_viewForSlot:slot];
        CGRect r = view.frame;
        BOOL active = onScreen && renderer.providesDecodedFrames && view && view.backdropEnabled && !view.hidden && !letterboxed
            && !CGRectIsNull(video) && !CGRectIsEmpty(r) && CGRectContainsRect(CGRectInset(video, -1, -1), r);
        if (active) {
            CGRect norm = CGRectMake((r.origin.x - video.origin.x) / video.size.width,
                                     (r.origin.y - video.origin.y) / video.size.height,
                                     r.size.width / video.size.width,
                                     r.size.height / video.size.height);
            [blur setSlot:slot normalizedRect:norm pointSize:r.size];
            anyActive = YES;
        } else {
            [blur setSlot:slot normalizedRect:CGRectNull pointSize:CGSizeZero];
            [view setBackdropImage:NULL];
        }
    }
    blur.enabled = anyActive;
}

- (VoidBackdropCapsuleView *)backdrop_viewForSlot:(NSUInteger)slot {
    switch (slot) {
        case kBackdropSlotToggleRow: return _toggleRowBackground;
        case kBackdropSlotQuickMenu: return _quickMenuBackdrop;
        default: return nil;
    }
}

#pragma mark - Quick menu (bottom-right corner)

static const CGFloat kQuickMenuItemDiameter = 52;
static const CGFloat kQuickMenuPadding = 8;
static const CGFloat kQuickMenuSpacing = 12;

- (UIButton *)quickMenu_itemWithImage:(UIImage *)image
                                label:(NSString *)label
                               action:(SEL)action {
    UIButton *item = [UIButton buttonWithType:UIButtonTypeCustom];
    [item setImage:image forState:UIControlStateNormal];
    // QuickMenuIcon draws a full disc: stretch it to the circular frame so
    // every item reads as a same-size disc.
    item.contentHorizontalAlignment = UIControlContentHorizontalAlignmentFill;
    item.contentVerticalAlignment = UIControlContentVerticalAlignmentFill;
    item.imageView.contentMode = UIViewContentModeScaleAspectFit;
    item.tintColor = [UIColor colorWithWhite:1 alpha:0.6];
    item.layer.cornerRadius = kQuickMenuItemDiameter / 2.0f;
    item.accessibilityLabel = label;
    [item addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return item;
}

- (void)quickMenu_buildPanelIfNeeded {
    if (!_quickMenuPanel) [self quickMenu_createPanel];
    // Still attached = reopened mid-fade: keep the items the user is looking at.
    if (!_quickMenuPanel.superview) [self quickMenu_populatePanel];
}

- (void)quickMenu_createPanel {
    // Full-screen catcher under the panel: a touch anywhere else just closes
    // the menu instead of leaking into the stream as a click.
    _quickMenuDismissCatcher = [[UIControl alloc] initWithFrame:CGRectZero];
    _quickMenuDismissCatcher.backgroundColor = [UIColor clearColor];
    [_quickMenuDismissCatcher addTarget:self action:@selector(quickMenu_catcherTouched) forControlEvents:UIControlEventTouchDown];

    _quickMenuPanel = [[UIView alloc] initWithFrame:CGRectZero];
    _quickMenuPanel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.8];
    _quickMenuPanel.layer.cornerRadius = 16;
    _quickMenuPanel.clipsToBounds = YES;
    // Anchored at its bottom-right corner: layout pins that corner above the
    // menu button, and the open/close scale grows out of it.
    _quickMenuPanel.layer.anchorPoint = CGPointMake(1, 1);
}

// Items come from the command manager's pinned commands, rebuilt on every
// open. Left -> right: the command-manager entry, then the pinned commands in
// reverse list order, so the first pinned one sits nearest the corner button.
- (void)quickMenu_populatePanel {
    for (UIView *v in [_quickMenuPanel.subviews copy]) [v removeFromSuperview];
    _quickMenuCommands = [[[CommandManager.shared pinnedCommands] reverseObjectEnumerator] allObjects];

    NSMutableArray<UIButton *> *items = [NSMutableArray array];
    UIImage *more = [QuickMenuIcon imageWithSymbolName:@"ellipsis.circle.fill" alias:@"" diameter:kQuickMenuItemDiameter];
    [items addObject:[self quickMenu_itemWithImage:more label:@"命令管理器" action:@selector(quickMenu_openCommandManager)]];
    [_quickMenuCommands enumerateObjectsUsingBlock:^(RemoteCommand *command, NSUInteger idx, BOOL *stop) {
        BOOL audio = [command.cmdString.uppercaseString isEqualToString:CommandManager.audioOutputCommand];
        UIImage *image = audio
            ? [QuickMenuIcon imageWithSymbolName:[self audio_outputSymbol] alias:command.alias diameter:kQuickMenuItemDiameter]
            : [QuickMenuIcon imageFor:command diameter:kQuickMenuItemDiameter];
        UIButton *item = [self quickMenu_itemWithImage:image
                                                 label:audio ? [NSString stringWithFormat:@"%@: %@", command.alias, [self audioOutputStatus]] : command.alias
                                                action:@selector(quickMenu_sendPinnedCommand:)];
        item.tag = (NSInteger)idx;
        [items addObject:item];
    }];
    CGFloat x = kQuickMenuPadding;
    for (UIButton *item in items) {
        item.frame = CGRectMake(x, kQuickMenuPadding, kQuickMenuItemDiameter, kQuickMenuItemDiameter);
        [_quickMenuPanel addSubview:item];
        x += kQuickMenuItemDiameter + kQuickMenuSpacing;
    }
    CGFloat w = x - kQuickMenuSpacing + kQuickMenuPadding;
    _quickMenuPanel.bounds = CGRectMake(0, 0, w, kQuickMenuItemDiameter + 2 * kQuickMenuPadding);
}

- (BOOL)quickMenu_isOpen {
    return _quickMenuOpen;
}

// Other chrome (countdown hit area, re-added widgets, ...) gets raised on its
// own refreshes; while the menu is attached it must stay above all of it so
// an outside touch lands on the catcher. Order: catcher, capsule, panel.
// (The capsule is the backdrop view plus the blank button on top of it.)
- (void)quickMenu_raiseToFront {
    if (!_quickMenuPanel.superview) return;
    [self.view bringSubviewToFront:_quickMenuDismissCatcher];
    [self.view bringSubviewToFront:_quickMenuBackdrop];
    [self.view bringSubviewToFront:_quickMenuButton];
    [self.view bringSubviewToFront:_quickMenuPanel];
}

// Panel sits 15pt above the menu button, 8pt from the screen's right edge. With
// the layer anchored at (1, 1), center is the panel's bottom-right corner.
- (void)quickMenu_layoutPanel {
    if (!_quickMenuPanel.superview) return;
    _quickMenuDismissCatcher.frame = self.view.bounds;
    CGRect anchor = _quickMenuBackdrop.frame; // the visible capsule, not the hit area
    _quickMenuPanel.center = CGPointMake(self.view.bounds.size.width - 8, CGRectGetMinY(anchor) - 15);
    [self quickMenu_raiseToFront];
}

- (void)quickMenu_toggle {
    if ([self quickMenu_isOpen]) {
        [self quickMenu_dismissAnimated:YES];
        return;
    }
    if (self->_streamView.widgetToolOpened) return;
    [self quickMenu_buildPanelIfNeeded];
    _quickMenuOpen = YES;
    _quickMenuToken++; // a close fade still running must not detach us
    BOOL wasAttached = (_quickMenuPanel.superview != nil);
    [self.view addSubview:_quickMenuDismissCatcher];
    [self.view addSubview:_quickMenuPanel];
    [self quickMenu_layoutPanel]; // also orders catcher < capsule < panel

    if (!wasAttached) {
        _quickMenuPanel.alpha = 0;
        _quickMenuPanel.transform = CGAffineTransformMakeScale(0.85, 0.85);
    }
    // Reopening mid-fade continues from where the fade is.
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
        self->_quickMenuPanel.alpha = 1;
        self->_quickMenuPanel.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)quickMenu_detach {
    [_quickMenuDismissCatcher removeFromSuperview];
    [_quickMenuPanel removeFromSuperview];
    _quickMenuPanel.alpha = 1;
    _quickMenuPanel.transform = CGAffineTransformIdentity;
}

- (void)quickMenu_dismissAnimated:(BOOL)animated {
    if (!_quickMenuPanel.superview) return;
    BOOL wasOpen = _quickMenuOpen;
    _quickMenuOpen = NO;
    NSUInteger token = ++_quickMenuToken;
    if (!animated) {
        [_quickMenuPanel.layer removeAllAnimations];
        [self quickMenu_detach];
        return;
    }
    if (!wasOpen) return; // already fading out
    // The catcher stays attached for the whole fade so touches meanwhile
    // still don't leak into the stream; the capsule above it can reopen.
    [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState animations:^{
        self->_quickMenuPanel.alpha = 0;
        self->_quickMenuPanel.transform = CGAffineTransformMakeScale(0.85, 0.85);
    } completion:^(BOOL finished) {
        if (token != self->_quickMenuToken) return; // reopened or force-closed since
        [self quickMenu_detach];
    }];
}

- (void)quickMenu_catcherTouched {
    [self quickMenu_dismissAnimated:YES];
}

- (void)quickMenu_sendPinnedCommand:(UIButton *)sender {
    if (sender.tag < 0 || (NSUInteger)sender.tag >= _quickMenuCommands.count) return;
    RemoteCommand *command = _quickMenuCommands[(NSUInteger)sender.tag];
    [self quickMenu_dismissAnimated:YES];
    if ([command.cmdString.uppercaseString isEqualToString:CommandManager.softKeyboardCommand]) {
        [self toggleSoftKeyboard];
        return;
    }
    if ([command.cmdString.uppercaseString isEqualToString:CommandManager.audioOutputCommand]) {
        [self cycleAudioOutput];
        return;
    }
    NSArray<NSString *> *keys = [CommandManager.shared extractKeyStringsFromComboCommandFrom:command.cmdString];
    if (keys.count > 0) [CommandManager.shared sendKeyComboCommandWithKeyboardCmdStrings:keys];
}

- (void)quickMenu_openCommandManager {
    [self quickMenu_dismissAnimated:NO];
    [self presentToolboxViewController];
}

#pragma mark - OSC temporary suspension

// StreamView's one suspension flag; the agent's parking is its only driver
// now (the mode button's press-and-hold is gone: DESK mode made it moot).
- (void)osc_syncTemporarySuspension {
    [self->_streamView setOscTemporarilySuspended:_oscAgentSuspended];
}

// Toggles the persistent forceGyroEnabled flag. An unset value behaves like
// legacy ON; once the user taps, OFF suppresses passive gyro while still
// allowing explicit GYRO / OSCR2-GYRO widgets to enable it.
// ControllerSupport observes VoidGyroSettingsDidChangeNotification so the
// live stream picks up the change without reconnect.
- (void)toggleGyroOnOff {
    BOOL current = VoidGyroToggleEnabled();
    BOOL newValue = !current;
    [[NSUserDefaults standardUserDefaults] setBool:newValue forKey:@"forceGyroEnabled"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [_gyroToggleButton setTitle:(newValue ? @"GYRO ON" : @"GYRO OFF") forState:UIControlStateNormal];
    [[NSNotificationCenter defaultCenter] postNotificationName:VoidGyroSettingsDidChangeNotification object:nil];
}

- (void)toggleStreamOrientationLock {
    BOOL newValue = !VoidStreamOrientationLockEnabled();
    [[NSUserDefaults standardUserDefaults] setBool:newValue forKey:kStreamOrientationLockEnabledKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self stream_updateOrientationLockButton];
    [self stream_publishOrientationLockAndRefresh];
}

- (void)createTimeBatteryDisplay {
    // Create time label
    if (!_timeLabel) {
        _timeLabel = [[UILabel alloc] init];
        _timeLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _timeLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.20];
        _timeLabel.userInteractionEnabled = NO;
        [self.view addSubview:_timeLabel];
    }
    
    // Create battery label
    if (!_batteryLabel) {
        _batteryLabel = [[UILabel alloc] init];
        _batteryLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _batteryLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.20];
        _batteryLabel.userInteractionEnabled = NO;
        [self.view addSubview:_batteryLabel];
    }

    [self createStreamCountdownDisplayIfNeeded];
    
    [self updateTimeBatteryDisplay];
}

- (void)updateTimeBatteryDisplay {
    // Update time
    NSDateFormatter *timeFormatter = [[NSDateFormatter alloc] init];
    timeFormatter.dateFormat = @"HH:mm";
    _timeLabel.text = [timeFormatter stringFromDate:[NSDate date]];
    [_timeLabel sizeToFit];
    
    // Update battery
    UIDevice *device = [UIDevice currentDevice];
    device.batteryMonitoringEnabled = YES;
    float batteryLevel = device.batteryLevel;
    int batteryPercent = (int)(batteryLevel * 100);
    _batteryLabel.text = [NSString stringWithFormat:@"%d%%", batteryPercent];
    [_batteryLabel sizeToFit];
    
    [self layoutTimeBatteryCountdownDisplay];
}

- (void)restartTimeBatteryUpdateTimer {
    [_timeBatteryUpdateTimer invalidate];
    _timeBatteryUpdateTimer = nil;

    _timeBatteryUpdateTimer = [NSTimer timerWithTimeInterval:60.0f
                                                      target:self
                                                    selector:@selector(updateTimeBatteryDisplay)
                                                    userInfo:nil
                                                     repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_timeBatteryUpdateTimer forMode:NSRunLoopCommonModes];
}

- (NSTimeInterval)normalizedStreamCountdownDuration:(NSTimeInterval)duration {
    if (!isfinite(duration) || duration <= 0) {
        duration = kStreamCountdownDefaultDurationSeconds;
    }
    return MIN(MAX(duration, kStreamCountdownMinimumDurationSeconds), kStreamCountdownMaximumDurationSeconds);
}

- (NSTimeInterval)storedStreamCountdownDuration {
    id storedDuration = [[NSUserDefaults standardUserDefaults] objectForKey:kStreamCountdownDurationSecondsKey];
    if (![storedDuration respondsToSelector:@selector(doubleValue)]) {
        return kStreamCountdownDefaultDurationSeconds;
    }
    return [self normalizedStreamCountdownDuration:[storedDuration doubleValue]];
}

- (NSString *)formattedStreamCountdownSeconds:(NSTimeInterval)seconds {
    NSInteger totalSeconds = (NSInteger)ceil(MAX(0, seconds));
    NSInteger hours = totalSeconds / 3600;
    NSInteger minutes = (totalSeconds % 3600) / 60;
    NSInteger remainingSeconds = totalSeconds % 60;

    if (hours > 0) {
        return [NSString stringWithFormat:@"%ld:%02ld:%02ld", (long)hours, (long)minutes, (long)remainingSeconds];
    }
    return [NSString stringWithFormat:@"%ld:%02ld", (long)minutes, (long)remainingSeconds];
}

#if !TARGET_OS_TV
- (NSInteger)streamCountdownPickerMinutesForDuration:(NSTimeInterval)duration {
    NSInteger totalSeconds = (NSInteger)llround([self normalizedStreamCountdownDuration:duration]);
    return MIN(totalSeconds / 60, kStreamCountdownMaximumPickerMinutes);
}

- (NSInteger)streamCountdownPickerSecondRowForDuration:(NSTimeInterval)duration {
    NSInteger totalSeconds = (NSInteger)llround([self normalizedStreamCountdownDuration:duration]);
    NSInteger seconds = totalSeconds % 60;
    NSInteger row = (NSInteger)llround((double)seconds / (double)kStreamCountdownPickerSecondStep);
    return MIN(MAX(row, 0), kStreamCountdownPickerSecondRows - 1);
}

- (NSTimeInterval)selectedStreamCountdownPickerDuration {
    if (!_streamCountdownDurationPicker) {
        return _streamCountdownDurationSeconds;
    }

    NSInteger minutes = [_streamCountdownDurationPicker selectedRowInComponent:0];
    NSInteger seconds = [_streamCountdownDurationPicker selectedRowInComponent:1] * kStreamCountdownPickerSecondStep;
    return [self normalizedStreamCountdownDuration:(minutes * 60) + seconds];
}
#endif

- (UIColor *)streamCountdownBaseTintColor {
    return [[UIColor whiteColor] colorWithAlphaComponent:0.20];
}

- (CGSize)streamCountdownLabelSizeForText:(NSString *)text insets:(UIEdgeInsets)insets {
    UIFont *font = _countdownLabel.font ?: [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    CGSize textSize = [text sizeWithAttributes:@{NSFontAttributeName: font}];
    return CGSizeMake(ceil(textSize.width) + insets.left + insets.right,
                      ceil(textSize.height) + insets.top + insets.bottom);
}

- (void)createStreamCountdownDisplayIfNeeded {
    if (!_countdownHitAreaView) {
        _countdownHitAreaView = [[UIView alloc] initWithFrame:CGRectZero];
        _countdownHitAreaView.backgroundColor = [UIColor clearColor];
        _countdownHitAreaView.userInteractionEnabled = YES;
        _countdownHitAreaView.accessibilityTraits = UIAccessibilityTraitButton;
        _countdownHitAreaView.accessibilityLabel = @"Timer";

        UITapGestureRecognizer *singleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(streamCountdownTapped:)];
        UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(streamCountdownDoubleTapped:)];
        UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(streamCountdownLongPressed:)];
        doubleTap.numberOfTapsRequired = 2;
        longPress.minimumPressDuration = 0.55;
        [singleTap requireGestureRecognizerToFail:doubleTap];

        [_countdownHitAreaView addGestureRecognizer:singleTap];
        [_countdownHitAreaView addGestureRecognizer:doubleTap];
        [_countdownHitAreaView addGestureRecognizer:longPress];
        [self.view addSubview:_countdownHitAreaView];
    }

    if (!_countdownLabel) {
        _countdownLabel = [[PaddedLabel alloc] initWithFrame:CGRectZero];
        _countdownLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        _countdownLabel.textAlignment = NSTextAlignmentCenter;
        _countdownLabel.userInteractionEnabled = NO;
        _countdownLabel.clipsToBounds = YES;
        [_countdownHitAreaView addSubview:_countdownLabel];
    }

    if (_streamCountdownDurationSeconds <= 0) {
        [self restoreStreamCountdownStateFromDefaults];
    } else {
        [self updateStreamCountdownDisplay];
    }
}

- (void)restoreStreamCountdownStateFromDefaults {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    _streamCountdownDurationSeconds = [self storedStreamCountdownDuration];
    _streamCountdownRemainingSeconds = _streamCountdownDurationSeconds;
    _streamCountdownEndDate = nil;
    _streamCountdownFinishFeedbackShown = NO;

    StreamCountdownState savedState = (StreamCountdownState)[defaults integerForKey:kStreamCountdownStateKey];
    if (savedState == StreamCountdownStateRunning) {
        NSDate *savedEndDate = [defaults objectForKey:kStreamCountdownEndDateKey];
        if ([savedEndDate isKindOfClass:[NSDate class]]) {
            NSTimeInterval remaining = [savedEndDate timeIntervalSinceNow];
            if (remaining > 0) {
                _streamCountdownState = StreamCountdownStateRunning;
                _streamCountdownEndDate = savedEndDate;
                _streamCountdownRemainingSeconds = remaining;
            } else {
                _streamCountdownState = StreamCountdownStateIdle;
                _streamCountdownRemainingSeconds = _streamCountdownDurationSeconds;
            }
        } else {
            _streamCountdownState = StreamCountdownStateIdle;
        }
    } else if (savedState == StreamCountdownStatePaused) {
        NSTimeInterval remaining = [defaults doubleForKey:kStreamCountdownRemainingSecondsKey];
        if (remaining > 0) {
            _streamCountdownState = StreamCountdownStatePaused;
            _streamCountdownRemainingSeconds = MIN(remaining, _streamCountdownDurationSeconds);
        } else {
            _streamCountdownState = StreamCountdownStateIdle;
            _streamCountdownRemainingSeconds = _streamCountdownDurationSeconds;
        }
    } else if (savedState == StreamCountdownStateFinished) {
        _streamCountdownState = StreamCountdownStateIdle;
        _streamCountdownRemainingSeconds = _streamCountdownDurationSeconds;
    } else {
        _streamCountdownState = StreamCountdownStateIdle;
        _streamCountdownRemainingSeconds = _streamCountdownDurationSeconds;
    }

    [self persistStreamCountdownState];
    [self updateStreamCountdownTimer];
    [self updateStreamCountdownDisplay];
}

- (void)persistStreamCountdownState {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setDouble:_streamCountdownDurationSeconds forKey:kStreamCountdownDurationSecondsKey];
    [defaults setInteger:_streamCountdownState forKey:kStreamCountdownStateKey];

    if (_streamCountdownState == StreamCountdownStateRunning && _streamCountdownEndDate) {
        [defaults setObject:_streamCountdownEndDate forKey:kStreamCountdownEndDateKey];
    } else {
        [defaults removeObjectForKey:kStreamCountdownEndDateKey];
    }

    if (_streamCountdownState == StreamCountdownStatePaused) {
        [defaults setDouble:_streamCountdownRemainingSeconds forKey:kStreamCountdownRemainingSecondsKey];
    } else {
        [defaults removeObjectForKey:kStreamCountdownRemainingSecondsKey];
    }
    [defaults synchronize];
}

- (void)updateStreamCountdownTimer {
    [_streamCountdownUpdateTimer invalidate];
    _streamCountdownUpdateTimer = nil;

    if (_streamCountdownState != StreamCountdownStateRunning && _streamSessionActiveSince <= 0) {
        return;
    }

    _streamCountdownUpdateTimer = [NSTimer timerWithTimeInterval:0.25
                                                          target:self
                                                        selector:@selector(streamCountdownUpdateTimerFired:)
                                                        userInfo:nil
                                                         repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_streamCountdownUpdateTimer forMode:NSRunLoopCommonModes];
}

- (void)streamCountdownUpdateTimerFired:(NSTimer *)timer {
    if (_streamSessionActiveSince > 0) {
        // Snapshot about once a second so a crash or kill loses at most ~1s.
        if (!_streamSessionLastPersistDate || -[_streamSessionLastPersistDate timeIntervalSinceNow] >= 1.0) {
            [self persistStreamSession];
        }
        if (_streamCountdownState == StreamCountdownStateIdle) {
            [self updateStreamCountdownDisplay];
        }
    }
    [self refreshStreamCountdownFromClockWithFeedback:YES];
}

#pragma mark - Session stopwatch

// Streamed seconds in the saved session, or 0 if it has expired.
- (NSTimeInterval)storedStreamSessionSeconds {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDate *lastActive = [defaults objectForKey:kStreamSessionLastActiveDateKey];
    if (![lastActive isKindOfClass:[NSDate class]]) {
        return 0;
    }
    NSTimeInterval gap = -[lastActive timeIntervalSinceNow];
    // A negative gap means the clock was set back: start fresh.
    if (gap < 0 || gap >= kStreamSessionResetGapSeconds) {
        return 0;
    }
    return MAX(0, [defaults doubleForKey:kStreamSessionElapsedSecondsKey]);
}

- (NSTimeInterval)streamSessionElapsedSeconds {
    if (_streamSessionActiveSince > 0) {
        return _streamSessionBankedSeconds + MAX(0, CACurrentMediaTime() - _streamSessionActiveSince);
    }
    return [self storedStreamSessionSeconds];
}

- (void)persistStreamSession {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDate *now = [NSDate date];
    [defaults setDouble:[self streamSessionElapsedSeconds] forKey:kStreamSessionElapsedSecondsKey];
    [defaults setObject:now forKey:kStreamSessionLastActiveDateKey];
    _streamSessionLastPersistDate = now;
}

// Streaming = live connection on this page, and the stream is on screen
// (foreground, or PiP / AirPlay).
- (BOOL)streamSessionShouldBeActive {
    if (!_streamSessionConnectionLive || _hasLeftStreamPage || !_streamMan) {
        return NO;
    }
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateBackground) {
        return YES;
    }
    BOOL pipActive = self.pipController && self.pipController.isPictureInPictureActive;
    return pipActive || [self isAirPlaying];
}

// Called when streaming starts or resumes (connection up, back to foreground).
- (void)beginStreamSessionActivity {
    if (_streamSessionActiveSince > 0 || ![self streamSessionShouldBeActive]) {
        return;
    }
    _streamSessionBankedSeconds = [self storedStreamSessionSeconds];
    _streamSessionActiveSince = CACurrentMediaTime();
    [self persistStreamSession];
    [self updateStreamCountdownTimer];
    [self updateStreamCountdownDisplay];
}

// Called when the user leaves: back to the host list, app backgrounded,
// connection lost. The leave time starts the reset gap.
- (void)endStreamSessionActivity {
    if (_streamSessionActiveSince <= 0) {
        return;
    }
    [self persistStreamSession];
    _streamSessionBankedSeconds = [self streamSessionElapsedSeconds];
    _streamSessionActiveSince = 0;
    [self updateStreamCountdownTimer];
    [self updateStreamCountdownDisplay];
}

- (void)resetStreamSession {
    _streamSessionBankedSeconds = 0;
    if (_streamSessionActiveSince > 0) {
        _streamSessionActiveSince = CACurrentMediaTime();
        [self persistStreamSession];
    } else {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults removeObjectForKey:kStreamSessionElapsedSecondsKey];
        [defaults removeObjectForKey:kStreamSessionLastActiveDateKey];
    }
    [self updateStreamCountdownDisplay];
}

- (void)refreshStreamCountdownFromClockWithFeedback:(BOOL)feedback {
    if (_streamCountdownState != StreamCountdownStateRunning) {
        return;
    }

    NSTimeInterval remaining = [_streamCountdownEndDate timeIntervalSinceNow];
    if (remaining <= 0) {
        [self finishStreamCountdownWithFeedback:feedback];
        return;
    }

    _streamCountdownRemainingSeconds = remaining;
    [self updateStreamCountdownDisplay];
}

- (void)startStreamCountdownWithDuration:(NSTimeInterval)duration {
    [self removeStreamCountdownEdgeGlowFeedback];
    _streamCountdownDurationSeconds = [self normalizedStreamCountdownDuration:duration];
    _streamCountdownRemainingSeconds = _streamCountdownDurationSeconds;
    _streamCountdownEndDate = [NSDate dateWithTimeIntervalSinceNow:_streamCountdownDurationSeconds];
    _streamCountdownState = StreamCountdownStateRunning;
    _streamCountdownFinishFeedbackShown = NO;

    [self persistStreamCountdownState];
    [self updateStreamCountdownTimer];
    [self updateStreamCountdownDisplay];
}

- (void)pauseStreamCountdown {
    if (_streamCountdownState != StreamCountdownStateRunning) {
        return;
    }

    _streamCountdownRemainingSeconds = MAX(0, [_streamCountdownEndDate timeIntervalSinceNow]);
    if (_streamCountdownRemainingSeconds <= 0) {
        [self finishStreamCountdownWithFeedback:YES];
        return;
    }

    _streamCountdownState = StreamCountdownStatePaused;
    _streamCountdownEndDate = nil;

    [self persistStreamCountdownState];
    [self updateStreamCountdownTimer];
    [self updateStreamCountdownDisplay];
}

- (void)resumeStreamCountdown {
    if (_streamCountdownState != StreamCountdownStatePaused) {
        return;
    }

    if (_streamCountdownRemainingSeconds <= 0) {
        [self finishStreamCountdownWithFeedback:YES];
        return;
    }

    _streamCountdownEndDate = [NSDate dateWithTimeIntervalSinceNow:_streamCountdownRemainingSeconds];
    _streamCountdownState = StreamCountdownStateRunning;

    [self persistStreamCountdownState];
    [self updateStreamCountdownTimer];
    [self updateStreamCountdownDisplay];
}

- (void)resetStreamCountdownToIdle {
    _streamCountdownState = StreamCountdownStateIdle;
    _streamCountdownRemainingSeconds = _streamCountdownDurationSeconds;
    _streamCountdownEndDate = nil;
    _streamCountdownFinishFeedbackShown = NO;
    [self removeStreamCountdownEdgeGlowFeedback];

    [self persistStreamCountdownState];
    [self updateStreamCountdownTimer];
    [self updateStreamCountdownDisplay];
}

- (void)resetFinishedStreamCountdownToIdleIfNeeded {
    if (_streamCountdownState == StreamCountdownStateFinished) {
        [self resetStreamCountdownToIdle];
        return;
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ((StreamCountdownState)[defaults integerForKey:kStreamCountdownStateKey] == StreamCountdownStateFinished) {
        [defaults setInteger:StreamCountdownStateIdle forKey:kStreamCountdownStateKey];
        [defaults removeObjectForKey:kStreamCountdownEndDateKey];
        [defaults removeObjectForKey:kStreamCountdownRemainingSecondsKey];
        [defaults synchronize];
    }
}

- (void)finishStreamCountdownWithFeedback:(BOOL)feedback {
    _streamCountdownState = StreamCountdownStateFinished;
    _streamCountdownRemainingSeconds = 0;
    _streamCountdownEndDate = nil;

    [self persistStreamCountdownState];
    [self updateStreamCountdownTimer];
    [self updateStreamCountdownDisplay];

    if (feedback) {
        [self playStreamCountdownFinishedFeedback];
    }
}

- (void)applyStreamCountdownDuration:(NSTimeInterval)duration {
    _streamCountdownDurationSeconds = [self normalizedStreamCountdownDuration:duration];
    [self startStreamCountdownWithDuration:_streamCountdownDurationSeconds];
}

- (void)updateStreamCountdownDisplay {
    if (!_countdownLabel) {
        return;
    }

    UIColor *baseTint = [self streamCountdownBaseTintColor];
    UIColor *foregroundColor = baseTint;
    UIColor *backgroundColor = [UIColor clearColor];
    UIEdgeInsets textInsets = UIEdgeInsetsMake(3, 6, 3, 6);
    // Idle: the countdown is not in use, so show how long this session has streamed.
    NSString *displayText = [self formattedStreamCountdownSeconds:floor([self streamSessionElapsedSeconds])];

    if (_streamCountdownState == StreamCountdownStateRunning) {
        displayText = [self formattedStreamCountdownSeconds:_streamCountdownRemainingSeconds];
        foregroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
        backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22];
    } else if (_streamCountdownState == StreamCountdownStatePaused) {
        displayText = [self formattedStreamCountdownSeconds:_streamCountdownRemainingSeconds];
        foregroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
        backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.13];
    } else if (_streamCountdownState == StreamCountdownStateFinished) {
        displayText = @"DONE";
        foregroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.82];
        backgroundColor = [UIColor colorWithRed:1.0 green:0.82 blue:0.16 alpha:0.92];
    }

    _countdownLabel.textInsets = textInsets;
    _countdownLabel.text = displayText;
    _countdownLabel.textColor = foregroundColor;
    _countdownLabel.backgroundColor = backgroundColor;
    CGSize displaySize = [self streamCountdownLabelSizeForText:displayText insets:textInsets];
    CGSize durationSize = [self streamCountdownLabelSizeForText:[self formattedStreamCountdownSeconds:_streamCountdownDurationSeconds] insets:textInsets];
    CGSize doneSize = [self streamCountdownLabelSizeForText:@"DONE" insets:textInsets];
    _countdownLabel.frame = CGRectMake(_countdownLabel.frame.origin.x,
                                       _countdownLabel.frame.origin.y,
                                       MAX(MAX(displaySize.width, durationSize.width), doneSize.width),
                                       MAX(MAX(displaySize.height, durationSize.height), doneSize.height));
    _countdownLabel.layer.cornerRadius = (_streamCountdownState == StreamCountdownStateIdle) ? 0 : (_countdownLabel.bounds.size.height / 2.0f);
    if (_streamCountdownState != StreamCountdownStateFinished) {
        [_countdownLabel.layer removeAllAnimations];
        _countdownLabel.transform = CGAffineTransformIdentity;
    }

    [self layoutTimeBatteryCountdownDisplay];
}

- (void)layoutTimeBatteryCountdownDisplay {
    if (!_timeLabel || !_batteryLabel) {
        return;
    }
    // Bottom-left info follows the OSC visibility, like the bottom-right buttons.
    BOOL hidden = _oscHidden || [self osc_fullDisplayGame];
    _timeLabel.hidden = hidden;
    _batteryLabel.hidden = hidden;
    _countdownHitAreaView.hidden = hidden;

    // Layout labels at bottom-left.
    CGFloat spacing = 16.0f;
    
    CGFloat timeX = [self stream_bottomLeftLabelsX];
    CGFloat batteryX = timeX + _timeLabel.frame.size.width + spacing;
    CGFloat y = round([self stream_bottomRowCenterY] - _timeLabel.frame.size.height / 2.0f);
    
    _timeLabel.frame = CGRectMake(timeX, y, _timeLabel.frame.size.width, _timeLabel.frame.size.height);
    _batteryLabel.frame = CGRectMake(batteryX, y, _batteryLabel.frame.size.width, _batteryLabel.frame.size.height);

    if (_countdownHitAreaView && _countdownLabel) {
        CGFloat countdownX = CGRectGetMaxX(_batteryLabel.frame) + spacing;
        CGFloat labelWidth = _countdownLabel.frame.size.width;
        CGFloat labelHeight = _countdownLabel.frame.size.height;
        CGFloat hitWidth = MAX(48.0f, labelWidth);
        CGFloat hitHeight = MAX(32.0f, labelHeight);
        CGFloat centerY = CGRectGetMidY(_timeLabel.frame);
        CGFloat hitX = countdownX - ((hitWidth - labelWidth) / 2.0f);
        CGFloat hitY = centerY - (hitHeight / 2.0f);

        _countdownHitAreaView.frame = CGRectMake(hitX, hitY, hitWidth, hitHeight);
        _countdownLabel.frame = CGRectMake((hitWidth - labelWidth) / 2.0f,
                                           (hitHeight - labelHeight) / 2.0f,
                                           labelWidth,
                                           labelHeight);
    }

    [self.view bringSubviewToFront:_timeLabel];
    [self.view bringSubviewToFront:_batteryLabel];
    if (_countdownHitAreaView) {
        [self.view bringSubviewToFront:_countdownHitAreaView];
    }
    [self quickMenu_raiseToFront];
}

// Where the bottom-left labels start (the mode-switch corner under them is invisible).
- (CGFloat)stream_bottomLeftLabelsX {
    return 24.0f;
}

// Hidden bottom-left corner: one tap flips between the two manual modes. GAME shows
// the OSC (gamepad play), DESK puts it away so touch drives the mouse. Both
// count as manual choices; a taskbar-confirmed desktop clears them.
- (void)modeSwitch_tapped {
    if (self->_streamView.widgetToolOpened) return;
    BOOL toDesk = ([self osc_effectiveHideMode] == OscHideModeGame);
    // Parked over a visible GAME OSC: the tap just brings it back. Parked
    // over DESK (or a hidden OSC): un-park and switch to GAME as usual.
    if ([self agent_endSuspensionForUserAction] && toDesk && !_oscHidden) return;
    [self modeSwitch_toDesk:toDesk source:@"corner"];
    // The corner is a deliberate device switch: tell a game that styles its
    // UI after the last input device (GameProfile).
    [self profile_sendNudge:(toDesk ? _gameProfile.deskNudge : _gameProfile.gameNudge)];
}

- (void)modeSwitch_toDesk:(BOOL)toDesk source:(NSString *)source {
    _nudgeGeneration++;                      // a nudge still queued for the previous switch must not land after this one
    _oscModeOverride = toDesk ? OscHideModeDesk : OscHideModeGame;
    _oscHidden = toDesk;
    _oscManualVisibility = YES;
    Log(LOG_I, @"OSC mode switch [%@] -> %@", source, toDesk ? @"DESK" : @"GAME");
    [self osc_applyPresentation];
}

#pragma mark - Per-game profile (GameProfile)

- (void)profile_noteHostProcess:(NSString *)process {
    NSString *key = process.length > 0 ? process.lowercaseString : nil;
    if ((key == _hostProcess) || [key isEqualToString:_hostProcess]) return;
    _hostProcess = key;
    _gameProfile = [GameProfile profileForProcess:key];
    self->_streamView.forceStreamTouchBlock = _gameProfile.forceTouchBlock;
    self->_streamView.pencilDoubleTapDisabled = _gameProfile.pencilDoubleTapDisabled;
    if (_gameProfile) Log(LOG_I, @"[Profile] %@ on top: %@", key, _gameProfile.name);
}

// Pencil landed on the stream (never on the OSC): a profiled game in GAME
// mode goes to DESK, the pencil tap itself being the mouse input the game
// switches on. Back to GAME is the edge swipe or the bottom-left corner.
- (void)pencil_contactBegan {
    if (!_gameProfile.pencilSwitchesToDesk || self->_streamView.widgetToolOpened) return;
    if ([self osc_effectiveHideMode] != OscHideModeGame) return;
    [self modeSwitch_toDesk:YES source:@"pencil"];
}

// A press/release pair, `delay` seconds from now. The press is skipped when
// the nudge generation moved on (another switch, or the stream stopped); a
// press that went out always gets its release.
- (void)profile_tap:(void (^)(BOOL down))send after:(NSTimeInterval)delay {
    NSUInteger generation = _nudgeGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation != self->_nudgeGeneration || !self->_hasConnectionStarted) return;
        send(YES);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            send(NO);
        });
    });
}

- (void)profile_sendNudge:(GameNudgeKind)nudge {
    switch (nudge) {
        case GameNudgeNone:
            return;
        case GameNudgeKeyboardKey: {
            // Twice: right after a load the game can miss the first one.
            short key = (short)(0x8000 | _gameProfile.nudgeKeyCode);
            for (int i = 0; i < 2; i++) {
                [self profile_tap:^(BOOL down) { LiSendKeyboardEvent(key, down ? KEY_ACTION_DOWN : KEY_ACTION_UP, 0); } after:i * 0.4];
            }
            Log(LOG_I, @"[Profile] nudge: key 0x%02X x2", _gameProfile.nudgeKeyCode);
            return;
        }
        case GameNudgeMouseMiddleClick:
            [self profile_tap:^(BOOL down) { LiSendMouseButtonEvent(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, BUTTON_MIDDLE); } after:0];
            Log(LOG_I, @"[Profile] nudge: mouse middle click");
            return;
        case GameNudgeGamepadL3: {
            ControllerSupport *support = self->_controllerSupport;
            VoidController *controller = [support getOscController];
            if (!controller) { Log(LOG_W, @"[Profile] nudge L3 skipped: no OSC controller"); return; }
            [self profile_tap:^(BOOL down) {
                if (down) [support setButtonFlag:controller flags:LS_CLK_FLAG];
                else [support clearButtonFlag:controller flags:LS_CLK_FLAG];
                [support updateFinished:controller];
            } after:0];
            Log(LOG_I, @"[Profile] nudge: gamepad L3");
            return;
        }
    }
}

#pragma mark - Agent-driven OSC parking (transient desk)

// Settle time before parking, so the bare "Eden" title between two games or
// a dialog that closes at once doesn't blink the OSC. Un-parking is instant.
static const NSTimeInterval kAgentParkSettle = 0.2;

- (void)agent_noteTransientDesk:(BOOL)transient reason:(NSString *)reason {
    if (!transient) {
        _oscAgentSuspendToken++;            // cancels a pending park
        _oscAgentParkPending = NO;
        _oscAgentSuspendOptOut = NO;
        if (_oscAgentSuspended) {
            _oscAgentSuspended = NO;
            Log(LOG_I, @"[HostAgent] game back: OSC un-parked");
            [self osc_syncTemporarySuspension];
        }
        return;
    }
    // Heartbeats and window-state updates keep arriving during the episode;
    // only the first one arms the timer, or a busy dialog never settles.
    if (_oscAgentSuspended || _oscAgentSuspendOptOut || _oscAgentParkPending) return;
    _oscAgentParkPending = YES;
    NSUInteger token = ++_oscAgentSuspendToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAgentParkSettle * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token != self->_oscAgentSuspendToken) return;
        self->_oscAgentParkPending = NO;
        if (!self->_hostAgentLive || self->_streamView.widgetToolOpened) return;
        self->_oscAgentSuspended = YES;
        Log(LOG_I, @"[HostAgent] %@: OSC parked", reason ?: @"transient desk");
        [self osc_syncTemporarySuspension];
    });
}

// A swipe or corner tap while parked: the user wants the OSC in spite of
// the dialog (Ryujinx's controller applet needs gamepad buttons). Returns
// YES when it ended a park; the park stays off until the game returns.
- (BOOL)agent_endSuspensionForUserAction {
    _oscAgentSuspendToken++;
    _oscAgentParkPending = NO;
    if (!_oscAgentSuspended && !_oscAgentSuspendOptOut) return NO;
    BOOL wasParked = _oscAgentSuspended;
    _oscAgentSuspendOptOut = YES;
    _oscAgentSuspended = NO;
    if (wasParked) Log(LOG_I, @"[HostAgent] OSC un-parked by the user");
    [self osc_syncTemporarySuspension];
    return wasParked;
}

- (void)streamCountdownTapped:(UITapGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateEnded) {
        return;
    }

    if (_streamCountdownState == StreamCountdownStateIdle) {
        [self startStreamCountdownWithDuration:_streamCountdownDurationSeconds];
    } else if (_streamCountdownState == StreamCountdownStateRunning) {
        [self pauseStreamCountdown];
    } else if (_streamCountdownState == StreamCountdownStatePaused) {
        [self resumeStreamCountdown];
    } else if (_streamCountdownState == StreamCountdownStateFinished) {
        [self resetStreamCountdownToIdle];
    }
}

- (void)streamCountdownDoubleTapped:(UITapGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateEnded) {
        return;
    }
    BOOL resetsSession = (_streamCountdownState == StreamCountdownStateIdle);
    if (!resetsSession &&
        _streamCountdownState != StreamCountdownStateRunning &&
        _streamCountdownState != StreamCountdownStatePaused) {
        return;
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:(resetsSession ? @"Reset session?" : @"Reset timer?")
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        if (resetsSession) {
            [self resetStreamSession];
        } else {
            [self resetStreamCountdownToIdle];
        }
    }]];
    UIPopoverPresentationController *popover = alert.popoverPresentationController;
    if (popover) {
        UIView *sourceView = _countdownHitAreaView ?: self.view;
        popover.sourceView = sourceView;
        popover.sourceRect = sourceView.bounds;
        popover.permittedArrowDirections = UIPopoverArrowDirectionDown | UIPopoverArrowDirectionUp;
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)streamCountdownLongPressed:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        [self presentStreamCountdownDurationPicker];
    }
}

- (void)presentStreamCountdownDurationPicker {
#if TARGET_OS_TV
    return;
#else
    if (self.presentedViewController) {
        return;
    }

    UIAlertControllerStyle style = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad ? UIAlertControllerStyleActionSheet : UIAlertControllerStyleAlert;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Timer Duration"
                                                                   message:@"\n\n\n\n\n\n\n"
                                                            preferredStyle:style];
    _streamCountdownDurationPicker = [[UIPickerView alloc] initWithFrame:CGRectZero];
    _streamCountdownDurationPicker.dataSource = self;
    _streamCountdownDurationPicker.delegate = self;
    _streamCountdownDurationPicker.translatesAutoresizingMaskIntoConstraints = NO;

    NSInteger minuteRow = [self streamCountdownPickerMinutesForDuration:_streamCountdownDurationSeconds];
    NSInteger secondRow = [self streamCountdownPickerSecondRowForDuration:_streamCountdownDurationSeconds];
    [_streamCountdownDurationPicker selectRow:minuteRow inComponent:0 animated:NO];
    [_streamCountdownDurationPicker selectRow:secondRow inComponent:1 animated:NO];

    [alert.view addSubview:_streamCountdownDurationPicker];
    [NSLayoutConstraint activateConstraints:@[
        [_streamCountdownDurationPicker.centerXAnchor constraintEqualToAnchor:alert.view.centerXAnchor],
        [_streamCountdownDurationPicker.topAnchor constraintEqualToAnchor:alert.view.topAnchor constant:48.0f],
        [_streamCountdownDurationPicker.widthAnchor constraintEqualToConstant:260.0f],
        [_streamCountdownDurationPicker.heightAnchor constraintEqualToConstant:150.0f]
    ]];

    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction * _Nonnull action) {
        self->_streamCountdownDurationPicker = nil;
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Set"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        NSTimeInterval duration = [self selectedStreamCountdownPickerDuration];
        self->_streamCountdownDurationPicker = nil;
        [self applyStreamCountdownDuration:duration];
    }]];
    UIPopoverPresentationController *popover = alert.popoverPresentationController;
    if (popover) {
        UIView *sourceView = _countdownHitAreaView ?: self.view;
        popover.sourceView = sourceView;
        popover.sourceRect = sourceView.bounds;
        popover.permittedArrowDirections = UIPopoverArrowDirectionDown | UIPopoverArrowDirectionUp;
    }
    [self presentViewController:alert animated:YES completion:nil];
#endif
}

#if !TARGET_OS_TV
- (NSInteger)numberOfComponentsInPickerView:(UIPickerView *)pickerView {
    return pickerView == _streamCountdownDurationPicker ? 2 : 0;
}

- (NSInteger)pickerView:(UIPickerView *)pickerView numberOfRowsInComponent:(NSInteger)component {
    if (pickerView != _streamCountdownDurationPicker) {
        return 0;
    }
    return component == 0 ? (kStreamCountdownMaximumPickerMinutes + 1) : kStreamCountdownPickerSecondRows;
}

- (CGFloat)pickerView:(UIPickerView *)pickerView widthForComponent:(NSInteger)component {
    return component == 0 ? 140.0f : 90.0f;
}

- (NSString *)pickerView:(UIPickerView *)pickerView titleForRow:(NSInteger)row forComponent:(NSInteger)component {
    if (component == 0) {
        return [NSString stringWithFormat:@"%ld min", (long)row];
    }
    return [NSString stringWithFormat:@"%02ld sec", (long)(row * kStreamCountdownPickerSecondStep)];
}

- (void)pickerView:(UIPickerView *)pickerView didSelectRow:(NSInteger)row inComponent:(NSInteger)component {
    if (pickerView != _streamCountdownDurationPicker) {
        return;
    }

    if ([pickerView selectedRowInComponent:0] == 0 && [pickerView selectedRowInComponent:1] == 0) {
        [pickerView selectRow:1 inComponent:1 animated:YES];
    }
}
#endif

- (UIScreen *)streamCountdownCurrentScreen {
    return self.view.window.screen ?: [UIScreen mainScreen];
}

- (BOOL)streamCountdownBounds:(CGRect)bounds fillsScreen:(UIScreen *)screen {
    if (!screen || CGRectIsEmpty(bounds)) {
        return NO;
    }

    CGSize viewSize = bounds.size;
    CGSize screenSize = screen.bounds.size;
    CGFloat viewShortSide = MIN(viewSize.width, viewSize.height);
    CGFloat viewLongSide = MAX(viewSize.width, viewSize.height);
    CGFloat screenShortSide = MIN(screenSize.width, screenSize.height);
    CGFloat screenLongSide = MAX(screenSize.width, screenSize.height);
    return fabs(viewShortSide - screenShortSide) < 1.0f && fabs(viewLongSide - screenLongSide) < 1.0f;
}

- (BOOL)streamCountdownIsIPadPro11InchM4WithScreen:(UIScreen *)screen {
    if (UI_USER_INTERFACE_IDIOM() != UIUserInterfaceIdiomPad || !screen) {
        return NO;
    }

    CGSize nativeSize = screen.nativeBounds.size;
    CGFloat nativeShortSide = MIN(nativeSize.width, nativeSize.height);
    CGFloat nativeLongSide = MAX(nativeSize.width, nativeSize.height);
    return fabs(nativeShortSide - 1668.0f) < 1.0f && fabs(nativeLongSide - 2420.0f) < 1.0f;
}

- (CGFloat)streamCountdownEdgeGlowCornerRadiusForBounds:(CGRect)bounds {
    if (CGRectIsEmpty(bounds)) {
        return 0;
    }

    UIScreen *screen = [self streamCountdownCurrentScreen];
    if ([self streamCountdownIsIPadPro11InchM4WithScreen:screen] &&
        [self streamCountdownBounds:bounds fillsScreen:screen]) {
        return 24.0f;
    }

    UIEdgeInsets safeAreaInsets = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safeAreaInsets = self.view.window ? self.view.window.safeAreaInsets : self.view.safeAreaInsets;
    }

    CGFloat maxInset = MAX(MAX(safeAreaInsets.top, safeAreaInsets.bottom), MAX(safeAreaInsets.left, safeAreaInsets.right));
    if (maxInset <= 0) {
        return 0;
    }

    // UIKit does not expose the physical display corner radius; infer it from safe-area insets.
    CGFloat radius;
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        if (maxInset < 16.0f) {
            return 0;
        }
        radius = MIN(28.0f, MAX(18.0f, maxInset));
    } else {
        if (maxInset < 30.0f) {
            return 0;
        }
        radius = MIN(58.0f, MAX(39.0f, maxInset));
    }

    return MIN(radius, MIN(bounds.size.width, bounds.size.height) / 2.0f);
}

- (CAGradientLayer *)streamCountdownEdgeGlowGradientWithFrame:(CGRect)frame
                                                        start:(CGPoint)start
                                                          end:(CGPoint)end
                                                        color:(UIColor *)color
                                                    blendMode:(NSString *)blendMode {
    CAGradientLayer *layer = [CAGradientLayer layer];
    layer.frame = frame;
    layer.startPoint = start;
    layer.endPoint = end;
    layer.colors = @[(id)color.CGColor, (id)[color colorWithAlphaComponent:0.0].CGColor];
    layer.locations = @[@0.0, @1.0];
    layer.compositingFilter = blendMode;
    layer.contentsScale = [UIScreen mainScreen].scale;
    return layer;
}

- (void)addStreamCountdownEdgeGlowBandToView:(UIView *)view
                                       width:(CGFloat)width
                                       color:(UIColor *)color
                                   blendMode:(NSString *)blendMode {
    CGRect bounds = view.bounds;
    if (CGRectIsEmpty(bounds) || width <= 0) {
        return;
    }

    CGFloat bandWidth = MIN(width, MIN(bounds.size.width, bounds.size.height) / 2.0f);
    NSArray<CAGradientLayer *> *layers = @[
        [self streamCountdownEdgeGlowGradientWithFrame:CGRectMake(0, 0, bounds.size.width, bandWidth)
                                                 start:CGPointMake(0.5, 0.0)
                                                   end:CGPointMake(0.5, 1.0)
                                                 color:color
                                             blendMode:blendMode],
        [self streamCountdownEdgeGlowGradientWithFrame:CGRectMake(0, bounds.size.height - bandWidth, bounds.size.width, bandWidth)
                                                 start:CGPointMake(0.5, 1.0)
                                                   end:CGPointMake(0.5, 0.0)
                                                 color:color
                                             blendMode:blendMode],
        [self streamCountdownEdgeGlowGradientWithFrame:CGRectMake(0, 0, bandWidth, bounds.size.height)
                                                 start:CGPointMake(0.0, 0.5)
                                                   end:CGPointMake(1.0, 0.5)
                                                 color:color
                                             blendMode:blendMode],
        [self streamCountdownEdgeGlowGradientWithFrame:CGRectMake(bounds.size.width - bandWidth, 0, bandWidth, bounds.size.height)
                                                 start:CGPointMake(1.0, 0.5)
                                                   end:CGPointMake(0.0, 0.5)
                                                 color:color
                                             blendMode:blendMode]
    ];

    for (CAGradientLayer *layer in layers) {
        [view.layer addSublayer:layer];
    }
}

- (void)addStreamCountdownEdgeGlowBorderToView:(UIView *)view
                                         color:(UIColor *)color
                                     blendMode:(NSString *)blendMode {
    CGRect bounds = view.bounds;
    if (CGRectIsEmpty(bounds)) {
        return;
    }

    CGFloat scale = [UIScreen mainScreen].scale;
    CGFloat borderWidth = 2.0f / scale;

    CALayer *borderLayer = [CALayer layer];
    borderLayer.frame = bounds;
    borderLayer.backgroundColor = [UIColor clearColor].CGColor;
    borderLayer.borderColor = color.CGColor;
    borderLayer.borderWidth = borderWidth;
    borderLayer.cornerRadius = view.layer.cornerRadius;
    if (@available(iOS 13.0, *)) {
        borderLayer.cornerCurve = kCACornerCurveContinuous;
    }
    borderLayer.compositingFilter = blendMode;
    borderLayer.contentsScale = scale;
    [view.layer addSublayer:borderLayer];
}

- (void)removeStreamCountdownEdgeGlowFeedback {
    [_streamCountdownEdgeGlowView.layer removeAllAnimations];
    [_streamCountdownEdgeGlowView removeFromSuperview];
    _streamCountdownEdgeGlowView = nil;
}

- (void)playStreamCountdownEdgeGlowFeedback {
#if TARGET_OS_TV
    return;
#else
    CGRect bounds = self.view.bounds;
    if (CGRectIsEmpty(bounds)) {
        return;
    }

    [self removeStreamCountdownEdgeGlowFeedback];

    UIView *edgeGlowView = [[UIView alloc] initWithFrame:bounds];
    edgeGlowView.backgroundColor = [UIColor clearColor];
    edgeGlowView.userInteractionEnabled = NO;
    edgeGlowView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    edgeGlowView.alpha = 0.0f;
    edgeGlowView.layer.masksToBounds = YES;
    edgeGlowView.layer.cornerRadius = [self streamCountdownEdgeGlowCornerRadiusForBounds:bounds];
    if (@available(iOS 13.0, *)) {
        edgeGlowView.layer.cornerCurve = kCACornerCurveContinuous;
    }

    CGFloat minSide = MIN(bounds.size.width, bounds.size.height);
    CGFloat softWidth = MIN(116.0f, MAX(68.0f, minSide * 0.1225f));
    CGFloat hotWidth = MIN(30.0f, MAX(18.0f, minSide * 0.03f));
    UIColor *softYellow = [UIColor colorWithRed:1.0f green:0.78f blue:0.08f alpha:0.22f];
    UIColor *hotWhite = [UIColor colorWithWhite:1.0f alpha:0.64f];
    UIColor *borderWhite = [UIColor colorWithWhite:1.0f alpha:0.85f];
    CGFloat restingAlpha = 0.64f;

    [self addStreamCountdownEdgeGlowBandToView:edgeGlowView
                                         width:softWidth
                                         color:softYellow
                                     blendMode:@"screenBlendMode"];
    [self addStreamCountdownEdgeGlowBandToView:edgeGlowView
                                         width:hotWidth
                                         color:hotWhite
                                     blendMode:@"plusLighter"];
    [self addStreamCountdownEdgeGlowBorderToView:edgeGlowView
                                           color:borderWhite
                                       blendMode:@"plusLighter"];

    _streamCountdownEdgeGlowView = edgeGlowView;
    [self.view addSubview:edgeGlowView];
    [self.view bringSubviewToFront:edgeGlowView];

    [UIView animateKeyframesWithDuration:3.5
                                   delay:0
                                 options:UIViewKeyframeAnimationOptionCalculationModeCubic
                              animations:^{
        [UIView addKeyframeWithRelativeStartTime:0.00 relativeDuration:0.06 animations:^{
            edgeGlowView.alpha = 1.0f;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.06 relativeDuration:0.14 animations:^{
            edgeGlowView.alpha = 0.0f;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.20 relativeDuration:0.06 animations:^{
            edgeGlowView.alpha = 1.0f;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.26 relativeDuration:0.14 animations:^{
            edgeGlowView.alpha = 0.0f;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.40 relativeDuration:0.06 animations:^{
            edgeGlowView.alpha = 1.0f;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.46 relativeDuration:0.14 animations:^{
            edgeGlowView.alpha = 0.0f;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.60 relativeDuration:0.06 animations:^{
            edgeGlowView.alpha = 1.0f;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.66 relativeDuration:0.14 animations:^{
            edgeGlowView.alpha = 0.0f;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.80 relativeDuration:0.06 animations:^{
            edgeGlowView.alpha = 1.0f;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.86 relativeDuration:0.14 animations:^{
            edgeGlowView.alpha = restingAlpha;
        }];
    } completion:^(BOOL finished) {
        if (finished && self->_streamCountdownEdgeGlowView == edgeGlowView) {
            edgeGlowView.alpha = restingAlpha;
        }
    }];
#endif
}

- (void)playStreamCountdownFinishedFeedback {
    if (_streamCountdownFinishFeedbackShown) {
        return;
    }
    _streamCountdownFinishFeedbackShown = YES;

#if !TARGET_OS_TV
    if (@available(iOS 10.0, *)) {
        UINotificationFeedbackGenerator *feedbackGenerator = [[UINotificationFeedbackGenerator alloc] init];
        [feedbackGenerator notificationOccurred:UINotificationFeedbackTypeSuccess];
    }
#endif

    [self playStreamCountdownEdgeGlowFeedback];

    _countdownLabel.transform = CGAffineTransformIdentity;
    [UIView animateKeyframesWithDuration:0.55
                                   delay:0
                                 options:UIViewKeyframeAnimationOptionCalculationModeCubic
                              animations:^{
        [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:0.5 animations:^{
            self->_countdownLabel.transform = CGAffineTransformMakeScale(1.16, 1.16);
        }];
        [UIView addKeyframeWithRelativeStartTime:0.5 relativeDuration:0.5 animations:^{
            self->_countdownLabel.transform = CGAffineTransformIdentity;
        }];
    } completion:nil];
}

#pragma mark - Snap ratio (16:9 / FULL)

// With auto detection available (iPad-size host display) the ratio follows the
// detector: content inside the centred 16:9 region -> 16:9 (snap it to the
// top), anything else -> FULL. A tap on the ratio button overrides for this
// session and is dropped the moment the detector's fit verdict flips, exactly
// like the OSC mode button. Without auto detection the button keeps its old
// persisted behaviour.
- (NSInteger)snap_effectiveRatioMode {
    if (!_oscAutoDetectApplicable) return _settings.snapScreenRatioMode.integerValue;
    if (_snapRatioOverride != SnapRatioOverrideNone) return (_snapRatioOverride == SnapRatioOverrideSixteenNine) ? 0 : 1;
    return _snapDetectedFits ? 0 : 1;
}

- (void)snap_syncOverrideToStreamView {
    SnapRatioOverride override = SnapRatioOverrideNone;
    if (_oscAutoDetectApplicable) {
        override = ([self snap_effectiveRatioMode] == 0) ? SnapRatioOverrideSixteenNine : SnapRatioOverrideFull;
    }
    _streamView.snapRatioOverride = override;
}

- (void)toggleSnapRatio {
    [self setRatioChoice:([self snap_effectiveRatioMode] == 0) ? StreamRatioChoiceFull : StreamRatioChoiceSixteenNine];
}

// The ratio button and the sidebar share these. The full-display state hides
// the ratio button, so the sidebar (always reachable) is where a remembered
// choice gets undone: Auto drops it.
- (BOOL)ratioChoiceOffersAuto {
    return _oscAutoDetectApplicable;
}

- (NSString *)ratioChoiceGame {
    return (_oscAutoDetectApplicable && [self aspect_hasGameProcess]) ? _hostGameProcess : nil;
}

- (StreamRatioChoice)ratioChoice {
    if (!_oscAutoDetectApplicable) {
        return _settings.snapScreenRatioMode.integerValue == 0 ? StreamRatioChoiceSixteenNine : StreamRatioChoiceFull;
    }
    NSString *game = [self ratioChoiceGame];
    if (game) {
        NSNumber *manual = [[GameAspectMemory shared] manualFitsForProcess:game];
        if (!manual) return StreamRatioChoiceAuto;
        return manual.boolValue ? StreamRatioChoiceSixteenNine : StreamRatioChoiceFull;
    }
    switch (_snapRatioOverride) {
        case SnapRatioOverrideSixteenNine: return StreamRatioChoiceSixteenNine;
        case SnapRatioOverrideFull: return StreamRatioChoiceFull;
        default: return StreamRatioChoiceAuto;
    }
}

- (void)setRatioChoice:(StreamRatioChoice)choice {
    NSString *game = [self ratioChoiceGame];
    if (game) {
        // Remembered for this game: a learned or detected ratio never
        // overrides it again, until Auto drops it.
        GameAspectMemory *memory = [GameAspectMemory shared];
        if (choice == StreamRatioChoiceAuto) [memory clearManualFitsForProcess:game];
        else [memory setManualFits:(choice == StreamRatioChoiceSixteenNine) forProcess:game];
        Log(LOG_I, @"[Aspect] %@: ratio set to %@ by hand%@", game,
            choice == StreamRatioChoiceAuto ? @"AUTO" : (choice == StreamRatioChoiceSixteenNine ? @"16:9" : @"FULL"),
            choice == StreamRatioChoiceAuto ? @"" : @", remembered");
        _snapRatioOverride = SnapRatioOverrideNone;
        [self osc_applyContentClass:_oscDetectedContent fits:[self aspect_resolvedFits:_detectorFits] source:@"ratio choice"];
        [self updateSnapRatioButton];
        return;
    }
    if (_oscAutoDetectApplicable) {
        switch (choice) {
            case StreamRatioChoiceSixteenNine: _snapRatioOverride = SnapRatioOverrideSixteenNine; break;
            case StreamRatioChoiceFull: _snapRatioOverride = SnapRatioOverrideFull; break;
            default: _snapRatioOverride = SnapRatioOverrideNone; break;
        }
    } else {
        NSInteger mode = (choice == StreamRatioChoiceFull) ? 1 : 0;
        // Persist to NSUserDefaults so侧栏也能读到
        [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:@"snapScreenRatioMode"];
        // 立即更新内存 settings
        _settings.snapScreenRatioMode = [NSNumber numberWithInteger:mode];
    }
    [self applySnapToTopAnimated:YES];
}

- (void)snapToTopSettingChanged {
    _settings.snapScreenToTop = [[NSUserDefaults standardUserDefaults] boolForKey:@"snapScreenToTop"];
    [self applySnapToTopAnimated:YES];
}

// Eased re-layout for ratio changes while the stream is up. The frames are
// model values, so touch mapping and the keyboard lift's originalFrame are
// final immediately; only the picture glides.
- (void)applySnapToTopAnimated:(BOOL)animated {
    if (!animated) {
        [self applySnapToTopIfNeeded];
        return;
    }
    [UIView animateWithDuration:0.15
                          delay:0
                        options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction)
                     animations:^{ [self applySnapToTopIfNeeded]; }
                     completion:nil];
}

#pragma mark - OSC visibility & hide mode

// State, outermost first (osc_applyPresentation turns it into one presentation):
//   _oscAwaitingStream   before connectionStarted: Off, nothing else counts.
//   _oscHidden           the visibility bit. Right-edge swipe (setOscHidden:),
//                        the GAME/DESK corner, and the scene verdict write it.
//   hide mode            what "hidden" means (osc_effectiveHideMode):
//                          GAME -> Translucent (alpha ~0, still tappable, with
//                                  the reference dots, OSCAnchorOverlay)
//                          DESK -> Off (non-interactive, touch = mouse)
//                        _oscModeOverride (corner, per stream) or, under AUTO,
//                        the scene: _oscDetectedContent from the host agent or
//                        the letterbox detector. No verdict source -> GAME.
//   _oscManualVisibility a swipe since the last real scene change: shields the
//                        user's choice from game <-> ambiguous flaps.
//   temporary layers     agent park (_oscAgentSuspended), hold-to-suspend in
//                        OnScreenControls: drawn over all of the above, never
//                        write _oscHidden, so lifting them restores it.
// Nothing is torn down in any state. The bottom chrome (mode / ratio / gyro /
// rotation buttons, time + battery) follows the visibility bit.
//
// Remembered across streams: the visibility the user last chose in a GAME
// scene (kOscHiddenKey). A swipe saves it whenever the effective mode is GAME;
// every time a scene resolves to game (stream start, desk -> game, back to
// AUTO, the agent / detector going away) the OSC comes up that way. DESK is
// always "out of the way": a swipe there is for the moment and isn't saved.
// The corner's GAME is an explicit "give me the controller" and shows the OSC
// whatever the saved choice.
//
// Auto needs a verdict source: the host agent, or the pixel detector on a host
// display shaped like the screen (a 16:9 game arrives letterboxed, the desktop
// fills the frame). On a plain 16:9 host without the agent nothing can be told
// apart: the mode stays GAME and only the saved choice applies.
// Hidden in GAME scenes. A new key: the old global "oscHidden" was only written
// on streams without auto, so for agent users it may hold a years-old value.
static NSString * const kOscHiddenKey = @"oscGameHidden";

- (BOOL)osc_savedGameHidden {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kOscHiddenKey];
}

// The visibility a scene starts with: game -> the saved choice, anything else
// (desktop, ambiguous, unknown) -> out of the way.
- (BOOL)osc_hiddenForContent:(StreamContentClass)content {
    return content == StreamContentClassGame ? [self osc_savedGameHidden] : YES;
}

// Auto mode has a verdict source: the pixel detector (needs decoded frames
// and a matching aspect) or the host agent (any stream, once connected).
- (BOOL)osc_autoActive {
    return _oscAutoDetectApplicable || _hostAgentLive;
}

- (OscHideMode)osc_effectiveHideMode {
    if (_oscModeOverride != OscHideModeAuto) return _oscModeOverride;
    if (![self osc_autoActive]) return OscHideModeGame;
    return (_oscDetectedContent == StreamContentClassGame) ? OscHideModeGame : OscHideModeDesk;
}

- (NSString *)osc_modeButtonTitle {
    switch (_oscModeOverride) {
        case OscHideModeGame: return @"GAME";
        case OscHideModeDesk: return @"DESK";
        case OscHideModeAuto: break;
    }
    return ([self osc_effectiveHideMode] == OscHideModeGame) ? @"AUTO·GAME" : @"AUTO·DESK";
}

// Audio follows the environment, not the OSC mode: a game on the streamed
// display plays only on the iPad (the agent moves the PC's default device to the
// virtual sink, which Sunshine follows); the desktop keeps the PC's audio and
// mutes the iPad. The OSC mode is not the environment: BG3 flips to DESK for
// keyboard and mouse while the game keeps running. So with a live agent its
// game verdict decides (learned games and emulator profiles included; dialogs
// and game lists keep the previous verdict), and a manual GAME also counts (a
// windowed game the agent doesn't know yet) — but only for the process that was
// on top when it was set: a GAME left on while moving to other desktop apps
// (the agent saw desk all along, so nothing reset it) must not keep the audio.
// Without the agent, the effective mode is all there is.
- (BOOL)audio_resolveEnvironmentIsGame {
    // Track the override first, agent or not: any change away from GAME ends it,
    // and the next GAME binds to whatever is on top then.
    if (_oscModeOverride != OscHideModeGame) _audioOverrideTracked = NO;
    if (!_audioHostKnown) return [self osc_effectiveHideMode] == OscHideModeGame;
    BOOL manualGame = NO;
    if (_oscModeOverride == OscHideModeGame) {
        // The last non-transient process: a dialog of another process popping
        // up must not end the manual GAME.
        NSString *process = _audioHostProcess ?: @"";
        if (!_audioOverrideTracked) {
            _audioOverrideTracked = YES;
            _audioOverrideProcess = process;
        }
        manualGame = [process isEqualToString:_audioOverrideProcess];
    }
    return _audioHostGame || manualGame;
}

typedef NS_ENUM(NSInteger, AudioOutput) { AudioOutputAuto = 0, AudioOutputIPad = 1, AudioOutputPC = 2 };

// The environment changed (or the stream ended): a manual output choice was
// for the previous one, back to automatic.
- (void)audio_environmentChanged {
    if (_audioManual == AudioOutputAuto) return;
    Log(LOG_I, @"[Audio] environment changed, manual output -> auto");
    _audioManual = AudioOutputAuto;
}

// Command manager / quick menu "Audio Output": auto -> iPad only -> PC only -> auto.
- (void)cycleAudioOutput {
    if (!(_hasConnectionStarted && _audioFollowSession && VLAudioFollowsModeEnabled())) {
        [self audio_showToast:[LocalizationHelper localizedStringForKey:@"Audio follows Game/Desk is off (takes effect on the next connection)"]];
        return;
    }
    _audioManual = (_audioManual + 1) % 3;
    Log(LOG_I, @"[Audio] manual output -> %ld", (long)_audioManual);
    [self audio_update];
    [self audio_showToast:[self audioOutputStatus]];
}

// "Auto · iPad", "iPad only", ... plus a note when the PC can't be switched.
- (NSString *)audioOutputStatus {
    if (!(_audioFollowSession && VLAudioFollowsModeEnabled())) {
        return [LocalizationHelper localizedStringForKey:@"Audio follow off"];
    }
    BOOL game = [self audio_resolveEnvironmentIsGame];
    NSString *text;
    switch (_audioManual) {
        case AudioOutputIPad: text = [LocalizationHelper localizedStringForKey:@"iPad only (manual)"]; break;
        case AudioOutputPC: text = [LocalizationHelper localizedStringForKey:@"PC only (manual)"]; break;
        default:
            text = game ? [LocalizationHelper localizedStringForKey:@"Auto · iPad"]
                        : [LocalizationHelper localizedStringForKey:@"Auto · PC"];
            break;
    }
    if (!(_hostStateClient && _hostAgentLive)) {
        text = [text stringByAppendingFormat:@" · %@", [LocalizationHelper localizedStringForKey:@"PC agent offline"]];
    }
    return text;
}

// SF Symbol for the quick-menu item: follows the current output.
- (NSString *)audio_outputSymbol {
    if (!(_audioFollowSession && VLAudioFollowsModeEnabled())) return @"speaker.slash.circle.fill";
    BOOL ipad = _audioManual == AudioOutputIPad
        || (_audioManual == AudioOutputAuto && [self audio_resolveEnvironmentIsGame]);
    if (_audioManual == AudioOutputAuto) return ipad ? @"ipad.landscape" : @"desktopcomputer";
    return ipad ? @"ipad.landscape.badge.play" : @"display";
}

- (void)audio_showToast:(NSString *)text {
    if (text.length == 0) return;
    if (!_audioToast) {
        _audioToast = [[UILabel alloc] init];
        _audioToast.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        _audioToast.textColor = UIColor.whiteColor;
        _audioToast.backgroundColor = [UIColor colorWithWhite:0 alpha:0.7];
        _audioToast.textAlignment = NSTextAlignmentCenter;
        _audioToast.numberOfLines = 0;
        _audioToast.layer.cornerRadius = 16;
        _audioToast.clipsToBounds = YES;
        _audioToast.userInteractionEnabled = NO;
    }
    _audioToast.text = text;
    // Sized against the view it goes on (the command manager sheet is narrower
    // than the stream); long text wraps.
    UIView *host = self.presentedViewController ? self.presentedViewController.view : self.view;
    CGFloat maxW = MAX(120, host.bounds.size.width - 32);
    CGSize size = [_audioToast sizeThatFits:CGSizeMake(maxW - 32, CGFLOAT_MAX)];
    CGFloat w = MIN(ceil(size.width) + 32, maxW);
    CGFloat h = MAX(32, ceil(size.height) + 14);
    _audioToast.layer.cornerRadius = MIN(16, h / 2);
    _audioToast.frame = CGRectMake((host.bounds.size.width - w) / 2, host.safeAreaInsets.top + 24, w, h);
    if (_audioToast.superview != host) [host addSubview:_audioToast];
    else [host bringSubviewToFront:_audioToast];
    _audioToast.alpha = 1;
    NSUInteger token = ++_audioToastToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token != self->_audioToastToken) return;
        [UIView animateWithDuration:0.25 animations:^{ self->_audioToast.alpha = 0; } completion:^(BOOL finished) {
            if (token == self->_audioToastToken) [self->_audioToast removeFromSuperview];
        }];
    });
}

// Desk -> game is immediate; game -> desk waits a moment, so a launcher or a
// focus hop while a game starts or switches windows doesn't bounce the audio.
static const NSTimeInterval kAudioLeaveGameHold = 1.0;

- (void)audio_noteHostGame:(BOOL)game process:(NSString *)process {
    _audioHostProcess = [process copy];
    if (game || !_audioHostKnown) {
        if (_audioLeavePending) { _audioHostToken++; _audioLeavePending = NO; }   // the game came back
        BOOL changed = !_audioHostKnown || game != _audioHostGame;
        if (_audioHostKnown && game != _audioHostGame) [self audio_environmentChanged];
        _audioHostKnown = YES;
        _audioHostGame = game;
        if (changed) [self audio_update];
        return;
    }
    if (!_audioHostGame || _audioLeavePending) return;   // already desk, or the hold is running
    _audioLeavePending = YES;
    NSUInteger token = ++_audioHostToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAudioLeaveGameHold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token != self->_audioHostToken || !self->_audioHostKnown) return;
        self->_audioLeavePending = NO;
        self->_audioHostGame = NO;
        [self audio_environmentChanged];
        [self audio_update];
    });
}

- (void)audio_forgetHost {
    _audioHostToken++;
    _audioLeavePending = NO;
    _audioHostKnown = NO;
    _audioHostGame = NO;
    _audioHostProcess = nil;
    _audioOverrideTracked = NO;   // rebinds to what's on top once the agent is back
}

// The quick menu (while open) and the command manager row show the output;
// rebuild them when it changes underneath them (e.g. the environment reset a
// manual choice).
- (void)audio_refreshIndicatorsIfNeeded {
    NSString *status = [self audioOutputStatus];
    if ([status isEqualToString:_audioShownStatus]) return;
    _audioShownStatus = status;
    if (_quickMenuPanel.superview) {
        [self quickMenu_populatePanel];
        [self quickMenu_layoutPanel];
    }
    if (toolBoxViewController.presentingViewController) [toolBoxViewController reloadTableView];
}

- (void)audio_update {
    [self audio_updateRoute];
    [self audio_refreshIndicatorsIfNeeded];
}

- (void)audio_updateRoute {
    BOOL follow = _hasConnectionStarted && _audioFollowSession && VLAudioFollowsModeEnabled();
    BOOL game = [self audio_resolveEnvironmentIsGame];
    if (_audioManual == AudioOutputIPad) game = YES;
    else if (_audioManual == AudioOutputPC) game = NO;
    // The mute is only ever changed while following, or when the user turns the
    // setting off mid-stream. Tearing the stream down (termination, quit, agent
    // link closing) leaves it as it is: the decoder keeps playing for a moment
    // after that, and a desk-mode session must not blurt out a second of audio.
    if (_hasLeftStreamPage) return;   // quitting: nothing below may touch the mute or the host
    if (follow) VLSetStreamAudioMuted(!game);
    else if (_hasConnectionStarted && _audioFollowSession && !VLAudioFollowsModeEnabled()) VLSetStreamAudioMuted(NO);
    NSString *to = (follow && game) ? @"ipad" : @"host";
    if (!follow && _audioRouteSent == nil) return;    // never routed: leave the PC alone
    if (!_hostStateClient || !_hostAgentLive) return;
    if ([to isEqualToString:_audioRouteSent]) return;
    Log(LOG_I, @"[Audio] route -> %@", to);
    [_hostStateClient sendCommand:@"audio_route" arguments:@{@"to": to}];
    _audioRouteSent = to;
    _audioRouteSentAt = CACurrentMediaTime();
}

// The agent reports where the PC's audio is on every heartbeat. A request that
// didn't take (virtual sink missing for a moment, a send lost) is retried.
- (void)audio_noteAgentRoute:(NSString *)route {
    if (route.length == 0 || _audioRouteSent == nil) return;
    if ([route isEqualToString:_audioRouteSent]) { _audioRetryCount = 0; return; }
    // 3 s for a request still in flight, then back off (a missing virtual sink
    // would otherwise be retried, and logged on the PC, every few seconds).
    NSTimeInterval wait = _audioRetryCount == 0 ? 3.0 : 15.0;
    if (CACurrentMediaTime() - _audioRouteSentAt < wait) return;
    _audioRetryCount++;
    Log(LOG_I, @"[Audio] agent reports %@, wanted %@: retrying", route, _audioRouteSent);
    _audioRouteSent = nil;
    [self audio_update];
}

- (void)osc_applyPresentation {
    [self audio_update];
    OscPresentation presentation = OscPresentationShown;
    if (_oscAwaitingStream) {
        presentation = OscPresentationOff;
    } else if (_oscHidden) {
        presentation = ([self osc_effectiveHideMode] == OscHideModeGame)
            ? OscPresentationTranslucent : OscPresentationOff;
    }
    [self->_streamView setOscPresentation:presentation];
    [self updateSnapRatioButton];
    [self layoutTimeBatteryCountdownDisplay];
}

- (void)setOscHidden:(BOOL)hidden {
    _oscHidden = hidden;
    _oscManualVisibility = YES;
    if ([self osc_effectiveHideMode] == OscHideModeGame) {
        [[NSUserDefaults standardUserDefaults] setBool:hidden forKey:kOscHiddenKey];
        Log(LOG_I, @"OSC %@ in game scenes (saved)", hidden ? @"hidden" : @"shown");
    }
    [self osc_applyPresentation];
}

// Gesture-table action "Show/Hide On-Screen Controls" (right edge by default).
- (void)toggleOscVisibility {
    // Avoid interference when widget layout tool is open
    if (self->_streamView.widgetToolOpened) return;
    if (_gameProfile.edgeSwipeSwitchesMode) {   // per-game: the swipe is the corner
        [self modeSwitch_tapped];
        return;
    }
    // Un-parking is the swipe's job when the OSC was visible underneath;
    // if it was hidden as well, the swipe goes on to reveal it.
    if ([self agent_endSuspensionForUserAction] && !_oscHidden) return;
    [self setOscHidden:!_oscHidden];
}

// Mode button tap: AUTO -> GAME -> DESK -> AUTO. An override lasts until the
// user cycles back to AUTO or the detector sees the real desktop (taskbar);
// see letterboxDetector:didChangeContentClass:. Choosing AUTO hands visibility
// back to the detector as well.
- (void)cycleOscHideMode {
    if (self->_streamView.widgetToolOpened) return;
    switch (_oscModeOverride) {
        case OscHideModeAuto: _oscModeOverride = OscHideModeGame; break;
        case OscHideModeGame: _oscModeOverride = OscHideModeDesk; break;
        case OscHideModeDesk: _oscModeOverride = OscHideModeAuto; break;
    }
    if (_oscModeOverride == OscHideModeAuto && [self osc_autoActive]) {
        _oscManualVisibility = NO;
        if (_oscDetectedContent != StreamContentClassUnknown) {
            _oscHidden = [self osc_hiddenForContent:_oscDetectedContent];
        }
    } else if (_oscModeOverride == OscHideModeAuto) {
        // No verdict source: AUTO means GAME, with the saved visibility.
        _oscManualVisibility = NO;
        _oscHidden = [self osc_savedGameHidden];
    }
    [self osc_applyPresentation];
}

// Per-stream setup, from connectionStarted (main queue): the renderer exists and
// the view has its final bounds by then. reConfigStreamViewRealtime also runs
// mid-stream (settings sheet closed), so it must NOT reset this state.
- (void)osc_configureForStream {
    _oscAwaitingStream = NO;
    _oscModeOverride = OscHideModeAuto;
    _oscManualVisibility = NO;
    _oscDetectedContent = StreamContentClassUnknown;
    _snapRatioOverride = SnapRatioOverrideNone;
    _snapDetectedFits = NO;
    _detectorFits = NO;
    _layoutFullSlotActive = NO;   // a stream starts on the orientation's own layout
    _layoutToken++;

    CGFloat streamAspect = (_streamConfig.height > 0) ? (CGFloat)_streamConfig.width / (CGFloat)_streamConfig.height : 0;
    self->_streamMan.videoRenderer.letterboxDetector.delegate = self;
    [self osc_updateAutoDetectApplicabilityForStreamAspect:streamAspect];
    [self hostAgent_startForHost:_streamConfig.host];
    __weak typeof(self) weakSelf = self;
    self->_streamView.pencilContactBegan = ^{ [weakSelf pencil_contactBegan]; };
    [[NSNotificationCenter defaultCenter] removeObserver:self name:GameAspectMemoryDidClearNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(aspect_memoryCleared:)
                                                 name:GameAspectMemoryDidClearNotification object:nil];
    self->_streamView.blockStreamTouchesWhileOscActive = VoidStreamTouchBlockEnabled();

    if (_oscAutoDetectApplicable) {
        // Desktop until the detector says game: touch drives the mouse from the
        // first frame, and the OSC appears by itself once a game comes up.
        _oscHidden = YES;
    } else {
        _oscHidden = [self osc_savedGameHidden];
    }
    [self osc_applyPresentation];
}

// Auto needs (a) decoded frames to look at and (b) a host display shaped like
// the screen. Re-evaluated on every stream aspect change, see
// handleStreamAspectRatioChanged:.
- (void)osc_updateAutoDetectApplicabilityForStreamAspect:(CGFloat)streamAspect {
    VideoDecoderRenderer *renderer = self->_streamMan.videoRenderer;
    CGSize bounds = self.view.bounds.size;
    CGFloat screenAspect = (bounds.height > 0) ? bounds.width / bounds.height : 0;
    BOOL applicable = renderer.providesDecodedFrames
        && streamAspect > 0 && screenAspect > 0
        && fabs(streamAspect - screenAspect) < 0.04;
    _oscAutoDetectApplicable = applicable;
    [renderer.letterboxDetector reset];
    renderer.letterboxDetector.enabled = applicable;
    _detectorFits = NO;          // the reset detector has no fit verdict yet
    _learn169Token++;            // and a pending 16:9 learn must not rest on the old one
    Log(LOG_I, @"OSC auto hide-mode %@ (stream %.3f vs screen %.3f, decoded frames %d)",
        applicable ? @"enabled" : @"unavailable", streamAspect, screenAspect, renderer.providesDecodedFrames);
}

// Rotation / split view changes the screen aspect under a live stream. Only
// a change of the applicable flag is acted on, so a same-orientation relayout
// doesn't throw the detector's verdict away.
- (void)osc_reevaluateAutoDetectApplicabilityAfterLayout {
    if (!_hasConnectionStarted) return;
    VideoDecoderRenderer *renderer = self->_streamMan.videoRenderer;
    // The decoded aspect, not StreamView's: reConfig re-seeds that one from the
    // configured size and would hide a host resolution change.
    CGFloat streamAspect = renderer.streamAspectRatio > 0 ? renderer.streamAspectRatio : _streamView.streamAspectRatio;
    CGSize bounds = self.view.bounds.size;
    CGFloat screenAspect = (bounds.height > 0) ? bounds.width / bounds.height : 0;
    BOOL applicable = renderer.providesDecodedFrames
        && streamAspect > 0 && screenAspect > 0
        && fabs(streamAspect - screenAspect) < 0.04;
    if (applicable == _oscAutoDetectApplicable) return;
    [self osc_updateAutoDetectApplicabilityForStreamAspect:streamAspect];
    _oscDetectedContent = StreamContentClassUnknown;
    _snapDetectedFits = NO;
    _snapRatioOverride = SnapRatioOverrideNone;
    _oscModeOverride = OscHideModeAuto;
    _oscManualVisibility = NO;
    [self layout_update];                    // Unknown content: back to the orientation's layout
    if (!applicable) {
        // Back on a non-matching screen: GAME by default, with the saved choice.
        _oscHidden = [self osc_savedGameHidden];
    }
    if (!self->_streamView.widgetToolOpened) [self osc_applyPresentation];
    // The caller applies the snap layout right after this.
}

#pragma mark StreamLetterboxDetectorDelegate

static NSString *OscContentClassName(StreamContentClass c) {
    switch (c) {
        case StreamContentClassGame: return @"game";
        case StreamContentClassDesktop: return @"desktop";
        case StreamContentClassAmbiguous: return @"ambiguous";
        default: return @"unknown";
    }
}

- (void)letterboxDetector:(StreamLetterboxDetector *)detector
    didChangeContentClass:(StreamContentClass)contentClass
          fitsSixteenNine:(BOOL)fitsSixteenNine {
    if (detector != self->_streamMan.videoRenderer.letterboxDetector) return; // stale session
    // While the host agent is live it owns the class; the detector still
    // supplies the 16:9 fit (bars are the only way to know where to snap).
    _detectorFits = fitsSixteenNine;
    [self aspect_fitsChanged];
    if (_hostAgentLive) {
        BOOL fits = (_oscDetectedContent == StreamContentClassGame) ? [self aspect_resolvedFits:fitsSixteenNine] : NO;
        [self osc_applyContentClass:_oscDetectedContent fits:fits source:@"detector(fit only)"];
    } else {
        [self osc_applyContentClass:contentClass fits:fitsSixteenNine source:@"detector"];
    }
}

- (void)osc_applyContentClass:(StreamContentClass)contentClass fits:(BOOL)fitsSixteenNine source:(NSString *)source {
    StreamContentClass previous = _oscDetectedContent;
    BOOL oscWasOut = _oscHidden || _oscAwaitingStream;   // for layout_update: switch unseen if it was out before this change
    BOOL classChanged = (contentClass != previous);
    BOOL fitChanged = (fitsSixteenNine != _snapDetectedFits);
    _oscDetectedContent = contentClass;
    _snapDetectedFits = fitsSixteenNine;
    if (classChanged) {
        // Only a taskbar-confirmed desktop proves the scene really changed. A
        // game that fills the display reads as "ambiguous", and it flips to
        // "game" and back whenever letterbox-like black appears (cutscenes,
        // loading screens), so those flips must not undo what the user set:
        //   -> desktop:            real change; drop the mode override and any
        //                          manual visibility, put the OSC away.
        //   from desktop/unknown:  real change too (a game just started):
        //                          visibility follows the content; an override
        //                          chosen on the desktop was chosen for this
        //                          and only keeps its hide flavour.
        //   game <-> ambiguous:    possibly a flap; auto applies only while
        //                          nothing manual is in force.
        BOOL confirmedDesktop = (contentClass == StreamContentClassDesktop);
        BOOL realChange = confirmedDesktop
            || previous == StreamContentClassDesktop || previous == StreamContentClassUnknown;
        if (confirmedDesktop) _oscModeOverride = OscHideModeAuto;
        if (realChange) _oscManualVisibility = NO;
        BOOL manual = !realChange && ((_oscModeOverride != OscHideModeAuto) || _oscManualVisibility);
        // Game -> the saved game visibility; otherwise put it away so touch drives the mouse.
        if (!manual) _oscHidden = [self osc_hiddenForContent:contentClass];
        Log(LOG_I, @"OSC auto hide-mode [%@]: content %@ -> %@, fits 16:9 %d, %@",
            source, OscContentClassName(previous), OscContentClassName(contentClass), fitsSixteenNine,
            manual ? @"manual settings kept" : @"applied");
    }
    if (fitChanged) {
        _snapRatioOverride = SnapRatioOverrideNone;
    }
    if (classChanged) [self backdrop_updateRegions]; // pause over letterbox bars
    if (classChanged) [self audio_update];   // audio follows the mode even while the layout editor is open
    // Never yank widgets out from under the layout editor; the state is kept and
    // applied by the next user action / reConfig.
    if (self->_streamView.widgetToolOpened) return;
    if (fitChanged || classChanged) [self layout_updateOutOfSight:oscWasOut];   // before the OSC comes up, so it comes up in the right layout
    if (classChanged) [self osc_applyPresentation];
    else if (fitChanged) { [self updateSnapRatioButton]; [self layoutTimeBatteryCountdownDisplay]; }
    if (fitChanged || classChanged) [self applySnapToTopAnimated:YES];
}

#pragma mark Per-game screen ratio (GameAspectMemory)

// While the agent names the game on top, the 16:9 snap follows what is known
// about that process before the bars of the moment: the user's ratio choice,
// then a 16:9 display mode (exclusive fullscreen), then "draws over the whole
// display" learned from sustained content in the bar area. A full-display
// game's cutscene bars then leave the picture where it is.

// _hostGameProcess is only set while the agent says game; it is updated before
// the class is applied, so this holds on the very report that starts a game.
- (BOOL)aspect_hasGameProcess {
    return _hostAgentLive && _hostGameProcess.length > 0;
}

- (BOOL)aspect_resolvedFits:(BOOL)detectorFits {
    if (![self aspect_hasGameProcess]) return detectorFits;
    GameAspectMemory *memory = [GameAspectMemory shared];
    NSNumber *manual = [memory manualFitsForProcess:_hostGameProcess];
    if (manual) return manual.boolValue;
    if (_hostGameExclusive169) return YES;
    if ([memory isLearnedFullForProcess:_hostGameProcess]) return NO;
    if ([memory isLearnedSixteenNineForProcess:_hostGameProcess]) return YES;
    return detectorFits;
}

// Learning 16:9 the other way round: a covering, foreground game whose
// picture stayed inside the 16:9 region for this long is snapped from its
// first frame next time, and its own letterbox flaps no longer move it. A
// full-display game's long cutscene can pass this too, which is why the
// memory drops it on the first content seen in the bar area (within 5 s of
// gameplay) and learned-full outranks it.
static const NSTimeInterval kLearn169Hold = 30.0;

- (void)aspect_fitsChanged {
    _learn169Token++;
    if (!_detectorFits || ![self aspect_hasGameProcess] || !_hostGameForeground || !_hostGameCovers) return;
    if (_hostGameExclusive169) return;
    GameAspectMemory *memory = [GameAspectMemory shared];
    if ([memory isLearnedSixteenNineForProcess:_hostGameProcess] || [memory isLearnedFullForProcess:_hostGameProcess]) return;
    NSUInteger token = _learn169Token;
    NSString *process = _hostGameProcess;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kLearn169Hold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token != self->_learn169Token || !self->_detectorFits || !self->_oscAutoDetectApplicable) return;
        if (![process isEqualToString:self->_hostGameProcess] || !self->_hostGameForeground || !self->_hostGameCovers) return;
        [[GameAspectMemory shared] setLearnedSixteenNineForProcess:process];
        Log(LOG_I, @"[Aspect] %@: fit 16:9 for %.0fs -> learned as 16:9", process, kLearn169Hold);
    });
}

// Full-display game: the snap's own verdict (class game, picture not inside
// the 16:9 region), so chrome, layout slot and snap always agree.
- (BOOL)osc_fullDisplayGame {
    return _oscDetectedContent == StreamContentClassGame && !_snapDetectedFits;
}

// Is the current fit backed by memory (manual, display mode, learned)
// rather than by the detector's live reading?
- (BOOL)aspect_fitsSettled {
    if (![self aspect_hasGameProcess]) return NO;
    GameAspectMemory *memory = [GameAspectMemory shared];
    return [memory manualFitsForProcess:_hostGameProcess] != nil
        || _hostGameExclusive169
        || [memory isLearnedFullForProcess:_hostGameProcess]
        || [memory isLearnedSixteenNineForProcess:_hostGameProcess];
}

#pragma mark Layout slot (16:9 vs full-display game)

// Switching layouts rebuilds the OSC, so it happens at once only when the
// OSC is out of sight or the ratio is known for sure; a detector-only
// verdict has to hold for a while, and a finger on the OSC defers it.
static const NSTimeInterval kLayoutSwitchHold = 2.0;
static const NSTimeInterval kLayoutSwitchFingerRetry = 0.5;

- (void)layout_update {
    [self layout_updateOutOfSight:(_oscHidden || _oscAwaitingStream)];
}

- (void)layout_updateOutOfSight:(BOOL)outOfSight {
    BOOL want = [self osc_fullDisplayGame];
    _layoutToken++;
    if (want == _layoutFullSlotActive) return;
    if (outOfSight || [self aspect_fitsSettled]) {
        [self layout_applyFullSlot:want];
        return;
    }
    NSUInteger token = _layoutToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kLayoutSwitchHold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token != self->_layoutToken) return;
        [self layout_applyFullSlot:want];
    });
}

- (void)layout_applyFullSlot:(BOOL)full {
    if (self->_streamView.widgetToolOpened) return;   // picked up by the next content change
    if ([OnScreenControls touchAddrsCapturedByOnScreenControls].count > 0
        || [OnScreenWidgetView anyWidgetHasActiveInputIn:self->_streamView.streamFrameTopLayerView]) {
        NSUInteger token = _layoutToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kLayoutSwitchFingerRetry * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (token != self->_layoutToken) return;
            [self layout_applyFullSlot:full];
        });
        return;
    }
    _layoutFullSlotActive = full;
    Log(LOG_I, @"[Layout] slot -> %@", full ? @"landscape full-display game" : @"orientation default");
    [self osc_applyLockForCurrentOrientationInStreamingIfNeeded];
}

- (void)aspect_memoryCleared:(NSNotification *)note {
    if (!_hasConnectionStarted) return;
    BOOL fits = (_oscDetectedContent == StreamContentClassGame) ? [self aspect_resolvedFits:_detectorFits] : NO;
    Log(LOG_I, @"[Aspect] memory cleared, ratio re-resolved (fits 16:9 %d)", fits);
    [self osc_applyContentClass:_oscDetectedContent fits:fits source:@"aspect cleared"];
}

// Returns YES when the game on top (or its 16:9 display mode) changed.
- (BOOL)aspect_noteHostState:(HostState *)state {
    NSString *process = (state.game && state.process.length > 0) ? state.process.lowercaseString : nil;
    BOOL exclusive169 = NO;
    if (process && state.topCoversDisplay && state.topClientWidth > 0 && state.topClientHeight > 0) {
        double aspect = (double)state.topClientWidth / (double)state.topClientHeight;
        exclusive169 = fabs(aspect - 16.0 / 9.0) < 0.02;
    }
    BOOL foreground = process && state.topForeground;
    BOOL covers = process && state.topCoversDisplay;
    BOOL changed = !((process == _hostGameProcess) || [process isEqualToString:_hostGameProcess])
        || exclusive169 != _hostGameExclusive169;
    // Focus and window-size changes don't change the resolved ratio, but they
    // restart the settle time: evidence spanning one of them proves nothing.
    BOOL settled = !(changed || foreground != _hostGameForeground || covers != _hostGameCovers);
    if (!settled) _hostGameSince = CACurrentMediaTime();
    _hostGameForeground = foreground;
    _hostGameCovers = covers;
    if (changed) {
        _hostGameProcess = process;
        _hostGameExclusive169 = exclusive169;
        // A session-wide ratio tap belongs to what was on screen then, not to
        // the next game (whose own remembered choice must win).
        _snapRatioOverride = SnapRatioOverrideNone;
    }
    if (!settled) [self aspect_fitsChanged];   // the 16:9 hold restarts with the new game / focus / size
    return changed;
}

- (void)letterboxDetector:(StreamLetterboxDetector *)detector didSeeContentInBarsSince:(CFTimeInterval)since {
    if (detector != self->_streamMan.videoRenderer.letterboxDetector) return;
    NSString *process = _hostGameProcess;
    NSString *skip = nil;
    if (![self aspect_hasGameProcess]) skip = @"no game from the agent";
    else if (!_hostGameForeground) skip = @"game not in the foreground";
    else if (!_hostGameCovers) skip = @"game window does not cover the display";
    else if (_hostGameExclusive169) skip = @"16:9 display mode";
    else if (since < _hostGameSince + 3.0) skip = @"too close to a window switch";
    if (skip) {
        Log(LOG_I, @"[Aspect] content in the bar area ignored: %@", skip);
        // The detector reports a stretch once. If the content is still there
        // in a few seconds the reason may be gone (the game settled, came to
        // the front): have it measured and reported afresh.
        [detector restartBarContentStretch];
        return;
    }
    NSUInteger count = 0;
    BOOL was169 = [[GameAspectMemory shared] isLearnedSixteenNineForProcess:process];
    BOOL learned = [[GameAspectMemory shared] recordContentInBarsForProcess:process count:&count];
    if (was169) Log(LOG_I, @"[Aspect] %@: content in the bar area, learned 16:9 dropped", process);
    Log(LOG_I, @"[Aspect] %@: content in the bar area, sighting %lu%@", process, (unsigned long)count,
        learned ? @" -> learned as full-display" : @"");
    if (learned || was169) {
        [self osc_applyContentClass:_oscDetectedContent fits:[self aspect_resolvedFits:_detectorFits] source:@"aspect learned"];
    }
}

#pragma mark Host agent (HostStateClientDelegate)

// The agent (utilities/pc/voidlink-host-agent) reports game/desk from the
// window on top of the streamed display. Its desktop is always confirmed, so
// it never says "ambiguous"; its game needs no bars, which is what the pixel
// detector cannot tell from a taskbar-less desktop.
- (void)hostAgent_startForHost:(NSString *)host {
    [self hostAgent_stop];
    if (host.length == 0) return;
    _hostStateClient = [[HostStateClient alloc] initWithHost:host port:HostStateClientDefaultPort];
    _hostStateClient.delegate = self;
    [_hostStateClient start];
}

- (BOOL)requestHostTouchKeyboardToggle {
    // Desktop only: in a game the double tap is far too easy to hit by
    // accident, and there is nothing to type into anyway. Report handled so
    // the caller does not fall back to the Win+Ctrl+O keystroke either.
    if ([self osc_effectiveHideMode] == OscHideModeGame) {
        Log(LOG_I, @"[HostAgent] touch keyboard toggle ignored: game mode");
        return YES;
    }
    if (!_hostStateClient || !_hostAgentLive) {
        Log(LOG_I, @"[HostAgent] touch keyboard toggle requested with no live agent");
        return NO;
    }
    [_hostStateClient sendCommand:@"toggle_touch_keyboard"];
    return YES;
}

// A link taking part in auto-pause (it sent "active" or "away") closes with a
// final "away" that goes out before the close: the agent then acts at once
// instead of after its grace for a dropped link, and an "away" queued just
// before (didEnterBackground followed by an immediate stop) is flushed too.
- (void)hostAgent_stop {
    _hostStateClient.delegate = nil;
    BOOL participating = _emuSessionSent && ![_emuSessionSent isEqualToString:@"off"];
    if (_hostAgentLive && participating) {
        Log(LOG_I, @"[HostAgent] session -> away (closing the link)");
        [_hostStateClient stopAfterSendingCommand:@"session" arguments:@{@"state": @"away"}];
    } else {
        [_hostStateClient stop];
    }
    _hostStateClient = nil;
    _hostAgentLive = NO;
    _emuSessionSent = nil;
    _audioRouteSent = nil;                   // the agent restores the PC's device when we disconnect
    [self audio_forgetHost];
    _nudgeGeneration++;                      // stream stop: nothing queued may reach the host
    [self aspect_noteHostState:nil];
    [self profile_noteHostProcess:nil];
    [self agent_noteTransientDesk:NO reason:nil];
}

- (StreamContentClass)hostAgent_classForState:(HostState *)state {
    return state.game ? StreamContentClassGame : StreamContentClassDesktop;
}

- (void)hostStateClient:(HostStateClient *)client didReceiveState:(HostState *)state {
    if (client != _hostStateClient || !_hostAgentLive) return;
    [self audio_noteAgentRoute:state.audioRoute];
    if (!state.transientDesk) [self audio_noteHostGame:state.game process:state.process];
    [self audio_update];   // the top process may have changed (manual GAME is per process); deduped
    [self profile_noteHostProcess:state.process];
    [self agent_noteTransientDesk:state.transientDesk reason:state.reason];
    BOOL gameChanged = [self aspect_noteHostState:state]; // no game on top while transient: no ratio learning
    if (state.transientDesk) return;        // parked, not a change of scene
    StreamContentClass cls = [self hostAgent_classForState:state];
    if (cls == _oscDetectedContent && !gameChanged) return; // heartbeat
    Log(LOG_I, @"[HostAgent] %@: %@ (%@) taskbar=%d primary=%d fg=%d client=%ldx%ld", state.mode, state.process ?: @"-",
        state.title ?: @"", state.taskbarOnDisplay, state.displayPrimary, state.topForeground,
        (long)state.topClientWidth, (long)state.topClientHeight);
    BOOL fits = (cls == StreamContentClassGame) ? [self aspect_resolvedFits:_detectorFits] : NO;
    [self osc_applyContentClass:cls fits:fits source:@"agent"];
}

// "Pause Emulator When Away": tell the agent whether the user is in the
// stream. The user is back ("active") with the app in the foreground (active
// or merely inactive, e.g. Control Center) and a live stream connection. The
// agent resumes the emulator on "active" — but an emulator woken before this
// connection's virtual pad exists (or right before a dirty-session reattach
// replugs it) shows "controller not connected". So "active" goes out in two
// steps: "resume":false as soon as the user is back (the agent counts them
// present: input from the stream is theirs, not someone at the PC, and the
// come-back is decided), then "resume":true once ControllerSupport reports
// this connection's gamepads ready (every presented pad announced, no reattach
// pending, PnP settle passed), which releases the held resume. An older agent
// ignores "resume" and resumes at the first "active", as before.
// Background (home screen, lock) or no stream (error alert, self-heal
// reconnect) is "away"; closing the link sends a final "away" from
// hostAgent_stop. Turning the setting off sends "off" once so the agent
// forgets this client; off from the start, nothing.
- (void)emu_syncSession {
    if (!_hostStateClient || !_hostAgentLive) return;
    NSString *want;
    if (HostAgentEmulatorAutoPauseEnabled()) {
        BOOL background = [UIApplication sharedApplication].applicationState == UIApplicationStateBackground;
        if (background || !_streamSessionConnectionLive) {
            want = @"away";
        } else {
            want = _streamGamepadsReady ? @"active" : @"active-hold";
        }
    } else {
        want = (_emuSessionSent && ![_emuSessionSent isEqualToString:@"off"]) ? @"off" : nil;
    }
    if (!want || [want isEqualToString:_emuSessionSent]) return;
    NSDictionary *arguments;
    if ([want isEqualToString:@"active-hold"]) {
        Log(LOG_I, @"[HostAgent] session -> active, resume held until the gamepads are ready");
        arguments = @{@"state": @"active", @"resume": @NO};
    } else if ([want isEqualToString:@"active"]) {
        Log(LOG_I, @"[HostAgent] gamepads ready -> session active (resume)");
        arguments = @{@"state": @"active", @"resume": @YES};
    } else {
        Log(LOG_I, @"[HostAgent] session -> %@", want);
        arguments = @{@"state": want};
    }
    [_hostStateClient sendCommand:@"session" arguments:arguments];
    _emuSessionSent = want;
}

- (void)emu_autoPauseSettingChanged:(NSNotification *)notification {
    [self emu_syncSession];
}

- (void)hostStateClient:(HostStateClient *)client liveChanged:(BOOL)live {
    if (client != _hostStateClient) return;
    _hostAgentLive = live;
    _emuSessionSent = nil;   // a new link is a new client on the agent side
    if (live) [self emu_syncSession];
    _audioRouteSent = nil;   // a new link is a new owner on the agent side: resend
    _audioRetryCount = 0;
    [self audio_forgetHost];
    if (live && client.lastState && !client.lastState.transientDesk) {
        [self audio_noteHostGame:client.lastState.game process:client.lastState.process];
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self audio_update]; });
    [self aspect_noteHostState:live ? client.lastState : nil];
    [self profile_noteHostProcess:live ? client.lastState.process : nil];
    if (live) {
        HostState *state = client.lastState;
        if (!state) return;
        [self agent_noteTransientDesk:state.transientDesk reason:state.reason];
        if (state.transientDesk) {
            [self osc_applyPresentation];
            return;
        }
        StreamContentClass cls = [self hostAgent_classForState:state];
        Log(LOG_I, @"[HostAgent] live, %@: %@", state.mode, state.process ?: @"-");
        BOOL fits = (cls == StreamContentClassGame) ? [self aspect_resolvedFits:_detectorFits] : NO;
        [self osc_applyContentClass:cls fits:fits source:@"agent"];
        [self osc_applyPresentation]; // auto may have just become available
        return;
    }
    [self agent_noteTransientDesk:NO reason:nil];
    // Back to the pixel detector's own view of the content, if it has one.
    StreamLetterboxDetector *detector = self->_streamMan.videoRenderer.letterboxDetector;
    StreamContentClass cls = _oscAutoDetectApplicable ? detector.currentContentClass : StreamContentClassUnknown;
    Log(LOG_I, @"[HostAgent] stale, falling back to %@", OscContentClassName(cls));
    if (cls != StreamContentClassUnknown) {
        [self osc_applyContentClass:cls fits:detector.currentFitsSixteenNine source:@"detector(fallback)"];
    } else if (_oscModeOverride == OscHideModeAuto && ![self osc_autoActive]) {
        // The agent was the only verdict source: AUTO falls back to GAME, so
        // whatever its last desk verdict set gives way to the saved game choice.
        _oscDetectedContent = StreamContentClassUnknown;
        _oscManualVisibility = NO;
        _oscHidden = [self osc_savedGameHidden];
    }
    [self osc_applyPresentation];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    [self stream_publishOrientationLockAndRefresh];
    
    _deviceWindow = self.view.window;
    if (@available(iOS 13.0, *)) {
        UIScreen *currentScreen = self.view.window.windowScene.screen;
        if (UIScreen.screens.count > 1 && [self isAirPlayEnabled] && currentScreen == UIScreen.mainScreen) {
            [SceneDelegate setExternalDisplayRenderView:self->_streamVideoRenderView];
        }
        else {
            /*
             _settings.externalDisplayMode.intValue:
             0 - stage manager
             1 - airplay
             2 - disabled
             */
            dispatch_async(dispatch_get_main_queue(), ^{
                [self->_streamView insertSubview:self->_streamVideoRenderView atIndex:0];
            });
        }
    } else {
        [self->_streamView insertSubview:self->_streamVideoRenderView atIndex:0];
        // Fallback on earlier versions
    }

    self->_streamView.originalFrame = self->_streamView.frame;
    [self updateSnapRatioButton];

    // check to see if external screen is connected/disconnected

    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(extScreenDidConnect:)
                                                 name: UIScreenDidConnectNotification
                                               object: nil];

    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(extScreenDidDisconnect:)
                                                 name: UIScreenDidDisconnectNotification
                                               object: nil];
   
#if !TARGET_OS_TV
    [[self revealViewController] setPrimaryViewController:self];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(reConfigStreamViewRealtime) // reconfig streamview when settings view is closed in stream view
                                                 name:@"SettingsViewClosedNotification"
                                               object:nil];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(disconnectRemoteSession) //quit session when exit button is press in setting view during streaming
                                                 name:@"SessionDisconnectedBySettingsMenuNotification"
                                               object:nil];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(expandSettingsView) // //force expand settings view to update resolution table, and all setting includes current fullscreen resolution will be updated.
                                                 name:@"SettingsOverlayButtonPressedNotification"
                                               object:nil];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(presentToolboxViewController) // open command manager via on-screen widget
                                                 name:@"CommandManagerOverlayButtonPressedNotification"
                                               object:nil];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillShow:)
                                                 name:UIKeyboardWillShowNotification
                                               object:nil];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillHide)
                                                 name:UIKeyboardWillHideNotification
                                               object:nil];

    #endif
}

#if TARGET_OS_TV
- (void)controllerPauseButtonPressed:(id)sender { }
- (void)controllerPauseButtonDoublePressed:(id)sender {
    Log(LOG_I, @"Menu double-pressed -- backing out of stream");
    [self returnToMainFrame];
}
- (void)controllerPlayPauseButtonPressed:(id)sender {
    Log(LOG_I, @"Play/Pause button pressed -- backing out of stream");
    [self returnToMainFrame];
}
#endif

- (void)popFirstStreamingTip {
    // 初始化倒计时秒数
    __block NSInteger remainingSeconds = 16;

    BOOL settingsOnRight = [StreamGestureBindings triggerForAction:StreamGestureActionSettings] == StreamGestureTriggerRightEdge;
    NSString* settingsEdgeSide = !settingsOnRight ? [LocalizationHelper localizedStringForKey:@"left"] : [LocalizationHelper localizedStringForKey:@"right"];
    NSString* cmdToolEdgeSide = !settingsOnRight ? [LocalizationHelper localizedStringForKey:@"right"] : [LocalizationHelper localizedStringForKey:@"left"];
    uint8_t slideDist = (uint8_t)(_settings.slideToSettingsDistance.floatValue * 100);
    // 创建弹窗
    
    NSString* tipText = [LocalizationHelper localizedStringForKey:@"firstLaunchTip", settingsEdgeSide, slideDist, cmdToolEdgeSide, slideDist];
    
    UIAlertController *tipsAlertController = [UIAlertController alertControllerWithTitle: [LocalizationHelper localizedStringForKey:@"First Launch Tips"] message: [LocalizationHelper localizedStringForKey:@"%@", tipText] preferredStyle:UIAlertControllerStyleAlert];

    
    NSMutableParagraphStyle *paragraphStyle = [[NSMutableParagraphStyle alloc] init];
    paragraphStyle.alignment = NSTextAlignmentLeft;

    NSDictionary *attributes = @{
        NSParagraphStyleAttributeName: paragraphStyle,
        NSFontAttributeName: [UIFont systemFontOfSize:14]
    };

    NSAttributedString *attributedMessage = [[NSAttributedString alloc] initWithString:tipText
                                                                             attributes:attributes];

    // 使用 KVC 设置 attributedMessage（注意审核风险）
    [tipsAlertController setValue:attributedMessage forKey:@"attributedMessage"];

    // 添加确认按钮（初始禁用）
    UIAlertAction *confirmAction = [UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Got it! (15)"]
                                                           style:UIAlertActionStyleDefault
                                                         handler:^(UIAlertAction * _Nonnull action) {
    }];
    confirmAction.enabled = NO;
    [tipsAlertController addAction:confirmAction];

    // 显示弹窗
    [self presentViewController:tipsAlertController animated:YES completion:nil];

    // 使用dispatch_source_t实现精确倒计时
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 1.0 * NSEC_PER_SEC, 0.1 * NSEC_PER_SEC);

    dispatch_source_set_event_handler(timer, ^{
        remainingSeconds--;

        if (remainingSeconds <= 0) {
            // 倒计时结束
            dispatch_source_cancel(timer);
            // 启用确认按钮
            confirmAction.enabled = YES;
            [confirmAction setValue:[LocalizationHelper localizedStringForKey:@"Got it!"] forKey:@"title"];
        } else {
            // 更新按钮标题和消息
            [confirmAction setValue:[NSString stringWithFormat:[LocalizationHelper localizedStringForKey:@"Got it! (%ld)", remainingSeconds], (long)remainingSeconds] forKey:@"title"];
        }
    });

    dispatch_resume(timer);

}


- (void)viewDidLoad
{
    viewJustLoaded = true;
    viewIsBeingResized = false;
    [super viewDidLoad];

    // The OSC reference dots map their positions into the decoded frame to
    // read its brightness (StreamLumaProbe).
    __weak typeof(self) weakSelfForAnchor = self;
    [OSCAnchorOverlay setVideoRectProvider:^CGRect{
        __strong typeof(weakSelfForAnchor) strongSelf = weakSelfForAnchor;
        return strongSelf ? [strongSelf backdrop_videoRectInView] : CGRectNull;
    }];

    [self.navigationController setNavigationBarHidden:YES animated:YES];
    
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    
    _settings = [[[DataManager alloc] init] getSettings];  //StreamFrameViewController retrieve the settings here.
    
    _stageLabel = [[UILabel alloc] init];
    [_stageLabel setUserInteractionEnabled:NO];
    // [_stageLabel setText:[NSString stringWithFormat:@"Starting %@...", self.streamConfig.appName]];
    [_stageLabel setText: [LocalizationHelper localizedStringForKey:@"Connecting..."]];
    [_stageLabel sizeToFit];
    _stageLabel.textAlignment = NSTextAlignmentCenter;
    _stageLabel.textColor = [UIColor whiteColor];
    _stageLabel.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2);
    
    _spinner = [[UIActivityIndicatorView alloc] init];
    [_spinner setUserInteractionEnabled:NO];
#if TARGET_OS_TV
    [_spinner setActivityIndicatorViewStyle:UIActivityIndicatorViewStyleWhiteLarge];
#else
    [_spinner setActivityIndicatorViewStyle:UIActivityIndicatorViewStyleWhite];
#endif
    [_spinner sizeToFit];
    [_spinner startAnimating];
    _spinner.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2 - _stageLabel.frame.size.height - _spinner.frame.size.height);
    
    _controllerSupport = [[ControllerSupport alloc] initWithConfig:self.streamConfig delegate:self];
    _inactivityTimer = nil;
    _hasConnectionStarted = NO;
    _reconnectTimer = nil;
    _reconnectElapsedSeconds = 0;
    _reconnectProbeTick = 0;
    _bgGracefulStopTask = UIBackgroundTaskInvalid;
    _bgStopEpoch = 0;

    _streamView = [[StreamView alloc] initWithFrame:self.view.frame];
    // Start with the OSC off: connectionStarted -> osc_configureForStream picks
    // the real state. Otherwise the widgets built during viewDidLoad show up
    // for a moment before auto mode hides them again.
    _oscHidden = YES;
    _oscAwaitingStream = YES;
    [_streamView setOscPresentation:OscPresentationOff];
    [self stream_publishOrientationLockAndRefresh];
    
    toolBoxViewController = [[ToolboxViewController alloc] init];
    toolBoxViewController.specialEntryDelegate = self;

    _isRestoringFromPiP = NO;

    /*
     _settings.externalDisplayMode.intValue:
     0 - stage manager
     1 - airplay
     */
    // A separate render view is always created to support external displays.
    _streamVideoRenderView = (StreamView*)[[UIView alloc] initWithFrame:self.view.frame];
    _streamVideoRenderView.bounds = _streamView.bounds;
    _streamVideoRenderView.userInteractionEnabled = false;
    
    //[_streamView setupStreamView:_controllerSupport interactionDelegate:self config:self.streamConfig];
    
    // 在初始化OSC之前先应用方向锁定，避免显示旧布局
    [self osc_applyLockForCurrentOrientation];
    
    [self reConfigStreamViewRealtime]; // call this method again to make sure all gestures are configured & added to the superview(self.view), including the gestures added from inside the streamview.
    
    if([self isFirstStreaming]) [self popFirstStreamingTip];

#if TARGET_OS_TV
    if (!_menuTapGestureRecognizer || !_menuDoubleTapGestureRecognizer || !_playPauseTapGestureRecognizer) {
        _menuTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPauseButtonPressed:)];
        _menuTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypeMenu)];

        _playPauseTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPlayPauseButtonPressed:)];
        _playPauseTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypePlayPause)];
        
        _menuDoubleTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPauseButtonDoublePressed:)];
        _menuDoubleTapGestureRecognizer.numberOfTapsRequired = 2;
        [_menuTapGestureRecognizer requireGestureRecognizerToFail:_menuDoubleTapGestureRecognizer];
        _menuDoubleTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypeMenu)];
    }
    
    [self.view addGestureRecognizer:_menuTapGestureRecognizer];
    [self.view addGestureRecognizer:_menuDoubleTapGestureRecognizer];
    [self.view addGestureRecognizer:_playPauseTapGestureRecognizer];

#else
    //[self configSwipeGestures]; // swipe & exit gesture configured here
    //[self configOscLayoutTool];
#endif
    
    _tipLabel = [[UILabel alloc] init];
    [_tipLabel setUserInteractionEnabled:NO];
    
#if TARGET_OS_TV
    [_tipLabel setText:@"Tip: Tap the Play/Pause button on the Apple TV Remote to disconnect from your PC"];
#else
    // [_tipLabel setText:[LocalizationHelper localizedStringForKey:@"Tip: Swipe from screen edge to a certiain distance (configured by Swipe & Exit settings) to disconnect from your PC"]];
#endif
    
    [_tipLabel sizeToFit];
    _tipLabel.textColor = [UIColor whiteColor];
    _tipLabel.textAlignment = NSTextAlignmentCenter;
    _tipLabel.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height * 0.9);
    
    [self startStreamOrEnterSelfHealIfOffline];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationWillResignActive:)
                                                 name:UIApplicationWillResignActiveNotification
                                               object:nil];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector: @selector(applicationDidBecomeActive:)
                                                 name: UIApplicationDidBecomeActiveNotification
                                               object: nil];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector: @selector(applicationDidEnterBackground:)
                                                 name: UIApplicationDidEnterBackgroundNotification
                                               object: nil];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(oscLayoutClosed)
                                                 name:@"OscLayoutCloseNotification"
                                               object:nil];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(emu_autoPauseSettingChanged:)
                                                 name:HostAgentEmulatorAutoPauseDidChangeNotification
                                               object:nil];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleStreamAspectRatioChanged:)
                                                 name:@"StreamAspectRatioChanged"
                                               object:nil];

#if 0
    // FIXME: This doesn't work reliably on iPad for some reason. Showing and hiding the keyboard
    // several times in a row will not correctly restore the state of the UIScrollView.
    // TrueZhuanJia: Already fixed by my refactored keyboard toggle gesture recognizer, and the keyboardWillShow/Hide method in StreamView.m
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(keyboardWillShow:)
                                                 name: UIKeyboardWillShowNotification
                                               object: nil];
    
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(keyboardWillHide:)
                                                 name: UIKeyboardWillHideNotification
                                               object: nil];
#endif
    
    // for compatibility of iOS14 & lower
    self.view.backgroundColor = [UIColor systemGrayColor];
    _stageLabel.textColor = [UIColor systemGrayColor];
    _spinner.color = [UIColor systemGrayColor];
    
    self.view.backgroundColor = [ThemeManager appBackgroundColor];
    _stageLabel.textColor = [[ThemeManager textColor] colorWithAlphaComponent:0.9];
    _spinner.color = [ThemeManager textColor];
    
    [self.view addSubview:_stageLabel];
    [self.view addSubview:_spinner];
    [self.view addSubview:_tipLabel];

    // Create time and battery display
    [self createTimeBatteryDisplay];

    if ([_settings.renderingBackend intValue] == RENDER_METAL) {
        // Metal view for video
        Log(LOG_I, @"StreamFrameViewController creating MetalViewController");
        self.metalViewController = [[MetalViewController alloc] initWithFrame:self.view.bounds
                                                                    framerate:[self->_settings.framerate floatValue]
                                                                    settings:self->_settings
                                                               metricsHandler:self.imguiView.metricsHandler];
        self.metalViewController.view.userInteractionEnabled = NO;
        [self addChildViewController:self.metalViewController];
        if (!_metalBackdropView) {
            _metalBackdropView = [[UIView alloc] initWithFrame:self.view.bounds];
            _metalBackdropView.backgroundColor = [UIColor blackColor];
            _metalBackdropView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            _metalBackdropView.userInteractionEnabled = NO;
            _metalBackdropView.hidden = YES; // unhidden once streaming is configured
            [self.view insertSubview:_metalBackdropView atIndex:0];
        }
        // Insert Metal view at the bottom of the view hierarchy (above the backdrop)
        [self.view insertSubview:self.metalViewController.view aboveSubview:_metalBackdropView];
        [self.metalViewController didMoveToParentViewController:self];
        // Tell the widget reload which sibling is the video surface, so the
        // touchPad band anchors ABOVE it instead of above subviews[0] (which
        // is the backdrop after the layering pass — pads would otherwise get
        // buried under the opaque video on any post-layering widget reload).
        _streamView.metalVideoSiblingView = self.metalViewController.view;
    }

    // Snap-to-top must be (re)applied AFTER the Metal view controller exists:
    // the earlier reConfig pass in this method ran before it was created, so
    // its liftMetalVideoViewIfNeeded was a no-op — the touch layer was
    // shifted but the video wasn't until the next reConfig (e.g. toggling
    // anything in the sidebar), which is exactly the "snap not applied on
    // entry" symptom.
    [self applySnapToTopIfNeeded];

    _mainFrameViewcontroller.sessionLaunchedWithAbsoluteTouch = _settings.touchMode.intValue == AbsoluteTouch;
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self teardownDummyEventLink];
    if (self->_streamView) {
        [self->_streamView endRightEdgeGestureSuppression];
    }
}

#pragma mark - Self-Heal Reconnect Guard

- (void)startStreamOrEnterSelfHealIfOffline {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        HttpManager* hMan = [[HttpManager alloc] initWithAddress:weakSelf.streamConfig.host httpsPort:weakSelf.streamConfig.httpsPort serverCert:weakSelf.streamConfig.serverCert];
        ServerInfoResponse* serverInfoResp = [[ServerInfoResponse alloc] init];
        [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp withUrlRequest:[hMan newServerInfoRequest:false]
                                                        fallbackError:401 fallbackRequest:[hMan newHttpServerInfoRequest]]];
        BOOL online = [serverInfoResp isStatusOk];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_hasLeftStreamPage) {
                return;
            }
            if (!online) {
                [self beginSelfHealReconnectLoopWithOverlay:YES];
            } else {
                [self startStreamManager];
            }
        });
    });
}

- (void)startStreamManager {
    // Central guard: async completions (initial probe, reconnect probes,
    // connection callbacks) must never start a session on a popped VC.
    if (_hasLeftStreamPage) return;
    if (_streamMan != nil) return;
    _hasConnectionStarted = NO;
    // Before the connection's input stream can come up: a reconnect on this
    // page must announce every pad again, and arrivals sent from here on
    // belong to the new host session.
    [_controllerSupport connectionStarting];
    _streamMan = [[StreamManager alloc] initWithConfig:self.streamConfig
                                            renderView:_streamVideoRenderView
                                   connectionCallbacks:self];
    NSOperationQueue* opQueue = [[NSOperationQueue alloc] init];
    [opQueue addOperation:_streamMan];
}

- (void)beginSelfHealReconnectLoopWithOverlay:(BOOL)showOverlay {
    // Same guard as startStreamManager: never revive on a popped VC.
    if (_hasLeftStreamPage) return;
    if (_reconnectTimer != nil) return;
    if (showOverlay) {
        [self showAutoEnterToastLikeMainWithText:[LocalizationHelper localizedStringForKey:@"Host offline. Retrying..."]];
    }
    _reconnectElapsedSeconds = 0;
    _reconnectProbeTick = 0;
    __weak typeof(self) weakSelf2 = self;
    _reconnectTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        typeof(self) selfRef = weakSelf2;
        if (!selfRef) { [timer invalidate]; return; }
        selfRef->_reconnectElapsedSeconds += 1.0;
        selfRef->_reconnectProbeTick++;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            HttpManager* hMan = [[HttpManager alloc] initWithAddress:selfRef.streamConfig.host httpsPort:selfRef.streamConfig.httpsPort serverCert:selfRef.streamConfig.serverCert];
            ServerInfoResponse* resp = [[ServerInfoResponse alloc] init];
            [hMan executeRequestSynchronously:[HttpRequest requestForResponse:resp withUrlRequest:[hMan newServerInfoRequest:false]
                                                                fallbackError:401 fallbackRequest:[hMan newHttpServerInfoRequest]]];
            BOOL online = [resp isStatusOk];
            if (online) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    // The probe outlives the loop: if the user already left the
                    // stream page (returnToMainFrame stopped the loop and nil'd
                    // the timer), starting a StreamManager here would create a
                    // zombie session on a popped view controller.
                    if (selfRef->_hasLeftStreamPage || selfRef->_reconnectTimer == nil) {
                        return;
                    }
                    [selfRef stopSelfHealReconnectLoop];
                    [selfRef updateAutoEnterToastLabel:[LocalizationHelper localizedStringForKey:@"Connecting..."]];
                    [selfRef startStreamManager];
                });
            }
        });
    }];
}

- (void)stopSelfHealReconnectLoop {
    [_reconnectTimer invalidate];
    _reconnectTimer = nil;
    _reconnectElapsedSeconds = 0;
    _reconnectProbeTick = 0;
    [self hideAutoEnterToastLikeMain];
}

- (void)cancelSelfHealAndReturnToMain {
    [self stopSelfHealReconnectLoop];
    [self returnToMainFrame];
}

#pragma mark - Main-like AutoEnter Toast in Stream VC

- (void)showAutoEnterToastLikeMainWithText:(NSString *)text {
    if (_autoEnterToast != nil) return;
    _autoEnterToast = [[UIView alloc] init];
    _autoEnterToast.translatesAutoresizingMaskIntoConstraints = NO;
    _autoEnterToast.backgroundColor = [UIColor whiteColor];
    _autoEnterToast.layer.cornerRadius = 12.0;
    _autoEnterToast.layer.shadowColor = [UIColor blackColor].CGColor;
    _autoEnterToast.layer.shadowOpacity = 0.15;
    _autoEnterToast.layer.shadowRadius = 8.0;
    _autoEnterToast.layer.shadowOffset = CGSizeMake(0, 2);

    _autoEnterLabel = [[UILabel alloc] init];
    _autoEnterLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _autoEnterLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightRegular];
    _autoEnterLabel.textColor = [UIColor blackColor];
    _autoEnterLabel.text = text ?: @"";

    _autoEnterCancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _autoEnterCancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_autoEnterCancelButton setTitle:[LocalizationHelper localizedStringForKey:@"Cancel"] forState:UIControlStateNormal];
    _autoEnterCancelButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [_autoEnterCancelButton addTarget:self action:@selector(cancelSelfHealAndReturnToMain) forControlEvents:UIControlEventTouchUpInside];

    [_autoEnterToast addSubview:_autoEnterLabel];
    [_autoEnterToast addSubview:_autoEnterCancelButton];
    [self.view addSubview:_autoEnterToast];

    UILayoutGuide *guide;
    if (@available(iOS 11.0, *)) { guide = self.view.safeAreaLayoutGuide; }

    [NSLayoutConstraint activateConstraints:@[
        [_autoEnterToast.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:24],
        [_autoEnterToast.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-24],
        [_autoEnterToast.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor constant:-20],

        [_autoEnterLabel.topAnchor constraintEqualToAnchor:_autoEnterToast.topAnchor constant:12],
        [_autoEnterLabel.leadingAnchor constraintEqualToAnchor:_autoEnterToast.leadingAnchor constant:16],
        [_autoEnterLabel.bottomAnchor constraintEqualToAnchor:_autoEnterToast.bottomAnchor constant:-12],

        [_autoEnterCancelButton.centerYAnchor constraintEqualToAnchor:_autoEnterLabel.centerYAnchor],
        [_autoEnterCancelButton.trailingAnchor constraintEqualToAnchor:_autoEnterToast.trailingAnchor constant:-16]
    ]];
}

- (void)hideAutoEnterToastLikeMain {
    [_autoEnterToast removeFromSuperview];
    _autoEnterToast = nil;
    _autoEnterLabel = nil;
    _autoEnterCancelButton = nil;
}

- (void)updateAutoEnterToastLabel:(NSString *)text {
    if (_autoEnterLabel) {
        _autoEnterLabel.text = text ?: @"";
    }
}

- (void)keyboardWillShow:(NSNotification *)notification{
    [_streamView keyboardWillShow:notification];
    [self backdrop_updateRegions]; // the lift moves the picture under the capsules
}

- (void)keyboardWillHide{
    [_streamView keyboardWillHide];
    [self backdrop_updateRegions];
}

- (void)handleWidgetLayoutGesture{
    [self configOscLayoutTool];
    [self openWidgetLayoutTool];
}

- (void)openWidgetLayoutTool{
    _streamView.widgetToolOpened = true;
    [OSCAnchorOverlay setEditing:YES];
    [self stream_suspendOrientationLockAndRefresh];
    [self->_streamView disableOnScreenControls];
    [self->_streamView clearOnScreenWidgets]; // clear all onScreenKeyboardButtons before entering edit mode
    _layoutOnScreenControlsVC.toolbarStackView.hidden = false;
    _layoutOnScreenControlsVC.toolbarRootView.hidden = false;
    [self quickMenu_dismissAnimated:NO];
    [self presentViewController:_layoutOnScreenControlsVC animated:YES completion:nil];
}


- (void)bringUpSoftKeyboard{
    [self->_streamView readyToBringUpSoftKeyboardByToolbox];
}

// Built-in "soft keyboard" command (command manager / quick menu): show or hide
// the Windows touch keyboard on the host. An explicit tap, so unlike the Pencil
// double tap it works in game mode too. No agent: Win+Ctrl+O (on-screen keyboard).
- (void)toggleSoftKeyboard{
    if (!_hasConnectionStarted || self->_streamView.widgetToolOpened) return;
    if (_hostStateClient && _hostAgentLive) {
        Log(LOG_I, @"[HostAgent] touch keyboard toggle from command");
        [_hostStateClient sendCommand:@"toggle_touch_keyboard"];
        return;
    }
    Log(LOG_I, @"[HostAgent] touch keyboard command with no live agent, sending Win+Ctrl+O");
    NSArray<NSString *> *keys = [CommandManager.shared extractKeyStringsFromComboCommandFrom:@"WIN+CTRL+O"];
    if (keys.count > 0) [CommandManager.shared sendKeyComboCommandWithKeyboardCmdStrings:keys];
}

- (void)enterPip{
    [self.pipController startPictureInPicture];
}

- (void)handleStreamAspectRatioChanged:(NSNotification *)notification {
    NSNumber *aspectRatioNum = notification.userInfo[@"aspectRatio"];
    if (aspectRatioNum && _streamView) {
        CGFloat aspectRatio = [aspectRatioNum doubleValue];
        Log(LOG_I, @"Updating StreamView aspect ratio to %.4f", aspectRatio);
        _streamView.streamAspectRatio = aspectRatio;

        // The host changed resolution mid-stream. If the stream no longer matches
        // the screen, letterboxing can't be read any more — and a game switching
        // the display to its own 16:9 mode is itself a strong "game" signal, so
        // the OSC takes the saved game visibility. Back to a matching aspect:
        // auto resumes from scratch.
        BOOL wasApplicable = _oscAutoDetectApplicable;
        [self osc_updateAutoDetectApplicabilityForStreamAspect:aspectRatio];
        _oscDetectedContent = StreamContentClassUnknown;
        _snapDetectedFits = NO;
        _snapRatioOverride = SnapRatioOverrideNone;
        [self layout_update];                // Unknown content: back to the orientation's layout
        if (wasApplicable && !_oscAutoDetectApplicable) {
            _oscModeOverride = OscHideModeAuto;
            _oscManualVisibility = NO;
            _oscHidden = [self osc_savedGameHidden];   // a game's own 16:9 mode: game scene
        }
        if (!self->_streamView.widgetToolOpened) {
            [self osc_applyPresentation];
            [self applySnapToTopAnimated:YES];
        }
    }
}

- (void)oscLayoutClosed{
    // Handle the callback
    _streamView.widgetToolOpened = false;
    [OSCAnchorOverlay setEditing:NO];
    // The editor leaves whatever layout was being edited selected; the stream shows
    // the scene's layout. Pick it before the reloads below.
    [self osc_selectSceneLayout];
    [self->_streamView disableOnScreenControls]; // add this to get realtime back menu working.
    [self->_streamView reloadOnScreenControlsWith:(ControllerSupport*)_controllerSupport
                                        andConfig:(StreamConfiguration*)_streamConfig];
    [self->_streamView showOnScreenControls];
    [self->_streamView reloadOnScreenWidgetViews]; //update keyboard buttons here
    [self stream_publishOrientationLockAndRefresh];
    // A detector verdict that arrived while the editor was open was recorded but
    // not applied (never yank widgets out from under the editor); apply it now.
    [self layout_update];
    [self osc_applyPresentation];
    [self applySnapToTopIfNeeded];
}

- (void)setUserInteractionEnabledForStreamView:(bool)enabled{
    _streamView.userInteractionEnabled = enabled;
    for(UIView* view in self.view.subviews){
        if([view isKindOfClass:[OnScreenWidgetView class]]) view.userInteractionEnabled = enabled;
    }
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return _streamView;
}

- (void)willMoveToParentViewController:(UIViewController *)parent {
    // Only cleanup when we're being destroyed
    if (parent == nil) {
        //NSLog(@"gyro cleanup, count: %ld", _controller.count);
        [self stream_suspendOrientationLockAndRefresh];
        [_controllerSupport cleanup];

        [UIApplication sharedApplication].idleTimerDisabled = NO;

        // Deliberate teardown of a healthy connection: the graceful
        // LiStopConnection lets the host tear its session down cleanly, so the
        // next connection needs no gamepad reattach. If the connection never
        // established or ended abnormally (error alert -> return to main), the
        // host may hold zombie state — keep the flag set so the next session
        // still reattaches.
        //
        // The flag is cleared only AFTER LiStopConnection completes: clearing
        // it before the async stop finishes raced against a late
        // connectionTerminated (connection already dead when the user exited,
        // e.g. after iOS suspended the app mid-stream). That race marked dirty
        // sessions as clean, so the next session skipped the gamepad reattach
        // and streamed into a host whose zombie session still held the pad
        // slot — OSC dead until the following reconnect.
        BOOL hadStarted = _hasConnectionStarted;
        // Strong capture on purpose: the block must outlive the pop (runs
        // ~0-2s later) to read the final abnormal-termination verdict. It is
        // not stored anywhere, so the VC is released right after it runs.
        [_streamMan stopStreamWithCompletion:^{
            // Hop to main to serialize with connectionTerminated's
            // main-queue work before reading the verdict. A detached
            // termination callback that was spawned but hadn't written the
            // flag when LiStopConnection returned can in principle still
            // lose this race, but that window is microseconds against the
            // seconds-long stop — and the failure mode is self-correcting
            // (flag wrongly cleared -> one session without reattach -> the
            // next abnormal end sets it again).
            dispatch_async(dispatch_get_main_queue(), ^{
                if (hadStarted && !self->_connectionEndedAbnormally) {
                    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"VoidStreamSessionDirty"];
                    [[NSUserDefaults standardUserDefaults] synchronize];
                } else if (hadStarted) {
                    NSLog(@"[InputDiag] exit with abnormal termination — keeping session dirty flag");
                }
            });
        }];

        if (_inactivityTimer != nil) {
            [_inactivityTimer invalidate];
            _inactivityTimer = nil;
        }
        if (_sessionHeartbeatTimer != nil) {
            [_sessionHeartbeatTimer invalidate];
            _sessionHeartbeatTimer = nil;
        }
        if (_timeBatteryUpdateTimer != nil) {
            [_timeBatteryUpdateTimer invalidate];
            _timeBatteryUpdateTimer = nil;
        }
        [self endStreamSessionActivity];
        if (_streamCountdownUpdateTimer != nil) {
            [_streamCountdownUpdateTimer invalidate];
            _streamCountdownUpdateTimer = nil;
        }
        // _statsUpdateTimer retains self (target-based repeating timer): if any
        // exit path ever pops this VC without going through returnToMainFrame,
        // a live stats timer would leak the whole controller graph.
        if (_statsUpdateTimer != nil) {
            [_statsUpdateTimer invalidate];
            _statsUpdateTimer = nil;
        }
        _hasLeftStreamPage = YES;
        [self stopSelfHealReconnectLoop];
        if (self.metalViewController) {
            if (_streamView.metalVideoSiblingView == self.metalViewController.view) {
                _streamView.metalVideoSiblingView = nil;
            }
            [self.metalViewController.view removeFromSuperview];
            [self.metalViewController removeFromParentViewController];
            self.metalViewController = nil;
            NSLog(@"Metal renderer stopped and cleaned up.");
        }
        if (_metalBackdropView) {
            [_metalBackdropView removeFromSuperview];
            _metalBackdropView = nil;
        }
        [[NSNotificationCenter defaultCenter] removeObserver:self];
    }
}

#if 0
- (void)keyboardWillShow:(NSNotification *)notification {
    _keyboardSize = [[[notification userInfo] objectForKey:UIKeyboardFrameBeginUserInfoKey] CGRectValue].size;

    [UIView animateWithDuration:0.3 animations:^{
        CGRect frame = self->_scrollView.frame;
        frame.size.height -= self->_keyboardSize.height;
        self->_scrollView.frame = frame;
    }];
}

-(void)keyboardWillHide:(NSNotification *)notification {
    // NOTE: UIKeyboardFrameEndUserInfoKey returns a different keyboard size
    // than UIKeyboardFrameBeginUserInfoKey, so it's unsuitable for use here
    // to undo the changes made by keyboardWillShow.
    
    [UIView animateWithDuration:0.3 animations:^{
        CGRect frame = self->_scrollView.frame;
        frame.size.height += self->_keyboardSize.height;
        self->_scrollView.frame = frame;
    }];
}
#endif

- (void)updateStatsOverlay {
    if(!_settings.statsOverlayEnabled){
        [_overlayView removeFromSuperview];
        // Invalidate the timer when stats overlay is disabled
        if (_statsUpdateTimer) {
            [_statsUpdateTimer invalidate];
            _statsUpdateTimer = nil;
        }
        return; // add this for realtime streamview reconfig
    }
    
    // Only add the overlay if it's not already in the view hierarchy
    if (_overlayView.superview == nil) {
        [self.view addSubview:_overlayView];
    }

    NSString* overlayText = [self->_streamMan getStatsOverlayText:overlayLevel];
                             
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateOverlayText:overlayText];
    });
}

- (void)updateOverlayText:(NSString*)text {
    if (_overlayView == nil) {
        _overlayView = [[PaddedLabel alloc] initWithFrame:CGRectZero];
        [_overlayView setTextInsets:UIEdgeInsetsMake(10, 15, 10, 15)];
        [_overlayView setUserInteractionEnabled:NO];
        [_overlayView setNumberOfLines:100];
        [_overlayView.layer setCornerRadius:12];
        [_overlayView.layer setMasksToBounds:YES];
        
        // HACK: If not using stats overlay, center the text
        if (_statsUpdateTimer == nil) {
            [_overlayView setTextAlignment:NSTextAlignmentCenter];
        }
        
        [_overlayView setTextColor:[UIColor lightGrayColor]];
        [_overlayView setBackgroundColor:[UIColor blackColor]];
#if TARGET_OS_TV
        [_overlayView setFont:[UIFont systemFontOfSize:24 weight:UIFontWeightMedium]];
#else
        [_overlayView setFont:[UIFont systemFontOfSize:12 weight:UIFontWeightMedium]];

#endif
        [_overlayView setAlpha:(float)[_settings.graphOpacity intValue]/ 100.0];
        [self.view addSubview:_overlayView];
    }
    
    if (text != nil) {
        // We set our bounds to the maximum width in order to work around a bug where
        // sizeToFit interacts badly with the UITextView's line breaks, causing the
        // width to get smaller and smaller each time as more line breaks are inserted.
        [_overlayView setBounds:CGRectMake(self.view.frame.origin.x,
                                           _overlayView.frame.origin.y,
                                           self.view.frame.size.width,
                                           _overlayView.frame.size.height)];
        [_overlayView setText:text];
        [_overlayView sizeToFit];
        [_overlayView setCenter:CGPointMake(self.view.frame.size.width / 2, (12 + (_overlayView.frame.size.height / 2)))];
        [_overlayView setHidden:NO];
    }
    else {
        [_overlayView setHidden:YES];
    }
}

- (void)prepareAutoEnterStateForReturnToMainFrameAllowingBackgroundResume:(BOOL)allowBackgroundResume {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (allowBackgroundResume) {
        NSString *lastHostName = [defaults stringForKey:@"AutoEnterLastStreamHostName"];
        if (lastHostName.length > 0) {
            [defaults setObject:lastHostName forKey:@"AutoEnterDesktopHostName"];
            [defaults setBool:YES forKey:@"AutoEnterTriggered"];
            [defaults removeObjectForKey:@"AutoEnterSuppressOnce"];
        }
        else {
            [defaults setBool:YES forKey:@"AutoEnterSuppressOnce"];
            [defaults setBool:NO forKey:@"AutoEnterTriggered"];
        }
    }
    else {
        [defaults setBool:YES forKey:@"AutoEnterSuppressOnce"];
        [defaults setBool:NO forKey:@"AutoEnterTriggered"];
    }
    [defaults synchronize];
}

// How long the exit waits for the agent's ack of the final "away". The agent
// itself gives up verifying after ~1.15s (1.0s poll cap + settle).
static const NSTimeInterval kHostAgentAwayAckTimeout = 1.5;

// Every exit from the stream goes through here. When the agent link takes part
// in auto-pause and the agent acks (protocol v2+), the stream is kept up until
// the agent has parked the emulator: tearing the stream down first unplugs
// Sunshine's virtual gamepad, and Ryujinx, not yet paused, pops its
// "controller not connected" applet. Older agents: no wait, as before.
- (void)returnToMainFrameAllowingBackgroundAutoResume:(BOOL)allowBackgroundResume {
    [self returnToMainFrameAllowingBackgroundAutoResume:allowBackgroundResume awaitAgent:YES];
}

// awaitAgent NO: tear down right now, never waiting for the agent (the
// background task's expiration: the process may be frozen any moment). The
// final "away" still goes out fire-and-forget from hostAgent_stop when the link
// is still attached; a wait already in progress is cut short.
- (void)returnToMainFrameAllowingBackgroundAutoResume:(BOOL)allowBackgroundResume awaitAgent:(BOOL)awaitAgent {
    if (_exitAwaitingAgentAck && !awaitAgent) {
        Log(LOG_I, @"[HostAgent] exit can't wait any longer: tearing the stream down without the ack");
        BOOL allow = _exitAllowBackgroundResume && allowBackgroundResume;
        _exitAwaitingAgentAck = NO;           // the ack's completion becomes a no-op
        [self returnToMainFrameNowAllowingBackgroundAutoResume:allow];
        return;
    }
    if (_exitAwaitingAgentAck) {
        // One teardown for all of them; an explicit exit wins over auto-resume.
        _exitAllowBackgroundResume = _exitAllowBackgroundResume && allowBackgroundResume;
        Log(LOG_I, @"[HostAgent] exit already waiting for the agent's ack");
        return;
    }
    BOOL participating = _emuSessionSent && ![_emuSessionSent isEqualToString:@"off"];
    HostStateClient *client = _hostStateClient;
    BOOL wantWait = awaitAgent && client && _hostAgentLive && participating && client.lastState.protocolVersion >= 2;
    if (wantWait) {
        // The wait must survive a background right after the exit (app frozen:
        // neither the ack nor the timeout would ever fire, the stream would
        // stay up). No task, no wait: tear down at once, as before.
        __weak typeof(self) weakTaskSelf = self;
        __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
        task = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"VoidExitAwaitAgentAck" expirationHandler:^{
            __strong typeof(weakTaskSelf) self = weakTaskSelf;
            if (self && self->_exitAckTask == task) {
                self->_exitAckTask = UIBackgroundTaskInvalid;   // ended right here, not by the teardown
                if (self->_exitAwaitingAgentAck) [self returnToMainFrameAllowingBackgroundAutoResume:YES awaitAgent:NO];
            }
            [[UIApplication sharedApplication] endBackgroundTask:task];
        }];
        if (task == UIBackgroundTaskInvalid) {
            Log(LOG_W, @"[HostAgent] no background task for the exit wait: tearing down without the ack");
            wantWait = NO;
        } else {
            _exitAckTask = task;
        }
    }
    if (wantWait) {
        _exitAwaitingAgentAck = YES;
        _exitAllowBackgroundResume = allowBackgroundResume;
        // Nothing may revive or drive the stream meanwhile: no self-heal, and no
        // input of any kind reaching the host — a click or key could hand the
        // emulator its focus back before it paused. The stream (and with it the
        // virtual gamepad) stays up until the ack.
        _hasLeftStreamPage = YES;
        [self stopSelfHealReconnectLoop];
        [self exit_suspendHostInput];
        // Detach the link now (like hostAgent_stop): no state callbacks, no
        // second "away" from the deferred teardown below.
        client.delegate = nil;
        _hostStateClient = nil;
        _hostAgentLive = NO;
        _emuSessionSent = nil;
        Log(LOG_I, @"[HostAgent] session -> away (closing the link once the agent acks)");
        __weak typeof(self) weakSelf = self;
        [client stopAfterSendingCommand:@"session" arguments:@{@"state": @"away"}
                             ackTimeout:kHostAgentAwayAckTimeout
                             completion:^(BOOL acked, NSString *parked) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || !self->_exitAwaitingAgentAck) return;
            Log(LOG_I, @"[HostAgent] away %@ (parked=%@): tearing the stream down",
                acked ? @"acked" : @"not acked", parked ?: @"-");
            BOOL allow = self->_exitAllowBackgroundResume;
            self->_exitAwaitingAgentAck = NO;
            [self returnToMainFrameNowAllowingBackgroundAutoResume:allow];
        }];
        return;
    }
    [self returnToMainFrameNowAllowingBackgroundAutoResume:allowBackgroundResume];
}

// Every input source that could reach the host while the exit waits: touches
// and OSC (the whole page stops taking touches), physical mouse / keyboard and
// gyro (VLHostInputSuspended), the keep-alive key, queued profile nudges.
- (void)exit_suspendHostInput {
    self.view.userInteractionEnabled = NO;
    [self setUserInteractionEnabledForStreamView:NO];
    VLSetHostInputSuspended(YES);
    if (_dummyEventLink) _dummyEventLink.paused = YES;
    _nudgeGeneration++;
}

- (void)returnToMainFrameNowAllowingBackgroundAutoResume:(BOOL)allowBackgroundResume {
    // The stream is going now; the gate must not outlive it into the next one.
    VLSetHostInputSuspended(NO);
    [self resetFinishedStreamCountdownToIdleIfNeeded];
    _streamSessionConnectionLive = NO;
    _streamGamepadsReady = NO;
    [self endStreamSessionActivity];

    // Reset display mode back to default
    [self updatePreferredDisplayMode:NO];
    if (@available(iOS 13.0, *)) {
        [SceneDelegate clearExternalDisplayRenderView];
    }

    if (_settings.enablePIP) {
        [self cleanupPiPController];
    }

    [_statsUpdateTimer invalidate];
    _statsUpdateTimer = nil;
    [_timeBatteryUpdateTimer invalidate];
    _timeBatteryUpdateTimer = nil;
    [_streamCountdownUpdateTimer invalidate];
    _streamCountdownUpdateTimer = nil;

    // Leaving the stream page must also cancel a running self-heal loop, or an
    // in-flight probe could revive the stream on a popped view controller.
    _hasLeftStreamPage = YES;
    [self stopSelfHealReconnectLoop];
    [self hostAgent_stop];

    [self prepareAutoEnterStateForReturnToMainFrameAllowingBackgroundResume:allowBackgroundResume];
    [self.navigationController popToRootViewControllerAnimated:NO];
    
    _extWindow = nil;
    
    self.mainFrameViewcontroller.settingsExpandedInStreamView = false; // reset this flag to false

    // The exit wait's background task: keep it a little longer so the stop
    // (LiStopConnection's linger) can finish, like the background graceful stop.
    UIBackgroundTaskIdentifier exitTask = _exitAckTask;
    _exitAckTask = UIBackgroundTaskInvalid;
    if (exitTask != UIBackgroundTaskInvalid) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[UIApplication sharedApplication] endBackgroundTask:exitTask];
        });
    }

    NSArray<dispatch_block_t> *hooks = [_afterExitTeardown copy];
    _afterExitTeardown = nil;
    for (dispatch_block_t hook in hooks) hook();
}

// `block` runs on main once the exit teardown has happened: right away if the
// exit goes straight through, after the agent's ack if it waits.
- (void)afterExitTeardown:(dispatch_block_t)block {
    if (!_afterExitTeardown) _afterExitTeardown = [NSMutableArray array];
    [_afterExitTeardown addObject:[block copy]];
}

- (void) returnToMainFrame {
    [self returnToMainFrameAllowingBackgroundAutoResume:NO];
}

// External Screen connected
- (void)extScreenDidConnect:(NSNotification *)notification {
    Log(LOG_I, @"External Screen Connected");
    if ([self isAirPlayEnabled] && [notification.object isKindOfClass:[UIScreen class]]) {
        // UIScreen *extScreen = (UIScreen *)notification.object;
        if (_streamVideoRenderView) {
             // Remove from current superview before passing it
             [_streamVideoRenderView removeFromSuperview];
             if (@available(iOS 13.0, *)) {
                 [SceneDelegate setExternalDisplayRenderView:_streamVideoRenderView];
             }
             NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
             [nc postNotificationName:@"ScreenChanged" object:self];
             // 外接屏切换后，按方向应用锁定
             [self osc_applyLockForCurrentOrientationInStreamingIfNeeded];
        } else {
             Log(LOG_W, @"_streamVideoRenderView is nil when external screen connected.");
        }
    }
}

// External Screen disconnected
- (void)extScreenDidDisconnect:(NSNotification *)notification {
    Log(LOG_I, @"External Screen Disconnected");
    if(UIScreen.screens.count < 2) {
        if (@available(iOS 13.0, *)) {
            [SceneDelegate clearExternalDisplayRenderView];
        }
        // Add the render view back to the local StreamView if AirPlay was active
        if ([self isAirPlayEnabled]) {
            if (_streamVideoRenderView && _streamView) {
                [_streamView insertSubview:_streamVideoRenderView atIndex:0];
                [self handleViewResize]; // Adjust frames as needed
            }
        }
        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [nc postNotificationName:@"ScreenChanged" object:self]; // Your existing notification
        // 外接屏断开后，按方向应用锁定
        [self osc_applyLockForCurrentOrientationInStreamingIfNeeded];
    }
}

- (bool)shallDisableGyroHotSwitch{
    return _controllerSupport.shallDisableGyroHotSwitch;
}

- (BOOL) isAirPlaying{
    if (_settings.externalDisplayMode.intValue == 1 && _streamVideoRenderView) {
        return _streamVideoRenderView.hidden;
    }
    return NO;
}

- (BOOL) isAirPlayEnabled{
    return _settings.externalDisplayMode.intValue == 1;
}

- (void) reloadAirPlayConfig{
    if (UIScreen.screens.count == 1){return;}
    if (![self isAirPlaying] && [self isAirPlayEnabled]){
        if (@available(iOS 13.0, *)) {
            [SceneDelegate setExternalDisplayRenderView:_streamVideoRenderView];
        }
    }else if ([self isAirPlaying] && ![self isAirPlayEnabled]){
        if (@available(iOS 13.0, *)) {
            [SceneDelegate clearExternalDisplayRenderView];
        }
    }
}

- (void) handleViewResize{
    viewIsBeingResized = true;
    _streamView.bounds = _deviceWindow.bounds;
    _streamView.frame = _deviceWindow.frame;
    if(![self isAirPlaying]){
        _streamVideoRenderView.bounds = _deviceWindow.bounds;
        _streamVideoRenderView.frame = _deviceWindow.frame;

        // Handle resize for meetal renderer
        if ([_settings.renderingBackend intValue] == RENDER_METAL && self.metalViewController) {
            self.metalViewController.view.frame = _deviceWindow.bounds;
            [self.metalViewController.view setNeedsLayout];
            [self.metalViewController.view layoutIfNeeded];
            Log(LOG_I, @"Updated Metal view bounds after resize");
        }
        
        // Handle resize for AVSB renderer
        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [nc postNotificationName:@"ScreenChanged" object:self];
        // 尺寸改变时应用锁定
        [self osc_applyLockForCurrentOrientationInStreamingIfNeeded];
    }
    [self reConfigStreamViewRealtime];
    
    // Update time and battery display layout after resize
    [self updateTimeBatteryDisplay];
    
    // Update button layout after resize
    [self updateSnapRatioButton];
}


// This will fire if the user opens control center or gets a low battery message
- (void)applicationWillResignActive:(NSNotification *)notification {
    //[self.pipController startPictureInPicture];
    //sleep(1);

#if !TARGET_OS_TV
#endif
}

- (void)inactiveTimerExpired:(NSTimer*)timer {
    Log(LOG_I, @"Terminating stream after inactivity");

    [self returnToMainFrameAllowingBackgroundAutoResume:YES];
    
    _inactivityTimer = nil;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    [self backdrop_updateRegions];
    // Stop the background timer, since we're foregrounded again
    if (_inactivityTimer != nil) {
        Log(LOG_I, @"Stopping inactivity timer after becoming active again");
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }

    // Cancel any pending background graceful stop — the user came back while
    // the stream is still alive, so let it continue seamlessly.
    _bgStopEpoch++;
    [self endBackgroundGracefulStopTask];

    if (_exitAwaitingAgentAck) {
        // Back while the exit waits for the agent: the exit stands. Don't
        // restart the keep-alive or the session clock for a stream that is
        // about to go (input now would read as someone at the PC).
        Log(LOG_I, @"[HostAgent] foreground while the exit waits for the agent's ack: exit stands");
        return;
    }

    [self emu_syncSession];   // back in the stream: the agent may resume a paused emulator
    if (_dummyEventPausedForBackground) {
        _dummyEventPausedForBackground = NO;
        _dummyEventLink.paused = NO;
    }

    // Check if we were in PiP
    if (self.pipController && self.pipController.isPictureInPictureActive) {
        [self.pipController stopPictureInPicture];
    }
    
    if ([_settings.renderingBackend intValue] == RENDER_METAL && self.metalViewController) {
        Log(LOG_I, @"Resuming Metal renderer on foreground");
        [self.metalViewController resumeRendering];
    }
    
    if (self.imguiView && self.imguiView.mtkView && _settings.enableGraphs) {
        self.imguiView.mtkView.enableSetNeedsDisplay = YES;
        self.imguiView.mtkView.paused = NO;
        Log(LOG_I, @"Resuming ImGui renderer on foreground");
    }
    
    [self beginStreamSessionActivity];
    [self refreshStreamCountdownFromClockWithFeedback:YES];
    [self updateTimeBatteryDisplay];

    [self->_streamMan.videoRenderer resetFramePacing];
    _isRestoringFromPiP = NO;
}

// This fires when the home button is pressed
- (void)applicationDidEnterBackground:(UIApplication *)application {
    [self emu_syncSession];   // "away": the agent may pause an emulator on the host
    // Nothing may reach the host as input while we're away: the agent reads any
    // input during that time as someone using the PC. CADisplayLink stops in the
    // background on its own; pausing it says so explicitly.
    if (_dummyEventLink && !_dummyEventLink.paused) {
        _dummyEventLink.paused = YES;
        _dummyEventPausedForBackground = YES;
    }
    [self resetFinishedStreamCountdownToIdleIfNeeded];
    [self backdrop_updateRegions]; // capsules are off screen: stop sampling (PiP keeps decoding)

    NSLog(@"did enter background, %d, %@, %d", _settings.enablePIP, self.pipController, self.pipController.isPictureInPictureActive);
    // Metal/MTKView command submission in the background gets the app killed by
    // the OS. PiP only needs the AVSampleBufferDisplayLayer fed, which is not
    // Metal work, so GPU renderers are paused whether or not PiP is active.
    if ([_settings.renderingBackend intValue] == RENDER_METAL && self.metalViewController) {
        Log(LOG_I, @"Pausing Metal renderer on background");
        [self.metalViewController pauseRendering];
    }

    if (self.imguiView && self.imguiView.mtkView) {
        self.imguiView.mtkView.paused = YES;
        self.imguiView.mtkView.enableSetNeedsDisplay = NO;
        Log(LOG_I, @"Pausing ImGui renderer on background");
    }

    if (_inactivityTimer != nil) {
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }

    // Terminate the stream if the app is inactive for ... The 0-minute
    // ("disconnect") setting is handled synchronously below instead: a
    // 0-interval timer needs a runloop pass to fire, and iOS can freeze the
    // process before that happens (then applicationDidBecomeActive
    // invalidates it on thaw) — the stream then dies without a graceful
    // disconnect and the host keeps a zombie pad slot for its ping timeout.
    if (_settings.backgroundSessionTimer.intValue > 0) {
        Log(LOG_I, @"Starting inactivity termination timer with %d min", _settings.backgroundSessionTimer.intValue);
        _inactivityTimer = [NSTimer scheduledTimerWithTimeInterval:60*(double)_settings.backgroundSessionTimer.intValue
                                      target:self
                                    selector:@selector(inactiveTimerExpired:)
                                    userInfo:nil
                                     repeats:NO];
    }

    // Guard against silent suspension (see the _bgGracefulStopTask ivar
    // comment). Backgrounded streaming normally survives on the `audio`
    // background mode (that's what the minutes-scale inactivity timer above
    // is designed around). But when that keep-alive is NOT holding — audio
    // route lost, another app took the session, system reclaiming us — iOS
    // suspends the app with the connection mid-air: no ENet disconnect ever
    // reaches the host, whose zombie session keeps the gamepad slot for its
    // full ping timeout, and a quick resume then streams into the wrong pad
    // slot (OSC dead all session). The background task below buys guaranteed
    // CPU; a watchdog polls backgroundTimeRemaining and tears the stream
    // down gracefully — with time to spare — once suspension looms. PiP and
    // AirPlay legitimately keep running — skip. Deliberate semantic choice:
    // that exemption also covers the 0-minute ("disconnect") immediate stop
    // below — PiP/AirPlay count as the user still watching, not as
    // backgrounding. (The legacy 0-interval inactivity timer used to kill
    // even an active PiP; nothing sane wants that.)
    BOOL pipActive = self.pipController && self.pipController.isPictureInPictureActive;
    // PiP / AirPlay still show the stream, so they count as streaming time.
    if (!pipActive && ![self isAirPlaying]) {
        [self endStreamSessionActivity];
    }
    NSLog(@"[InputDiag] didEnterBackground pip=%d airplay=%d leftPage=%d remaining=%.0fs",
          pipActive, [self isAirPlaying], _hasLeftStreamPage,
          [UIApplication sharedApplication].backgroundTimeRemaining);
    if (_exitAwaitingAgentAck) {
        // Exit in progress (waiting for the agent's ack): its own background
        // task keeps us running until the teardown; nothing to arm here.
        NSLog(@"[InputDiag] didEnterBackground during the exit's agent wait: its task covers it");
    } else if (!_hasLeftStreamPage && !pipActive && ![self isAirPlaying]) {
        _bgStopEpoch++;
        NSUInteger epoch = _bgStopEpoch;
        [self endBackgroundGracefulStopTask];
        __weak typeof(self) weakSelf = self;
        __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
        bgTask = [[UIApplication sharedApplication]
            beginBackgroundTaskWithName:@"VoidGracefulStreamStop"
                      expirationHandler:^{
            // Fallback only — the watchdog below normally acts ~15s earlier.
            typeof(self) strongSelf = weakSelf;
            if (strongSelf && strongSelf->_exitAwaitingAgentAck) {
                // An exit is still waiting for the agent: no time for that now.
                [strongSelf returnToMainFrameAllowingBackgroundAutoResume:YES awaitAgent:NO];
            }
            if (strongSelf && epoch == strongSelf->_bgStopEpoch) {
                // Enqueue the teardown and end the task immediately (no time
                // budget left to wait on the linger).
                [strongSelf performBackgroundGracefulStopForEpoch:epoch endTaskAfterDelay:0];
            } else if (bgTask != UIBackgroundTaskInvalid &&
                       (!strongSelf || strongSelf->_bgGracefulStopTask == bgTask)) {
                // Stale/cancelled round whose task nobody else owns anymore
                // (or the VC is gone): end our own task so iOS doesn't kill
                // the process over an unfinished background task.
                [[UIApplication sharedApplication] endBackgroundTask:bgTask];
                bgTask = UIBackgroundTaskInvalid;
                if (strongSelf) {
                    strongSelf->_bgGracefulStopTask = UIBackgroundTaskInvalid;
                }
            }
        }];
        _bgGracefulStopTask = bgTask;
        if (bgTask == UIBackgroundTaskInvalid) {
            NSLog(@"[InputDiag] background watchdog: task DENIED by system");
        }
        if (_settings.backgroundSessionTimer.intValue == 0) {
            // "disconnect" keep-alive setting: stop synchronously while this
            // handler still has guaranteed CPU. The cleanup detach frees the
            // host's pad slots before the process can be frozen, so even a
            // swipe-kill right after this leaves no zombie holding slot 0 —
            // the next session's arrival binds the right pad immediately.
            NSLog(@"[InputDiag] background disconnect setting — stopping stream now");
            [self performBackgroundGracefulStopForEpoch:epoch endTaskAfterDelay:4.0];
        } else {
            [self scheduleBackgroundSuspensionWatchdogForEpoch:epoch afterDelay:2.0];
        }
    }

#if !TARGET_OS_TV

#endif
}

// Polls every 5s while backgrounded. With audio keep-alive holding,
// backgroundTimeRemaining stays effectively unbounded and streaming continues
// under the inactivity timer's authority; once the remaining budget starts
// draining (keep-alive lost, suspension approaching) we still have ~15s — do
// the graceful stop now and let the disconnect finish comfortably.
- (void)scheduleBackgroundSuspensionWatchdogForEpoch:(NSUInteger)epoch afterDelay:(NSTimeInterval)delay {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || epoch != strongSelf->_bgStopEpoch) {
            return;  // foregrounded (cancel) or superseded by a newer round
        }
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
            return;  // becameActive is about to cancel us anyway
        }
        NSTimeInterval remaining = [UIApplication sharedApplication].backgroundTimeRemaining;
        NSLog(@"[InputDiag] background watchdog poll: remaining=%.0fs", remaining);
        if (remaining < 20.0) {
            [strongSelf performBackgroundGracefulStopForEpoch:epoch endTaskAfterDelay:4.0];
        } else {
            [strongSelf scheduleBackgroundSuspensionWatchdogForEpoch:epoch afterDelay:4.0];
        }
    });
}

// One-shot (per _bgStopEpoch) graceful teardown while backgrounded. No-op if
// the user already returned to foreground or left the stream page. The
// background task is ended after `endTaskDelay` (bounded, non-blocking) so
// the async LiStopConnection can finish its ENet linger first; the delayed
// end captures the task id directly and thus survives the VC being released.
- (void)performBackgroundGracefulStopForEpoch:(NSUInteger)epoch endTaskAfterDelay:(NSTimeInterval)endTaskDelay {
    if (epoch != _bgStopEpoch) {
        return;  // cancelled (foregrounded) or already handled
    }
    _bgStopEpoch++;

    if (!_hasLeftStreamPage &&
        [UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        Log(LOG_I, @"Gracefully stopping stream before background suspension");
        NSLog(@"[InputDiag] background graceful stop: tearing stream down before suspension");
        // No budget left (expiration fallback), or no background task at all
        // (denied): never wait for the agent's ack.
        BOOL haveBudget = endTaskDelay > 0 && _bgGracefulStopTask != UIBackgroundTaskInvalid;
        [self returnToMainFrameAllowingBackgroundAutoResume:YES awaitAgent:haveBudget];
    }

    UIBackgroundTaskIdentifier task = _bgGracefulStopTask;
    _bgGracefulStopTask = UIBackgroundTaskInvalid;
    if (task != UIBackgroundTaskInvalid) {
        if (endTaskDelay > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(endTaskDelay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [[UIApplication sharedApplication] endBackgroundTask:task];
            });
        } else {
            [[UIApplication sharedApplication] endBackgroundTask:task];
        }
    }
}

- (void)endBackgroundGracefulStopTask {
    if (_bgGracefulStopTask != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:_bgGracefulStopTask];
        _bgGracefulStopTask = UIBackgroundTaskInvalid;
    }
}

// See the _sessionHeartbeatTimer ivar comment. Stops itself once the page is
// left or the connection ends abnormally — a heartbeat that kept beating past
// the connection's death would make the next session underestimate how long
// the host zombie still holds the pad slot.
- (void)startSessionHeartbeat {
    [_sessionHeartbeatTimer invalidate];
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    [defaults setDouble:[[NSDate date] timeIntervalSince1970] forKey:@"VoidStreamLastAliveAt"];
    __weak typeof(self) weakSelf = self;
    _sessionHeartbeatTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_hasLeftStreamPage || strongSelf->_connectionEndedAbnormally) {
            [timer invalidate];
            return;
        }
        [[NSUserDefaults standardUserDefaults] setDouble:[[NSDate date] timeIntervalSince1970]
                                                  forKey:@"VoidStreamLastAliveAt"];
    }];
}

- (void)expandSettingsView{
    self.mainFrameViewcontroller.settingsExpandedInStreamView = true; //notify mainFrameViewContorller that this is a setting expansion in stream view, some settings shall be disabled.
    [_dummyEventLink setPaused:YES]; // keep-alive off while the settings menu is up
    [self.mainFrameViewcontroller expandSettingsView];
}

// Anti-stutter keep-alive (upstream 689221f1/03cf4631): fire a no-op input
// event once per frame so Wi-Fi power save can't idle the uplink between
// real inputs, which shows up as periodic stutter on non-AWDL networks.
- (void)startDummyEventLinkIfEnabled {
    if (_settings.sendDummyEvent) {
        if (!_dummyEventLink) {
            _dummyEventLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(dummyEventTick:)];
            if (_settings.framerate.intValue > 0) {
                _dummyEventLink.preferredFramesPerSecond = _settings.framerate.intValue;
            }
            [_dummyEventLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        }
        _dummyEventLink.paused = NO;
    }
    else {
        [_dummyEventLink setPaused:YES];
    }
}

- (void)dummyEventTick:(CADisplayLink *)link {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        // Key 0xFF doesn't exist, so the host discards the event; it only
        // has to keep the input socket busy.
        LiSendKeyboardEvent(0xFF, KEY_ACTION_UP, 0);
    });
}

- (void)teardownDummyEventLink {
    // The runloop retains the link's target (self); invalidate is what
    // actually breaks the cycle — paused alone would leak this VC.
    [_dummyEventLink invalidate];
    _dummyEventLink = nil;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    BOOL isOverControl = [_shortEdgeOverControlRecognizers containsObject:gestureRecognizer];
    if (isOverControl || [_shortEdgePassiveRecognizers containsObject:gestureRecognizer]) {
        CustomEdgeSlideGestureRecognizer *edgeRecognizer = (CustomEdgeSlideGestureRecognizer *)gestureRecognizer;
        CGPoint location = [touch locationInView:gestureRecognizer.view];
        CGRect bounds = gestureRecognizer.view.bounds;
        // Must match the recognizer's own success window (EDGE_TOLERANCE): a touch
        // that can't possibly complete the gesture must not become a candidate.
        // The old code widened this to 24pt and pre-suppressed ALL OSC input for the
        // touch's whole lifetime (beginRightEdgeGestureSuppressionForTouch) — every
        // touch landing in the band froze the widgets, zeroed active sticks, and
        // left widgets that missed their touchesBegan computing stick offsets from
        // a stale anchor once the window lifted. The suppression machinery stays
        // dormant (never armed).
        CGFloat tolerance = edgeRecognizer.EDGE_TOLERANCE;
        BOOL withinEdge = NO;

        if (edgeRecognizer.edges & UIRectEdgeRight) {
            // Strict comparisons to match the recognizer's own success test
            // (CustomEdgeSlideGestureRecognizer touchesEnded).
            withinEdge = location.x > (CGRectGetMaxX(bounds) - tolerance);
        } else if (edgeRecognizer.edges & UIRectEdgeLeft) {
            withinEdge = location.x < tolerance;
        } else if (edgeRecognizer.edges & UIRectEdgeTop) {
            withinEdge = location.y <= tolerance;
        } else if (edgeRecognizer.edges & UIRectEdgeBottom) {
            withinEdge = location.y >= (CGRectGetMaxY(bounds) - tolerance);
        }

        if (!withinEdge) {
            return NO;
        }

        // Classify what sits under the touch. Two recognizers split the edge strip:
        //   - nothing / a UIControl / bare stream  → passive recognizer (observes,
        //     never delays or cancels the view's touches; decides on lift);
        //   - a tap-style OSC control (button widget of any slide mode, legacy
        //     face/shoulder/trigger/start/select layer) → over-control recognizer
        //     (delays the control's touchesBegan, decides within ~70–180ms);
        //   - a drag-style control (pad widget, legacy stick or d-pad) → neither.
        //     Dragging is that control's own language, so a leftward drag there is
        //     never an edge gesture (same rule as before this split).
        BOOL onTapControl = NO;
        BOOL onDragControl = NO;
        for (UIView *hitView = touch.view; hitView != nil; hitView = hitView.superview) {
            if ([hitView isKindOfClass:[OnScreenWidgetView class]]) {
                OnScreenWidgetView *widget = (OnScreenWidgetView *)hitView;
                if (widget.widgetType == WidgetTypeEnumButton) onTapControl = YES;
                else onDragControl = YES;
                break;
            }
        }
        if (!onTapControl && !onDragControl) {
            // Legacy CALayer OSC buttons don't appear as views.
            if ([self->_streamView pointHitsVisibleLegacyTapButton:location]) {
                onTapControl = YES;
            } else if ([self->_streamView pointHitsAnyVisibleLegacyOscButton:location]) {
                onDragControl = YES; // stick or d-pad layer
            }
        }
        if (onDragControl) {
            return NO;
        }
        if (isOverControl) {
            // Never withhold touches while the layout tool is open: dragging a
            // widget from the edge is the editor's primary interaction, and the
            // toggle is a no-op there anyway (toggleOscVisibility bails).
            if (self->_streamView.widgetToolOpened) {
                return NO;
            }
            return onTapControl;
        }
        return !onTapControl;
    }
    return YES;
}

- (void)edgeSlideGesture:(CustomEdgeSlideGestureRecognizer *)recognizer didFinishWithSuccess:(BOOL)success {
    [self->_streamView endRightEdgeGestureSuppression];
}

- (void)disconnectRemoteSession {
    Log(LOG_I, @"Settings view disconnect the session in stream view");
    [self returnToMainFrame];
    
}

- (void)disconnectAndQuitApp{
    // Quit the host app only after the stream is really being torn down (the
    // exit may wait for the agent's ack first), then the same ~1s the old
    // sleep(1.5) gave (sleep() takes whole seconds) for the stop to reach the host.
    // Strong self on purpose, as before: the VC is popped by then.
    [self afterExitTeardown:^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.mainFrameViewcontroller quitRunningApp];
        });
    }];
    [self returnToMainFrame];
}

- (void) connectionStarted {
    Log(LOG_I, @"Connection started");
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_hasConnectionStarted = YES;
        self->_streamSessionConnectionLive = YES;
        // A new connection's pads don't exist on the host yet: "active" waits
        // for ControllerSupport's gamepadsReady (connectionEstablished below
        // starts the count). Until then this keeps "away".
        self->_streamGamepadsReady = NO;
        [self emu_syncSession];              // a stream is up again: active (resume held until its gamepads are ready)
        [self beginStreamSessionActivity];
        self->_audioFollowSession = self.streamConfig.playAudioOnPC && VLAudioFollowsModeEnabled();
        self->_audioManual = AudioOutputAuto;
        if (!self->_audioFollowSession) VLSetStreamAudioMuted(NO);   // a session that doesn't follow is never muted
        [self audio_update];
        // Leave the spinner spinning until it's obscured by
        // the first frame of video.
        self->_stageLabel.hidden = YES;
        self->_tipLabel.hidden = YES;
        self->_spinner.hidden = YES;
        
        // Ensure correct view hierarchy before showing OSC
        if ([self->_settings.renderingBackend intValue] == RENDER_METAL && self.metalViewController) {
            [self.view sendSubviewToBack:self.metalViewController.view];
        }
        // For AVSB renderer, ensure streamView is at the back so OSC layers show
        if (self->_streamView && self->_streamView.superview) {
            [self.view sendSubviewToBack:self->_streamView];
        }
        // Video is about to appear: reveal the black backdrop (bottom-most).
        // The reConfig pass that normally does this ran during viewDidLoad,
        // BEFORE the Metal view/backdrop existed — without this, the strip
        // uncovered by the snap shift shows the themed background until the
        // next reConfig.
        if (self->_metalBackdropView && self->_metalBackdropView.superview) {
            [self.view sendSubviewToBack:self->_metalBackdropView];
            self->_metalBackdropView.hidden = NO;
        }

        // Decide the presentation before the OSC is shown, so a hidden OSC
        // never flashes up for a frame.
        [self osc_configureForStream];
        [self->_streamView showOnScreenControls];

        // Re-apply snap-to-top now that the view hierarchy is final-sized and
        // the Metal view (if any) exists — idempotent, covers any case where
        // the viewDidLoad-time application ran against pre-layout bounds.
        [self applySnapToTopIfNeeded];

        // 串流连接建立后，应用当前屏幕方向的方向锁定
        [self osc_applyLockForCurrentOrientation];
        
        // Dirty-session detection: the flag is raised while a stream connection
        // is live and only cleared on deliberate teardown. Seeing it already set
        // here means the previous connection ended without a graceful stop
        // (crash, force-kill, or a self-heal reconnect) — the host may then hold
        // a zombie gamepad slot that eats all OSC/controller input, so schedule
        // a protocol-level reattach. Must run BEFORE connectionEstablished sends
        // the first controller arrivals, so a kill in between still reads dirty.
        // See -reattachGamepadsAfterDirtySessionWithLastAlive:.
        BOOL previousSessionDirty;
        NSTimeInterval previousSessionLastAlive;
        {
            NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
            previousSessionDirty = [defaults boolForKey:@"VoidStreamSessionDirty"];
            // Snapshot the PREVIOUS session's heartbeat before this session
            // starts overwriting it below.
            previousSessionLastAlive = [defaults doubleForKey:@"VoidStreamLastAliveAt"];
            [defaults setBool:YES forKey:@"VoidStreamSessionDirty"];
            [defaults synchronize];
        }
        self->_connectionEndedAbnormally = NO;
        [self startSessionHeartbeat];

        [self->_controllerSupport connectionEstablished];

        if (previousSessionDirty) {
            NSLog(@"[InputDiag] previous session ended dirty — scheduling gamepad reattach");
            [self->_controllerSupport reattachGamepadsAfterDirtySessionWithLastAlive:previousSessionLastAlive];
        }

        if (self->_settings.statsOverlayEnabled) {
            self->_statsUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0f
                                                                       target:self
                                                                     selector:@selector(updateStatsOverlay)
                                                                     userInfo:nil
                                                                      repeats:YES];
        }
        
        // Start time and battery update timer (update every minute)
        [self restartTimeBatteryUpdateTimer];
    });
}

- (void)connectionTerminated:(int)errorCode {
    Log(LOG_I, @"Connection terminated: %d", errorCode);
    // No stream, no reason to keep the PC's audio on the virtual sink (the
    // agent link may outlive the stream during reconnects / error alerts).
    // A reconnect that starts streaming takes the route again.
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_audioFollowSession = NO;
        self->_audioManual = AudioOutputAuto;   // a manual choice ends with the stream
        [self audio_update];
    });

    unsigned int portFlags = LiGetPortFlagsFromTerminationErrorCode(errorCode);
    unsigned int portTestResults = LiTestClientConnectivity(CONN_TEST_SERVER, 443, portFlags);

    if (errorCode != ML_ERROR_GRACEFUL_TERMINATION) {
        _connectionEndedAbnormally = YES;
    }

    // This callback fires on a moonlight-common thread, not main. Capture the
    // StreamManager we're tearing down in a local strong ref: we stop it below on
    // this thread, and the main-queue block nils the ivar only if it still points
    // at this same manager. Nil-ing the ivar directly from the main block would
    // race the `[... stopStream]` at the tail (main could win and send stopStream
    // to nil → old connection never torn down), and could also clobber a fresh
    // manager a later reconnect installed.
    StreamManager* terminatedStreamMan = _streamMan;

    dispatch_async(dispatch_get_main_queue(), ^{
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        [self resetFinishedStreamCountdownToIdleIfNeeded];
        self->_streamSessionConnectionLive = NO;
        self->_streamGamepadsReady = NO;
        [self->_controllerSupport connectionTerminated];
        [self emu_syncSession];              // no stream (error alert, self-heal): the user can't be playing
        [self endStreamSessionActivity];
        
        NSString* title;
        NSString* message;
        
        if (portTestResults != ML_TEST_RESULT_INCONCLUSIVE && portTestResults != 0) {
            title = [LocalizationHelper localizedStringForKey:@"Connection Error"];
            message = @"Your device's session connection is being blocked. Streaming may not work while connected to this network.";
        }
        else {
            switch (errorCode) {
                case ML_ERROR_GRACEFUL_TERMINATION:
                    [self returnToMainFrame];
                    return;
                    
                case ML_ERROR_NO_VIDEO_TRAFFIC:
                    title = [LocalizationHelper localizedStringForKey:@"Connection Error"];
                    message = [LocalizationHelper localizedStringForKey:@"No video received from host."];
                    if (portFlags != 0) {
                        char failingPorts[256];
                        LiStringifyPortFlags(portFlags, "\n", failingPorts, sizeof(failingPorts));
                        message = [message stringByAppendingString:[LocalizationHelper localizedStringForKey:@"ConnectionFailedFirewall", failingPorts]];
                    }
                    break;
                    
                case ML_ERROR_NO_VIDEO_FRAME:
                    title = [LocalizationHelper localizedStringForKey:@"Connection Error"];
                    message = [LocalizationHelper localizedStringForKey: @"Your network connection isn't performing well. Reduce your video bitrate setting or try a faster connection."];
                    break;
                    
                case ML_ERROR_UNEXPECTED_EARLY_TERMINATION:
                case ML_ERROR_PROTECTED_CONTENT:
                    title = [LocalizationHelper localizedStringForKey:@"Connection Error"];
                    message = @"Something went wrong on your host PC when starting the stream.\n\nMake sure you don't have any DRM-protected content open on your host PC. You can also try restarting your host PC.\n\nIf the issue persists, try reinstalling your GPU drivers and GeForce Experience.";
                    break;
                    
                case ML_ERROR_FRAME_CONVERSION:
                    title = [LocalizationHelper localizedStringForKey:@"Connection Error"];
                    message = @"The host PC reported a fatal video encoding error.\n\nTry disabling HDR mode, changing the streaming resolution, or changing your host PC's display resolution.";
                    break;
                    
                default:
                {
                    NSString* errorString;
                    if (abs(errorCode) > 1000) {
                        // We'll assume large errors are hex values
                        errorString = [NSString stringWithFormat:@"%08X", (uint32_t)errorCode];
                    }
                    else {
                        // Smaller values will just be printed as decimal (probably errno.h values)
                        errorString = [NSString stringWithFormat:@"%d", errorCode];
                    }
                    
                    title = [LocalizationHelper localizedStringForKey: @"Connection Terminated"];
                    message = [LocalizationHelper localizedStringForKey: @"The connection was terminated, Error code: %@", errorString];
                    NSString* errorHint = VLTerminationHintForErrorCode(errorCode);
                    if (errorHint != nil) {
                        message = [message stringByAppendingFormat:@"\n\n%@", errorHint];
                    }
                    break;
                }
            }
        }
        
        // For offline/network class errors, self-heal instead of blocking.
        // ML_ERROR_CONTROL_DISCONNECT_TIMEOUT / ML_ERROR_CONTROL_UNEXPECTED_DISCONNECT
        // are the control stream dropping (host crash or network blip) — the same
        // class of failure, reported as a bare -1 before common-c 48c4572c.
        if (portFlags != 0 || errorCode == ETIMEDOUT || errorCode == ECONNREFUSED ||
            errorCode == ML_ERROR_CONTROL_DISCONNECT_TIMEOUT ||
            errorCode == ML_ERROR_CONTROL_UNEXPECTED_DISCONNECT) {
            // Drop the dead StreamManager so startStreamManager (guarded by
            // `if (_streamMan != nil) return`) can actually build a fresh one when
            // the host comes back. Without this, self-heal probes detect "online"
            // but the restart is a no-op and the stream never resumes. Only clear
            // if the ivar still points at the manager that just terminated.
            if (self->_streamMan == terminatedStreamMan) {
                self->_streamMan = nil;
            }
            [self updateOverlayText:[LocalizationHelper localizedStringForKey:@"Host offline. Retrying..."]];
            [self beginSelfHealReconnectLoopWithOverlay:NO];
        } else {
            UIAlertController* conTermAlert = [UIAlertController alertControllerWithTitle:title
                                                                                  message:message
                                                                           preferredStyle:UIAlertControllerStyleAlert];
            [Utils addHelpOptionToDialog:conTermAlert];
            [conTermAlert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Ok"] style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
                [self returnToMainFrame];
            }]];
            [self presentViewController:conTermAlert animated:YES completion:nil];
        }
    });

    [terminatedStreamMan stopStream];
}

- (void) stageStarting:(const char*)stageName {
    Log(LOG_I, @"Starting %s", stageName);
    return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString* lowerCase = [NSString stringWithFormat:@"%s ...", stageName];
        NSString* titleCase = [[[lowerCase substringToIndex:1] uppercaseString] stringByAppendingString:[lowerCase substringFromIndex:1]];
        [self->_stageLabel setText:titleCase];
        [self->_stageLabel sizeToFit];
        self->_stageLabel.center = CGPointMake(self.view.frame.size.width / 2, self->_stageLabel.center.y);
    });
}

- (void) stageComplete:(const char*)stageName {
}

- (void) stageFailed:(const char*)stageName withError:(int)errorCode portTestFlags:(int)portTestFlags {
    Log(LOG_I, @"Stage %s failed: %d", stageName, errorCode);

    _connectionEndedAbnormally = YES;

    unsigned int portTestResults = LiTestClientConnectivity(CONN_TEST_SERVER, 443, portTestFlags);

    // Callback thread, not main — capture the manager we're stopping so the main
    // block can nil the ivar by identity without racing the tail stopStream.
    // (See connectionTerminated: for the full rationale.)
    StreamManager* failedStreamMan = _streamMan;

    dispatch_async(dispatch_get_main_queue(), ^{
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        [self resetFinishedStreamCountdownToIdleIfNeeded];
        self->_streamSessionConnectionLive = NO;
        self->_streamGamepadsReady = NO;
        [self->_controllerSupport connectionTerminated];
        [self emu_syncSession];              // no stream (error alert, self-heal): the user can't be playing
        [self endStreamSessionActivity];
        
        NSString* message = [NSString stringWithFormat:@"%s failed with error %d", stageName, errorCode];
        if (portTestFlags != 0) {
            char failingPorts[256];
            LiStringifyPortFlags(portTestFlags, "\n", failingPorts, sizeof(failingPorts));
            message = [message stringByAppendingString:[LocalizationHelper localizedStringForKey:@"ConnectionFailedFirewall", failingPorts]];
        }
        if (portTestResults != ML_TEST_RESULT_INCONCLUSIVE && portTestResults != 0) {
            message = [message stringByAppendingString:[LocalizationHelper localizedStringForKey:@"!ML_TEST_RESULT_INCONCLUSIVE"]];
        }
        
        // For offline/network/timeout-like failures, enter self-heal instead of blocking with alert
        if (portTestFlags != 0 || errorCode == ETIMEDOUT || errorCode == ECONNREFUSED) {
            // See connectionTerminated: drop the dead StreamManager so the self-heal
            // loop can rebuild one once the host is reachable again — by identity, to
            // avoid clobbering a manager a concurrent reconnect may have installed.
            if (self->_streamMan == failedStreamMan) {
                self->_streamMan = nil;
            }
            [self updateOverlayText:[LocalizationHelper localizedStringForKey:@"Host offline. Retrying..."]];
            [self beginSelfHealReconnectLoopWithOverlay:NO];
        } else {
            UIAlertController* alert = [UIAlertController alertControllerWithTitle:[LocalizationHelper localizedStringForKey:@"Connection Failed"]
                                                                           message:message
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [Utils addHelpOptionToDialog:alert];
            [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Ok"] style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
                [self returnToMainFrame];
            }]];
            [self presentViewController:alert animated:YES completion:nil];
        }
    });

    [failedStreamMan stopStream];
}

- (void) launchFailed:(NSString*)message {
    Log(LOG_I, @"Launch failed: %@", message);
    
    dispatch_async(dispatch_get_main_queue(), ^{
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:[LocalizationHelper localizedStringForKey:@"Connection Error"]
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:alert];
        [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Ok"] style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [self returnToMainFrame];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor {
    Log(LOG_I, @"Rumble on gamepad %d: %04x %04x", controllerNumber, lowFreqMotor, highFreqMotor);
    
    [_controllerSupport rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
}

- (void) rumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTrigger rightTrigger:(uint16_t)rightTrigger {
    Log(LOG_I, @"Trigger rumble on gamepad %d: %04x %04x", controllerNumber, leftTrigger, rightTrigger);
    
    [_controllerSupport rumbleTriggers:controllerNumber leftTrigger:leftTrigger rightTrigger:rightTrigger];
}

- (void) setMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz {
    Log(LOG_I, @"Set motion state on gamepad %d: %02x %u Hz", controllerNumber, motionType, reportRateHz);
    
    [_controllerSupport setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
}

- (void) setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b {
    Log(LOG_I, @"Set controller LED on gamepad %d: l%02x%02x%02x", controllerNumber, r, g, b);
    
    [_controllerSupport setControllerLed:controllerNumber r:r g:g b:b];
}

- (void)connectionStatusUpdate:(int)status {
    Log(LOG_W, @"Connection status update: %d", status);

    // The stats overlay takes precedence over these warnings
    if (_statsUpdateTimer != nil) {
        return;
    }
    
    dispatch_async(dispatch_get_main_queue(), ^{
        switch (status) {
            case CONN_STATUS_OKAY:
                [self updateOverlayText:nil];
                break;
                
            case CONN_STATUS_POOR:
                if (self->_streamConfig.bitRate > 5000) {
                    [self updateOverlayText:[LocalizationHelper localizedStringForKey:@"Slow connection to PC, Reduce your bitrate"]];
                }
                else {
                    [self updateOverlayText:[LocalizationHelper localizedStringForKey:@"Poor connection to PC"]];
                }
                break;
        }
    });
}

- (void) updatePreferredDisplayMode:(BOOL)streamActive {
#if TARGET_OS_TV
    if (@available(tvOS 11.2, *)) {
        UIWindow* window = [[[UIApplication sharedApplication] delegate] window];
        AVDisplayManager* displayManager = [window avDisplayManager];
        
        // This logic comes from Kodi and MrMC
        if (streamActive) {
            int dynamicRange;
            
            if (LiGetCurrentHostDisplayHdrMode()) {
                dynamicRange = 2; // HDR10
            }
            else {
                dynamicRange = 0; // SDR
            }
            
            AVDisplayCriteria* displayCriteria = [[AVDisplayCriteria alloc] initWithRefreshRate:[_settings.framerate floatValue]
                                                                              videoDynamicRange:dynamicRange];
            displayManager.preferredDisplayCriteria = displayCriteria;
        }
        else {
            // Switch back to the default display mode
            displayManager.preferredDisplayCriteria = nil;
        }
    }
#endif
}

- (void) setHdrMode:(bool)enabled {
    Log(LOG_I, @"HDR is now: %s", enabled ? "active" : "inactive");
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updatePreferredDisplayMode:YES];
    });
}

- (void) videoContentShown {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_spinner stopAnimating];
        [self.view setBackgroundColor:[UIColor blackColor]];

        if (@available(iOS 15.0, *)) {
            // PiP is driven by the AVSampleBufferDisplayLayer content source. With
            // the Metal backend that layer exists but is never fed frames, so PiP
            // would show a blank window while keeping the app "active" in the
            // background — only offer PiP on the AVSB backend.
            if (self->_settings.enablePIP && [self->_settings.renderingBackend intValue] == RENDER_AVSB) {
                if (self->_streamMan && self->_streamMan.videoRenderer) {
                    Log(LOG_I, @"Setting up PiP with renderer: %p", self->_streamMan.videoRenderer);
                    [self setupPiPControllerWithRenderer:self->_streamMan.videoRenderer];
                } else {
                    Log(LOG_I, @"No renderer available for PiP setup");
                }
            }
        }
    });
}

- (void)didReceiveMemoryWarning
{
    [super didReceiveMemoryWarning];
    // Decoded 4K frames retained in already-consumed FrameQueue slots are the
    // biggest recreatable allocation we hold (up to ~15 IOSurface buffers).
    [[FrameQueue sharedInstance] purgeStaleSlots];
}

- (void)controllerSupport:(ControllerSupport *)controllerSupport gamepadsReadyChanged:(BOOL)ready {
    if (controllerSupport != _controllerSupport) return;   // a leaked previous pair
    if (_streamGamepadsReady == ready) return;
    _streamGamepadsReady = ready;
    NSLog(@"[InputDiag] gamepads %@ (stream live=%d)", ready ? @"ready" : @"not ready", _streamSessionConnectionLive);
    [self emu_syncSession];
}

- (void)gamepadPresenceChanged {
#if !TARGET_OS_TV
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

- (void)mousePresenceChanged {
#if !TARGET_OS_TV
    if (@available(iOS 14.0, *)) {
        [self setNeedsUpdateOfPrefersPointerLocked];
    }
#endif
}

- (void) streamExitRequested {
    Log(LOG_I, @"Gamepad combo requested stream exit");
    
    [self returnToMainFrame];
}

- (void)userInteractionBegan {
    // Disable hiding home bar when user is interacting.
    // iOS will force it to be shown anyway, but it will
    // also discard our edges deferring system gestures unless
    // we willingly give up home bar hiding preference.
    _userIsInteracting = YES;
#if !TARGET_OS_TV
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

- (void)userInteractionEnded {
    // Enable home bar hiding again if conditions allow
    _userIsInteracting = NO;
#if !TARGET_OS_TV
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

- (void)toggleStatsOverlay{
    // Toggle the values on the current in-memory settings object for a temporary effect
    _settings.statsOverlayEnabled = !_settings.statsOverlayEnabled;
    _settings.enableGraphs = _settings.statsOverlayEnabled;
    
    // Reconfigure the UI using the current in-memory settings, without reloading from disk
    [self reConfigStreamViewRealtimeAndReloadSettings:NO];
}

- (void)toggleMouseCapture{
    DataManager* dataMan = [[DataManager alloc] init];
    Settings *currentSettings = [dataMan retrieveSettings];
    
    if(currentSettings.localMousePointerMode.intValue == 0){
        currentSettings.localMousePointerMode = @1;
    }else{
        currentSettings.localMousePointerMode = @0;
    }
    
    
    [dataMan saveData];
    [self reConfigStreamViewRealtime];
}

- (void)toggleMouseVisible{
    DataManager* dataMan = [[DataManager alloc] init];
    Settings *currentSettings = [dataMan retrieveSettings];
    
    if(currentSettings.localMousePointerMode.intValue == 2){
        currentSettings.localMousePointerMode = @1;
    }else{
        currentSettings.localMousePointerMode = @2;
    }
    
    [dataMan saveData];
    [self reConfigStreamViewRealtime];
}

#if !TARGET_OS_TV
// Require a confirmation when streaming to activate a system gesture
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    return UIRectEdgeAll;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
        /* Turnoff the fullscreen mode
    if ( [_controllerSupport getConnectedGamepadCount] > 0 && [_streamView getCurrentOscState] == OnScreenControlsLevelOff &&
        _userIsInteracting == NO) {
        // Autohide the home bar when a gamepad is connected
        // and the on-screen controls are disabled. We can't
        // do this all the time because any touch on the display
        // will cause the home indicator to reappear, and our
        // preferredScreenEdgesDeferringSystemGestures will also
        // be suppressed (leading to possible errant exits of the
        // stream).
        return YES;
    }
    
    return NO;*/
    return YES;
}

- (BOOL)shouldAutorotate {
    if ([self osc_editorRotationLocked]) { return NO; } // honored on iOS < 16
    if ([self stream_orientationLockActive]) { return NO; }
    return YES;
}

// The OSC layout editor is presented OverCurrentContext, so UIKit consults THIS
// presenter (not the editor) for orientation. Honor the editor's rotation lock
// here so locking it actually freezes the screen while editing.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    if ([self osc_editorRotationLocked]) {
        return [self osc_lockedOrientationMask];
    }
    if ([self stream_orientationLockActive]) {
        return gStreamOrientationLockedMask;
    }
    return [super supportedInterfaceOrientations]; // unchanged default when not locked
}

- (BOOL)osc_editorRotationLocked {
    UIViewController *presented = self.presentedViewController;
    return [presented isKindOfClass:[LayoutOnScreenControlsViewController class]]
        && [(LayoutOnScreenControlsViewController *)presented isRotationLocked];
}

- (UIInterfaceOrientationMask)osc_lockedOrientationMask {
    UIInterfaceOrientation cur = UIInterfaceOrientationUnknown;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = self.view.window.windowScene;
        if (scene) { cur = scene.interfaceOrientation; }
    }
    switch (cur) {
        case UIInterfaceOrientationLandscapeLeft:      return UIInterfaceOrientationMaskLandscapeLeft;
        case UIInterfaceOrientationLandscapeRight:     return UIInterfaceOrientationMaskLandscapeRight;
        case UIInterfaceOrientationPortrait:           return UIInterfaceOrientationMaskPortrait;
        case UIInterfaceOrientationPortraitUpsideDown: return UIInterfaceOrientationMaskPortraitUpsideDown;
        default: break;
    }
    return (self.view.bounds.size.width > self.view.bounds.size.height)
        ? UIInterfaceOrientationMaskLandscape
        : UIInterfaceOrientationMaskPortrait;
}

- (BOOL)prefersPointerLocked {
    // Pointer lock breaks the UIKit mouse APIs, which is a problem because
    // GCMouse is horribly broken on iOS 14.0 for certain mice. Only lock
    // the cursor if there is a GCMouse present.
    return ([GCMouse mice].count > 0) && [_settings localMousePointerMode].intValue == 0;
}
#endif

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    
    if (_isRestoringFromPiP) {
        Log(LOG_I, @"View size changed during PiP restore, skipping redundant reconfiguration.");
        return;
    }

    Log(LOG_I, @"View size changed, terminating stream");
    
    double delayInSeconds = 0.2;
    if (_delayedRemoveExtScreen) {
        dispatch_block_cancel(_delayedRemoveExtScreen);
    }
    dispatch_block_t block = dispatch_block_create(0, ^{
        [self handleViewResize];
        [self osc_reevaluateAutoDetectApplicabilityAfterLayout];
        [self applySnapToTopIfNeeded];
        // Update time and battery display layout after rotation
        [self updateTimeBatteryDisplay];
        // 通知编辑界面优先应用方向锁定（其内部会重载UI）
        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        [nc postNotificationName:@"ScreenChanged" object:self];
    });
    _delayedRemoveExtScreen = block;
    dispatch_time_t delayTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayInSeconds * NSEC_PER_SEC));
    dispatch_after(delayTime, dispatch_get_main_queue(), block);
}

@end
