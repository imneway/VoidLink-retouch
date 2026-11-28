//
//  StreamFrameViewController.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/18/14.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//
//  Modified by True砖家 since 2024.6.26
//  Copyright © 2024 True砖家 @ Bilibili. All rights reserved.
//

#import "Connection.h"
#import "FloatBuffer.h"
#import "ImGuiRenderer.h"
#import "MetalViewController.h"
#import "StreamConfiguration.h"
#import "StreamView.h"
#import "LayoutOnScreenControlsViewController.h"
#import "MainFrameViewController.h"
#import "StreamManager.h"
#import "CustomEdgeSlideGestureRecognizer.h"

#import <AVKit/AVKit.h>
#import <UIKit/UIKit.h>

#if TARGET_OS_TV
@import GameController;

@interface StreamFrameViewController : GCEventViewController <ConnectionCallbacks, ControllerSupportDelegate, UserInteractionDelegate, UIScrollViewDelegate, AVPictureInPictureControllerDelegate>
#else
@interface StreamFrameViewController : UIViewController <ConnectionCallbacks, ControllerSupportDelegate, UserInteractionDelegate, UIScrollViewDelegate, ToolboxSpecialEntryDelegate, AVPictureInPictureControllerDelegate, UIAdaptivePresentationControllerDelegate, UIGestureRecognizerDelegate, CustomEdgeSlideGestureRecognizerDelegate>

#endif
@property (nonatomic) StreamManager* streamMan;
@property (nonatomic) StreamConfiguration* streamConfig;
@property (nonatomic, strong) AVPictureInPictureController *pipController API_AVAILABLE(ios(9.0));
@property (nonatomic, strong) AVPictureInPictureControllerContentSource *pipContentSource API_AVAILABLE(ios(15.0)); // Needed for iOS 15+ layer-based PiP
@property (nonatomic, assign) MainFrameViewController *mainFrameViewcontroller;

@property (nonatomic, strong) MetalViewController *metalViewController;
@property (nonatomic, strong) ImGuiRenderer *imguiView;

-(void)updatePreferredDisplayMode:(BOOL)streamActive;
-(void)reConfigStreamViewRealtime:(BOOL)reloadSettings;
- (void)setUserInteractionEnabledForStreamView:(bool)enabled;
- (bool)shallDisableGyroHotSwitch;

#if !TARGET_OS_TV
// Screen ratio as the settings sidebar edits it mid-stream. With auto
// detection the choice belongs to the game on top (or, with no game named, to
// this stream) and Auto is a real choice; without it the sidebar edits the
// persisted global ratio, as before.
typedef NS_ENUM(NSInteger, StreamRatioChoice) {
    StreamRatioChoiceSixteenNine = 0,
    StreamRatioChoiceFull = 1,
    StreamRatioChoiceAuto = 2,
};
- (BOOL)ratioChoiceOffersAuto;
// The game the choice is remembered for (lower-cased exe), nil when none.
- (NSString *)ratioChoiceGame;
- (StreamRatioChoice)ratioChoice;
- (void)setRatioChoice:(StreamRatioChoice)choice;
// The sidebar's snap-to-top switch changed (NSUserDefaults already written).
- (void)snapToTopSettingChanged;
#endif

@end
