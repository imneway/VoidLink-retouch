//
//  ControllerSupport.h
//  Moonlight
//
//  Created by Cameron Gutman on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamConfiguration.h"
#import "VoidController.h"

@class OnScreenControls;
@class ControllerSupport;

// Host-input gate for the stream's exit wait (StreamFrameViewController holds the
// stream up until the host agent has parked the emulator): while set, physical
// mouse / keyboard and gyro (motion, stick, mouse) send nothing, so no click or
// key can hand the emulator its focus back. The gamepad stays connected. Main
// thread writes; any thread reads.
FOUNDATION_EXPORT void VLSetHostInputSuspended(BOOL suspended);
FOUNDATION_EXPORT BOOL VLHostInputSuspended(void);

@protocol ControllerSupportDelegate <NSObject>

- (void)gamepadPresenceChanged;
- (void)mousePresenceChanged;
- (void)streamExitRequested;
// Main queue. YES once, per stream connection, when every pad VoidLink presents
// (OSC pad when enabled, physical controllers) has announced its arrival on
// this connection, no dirty-session reattach cycle is pending or mid-replug,
// and a settle delay for Windows PnP has passed. Latched until the connection
// ends (NO again from connectionEstablished / connectionTerminated / cleanup).
// "Pause Emulator When Away" holds "active" until this says YES, so the
// emulator is never resumed onto a missing or about-to-be-replugged pad.
- (void)controllerSupport:(ControllerSupport *)controllerSupport gamepadsReadyChanged:(BOOL)ready;

@end

@interface ControllerSupport : NSObject

@property (readonly) bool shallDisableGyroHotSwitch;

// Runtime motion-event suspension driven by on-screen GYRO/GYROPAUSE buttons.
// When `hasMotionControlButton` is YES, motion events emit only while at least
// one GYRO button is held (and no GYROPAUSE button is held). When NO, the
// legacy always-on behavior under the user's GyroMode setting is preserved.
// Designed for "press R2 to aim" patterns — see CommandManager.motionControlButtonCmds.
// Two registration flags so emission semantics match user intuition for each
// widget type:
//   GYRO widget present     → default OFF, hold a GYRO button to enable
//   GYROPAUSE widget present → default ON,  hold a GYROPAUSE button to suspend
//   Both present            → AND of the two
//   Neither                 → legacy always-on behavior
@property (atomic, assign) BOOL hasGyroToggleButton;
@property (atomic, assign) BOOL hasGyroPauseButton;
// Persistent stream-view gyro switch (NSUserDefaults @"forceGyroEnabled").
// If the key exists, YES forces emission past the hold gate, while NO suppresses
// passive legacy emission. Explicit GYRO widgets can still enable gyro while
// the stream-view switch is OFF.
@property (atomic, assign) BOOL forceGyroEnabled;
- (void) pushMotionButtonHold;
- (void) popMotionButtonHold;
- (void) pushMotionButtonPause;
- (void) popMotionButtonPause;
- (void) resetMotionButtonHolds;
// Call before reloading on-screen widgets so the registration flags
// accurately reflect the new layout. Without this, a previous session's
// GYRO widgets would keep gyro emission gated behind a hold count of 0.
- (void) clearMotionControlButtonRegistration;

// Notification posted when gyro-related settings (mapGyroTo, gyroSensitivity,
// gyroInvertPitch, gyroInvertYaw) change in Settings. ControllerSupport
// observes it to apply the new values mid-stream without requiring reconnect.
extern NSString* const VoidGyroSettingsDidChangeNotification;

-(id) initWithConfig:(StreamConfiguration*)streamConfig delegate:(id<ControllerSupportDelegate>)delegate;
-(void) connectionEstablished;
// A new stream connection is about to start (before the StreamManager runs):
// arrivals from the previous one are forgotten.
-(void) connectionStarting;
// The stream connection ended (terminated or failed). Readiness drops to NO,
// and every pad must announce its arrival again on the next connection.
-(void) connectionTerminated;
// See -controllerSupport:gamepadsReadyChanged:. Main thread.
@property (nonatomic, readonly) BOOL gamepadsReady;
// lastAliveEpochSeconds: heartbeat timestamp (timeIntervalSince1970) of the
// previous session's last confirmed-alive moment, or 0 if unknown. Used to
// aim the reattach cycles right after the host's ~10s zombie-session window.
-(void) reattachGamepadsAfterDirtySessionWithLastAlive:(NSTimeInterval)lastAliveEpochSeconds;

-(void) initAutoOnScreenControlMode:(OnScreenControls*)osc;
-(void) cleanup;
-(VoidController*) getOscController;

-(void) updateLeftStick:(VoidController*)controller x:(short)x y:(short)y;
-(void) updateRightStick:(VoidController*)controller x:(short)x y:(short)y;

-(void) updateLeftTrigger:(VoidController*)controller left:(unsigned char)left;
-(void) updateRightTrigger:(VoidController*)controller right:(unsigned char)right;
-(void) updateTriggers:(VoidController*)controller left:(unsigned char)left right:(unsigned char)right;

-(void) updateButtonFlags:(VoidController*)controller flags:(int)flags;
-(void) setButtonFlag:(VoidController*)controller flags:(int)flags;
-(void) clearButtonFlag:(VoidController*)controller flags:(int)flags;

-(void) updateFinished:(VoidController*)controller;

-(void) rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor;
-(void) rumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTrigger rightTrigger:(uint16_t)rightTrigger;
-(void) setMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz;
-(void) setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b;

-(uint16_t) getActiveGamepadMask;

+(int) getConnectedGamepadMask:(StreamConfiguration*)streamConfig;

-(NSUInteger) getConnectedGamepadCount;

-(void)updateControllerSupport:(StreamConfiguration*)streamConfig delegate:(id<ControllerSupportDelegate>)delegate;

@end
