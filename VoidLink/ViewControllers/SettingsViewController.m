//
//  SettingsViewController.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/27/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//
//  Modified by True砖家 since 2024.6.1
//  Copyright © 2024 True砖家 @ Bilibili. All rights reserved.
//

#import "SettingsViewController.h"
#import "HostStateClient.h"
#import "Connection.h"
#import "TemporarySettings.h"
#import "DataManager.h"
#import "ControllerSupport.h"   // VoidGyroSettingsDidChangeNotification
#import "ThemeManager.h"
#import "Plot.h"
#import "VoidLink-Swift.h"

#import <UIKit/UIGestureRecognizerSubclass.h>
#import <VideoToolbox/VideoToolbox.h>
#import <AVFoundation/AVFoundation.h>

#import "LocalizationHelper.h"
#import "StreamView.h"
#import "GameAspectMemory.h"
#import "StreamFrameViewController.h"
#import "StreamGestureBindings.h"
#import "OSCAnchorOverlay.h"

static NSString *const VLPullDownButtonIdentifier = @"pullDownButton";

static UIButtonConfiguration *VLPullDownButtonConfiguration(NSString *symbolName) {
    UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
    config.image = [UIImage systemImageNamed:symbolName
                           withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold]];
    config.imagePlacement = NSDirectionalRectEdgeTrailing;
    config.imagePadding = 6;
    config.baseForegroundColor = [ThemeManager sidebarAccent];
    config.contentInsets = NSDirectionalEdgeInsetsMake(6, 8, 6, 0);
    config.titleLineBreakMode = NSLineBreakByTruncatingTail;
    return config;
}

static void VLSetPullDownTitle(UIButton *button, NSString *title) {
    UIButtonConfiguration *config = button.configuration;
    config.attributedTitle = [[NSAttributedString alloc] initWithString:title ?: @""
                                                             attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:17]}];
    button.configuration = config;
}

// Stands in for a UISegmentedControl whose options don't fit on one line.
// The segmented control stays the model: hidden, still holding the selection
// and still wired to its targets, so every caller keeps reading and setting
// selectedSegmentIndex / enabled. The button mirrors it through KVO, and the
// menu is rebuilt each time it opens so per-segment enabled state is current.
@interface VLSegmentPullDownButton : UIButton
@property (nonatomic, strong) UISegmentedControl *segmentedControl;
- (void)refreshFromSegmentedControl;
@end

@implementation VLSegmentPullDownButton

static void *VLSegmentPullDownKVOContext = &VLSegmentPullDownKVOContext;

- (void)setSegmentedControl:(UISegmentedControl *)segmentedControl {
    if (_segmentedControl) {
        [_segmentedControl removeObserver:self forKeyPath:@"selectedSegmentIndex" context:VLSegmentPullDownKVOContext];
        [_segmentedControl removeObserver:self forKeyPath:@"enabled" context:VLSegmentPullDownKVOContext];
    }
    _segmentedControl = segmentedControl;
    if (!segmentedControl) return;
    [segmentedControl addObserver:self forKeyPath:@"selectedSegmentIndex" options:0 context:VLSegmentPullDownKVOContext];
    [segmentedControl addObserver:self forKeyPath:@"enabled" options:0 context:VLSegmentPullDownKVOContext];
    __weak typeof(self) weakSelf = self;
    UIDeferredMenuElement *items = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        completion([weakSelf menuItems] ?: @[]);
    }];
    self.menu = [UIMenu menuWithTitle:@"" children:@[items]];
    self.showsMenuAsPrimaryAction = YES;
    [self refreshFromSegmentedControl];
}

- (NSArray<UIMenuElement *> *)menuItems {
    UISegmentedControl *segmented = self.segmentedControl;
    NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];
    for (NSInteger i = 0; i < (NSInteger)segmented.numberOfSegments; i++) {
        NSString *title = [segmented titleForSegmentAtIndex:i];
        if (title.length == 0) continue;
        __weak typeof(self) weakSelf = self;
        UIAction *item = [UIAction actionWithTitle:title image:nil identifier:nil handler:^(__kindof UIAction *action) {
            UISegmentedControl *control = weakSelf.segmentedControl;
            if (!control || control.selectedSegmentIndex == i) return;
            control.selectedSegmentIndex = i;
            [control sendActionsForControlEvents:UIControlEventValueChanged];
            [weakSelf refreshFromSegmentedControl];
        }];
        item.state = segmented.selectedSegmentIndex == i ? UIMenuElementStateOn : UIMenuElementStateOff;
        if (![segmented isEnabledForSegmentAtIndex:i]) item.attributes = UIMenuElementAttributesDisabled;
        [items addObject:item];
    }
    return items;
}

- (void)refreshFromSegmentedControl {
    UISegmentedControl *segmented = self.segmentedControl;
    NSInteger index = segmented.selectedSegmentIndex;
    NSString *title = (index >= 0 && index < (NSInteger)segmented.numberOfSegments) ? [segmented titleForSegmentAtIndex:index] : @"";
    VLSetPullDownTitle(self, title);
    self.enabled = segmented.isEnabled;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context != VLSegmentPullDownKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    [self refreshFromSegmentedControl];
}

- (void)dealloc {
    self.segmentedControl = nil;
}

@end

@implementation SettingsViewController {
    BOOL _screenRatioScoped;           // ratio row edits the live stream's choice (Auto / 16:9 / Full)
    NSString *_screenRatioBaseTitle;
    UISwitch *_streamTouchBlockSwitch;
    UIStackView *_streamTouchBlockStack;
    UIStackView *_modeSwitchCornerStack;
    UISwitch *_modeSwitchCornerSwitch;
    UIStackView *_oscAnchorStack;
    UIButton *_oscAnchorButton;
    UIStackView *_emulatorAutoPauseStack;
    UISwitch *_emulatorAutoPauseSwitch;
    UIStackView *_swapXyStack;
    // Rows that depend on the row above them: indented 16pt in their group.
    NSSet<NSString *> *_childStackIdentifiers;
    NSMapTable<UIButton *, NSLayoutConstraint *> *_infoButtonLeadingConstraints;
    NSHashTable<VLSegmentPullDownButton *> *_pullDownButtons; // weak
    BOOL _settingsLayoutRefreshScheduled;
    UISwitch *_audioFollowsModeSwitch;
    NSLayoutConstraint *parentStackLeadingConstraint;
    NSLayoutConstraint *parentStackWidthConstraint;
    
    NSInteger _bitrate;
    NSInteger _lastSelectedResolutionIndex;
    bool justEnteredSettingsView;
    CustomEdgeSlideGestureRecognizer *slideToCloseSettingsViewRecognizer;
    NSMutableDictionary *_settingStackDict;
    NSMutableArray *_favoriteSettingStackIdentifiers;
    bool settingStackWillBeRelocatedToLowestPosition;
    uint8_t currentSettingsMenuMode;
    UIView *snapshot;
    UIStackView* capturedStack;
    CADisplayLink *_autoScrollDisplayLink;
    CGFloat _scrollSpeed;
    CGFloat _currentRefreshRate;
    MenuSectionView *touchAndControlSection;
    MenuSectionView *controllerSection;
    MenuSectionView *videoSection;
    MenuSectionView *otherSection;
    MenuSectionView *experimentalSection;
    NSMutableSet* hiddenStacks;
    UIStackView *_physicalControllerComboStack;
    UILabel *_physicalControllerComboSummaryLabel;
    UIButton *_physicalControllerComboConfigureButton;
    // Gesture table (StreamGestureBindings), rebuilt by layoutSections.
    MenuSectionView *_gesturesSection;
    NSMutableDictionary<NSNumber *, UIStackView *> *_gestureRowStacks;   // action -> row
    NSMutableDictionary<NSNumber *, UIButton *> *_gestureTriggerButtons; // action -> trigger menu button
    UIStackView *_gestureCommandTargetStack;
    UIButton *_gestureCommandTargetButton;
}

@dynamic overrideUserInterfaceStyle;


//static NSString* bitrateFormat;
static const int bitrateTable[] = {
    500,
    1000,
    1500,
    2000,
    2500,
    3000,
    4000,
    5000,
    6000,
    7000,
    8000,
    9000,
    10000,
    11000,
    12000,
    13000,
    14000,
    15000,
    16000,
    17000,
    18000,
    19000,
    20000,
    21000,
    22000,
    23000,
    24000,
    25000,
    26000,
    27000,
    28000,
    29000,
    30000,
    31000,
    32000,
    33000,
    34000,
    35000,
    36000,
    37000,
    38000,
    39000,
    40000,
    41000,
    42000,
    43000,
    44000,
    45000,
    46000,
    47000,
    48000,
    49000,
    50000,
    50000,
    51000,
    52000,
    53000,
    54000,
    55000,
    56000,
    57000,
    58000,
    59000,
    60000,
    61000,
    62000,
    63000,
    64000,
    65000,
    66000,
    67000,
    68000,
    69000,
    70000,
    80000,
    90000,
    100000,
    110000,
    120000,
    130000,
    140000,
    150000,
    160000,
    170000,
    180000,
    200000,
    220000,
    240000,
    260000,
    280000,
    300000,
    320000,
    340000,
    360000,
    380000,
    400000,
    420000,
    440000,
    460000,
    480000,
    500000,
    520000,
    540000,
    560000,
    580000,
    600000,
    620000,
    640000,
    660000,
    680000,
    700000,
    720000,
    740000,
    760000,
    780000,
    800000,
    820000,
    840000,
    860000,
    880000,
    900000,
    920000,
    940000,
    960000,
    980000,
    1000000,
};

const int RESOLUTION_TABLE_SIZE = 6;
const int RESOLUTION_TABLE_CUSTOM_INDEX = RESOLUTION_TABLE_SIZE - 1;
CGSize resolutionTable[RESOLUTION_TABLE_SIZE];

-(uint16_t)controllerTypeToSegmentIndex:(uint16_t)type{
    uint16_t index;
    switch (type) {
        case LI_CTYPE_XBOX:
            index = 0;
            break;
        case LI_CTYPE_PS:
            index = 1;
            break;
        default:
            index = 2;
            break;
    }
    return index;
}

-(uint16_t)segmentIndexToControllerType:(uint16_t)index{
    uint16_t type;
    switch (index) {
        case 0:
            type = LI_CTYPE_XBOX;
            break;
        case 1:
            type = LI_CTYPE_PS;
            break;
        default:
            type = LI_CTYPE_UNKNOWN;
            break;
    }
    return type;
}

-(int)getSliderValueForBitrate:(NSInteger)bitrate {
    int i;
    
    for (i = 0; i < (sizeof(bitrateTable) / sizeof(*bitrateTable)); i++) {
        if (bitrate <= bitrateTable[i]) {
            return i;
        }
    }
    
    // Return the last entry in the table
    return i - 1;
}

// This view is rooted at a ScrollView. To make it scrollable,
// we'll update content size here.
-(void)viewDidLayoutSubviews {
    CGFloat highestViewY = 0;
    
    // Enumerate the scroll view's subviews looking for the
    // highest view Y value to set our scroll view's content
    // size.
    
    for (UIView* view in self.scrollView.subviews) {
        // UIScrollViews have 2 default child views
        // which represent the horizontal and vertical scrolling
        // indicators. Ignore any views we don't recognize.
        if (![view isKindOfClass:[UILabel class]] &&
            ![view isKindOfClass:[UISegmentedControl class]] &&
            ![view isKindOfClass:[UISlider class]]) {
            continue;
        }
        
        CGFloat currentViewY = view.frame.origin.y + view.frame.size.height;
        if (currentViewY > highestViewY) {
            highestViewY = currentViewY;
        }
    }
    
    // Add a bit of padding so the view doesn't end right at the button of the display
    self.scrollView.contentSize = CGSizeMake(self.scrollView.contentSize.width, _parentStack.frame.size.height + [self getStandardNavBarHeight] + 20);
    [self updateInfoButtonPositions];
    double delayInSeconds = 3;
    // Convert the delay into a dispatch_time_t value
    dispatch_time_t delayTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayInSeconds * NSEC_PER_SEC));
    // Perform some task after the delay
    dispatch_after(delayTime, dispatch_get_main_queue(), ^{// Code to execute after the delay
        // [self updateResolutionAccordingly];
    });
}

// Adjust the subviews for the safe area on the iPhone X.
- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
}

BOOL isCustomResolution(int resolutionSelected) {
    return resolutionSelected == RESOLUTION_TABLE_CUSTOM_INDEX;
}

+ (bool)isLandscapeNow {
    return CGRectGetWidth([[UIScreen mainScreen]bounds]) > CGRectGetHeight([[UIScreen mainScreen]bounds]);
}

- (bool)isFullScreenRequired {
    NSDictionary *infoDictionary = [[NSBundle mainBundle] infoDictionary];
    NSNumber *requiresFullScreen = infoDictionary[@"UIRequiresFullScreen"];
    
    if (requiresFullScreen != nil) {
        return [requiresFullScreen boolValue];
    }
    // Default behavior if the key is not set
    return true;
}

- (bool)isAirPlayEnabled{
    return [self.externalDisplayModeSelector selectedSegmentIndex] == 1;
}

- (void)updateResolutionTable{
    if(self.mainFrameViewController.settingsExpandedInStreamView) return;

    NSInteger externalDisplayMode = [self.externalDisplayModeSelector selectedSegmentIndex];
    // 调用主界面方法统一填充 resolutionTable
    [self.mainFrameViewController fillResolutionTable:resolutionTable externalDisplayMode:externalDisplayMode];

    [self updateResolutionDisplayLabel];
}

// this will also be called back when device orientation changes
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    double delayInSeconds = 0.7;
    // Convert the delay into a dispatch_time_t value
    dispatch_time_t delayTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayInSeconds * NSEC_PER_SEC));
    // Perform some task after the delay
    dispatch_after(delayTime, dispatch_get_main_queue(), ^{// Code to execute after the delay
        [self updateResolutionTable];
    });
}

- (void)viewWillAppear:(BOOL)animated{
    [super viewWillAppear:NO];
    [self updateParentStackHorizontalConstraints];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(deviceOrientationDidChange:) // handle orientation change since i made portrait mode available
                                                 name:UIDeviceOrientationDidChangeNotification
                                               object:nil];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        if(self.mainFrameViewController.settingsExpandedInStreamView){
            NSInteger responseCode = [self.mainFrameViewController requestForBitrate:self->_bitrate];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self widget:self.bitrateSlider setEnabled:responseCode == 200];
            });
        }
        else dispatch_async(dispatch_get_main_queue(), ^{[self widget:self.bitrateSlider setEnabled:true];});
    });
 }

- (void)viewDidAppear:(BOOL)animated{
    [super viewDidAppear:NO];
    [self updateResolutionTable];
    [self.customResolutionSwitch addTarget:self action:@selector(customResolutionSwitched:) forControlEvents:UIControlEventValueChanged];
    
    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings *currentSettings = [dataMan getSettings];

    //CGSize currentResolution = CGSizeMake(currentSettings.width.intValue, currentSettings.height.intValue);
    [self.customResolutionSwitch setOn: isCustomResolution(currentSettings.resolutionSelected.intValue)];
    [self.resolutionSelector setEnabled:!self.customResolutionSwitch.isOn];
}

- (void)viewWillDisappear:(BOOL)animated{
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidDisappear:(BOOL)animated{
    [super viewDidDisappear:NO];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"SettingsViewClosedNotification" object:self]; // notify other view that settings view just closed
}


- (SettingsMenuMode)getSettingsMenuMode{
    return currentSettingsMenuMode;
}

- (void)edgeSwiped {
    [self.mainFrameViewController closeSettingViewAnimated:YES];
}

- (BOOL)isIPhone {
    return [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone;
}

- (CGFloat)getStandardNavBarHeight{
    return [self isIPhone] ? UINavigationBarHeightIPhone : UINavigationBarHeightIPad;
}


- (void)initParentStack{
    self.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    // 可选：确保 scrollView 开启垂直滚动
    self.scrollView.alwaysBounceVertical = YES;
    self.scrollView.showsVerticalScrollIndicator = NO;

    /*
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        // [self.scrollView.topAnchor constraintEqualToAnchor:],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
     */

    _parentStack = [[UIStackView alloc] init];
    _parentStack.axis = UILayoutConstraintAxisVertical;
    _parentStack.spacing = 0;
    _parentStack.translatesAutoresizingMaskIntoConstraints = NO;
    // Favorites list the rows directly, so the list itself is the one card;
    // in All mode each MenuSectionView draws its own card.
    if (currentSettingsMenuMode != AllSettings) {
        _parentStack.backgroundColor = [ThemeManager sidebarCard];
        _parentStack.layer.cornerRadius = 12;
        _parentStack.layer.cornerCurve = kCACornerCurveContinuous;
        _parentStack.layoutMargins = UIEdgeInsetsMake(4, MenuSectionRowInset, 4, MenuSectionRowInset);
        _parentStack.layoutMarginsRelativeArrangement = YES;
    }
    [self.scrollView addSubview:_parentStack];
    
    [NSLayoutConstraint activateConstraints:@[
        [_parentStack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant: currentSettingsMenuMode == AllSettings ? [self getStandardNavBarHeight] : [self getStandardNavBarHeight]+10],
        [_parentStack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-20],
    ]];

    [self updateParentStackHorizontalConstraints];
}

-(void)deviceOrientationDidChange:(NSNotification *)notification {
    [self updateParentStackHorizontalConstraints];
}

- (void)updateParentStackHorizontalConstraints{
    if(![self isIPhone]){
        [NSLayoutConstraint activateConstraints:@[
            [_parentStack.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor constant: 0], //mark: settingMenuLayout
            [_parentStack.widthAnchor constraintEqualToAnchor:self.view.widthAnchor constant:-24] // cards sit 12pt in from the sidebar edges
        ]];
        return;
    }
    
    UIWindow *keyWindow = [UIApplication sharedApplication].windows.firstObject;
    
    if (@available(iOS 13.0, *)) {
        if(parentStackWidthConstraint && parentStackLeadingConstraint) [NSLayoutConstraint deactivateConstraints:@[parentStackLeadingConstraint, parentStackWidthConstraint]];
        UIInterfaceOrientation currentOrientation = keyWindow.windowScene.interfaceOrientation;
        switch (currentOrientation) {
            case UIInterfaceOrientationLandscapeRight:
                parentStackLeadingConstraint = [_parentStack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:0];
                parentStackWidthConstraint = [_parentStack.widthAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.widthAnchor constant:-12];
                break;
            default:
                parentStackLeadingConstraint = [_parentStack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:12];
                parentStackWidthConstraint = [_parentStack.widthAnchor constraintEqualToAnchor:self.view.widthAnchor constant:-24];
                break;
        }
        [NSLayoutConstraint activateConstraints:@[parentStackLeadingConstraint, parentStackWidthConstraint]];
    } else {
        // Fallback on earlier versions
    }
    
    
    double delayInSeconds = 0.05;
    dispatch_time_t popTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayInSeconds * NSEC_PER_SEC));
    dispatch_after(popTime, dispatch_get_main_queue(), ^{
        [self hideOverlappedDynamicLabels];
    });
}


- (UIButton* )findInfoButtonFromStack:(UIStackView* )stack{
    UIButton* button;
    for(UIView *view in stack.subviews){
        if([view isKindOfClass:[UIButton class]] && [view.accessibilityIdentifier isEqualToString:@"infoButton"]) button = (UIButton* )view;
    }
    return button;
}

- (UILabel* )findDynamicLabelFromStack:(UIStackView* )stack{
    UILabel* label;
    for(UIView *view in stack.subviews){
        if([view isKindOfClass:[UILabel class]] && [view.accessibilityIdentifier isEqualToString:@"dynamicLabel"]) label = (UILabel* )view;
    }
    return label;
}

// The row's title: the stack's first label, or the first label of its first
// nested row (pull-down rows and label + switch rows).
- (UILabel *)titleLabelForStack:(UIStackView *)stack {
    UIView *first = stack.arrangedSubviews.firstObject;
    if ([first isKindOfClass:[UILabel class]]) return (UILabel *)first;
    if ([first isKindOfClass:[UIStackView class]]) {
        for (UIView *view in ((UIStackView *)first).arrangedSubviews) {
            if ([view isKindOfClass:[UILabel class]]) return (UILabel *)view;
        }
    }
    return nil;
}

- (CGFloat)textWidthOfLabel:(UILabel *)label {
    NSString *text = [label.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (text.length == 0 || !label.font) return 0;
    CGFloat width = ceil([text sizeWithAttributes:@{NSFontAttributeName: label.font}].width);
    if (label.bounds.size.width > 0) width = MIN(width, label.bounds.size.width);
    return width;
}

// The value label sits at the right end of the title line; hide it when the
// title (and its ⓘ) would run into it.
- (void)hideOverlappedDynamicLabelWithinStack:(UIStackView* )stack{
    UILabel* valueLabel = [self findDynamicLabelFromStack:stack];
    UILabel* titleLabel = [self titleLabelForStack:stack];
    if (!valueLabel || !titleLabel || valueLabel.text.length == 0) return;
    if (CGRectIsEmpty(valueLabel.bounds) || CGRectIsEmpty(titleLabel.bounds)) return; // not laid out yet
    CGRect titleFrame = [stack convertRect:titleLabel.bounds fromView:titleLabel];
    CGFloat titleEnd = CGRectGetMinX(titleFrame) + [self textWidthOfLabel:titleLabel];
    UIButton* infoButton = [self findInfoButtonFromStack:stack];
    if (infoButton && !infoButton.hidden) titleEnd = MAX(titleEnd, CGRectGetMaxX(infoButton.frame));
    CGRect valueFrame = [stack convertRect:valueLabel.bounds fromView:valueLabel];
    CGFloat valueStart = CGRectGetMaxX(valueFrame) - [self textWidthOfLabel:valueLabel];
    valueLabel.hidden = valueStart < titleEnd + 8;
}

- (UIView *)findCommonSuperViewFor:(UIView *)view1 andView:(UIView *)view2 {
    if (!view1 || !view2) return nil;
    // 把 view1 的所有 superview 放入集合
    NSMutableSet<UIView *> *superviewsOfView1 = [NSMutableSet set];
    UIView *currentView = view1;
    while (currentView) {
        [superviewsOfView1 addObject:currentView];
        currentView = currentView.superview;
    }
    // 向上遍历 view2，找到第一个也在 view1 superview 集合里的视图
    currentView = view2;
    while (currentView) {
        if ([superviewsOfView1 containsObject:currentView]) {
            return currentView;
        }
        currentView = currentView.superview;
    }
    return nil; // 没有共同父视图（一般不会发生，除非来自不同的视图层次结构）
}

- (void)hideOverlappedDynamicLabels{
    [self updateInfoButtonPositions];
    [self hideDynamicLabelsWhenOverlapped:self.parentStack];
}

- (void)hideDynamicLabelsWhenOverlapped:(UIView* )view{
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:[UIStackView class]]) {
            UIStackView *stack = (UIStackView *)subview;
            if(stack.accessibilityIdentifier != nil) {
                // NSLog(@"found stack: %@", stack.accessibilityIdentifier);
                [self hideOverlappedDynamicLabelWithinStack:stack];
            }
        }
        [self hideDynamicLabelsWhenOverlapped:subview];
    }
}

- (UIButton *)findPullDownButtonInStack:(UIStackView *)stack {
    UIView *first = stack.arrangedSubviews.firstObject;
    if (![first isKindOfClass:[UIStackView class]]) return nil;
    for (UIView *view in ((UIStackView *)first).arrangedSubviews) {
        if ([view isKindOfClass:[UIButton class]] && [view.accessibilityIdentifier isEqualToString:VLPullDownButtonIdentifier]) return (UIButton *)view;
    }
    return nil;
}

// Value shown at the right end of the row's title line ("20.0 Mbps"); on a
// pull-down row it sits just left of the pull-down.
- (void)addDynamicLabelForStack:(UIStackView* )stack{
    UILabel* label = [self findDynamicLabelFromStack:stack];
    if(label) return;
    UIView *titleLine = stack.arrangedSubviews.firstObject;
    if (!titleLine) return;

    label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.textAlignment = NSTextAlignmentRight;
    label.accessibilityIdentifier = @"dynamicLabel";
    label.textColor = [ThemeManager sidebarTextSecondary];
    label.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightRegular];
    label.userInteractionEnabled = NO;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [stack addSubview:label];
    UIButton *pullDown = [self findPullDownButtonInStack:stack];
    [NSLayoutConstraint activateConstraints:@[
        pullDown ? [label.trailingAnchor constraintEqualToAnchor:pullDown.leadingAnchor constant:-4]
                 : [label.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor],
        [label.centerYAnchor constraintEqualToAnchor:titleLine.centerYAnchor],
        [label.heightAnchor constraintEqualToAnchor:titleLine.heightAnchor],
        [label.widthAnchor constraintEqualToConstant:170],
    ]];
}

- (void)addSetting:(UIStackView *)stack ofId:(NSString* )identifier withInfoTag:(BOOL)attched withDynamicLabel:(BOOL)added to:(MenuSectionView* )menuSection{
    if (!stack) return; // e.g. storyboard rows that exist on iPad only
    stack.accessibilityIdentifier = identifier;
    [_settingStackDict setObject:stack forKey:identifier];
    [MenuSectionView styleRow:stack indented:[_childStackIdentifiers containsObject:identifier]];
    if(attched) [self attachInfoTagForStack:stack];
    if(added) [self addDynamicLabelForStack:stack];
    [menuSection addSubStackView:stack];
}

// Rebuilds sections' separators / visibility, or the favorites card's, after
// rows were shown or hidden.
- (void)refreshSettingsLayout {
    _settingsLayoutRefreshScheduled = NO;
    if (currentSettingsMenuMode == AllSettings) {
        for (UIView *view in _parentStack.arrangedSubviews) {
            if ([view isKindOfClass:[MenuSectionView class]]) [(MenuSectionView *)view updateViewForFoldState];
        }
    } else {
        [MenuSectionView refreshSeparatorsInStack:_parentStack];
        [self hideOverlappedDynamicLabels];
    }
}

- (void)scheduleSettingsLayoutRefresh {
    if (_settingsLayoutRefreshScheduled) return;
    _settingsLayoutRefreshScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_settingsLayoutRefreshScheduled) [self refreshSettingsLayout];
    });
}

// Replaces a segmented control that doesn't fit with a pull-down on the
// title line (label left, pull-down right). See VLSegmentPullDownButton.
- (void)installPullDownForSegmentedControl:(UISegmentedControl *)segmented {
    UIStackView *stack = (UIStackView *)segmented.superview;
    if (!segmented || ![stack isKindOfClass:[UIStackView class]] || segmented.isHidden) return;
    NSUInteger segmentedIndex = [stack.arrangedSubviews indexOfObject:segmented];
    if (segmentedIndex == NSNotFound || segmentedIndex == 0) return;
    UIView *labelView = stack.arrangedSubviews[segmentedIndex - 1];
    if (![labelView isKindOfClass:[UILabel class]]) return;
    UILabel *label = (UILabel *)labelView;

    VLSegmentPullDownButton *button = [VLSegmentPullDownButton buttonWithConfiguration:VLPullDownButtonConfiguration(@"chevron.up.chevron.down") primaryAction:nil];
    button.accessibilityIdentifier = VLPullDownButtonIdentifier;
    [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [button setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];

    [stack removeArrangedSubview:label];
    [label removeFromSuperview];
    label.numberOfLines = 1;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    [label setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, button]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.distribution = UIStackViewDistributionFill;
    row.spacing = 12;
    [stack insertArrangedSubview:row atIndex:segmentedIndex - 1];
    segmented.hidden = YES;
    button.segmentedControl = segmented;
    if (!_pullDownButtons) _pullDownButtons = [NSHashTable weakObjectsHashTable];
    [_pullDownButtons addObject:button];
}

- (void)refreshPullDownButtons {
    for (VLSegmentPullDownButton *button in _pullDownButtons) [button refreshFromSegmentedControl];
}

- (UILabel*)labelFromSwapStack {
    for (UIView *view in self.swapAbaxyStack.arrangedSubviews) {
        if ([view isKindOfClass:[UILabel class]]) {
            return (UILabel*)view;
        }
    }
    return nil;
}

// Single-line row: label left, control right.
- (UIStackView*)swapButtonRowWithLabel:(UILabel*)label switch:(UISwitch*)switchControl {
    label.translatesAutoresizingMaskIntoConstraints = NO;
    switchControl.translatesAutoresizingMaskIntoConstraints = NO;

    NSMutableArray<NSLayoutConstraint*> *switchWidthConstraints = [[NSMutableArray alloc] init];
    for (NSLayoutConstraint *constraint in switchControl.constraints) {
        if (constraint.firstItem == switchControl && constraint.firstAttribute == NSLayoutAttributeWidth) {
            [switchWidthConstraints addObject:constraint];
        }
    }
    [NSLayoutConstraint deactivateConstraints:switchWidthConstraints];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, switchControl]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.distribution = UIStackViewDistributionFill;
    row.spacing = 20;
    row.translatesAutoresizingMaskIntoConstraints = NO;

    label.adjustsFontForContentSizeCategory = YES;
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.65;
    label.numberOfLines = 1;
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [switchControl setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [switchControl setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    return row;
}

- (UILabel *)rowLabelWithText:(NSString *)text {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.font = [UIFont systemFontOfSize:17];
    label.textColor = [ThemeManager sidebarTextPrimary];
    label.textAlignment = NSTextAlignmentLeft;
    return label;
}

// The physical-controller swaps: the storyboard row keeps A/B, X/Y gets its
// own row so the two read as separate settings in the Controller group.
- (void)configureSplitSwapButtonControls {
    if (!self.swapAbaxyStack || !self.swapAbSwitch || self.swapXySwitch) {
        return;
    }

    UILabel *swapAbLabel = [self labelFromSwapStack];
    if (!swapAbLabel) {
        swapAbLabel = [self rowLabelWithText:@""];
        [self.swapAbaxyStack insertArrangedSubview:swapAbLabel atIndex:0];
    }
    swapAbLabel.text = [LocalizationHelper localizedStringForKey:@"Controller: Swap A/B"];
    // Same cleanup as swapButtonRowWithLabel: drop the storyboard's fixed switch width.
    NSMutableArray<NSLayoutConstraint *> *switchWidths = [NSMutableArray array];
    for (NSLayoutConstraint *constraint in self.swapAbSwitch.constraints) {
        if (constraint.firstItem == self.swapAbSwitch && constraint.firstAttribute == NSLayoutAttributeWidth) [switchWidths addObject:constraint];
    }
    [NSLayoutConstraint deactivateConstraints:switchWidths];
    swapAbLabel.adjustsFontSizeToFitWidth = YES;
    swapAbLabel.minimumScaleFactor = 0.65;
    swapAbLabel.numberOfLines = 1;
    [swapAbLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [self.swapAbSwitch setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self.swapAbSwitch setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *swapXyLabel = [self rowLabelWithText:[LocalizationHelper localizedStringForKey:@"Controller: Swap X/Y"]];
    swapXyLabel.font = swapAbLabel.font ?: swapXyLabel.font;
    self.swapXySwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    _swapXyStack = [self swapButtonRowWithLabel:swapXyLabel switch:self.swapXySwitch];
}

// "Block stream touch while OSC is on": lives in NSUserDefaults (not the
// Settings entity) and applies live via reConfigStreamViewRealtime when the
// sidebar closes. Its own row in the On-Screen Controls group.
- (void)installStreamTouchBlockControl {
    if (_streamTouchBlockStack) return;
    UILabel *label = [self rowLabelWithText:[LocalizationHelper localizedStringForKey:@"Block stream touch while OSC is on"]];
    _streamTouchBlockSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    [_streamTouchBlockSwitch setOn:[[NSUserDefaults standardUserDefaults] boolForKey:StreamViewBlockStreamTouchDefaultsKey]];
    [_streamTouchBlockSwitch addTarget:self action:@selector(streamTouchBlockSwitchFlipped:) forControlEvents:UIControlEventValueChanged];
    _streamTouchBlockStack = [self swapButtonRowWithLabel:label switch:_streamTouchBlockSwitch];
}

// "Bottom-left corner switches Game/Desk": the invisible one-tap corner on the
// stream. Off by default (it shadows OSC widgets near the left stick); read
// on every bottom-row layout, so it applies when the sidebar closes.
- (void)installModeSwitchCornerControl {
    if (_modeSwitchCornerStack) return;
    UILabel *label = [self rowLabelWithText:[LocalizationHelper localizedStringForKey:@"Bottom-left corner switches Game/Desk"]];
    _modeSwitchCornerSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    [_modeSwitchCornerSwitch setOn:[[NSUserDefaults standardUserDefaults] boolForKey:StreamModeSwitchCornerDefaultsKey]];
    [_modeSwitchCornerSwitch addTarget:self action:@selector(modeSwitchCornerSwitchFlipped:) forControlEvents:UIControlEventValueChanged];
    _modeSwitchCornerStack = [self swapButtonRowWithLabel:label switch:_modeSwitchCornerSwitch];
}

- (void)modeSwitchCornerSwitchFlipped:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:StreamModeSwitchCornerDefaultsKey];
}

// "Reference dots when hidden": style pull-down (Off / Flip / Glass). During a
// stream the menu also offers the on-stream tuner, which opens once the
// sidebar has closed (StreamFrameViewController's reconfigure pass).
- (void)installOscAnchorControl {
    if (_oscAnchorStack) return;
    UILabel *label = [self gestureRowLabelWithText:[LocalizationHelper localizedStringForKey:@"Reference dots when hidden"]];
    _oscAnchorButton = [self gestureRowButtonWithSymbol:@"chevron.up.chevron.down"];
    _oscAnchorButton.showsMenuAsPrimaryAction = YES;
    __weak typeof(self) weakSelf = self;
    _oscAnchorButton.menu = [UIMenu menuWithTitle:@"" children:@[[UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        completion([weakSelf oscAnchorMenuElements] ?: @[]);
    }]]];
    _oscAnchorStack = [self gestureRowWithLabel:label button:_oscAnchorButton];
    [self refreshOscAnchorRow];
}

- (NSArray<UIMenuElement *> *)oscAnchorMenuElements {
    NSInteger current = [OSCAnchorOverlay effectiveStyle];
    NSMutableArray<UIMenuElement *> *styles = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *style in @[@0, @2, @5]) {
        UIAction *item = [UIAction actionWithTitle:[OSCAnchorOverlay localizedTitleForStyle:style.integerValue] image:nil identifier:nil
                                           handler:^(__kindof UIAction *action) {
            [OSCAnchorOverlay setStyle:style.integerValue];
            [weakSelf refreshOscAnchorRow];
        }];
        item.state = style.integerValue == current ? UIMenuElementStateOn : UIMenuElementStateOff;
        if (style.integerValue == 5 && ![OSCAnchorOverlay glassAvailable]) item.attributes = UIMenuElementAttributesDisabled;
        [styles addObject:item];
    }
    NSMutableArray<UIMenuElement *> *elements = [NSMutableArray arrayWithObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:styles]];
    if (self.mainFrameViewController.settingsExpandedInStreamView) {
        UIAction *tune = [UIAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Adjust on Stream…"]
                                             image:[UIImage systemImageNamed:@"slider.horizontal.3"] identifier:nil
                                           handler:^(__kindof UIAction *action) {
            [OSCAnchorOverlay requestTuner];
            [weakSelf.mainFrameViewController closeSettingViewAnimated:YES];
        }];
        [elements addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[tune]]];
    }
    return elements;
}

- (void)refreshOscAnchorRow {
    if (_oscAnchorButton) [self setTitle:[OSCAnchorOverlay localizedTitleForStyle:[OSCAnchorOverlay effectiveStyle]] forGestureButton:_oscAnchorButton];
}

// "Pause Emulator When Away": the stream tells the host agent when the user
// leaves / comes back, and the agent pauses / resumes an emulator. On by
// default; applies at once (a running stream updates the agent).
- (void)installEmulatorAutoPauseControl {
    if (_emulatorAutoPauseStack) return;
    UILabel *label = [self rowLabelWithText:[LocalizationHelper localizedStringForKey:@"Pause Emulator When Away"]];
    _emulatorAutoPauseSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    [_emulatorAutoPauseSwitch setOn:HostAgentEmulatorAutoPauseEnabled()];
    [_emulatorAutoPauseSwitch addTarget:self action:@selector(emulatorAutoPauseSwitchFlipped:) forControlEvents:UIControlEventValueChanged];
    _emulatorAutoPauseStack = [self swapButtonRowWithLabel:label switch:_emulatorAutoPauseSwitch];
}

- (void)emulatorAutoPauseSwitchFlipped:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:HostAgentEmulatorAutoPauseDefaultsKey];
    [[NSNotificationCenter defaultCenter] postNotificationName:HostAgentEmulatorAutoPauseDidChangeNotification object:nil];
}

// "Audio follows Game/Desk": game mode plays only on the iPad, desk mode keeps
// the PC's audio and mutes the iPad (needs the host agent). While on, the
// stream always launches with host audio on, so "Play audio on PC" is moot.
- (UIStackView *)audioFollowsModeStack {
    UILabel *reference = nil;
    for (UIView *view in self.audioOnPcStack.arrangedSubviews) {
        if ([view isKindOfClass:[UILabel class]]) { reference = (UILabel *)view; break; }
    }
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = reference ? reference.font : [UIFont systemFontOfSize:17];
    label.textColor = reference ? reference.textColor : [UIColor labelColor];
    label.textAlignment = reference ? reference.textAlignment : NSTextAlignmentLeft;
    label.numberOfLines = 0;
    label.text = [LocalizationHelper localizedStringForKey:@"Audio follows Game/Desk mode"];

    _audioFollowsModeSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    _audioFollowsModeSwitch.onTintColor = self.audioOnPcSwitch.onTintColor;
    [_audioFollowsModeSwitch setOn:VLAudioFollowsModeEnabled()];
    [_audioFollowsModeSwitch addTarget:self action:@selector(audioFollowsModeSwitchFlipped:) forControlEvents:UIControlEventValueChanged];
    return [self swapButtonRowWithLabel:label switch:_audioFollowsModeSwitch];
}

- (void)audioFollowsModeSwitchFlipped:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:VLAudioFollowsModeDefaultsKey];
    [self updateAudioOnPcAvailability];
}

- (void)updateAudioOnPcAvailability {
    BOOL follow = VLAudioFollowsModeEnabled();
    self.audioOnPcSwitch.enabled = !follow;
    self.audioOnPcStack.alpha = follow ? 0.4 : 1.0;
}

// "Clear learned screen ratios": forgets which games were learned as
// full-display and every per-game ratio choice (GameAspectMemory).
- (UIStackView *)aspectMemoryResetStack {
    UILabel *reference = nil;
    for (UIView *view in self.snapScreenToTopStack.arrangedSubviews) {
        if ([view isKindOfClass:[UILabel class]]) { reference = (UILabel *)view; break; }
    }
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = reference ? reference.font : [UIFont systemFontOfSize:17];
    label.textColor = reference ? reference.textColor : [UIColor labelColor];
    label.text = [LocalizationHelper localizedStringForKey:@"Learned screen ratios"];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.65;
    label.numberOfLines = 1;
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:[LocalizationHelper localizedStringForKey:@"Clear"] forState:UIControlStateNormal];
    button.titleLabel.font = label.font;
    button.tintColor = [UIColor systemRedColor];
    [button addTarget:self action:@selector(aspectMemoryResetTapped) forControlEvents:UIControlEventTouchUpInside];
    [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, button]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.distribution = UIStackViewDistributionFill;
    row.spacing = 20;
    return row;
}

- (void)aspectMemoryResetTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[LocalizationHelper localizedStringForKey:@"Clear learned screen ratios?"]
                         message:[LocalizationHelper localizedStringForKey:@"Forgets which games draw over the whole screen and every ratio you set per game. Games start learning again."]
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Clear"] style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [[GameAspectMemory shared] clearAll];
        Log(LOG_I, @"[Aspect] learned screen ratios cleared");
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Gesture table

- (NSString *)gestureRowIdentifierForAction:(StreamGestureAction)action {
    switch (action) {
        case StreamGestureActionSettings: return @"gestureOpenSettingsStack";
        case StreamGestureActionToolbox: return @"gestureOpenToolboxStack";
        case StreamGestureActionSoftKeyboard: return @"gestureSoftKeyboardStack";
        case StreamGestureActionLayoutEditor: return @"gestureLayoutEditorStack";
        case StreamGestureActionToggleOsc: return @"gestureToggleOscStack";
        case StreamGestureActionGestureCommand: return @"gestureCommandStack";
        default: return @"";
    }
}

- (UILabel *)gestureRowLabelWithText:(NSString *)text {
    UILabel *label = [self rowLabelWithText:text];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.65;
    label.numberOfLines = 1;
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [label setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    return label;
}

- (UIButton *)gestureRowButtonWithSymbol:(NSString *)symbolName {
    UIButton *button = [UIButton buttonWithConfiguration:VLPullDownButtonConfiguration(symbolName) primaryAction:nil];
    [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [button setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    return button;
}

- (void)setTitle:(NSString *)title forGestureButton:(UIButton *)button {
    VLSetPullDownTitle(button, title);
}

// Padding, height and indent come from MenuSectionView's row style (addSetting).
- (UIStackView *)gestureRowWithLabel:(UILabel *)label button:(UIButton *)button {
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, button]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.distribution = UIStackViewDistributionFill;
    row.spacing = 12;
    row.layer.cornerRadius = 8; // for the swap flash
    return row;
}

// Builds one row per StreamGestureAction plus the indented "Command" row.
// layoutSections runs again on every Favorite/All switch, so the rows are
// rebuilt each time from the stored table.
- (void)installStreamGestureRows {
    _gestureRowStacks = [NSMutableDictionary dictionary];
    _gestureTriggerButtons = [NSMutableDictionary dictionary];
    for (NSNumber *action in [StreamGestureBindings allActions]) {
        UILabel *label = [self gestureRowLabelWithText:[StreamGestureBindings localizedTitleForAction:action.integerValue]];
        UIButton *button = [self gestureRowButtonWithSymbol:@"chevron.up.chevron.down"];
        button.showsMenuAsPrimaryAction = YES;
        _gestureTriggerButtons[action] = button;
        _gestureRowStacks[action] = [self gestureRowWithLabel:label button:button];
    }
    UILabel *commandLabel = [self gestureRowLabelWithText:[LocalizationHelper localizedStringForKey:@"Gesture Command Target"]];
    _gestureCommandTargetButton = [self gestureRowButtonWithSymbol:@"chevron.right"];
    [_gestureCommandTargetButton addTarget:self action:@selector(gestureCommandTargetTapped:) forControlEvents:UIControlEventTouchUpInside];
    _gestureCommandTargetStack = [self gestureRowWithLabel:commandLabel button:_gestureCommandTargetButton];
}

- (UIMenu *)gestureTriggerMenuForAction:(StreamGestureAction)action {
    StreamGestureTrigger current = [StreamGestureBindings triggerForAction:action];
    StreamGestureTrigger settingsTrigger = [StreamGestureBindings triggerForAction:StreamGestureActionSettings];
    NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *triggerNumber in [StreamGestureBindings allTriggers]) {
        StreamGestureTrigger trigger = triggerNumber.integerValue;
        if (action == StreamGestureActionSettings && trigger == StreamGestureTriggerNone) continue; // Settings is never off
        UIAction *item = [UIAction actionWithTitle:[StreamGestureBindings localizedTitleForTrigger:trigger]
                                             image:nil
                                        identifier:nil
                                           handler:^(__kindof UIAction * _Nonnull menuAction) {
            [weakSelf gestureTrigger:trigger chosenForAction:action];
        }];
        item.state = trigger == current ? UIMenuElementStateOn : UIMenuElementStateOff;
        // Settings' trigger can't be taken by another row.
        if (action != StreamGestureActionSettings && trigger != StreamGestureTriggerNone && trigger == settingsTrigger) {
            item.attributes = UIMenuElementAttributesDisabled;
        }
        [items addObject:item];
    }
    return [UIMenu menuWithTitle:@"" children:items];
}

- (void)refreshStreamGestureRows {
    for (NSNumber *action in [StreamGestureBindings allActions]) {
        UIButton *button = _gestureTriggerButtons[action];
        if (!button) continue;
        [self setTitle:[StreamGestureBindings localizedTitleForTrigger:[StreamGestureBindings triggerForAction:action.integerValue]] forGestureButton:button];
        button.menu = [self gestureTriggerMenuForAction:action.integerValue];
    }
    NSString *commandName = [StreamGestureBindings commandString].length > 0 ? [StreamGestureBindings commandDisplayName]
                                                                            : [LocalizationHelper localizedStringForKey:@"Not Set"];
    [self setTitle:commandName forGestureButton:_gestureCommandTargetButton];

    BOOL commandBound = [StreamGestureBindings triggerForAction:StreamGestureActionGestureCommand] != StreamGestureTriggerNone;
    if (_gestureCommandTargetStack) [self setHidden:!commandBound forStack:_gestureCommandTargetStack];
    BOOL sheetOnEdge = [StreamGestureBindings isEdgeTrigger:[StreamGestureBindings triggerForAction:StreamGestureActionSettings]]
                    || [StreamGestureBindings isEdgeTrigger:[StreamGestureBindings triggerForAction:StreamGestureActionToolbox]];
    if (self.slideToSettingsDistanceStack) [self setHidden:!sheetOnEdge forStack:self.slideToSettingsDistanceStack];
    if (currentSettingsMenuMode == AllSettings && _gesturesSection.superview != nil) [_gesturesSection updateViewForFoldState];
}

- (void)gestureTrigger:(StreamGestureTrigger)trigger chosenForAction:(StreamGestureAction)action {
    StreamGestureAction swapped = [StreamGestureBindings assignTrigger:trigger toAction:action];
    [self refreshStreamGestureRows];
    if (swapped != StreamGestureActionNone) [self flashGestureRowForAction:swapped];
    if (action == StreamGestureActionGestureCommand && trigger != StreamGestureTriggerNone
        && [StreamGestureBindings commandString].length == 0) {
        [self gestureCommandTargetTapped:_gestureCommandTargetButton];
    }
}

// The row that took over the old trigger blinks once (no toast).
- (void)flashGestureRowForAction:(StreamGestureAction)action {
    UIStackView *row = _gestureRowStacks[@(action)];
    if (!row) return;
    row.backgroundColor = [[ThemeManager sidebarAccent] colorWithAlphaComponent:0.15];
    [UIView animateWithDuration:0.6 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
        row.backgroundColor = [UIColor clearColor];
    } completion:nil];
}

// Command picker: the toolbox's command list (same list the quick menu pins
// from), plus a custom command typed like the widget editor's Command field.
- (void)gestureCommandTargetTapped:(UIButton *)sender {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    NSString *current = [StreamGestureBindings commandString];
    for (RemoteCommand *command in [CommandManager.shared getAllCommands]) {
        NSString *cmdString = command.cmdString;
        NSString *alias = command.alias.length > 0 ? command.alias : cmdString;
        NSString *title = [cmdString caseInsensitiveCompare:current] == NSOrderedSame ? [NSString stringWithFormat:@"✓ %@", alias] : alias;
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [StreamGestureBindings setCommandString:cmdString displayName:alias];
            [self refreshStreamGestureRows];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Custom Command…"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self presentCustomGestureCommandEditor];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
    UIView *anchor = sender ?: _gestureCommandTargetStack;
    sheet.popoverPresentationController.sourceView = anchor;
    sheet.popoverPresentationController.sourceRect = anchor.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

// Same grammar the gesture command can fire as a one-shot press (see
// OnScreenWidgetView.sendOneShotCommand): keyboard combos, combo tokens with
// '-' / '*' / interval, single keyboard / mouse / controller buttons.
- (BOOL)isValidGestureCommand:(NSString *)cmdString {
    if (cmdString.length == 0) return NO;
    if ([CommandManager.shared extractKeyStringsFromComboCommandFrom:cmdString] != nil) return YES;
    if ([CommandManager.shared extractSinglCmdStringsFromComboKeysFrom:[CommandManager.shared comboStringStrippingTapMarkers:cmdString]] != nil) return YES;
    if ([CommandManager.mouseButtonMappings.allKeys containsObject:cmdString]) return YES;
    if ([CommandManager.oscButtonMappings.allKeys containsObject:cmdString]) return YES;
    return NO;
}

- (void)presentCustomGestureCommandEditor {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[LocalizationHelper localizedStringForKey:@"Custom Command…"]
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    NSString *current = [StreamGestureBindings commandString];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = [LocalizationHelper localizedStringForKey:@"Gesture Command Target"];
        textField.keyboardType = UIKeyboardTypeASCIICapable;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.spellCheckingType = UITextSpellCheckingTypeNo;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.text = current.lowercaseString;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"OK"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *cmdString = [[alert.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
        if (![self isValidGestureCommand:cmdString]) {
            UIAlertController *invalid = [UIAlertController alertControllerWithTitle:[LocalizationHelper localizedStringForKey:@"Invalid Command"]
                                                                             message:nil
                                                                      preferredStyle:UIAlertControllerStyleAlert];
            [invalid addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"OK"] style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:invalid animated:YES completion:nil];
            return;
        }
        [StreamGestureBindings setCommandString:cmdString displayName:cmdString];
        [self refreshStreamGestureRows];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)streamTouchBlockSwitchFlipped:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:StreamViewBlockStreamTouchDefaultsKey];
}

- (NSMutableArray<NSMutableDictionary*> *)physicalControllerComboMappings {
    NSArray *storedMappings = [[NSUserDefaults standardUserDefaults] arrayForKey:CommandManager.physicalControllerComboDefaultsKey];
    NSMutableArray<NSMutableDictionary*> *mappings = [[NSMutableArray alloc] init];
    for (id item in storedMappings) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *mapping = (NSDictionary *)item;
        NSString *source = [CommandManager normalizedPhysicalControllerComboSource:mapping[@"source"]];
        NSString *command = [mapping[@"command"] isKindOfClass:[NSString class]] ? mapping[@"command"] : nil;
        NSArray<NSString *> *tokens = command.length > 0 ? [CommandManager extractPhysicalControllerComboTokensFrom:command] : nil;
        if (source.length == 0 || tokens.count == 0) continue;
        BOOL enabled = mapping[@"enabled"] == nil ? YES : [mapping[@"enabled"] boolValue];
        [mappings addObject:[@{
            @"source": source,
            @"command": [tokens componentsJoinedByString:@"-"],
            @"enabled": @(enabled)
        } mutableCopy]];
    }
    return mappings;
}

- (void)savePhysicalControllerComboMappings:(NSArray<NSDictionary*> *)mappings {
    [[NSUserDefaults standardUserDefaults] setObject:mappings forKey:CommandManager.physicalControllerComboDefaultsKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:CommandManager.physicalControllerComboDidChangeNotification object:nil];
    [self updatePhysicalControllerComboSummary];
}

- (NSString *)physicalControllerComboDisplayTextForMapping:(NSDictionary *)mapping {
    NSString *source = mapping[@"source"] ?: @"";
    NSString *command = mapping[@"command"] ?: @"";
    BOOL enabled = mapping[@"enabled"] == nil ? YES : [mapping[@"enabled"] boolValue];
    NSString *prefix = enabled ? @"" : @"[Off] ";
    return [NSString stringWithFormat:@"%@%@ -> %@", prefix, source, command];
}

- (void)updatePhysicalControllerComboSummary {
    NSMutableArray<NSMutableDictionary*> *mappings = [self physicalControllerComboMappings];
    NSUInteger enabledCount = 0;
    for (NSDictionary *mapping in mappings) {
        if (mapping[@"enabled"] == nil || [mapping[@"enabled"] boolValue]) enabledCount++;
    }
    if (mappings.count == 0) {
        _physicalControllerComboSummaryLabel.text = [LocalizationHelper localizedStringForKey:@"No mappings"];
    } else if (enabledCount == mappings.count) {
        _physicalControllerComboSummaryLabel.text = [LocalizationHelper localizedStringForKey:@"%lu mappings", (unsigned long)mappings.count];
    } else {
        _physicalControllerComboSummaryLabel.text = [LocalizationHelper localizedStringForKey:@"%lu / %lu enabled", (unsigned long)enabledCount, (unsigned long)mappings.count];
    }
}

- (void)installPhysicalControllerComboControl {
    if (_physicalControllerComboStack) return;

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = [LocalizationHelper localizedStringForKey:@"Controller Combo Mapping"];
    titleLabel.font = [UIFont systemFontOfSize:17];
    titleLabel.textColor = [ThemeManager sidebarTextPrimary];
    titleLabel.numberOfLines = 1;
    titleLabel.adjustsFontSizeToFitWidth = YES;
    titleLabel.minimumScaleFactor = 0.72;

    _physicalControllerComboSummaryLabel = [[UILabel alloc] init];
    _physicalControllerComboSummaryLabel.font = [UIFont systemFontOfSize:15];
    _physicalControllerComboSummaryLabel.textColor = [ThemeManager sidebarTextSecondary];
    _physicalControllerComboSummaryLabel.accessibilityIdentifier = @"valueLabel"; // keeps the theme pass off it
    _physicalControllerComboSummaryLabel.numberOfLines = 1;
    [_physicalControllerComboSummaryLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    _physicalControllerComboConfigureButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_physicalControllerComboConfigureButton setTitle:[LocalizationHelper localizedStringForKey:@"Configure"] forState:UIControlStateNormal];
    _physicalControllerComboConfigureButton.titleLabel.font = [UIFont systemFontOfSize:17];
    _physicalControllerComboConfigureButton.tintColor = [ThemeManager sidebarAccent];
    [_physicalControllerComboConfigureButton addTarget:self action:@selector(physicalControllerComboConfigureTapped:) forControlEvents:UIControlEventTouchUpInside];
    [_physicalControllerComboConfigureButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_physicalControllerComboSummaryLabel, _physicalControllerComboConfigureButton]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;

    _physicalControllerComboStack = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, row]];
    _physicalControllerComboStack.axis = UILayoutConstraintAxisVertical;
    _physicalControllerComboStack.alignment = UIStackViewAlignmentFill;
    _physicalControllerComboStack.spacing = 5;
    _physicalControllerComboStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self updatePhysicalControllerComboSummary];
}

- (void)presentInvalidPhysicalControllerComboAlert:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[LocalizationHelper localizedStringForKey:@"Invalid Input"]
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"OK"] style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)presentPhysicalControllerComboEditorAtIndex:(NSInteger)index {
    NSMutableArray<NSMutableDictionary*> *mappings = [self physicalControllerComboMappings];
    BOOL editing = index >= 0 && index < mappings.count;
    NSDictionary *existing = editing ? mappings[index] : nil;

    NSString *title = editing ? [LocalizationHelper localizedStringForKey:@"Edit Controller Combo"] : [LocalizationHelper localizedStringForKey:@"Add Controller Combo"];
    NSString *message = [LocalizationHelper localizedStringForKey:@"Use a physical source like R2, and gamepad targets like OSCB-OSCR2-50MS."];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"Source (R2)";
        textField.text = existing ? existing[@"source"] : nil;
        textField.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.spellCheckingType = UITextSpellCheckingTypeNo;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"Command (OSCB-OSCR2-50MS)";
        textField.text = existing ? existing[@"command"] : nil;
        textField.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.spellCheckingType = UITextSpellCheckingTypeNo;
    }];

    UIAlertAction *saveAction = [UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Save"]
                                                         style:UIAlertActionStyleDefault
                                                       handler:^(UIAlertAction *action) {
        NSString *source = [CommandManager normalizedPhysicalControllerComboSource:alert.textFields[0].text];
        NSString *rawCommand = [alert.textFields[1].text uppercaseString];
        NSArray<NSString *> *tokens = [CommandManager extractPhysicalControllerComboTokensFrom:rawCommand];
        if (source.length == 0) {
            [self presentInvalidPhysicalControllerComboAlert:[LocalizationHelper localizedStringForKey:@"Unsupported controller source. Try R2, A, L1, START, or UP."]];
            return;
        }
        if (tokens.count == 0) {
            [self presentInvalidPhysicalControllerComboAlert:[LocalizationHelper localizedStringForKey:@"Unsupported command. Only gamepad tokens like OSCB-OSCR2-50MS are supported."]];
            return;
        }

        NSString *command = [tokens componentsJoinedByString:@"-"];
        NSMutableArray<NSMutableDictionary*> *updated = [[NSMutableArray alloc] init];
        for (NSUInteger i = 0; i < mappings.count; i++) {
            if (editing && (NSInteger)i == index) continue;
            NSDictionary *mapping = mappings[i];
            if ([mapping[@"source"] isEqualToString:source]) continue;
            [updated addObject:[mapping mutableCopy]];
        }
        [updated addObject:[@{
            @"source": source,
            @"command": command,
            @"enabled": editing ? ((existing[@"enabled"] != nil) ? existing[@"enabled"] : @YES) : @YES
        } mutableCopy]];
        [self savePhysicalControllerComboMappings:updated];
    }];

    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:saveAction];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)presentPhysicalControllerComboActionsAtIndex:(NSInteger)index {
    NSMutableArray<NSMutableDictionary*> *mappings = [self physicalControllerComboMappings];
    if (index < 0 || index >= mappings.count) return;
    NSMutableDictionary *mapping = mappings[index];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[self physicalControllerComboDisplayTextForMapping:mapping]
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Edit"]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self presentPhysicalControllerComboEditorAtIndex:index];
    }]];
    BOOL enabled = mapping[@"enabled"] == nil ? YES : [mapping[@"enabled"] boolValue];
    NSString *toggleTitle = enabled ? [LocalizationHelper localizedStringForKey:@"Disable"] : [LocalizationHelper localizedStringForKey:@"Enable"];
    [alert addAction:[UIAlertAction actionWithTitle:toggleTitle
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        mapping[@"enabled"] = @(!enabled);
        [self savePhysicalControllerComboMappings:mappings];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Delete"]
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        [mappings removeObjectAtIndex:index];
        [self savePhysicalControllerComboMappings:mappings];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)physicalControllerComboConfigureTapped:(id)sender {
    NSMutableArray<NSMutableDictionary*> *mappings = [self physicalControllerComboMappings];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[LocalizationHelper localizedStringForKey:@"Controller Combo Mapping"]
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    for (NSUInteger i = 0; i < mappings.count; i++) {
        NSDictionary *mapping = mappings[i];
        NSInteger mappingIndex = (NSInteger)i;
        [alert addAction:[UIAlertAction actionWithTitle:[self physicalControllerComboDisplayTextForMapping:mapping]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [self presentPhysicalControllerComboActionsAtIndex:mappingIndex];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Add Mapping"]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [self presentPhysicalControllerComboEditorAtIndex:NSNotFound];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Cancel"] style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (MenuSectionView *)newSectionWithTitle:(NSString *)title icon:(NSString *)iconName size:(CGFloat)size {
    MenuSectionView *section = [[MenuSectionView alloc] init];
    section.delegate = self;
    section.sectionTitle = title;
    // Bundled glyphs first (they predate the SF Symbols of the same name).
    UIImage *icon = [UIImage imageNamed:iconName] ?: [UIImage systemImageNamed:iconName];
    if (icon) [section setSectionWithIcon:icon andSize:size];
    return section;
}

- (void)finishSection:(MenuSectionView *)section {
    [section addToParentStack:_parentStack];
    [section setExpanded:YES];
}

- (UIStackView *)pencilSliderStackForKey:(NSString *)key {
    for (UIStackView *stack in self.pencilSliderStacks) {
        if ([((UISlider *)stack.arrangedSubviews.lastObject).accessibilityIdentifier isEqualToString:key]) return stack;
    }
    return nil;
}

- (void)addPencilSliderForKey:(NSString *)key to:(MenuSectionView *)section {
    UIStackView *stack = [self pencilSliderStackForKey:key];
    if (stack) [self addSetting:stack ofId:[NSString stringWithFormat:@"%@Stack", key] withInfoTag:NO withDynamicLabel:NO to:section];
}

// Eleven groups, each a card. Rows that only matter while the row above them
// is on are listed in _childStackIdentifiers (indented, hidden with it).
- (void)layoutSections{
    _childStackIdentifiers = [NSSet setWithArray:@[
        @"screenRatioStack", @"frameQueueSizeStack",
        @"pointerVelocityDividerStack", @"pointerVelocityFactorStack", @"mousePointerVelocityStack",
        @"palmRadiusThresholdStack",
        @"gyroModeStack", @"gyroSensitivityStack", @"gyroInvertPitchStack", @"gyroInvertYawStack",
        @"pencilHoldDelayStack", @"pencilHardPressThresholdStack",
        @"gestureCommandTargetStack",
    ]];

    // 1. Video
    videoSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Video"] icon:@"waveform" size:20];
    [self addSetting:self.resolutionStack ofId:@"resolutionStack" withInfoTag:NO withDynamicLabel:YES to:videoSection];
    [self addSetting:self.fpsStack ofId:@"fpsStack" withInfoTag:NO withDynamicLabel:NO to:videoSection];
    [self addSetting:self.bitrateStack ofId:@"bitrateStack" withInfoTag:YES withDynamicLabel:YES to:videoSection];
    [self addSetting:self.codecStack ofId:@"codecStack" withInfoTag:NO withDynamicLabel:NO to:videoSection];
    [self addSetting:self.hdrStack ofId:@"hdrStack" withInfoTag:![self hdrSupported] withDynamicLabel:NO to:videoSection];
    [self addSetting:self.yuv444Stack ofId:@"yuv444Stack" withInfoTag:YES withDynamicLabel:NO to:videoSection];
    [self addSetting:self.framePacingStack ofId:@"framePacingStack" withInfoTag:YES withDynamicLabel:NO to:videoSection];
    [self addSetting:self.frameQueueSizeStack ofId:@"frameQueueSizeStack" withInfoTag:NO withDynamicLabel:YES to:videoSection];
    [self finishSection:videoSection];

    // 2. Display
    MenuSectionView *displaySection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Settings Section: Display"] icon:@"rectangle.on.rectangle" size:19];
    [self addSetting:self.snapScreenToTopStack ofId:@"snapScreenToTopStack" withInfoTag:NO withDynamicLabel:NO to:displaySection];
    [self addSetting:self.screenRatioStack ofId:@"screenRatioStack" withInfoTag:NO withDynamicLabel:NO to:displaySection];
    [self addSetting:self.pipStack ofId:@"pipStack" withInfoTag:YES withDynamicLabel:NO to:displaySection];
    [self addSetting:self.externalDisplayModeStack ofId:@"externalDisplayModeStack" withInfoTag:YES withDynamicLabel:NO to:displaySection];
    [self addSetting:[self aspectMemoryResetStack] ofId:@"aspectMemoryResetStack" withInfoTag:NO withDynamicLabel:NO to:displaySection];
    [self finishSection:displaySection];

    // 3. Audio
    MenuSectionView *audioSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Audio"] icon:@"speaker.wave.2" size:20];
    [self addSetting:[self audioFollowsModeStack] ofId:@"audioFollowsModeStack" withInfoTag:NO withDynamicLabel:NO to:audioSection];
    [self addSetting:self.audioOnPcStack ofId:@"audioOnPcStack" withInfoTag:NO withDynamicLabel:NO to:audioSection];
    [self addSetting:self.audioConfigStack ofId:@"audioConfigStack" withInfoTag:NO withDynamicLabel:NO to:audioSection];
    [self finishSection:audioSection];

    // 4. Touch (pointer sliders follow the touch mode; palm radius follows palm rejection)
    touchAndControlSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Settings Section: Touch"] icon:@"hand.tap" size:19];
    [self addSetting:self.touchModeStack ofId:@"touchModeStack" withInfoTag:YES withDynamicLabel:NO to:touchAndControlSection];
    [self addSetting:self.pointerVelocityDividerStack ofId:@"pointerVelocityDividerStack" withInfoTag:YES withDynamicLabel:YES to:touchAndControlSection];
    [self addSetting:self.pointerVelocityFactorStack ofId:@"pointerVelocityFactorStack" withInfoTag:YES withDynamicLabel:YES to:touchAndControlSection];
    [self addSetting:self.mousePointerVelocityStack ofId:@"mousePointerVelocityStack" withInfoTag:NO withDynamicLabel:YES to:touchAndControlSection];
    [self installPalmRejectionControl];
    [self addSetting:self.palmRejectionStack ofId:@"palmRejectionStack" withInfoTag:NO withDynamicLabel:NO to:touchAndControlSection];
    [self installPencilSliderControls];
    [self addPencilSliderForKey:@"palmRadiusThreshold" to:touchAndControlSection];
    [self finishSection:touchAndControlSection];

    // 5. On-Screen Controls
    MenuSectionView *oscSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Settings Section: On-Screen Controls"] icon:@"circle.grid.2x2" size:19];
    [self addSetting:self.onScreenWidgetStack ofId:@"onScreenWidgetStack" withInfoTag:YES withDynamicLabel:YES to:oscSection];
    [self installOscAnchorControl];
    [self refreshOscAnchorRow];
    [self addSetting:_oscAnchorStack ofId:@"oscAnchorStack" withInfoTag:NO withDynamicLabel:NO to:oscSection];
    [self installStreamTouchBlockControl];
    [self addSetting:_streamTouchBlockStack ofId:@"streamTouchBlockStack" withInfoTag:NO withDynamicLabel:NO to:oscSection];
    [self installModeSwitchCornerControl];
    [self addSetting:_modeSwitchCornerStack ofId:@"modeSwitchCornerStack" withInfoTag:NO withDynamicLabel:NO to:oscSection];
    [self finishSection:oscSection];

    // 6. Controller (gyro rows hang off "Map Gyro To")
    controllerSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Settings Section: Controller"] icon:@"gamecontroller" size:18];
    [self addSetting:self.emulatedControllerTypeStack ofId:@"emulatedControllerTypeStack" withInfoTag:YES withDynamicLabel:NO to:controllerSection];
    [self addSetting:self.multiControllerStack ofId:@"multiControllerStack" withInfoTag:NO withDynamicLabel:NO to:controllerSection];
    [self installPhysicalControllerComboControl];
    [self addSetting:_physicalControllerComboStack ofId:@"physicalControllerComboStack" withInfoTag:YES withDynamicLabel:NO to:controllerSection];
    [self addSetting:self.swapAbaxyStack ofId:@"swapAbaxyStack" withInfoTag:NO withDynamicLabel:NO to:controllerSection];
    [self addSetting:_swapXyStack ofId:@"swapXyStack" withInfoTag:NO withDynamicLabel:NO to:controllerSection];
    [self installMapGyroToControl];
    [self addSetting:self.mapGyroToStack ofId:@"mapGyroToStack" withInfoTag:NO withDynamicLabel:NO to:controllerSection];
    [self addSetting:self.gyroModeStack ofId:@"gyroModeStack" withInfoTag:YES withDynamicLabel:NO to:controllerSection];
    [self addSetting:self.gyroSensitivityStack ofId:@"gyroSensitivityStack" withInfoTag:NO withDynamicLabel:YES to:controllerSection];
    [self installGyroInvertControls];
    [self addSetting:self.gyroInvertPitchStack ofId:@"gyroInvertPitchStack" withInfoTag:NO withDynamicLabel:NO to:controllerSection];
    [self addSetting:self.gyroInvertYawStack ofId:@"gyroInvertYawStack" withInfoTag:NO withDynamicLabel:NO to:controllerSection];
    [self finishSection:controllerSection];

    // 7. Apple Pencil
    MenuSectionView *pencilSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Settings Section: Apple Pencil"] icon:@"pencil.tip" size:19];
    [self installPencilHoldModeControl];
    [self addSetting:self.pencilHoldModeStack ofId:@"pencilHoldModeStack" withInfoTag:NO withDynamicLabel:NO to:pencilSection];
    [self addPencilSliderForKey:@"pencilHoldDelay" to:pencilSection];
    [self addPencilSliderForKey:@"pencilHardPressThreshold" to:pencilSection];
    [self installPencilScrollFollowsTipControl];
    [self addSetting:self.pencilScrollFollowsTipStack ofId:@"pencilScrollFollowsTipStack" withInfoTag:NO withDynamicLabel:NO to:pencilSection];
    [self addPencilSliderForKey:@"pencilScrollPointsPerNotch" to:pencilSection];
    [self addPencilSliderForKey:@"pencilScrollZoneRadius" to:pencilSection];
    [self addPencilSliderForKey:@"pencilScrollMaxRate" to:pencilSection];
    [self finishSection:pencilSection];
    [self updatePencilStackVisibility];

    // 8. Gestures
    MenuSectionView *gesturesSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Gestures"] icon:@"hand.draw" size:21];
    _gesturesSection = gesturesSection;
    [self installStreamGestureRows];
    for (NSNumber *action in [StreamGestureBindings allActions]) {
        [self addSetting:_gestureRowStacks[action] ofId:[self gestureRowIdentifierForAction:action.integerValue] withInfoTag:NO withDynamicLabel:NO to:gesturesSection];
        if (action.integerValue == StreamGestureActionGestureCommand) {
            [self addSetting:_gestureCommandTargetStack ofId:@"gestureCommandTargetStack" withInfoTag:NO withDynamicLabel:NO to:gesturesSection];
        }
    }
    self.slideToSettingsDistanceUILabel.text = [LocalizationHelper localizedStringForKey:@"Edge Swipe Distance"];
    [self addSetting:self.slideToSettingsDistanceStack ofId:@"slideToSettingsDistanceStack" withInfoTag:YES withDynamicLabel:YES to:gesturesSection];
    [self finishSection:gesturesSection];
    [self refreshStreamGestureRows];

    // 9. Mouse & Keyboard
    MenuSectionView *mouseKeyboardSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Settings Section: Mouse & Keyboard"] icon:@"keyboard" size:18];
    [self addSetting:self.localMousePointerModeStack ofId:@"localMousePointerModeStack" withInfoTag:YES withDynamicLabel:NO to:mouseKeyboardSection];
    [self addSetting:self.reverseMouseWheelDirectionStack ofId:@"reverseMouseWheelDirectionStack" withInfoTag:NO withDynamicLabel:NO to:mouseKeyboardSection];
    [self addSetting:self.citrixX1MouseStack ofId:@"citrixX1MouseStack" withInfoTag:NO withDynamicLabel:NO to:mouseKeyboardSection];
    [self addSetting:self.softKeyboardToolbarStack ofId:@"softKeyboardToolbarStack" withInfoTag:NO withDynamicLabel:NO to:mouseKeyboardSection];
    [self finishSection:mouseKeyboardSection];

    // 10. General
    otherSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Settings Section: General"] icon:@"gearshape" size:19];
    [self addSetting:self.statsOverlayStack ofId:@"statsOverlayStack" withInfoTag:NO withDynamicLabel:NO to:otherSection];
    [self addSetting:self.performanceGraphStack ofId:@"performanceGraphStack" withInfoTag:YES withDynamicLabel:NO to:otherSection];
    [self addDynamicLabelForStack:self.graphOpacityStack];
    [self addSetting:self.backgroundSessionTimerStack ofId:@"backgroundSessionTimerStack" withInfoTag:NO withDynamicLabel:YES to:otherSection];
    [self installEmulatorAutoPauseControl];
    [self addSetting:_emulatorAutoPauseStack ofId:@"emulatorAutoPauseStack" withInfoTag:NO withDynamicLabel:NO to:otherSection];
    [self addSetting:self.unlockDisplayOrientationStack ofId:@"unlockDisplayOrientationStack" withInfoTag:YES withDynamicLabel:NO to:otherSection];
    [self addSetting:self.optimizeGamesStack ofId:@"optimizeGamesStack" withInfoTag:YES withDynamicLabel:NO to:otherSection];
    [self finishSection:otherSection];

    // 11. Experimental
    experimentalSection = [self newSectionWithTitle:[LocalizationHelper localizedStringForKey:@"Experimental"] icon:@"flask" size:20];
    [self addSetting:self.touchMoveEventIntervalStack ofId:@"touchMoveEventIntervalStack" withInfoTag:NO withDynamicLabel:YES to:experimentalSection];
    [self addSetting:self.renderingBackendStack ofId:@"renderingBackendStack" withInfoTag:YES withDynamicLabel:NO to:experimentalSection];

    // Anti-stutter keep-alive: send a no-op input event every frame so Wi-Fi
    // power save can't idle the uplink between real inputs (upstream 689221f1).
    UILabel *dummyEventLabel = [self rowLabelWithText:[LocalizationHelper localizedStringForKey:@"Anti-Stutter Keep-Alive"]];
    self.sendDummyEventSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    // layoutSections re-runs when switching Favorite/All settings modes and a
    // fresh UISwitch defaults to OFF — saveSettings then persists whatever the
    // switch shows, silently turning the setting off. Programmatic controls
    // must reload their persisted state on (re)creation (storyboard-backed
    // ones keep state across layoutSections; see installGyroInvertControls).
    self.sendDummyEventSwitch.on = [[[DataManager alloc] init] getSettings].sendDummyEvent;
    UIStackView *sendDummyEventStack = [self swapButtonRowWithLabel:dummyEventLabel switch:self.sendDummyEventSwitch];
    [self addSetting:sendDummyEventStack ofId:@"sendDummyEventStack" withInfoTag:NO withDynamicLabel:NO to:experimentalSection];
    [self finishSection:experimentalSection];

    [self updateGyroStackVisibility];
}


- (void)handleAutoScroll:(CGPoint)location{
    bool scrollDown = location.y > self.view.bounds.size.height - 100;
    bool scrollUp = location.y < 150;
    
    //NSLog(@"%f flag: %d, %d, obj: %@, locY: %f", CACurrentMediaTime(), scrollUp, scrollDown, _autoScrollDisplayLink, location.y);
    
    if(!(scrollUp||scrollDown)) [self stopAutoScroll];
    
    if((scrollUp||scrollDown) && _autoScrollDisplayLink == nil ){
    
    // NSLog(@"_autoScrollDisplayLink: %@", _autoScrollDisplayLink);
    //if (!_autoScrollDisplayLink) {
        //[_autoScrollDisplayLink ]
        _scrollSpeed = fabs(120/_currentRefreshRate);
        // _scrollSpeed = 2;
        CGFloat scrollDirection = 0;
        if(scrollDown) scrollDirection = 1;
        if(scrollUp) scrollDirection = -1;
        _scrollSpeed = _scrollSpeed * scrollDirection;
        //NSLog(@"%f, scrollSpeed: %f", CACurrentMediaTime(), _scrollSpeed);

        _autoScrollDisplayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(startScroll)];
        [_autoScrollDisplayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }

    //}
}

- (void)stopAutoScroll {
    [_autoScrollDisplayLink invalidate];
    _autoScrollDisplayLink = nil;
}

- (BOOL)scrolledToTop {
    return self.scrollView.contentOffset.y <= 0;
}

- (BOOL)scrolledToBottom {
    CGFloat maxOffsetY = self.scrollView.contentSize.height - self.scrollView.bounds.size.height;
    return self.scrollView.contentOffset.y >= maxOffsetY + snapshot.bounds.size.height+50;
}


- (void)startScroll {
    
    if(![self scrolledToTop] && ![self scrolledToBottom]){
        CGPoint snapshotLocation = snapshot.center;
        snapshotLocation = CGPointMake(snapshotLocation.x, snapshotLocation.y+_scrollSpeed);
        snapshot.center = snapshotLocation;
    }
    
    CGPoint offset = self.scrollView.contentOffset;
    CGFloat newY = offset.y + _scrollSpeed;
    
    // 限制滚动范围
    newY = MAX(0, MIN(newY, self.scrollView.contentSize.height - self.scrollView.bounds.size.height+snapshot.bounds.size.height+50));

    [self.scrollView setContentOffset:CGPointMake(offset.x, newY) animated:NO];
    [self updateRelocationIndicatorFor:snapshot.center];
}

- (void)estimateFPSWithCompletion:(void (^)(CGFloat fps))completion {
    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleTick:)];

    // 让系统决定刷新率
    link.preferredFramesPerSecond = 0;

    // 关联block和时间戳
    objc_setAssociatedObject(link, @"fpsCompletion", completion, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(link, @"lastTimestamp", @(0), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)handleTick:(CADisplayLink *)link {
    NSTimeInterval lastTimestamp = [objc_getAssociatedObject(link, @"lastTimestamp") doubleValue];
    void (^completion)(CGFloat fps) = objc_getAssociatedObject(link, @"fpsCompletion");

    if (lastTimestamp > 0) {
        NSTimeInterval delta = link.timestamp - lastTimestamp;
        CGFloat fps = 1.0 / delta;

        // 先停止CADisplayLink，避免继续调用
        [link invalidate];
        link = nil;

        if (completion) {
            completion(fps);
        }

        // 清理关联，防止内存泄漏
        objc_setAssociatedObject(link, @"fpsCompletion", nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(link, @"lastTimestamp", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        objc_setAssociatedObject(link, @"lastTimestamp", @(link.timestamp), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}


- (NSInteger)parentStackIndexForLocation:(CGPoint)location {
    for (NSInteger i = _parentStack.arrangedSubviews.count-1; i >=0; i--) {
        UIView *subview = _parentStack.arrangedSubviews[i];
        // CGRect frame = [subview convertRect:subview.bounds toView:parentStack];
        CGFloat stackMinY = CGRectGetMinY(subview.frame);
        // NSLog(@" index: %ld, stackY: %f, touchY: %f", (long)i, CGRectGetMidY(subview.frame), location.y);
        if(stackMinY < location.y) return i;
    }
    return 0;
}

- (void)highlightedPurpleBackgroundForView:(UIView* )view{
    view.layer.cornerRadius = 6;
    view.layer.masksToBounds = YES;
    view.clipsToBounds = YES;
    view.backgroundColor = [[ThemeManager sidebarAccent] colorWithAlphaComponent:0.25];
}

- (void)highlightedBackgroundForView:(UIView* )view{
    view.layer.cornerRadius = 6;
    view.layer.masksToBounds = YES;
    view.clipsToBounds = YES;
    view.backgroundColor = [[ThemeManager sidebarAccent] colorWithAlphaComponent:0.15];
}


- (void)updateRelocationIndicatorFor:(CGPoint)locationInParentStack{
    uint16_t currentIndex = [self parentStackIndexForLocation:locationInParentStack];
    UIStackView* currentStack;
    for (NSInteger i = _parentStack.arrangedSubviews.count-1; i >=0; i--) {
        currentStack = _parentStack.arrangedSubviews[i];

        if(currentIndex == i){
            settingStackWillBeRelocatedToLowestPosition = false;
            if(i == _parentStack.arrangedSubviews.count-1 && locationInParentStack.y > CGRectGetMaxY(currentStack.frame)){
                [self highlightedPurpleBackgroundForView:snapshot];
                currentStack.backgroundColor = [UIColor clearColor];
                settingStackWillBeRelocatedToLowestPosition = true;
            }
            else{
                [self highlightedBackgroundForView:currentStack];
                snapshot.backgroundColor = [UIColor clearColor];
            }
        }
        else{
            currentStack.layer.cornerRadius = 0;
            currentStack.backgroundColor = [UIColor clearColor];
        }
    }
}

- (void)clearRelocationIndicator{
    for (UIView* view in _parentStack.arrangedSubviews) {
        view.layer.cornerRadius = 0;
        view.backgroundColor = [UIColor clearColor];
    }
}

- (void)findCapturedStackByTouchLocation:(CGPoint)point{
    UIView *touchedView = [_parentStack hitTest:point withEvent:nil];
    while(touchedView){
        NSLog(@"view captured: %@, %@", touchedView, touchedView.accessibilityIdentifier);
        if([touchedView isKindOfClass:[UIStackView class]] && touchedView.accessibilityIdentifier != nil){
            capturedStack = (UIStackView *)touchedView;
            break;
        }
        touchedView = touchedView.superview;
    }
}

- (UIAlertController* )prepareAddToFavoriteActionSheet{
    // actionsheet
    UIAlertController *actionSheet = [UIAlertController alertControllerWithTitle:nil
                                                                         message:nil
                                                                  preferredStyle:UIAlertControllerStyleActionSheet];
    UIAlertAction *addFavoriteAction = [UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Add to favorite"]
                                                                style:UIAlertActionStyleDefault
                                                              handler:^(UIAlertAction * _Nonnull action) {
        [self addSettingToFavorite:self->capturedStack];
        self->capturedStack.backgroundColor = [UIColor clearColor];
    }];
    UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:[self isIPhone] ? [LocalizationHelper localizedStringForKey:@"Cancel"] : @""
                                                            style:UIAlertActionStyleCancel
                                                          handler:^(UIAlertAction * _Nonnull action) {
        self->capturedStack.backgroundColor = [UIColor clearColor];
    }];
    
    [actionSheet addAction:addFavoriteAction];
    [actionSheet addAction:cancelAction];
    return actionSheet;
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gesture {
    CGPoint locationInParentStack = [gesture locationInView:_parentStack];
    CGPoint locationInRootView = [gesture locationInView:self.view.superview];
    if(currentSettingsMenuMode == AllSettings &&gesture.state == UIGestureRecognizerStateBegan) {
        [self findCapturedStackByTouchLocation:locationInParentStack];
        if(capturedStack == nil) return;
        [self highlightedBackgroundForView:capturedStack];
        UIAlertController* actionSheet = [self prepareAddToFavoriteActionSheet];
        actionSheet.popoverPresentationController.sourceView = capturedStack;
        [self presentViewController:actionSheet animated:YES completion:nil];
    }
    
    
    static CGPoint originalCenter;
    static NSInteger originalIndex;
    if(gesture.state == UIGestureRecognizerStateBegan){
        
        [self estimateFPSWithCompletion:^(CGFloat fps) {
            self->_currentRefreshRate = fps;
        }];
        _autoScrollDisplayLink = nil;
    }

    if(currentSettingsMenuMode == FavoriteSettings){
        switch (gesture.state) {
            case UIGestureRecognizerStateBegan:
                // 创建快照视图
                [self findCapturedStackByTouchLocation:locationInParentStack];
                if(capturedStack == nil) return;

                snapshot = [capturedStack snapshotViewAfterScreenUpdates:YES];
                //snapshot.center = capturedStack.center;
                snapshot.center = locationInParentStack;
                [_parentStack addSubview:snapshot];
                capturedStack.hidden = YES;
                originalCenter = capturedStack.center;
                originalIndex = [_parentStack.arrangedSubviews indexOfObject:capturedStack];
                break;
                
            case UIGestureRecognizerStateChanged:
                if(capturedStack == nil) return;
                snapshot.center = locationInParentStack;
                // NSLog(@"coordY in rootView: %f", locationInRootView.y);
                [self handleAutoScroll:locationInRootView];
                [self updateRelocationIndicatorFor:locationInParentStack];
                
                
                break;
            case UIGestureRecognizerStateCancelled:
            case UIGestureRecognizerStateEnded:
                if(capturedStack == nil) return;
                // 更新快照视图位置
                [self stopAutoScroll];
                [snapshot removeFromSuperview];
                snapshot = nil;
                // 计算新的插入位置
                NSInteger newIndex = [self parentStackIndexForLocation:locationInParentStack];
                [self clearRelocationIndicator];
                NSInteger oldIndex = [_parentStack.arrangedSubviews indexOfObject:capturedStack];
                newIndex = newIndex > oldIndex ? newIndex - 1 : newIndex;
                //NSLog(@"newidx %ld, oldidx %ld", newIndex, oldIndex);
                if(settingStackWillBeRelocatedToLowestPosition){
                    newIndex = newIndex + 1;
                    settingStackWillBeRelocatedToLowestPosition = false;
                }
                
                if (newIndex != NSNotFound) {
                    if(newIndex >= _parentStack.arrangedSubviews.count) newIndex = _parentStack.arrangedSubviews.count-1;
                    [_parentStack removeArrangedSubview:capturedStack];
                    [_parentStack insertArrangedSubview:capturedStack atIndex:newIndex];
                    // [parentStack addSubview:capturedStack];
                    originalIndex = newIndex;
                    capturedStack.hidden = NO;
                    [self saveFavoriteSettingStackIdentifiers];
                }
                // 移除快照视图，显示原始视图
                break;
                
            default:break;
        }
    }
}
    

- (void)addSettingToFavorite:(UIStackView* )settingStack{
    
    if([_favoriteSettingStackIdentifiers containsObject:settingStack.accessibilityIdentifier]) return;
    
    [_favoriteSettingStackIdentifiers addObject:settingStack.accessibilityIdentifier];
    for(NSString *identifier in _favoriteSettingStackIdentifiers){
        NSLog(@"favorite setting: %@", identifier);
    }
    
    [self saveFavoriteSettingStackIdentifiers];
}

- (void)attachRemoveButtonForStack:(UIStackView* )stack{
    UIButton* button = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
        [button setImage:[UIImage systemImageNamed:@"minus.circle" withConfiguration:config] forState:UIControlStateNormal];
    } else {
        [button setTitle:[LocalizationHelper localizedStringForKey:@"Remove"] forState:UIControlStateNormal];
    }
    button.accessibilityIdentifier = @"removeButton";
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.tintColor = [UIColor systemRedColor];
    
    [button addTarget:self action:@selector(removeSettingStackFromFavorites:) forControlEvents:UIControlEventTouchUpInside];
    
    [stack addSubview:button];
    [NSLayoutConstraint activateConstraints:@[
        [button.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor constant:-8],
        [button.topAnchor constraintEqualToAnchor:stack.topAnchor],
    ]];
}

// ⓘ sits right after the row title's text (see updateInfoButtonPositions).
- (void)attachInfoTagForStack:(UIStackView* )stack{
    UIButton* button = [self findInfoButtonFromStack:stack];
    if(button) return;
    button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightRegular];
    [button setImage:[UIImage systemImageNamed:@"info.circle" withConfiguration:config] forState:UIControlStateNormal];
    button.accessibilityIdentifier = @"infoButton";
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.tintColor = [ThemeManager sidebarAccent];
    [button addTarget:self action:@selector(infoButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    [stack addSubview:button];

    UILabel *title = [self titleLabelForStack:stack];
    UIView *anchor = title ?: stack.arrangedSubviews.firstObject;
    if (!anchor) return;
    if (title) {
        NSLayoutConstraint *leading = [button.leadingAnchor constraintEqualToAnchor:title.leadingAnchor constant:[self textWidthOfLabel:title] + 6];
        [NSLayoutConstraint activateConstraints:@[leading, [button.centerYAnchor constraintEqualToAnchor:title.centerYAnchor]]];
        if (!_infoButtonLeadingConstraints) _infoButtonLeadingConstraints = [NSMapTable weakToStrongObjectsMapTable];
        [_infoButtonLeadingConstraints setObject:leading forKey:button];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [button.trailingAnchor constraintEqualToAnchor:stack.trailingAnchor constant:-4],
            [button.centerYAnchor constraintEqualToAnchor:anchor.centerYAnchor],
        ]];
    }
}

- (void)updateInfoButtonPositions {
    for (UIButton *button in _infoButtonLeadingConstraints) {
        UIStackView *stack = (UIStackView *)button.superview;
        if (![stack isKindOfClass:[UIStackView class]]) continue;
        UILabel *title = [self titleLabelForStack:stack];
        if (!title) continue;
        CGFloat constant = [self textWidthOfLabel:title] + 6;
        NSLayoutConstraint *leading = [_infoButtonLeadingConstraints objectForKey:button];
        if (fabs(leading.constant - constant) > 0.5) leading.constant = constant;
    }
}

-  (void)infoButtonTapped:(UIButton* )sender{
    
    NSString* tipText = @"";
    NSString* onlineDocLink = @"";
    bool showOnlineDocAction = false;
    tipText = sender.superview.accessibilityIdentifier;
    if([sender.superview.accessibilityIdentifier isEqualToString: @"bitrateStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"bitrateStackTip"];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"yuv444Stack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"yuv444StackTip"];
        showOnlineDocAction = true;
        onlineDocLink = @"https://voidlink.yuque.com/org-wiki-voidlink-znirha/fa3tgr/koeimmrvt4o17auc?singleDoc#";
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"touchModeStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"touchModeStackTip"];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"pointerVelocityDividerStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"pointerVelocityDividerStackTip"];
        showOnlineDocAction = true;
        onlineDocLink =[LocalizationHelper localizedStringForKey:@"pointerVelocityDividerStackDoc"];
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"pointerVelocityFactorStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"pointerVelocityFactorStackTip"];
        showOnlineDocAction = true;
        onlineDocLink = [LocalizationHelper localizedStringForKey:@"pointerVelocityFactorStackDoc"];
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"hdrStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"hdrStackTip"];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"pipStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"pipStackTip"];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"slideToSettingsDistanceStack" ]){
        tipText = [LocalizationHelper localizedStringForKey:@"slideToSettingsDistanceStackTip"];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"unlockDisplayOrientationStack" ]){
        tipText = [LocalizationHelper localizedStringForKey:@"unlockDisplayOrientationStackTip"];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"optimizeGamesStack" ]){
        tipText = [LocalizationHelper localizedStringForKey:@"optimizeGamesStackTip"];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"localMousePointerModeStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"localMousePointerModeStackTip"];
        showOnlineDocAction = true;
        onlineDocLink = [LocalizationHelper localizedStringForKey:@"localMousePointerModeStackDoc"];
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"onScreenWidgetStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"onScreenWidgetStackTip"];
        showOnlineDocAction = true;
        onlineDocLink = [LocalizationHelper localizedStringForKey:@"onScreenWidgetStackDoc"];
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"physicalControllerComboStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"Map a physical controller button to a gamepad combo. Example: source R2 with command OSCB-OSCR2-50MS presses B first, then R2 after 50 ms, and holds both until physical R2 is released. Add * to a token (e.g. OSCB*) to tap it — press then auto-release — instead of holding. A mapped source is intercepted and will not also pass through as its original input."];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"externalDisplayModeStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"externalDisplayModeStackTip"];
        showOnlineDocAction = true;
        onlineDocLink = [LocalizationHelper localizedStringForKey:@"externalDisplayModeStackDoc"];
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"emulatedControllerTypeStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"emulatedControllerTypeStackTip"];
        showOnlineDocAction = true;
        onlineDocLink = [LocalizationHelper localizedStringForKey:@"emulatedControllerTypeStackDoc"];
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"gyroModeStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"gyroModeStackTip"];
        showOnlineDocAction = true;
        onlineDocLink = [LocalizationHelper localizedStringForKey:@"gyroModeStackDoc"];
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"renderingBackendStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"renderingBackendStackTip"];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"performanceGraphStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"performanceGraphStackTip"];
        showOnlineDocAction = false;
    }
    if([sender.superview.accessibilityIdentifier isEqualToString: @"framePacingStack"]){
        tipText = [LocalizationHelper localizedStringForKey:@"framePacingStackTip"];
        showOnlineDocAction = false;
    }

    

    UIAlertController *tipsAlertController = [UIAlertController alertControllerWithTitle: [LocalizationHelper localizedStringForKey:@"Tips"] message:tipText preferredStyle:UIAlertControllerStyleAlert];

    
    /*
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
     */
    
    UIAlertAction *readInstruction = [UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Online Documentation"]
                                                           style:UIAlertActionStyleDefault
                                                         handler:^(UIAlertAction *action){
        NSURL *url = [NSURL URLWithString:onlineDocLink];
        if ([[UIApplication sharedApplication] canOpenURL:url]) {
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
        }
    }];

    
    
    UIAlertAction *okAction = [UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"OK"]
                                                           style:UIAlertActionStyleDefault
                                                     handler:nil];
    
    
    if(showOnlineDocAction) [tipsAlertController addAction:readInstruction];
    [tipsAlertController addAction:okAction];
    [self presentViewController:tipsAlertController animated:YES completion:nil];
}



- (void)removeSettingStackFromFavorites:(UIButton* )sender{
    [sender.superview removeFromSuperview];
    [sender removeFromSuperview];
    [self saveFavoriteSettingStackIdentifiers];
}

- (void)layoutSettingsView{
    [self.scrollView layoutSubviews];
    
    //switchToAll/Favorite 调用此方法时，这些hiddenStack已身处新的superView中， 可以正常执行hidden = YES
    for(UIStackView* stack in hiddenStacks) stack.hidden = YES;

    [self refreshSettingsLayout];
    [self hideDynamicLabelsWhenOverlapped:self.parentStack];
}

// 旧版本iOS兼容必要
- (void)forceRestoreHeightTemporarilyForSettingStackParentView{
    for(UIStackView* stack in hiddenStacks) stack.hidden = NO;
    if(currentSettingsMenuMode == AllSettings){
        for(UIView* view in _parentStack.arrangedSubviews){
            if([view isKindOfClass:[MenuSectionView class]]){
                MenuSectionView* section = (MenuSectionView* )view;
                [section updateViewForFoldState];
            }
        }
    }
    else{
        NSLayoutConstraint* heightConstraint = [_parentStack.heightAnchor constraintEqualToConstant:666];
        heightConstraint.active = YES;
        CGSize fittingSize = [_parentStack systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
        heightConstraint.constant = fittingSize.height;
    }
}

- (void)switchToFavoriteSettings{
    [self forceRestoreHeightTemporarilyForSettingStackParentView];
    [_parentStack removeFromSuperview];
    currentSettingsMenuMode = FavoriteSettings;
    [self initParentStack];
    [self updateTheme];
    DataManager* dataMan = [[DataManager alloc] init];
    Settings *currentSettings = [dataMan retrieveSettings];
    currentSettings.settingsMenuMode = [NSNumber numberWithInteger:currentSettingsMenuMode];
    [dataMan saveData];
    
    [self loadFavoriteSettingStackIdentifiers];
    for(NSString* settingIdentifier in _favoriteSettingStackIdentifiers){
        // A favorite saved by an older build may name a setting that no longer exists.
        UIStackView *settingStack = _settingStackDict[settingIdentifier];
        if (!settingStack) continue;
        [MenuSectionView styleRow:settingStack indented:NO]; // no parent row next to it here
        [_parentStack addArrangedSubview:settingStack];
    }
    [self hideDynamicLabelsWhenOverlapped:self.parentStack];
    [self layoutSettingsView];
}

- (void)switchToAllSettings{
    [self forceRestoreHeightTemporarilyForSettingStackParentView];
    currentSettingsMenuMode = AllSettings;
    [_parentStack removeFromSuperview];
    [self initParentStack];
    [self layoutSections];
    [self updateTheme];
        //[self doneRemoveSettingItem];
    DataManager* dataMan = [[DataManager alloc] init];
    Settings *currentSettings = [dataMan retrieveSettings];
    currentSettings.settingsMenuMode = [NSNumber numberWithInteger:currentSettingsMenuMode];
    [dataMan saveData];
    [self layoutSettingsView];
}

- (void)enterRemoveSettingItemMode{
    currentSettingsMenuMode = RemoveSettingItem;
    for(UIStackView* stack in _parentStack.arrangedSubviews){
        for(UIView* view in stack.subviews){
            if([view.accessibilityIdentifier isEqualToString:@"infoButton"]) view.hidden = YES;
            // view.userInteractionEnabled = false;
        }
        [self attachRemoveButtonForStack:stack];
        // stack.userInteractionEnabled = false;
    }
}

- (void)doneRemoveSettingItem{
    currentSettingsMenuMode = FavoriteSettings;
    for(UIStackView* stack in _parentStack.arrangedSubviews){
        //stack.userInteractionEnabled = true;
        for(UIView* view in stack.subviews){
            //view.
            if([view.accessibilityIdentifier isEqualToString:@"infoButton"]) view.hidden = NO;
            if([view.accessibilityIdentifier isEqualToString:@"removeButton"]) [view removeFromSuperview];
        }
    }
}

/*
- (BOOL)isFirstLaunch {
    NSString *key = @"appHasLaunchedBefore";
    BOOL launchedBefore = [[NSUserDefaults standardUserDefaults] boolForKey:key];

    if (!launchedBefore) {
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:key];
        [[NSUserDefaults standardUserDefaults] synchronize]; // iOS 12+ 可省略
        return YES;
    }
    return NO;
}
*/

- (void)saveFavoriteSettingStackIdentifiers {
    
    if(currentSettingsMenuMode != AllSettings){
        [_favoriteSettingStackIdentifiers removeAllObjects];
        //for(NSInteger i = 0; i < parentStack.arrangedSubviews.count; i++){
        for(NSInteger i = 0; i < _parentStack.arrangedSubviews.count; i++){
            [_favoriteSettingStackIdentifiers addObject:_parentStack.arrangedSubviews[i].accessibilityIdentifier];
        }
    }
    [[NSUserDefaults standardUserDefaults] setObject:_favoriteSettingStackIdentifiers forKey:@"FavoriteSettingStackIdentifiers"];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

- (void)loadFavoriteSettingStackIdentifiers {
    NSArray *savedArray = [[NSUserDefaults standardUserDefaults] objectForKey:@"FavoriteSettingStackIdentifiers"];
        
    if ([savedArray isKindOfClass:[NSArray class]]) {
        // Swap X/Y used to share the A/B row; once, give it its own favorite
        // right after A/B so the split doesn't drop it from the list.
        NSString *swapSplitMigrationKey = @"FavoriteSettingsSwapXySplitV1";
        if (![[NSUserDefaults standardUserDefaults] boolForKey:swapSplitMigrationKey]) {
            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:swapSplitMigrationKey];
            NSUInteger swapIndex = [savedArray indexOfObject:@"swapAbaxyStack"];
            if (swapIndex != NSNotFound && ![savedArray containsObject:@"swapXyStack"]) {
                NSMutableArray *migrated = [savedArray mutableCopy];
                [migrated insertObject:@"swapXyStack" atIndex:swapIndex + 1];
                savedArray = migrated;
                [[NSUserDefaults standardUserDefaults] setObject:savedArray forKey:@"FavoriteSettingStackIdentifiers"];
            }
        }
        // The old gesture rows were replaced by the gesture table; carry their
        // favorites over to the matching new rows.
        NSDictionary<NSString *, NSString *> *renamed = @{
            @"softKeyboardGestureStack": @"gestureSoftKeyboardStack",
            @"slideToSettingsScreenEdgeStack": @"gestureOpenSettingsStack",
            @"slideToToolboxScreenEdgeStack": @"gestureOpenToolboxStack",
        };
        _favoriteSettingStackIdentifiers = [NSMutableArray array];
        for (id item in savedArray) {
            if (![item isKindOfClass:[NSString class]]) continue;
            NSString *identifier = renamed[item] ?: item;
            if (![_favoriteSettingStackIdentifiers containsObject:identifier]) [_favoriteSettingStackIdentifiers addObject:identifier];
        }
    } else {
        _favoriteSettingStackIdentifiers = [NSMutableArray array];
        [_favoriteSettingStackIdentifiers addObject:@"resolutionStack"];
        [_favoriteSettingStackIdentifiers addObject:@"fpsStack"];
        [_favoriteSettingStackIdentifiers addObject:@"bitrateStack"];
        [_favoriteSettingStackIdentifiers addObject:@"codecStack"];
        [_favoriteSettingStackIdentifiers addObject:@"hdrStack"];
        [_favoriteSettingStackIdentifiers addObject:@"yuv444Stack"];
        [_favoriteSettingStackIdentifiers addObject:@"pipStack"];
        [_favoriteSettingStackIdentifiers addObject:@"touchModeStack"];
        [_favoriteSettingStackIdentifiers addObject:@"pointerVelocityDividerStack"];
        [_favoriteSettingStackIdentifiers addObject:@"pointerVelocityFactorStack"];
        [_favoriteSettingStackIdentifiers addObject:@"mousePointerVelocityStack"];
        [_favoriteSettingStackIdentifiers addObject:@"onScreenWidgetStack"];
        [_favoriteSettingStackIdentifiers addObject:@"pipStack"];
        [_favoriteSettingStackIdentifiers addObject:@"backgroundSessionTimerStack"];
        [_favoriteSettingStackIdentifiers addObject:@"statsOverlayStack"];
        [_favoriteSettingStackIdentifiers addObject:@"gestureOpenSettingsStack"];
        [_favoriteSettingStackIdentifiers addObject:@"gestureOpenToolboxStack"];
        [_favoriteSettingStackIdentifiers addObject:@"gestureSoftKeyboardStack"];
        [_favoriteSettingStackIdentifiers addObject:@"slideToSettingsDistanceStack"];
        [_favoriteSettingStackIdentifiers addObject:@"unlockDisplayOrientationStack"];
    }
    
    /*
    for(NSString* str in _favoriteSettingStackIdentifiers){
        NSLog(@"favarite setting loaded: %@", str);
    }
     */
}

- (void)viewDidLoad {
    //[self updateTheme];
    
    settingStackWillBeRelocatedToLowestPosition = false;
    hiddenStacks = [[NSMutableSet alloc] init];

    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"_UIConstraintBasedLayoutLogUnsatisfiable"];

    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
    [self.view addGestureRecognizer:longPress];

    _settingStackDict = [[NSMutableDictionary alloc] init];

 
    for(UIView* view in self.view.subviews){
        [view removeFromSuperview];
    }
    [self initParentStack];
    [self configureSplitSwapButtonControls];
    // Storyboard segmented controls with more options than fit on one line
    // become pull-downs (before layoutSections so value labels anchor to them).
    [self installPullDownForSegmentedControl:self.resolutionSelector];
    [self installPullDownForSegmentedControl:self.codecSelector];
    [self installPullDownForSegmentedControl:self.onScreenWidgetSelector];
    [self installPullDownForSegmentedControl:self.gyroModeSelector];
    UIStackView *enableOswRow = self.enableOswSwitchStack;
    enableOswRow.alignment = UIStackViewAlignmentCenter;
    enableOswRow.layoutMargins = UIEdgeInsetsMake(4, MenuSectionRowInset, 0, 0); // depends on the touch mode above it
    enableOswRow.layoutMarginsRelativeArrangement = YES;
    [self layoutSections];


    // [self swi];

    self->slideToCloseSettingsViewRecognizer = [[CustomEdgeSlideGestureRecognizer alloc] initWithTarget:self action:@selector(edgeSwiped)];
    slideToCloseSettingsViewRecognizer.edges = UIRectEdgeLeft;
    slideToCloseSettingsViewRecognizer.normalizedThresholdDistance = 0.0;
    slideToCloseSettingsViewRecognizer.EDGE_TOLERANCE = 10;
    slideToCloseSettingsViewRecognizer.immediateTriggering = true;
    slideToCloseSettingsViewRecognizer.delaysTouchesBegan = NO;
    slideToCloseSettingsViewRecognizer.delaysTouchesEnded = NO;
    [self.view addGestureRecognizer:slideToCloseSettingsViewRecognizer];

    justEnteredSettingsView = true;

    // The sidebar follows the system appearance: its colors are the dynamic
    // ThemeManager sidebar tokens (dark and light), see updateTheme.

    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings* currentSettings = [dataMan getSettings];

    currentSettingsMenuMode = currentSettings.settingsMenuMode.intValue;
    [self loadFavoriteSettingStackIdentifiers];
    if(currentSettings.settingsMenuMode.intValue == FavoriteSettings) [self switchToFavoriteSettings];

    // Ensure we pick a bitrate that falls exactly onto a slider notch
    _bitrate = bitrateTable[[self getSliderValueForBitrate:[currentSettings.bitrate intValue]]];

    // Get the size of the screen with and without safe area insets
    // UIWindow *window = UIApplication.sharedApplication.windows.firstObject;
    // CGFloat screenScale = window.screen.scale;
    // CGFloat safeAreaWidth = (window.frame.size.width - window.safeAreaInsets.left - window.safeAreaInsets.right) * screenScale;
    // CGFloat fullScreenWidth = window.frame.size.width * screenScale;
    // CGFloat fullScreenHeight = window.frame.size.height * screenScale;

    [self.resolutionSelector removeSegmentAtIndex:0 animated:NO]; // remove 360p
    [self.resolutionSelector removeSegmentAtIndex:5 animated:NO]; // remove custom segment
    // iOS12 compatibility:
    self.resolutionSelector.selectedSegmentIndex = 3;
    [self.resolutionSelector setNeedsLayout];

    resolutionTable[5] = CGSizeMake([currentSettings.width integerValue], [currentSettings.height integerValue]); // custom initial value
    [self updateResolutionTable];


    NSInteger framerate;
    switch ([currentSettings.framerate integerValue]) {
        case 30:
            framerate = 0;
            break;
        default:
        case 60:
            framerate = 1;
            break;
        case 120:
            framerate = 2;
            break;
    }

    NSInteger resolution = currentSettings.resolutionSelected.integerValue;
    if(resolution >= RESOLUTION_TABLE_SIZE){
        resolution = 0;
    }

    // Only show the 120 FPS option if we have a > 60-ish Hz display
    bool enable120Fps = false;
    if (@available(iOS 10.3, tvOS 10.3, *)) {
        if ([UIScreen mainScreen].maximumFramesPerSecond > 62) {
            enable120Fps = true;
        }
    }
    if (!enable120Fps) {
        [self.framerateSelector removeSegmentAtIndex:2 animated:NO];
    }

    // Disable codec selector segments for unsupported codecs
    #if defined(__IPHONE_16_0) || defined(__TVOS_16_0)
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1))
    #endif
    {
        [self.codecSelector removeSegmentAtIndex:2 animated:NO];
    }
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
        [self.codecSelector removeSegmentAtIndex:1 animated:NO];
        
        // Only enable the 4K option for "recent" devices. We'll judge that by whether
        // they support HEVC decoding (A9 or later).
        [self.resolutionSelector setEnabled:NO forSegmentAtIndex:2];
    }
    switch (currentSettings.preferredCodec) {
        case CODEC_PREF_AUTO:
            [self.codecSelector setSelectedSegmentIndex:self.codecSelector.numberOfSegments - 1];
            break;
            
        case CODEC_PREF_AV1:
            [self.codecSelector setSelectedSegmentIndex:2];
            break;
            
        case CODEC_PREF_HEVC:
            [self.codecSelector setSelectedSegmentIndex:1];
            break;
            
        case CODEC_PREF_H264:
            [self.codecSelector setSelectedSegmentIndex:0];
            break;
    }

    if (![self hdrSupported]) {
        [self.hdrSwitch setOn:NO];
        [self.hdrSwitch setEnabled:NO];
    }
    else {
        [self.hdrSwitch setOn:currentSettings.enableHdr];
    }

    [self.yuv444Switch setOn:currentSettings.enableYUV444];
    
    [self.pipSwitch setOn:currentSettings.enablePIP];
    if(@available(iOS 15.0, *)) [self.pipSwitch setEnabled:true];
    else{
        [self.pipSwitch setOn:false];
        [self.pipSwitch setEnabled:false];
    }
    
    [self.statsOverlaySelector setSelectedSegmentIndex:currentSettings.statsOverlayLevel.intValue];

    NSInteger renderingBackend = [currentSettings.renderingBackend integerValue];
    [self.renderingBackendSelector setSelectedSegmentIndex:renderingBackend];
    [self.renderingBackendSelector addTarget:self action:@selector(renderingBackendChanged:) forControlEvents:UIControlEventValueChanged];

    NSInteger framePacingMode = [currentSettings.framePacingMode integerValue];
    [self.framePacingModeSelector setSelectedSegmentIndex:framePacingMode];
    [self.framePacingModeSelector addTarget:self action:@selector(framePacingModeChanged:) forControlEvents:UIControlEventValueChanged];
    [self framePacingModeChanged:self.framePacingModeSelector];

    [self renderingBackendChanged:self.renderingBackendSelector]; // Update PiP and frame pacing state based on current selection

    [self.citrixX1MouseSwitch setOn:currentSettings.btMouseSupport];
    [self.optimizeGamesSwitch setOn: currentSettings.optimizeGames];
    [self.multiControllerSwitch setOn:currentSettings.multiController];
    [self.swapAbSwitch setOn:currentSettings.swapABButtons];
    [self.swapXySwitch setOn:currentSettings.swapXYButtons];
    [self.sendDummyEventSwitch setOn:currentSettings.sendDummyEvent];
    
    [self.gyroModeSelector setSelectedSegmentIndex:currentSettings.gyroMode.intValue];
    [self.gyroSensitivitySlider setValue: (uint16_t)(currentSettings.gyroSensitivity.floatValue * 100) animated:YES]; // Load old setting.
    [self.gyroSensitivitySlider addTarget:self action:@selector(gyroSensitivitySliderMoved:) forControlEvents:(UIControlEventValueChanged)]; // Update label display when slider is being moved.
    [self gyroSensitivitySliderMoved:self.gyroSensitivitySlider];
    
    if (@available(iOS 14.0, tvOS 14.0, *)) nil;
    else{
        [self.gyroModeSelector setEnabled:false forSegmentAtIndex:1];
        [self.gyroModeSelector setEnabled:false forSegmentAtIndex:3];
    }
    CMMotionManager *motionManager = [[CMMotionManager alloc] init];
    [self.gyroModeSelector setEnabled:[motionManager isGyroAvailable] forSegmentAtIndex:2];
    
    [self.emulatedControllerTypeSelector setSelectedSegmentIndex:[self controllerTypeToSegmentIndex:currentSettings.emulatedControllerType.intValue]];
    [self.emulatedControllerTypeSelector addTarget:self action:@selector(emulatedControllerTypeChanged:) forControlEvents:(UIControlEventValueChanged)]; // Update label display when slider is being moved.
    [self emulatedControllerTypeChanged:self.emulatedControllerTypeSelector];
    


    [self.audioOnPcSwitch setOn:currentSettings.playAudioOnPC];
    [self updateAudioOnPcAvailability];
    _lastSelectedResolutionIndex = resolution;
    [self.resolutionSelector setSelectedSegmentIndex:resolution];
    [self.resolutionSelector addTarget:self action:@selector(newResolutionChosen) forControlEvents:UIControlEventValueChanged];

    [self.framerateSelector setSelectedSegmentIndex:framerate];
    [self.framerateSelector addTarget:self action:@selector(updateBitrate) forControlEvents:UIControlEventValueChanged];
    [self.yuv444Switch addTarget:self action:@selector(updateBitrate) forControlEvents:UIControlEventValueChanged];
    [self.bitrateSlider setMinimumValue:0];
    [self.bitrateSlider setMaximumValue:(sizeof(bitrateTable) / sizeof(*bitrateTable)) - 1];
    [self.bitrateSlider setValue:[self getSliderValueForBitrate:_bitrate] animated:YES];
    [self.bitrateSlider addTarget:self action:@selector(bitrateSliderMoved) forControlEvents:UIControlEventValueChanged];
    [self updateBitrateText];
    [self updateResolutionDisplayLabel];

    [self.frameQueueSizeSlider setMinimumValue:1];
    [self.frameQueueSizeSlider setMaximumValue:5];
    [self.frameQueueSizeSlider setValue:currentSettings.frameQueueSize.intValue];
    [self.frameQueueSizeSlider addTarget:self action:@selector(frameQueueSizeSliderMoved:) forControlEvents:UIControlEventValueChanged];
    [self frameQueueSizeSliderMoved:self.frameQueueSizeSlider];

    [self.enableGraphsSwitch setOn:currentSettings.enableGraphs animated:NO]; // Add this line
    [self.enableGraphsSwitch addTarget:self action:@selector(enableGraphsChanged:) forControlEvents:UIControlEventValueChanged];
    [self enableGraphsChanged:self.enableGraphsSwitch];
    [self.graphOpacityStepper setMinimumValue:0];
    [self.graphOpacityStepper setMaximumValue:100];
    [self.graphOpacityStepper setValue:(int)currentSettings.graphOpacity.intValue];
    [self.graphOpacityStepper addTarget:self action:@selector(graphOpacityStepperTapped:) forControlEvents:UIControlEventValueChanged];
    [self graphOpacityStepperTapped:self.graphOpacityStepper];

    if (@available(iOS 18.0, tvOS 18.0, *)) {}else{
        [self.audioConfigSelector removeSegmentAtIndex:1 animated:false];
        [self.audioConfigSelector removeSegmentAtIndex:1 animated:false]; // segment 2 goes away when you remove index 2
        [self.audioConfigSelector setTitle:[LocalizationHelper localizedStringForKey:@"Stereo (surround sound available for iOS18+)"] forSegmentAtIndex:0];
        [self.audioConfigSelector setEnabled:NO];
    }
    switch ([currentSettings.audioConfig integerValue]) {
        case 2:
            [self.audioConfigSelector setSelectedSegmentIndex:0];
            break;
        case 6:
            [self.audioConfigSelector setSelectedSegmentIndex:1];
            break;
        case 8:
            [self.audioConfigSelector setSelectedSegmentIndex:2];
            break;
    }

    // Unlock Display Orientation setting
    bool unlockDisplayOrientationSelectorEnabled = [self isFullScreenRequired] || [self isIPhone];//need "requires fullscreen" enabled in the app bunddle to make runtime orientation limitation working
    if(unlockDisplayOrientationSelectorEnabled) [self.unlockDisplayOrientationSelector setSelectedSegmentIndex:currentSettings.unlockDisplayOrientation ? 1 : 0];
    else [self.unlockDisplayOrientationSelector setSelectedSegmentIndex:1]; // can't lock screen orientation in this mode = Display Orientation always unlocked
    [self.unlockDisplayOrientationSelector setEnabled:unlockDisplayOrientationSelectorEnabled];

    [self.backgroundSessionTimerSlider setValue:(uint32_t)currentSettings.backgroundSessionTimer.floatValue];
    [self.backgroundSessionTimerSlider addTarget:self action:@selector(backgroundSessionTimerSliderMoved:) forControlEvents:UIControlEventValueChanged];
    [self backgroundSessionTimerSliderMoved:self.backgroundSessionTimerSlider];

    // Snap screen to top
    BOOL snapEnabled = [[NSUserDefaults standardUserDefaults] boolForKey:@"snapScreenToTop"];
    NSInteger ratioMode = [[NSUserDefaults standardUserDefaults] integerForKey:@"snapScreenRatioMode"]; // 0:16:9 1:Full Screen
    if (self.snapScreenToTopSwitch) {
        [self.snapScreenToTopSwitch setOn:snapEnabled];
        [self.snapScreenToTopSwitch addTarget:self action:@selector(snapScreenToTopChanged:) forControlEvents:UIControlEventValueChanged];
    }
    if (self.screenRatioSelector) {
        [self.screenRatioSelector setSelectedSegmentIndex:ratioMode];
        [self.screenRatioSelector addTarget:self action:@selector(screenRatioChanged:) forControlEvents:UIControlEventValueChanged];
        [self.screenRatioStack setHidden:!snapEnabled];
        [self refreshScreenRatioSelector];
    }
    if (videoSection) {
        [self refreshSettingsLayout];
    }

    // lift streamview setting
    [self.liftStreamViewForKeyboardSelector setSelectedSegmentIndex:currentSettings.liftStreamViewForKeyboard ? 1 : 0];// Load old setting

    // showkeyboard toolbar setting
    [self.softKeyboardToolbarSwitch setOn:currentSettings.showKeyboardToolbar];// Load old setting

    // reverse mouse wheel direction setting
    [self.reverseMouseWheelDirectionSelector setSelectedSegmentIndex:currentSettings.reverseMouseWheelDirection ? 1 : 0];// Load old setting

    //  edge swipe distance (settings / toolbox edge gestures)
    [self.slideToMenuDistanceSlider setValue:currentSettings.slideToSettingsDistance.floatValue];
    [self.slideToMenuDistanceSlider addTarget:self action:@selector(slideToMenuDistanceSliderMoved:) forControlEvents:(UIControlEventValueChanged)]; // Update label display when slider is being moved.
    [self slideToMenuDistanceSliderMoved:self.slideToMenuDistanceSlider];



    //TouchMode & OSC Related Settings:

    // pointer veloc setting, will be enable/disabled by touchMode
    [self.pointerVelocityModeDividerSlider setValue: (uint8_t)(currentSettings.pointerVelocityModeDivider.floatValue * 100) animated:YES]; // Load old setting.
    [self.pointerVelocityModeDividerSlider addTarget:self action:@selector(pointerVelocityModeDividerSliderMoved:) forControlEvents:(UIControlEventValueChanged)]; // Update label display when slider is being moved.
    [self pointerVelocityModeDividerSliderMoved:self.pointerVelocityModeDividerSlider];

    // init pointer veloc setting,  will be enable/disabled by touchMode
    [self.touchPointerVelocityFactorSlider setValue: [self map_SliderValue_fromVelocFactor: currentSettings.touchPointerVelocityFactor.floatValue] animated:YES]; // Load old setting.
    [self.touchPointerVelocityFactorSlider addTarget:self action:@selector(touchPointerVelocityFactorSliderMoved:) forControlEvents:(UIControlEventValueChanged)]; // Update label display when slider is being moved.
    [self touchPointerVelocityFactorSliderMoved:self.touchPointerVelocityFactorSlider];

    // async native touch event
    // [self.asyncNativeTouchPrioritySelector setSelectedSegmentIndex:currentSettings.asyncNativeTouchPriority.intValue]; // load old setting of asyncNativeTouchPriority
    // [self.asyncNativeTouchPrioritySelector addTarget:self action:@selector(asyncNativeTouchPriorityChanged) forControlEvents:UIControlEventValueChanged];

    // init relative touch mouse pointer veloc setting,  will be enable/disabled by touchMode
    [self.mousePointerVelocityFactorSlider setValue:[self map_SliderValue_fromVelocFactor: currentSettings.mousePointerVelocityFactor.floatValue] animated:YES]; // Load old setting.
    [self.mousePointerVelocityFactorSlider addTarget:self action:@selector(mousePointerVelocityFactorSliderMoved:) forControlEvents:(UIControlEventValueChanged)]; // Update label display when slider is being moved.
    [self mousePointerVelocityFactorSliderMoved:self.mousePointerVelocityFactorSlider];


    // this setting will be affected by touchMode, must be loaded before them.
    NSInteger onscreenControlsLevel = [currentSettings.onscreenControls integerValue];
    [self.onScreenWidgetSelector setSelectedSegmentIndex:onscreenControlsLevel];
    [self.onScreenWidgetSelector addTarget:self action:@selector(onScreenWidgetChanged) forControlEvents:UIControlEventValueChanged];
    [self onScreenWidgetChanged];

    // touch move event interval for native-touch.
    [self.touchMoveEventIntervalSlider setValue:currentSettings.touchMoveEventInterval.intValue animated:YES]; // Load old setting.
    [self.touchMoveEventIntervalSlider addTarget:self action:@selector(touchMoveEventIntervalSliderMoved:) forControlEvents:(UIControlEventValueChanged)]; // Update label display when slider is being moved.
    [self touchMoveEventIntervalSliderMoved:self.touchMoveEventIntervalSlider];


    // this part will enable/disable oscSelector & the asyncNativeTouchPriority selector
    uint8_t touchModeSelectorIndex = currentSettings.touchMode.intValue == NativeTouchOnly ? NativeTouch : currentSettings.touchMode.intValue;
    [self.touchModeSelector setSelectedSegmentIndex:touchModeSelectorIndex]; //Load old touchMode setting
    [self.touchModeSelector addTarget:self action:@selector(touchModeChanged:) forControlEvents:UIControlEventValueChanged];
    [self touchModeChanged:self.touchModeSelector];

    self.enableOswSwitchStack.hidden = !(currentSettings.touchMode.intValue == NativeTouch || currentSettings.touchMode.intValue == NativeTouchOnly);
    [self.enableOswForNativeTouchSwitch setOn:currentSettings.touchMode.intValue != NativeTouchOnly];
    [self.enableOswForNativeTouchSwitch addTarget:self action:@selector(enableOswForNativeTouchSwitchFlipped:) forControlEvents:UIControlEventValueChanged];
    [self enableOswForNativeTouchSwitchFlipped:self.enableOswForNativeTouchSwitch];

    [self.externalDisplayModeSelector setSelectedSegmentIndex:currentSettings.externalDisplayMode.integerValue];
    [self.localMousePointerModeSelector setSelectedSegmentIndex:currentSettings.localMousePointerMode.integerValue];

    // Segments were removed above (360p, Custom, unsupported codecs / 120 FPS).
    [self refreshPullDownButtons];
    justEnteredSettingsView = false;
}

// Choosing Custom OSC outside a stream goes straight to the layout editor
// (in a stream the gesture table's layout editor gesture opens it).
- (void)showCustomOswTip {
    if (!self->_mainFrameViewController.settingsExpandedInStreamView) {
        [self invokeOscLayout];
    }
}

- (bool)isOswEnabled{
    return [self isNotNativeTouchOnly] && self.onScreenWidgetSelector.selectedSegmentIndex != OnScreenControlsLevelOff;
}

- (bool)isCustomOswEnabled{
    return [self isOswEnabled] && self.onScreenWidgetSelector.selectedSegmentIndex == OnScreenControlsLevelCustom;
}

- (bool)isNotNativeTouchOnly{
    return (self.enableOswForNativeTouchSwitch.isOn && self.touchModeSelector.selectedSegmentIndex == NativeTouch) || self.touchModeSelector.selectedSegmentIndex == RelativeTouch || self.touchModeSelector.selectedSegmentIndex == AbsoluteTouch;
}

- (void)renderingBackendChanged:(UISegmentedControl *)sender {
    // Disable PiP toggle when Metal renderer is selected
    if (sender.selectedSegmentIndex == RENDER_METAL) {
        // Performance mode (Metal renderer) selected - disable PiP
        [self.pipSwitch setOn:NO animated:YES];
        [self.pipSwitch setEnabled:NO];
        // Set pacing method to Queue and disable selector
        [self.framePacingModeSelector setSelectedSegmentIndex:FramePacingModeQueue];
        [self.framePacingModeSelector setEnabled:NO];
    } else {
        // Balanced mode (AVSB renderer) - enable PiP toggle if iOS 15+
        if (@available(iOS 15.0, *)) {
            [self.pipSwitch setEnabled:YES];
        } else {
            [self.pipSwitch setOn:NO];
            [self.pipSwitch setEnabled:NO];
        }
        [self.framePacingModeSelector setEnabled:YES];
    }

    // Get the current settings to compare with the new selection
    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings* currentSettings = [dataMan getSettings];
    NSInteger previousBackend = [currentSettings.renderingBackend integerValue];

    // Check if the rendering backend has actually changed
    if (previousBackend != sender.selectedSegmentIndex) {
        // Show alert to prompt user to restart the app
        NSString *message = [LocalizationHelper localizedStringForKey: sender.selectedSegmentIndex == 1 ? @"PerfModeTip" : @"Rendering mode change requires app restart"];
        
        UIAlertController *alertController = [UIAlertController alertControllerWithTitle:[LocalizationHelper localizedStringForKey:@"Restart Required"]
                                                                                 message:message
                                                                          preferredStyle:UIAlertControllerStyleAlert];
        
        UIAlertAction *quitAction = [UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Quit Now"]
                                                              style:UIAlertActionStyleDestructive
                                                            handler:^(UIAlertAction * _Nonnull action) {

            DataManager* directDataMan = [[DataManager alloc] init];
            Settings* directSettings = [directDataMan retrieveSettings];
            directSettings.renderingBackend = [NSNumber numberWithInteger:sender.selectedSegmentIndex];
            [directDataMan saveData];
            
            [self saveSettings];
            
            exit(0);
        }];
        
        UIAlertAction *laterAction = [UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Later"]
                                                               style:UIAlertActionStyleCancel
                                                             handler:^(UIAlertAction * _Nonnull action) {
            // Save settings immediately to persist the renderer change
            [self saveSettings];
        }];
        
        [alertController addAction:laterAction];
        [alertController addAction:quitAction];
        [self presentViewController:alertController animated:YES completion:nil];
    }
}

- (void)framePacingModeChanged:(UISegmentedControl *)sender {
    // Hide frame queue size for Off and Legacy modes
    [self setHidden:(sender.selectedSegmentIndex == FramePacingModeOff || sender.selectedSegmentIndex == FramePacingModeLegacy) forStack:self.frameQueueSizeStack];
    [self refreshSettingsLayout];

    if(sender.selectedSegmentIndex == FramePacingModeOff || sender.selectedSegmentIndex == FramePacingModeLegacy){
        [self.enableGraphsSwitch setOn:NO];
        [self findDynamicLabelFromStack:_graphOpacityStack].hidden = YES;
    }
    [self.enableGraphsSwitch setEnabled:sender.selectedSegmentIndex == FramePacingModeQueue];
    [self.graphOpacityStepper setEnabled:self.enableGraphsSwitch.isOn];
    [self setHidden:(sender.selectedSegmentIndex == FramePacingModeOff || sender.selectedSegmentIndex == FramePacingModeLegacy) forStack:self.performanceGraphStack];
    [self refreshSettingsLayout];

    /*
    if (sender.selectedSegmentIndex == FramePacingModeLegacy) {
        // Legacy mode selected - disable frames to buffer and graph settings
        [self.frameQueueSizeSlider setEnabled:NO];
        [self.enableGraphsSwitch setOn:NO animated:YES];

        [self.enableGraphsSwitch setEnabled:NO];
        [self.graphOpacityStepper setEnabled:NO];
    } else {
        // Queue mode selected - enable frames to buffer and graph settings
        [self.frameQueueSizeSlider setEnabled:YES];
        [self.enableGraphsSwitch setEnabled:YES];

        if (self.enableGraphsSwitch.isOn) {
            [self.graphOpacityStepper setEnabled:YES];
        }
    }*/
}

- (void)onScreenWidgetChanged{
    
    BOOL isIPhone = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    if (isIPhone) {
        UIStoryboard *storyboard = [UIStoryboard storyboardWithName:@"iPhone" bundle:nil];
        self.layoutOnScreenControlsVC = [storyboard instantiateViewControllerWithIdentifier:@"LayoutOnScreenControlsViewController"];
    }
    else {
        UIStoryboard *storyboard = [UIStoryboard storyboardWithName:@"iPad" bundle:nil];
        self.layoutOnScreenControlsVC = [storyboard instantiateViewControllerWithIdentifier:@"LayoutOnScreenControlsViewController"];
        self.layoutOnScreenControlsVC.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    
    bool customOscEnabled = [self isCustomOswEnabled];
    NSLog(@"customOscEnabled %d", customOscEnabled);
    // The layout editor's trigger lives in the gesture table now.
    UILabel* oswDynamicLabel = [self findDynamicLabelFromStack:self.onScreenWidgetStack];
    oswDynamicLabel.text = @"";
    oswDynamicLabel.hidden = YES;
    if(customOscEnabled && !justEnteredSettingsView) {
        // [self.keyboardToggleFingerNumSlider setValue:3.0];
        // [self keyboardToggleFingerNumSliderMoved];
      [self showCustomOswTip];
    }
}

- (void)invokeOscLayout{
    // init CustomOSC stuff
    /* sets a reference to the correct 'LayoutOnScreenControlsViewController' depending on whether the user is on an iPhone or iPad */
    // self.layoutOnScreenControlsVC = [[LayoutOnScreenControlsViewController alloc] init];
    BOOL isIPhone = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPhone);
    if (isIPhone) {
        UIStoryboard *storyboard = [UIStoryboard storyboardWithName:@"iPhone" bundle:nil];
        self.layoutOnScreenControlsVC = [storyboard instantiateViewControllerWithIdentifier:@"LayoutOnScreenControlsViewController"];
    }
    else {
        UIStoryboard *storyboard = [UIStoryboard storyboardWithName:@"iPad" bundle:nil];
        self.layoutOnScreenControlsVC = [storyboard instantiateViewControllerWithIdentifier:@"LayoutOnScreenControlsViewController"];
        self.layoutOnScreenControlsVC.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    
    self.layoutOnScreenControlsVC.view.backgroundColor = [UIColor colorWithWhite:0.55 alpha:1.0];
    [self presentViewController:self.layoutOnScreenControlsVC animated:YES completion:nil];
}


- (void) pointerVelocityModeDividerSliderMoved:(UISlider* )sender {
    [self findDynamicLabelFromStack:self.pointerVelocityDividerStack].text = [NSString stringWithFormat:@"  | %d%% | %d%% |  ", (uint8_t)sender.value, 100-(uint8_t)sender.value];
}

- (void) touchPointerVelocityFactorSliderMoved:(UISlider* )sender {
    [self findDynamicLabelFromStack:self.pointerVelocityFactorStack].text = [NSString stringWithFormat:@"  %d%%  ", [self map_velocFactorDisplay_fromSliderValue:sender.value]]; // Update label display
}

- (void) gyroSensitivitySliderMoved:(UISlider* )sender {
    [self findDynamicLabelFromStack:self.gyroSensitivityStack].text = [NSString stringWithFormat:@"  %d%%  ", (uint16_t)sender.value]; // Update label display
}

// Build the "Map Gyro To" segmented control programmatically and persist to
// NSUserDefaults @"mapGyroTo". Persistence skips Core Data entirely (matches
// the snapScreenToTop / snapScreenRatioMode pattern in TemporarySettings.m).
// Order matches the MapGyroTo enum: Motion=0, RightStick=1, Mouse=2, Off=3.
- (void) installMapGyroToControl {
    self.mapGyroToLabel = [self rowLabelWithText:[LocalizationHelper localizedStringForKey:@"Map Gyro To"]];

    self.mapGyroToSelector = [[UISegmentedControl alloc] initWithItems:@[
        [LocalizationHelper localizedStringForKey:@"DS4"],
        [LocalizationHelper localizedStringForKey:@"Stick"],
        [LocalizationHelper localizedStringForKey:@"Mouse"],
        [LocalizationHelper localizedStringForKey:@"Off"],
    ]];
    NSInteger savedIndex = [[NSUserDefaults standardUserDefaults] integerForKey:@"mapGyroTo"];
    if (savedIndex < 0 || savedIndex > 3) savedIndex = 0;
    self.mapGyroToSelector.selectedSegmentIndex = savedIndex;
    [self.mapGyroToSelector addTarget:self action:@selector(mapGyroToChanged:) forControlEvents:UIControlEventValueChanged];

    // Four options don't fit a segmented control on narrow panels: the row
    // shows a pull-down; the hidden segmented control stays the model.
    self.mapGyroToStack = [[UIStackView alloc] initWithArrangedSubviews:@[self.mapGyroToLabel, self.mapGyroToSelector]];
    self.mapGyroToStack.axis = UILayoutConstraintAxisVertical;
    self.mapGyroToStack.spacing = 4;
    self.mapGyroToStack.alignment = UIStackViewAlignmentFill;
    self.mapGyroToStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self installPullDownForSegmentedControl:self.mapGyroToSelector];
}

// Palm rejection on the stream surface. NSUserDefaults @"palmRejection", default YES.
- (void) installPalmRejectionControl {
    UILabel *label = [self rowLabelWithText:[LocalizationHelper localizedStringForKey:@"Palm Rejection"]];
    self.palmRejectionSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    id saved = [[NSUserDefaults standardUserDefaults] objectForKey:@"palmRejection"];
    self.palmRejectionSwitch.on = saved ? [saved boolValue] : YES;
    [self.palmRejectionSwitch addTarget:self action:@selector(palmRejectionChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView *row = [self swapButtonRowWithLabel:label switch:self.palmRejectionSwitch];
    self.palmRejectionStack = [[UIStackView alloc] initWithArrangedSubviews:@[row]];
    self.palmRejectionStack.axis = UILayoutConstraintAxisVertical;
    self.palmRejectionStack.alignment = UIStackViewAlignmentFill;
    self.palmRejectionStack.distribution = UIStackViewDistributionFill;
}

- (void) palmRejectionChanged:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:@"palmRejection"];
    [self updatePencilStackVisibility];
}

// Dependent Pencil / palm rows: the palm radius only matters with palm
// rejection on; the hold delay with any hold mode; the hard-press threshold
// only in the modes where a hard press is the right button.
- (void)updatePencilStackVisibility {
    UIStackView *palmRadius = [self pencilSliderStackForKey:@"palmRadiusThreshold"];
    UIStackView *holdDelay = [self pencilSliderStackForKey:@"pencilHoldDelay"];
    UIStackView *hardPress = [self pencilSliderStackForKey:@"pencilHardPressThreshold"];
    NSInteger holdMode = self.pencilHoldModeSelector.selectedSegmentIndex;
    if (palmRadius) [self setHidden:!self.palmRejectionSwitch.isOn forStack:palmRadius];
    if (holdDelay) [self setHidden:holdMode == PencilHoldModeOff forStack:holdDelay];
    if (hardPress) [self setHidden:!(holdMode == PencilHoldModeLongPressHardPress || holdMode == PencilHoldModeHardPressOnly) forStack:hardPress];
}

// Squeeze scroll direction: content follows the tip (touch-like) or the tip
// drags the scrollbar. NSUserDefaults @"pencilScrollFollowsTip", default YES.
- (void) installPencilScrollFollowsTipControl {
    UILabel *label = [self rowLabelWithText:[LocalizationHelper localizedStringForKey:@"Pencil Scroll Follows Tip"]];
    self.pencilScrollFollowsTipSwitch = [[UISwitch alloc] initWithFrame:CGRectZero];
    id saved = [[NSUserDefaults standardUserDefaults] objectForKey:@"pencilScrollFollowsTip"];
    self.pencilScrollFollowsTipSwitch.on = saved ? [saved boolValue] : YES;
    [self.pencilScrollFollowsTipSwitch addTarget:self action:@selector(pencilScrollFollowsTipChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView *row = [self swapButtonRowWithLabel:label switch:self.pencilScrollFollowsTipSwitch];
    self.pencilScrollFollowsTipStack = [[UIStackView alloc] initWithArrangedSubviews:@[row]];
    self.pencilScrollFollowsTipStack.axis = UILayoutConstraintAxisVertical;
    self.pencilScrollFollowsTipStack.alignment = UIStackViewAlignmentFill;
    self.pencilScrollFollowsTipStack.distribution = UIStackViewDistributionFill;
}

- (void) pencilScrollFollowsTipChanged:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:@"pencilScrollFollowsTip"];
}

// Pencil tuning sliders (NSUserDefaults, persisted on every change). One
// table row per slider: defaults key, title key, unit suffix, min, max, default.
- (void) installPencilSliderControls {
    NSArray<NSArray *> *rows = @[
        @[@"palmRadiusThreshold",    @"Palm Radius Threshold",       @"pt", @(PalmRadiusThresholdMin),    @(PalmRadiusThresholdMax),    @(PalmRadiusThresholdDefault)],
        @[@"pencilHoldDelay",        @"Pencil Hold Delay",           @"ms", @(PencilHoldDelayMin),        @(PencilHoldDelayMax),        @(PencilHoldDelayDefault)],
        @[@"pencilHardPressThreshold", @"Pencil Hard Press Threshold", @"%", @(PencilHardPressThresholdMin), @(PencilHardPressThresholdMax), @(PencilHardPressThresholdDefault)],
        @[@"pencilScrollPointsPerNotch", @"Pencil Scroll Points Per Notch", @"pt", @(PencilScrollPointsPerNotchMin), @(PencilScrollPointsPerNotchMax), @(PencilScrollPointsPerNotchDefault)],
        @[@"pencilScrollZoneRadius", @"Pencil Scroll Zone Radius",   @"pt", @(PencilScrollZoneRadiusMin), @(PencilScrollZoneRadiusMax), @(PencilScrollZoneRadiusDefault)],
        @[@"pencilScrollMaxRate",    @"Pencil Scroll Max Speed",     @"/s", @(PencilScrollMaxRateMin),    @(PencilScrollMaxRateMax),    @(PencilScrollMaxRateDefault)],
    ];
    self.pencilSliderLabels = [NSMutableDictionary dictionary];
    self.pencilSliderTitles = [NSMutableDictionary dictionary];
    self.pencilSliderUnits = [NSMutableDictionary dictionary];
    NSMutableArray<UIStackView *> *stacks = [NSMutableArray array];
    for (NSArray *row in rows) {
        NSString *key = row[0];
        NSString *title = [LocalizationHelper localizedStringForKey:row[1]];
        UILabel *label = [self rowLabelWithText:title];
        UISlider *slider = [[UISlider alloc] init];
        slider.minimumValue = [row[3] floatValue];
        slider.maximumValue = [row[4] floatValue];
        id saved = [[NSUserDefaults standardUserDefaults] objectForKey:key];
        slider.value = saved ? [saved floatValue] : [row[5] floatValue];
        slider.accessibilityIdentifier = key;
        [slider addTarget:self action:@selector(pencilSliderChanged:) forControlEvents:UIControlEventValueChanged];
        self.pencilSliderLabels[key] = label;
        self.pencilSliderTitles[key] = title;
        self.pencilSliderUnits[key] = row[2];

        // Two-line row: title with the value on the right, slider below.
        UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[label, slider]];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 4;
        stack.alignment = UIStackViewAlignmentFill;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [self addDynamicLabelForStack:stack];
        [stacks addObject:stack];
        [self refreshPencilSliderLabel:slider];
    }
    self.pencilSliderStacks = stacks;
}

- (void) refreshPencilSliderLabel:(UISlider *)slider {
    NSString *key = slider.accessibilityIdentifier;
    UIStackView *stack = (UIStackView *)slider.superview;
    UILabel *valueLabel = [stack isKindOfClass:[UIStackView class]] ? [self findDynamicLabelFromStack:stack] : nil;
    NSString *value = [NSString stringWithFormat:@"%d%@", (int)lroundf(slider.value), self.pencilSliderUnits[key]];
    if (valueLabel) {
        valueLabel.text = value;
    } else {
        self.pencilSliderLabels[key].text = [NSString stringWithFormat:@"%@: %@", self.pencilSliderTitles[key], value];
    }
}

- (void) pencilSliderChanged:(UISlider *)sender {
    sender.value = lroundf(sender.value); // whole units
    [[NSUserDefaults standardUserDefaults] setFloat:sender.value forKey:sender.accessibilityIdentifier];
    [self refreshPencilSliderLabel:sender];
}

// Stationary pencil contact. NSUserDefaults @"pencilHoldMode", persisted
// immediately. Order matches PencilHoldMode: Off=0, LongPress=1, LongPress+HardPress=2, HardPressOnly=3.
- (void) installPencilHoldModeControl {
    UILabel *label = [self rowLabelWithText:[LocalizationHelper localizedStringForKey:@"Pencil Hold"]];

    self.pencilHoldModeSelector = [[UISegmentedControl alloc] initWithItems:@[
        [LocalizationHelper localizedStringForKey:@"Off"],
        [LocalizationHelper localizedStringForKey:@"Long Press"],
        [LocalizationHelper localizedStringForKey:@"Long + Hard"],
        [LocalizationHelper localizedStringForKey:@"Hard Only"],
    ]];
    id saved = [[NSUserDefaults standardUserDefaults] objectForKey:@"pencilHoldMode"];
    NSInteger savedIndex = saved ? [saved integerValue] : PencilHoldModeLongPressHardPress;
    if (savedIndex < 0 || savedIndex > 3) savedIndex = PencilHoldModeLongPressHardPress;
    self.pencilHoldModeSelector.selectedSegmentIndex = savedIndex;
    [self.pencilHoldModeSelector addTarget:self action:@selector(pencilHoldModeChanged:) forControlEvents:UIControlEventValueChanged];

    self.pencilHoldModeStack = [[UIStackView alloc] initWithArrangedSubviews:@[label, self.pencilHoldModeSelector]];
    self.pencilHoldModeStack.axis = UILayoutConstraintAxisVertical;
    self.pencilHoldModeStack.spacing = 4;
    self.pencilHoldModeStack.alignment = UIStackViewAlignmentFill;
    self.pencilHoldModeStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self installPullDownForSegmentedControl:self.pencilHoldModeSelector];
}

- (void) pencilHoldModeChanged:(UISegmentedControl* )sender {
    [[NSUserDefaults standardUserDefaults] setInteger:sender.selectedSegmentIndex forKey:@"pencilHoldMode"];
    [self updatePencilStackVisibility];
}

- (void) mapGyroToChanged:(UISegmentedControl* )sender {
    // Persisted to defaults + saved to current settings, then ping any active
    // ControllerSupport so it picks up the change live (no reconnect needed).
    [[NSUserDefaults standardUserDefaults] setInteger:sender.selectedSegmentIndex forKey:@"mapGyroTo"];
    [self saveAndPostGyroChange];
    [self updateGyroStackVisibility];
}

// mapGyroTo / gyroInvertPitch / gyroInvertYaw all live in NSUserDefaults and
// are persisted immediately by their action handlers (setInteger / setBool).
// Posting the notification triggers ControllerSupport to re-read TemporarySettings
// (which itself re-reads NSUserDefaults), so the live stream picks up the
// change without reconnect. gyroSensitivity is in Core Data — its hot reload
// would require a more expensive [dm saveData] each tick, so it remains
// reconnect-only for now (next stream restart picks up the value).
- (void) saveAndPostGyroChange {
    [[NSNotificationCenter defaultCenter] postNotificationName:VoidGyroSettingsDidChangeNotification object:nil];
}

// Single source of truth for which gyro-related stacks are visible. Called
// from emulatedControllerTypeChanged AND mapGyroToChanged so both paths
// converge on consistent state.
- (void)updateGyroStackVisibility {
    // The mapping code paths (Stick/Mouse) require iOS 14+ APIs (CMMotionManager
    // updates wired through ControllerSupport's @available(14) gate). Hide the
    // selector + invert switches entirely on older iOS so users don't toggle
    // a silently-noop control.
    BOOL mappingSupported = NO;
    if (@available(iOS 14.0, *)) { mappingSupported = YES; }
    if (!mappingSupported) {
        [self setHidden:YES forStack:_mapGyroToStack];
        [self setHidden:YES forStack:_gyroInvertPitchStack];
        [self setHidden:YES forStack:_gyroInvertYawStack];
        // Fall back to legacy behavior for the DS4-only stacks.
        BOOL legacyXbox = self.emulatedControllerTypeSelector.selectedSegmentIndex == 0;
        [self setHidden:legacyXbox forStack:_gyroModeStack];
        [self setHidden:legacyXbox forStack:_gyroSensitivityStack];
        [self refreshSettingsLayout];
        return;
    }

    NSInteger ctrlIndex = self.emulatedControllerTypeSelector.selectedSegmentIndex;
    NSInteger mapTo = self.mapGyroToSelector.selectedSegmentIndex;
    BOOL isXboxCtrl = (ctrlIndex == 0);
    BOOL stickOrMouseMapping = (mapTo == 1 || mapTo == 2); // RightStick or Mouse
    BOOL gyroFullyOff = (mapTo == 3) && isXboxCtrl;        // Off + non-DS4 = no gyro at all

    // gyroModeStack: only relevant for DS4 motion path.
    [self setHidden:isXboxCtrl forStack:_gyroModeStack];
    // gyroSensitivityStack: relevant whenever ANY gyro path is active.
    [self setHidden:gyroFullyOff forStack:_gyroSensitivityStack];
    // Invert switches: only useful when we're synthesizing stick / mouse.
    [self setHidden:!stickOrMouseMapping forStack:_gyroInvertPitchStack];
    [self setHidden:!stickOrMouseMapping forStack:_gyroInvertYawStack];

    [self refreshSettingsLayout];
}

// Helper: build one horizontal label+switch row, return the stack and the
// switch. Caller wires the switch's action to its own handler so each
// invert axis stays self-contained.
- (UIStackView*) makeGyroInvertRowWithLabelText:(NSString*)labelText switchOutRef:(UISwitch* __strong*)switchOut {
    UISwitch* sw = [[UISwitch alloc] init];
    *switchOut = sw;
    return [self swapButtonRowWithLabel:[self rowLabelWithText:labelText] switch:sw];
}

- (void) installGyroInvertControls {
    self.gyroInvertPitchStack = [self makeGyroInvertRowWithLabelText:[LocalizationHelper localizedStringForKey:@"Vertical Flip (Gyro)"]
                                                         switchOutRef:&_gyroInvertPitchSwitch];
    self.gyroInvertPitchSwitch.on = [[NSUserDefaults standardUserDefaults] boolForKey:@"gyroInvertPitch"];
    [self.gyroInvertPitchSwitch addTarget:self action:@selector(gyroInvertPitchChanged:) forControlEvents:UIControlEventValueChanged];

    self.gyroInvertYawStack = [self makeGyroInvertRowWithLabelText:[LocalizationHelper localizedStringForKey:@"Horizontal Flip (Gyro)"]
                                                       switchOutRef:&_gyroInvertYawSwitch];
    self.gyroInvertYawSwitch.on = [[NSUserDefaults standardUserDefaults] boolForKey:@"gyroInvertYaw"];
    [self.gyroInvertYawSwitch addTarget:self action:@selector(gyroInvertYawChanged:) forControlEvents:UIControlEventValueChanged];
}

- (void) gyroInvertPitchChanged:(UISwitch* )sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:@"gyroInvertPitch"];
    [self saveAndPostGyroChange];
}

- (void) gyroInvertYawChanged:(UISwitch* )sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:@"gyroInvertYaw"];
    [self saveAndPostGyroChange];
}

- (void) backgroundSessionTimerSliderMoved:(UISlider* )sender {
    NSString* labelString;
    labelString = [LocalizationHelper localizedStringForKey:@"  keep %d min  ", (uint16_t)sender.value];
    if(sender.value == 0) labelString = [LocalizationHelper localizedStringForKey:@"  disconnect  "];
    if(sender.value == sender.maximumValue) labelString = [LocalizationHelper localizedStringForKey:@"  keep alive  "];
    [self findDynamicLabelFromStack:self.backgroundSessionTimerStack].text = labelString; // Update label display
}


// veloc factor upto 700%
- (uint16_t) map_velocFactorDisplay_fromSliderValue:(CGFloat)sliderValue{
    uint16_t velocFactorDisplay = 0;
    if(sliderValue > 200) velocFactorDisplay = 200 + ((uint16_t)sliderValue % 200) * 5;
    else velocFactorDisplay = (uint16_t) sliderValue;
    return velocFactorDisplay;
}

// veloc factor upto 700%

- (CGFloat) map_SliderValue_fromVelocFactor:(CGFloat)velocFactor{
    CGFloat sliderValue = 0.0f;
    if(velocFactor < 2.0f) sliderValue = velocFactor * 100;
    else sliderValue = (velocFactor - 2.0) * 100 / 5 + 200;
    return sliderValue;
}

- (void) mousePointerVelocityFactorSliderMoved:(UISlider* )sender {
    [self findDynamicLabelFromStack:_mousePointerVelocityStack].text = [NSString stringWithFormat:@"  %d%%  ",[self map_velocFactorDisplay_fromSliderValue:sender.value]];
}

- (void) widget:(UIView*)widget setEnabled:(bool)enabled{
    if([widget isKindOfClass:[UISlider class]]){
        UISlider* widgetPtr = (UISlider* )widget;
        [widgetPtr setEnabled:enabled];
        if(enabled){
            widgetPtr.alpha = 1.0;
            [widgetPtr setValue:widgetPtr.value + 0.0001]; // this is for low iOS version (like iOS14), only setting this minor value change is able to make widget visibility clear
        }
        else widgetPtr.alpha = 0.5; // this is for updating widget visibility on low iOS version like mini5 ios14
    }

    if([widget isKindOfClass:[UISwitch class]]){
        widget.userInteractionEnabled = enabled;
        widget.alpha = enabled ? 1 : 0.5;
    }
}

/*
- (void) asyncNativeTouchPriorityChanged {
    bool isNativeTouch = [self.touchModeSelector selectedSegmentIndex] == NativeTouchOnly || [self.touchModeSelector selectedSegmentIndex] == NativeTouch;
    bool asyncNativeTouchEnabled = [self.asyncNativeTouchPrioritySelector selectedSegmentIndex] != AsyncNativeTouchOff;
    [self widget:self.touchMoveEventIntervalSlider setEnabled:isNativeTouch && asyncNativeTouchEnabled];
}
*/

- (void)touchModeChanged:(UISegmentedControl* )sender {
    // Disable On-Screen Controls & Widgets in non-relative touch mode
    // bool customOscEnabled = [self isOswEnabled] && [self.onScreenWidgetSelector selectedSegmentIndex] == OnScreenControlsLevelCustom;
    bool isNativeTouch = sender.selectedSegmentIndex == NativeTouch;
    //bool asyncNativeTouchEnabled = [self.asyncNativeTouchPrioritySelector selectedSegmentIndex] != AsyncNativeTouchOff;
    self.enableOswSwitchStack.hidden = !isNativeTouch;
    [self setHidden:!isNativeTouch forStack:self.pointerVelocityDividerStack];

    // [self.asyncNativeTouchPrioritySelector setEnabled:![self showOswSelector]]; // this selector stay aligned with oscSelector
    [self touchMoveEventIntervalSliderMoved:self.touchMoveEventIntervalSlider];
    [self setHidden:!isNativeTouch forStack:self.pointerVelocityDividerStack];
    [self setHidden:!isNativeTouch forStack:self.pointerVelocityFactorStack];

    [self setHidden:!(sender.selectedSegmentIndex == RelativeTouch) forStack:self.mousePointerVelocityStack];
    [self setHidden:![self isNotNativeTouchOnly] forStack:self.onScreenWidgetStack];
    // Swap A/B and X/Y apply to physical controllers only: shown in every touch mode.

    [self refreshSettingsLayout];
}

- (void)emulatedControllerTypeChanged:(UISegmentedControl* )sender{
    [self updateGyroStackVisibility];
}

- (void)setHidden:(BOOL)hidden forStack:(UIStackView* )stack{
    if (!stack) return;
    if(hidden){
        stack.hidden = YES;
        [hiddenStacks addObject:stack];
    }
    else{
        stack.hidden = NO;
        [hiddenStacks removeObject:stack];
    }
    // Separators and empty groups follow the rows that are left showing.
    [self scheduleSettingsLayoutRefresh];
}

- (void)enableOswForNativeTouchSwitchFlipped:(UISwitch *)sender{
    //self.onScreenWidgetStack.hidden = !sender.isOn;
    [self setHidden:!sender.isOn forStack:_onScreenWidgetStack];
    //[self setHidden:!sender.isOn forStack:_swapAbaxyStack];
    //self.swapAbaxyStack.hidden = !sender.isOn;
    [self refreshSettingsLayout];
}


- (void) updateBitrate {
    NSInteger fps = [self getChosenFrameRate];
    NSInteger width = [self getChosenStreamWidth];
    NSInteger height = [self getChosenStreamHeight];
    NSInteger defaultBitrate;
    
    // This logic is shamelessly stolen from Moonlight Qt:
    // https://github.com/moonlight-stream/moonlight-qt/blob/master/app/settings/streamingpreferences.cpp
    
    // Don't scale bitrate linearly beyond 60 FPS. It's definitely not a linear
    // bitrate increase for frame rate once we get to values that high.
    float frameRateFactor = (fps <= 60 ? fps : (sqrtf(fps / 60.f) * 60.f)) / 30.f;

    // TODO: Collect some empirical data to see if these defaults make sense.
    // We're just using the values that the Shield used, as we have for years.
    struct {
        NSInteger pixels;
        int factor;
    } resTable[] = {
        { 640 * 360, 1 },
        { 854 * 480, 2 },
        { 1280 * 720, 5 },
        { 1920 * 1080, 10 },
        { 2560 * 1440, 20 },
        { 3840 * 2160, 40 },
        { -1, -1 }
    };

    // Calculate the resolution factor by linear interpolation of the resolution table
    float resolutionFactor;
    NSInteger pixels = width * height;
    for (int i = 0;; i++) {
        if (pixels == resTable[i].pixels) {
            // We can bail immediately for exact matches
            resolutionFactor = resTable[i].factor;
            break;
        }
        else if (pixels < resTable[i].pixels) {
            if (i == 0) {
                // Never go below the lowest resolution entry
                resolutionFactor = resTable[i].factor;
            }
            else {
                // Interpolate between the entry greater than the chosen resolution (i) and the entry less than the chosen resolution (i-1)
                resolutionFactor = ((float)(pixels - resTable[i-1].pixels) / (resTable[i].pixels - resTable[i-1].pixels)) * (resTable[i].factor - resTable[i-1].factor) + resTable[i-1].factor;
            }
            break;
        }
        else if (resTable[i].pixels == -1) {
            // Never go above the highest resolution entry
            resolutionFactor = resTable[i-1].factor;
            break;
        }
    }

    // 4:4:4 carries twice the raw samples of 4:2:0; Moonlight Qt doubles the
    // default for it, and without that the stream is visibly starved.
    if (self.yuv444Switch.isOn) {
        resolutionFactor *= 2;
    }

    defaultBitrate = round(resolutionFactor * frameRateFactor) * 1000;
    _bitrate = MIN(defaultBitrate, 100000);
    [self.bitrateSlider setValue:[self getSliderValueForBitrate:_bitrate] animated:YES];
    
    [self updateBitrateText];
}

- (void) newResolutionChosen {
    [self updateBitrate];
    [self updateResolutionDisplayLabel];
    _lastSelectedResolutionIndex = [self.resolutionSelector selectedSegmentIndex];
    [self updateResolutionTable];
}

- (void)customResolutionSwitched:(UISwitch* )sender{
    if(sender.isOn) [self promptCustomResolutionDialog];
    else [self newResolutionChosen];
    [self.resolutionSelector setEnabled:!sender.isOn];
}

- (void) promptCustomResolutionDialog {
    UIAlertController *alertController = [UIAlertController alertControllerWithTitle:[LocalizationHelper localizedStringForKey: @"Enter Custom Resolution"] message:nil preferredStyle:UIAlertControllerStyleAlert];

    [alertController addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = [LocalizationHelper localizedStringForKey:@"Video Width"];
        textField.clearButtonMode = UITextFieldViewModeAlways;
        textField.borderStyle = UITextBorderStyleRoundedRect;
        textField.keyboardType = UIKeyboardTypeNumberPad;
        
        if (resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].width == 0) {
            textField.text = @"";
        }
        else {
            textField.text = [NSString stringWithFormat:@"%d", (int) resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].width];
        }
    }];

    [alertController addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = [LocalizationHelper localizedStringForKey:@"Video Height"];
        textField.clearButtonMode = UITextFieldViewModeAlways;
        textField.borderStyle = UITextBorderStyleRoundedRect;
        textField.keyboardType = UIKeyboardTypeNumberPad;
        
        if (resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].height == 0) {
            textField.text = @"";
        }
        else {
            textField.text = [NSString stringWithFormat:@"%d", (int) resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].height];
        }
    }];

    [alertController addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Ok"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSArray * textfields = alertController.textFields;
        UITextField *widthField = textfields[0];
        UITextField *heightField = textfields[1];
        
        long width = [widthField.text integerValue];
        long height = [heightField.text integerValue];
        if (width <= 0 || height <= 0) {
            // Restore the previous selection
            [self.resolutionSelector setSelectedSegmentIndex:self->_lastSelectedResolutionIndex];
            return;
        }
        
        // H.264 maximum
        int maxResolutionDimension = 4096;
        if (@available(iOS 11.0, tvOS 11.0, *)) {
            if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
                // HEVC maximum
                maxResolutionDimension = 8192;
            }
        }
        
        // Cap to maximum valid dimensions
        width = MIN(width, maxResolutionDimension);
        height = MIN(height, maxResolutionDimension);
        
        // Cap to minimum valid dimensions
        width = MAX(width, 256);
        height = MAX(height, 256);

        resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX] = CGSizeMake(width, height);
        [self updateBitrate];
        [self updateResolutionDisplayLabel];
        
        UIAlertController *alertController = [UIAlertController alertControllerWithTitle:[LocalizationHelper localizedStringForKey:@"Custom Resolution Selected"] message: [LocalizationHelper localizedStringForKey:@"Custom resolutions are not officially supported by GeForce Experience, so it will not set your host display resolution. You will need to set it manually while in game.\n\nResolutions that are not supported by your client or host PC may cause streaming errors."] preferredStyle:UIAlertControllerStyleAlert];
        [alertController addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Ok"] style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alertController animated:YES completion:nil];
    }]];

    [alertController addAction:[UIAlertAction actionWithTitle:[LocalizationHelper localizedStringForKey:@"Cancel"] style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        // Restore the previous selection
        [self.customResolutionSwitch setOn:false];
        [self.resolutionSelector setEnabled:true];
    }]];

    [self presentViewController:alertController animated:YES completion:nil];
}

- (void)resolutionDisplayViewTapped:(UITapGestureRecognizer *)sender {
}

- (void) updateResolutionDisplayLabel {
    NSInteger width = [self getChosenStreamWidth];
    NSInteger height = [self getChosenStreamHeight];
    
    [self findDynamicLabelFromStack:_resolutionStack].text = [NSString stringWithFormat:@"%ld × %ld", (long)width, (long)height];
}

- (void) touchMoveEventIntervalSliderMoved:(UISlider* )sender{
    [self findDynamicLabelFromStack:self.touchMoveEventIntervalStack].text = sender.enabled ?
    [NSString stringWithFormat:@"  %d μs  ", (uint16_t)self.touchMoveEventIntervalSlider.value] : @"";
}


- (void) slideToMenuDistanceSliderMoved:(UISlider* )sender{
    UILabel* displayLabel = [self findDynamicLabelFromStack:_slideToSettingsDistanceStack];
    // displayLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    NSString* labelText = [LocalizationHelper localizedStringForKey:@"%d%% screen width", (uint8_t)(sender.value * 100)];
    displayLabel.text = [NSString stringWithFormat:@"  %@  ", labelText];
}

- (void) bitrateSliderMoved {
    assert(self.bitrateSlider.value < (sizeof(bitrateTable) / sizeof(*bitrateTable)));
    _bitrate = bitrateTable[(int)self.bitrateSlider.value];
    [self updateBitrateText];
}

- (bool)hdrSupported{
    return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) && (AVPlayer.availableHDRModes & AVPlayerHDRModeHDR10);
}

- (void) updateBitrateText {
    // Display bitrate in Mbps
    UILabel* label = [self findDynamicLabelFromStack:self.bitrateStack];
    [label setText:[LocalizationHelper localizedStringForKey:@"  %.1f Mbps  ", _bitrate / 1000.]];
}

- (NSInteger) getChosenFrameRate {
    switch ([self.framerateSelector selectedSegmentIndex]) {
        case 0:
            return 30;
        case 1:
            return 60;
        case 2:
            return 120;
        default:
            abort();
    }
}

- (uint32_t) getChosenCodecPreference {
    // Auto is always the last segment
    if (self.codecSelector.selectedSegmentIndex == self.codecSelector.numberOfSegments - 1) {
        return CODEC_PREF_AUTO;
    }
    else {
        switch (self.codecSelector.selectedSegmentIndex) {
            case 0:
                return CODEC_PREF_H264;
                
            case 1:
                return CODEC_PREF_HEVC;
                
            case 2:
                return CODEC_PREF_AV1;
                
            default:
                abort();
        }
    }
}

- (NSInteger) getChosenStreamHeight {
    // because the 4k resolution can be removed
    if (self.customResolutionSwitch.isOn) {
        return resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].height;
    }

    return resolutionTable[[self.resolutionSelector selectedSegmentIndex]].height;
}

- (NSInteger) getChosenStreamWidth {
    // because the 4k resolution can be removed
    if (self.customResolutionSwitch.isOn) {
        return resolutionTable[RESOLUTION_TABLE_CUSTOM_INDEX].width;
    }

    return resolutionTable[[self.resolutionSelector selectedSegmentIndex]].width;
}

- (UIStackView *)findFlatStackViewFrom:(UIView *)view {
    while (view != nil) {
        if ([view isKindOfClass:[UIStackView class]]) {
            UIStackView *stack = (UIStackView *)view;
            BOOL hasNestedStack = NO;
            for (UIView *sub in stack.arrangedSubviews) {
                if ([sub isKindOfClass:[UIStackView class]]) {
                    hasNestedStack = YES;
                    break;
                }
            }
            if (!hasNestedStack) {
                return stack;
            }
        }
        view = view.superview;
    }
    return nil;
}


// Row titles take the primary text token. Controls (segmented controls,
// buttons, switches, ...) draw their own labels and are never walked into;
// labels with an identifier (value labels, section titles) keep their color.
- (void)updateThemeForLabels:(UIView *)view {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:[UIControl class]]) continue;
        if ([subview isKindOfClass:[UILabel class]]) {
            UILabel *label = (UILabel *)subview;
            if (label.accessibilityIdentifier == nil) label.textColor = [ThemeManager sidebarTextPrimary];
            continue;
        }
        [self updateThemeForLabels:subview];
    }
}

- (void)styleSegmentedControl:(UISegmentedControl *)selector {
    selector.backgroundColor = [ThemeManager sidebarControlFill];
    selector.selectedSegmentTintColor = [ThemeManager sidebarAccent];
    [selector setTitleTextAttributes:@{NSForegroundColorAttributeName: [ThemeManager sidebarTextPrimary]} forState:UIControlStateNormal];
    [selector setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor]} forState:UIControlStateSelected];
    [selector setTitleTextAttributes:@{NSForegroundColorAttributeName: [ThemeManager sidebarTextSecondary]} forState:UIControlStateDisabled];
}

- (void)updateThemeForSelectors:(UIView *)view {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:[UISegmentedControl class]]) {
            [self styleSegmentedControl:(UISegmentedControl *)subview];
            continue;
        }
        if ([subview isKindOfClass:[UISwitch class]]) {
            UISwitch *switchControl = (UISwitch *)subview;
            switchControl.onTintColor = [ThemeManager sidebarAccent];
            switchControl.backgroundColor = [ThemeManager sidebarControlFill]; // off-state track
            switchControl.layer.cornerRadius = switchControl.intrinsicContentSize.height / 2;
            // Also covers switch rows nested inside a row (custom resolution),
            // which styleRow never sees.
            UIStackView *parent = (UIStackView *)switchControl.superview;
            if ([parent isKindOfClass:[UIStackView class]] && parent.axis == UILayoutConstraintAxisHorizontal) {
                [MenuSectionView pinSwitchToTrailingEdgeInRow:parent];
            }
            continue;
        }
        if ([subview isKindOfClass:[UIControl class]]) continue;
        [self updateThemeForSelectors:subview];
    }
}

- (void)updateThemeForSliders:(UIView *)view {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:[UISlider class]]) {
            UISlider *slider = (UISlider *)subview;
            slider.minimumTrackTintColor = [ThemeManager sidebarAccent];
            slider.maximumTrackTintColor = [ThemeManager sidebarControlFill];
            slider.thumbTintColor = [UIColor whiteColor];
            continue;
        }
        if ([subview isKindOfClass:[UIControl class]]) continue;
        [self updateThemeForSliders:subview];
    }
}

// Styles every row the sidebar owns, including rows not currently on screen
// (favorites mode shows only some of them).
- (void)updateTheme{
    self.view.backgroundColor = [ThemeManager sidebarBackground];
    self.scrollView.backgroundColor = [ThemeManager sidebarBackground];
    NSMutableArray<UIView *> *roots = [NSMutableArray arrayWithObject:self.view];
    for (UIView *stack in _settingStackDict.allValues) {
        if (![stack isDescendantOfView:self.view]) [roots addObject:stack];
    }
    for (UIView *root in roots) {
        [self updateThemeForLabels:root];
        [self updateThemeForSelectors:root];
        [self updateThemeForSliders:root];
    }
    UILabel *frameQueueCaption = self.frameQueueSizeStack.arrangedSubviews.count > 2 ? (UILabel *)self.frameQueueSizeStack.arrangedSubviews[2] : nil;
    if ([frameQueueCaption isKindOfClass:[UILabel class]]) {
        frameQueueCaption.textColor = [ThemeManager sidebarTextSecondary];
        frameQueueCaption.accessibilityIdentifier = @"captionLabel";
    }
}

- (void) frameQueueSizeSliderMoved:(UISlider* )sender {
    assert(self.frameQueueSizeSlider.value >= 0 && self.frameQueueSizeSlider.value <= 5);
    [self findDynamicLabelFromStack:_frameQueueSizeStack].text = [NSString stringWithFormat:@"  %d  ", (int)self.frameQueueSizeSlider.value];
}

- (void) enableGraphsChanged:(UISwitch* )sender {
    [self.graphOpacityStepper setEnabled:sender.isOn];
    [self findDynamicLabelFromStack:self.graphOpacityStack].hidden = !sender.isOn;
}

- (void) graphOpacityStepperTapped:(UIStepper* )sender {
    assert(self.graphOpacityStepper.value >= 0 && sender.value <= 100);
    [self findDynamicLabelFromStack:_graphOpacityStack].text = [LocalizationHelper localizedStringForKey:@"  %d%% opacity  ",(int)sender.value];
}

- (IBAction)snapScreenToTopChanged:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:@"snapScreenToTop"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    if (self.screenRatioStack) {
        [self.screenRatioStack setHidden:!sender.isOn];
    }
    if (self->videoSection) {
        [self refreshSettingsLayout];
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:@"ScreenChanged" object:self];
    [[self.mainFrameViewController streamFrameViewControllerInStream] snapToTopSettingChanged];
}

// Scoped segment order: Auto, 16:9, Full. Unscoped: 16:9, Full (the
// persisted snapScreenRatioMode index).
static StreamRatioChoice VLScopedRatioChoiceForIndex(NSInteger index) {
    switch (index) {
        case 1: return StreamRatioChoiceSixteenNine;
        case 2: return StreamRatioChoiceFull;
        default: return StreamRatioChoiceAuto;
    }
}

static NSInteger VLScopedRatioIndexForChoice(StreamRatioChoice choice) {
    switch (choice) {
        case StreamRatioChoiceSixteenNine: return 1;
        case StreamRatioChoiceFull: return 2;
        default: return 0;
    }
}

- (void)refreshScreenRatioSelector {
    UISegmentedControl *selector = self.screenRatioSelector;
    if (!selector) return;
    StreamFrameViewController *stream = [self.mainFrameViewController streamFrameViewControllerInStream];
    _screenRatioScoped = stream && [stream ratioChoiceOffersAuto];

    NSString *full = [LocalizationHelper localizedStringForKey:@"Full Screen"];
    NSArray<NSString *> *titles = _screenRatioScoped
        ? @[[LocalizationHelper localizedStringForKey:@"Auto"], @"16:9", full]
        : @[@"16:9", full];
    if (selector.numberOfSegments != titles.count) {
        [selector removeAllSegments];
        for (NSUInteger i = 0; i < titles.count; i++) {
            [selector insertSegmentWithTitle:titles[i] atIndex:i animated:NO];
        }
    } else {
        for (NSUInteger i = 0; i < titles.count; i++) {
            [selector setTitle:titles[i] forSegmentAtIndex:i];
        }
    }
    selector.selectedSegmentIndex = _screenRatioScoped
        ? VLScopedRatioIndexForChoice([stream ratioChoice])
        : [[NSUserDefaults standardUserDefaults] integerForKey:@"snapScreenRatioMode"];

    // The row title names the game the choice is remembered for.
    UILabel *label = nil;
    for (UIView *view in self.screenRatioStack.arrangedSubviews) {
        if ([view isKindOfClass:[UILabel class]]) { label = (UILabel *)view; break; }
    }
    if (!label) return;
    if (!_screenRatioBaseTitle) _screenRatioBaseTitle = label.text ?: @"";
    NSString *game = _screenRatioScoped ? [stream ratioChoiceGame] : nil;
    if ([game.pathExtension.lowercaseString isEqualToString:@"exe"]) game = game.stringByDeletingPathExtension;
    label.text = game.length > 0 ? [NSString stringWithFormat:@"%@ · %@", _screenRatioBaseTitle, game] : _screenRatioBaseTitle;
}

- (IBAction)screenRatioChanged:(UISegmentedControl *)sender {
    StreamFrameViewController *stream = [self.mainFrameViewController streamFrameViewControllerInStream];
    if (_screenRatioScoped && stream) {
        [stream setRatioChoice:VLScopedRatioChoiceForIndex(sender.selectedSegmentIndex)];
        return;
    }
    [[NSUserDefaults standardUserDefaults] setInteger:sender.selectedSegmentIndex forKey:@"snapScreenRatioMode"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"ScreenChanged" object:self];
    [stream setRatioChoice:(sender.selectedSegmentIndex == 1) ? StreamRatioChoiceFull : StreamRatioChoiceSixteenNine];
}

- (void) saveSettings {

    if(self.mainFrameViewController.settingsExpandedInStreamView){
        [self.mainFrameViewController requestForBitrate:(uint32_t)_bitrate];
    }

    DataManager* dataMan = [[DataManager alloc] init];
    Settings* currentSettings = [dataMan retrieveSettings];
    
    NSInteger height = self.mainFrameViewController.settingsExpandedInStreamView ? currentSettings.height.intValue : [self getChosenStreamHeight];
    NSInteger width = self.mainFrameViewController.settingsExpandedInStreamView ? currentSettings.width.intValue : [self getChosenStreamWidth];
    
    NSInteger framerate = [self getChosenFrameRate];

    NSInteger audioConfig = [@[@2, @6, @8][[self.audioConfigSelector selectedSegmentIndex]] integerValue];
    NSInteger renderingBackend = [self.renderingBackendSelector selectedSegmentIndex];
    NSInteger framePacingMode = [self.framePacingModeSelector selectedSegmentIndex];
    NSInteger onscreenControls = [self.onScreenWidgetSelector selectedSegmentIndex];
    // Legacy gesture fields: the gesture table (StreamGestureBindings, NSUserDefaults)
    // replaced them; keep whatever is stored so the V1 migration input stays intact.
    NSInteger keyboardToggleFingers = currentSettings.keyboardToggleFingers.integerValue;
    NSInteger oscLayoutToolFingers = currentSettings.oscLayoutToolFingers.integerValue;

    CGFloat slideToSettingsDistance = self.slideToMenuDistanceSlider.value;
    uint32_t slideToSettingsScreenEdge = (uint32_t)currentSettings.slideToSettingsScreenEdge.integerValue;
    CGFloat pointerVelocityModeDivider = (CGFloat)(uint8_t)self.pointerVelocityModeDividerSlider.value/100;
    CGFloat touchPointerVelocityFactor = (CGFloat)(uint16_t)[self map_velocFactorDisplay_fromSliderValue:self.touchPointerVelocityFactorSlider.value]/100;
    CGFloat mousePointerVelocityFactor = (CGFloat)(uint16_t)[self map_velocFactorDisplay_fromSliderValue:self.mousePointerVelocityFactorSlider.value]/100;
    CGFloat gyroSensitivity = (CGFloat)(uint16_t)self.gyroSensitivitySlider.value/100;

    uint16_t touchMoveEventInterval = (uint16_t)self.touchMoveEventIntervalSlider.value;

    BOOL reverseMouseWheelDirection = [self.reverseMouseWheelDirectionSelector selectedSegmentIndex] == 1;
    NSInteger asyncNativeTouchPriority = 1;
    //BOOL liftStreamViewForKeyboard = [self.liftStreamViewForKeyboardSelector selectedSegmentIndex] == 1;
    BOOL liftStreamViewForKeyboard = YES; // enable and hide this option
    BOOL showKeyboardToolbar = self.softKeyboardToolbarSwitch.isOn;
    BOOL optimizeGames = self.optimizeGamesSwitch.isOn;
    BOOL multiController = self.multiControllerSwitch.isOn;
    BOOL swapABButtons = self.swapAbSwitch.isOn;
    BOOL swapXYButtons = self.swapXySwitch.isOn;
    BOOL sendDummyEvent = self.sendDummyEventSwitch.isOn;
    NSInteger gyroMode = self.gyroModeSelector.selectedSegmentIndex;
    NSInteger emulatedControllerType = [self segmentIndexToControllerType:self.emulatedControllerTypeSelector.selectedSegmentIndex]; //self.emulatedControllerTypeSelector.selectedSegmentIndex;
    BOOL audioOnPC = self.audioOnPcSwitch.isOn;
    uint32_t preferredCodec = [self getChosenCodecPreference];
    BOOL enableYUV444 = self.yuv444Switch.isOn;
    BOOL enablePIP = self.pipSwitch.isOn;
    BOOL btMouseSupport = self.citrixX1MouseSwitch.isOn;
    NSInteger touchMode = [self isNotNativeTouchOnly] ? self.touchModeSelector.selectedSegmentIndex : NativeTouchOnly;
    NSInteger statsOverlayLevel = [self.statsOverlaySelector selectedSegmentIndex];
    BOOL statsOverlayEnabled = statsOverlayLevel != 0;
    BOOL enableHdr = self.hdrSwitch.isOn;
    BOOL unlockDisplayOrientation = [self.unlockDisplayOrientationSelector selectedSegmentIndex] == 1;
    BOOL enableGraphs = self.enableGraphsSwitch.isOn;
    int graphOpacity = (int)self.graphOpacityStepper.value;
    int frameQueueSize = (int)self.frameQueueSizeSlider.value;
    NSInteger resolutionSelected = [self.resolutionSelector selectedSegmentIndex];
    if (self.customResolutionSwitch.isOn) {
        resolutionSelected = RESOLUTION_TABLE_CUSTOM_INDEX;
    }
    NSInteger externalDisplayMode = [self.externalDisplayModeSelector selectedSegmentIndex];
    NSInteger localMousePointerMode = [self.localMousePointerModeSelector selectedSegmentIndex];
    NSInteger backgroundSessionTimer = self.backgroundSessionTimerSlider.value == self.backgroundSessionTimerSlider.maximumValue ? (uint32_t) INT16_MAX : (uint32_t)self.backgroundSessionTimerSlider.value;

    // Persist snap-to-top immediately into NSUserDefaults
    if (self.snapScreenToTopSwitch) {
        [[NSUserDefaults standardUserDefaults] setBool:self.snapScreenToTopSwitch.isOn forKey:@"snapScreenToTop"];
    }
    if (self.screenRatioSelector && !_screenRatioScoped) {   // scoped: the stream owns that choice
        [[NSUserDefaults standardUserDefaults] setInteger:self.screenRatioSelector.selectedSegmentIndex forKey:@"snapScreenRatioMode"];
    }
    [[NSUserDefaults standardUserDefaults] synchronize];
    
    [dataMan saveSettingsWithBitrate:_bitrate
                           framerate:framerate
                              height:height
                               width:width
                         audioConfig:audioConfig
                    onscreenControls:onscreenControls
                            gyroMode:gyroMode
              emulatedControllerType:emulatedControllerType
               keyboardToggleFingers:keyboardToggleFingers
                oscLayoutToolFingers:oscLayoutToolFingers
           slideToSettingsScreenEdge:slideToSettingsScreenEdge
             slideToSettingsDistance:slideToSettingsDistance
          pointerVelocityModeDivider:pointerVelocityModeDivider
          touchPointerVelocityFactor:touchPointerVelocityFactor
          mousePointerVelocityFactor:mousePointerVelocityFactor
                     gyroSensitivity:gyroSensitivity
              touchMoveEventInterval:touchMoveEventInterval
          reverseMouseWheelDirection:reverseMouseWheelDirection
            asyncNativeTouchPriority:asyncNativeTouchPriority
           liftStreamViewForKeyboard:liftStreamViewForKeyboard
                 showKeyboardToolbar:showKeyboardToolbar
                       optimizeGames:optimizeGames
                     multiController:multiController
                        swapABButtons:swapABButtons
                        swapXYButtons:swapXYButtons
                       sendDummyEvent:sendDummyEvent
                           audioOnPC:audioOnPC
                      preferredCodec:preferredCodec
                        enableYUV444:enableYUV444
                           enablePIP:enablePIP
                           enableHdr:enableHdr
                      btMouseSupport:btMouseSupport
                           touchMode:touchMode
                   statsOverlayLevel:statsOverlayLevel
                 statsOverlayEnabled:statsOverlayEnabled
            unlockDisplayOrientation:unlockDisplayOrientation
                  resolutionSelected:resolutionSelected
                 externalDisplayMode:externalDisplayMode
               localMousePointerMode:localMousePointerMode
                      frameQueueSize:frameQueueSize
                        enableGraphs:enableGraphs
                        graphOpacity:graphOpacity
                    renderingBackend:renderingBackend
                     framePacingMode:framePacingMode
              backgroundSessionTimer:backgroundSessionTimer];
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    // Dispose of any resources that can be recreated.
}


#pragma mark - Navigation

- (void)prepareForSegue:(UIStoryboardSegue *)segue sender:(id)sender {
}

@end
