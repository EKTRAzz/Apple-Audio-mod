#include "OverlayUI.h"
#include "EqualizerEngine.h"
#include "PipelineCoordinator.h"
#include "RouteMonitor.h"
#include "SpatialConfig.h"
#include "SpatialEngine.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

#include <algorithm>
#include <cmath>
#include <string>

namespace {
static const void *kHostTapInstalledKey = &kHostTapInstalledKey;
constexpr CGFloat kButtonSize = 44.0;
constexpr CGFloat kEdgeMargin = 10.0;
} // namespace

@class SpatialOverlayController;

// Passthrough overlay window: forwards all touches outside the floating button
// (and outside the modal panel when open) straight through to the host app.
@interface SpatialPassthroughWindow : UIWindow
@property (nonatomic, weak) SpatialOverlayController *overlayController;
@end

// Gesture delegate allowing the 3-finger tap recognizer on host windows to fire
// simultaneously without ever blocking host app gestures or scrolling.
@interface SpatialHostGestureDelegate : NSObject <UIGestureRecognizerDelegate>
@end

@implementation SpatialHostGestureDelegate
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    (void)gestureRecognizer;
    (void)otherGestureRecognizer;
    return YES;
}
@end

@interface SpatialPanelBackdropDelegate : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *cardContainer;
@end

@implementation SpatialPanelBackdropDelegate
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    (void)gestureRecognizer;
    if (!self.cardContainer) return YES;
    return ![touch.view isDescendantOfView:self.cardContainer];
}
@end

// Custom vertical 10-band EQ fader with 0 dB center-fill, magnetic zero snap, and double-tap reset.
@interface SpatialEQVerticalSlider : UIControl
@property (nonatomic, assign) float value;
@property (nonatomic, copy) void (^onValueChanged)(float value);
@end

@implementation SpatialEQVerticalSlider {
    UIView *_trackView;
    UIView *_zeroTickView;
    UIView *_fillView;
    UIView *_thumbView;
    UISelectionFeedbackGenerator *_haptic;
    BOOL _wasNearZero;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.exclusiveTouch = YES;
        _value = 0.0f;
        _wasNearZero = YES;
        _haptic = [[UISelectionFeedbackGenerator alloc] init];

        _trackView = [[UIView alloc] init];
        _trackView.backgroundColor = [UIColor tertiarySystemFillColor];
        _trackView.layer.cornerRadius = 2.0;
        _trackView.userInteractionEnabled = NO;
        [self addSubview:_trackView];

        _zeroTickView = [[UIView alloc] init];
        _zeroTickView.backgroundColor = [UIColor separatorColor];
        _zeroTickView.layer.cornerRadius = 0.75;
        _zeroTickView.userInteractionEnabled = NO;
        [self addSubview:_zeroTickView];

        _fillView = [[UIView alloc] init];
        _fillView.backgroundColor = [UIColor systemGreenColor];
        _fillView.layer.cornerRadius = 2.0;
        _fillView.userInteractionEnabled = NO;
        [self addSubview:_fillView];

        _thumbView = [[UIView alloc] init];
        _thumbView.backgroundColor = [UIColor whiteColor];
        _thumbView.layer.cornerRadius = 7.5;
        _thumbView.layer.shadowColor = [UIColor blackColor].CGColor;
        _thumbView.layer.shadowOpacity = 0.30f;
        _thumbView.layer.shadowRadius = 2.5;
        _thumbView.layer.shadowOffset = CGSizeMake(0.0, 1.0);
        _thumbView.userInteractionEnabled = NO;
        [self addSubview:_thumbView];

        UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
        doubleTap.numberOfTapsRequired = 2;
        [self addGestureRecognizer:doubleTap];
    }
    return self;
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)tap {
    if (tap.state != UIGestureRecognizerStateEnded) return;
    [self setValue:0.0f];
    [_haptic selectionChanged];
    if (self.onValueChanged) {
        self.onValueChanged(0.0f);
    }
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}

- (void)setValue:(float)value {
    float clamped = std::max(spatial::kEQMinGainDb, std::min(spatial::kEQMaxGainDb, value));
    if (std::fabs(_value - clamped) > 0.001f) {
        _value = clamped;
        [self setNeedsLayout];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGFloat w = CGRectGetWidth(self.bounds);
    const CGFloat h = CGRectGetHeight(self.bounds);
    const CGFloat padY = 9.0;
    const CGFloat usableH = std::max(static_cast<CGFloat>(1.0), h - padY * 2.0);
    const CGFloat centerX = w * 0.5;
    const CGFloat centerY = padY + usableH * 0.5;

    _trackView.frame = CGRectMake(centerX - 2.0, padY, 4.0, usableH);
    _zeroTickView.frame = CGRectMake(centerX - 5.5, centerY - 0.75, 11.0, 1.5);

    const float range = spatial::kEQMaxGainDb - spatial::kEQMinGainDb;
    const float norm = (spatial::kEQMaxGainDb - _value) / range;
    const CGFloat thumbY = padY + usableH * static_cast<CGFloat>(norm);

    const CGFloat fillTop = std::min(centerY, thumbY);
    const CGFloat fillHeight = std::fabs(thumbY - centerY);
    _fillView.frame = CGRectMake(centerX - 2.0, fillTop, 4.0, fillHeight);
    _fillView.backgroundColor = (_value >= 0.0f) ? [UIColor systemGreenColor] : [UIColor systemBlueColor];

    _thumbView.frame = CGRectMake(centerX - 7.5, thumbY - 7.5, 15.0, 15.0);
}

- (void)updateValueFromPoint:(CGPoint)pt {
    const CGFloat h = CGRectGetHeight(self.bounds);
    const CGFloat padY = 9.0;
    const CGFloat usableH = std::max(static_cast<CGFloat>(1.0), h - padY * 2.0);

    CGFloat ratio = (pt.y - padY) / usableH;
    ratio = std::max(static_cast<CGFloat>(0.0), std::min(static_cast<CGFloat>(1.0), ratio));

    const float range = spatial::kEQMaxGainDb - spatial::kEQMinGainDb;
    float raw = spatial::kEQMaxGainDb - static_cast<float>(ratio) * range;

    BOOL nearZero = (std::fabs(raw) < 0.35f);
    if (nearZero) {
        raw = 0.0f;
        if (!_wasNearZero) {
            [_haptic selectionChanged];
        }
    }
    _wasNearZero = nearZero;

    float snapped = std::round(raw * 10.0f) / 10.0f;
    if (std::fabs(snapped - _value) > 0.001f) {
        _value = snapped;
        [self setNeedsLayout];
        if (self.onValueChanged) {
            self.onValueChanged(_value);
        }
        [self sendActionsForControlEvents:UIControlEventValueChanged];
    }
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    [_haptic prepare];
    [self updateValueFromPoint:[touch locationInView:self]];
    return YES;
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    (void)event;
    [self updateValueFromPoint:[touch locationInView:self]];
    return YES;
}

@end

@interface SpatialOverlayController : UIViewController <UIDocumentPickerDelegate>

// Floating button views
@property (nonatomic, strong) UIView *floatingButtonContainer;
@property (nonatomic, strong) UIVisualEffectView *floatingButtonBlur;
@property (nonatomic, strong) UIView *statusDotView;

// Control panel views
@property (nonatomic, strong) UIView *panelBackdropView;
@property (nonatomic, strong) UIView *panelCardShadowView;
@property (nonatomic, strong) UIVisualEffectView *panelCardBlurView;
@property (nonatomic, strong) SpatialPanelBackdropDelegate *backdropDelegate;

// Header, tabs & enable switches
@property (nonatomic, strong) UILabel *headerBadgeLabel;
@property (nonatomic, strong) UIView *headerBadgeContainer;
@property (nonatomic, strong) UISegmentedControl *panelTabControl;
@property (nonatomic, strong) UIStackView *spatialTabStack;
@property (nonatomic, strong) UIStackView *eqTabStack;
@property (nonatomic, strong) UISwitch *enableSwitch;
@property (nonatomic, strong) UISwitch *eqEnableSwitch;

// 10-Band EQ controls
@property (nonatomic, strong) NSArray<UIButton *> *eqPresetButtons;
@property (nonatomic, strong) UIButton *eqCustomPresetButton;
@property (nonatomic, strong) UISlider *eqPreampSlider;
@property (nonatomic, strong) UILabel *eqPreampValueLabel;
@property (nonatomic, strong) UIButton *eqAutoPreampButton;
@property (nonatomic, strong) NSArray<SpatialEQVerticalSlider *> *eqBandSliders;
@property (nonatomic, strong) NSArray<UILabel *> *eqBandValueLabels;
@property (nonatomic, strong) UIButton *floatingVisibilityButton;

// HRIR Profile & Mode
@property (nonatomic, strong) UISegmentedControl *hrirSegmentedControl;
@property (nonatomic, strong) UILabel *customWavLabel;
@property (nonatomic, strong) UISegmentedControl *modeSegmentedControl;
@property (nonatomic, strong) UILabel *modeDescriptionLabel;

// DSP Tuning sliders
@property (nonatomic, strong) UISlider *mixSlider;
@property (nonatomic, strong) UILabel *mixValueLabel;
@property (nonatomic, strong) UISlider *gainSlider;
@property (nonatomic, strong) UILabel *gainValueLabel;
@property (nonatomic, strong) UISlider *widthSlider;
@property (nonatomic, strong) UILabel *widthValueLabel;

// Hook / Pipeline selector
@property (nonatomic, strong) UISegmentedControl *hookModeSegmentedControl;
@property (nonatomic, strong) UILabel *hookAutoHintLabel;
@property (nonatomic, strong) UIStackView *customHooksStack;
@property (nonatomic, strong) NSArray<UISwitch *> *pipelineSwitches;

// Live status labels
@property (nonatomic, strong) UILabel *stateValueLabel;
@property (nonatomic, strong) UILabel *routeValueLabel;
@property (nonatomic, strong) UILabel *pipelineValueLabel;
@property (nonatomic, strong) UILabel *sampleRateValueLabel;

// Toast pill
@property (nonatomic, strong) UIVisualEffectView *toastBlurView;
@property (nonatomic, strong) UILabel *toastLabel;
@property (nonatomic, assign) NSUInteger toastToken;

// State & timers
@property (nonatomic, assign) BOOL panelVisible;
@property (nonatomic, assign) BOOL isDraggingButton;
@property (nonatomic, assign) CGSize lastLayoutSize;
@property (nonatomic, assign) UIEdgeInsets lastSafeInsets;
@property (nonatomic, assign) NSUInteger dimToken;
@property (nonatomic, strong) NSTimer *liveRefreshTimer;
@property (nonatomic, strong) SpatialHostGestureDelegate *selfThreeFingerDelegate;

- (void)togglePanel;
- (void)hidePanelAnimated:(BOOL)animated;
- (void)handleThreeFingerTap;
- (void)refreshAllState;
- (BOOL)shouldCaptureHitAtWindowPoint:(CGPoint)point;

@end

@implementation SpatialPassthroughWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.overlayController && ![self.overlayController shouldCaptureHitAtWindowPoint:point]) {
        return nil;
    }
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) {
        return nil;
    }
    return hit;
}

@end

@implementation SpatialOverlayController

- (void)dealloc {
    [self stopLiveRefreshTimer];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    [self buildFloatingButton];
    [self buildControlPanel];
    [self buildToastView];

    self.selfThreeFingerDelegate = [[SpatialHostGestureDelegate alloc] init];
    UITapGestureRecognizer *tap3 = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleThreeFingerTap)];
    tap3.numberOfTouchesRequired = 3;
    tap3.numberOfTapsRequired = 1;
    tap3.cancelsTouchesInView = NO;
    tap3.delaysTouchesBegan = NO;
    tap3.delaysTouchesEnded = NO;
    tap3.delegate = self.selfThreeFingerDelegate;
    [self.view addGestureRecognizer:tap3];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleExternalStateUpdate:)
                                                 name:spatial::kSpatialConfigDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleExternalStateUpdate:)
                                                 name:spatial::kRouteMonitorDidUpdateNotification
                                               object:nil];

    [self applyFloatingButtonVisibilityAnimated:NO];
    [self refreshAllState];
    [self scheduleIdleDim];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!self.isDraggingButton) {
        CGSize sz = self.view.bounds.size;
        UIEdgeInsets ins = self.view.safeAreaInsets;
        if (!CGSizeEqualToSize(sz, self.lastLayoutSize) || !UIEdgeInsetsEqualToEdgeInsets(ins, self.lastSafeInsets)) {
            self.lastLayoutSize = sz;
            self.lastSafeInsets = ins;
            [self layoutFloatingButtonFromSavedPosition];
        }
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self refreshBorderColors];
}

#pragma mark - UI Construction

- (void)buildFloatingButton {
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kButtonSize, kButtonSize)];
    container.backgroundColor = [UIColor clearColor];
    container.layer.shadowColor = [UIColor blackColor].CGColor;
    container.layer.shadowOpacity = 0.28f;
    container.layer.shadowRadius = 8.0f;
    container.layer.shadowOffset = CGSizeMake(0.0, 3.0);

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial];
    UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
    blurView.frame = container.bounds;
    blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blurView.layer.cornerRadius = kButtonSize * 0.5;
    blurView.layer.masksToBounds = YES;
    blurView.layer.borderWidth = 0.75;
    [container addSubview:blurView];

    UIImageSymbolConfiguration *symCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightSemibold];
    UIImage *icon = [UIImage systemImageNamed:@"headphones" withConfiguration:symCfg];
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.tintColor = [UIColor labelColor];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.frame = CGRectMake(10.0, 10.0, kButtonSize - 20.0, kButtonSize - 20.0);
    [blurView.contentView addSubview:iconView];

    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(kButtonSize - 11.0, 3.0, 9.0, 9.0)];
    dot.layer.cornerRadius = 4.5;
    dot.layer.borderWidth = 1.5;
    dot.backgroundColor = [UIColor systemGreenColor];
    [container addSubview:dot];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onFloatingButtonTapped:)];
    [container addGestureRecognizer:tap];

    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onFloatingButtonLongPressed:)];
    longPress.minimumPressDuration = 0.45;
    [container addGestureRecognizer:longPress];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onFloatingButtonPanned:)];
    [container addGestureRecognizer:pan];

    [self.view addSubview:container];
    self.floatingButtonContainer = container;
    self.floatingButtonBlur = blurView;
    self.statusDotView = dot;
    [self refreshBorderColors];
}

- (UIView *)makeSectionCardWithStack:(UIStackView **)outStack spacing:(CGFloat)spacing {
    UIView *box = [[UIView alloc] init];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    box.backgroundColor = [UIColor secondarySystemFillColor];
    box.layer.cornerRadius = 12.0;

    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = spacing;
    [box addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:box.topAnchor constant:11.0],
        [stack.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-11.0],
        [stack.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:12.0],
        [stack.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-12.0],
    ]];

    if (outStack) *outStack = stack;
    return box;
}

- (UIStackView *)makeSliderRowWithTitle:(NSString *)title
                                    min:(float)minVal
                                    max:(float)maxVal
                                 action:(SEL)action
                              sliderOut:(UISlider **)sliderOut
                          valueLabelOut:(UILabel **)labelOut {
    UILabel *titleLbl = [[UILabel alloc] init];
    titleLbl.text = title;
    titleLbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    titleLbl.textColor = [UIColor labelColor];

    UILabel *valLbl = [[UILabel alloc] init];
    valLbl.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightSemibold];
    valLbl.textColor = [UIColor secondaryLabelColor];
    valLbl.textAlignment = NSTextAlignmentRight;

    UIStackView *topRow = [[UIStackView alloc] initWithArrangedSubviews:@[titleLbl, valLbl]];
    topRow.axis = UILayoutConstraintAxisHorizontal;
    topRow.alignment = UIStackViewAlignmentCenter;

    UISlider *slider = [[UISlider alloc] init];
    slider.minimumValue = minVal;
    slider.maximumValue = maxVal;
    slider.continuous = YES;
    [slider addTarget:self action:action forControlEvents:UIControlEventValueChanged];

    UIStackView *wrap = [[UIStackView alloc] initWithArrangedSubviews:@[topRow, slider]];
    wrap.axis = UILayoutConstraintAxisVertical;
    wrap.spacing = 2.0;

    if (sliderOut) *sliderOut = slider;
    if (labelOut) *labelOut = valLbl;
    return wrap;
}

- (void)buildControlPanel {
    UIView *backdrop = [[UIView alloc] initWithFrame:self.view.bounds];
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    backdrop.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.38];
    backdrop.alpha = 0.0;
    backdrop.hidden = YES;

    SpatialPanelBackdropDelegate *delegate = [[SpatialPanelBackdropDelegate alloc] init];
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onBackdropTapped:)];
    dismissTap.delegate = delegate;
    [backdrop addGestureRecognizer:dismissTap];

    UIView *shadowContainer = [[UIView alloc] init];
    shadowContainer.translatesAutoresizingMaskIntoConstraints = NO;
    shadowContainer.layer.shadowColor = [UIColor blackColor].CGColor;
    shadowContainer.layer.shadowOpacity = 0.30f;
    shadowContainer.layer.shadowRadius = 20.0f;
    shadowContainer.layer.shadowOffset = CGSizeMake(0.0, 10.0);
    delegate.cardContainer = shadowContainer;

    UIBlurEffect *panelBlur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial];
    UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:panelBlur];
    blurView.translatesAutoresizingMaskIntoConstraints = NO;
    blurView.layer.cornerRadius = 20.0;
    blurView.layer.masksToBounds = YES;
    blurView.layer.borderWidth = 0.5;
    [shadowContainer addSubview:blurView];
    [backdrop addSubview:shadowContainer];

    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.showsVerticalScrollIndicator = YES;
    scrollView.alwaysBounceVertical = NO;
    scrollView.delaysContentTouches = NO;
    scrollView.canCancelContentTouches = NO;
    [blurView.contentView addSubview:scrollView];

    UIStackView *rootStack = [[UIStackView alloc] init];
    rootStack.translatesAutoresizingMaskIntoConstraints = NO;
    rootStack.axis = UILayoutConstraintAxisVertical;
    rootStack.spacing = 12.0;
    [scrollView addSubview:rootStack];

    // 1. Header row
    UIView *headerIconWrap = [[UIView alloc] init];
    headerIconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    headerIconWrap.backgroundColor = [UIColor secondarySystemFillColor];
    headerIconWrap.layer.cornerRadius = 18.0;
    [NSLayoutConstraint activateConstraints:@[
        [headerIconWrap.widthAnchor constraintEqualToConstant:36.0],
        [headerIconWrap.heightAnchor constraintEqualToConstant:36.0],
    ]];

    UIImageSymbolConfiguration *hdrCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
    UIImageView *hdrIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"headphones" withConfiguration:hdrCfg]];
    hdrIcon.translatesAutoresizingMaskIntoConstraints = NO;
    hdrIcon.tintColor = [UIColor labelColor];
    [headerIconWrap addSubview:hdrIcon];
    [NSLayoutConstraint activateConstraints:@[
        [hdrIcon.centerXAnchor constraintEqualToAnchor:headerIconWrap.centerXAnchor],
        [hdrIcon.centerYAnchor constraintEqualToAnchor:headerIconWrap.centerYAnchor],
    ]];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = @"Spatial & EQ";
    titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    titleLabel.textColor = [UIColor labelColor];

    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.text = @"HeSuVi • Apple Pro 2";
    subtitleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    subtitleLabel.textColor = [UIColor secondaryLabelColor];

    UIStackView *titleStack = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, subtitleLabel]];
    titleStack.axis = UILayoutConstraintAxisVertical;
    titleStack.spacing = 1.0;

    UIView *badgeWrap = [[UIView alloc] init];
    badgeWrap.translatesAutoresizingMaskIntoConstraints = NO;
    badgeWrap.layer.cornerRadius = 9.0;
    badgeWrap.layer.masksToBounds = YES;

    UILabel *badgeLabel = [[UILabel alloc] init];
    badgeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    badgeLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightBold];
    badgeLabel.text = @"ACTIVE";
    [badgeWrap addSubview:badgeLabel];
    [NSLayoutConstraint activateConstraints:@[
        [badgeLabel.topAnchor constraintEqualToAnchor:badgeWrap.topAnchor constant:4.0],
        [badgeLabel.bottomAnchor constraintEqualToAnchor:badgeWrap.bottomAnchor constant:-4.0],
        [badgeLabel.leadingAnchor constraintEqualToAnchor:badgeWrap.leadingAnchor constant:8.0],
        [badgeLabel.trailingAnchor constraintEqualToAnchor:badgeWrap.trailingAnchor constant:-8.0],
    ]];

    UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *closeCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:22.0 weight:UIImageSymbolWeightMedium];
    [closeButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill" withConfiguration:closeCfg]
                 forState:UIControlStateNormal];
    closeButton.tintColor = [UIColor tertiaryLabelColor];
    [closeButton addTarget:self action:@selector(onCloseButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    [NSLayoutConstraint activateConstraints:@[
        [closeButton.widthAnchor constraintEqualToConstant:28.0],
        [closeButton.heightAnchor constraintEqualToConstant:28.0],
    ]];

    UIStackView *headerRow = [[UIStackView alloc] initWithArrangedSubviews:@[headerIconWrap, titleStack, badgeWrap, closeButton]];
    headerRow.axis = UILayoutConstraintAxisHorizontal;
    headerRow.alignment = UIStackViewAlignmentCenter;
    headerRow.spacing = 10.0;
    [titleStack setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [badgeWrap setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [badgeWrap setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [rootStack addArrangedSubview:headerRow];

    // Divider
    UIView *divider = [[UIView alloc] init];
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    divider.backgroundColor = [UIColor separatorColor];
    [divider.heightAnchor constraintEqualToConstant:0.5].active = YES;
    [rootStack addArrangedSubview:divider];

    // Panel tab switcher (Spatial | 10-Band EQ)
    UISegmentedControl *tabCtrl = [[UISegmentedControl alloc] initWithItems:@[@"Spatial", @"10-Band EQ"]];
    tabCtrl.selectedSegmentIndex = 0;
    [tabCtrl addTarget:self action:@selector(onPanelTabChanged:) forControlEvents:UIControlEventValueChanged];
    [rootStack addArrangedSubview:tabCtrl];

    UIStackView *spatialStack = [[UIStackView alloc] init];
    spatialStack.axis = UILayoutConstraintAxisVertical;
    spatialStack.spacing = 12.0;
    [rootStack addArrangedSubview:spatialStack];

    // 2. Enable Spatial Audio toggle row
    UILabel *enableLabel = [[UILabel alloc] init];
    enableLabel.text = @"Enable Spatial Audio";
    enableLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    enableLabel.textColor = [UIColor labelColor];

    UISwitch *enableSw = [[UISwitch alloc] init];
    enableSw.onTintColor = [UIColor systemGreenColor];
    [enableSw addTarget:self action:@selector(onEnableSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    UIStackView *enableRow = [[UIStackView alloc] initWithArrangedSubviews:@[enableLabel, enableSw]];
    enableRow.axis = UILayoutConstraintAxisHorizontal;
    enableRow.alignment = UIStackViewAlignmentCenter;
    enableRow.spacing = 10.0;
    [spatialStack addArrangedSubview:enableRow];

    // 3. HRIR Profile & Mode Card
    UIStackView *hrirStack = nil;
    UIView *hrirBox = [self makeSectionCardWithStack:&hrirStack spacing:8.0];

    UILabel *hrirHeader = [[UILabel alloc] init];
    hrirHeader.text = @"HRIR PROFILE & MODE";
    hrirHeader.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    hrirHeader.textColor = [UIColor secondaryLabelColor];
    [hrirStack addArrangedSubview:hrirHeader];

    UISegmentedControl *hrirSeg = [[UISegmentedControl alloc] initWithItems:@[@"Apple Pro 2", @"Custom .wav"]];
    [hrirSeg addTarget:self action:@selector(onHrirSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [hrirStack addArrangedSubview:hrirSeg];

    UILabel *wavLbl = [[UILabel alloc] init];
    wavLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
    wavLbl.textColor = [UIColor secondaryLabelColor];
    wavLbl.lineBreakMode = NSLineBreakByTruncatingMiddle;

    UIButton *importBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    importBtn.backgroundColor = [UIColor tertiarySystemFillColor];
    importBtn.layer.cornerRadius = 8.0;
    importBtn.contentEdgeInsets = UIEdgeInsetsMake(5.0, 10.0, 5.0, 10.0);
    importBtn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    [importBtn setTitle:@"Import .wav" forState:UIControlStateNormal];
    [importBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [importBtn setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [importBtn addTarget:self action:@selector(onImportWavTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *wavRow = [[UIStackView alloc] initWithArrangedSubviews:@[wavLbl, importBtn]];
    wavRow.axis = UILayoutConstraintAxisHorizontal;
    wavRow.alignment = UIStackViewAlignmentCenter;
    wavRow.spacing = 8.0;
    [hrirStack addArrangedSubview:wavRow];

    UISegmentedControl *modeSeg = [[UISegmentedControl alloc] initWithItems:@[@"Matrix (Upmix)", @"Front (1:1)"]];
    [modeSeg addTarget:self action:@selector(onModeSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [hrirStack addArrangedSubview:modeSeg];

    UILabel *modeDesc = [[UILabel alloc] init];
    modeDesc.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    modeDesc.textColor = [UIColor secondaryLabelColor];
    modeDesc.numberOfLines = 2;
    [hrirStack addArrangedSubview:modeDesc];

    [spatialStack addArrangedSubview:hrirBox];

    // 4. DSP Tuning Card (3 sliders + Reset)
    UIStackView *tuningStack = nil;
    UIView *tuningBox = [self makeSectionCardWithStack:&tuningStack spacing:8.0];

    UILabel *tuningHeader = [[UILabel alloc] init];
    tuningHeader.text = @"DSP TUNING";
    tuningHeader.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    tuningHeader.textColor = [UIColor secondaryLabelColor];

    UIButton *resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    resetBtn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    [resetBtn setTitle:@"Reset" forState:UIControlStateNormal];
    [resetBtn addTarget:self action:@selector(onResetTuningTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *tuningHdrRow = [[UIStackView alloc] initWithArrangedSubviews:@[tuningHeader, resetBtn]];
    tuningHdrRow.axis = UILayoutConstraintAxisHorizontal;
    tuningHdrRow.alignment = UIStackViewAlignmentCenter;
    [tuningStack addArrangedSubview:tuningHdrRow];

    UISlider *mixSl = nil, *gainSl = nil, *widthSl = nil;
    UILabel *mixLbl = nil, *gainLbl = nil, *widthLbl = nil;
    [tuningStack addArrangedSubview:[self makeSliderRowWithTitle:@"Spatial Mix"
                                                             min:0.0f
                                                             max:1.0f
                                                          action:@selector(onMixSliderChanged:)
                                                       sliderOut:&mixSl
                                                   valueLabelOut:&mixLbl]];
    [tuningStack addArrangedSubview:[self makeSliderRowWithTitle:@"Output Gain"
                                                             min:-6.0f
                                                             max:4.0f
                                                          action:@selector(onGainSliderChanged:)
                                                       sliderOut:&gainSl
                                                   valueLabelOut:&gainLbl]];
    [tuningStack addArrangedSubview:[self makeSliderRowWithTitle:@"Spatial Width"
                                                             min:0.5f
                                                             max:1.8f
                                                          action:@selector(onWidthSliderChanged:)
                                                       sliderOut:&widthSl
                                                   valueLabelOut:&widthLbl]];

    [spatialStack addArrangedSubview:tuningBox];

    // 5. Audio Hook / Pipeline Selector Card
    UIStackView *hookStack = nil;
    UIView *hookBox = [self makeSectionCardWithStack:&hookStack spacing:8.0];

    UILabel *hookHeader = [[UILabel alloc] init];
    hookHeader.text = @"AUDIO HOOKS";
    hookHeader.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    hookHeader.textColor = [UIColor secondaryLabelColor];
    [hookStack addArrangedSubview:hookHeader];

    UISegmentedControl *hookSeg = [[UISegmentedControl alloc] initWithItems:@[@"Auto", @"Force Bridge", @"Custom"]];
    [hookSeg addTarget:self action:@selector(onHookModeChanged:) forControlEvents:UIControlEventValueChanged];
    [hookStack addArrangedSubview:hookSeg];

    UILabel *hookHint = [[UILabel alloc] init];
    hookHint.text = @"Automatically locks onto the active audio pipeline.";
    hookHint.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    hookHint.textColor = [UIColor secondaryLabelColor];
    hookHint.numberOfLines = 3;
    [hookStack addArrangedSubview:hookHint];

    UIStackView *customPipes = [[UIStackView alloc] init];
    customPipes.axis = UILayoutConstraintAxisVertical;
    customPipes.spacing = 6.0;

    struct PipeInfo { int kind; NSString *name; };
    const PipeInfo kPipes[] = {
        { 1, @"AudioUnit / AVAudioEngine" },
        { 2, @"AudioQueue (PCM)" },
        { 3, @"AVPlayer (AudioMix Tap)" },
        { 4, @"SampleBufferRenderer" },
    };
    NSMutableArray<UISwitch *> *switches = [NSMutableArray arrayWithCapacity:4];
    for (int i = 0; i < 4; ++i) {
        UILabel *pLbl = [[UILabel alloc] init];
        pLbl.text = kPipes[i].name;
        pLbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
        pLbl.textColor = [UIColor labelColor];

        UISwitch *pSw = [[UISwitch alloc] init];
        pSw.tag = kPipes[i].kind;
        pSw.transform = CGAffineTransformMakeScale(0.82, 0.82);
        [pSw addTarget:self action:@selector(onCustomPipelineSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        [switches addObject:pSw];

        UIStackView *pRow = [[UIStackView alloc] initWithArrangedSubviews:@[pLbl, pSw]];
        pRow.axis = UILayoutConstraintAxisHorizontal;
        pRow.alignment = UIStackViewAlignmentCenter;
        pRow.spacing = 8.0;
        [customPipes addArrangedSubview:pRow];
    }
    [hookStack addArrangedSubview:customPipes];
    [spatialStack addArrangedSubview:hookBox];

    // 6. Live Status box
    UIStackView *statusStack = nil;
    UIView *statusBox = [self makeSectionCardWithStack:&statusStack spacing:7.0];

    UILabel *statusHeader = [[UILabel alloc] init];
    statusHeader.text = @"LIVE STATUS";
    statusHeader.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    statusHeader.textColor = [UIColor secondaryLabelColor];
    [statusStack addArrangedSubview:statusHeader];

    UILabel *stateVal = nil;
    UILabel *routeVal = nil;
    UILabel *pipeVal  = nil;
    UILabel *srVal    = nil;
    [statusStack addArrangedSubview:[self makeStatusRowWithTitle:@"State" valueLabelOut:&stateVal]];
    [statusStack addArrangedSubview:[self makeStatusRowWithTitle:@"Output Route" valueLabelOut:&routeVal]];
    [statusStack addArrangedSubview:[self makeStatusRowWithTitle:@"Pipeline" valueLabelOut:&pipeVal]];
    [statusStack addArrangedSubview:[self makeStatusRowWithTitle:@"Sample Rate" valueLabelOut:&srVal]];
    srVal.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightMedium];
    [spatialStack addArrangedSubview:statusBox];

    // 6b. 10-Band EQ Tab Stack
    UIStackView *eqStack = [[UIStackView alloc] init];
    eqStack.axis = UILayoutConstraintAxisVertical;
    eqStack.spacing = 12.0;
    eqStack.hidden = YES;

    UILabel *eqEnableLabel = [[UILabel alloc] init];
    eqEnableLabel.text = @"Enable 10-Band EQ";
    eqEnableLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    eqEnableLabel.textColor = [UIColor labelColor];

    UISwitch *eqSw = [[UISwitch alloc] init];
    eqSw.onTintColor = [UIColor systemGreenColor];
    [eqSw addTarget:self action:@selector(onEQEnableSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    UIStackView *eqEnableRow = [[UIStackView alloc] initWithArrangedSubviews:@[eqEnableLabel, eqSw]];
    eqEnableRow.axis = UILayoutConstraintAxisHorizontal;
    eqEnableRow.alignment = UIStackViewAlignmentCenter;
    eqEnableRow.spacing = 10.0;
    [eqStack addArrangedSubview:eqEnableRow];

    // EQ Presets Card
    UIStackView *presetCardStack = nil;
    UIView *presetCard = [self makeSectionCardWithStack:&presetCardStack spacing:8.0];

    UILabel *presetHeader = [[UILabel alloc] init];
    presetHeader.text = @"EQ PRESETS";
    presetHeader.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    presetHeader.textColor = [UIColor secondaryLabelColor];
    [presetCardStack addArrangedSubview:presetHeader];

    UIScrollView *presetScroll = [[UIScrollView alloc] init];
    presetScroll.translatesAutoresizingMaskIntoConstraints = NO;
    presetScroll.showsHorizontalScrollIndicator = NO;
    presetScroll.alwaysBounceHorizontal = YES;
    [presetScroll.heightAnchor constraintEqualToConstant:30.0].active = YES;

    UIStackView *presetRow = [[UIStackView alloc] init];
    presetRow.translatesAutoresizingMaskIntoConstraints = NO;
    presetRow.axis = UILayoutConstraintAxisHorizontal;
    presetRow.spacing = 6.0;
    [presetScroll addSubview:presetRow];
    [NSLayoutConstraint activateConstraints:@[
        [presetRow.topAnchor constraintEqualToAnchor:presetScroll.contentLayoutGuide.topAnchor],
        [presetRow.bottomAnchor constraintEqualToAnchor:presetScroll.contentLayoutGuide.bottomAnchor],
        [presetRow.leadingAnchor constraintEqualToAnchor:presetScroll.contentLayoutGuide.leadingAnchor],
        [presetRow.trailingAnchor constraintEqualToAnchor:presetScroll.contentLayoutGuide.trailingAnchor],
        [presetRow.heightAnchor constraintEqualToAnchor:presetScroll.frameLayoutGuide.heightAnchor],
    ]];

    const int presetCount = spatial::GetEQPresetCount();
    const spatial::EQPreset *presets = spatial::GetEQPresets();
    NSMutableArray<UIButton *> *presetBtns = [NSMutableArray arrayWithCapacity:static_cast<NSUInteger>(presetCount)];
    for (int i = 0; i < presetCount; ++i) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.tag = i;
        btn.layer.cornerRadius = 14.0;
        btn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        btn.contentEdgeInsets = UIEdgeInsetsMake(4.0, 11.0, 4.0, 11.0);
        [btn setTitle:[NSString stringWithUTF8String:presets[i].name] forState:UIControlStateNormal];
        [btn addTarget:self action:@selector(onEQPresetTapped:) forControlEvents:UIControlEventTouchUpInside];
        [presetRow addArrangedSubview:btn];
        [presetBtns addObject:btn];
    }

    UIButton *customPresetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    customPresetBtn.userInteractionEnabled = NO;
    customPresetBtn.layer.cornerRadius = 14.0;
    customPresetBtn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    customPresetBtn.contentEdgeInsets = UIEdgeInsetsMake(4.0, 11.0, 4.0, 11.0);
    [customPresetBtn setTitle:@"Custom" forState:UIControlStateNormal];
    [presetRow addArrangedSubview:customPresetBtn];

    [presetCardStack addArrangedSubview:presetScroll];
    [eqStack addArrangedSubview:presetCard];

    // Preamp Card
    UIStackView *preampCardStack = nil;
    UIView *preampCard = [self makeSectionCardWithStack:&preampCardStack spacing:6.0];

    UILabel *preampTitle = [[UILabel alloc] init];
    preampTitle.text = @"PREAMP";
    preampTitle.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    preampTitle.textColor = [UIColor secondaryLabelColor];

    UILabel *preampValLbl = [[UILabel alloc] init];
    preampValLbl.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightSemibold];
    preampValLbl.textColor = [UIColor labelColor];

    UIButton *autoPreampBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    autoPreampBtn.layer.cornerRadius = 8.0;
    autoPreampBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    autoPreampBtn.contentEdgeInsets = UIEdgeInsetsMake(4.0, 9.0, 4.0, 9.0);
    [autoPreampBtn setTitle:@"Auto" forState:UIControlStateNormal];
    [autoPreampBtn addTarget:self action:@selector(onEQAutoPreampTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIButton *flatBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    flatBtn.backgroundColor = [UIColor tertiarySystemFillColor];
    flatBtn.layer.cornerRadius = 8.0;
    flatBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    flatBtn.contentEdgeInsets = UIEdgeInsetsMake(4.0, 9.0, 4.0, 9.0);
    [flatBtn setTitle:@"Flat" forState:UIControlStateNormal];
    [flatBtn addTarget:self action:@selector(onEQResetFlatTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIView *preampSpacer = [[UIView alloc] init];
    [preampSpacer setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *preampHdrRow = [[UIStackView alloc] initWithArrangedSubviews:@[preampTitle, preampValLbl, preampSpacer, autoPreampBtn, flatBtn]];
    preampHdrRow.axis = UILayoutConstraintAxisHorizontal;
    preampHdrRow.alignment = UIStackViewAlignmentCenter;
    preampHdrRow.spacing = 6.0;
    [preampCardStack addArrangedSubview:preampHdrRow];

    UISlider *preampSl = [[UISlider alloc] init];
    preampSl.minimumValue = spatial::kEQMinGainDb;
    preampSl.maximumValue = spatial::kEQMaxGainDb;
    preampSl.continuous = YES;
    [preampSl addTarget:self action:@selector(onEQPreampSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [preampCardStack addArrangedSubview:preampSl];
    [eqStack addArrangedSubview:preampCard];

    // 10-Band Vertical Sliders Card
    UIStackView *bandsCardStack = nil;
    UIView *bandsCard = [self makeSectionCardWithStack:&bandsCardStack spacing:6.0];

    UILabel *bandsHint = [[UILabel alloc] init];
    bandsHint.text = @"10-BAND GRAPHIC EQ  •  Double-tap slider to reset";
    bandsHint.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightBold];
    bandsHint.textColor = [UIColor secondaryLabelColor];
    [bandsCardStack addArrangedSubview:bandsHint];

    UIStackView *bandsRow = [[UIStackView alloc] init];
    bandsRow.axis = UILayoutConstraintAxisHorizontal;
    bandsRow.distribution = UIStackViewDistributionFillEqually;
    bandsRow.alignment = UIStackViewAlignmentFill;
    bandsRow.spacing = 1.0;

    NSMutableArray<SpatialEQVerticalSlider *> *bandSliders = [NSMutableArray arrayWithCapacity:spatial::kEQBandCount];
    NSMutableArray<UILabel *> *bandValLabels = [NSMutableArray arrayWithCapacity:spatial::kEQBandCount];

    __weak SpatialOverlayController *weakSelf = self;
    for (int i = 0; i < spatial::kEQBandCount; ++i) {
        UILabel *vLbl = [[UILabel alloc] init];
        vLbl.font = [UIFont monospacedDigitSystemFontOfSize:9.0 weight:UIFontWeightSemibold];
        vLbl.textColor = [UIColor secondaryLabelColor];
        vLbl.textAlignment = NSTextAlignmentCenter;
        vLbl.adjustsFontSizeToFitWidth = YES;
        vLbl.minimumScaleFactor = 0.7;
        vLbl.text = @"0";

        SpatialEQVerticalSlider *sl = [[SpatialEQVerticalSlider alloc] init];
        sl.translatesAutoresizingMaskIntoConstraints = NO;
        [sl.heightAnchor constraintEqualToConstant:154.0].active = YES;
        int bandIdx = i;
        sl.onValueChanged = ^(float gainDb) {
            spatial::EQSettingsStore::SetBandGainDb(bandIdx, gainDb);
            SpatialOverlayController *strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf refreshEQControlsOnly];
            }
        };

        UILabel *fLbl = [[UILabel alloc] init];
        fLbl.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightMedium];
        fLbl.textColor = [UIColor secondaryLabelColor];
        fLbl.textAlignment = NSTextAlignmentCenter;
        fLbl.text = [NSString stringWithUTF8String:spatial::kEQBandLabels[i]];

        UIStackView *col = [[UIStackView alloc] initWithArrangedSubviews:@[vLbl, sl, fLbl]];
        col.axis = UILayoutConstraintAxisVertical;
        col.spacing = 3.0;
        [bandsRow addArrangedSubview:col];

        [bandSliders addObject:sl];
        [bandValLabels addObject:vLbl];
    }

    [bandsCardStack addArrangedSubview:bandsRow];
    [eqStack addArrangedSubview:bandsCard];
    [rootStack addArrangedSubview:eqStack];

    // 7. Footer: Hide/Show floating button & tip
    UIButton *hideBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hideBtn.backgroundColor = [UIColor tertiarySystemFillColor];
    hideBtn.layer.cornerRadius = 10.0;
    hideBtn.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    [hideBtn setTitle:@"Hide Floating Button" forState:UIControlStateNormal];
    [hideBtn setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    [hideBtn addTarget:self action:@selector(onToggleFloatingButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    [hideBtn.heightAnchor constraintEqualToConstant:36.0].active = YES;
    [rootStack addArrangedSubview:hideBtn];

    UILabel *tipLabel = [[UILabel alloc] init];
    tipLabel.text = @"3-finger tap anywhere to open/close panel • Long-press button to toggle Spatial";
    tipLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    tipLabel.textColor = [UIColor tertiaryLabelColor];
    tipLabel.textAlignment = NSTextAlignmentCenter;
    tipLabel.numberOfLines = 2;
    [rootStack addArrangedSubview:tipLabel];

    // Layout constraints for panel card inside safe area
    UILayoutGuide *safe = backdrop.safeAreaLayoutGuide;
    NSLayoutConstraint *cardWidth = [shadowContainer.widthAnchor constraintEqualToConstant:368.0];
    cardWidth.priority = UILayoutPriorityDefaultHigh;

    NSLayoutConstraint *cardHeightMatch = [shadowContainer.heightAnchor constraintEqualToAnchor:rootStack.heightAnchor constant:32.0];
    cardHeightMatch.priority = UILayoutPriorityDefaultLow;

    [NSLayoutConstraint activateConstraints:@[
        [shadowContainer.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [shadowContainer.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        cardWidth,
        [shadowContainer.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-20.0],
        [shadowContainer.heightAnchor constraintLessThanOrEqualToAnchor:safe.heightAnchor constant:-24.0],
        cardHeightMatch,

        [blurView.topAnchor constraintEqualToAnchor:shadowContainer.topAnchor],
        [blurView.bottomAnchor constraintEqualToAnchor:shadowContainer.bottomAnchor],
        [blurView.leadingAnchor constraintEqualToAnchor:shadowContainer.leadingAnchor],
        [blurView.trailingAnchor constraintEqualToAnchor:shadowContainer.trailingAnchor],

        [scrollView.topAnchor constraintEqualToAnchor:blurView.contentView.topAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:blurView.contentView.bottomAnchor],
        [scrollView.leadingAnchor constraintEqualToAnchor:blurView.contentView.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:blurView.contentView.trailingAnchor],

        [rootStack.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor constant:16.0],
        [rootStack.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor constant:-16.0],
        [rootStack.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor constant:16.0],
        [rootStack.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor constant:-16.0],
        [rootStack.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor constant:-32.0],
    ]];

    [self.view addSubview:backdrop];

    self.panelBackdropView = backdrop;
    self.panelCardShadowView = shadowContainer;
    self.panelCardBlurView = blurView;
    self.backdropDelegate = delegate;
    self.headerBadgeContainer = badgeWrap;
    self.headerBadgeLabel = badgeLabel;
    self.panelTabControl = tabCtrl;
    self.spatialTabStack = spatialStack;
    self.eqTabStack = eqStack;
    self.enableSwitch = enableSw;
    self.eqEnableSwitch = eqSw;

    self.eqPresetButtons = [presetBtns copy];
    self.eqCustomPresetButton = customPresetBtn;
    self.eqPreampSlider = preampSl;
    self.eqPreampValueLabel = preampValLbl;
    self.eqAutoPreampButton = autoPreampBtn;
    self.eqBandSliders = [bandSliders copy];
    self.eqBandValueLabels = [bandValLabels copy];
    self.floatingVisibilityButton = hideBtn;

    self.hrirSegmentedControl = hrirSeg;
    self.customWavLabel = wavLbl;
    self.modeSegmentedControl = modeSeg;
    self.modeDescriptionLabel = modeDesc;

    self.mixSlider = mixSl;
    self.mixValueLabel = mixLbl;
    self.gainSlider = gainSl;
    self.gainValueLabel = gainLbl;
    self.widthSlider = widthSl;
    self.widthValueLabel = widthLbl;

    self.hookModeSegmentedControl = hookSeg;
    self.hookAutoHintLabel = hookHint;
    self.customHooksStack = customPipes;
    self.pipelineSwitches = [switches copy];

    self.stateValueLabel = stateVal;
    self.routeValueLabel = routeVal;
    self.pipelineValueLabel = pipeVal;
    self.sampleRateValueLabel = srVal;

    [self refreshBorderColors];
}

- (UIStackView *)makeStatusRowWithTitle:(NSString *)title valueLabelOut:(UILabel **)valueOut {
    UILabel *keyLabel = [[UILabel alloc] init];
    keyLabel.text = title;
    keyLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    keyLabel.textColor = [UIColor secondaryLabelColor];
    [keyLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [keyLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *valLabel = [[UILabel alloc] init];
    valLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    valLabel.textColor = [UIColor labelColor];
    valLabel.textAlignment = NSTextAlignmentRight;
    valLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [valLabel setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[keyLabel, valLabel]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10.0;

    if (valueOut) {
        *valueOut = valLabel;
    }
    return row;
}

- (void)buildToastView {
    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial];
    UIVisualEffectView *toast = [[UIVisualEffectView alloc] initWithEffect:blur];
    toast.translatesAutoresizingMaskIntoConstraints = NO;
    toast.layer.cornerRadius = 16.0;
    toast.layer.masksToBounds = YES;
    toast.layer.borderWidth = 0.5;
    toast.userInteractionEnabled = NO;
    toast.alpha = 0.0;
    toast.hidden = YES;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    lbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    lbl.textColor = [UIColor labelColor];
    lbl.textAlignment = NSTextAlignmentCenter;
    [toast.contentView addSubview:lbl];

    [NSLayoutConstraint activateConstraints:@[
        [lbl.topAnchor constraintEqualToAnchor:toast.contentView.topAnchor constant:7.0],
        [lbl.bottomAnchor constraintEqualToAnchor:toast.contentView.bottomAnchor constant:-7.0],
        [lbl.leadingAnchor constraintEqualToAnchor:toast.contentView.leadingAnchor constant:14.0],
        [lbl.trailingAnchor constraintEqualToAnchor:toast.contentView.trailingAnchor constant:-14.0],
    ]];

    [self.view addSubview:toast];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [toast.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [toast.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10.0],
        [toast.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-32.0],
    ]];

    self.toastBlurView = toast;
    self.toastLabel = lbl;
    [self refreshBorderColors];
}

- (void)refreshBorderColors {
    UIColor *borderColor = [[UIColor labelColor] colorWithAlphaComponent:0.16];
    UIColor *separatorBorderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.45];
    self.floatingButtonBlur.layer.borderColor = borderColor.CGColor;
    self.statusDotView.layer.borderColor = [UIColor systemBackgroundColor].CGColor;
    self.panelCardBlurView.layer.borderColor = separatorBorderColor.CGColor;
    self.toastBlurView.layer.borderColor = borderColor.CGColor;
}

#pragma mark - Hit Testing & Floating Button Layout

- (BOOL)shouldCaptureHitAtWindowPoint:(CGPoint)point {
    if (self.panelVisible || self.presentedViewController != nil) {
        return YES;
    }
    if (!self.floatingButtonContainer.hidden && self.floatingButtonContainer.alpha > 0.01) {
        return CGRectContainsPoint(self.floatingButtonContainer.frame, point);
    }
    return NO;
}

- (CGRect)safeFloatingFrameBounds {
    UIEdgeInsets insets = self.view.safeAreaInsets;
    CGSize size = self.view.bounds.size;
    CGFloat minX = insets.left + kEdgeMargin;
    CGFloat maxX = std::max(minX, size.width - insets.right - kEdgeMargin - kButtonSize);
    CGFloat minY = insets.top + kEdgeMargin;
    CGFloat maxY = std::max(minY, size.height - insets.bottom - kEdgeMargin - kButtonSize);
    return CGRectMake(minX, minY, maxX - minX, maxY - minY);
}

- (void)layoutFloatingButtonFromSavedPosition {
    if (self.view.bounds.size.width <= 0.0 || self.view.bounds.size.height <= 0.0) return;

    spatial::ButtonEdge edge = spatial::ButtonEdge::Right;
    float normY = 0.42f;
    spatial::SpatialConfig::GetButtonPosition(&edge, &normY);

    CGRect track = [self safeFloatingFrameBounds];
    CGFloat x = (edge == spatial::ButtonEdge::Left) ? CGRectGetMinX(track) : CGRectGetMaxX(track);
    CGFloat y = CGRectGetMinY(track) + static_cast<CGFloat>(normY) * CGRectGetHeight(track);
    self.floatingButtonContainer.frame = CGRectMake(x, y, kButtonSize, kButtonSize);
}

- (void)scheduleIdleDim {
    self.dimToken += 1;
    NSUInteger token = self.dimToken;
    __weak SpatialOverlayController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SpatialOverlayController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.dimToken != token) return;
        if (strongSelf.panelVisible || strongSelf.isDraggingButton || strongSelf.floatingButtonContainer.hidden) return;
        [UIView animateWithDuration:0.35 animations:^{
            strongSelf.floatingButtonContainer.alpha = 0.38;
        }];
    });
}

- (void)wakeFloatingButton {
    self.dimToken += 1;
    if (!self.floatingButtonContainer.hidden) {
        [UIView animateWithDuration:0.15 animations:^{
            self.floatingButtonContainer.alpha = 0.96;
        }];
    }
    [self scheduleIdleDim];
}

- (void)applyFloatingButtonVisibilityAnimated:(BOOL)animated {
    BOOL shouldShow = spatial::SpatialConfig::IsFloatingButtonVisible();
    BOOL currentlyShown = !self.floatingButtonContainer.hidden;
    if (shouldShow == currentlyShown && (!shouldShow || self.floatingButtonContainer.alpha > 0.01)) {
        return;
    }
    if (shouldShow) {
        self.floatingButtonContainer.hidden = NO;
        [self layoutFloatingButtonFromSavedPosition];
        if (animated) {
            self.floatingButtonContainer.alpha = 0.0;
            self.floatingButtonContainer.transform = CGAffineTransformMakeScale(0.75, 0.75);
            [UIView animateWithDuration:0.25
                                  delay:0.0
                 usingSpringWithDamping:0.75
                  initialSpringVelocity:0.5
                                options:UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                self.floatingButtonContainer.alpha = 0.96;
                self.floatingButtonContainer.transform = CGAffineTransformIdentity;
            } completion:^(__unused BOOL finished) {
                [self scheduleIdleDim];
            }];
        } else {
            self.floatingButtonContainer.alpha = 0.96;
            self.floatingButtonContainer.transform = CGAffineTransformIdentity;
            [self scheduleIdleDim];
        }
    } else {
        if (animated && !self.floatingButtonContainer.hidden) {
            [UIView animateWithDuration:0.18 animations:^{
                self.floatingButtonContainer.alpha = 0.0;
                self.floatingButtonContainer.transform = CGAffineTransformMakeScale(0.75, 0.75);
            } completion:^(__unused BOOL finished) {
                if (!spatial::SpatialConfig::IsFloatingButtonVisible()) {
                    self.floatingButtonContainer.hidden = YES;
                    self.floatingButtonContainer.transform = CGAffineTransformIdentity;
                }
            }];
        } else {
            self.floatingButtonContainer.hidden = YES;
            self.floatingButtonContainer.alpha = 0.0;
        }
    }
}

#pragma mark - State Formatting & Refresh

- (NSString *)formatBypassStateText:(BOOL)enabled snapshot:(const spatial::RouteSnapshot &)snap {
    if (!enabled) {
        return @"Bypassed (Disabled)";
    }
    if (snap.routeEligible) {
        return @"Active";
    }
    switch (snap.bypassReason) {
        case spatial::BypassReason::VoiceOrVideoCall:
            return @"Bypassed (Voice/Video Call)";
        case spatial::BypassReason::BuiltInSpeaker:
            return @"Bypassed (Built-in Speaker)";
        case spatial::BypassReason::BuiltInReceiver:
            return @"Bypassed (Receiver)";
        case spatial::BypassReason::CarPlay:
            return @"Bypassed (CarPlay)";
        case spatial::BypassReason::AirPlay:
            return @"Bypassed (AirPlay)";
        case spatial::BypassReason::HDMI:
            return @"Bypassed (HDMI)";
        case spatial::BypassReason::BluetoothHFP:
            return @"Bypassed (Bluetooth HFP)";
        case spatial::BypassReason::NoOutputRoute:
            return @"Bypassed (No Output)";
        case spatial::BypassReason::UnsupportedOutput:
        case spatial::BypassReason::None:
        default:
            return @"Bypassed (Unsupported Output)";
    }
}

- (NSString *)formatPipelineText {
    spatial::AudioPipelineKind kind = spatial::AudioPipelineKind::None;
    bool streaming = false;
    spatial::PipelineCoordinator::GetStatus(&kind, &streaming);

    NSString *name = nil;
    switch (kind) {
        case spatial::AudioPipelineKind::AudioUnit:
            name = @"AudioUnit / AVAudioEngine";
            break;
        case spatial::AudioPipelineKind::AudioQueue:
            name = @"AudioQueue";
            break;
        case spatial::AudioPipelineKind::AVPlayer:
            name = @"AVPlayer (Tap)";
            break;
        case spatial::AudioPipelineKind::SampleBufferRenderer:
            name = @"SampleBufferRenderer";
            break;
        case spatial::AudioPipelineKind::AudioUnitBridge:
            name = @"SampleBuffer -> AudioUnit Bridge";
            break;
        case spatial::AudioPipelineKind::None:
        default:
            return @"Idle (None)";
    }
    return streaming ? [name stringByAppendingString:@" • Streaming"] : [name stringByAppendingString:@" • Idle"];
}

- (NSString *)formatSampleRateText:(double)sampleRate {
    long rounded = std::lround(sampleRate);
    if (rounded == 48000) return @"48,000 Hz";
    if (rounded == 44100) return @"44,100 Hz";
    if (rounded <= 0) return @"Unknown";
    return [NSString stringWithFormat:@"%ld Hz", rounded];
}

- (void)refreshTuningLabelsOnly {
    const float mix = spatial::SpatialConfig::SpatialMix();
    const float gainDb = spatial::SpatialConfig::OutputGainDb();
    const float width = spatial::SpatialConfig::SpatialWidth();

    self.mixValueLabel.text = [NSString stringWithFormat:@"%ld%%", std::lround(mix * 100.0f)];
    if (gainDb > 0.05f) {
        self.gainValueLabel.text = [NSString stringWithFormat:@"+%.1f dB", gainDb];
    } else if (std::fabs(gainDb) <= 0.05f) {
        self.gainValueLabel.text = @"0.0 dB";
    } else {
        self.gainValueLabel.text = [NSString stringWithFormat:@"%.1f dB", gainDb];
    }
    self.widthValueLabel.text = [NSString stringWithFormat:@"%ld%%", std::lround(width * 100.0f)];
}

- (void)refreshEQControlsOnly {
    const bool eqEnabled = spatial::EQSettingsStore::IsEQEnabled();
    if (self.eqEnableSwitch.isOn != (eqEnabled ? YES : NO)) {
        [self.eqEnableSwitch setOn:(eqEnabled ? YES : NO) animated:self.panelVisible];
    }

    const bool autoPreamp = spatial::EQSettingsStore::IsAutoPreampEnabled();
    const float effPreamp = spatial::EQSettingsStore::EffectivePreampDb();
    if (effPreamp > 0.05f) {
        self.eqPreampValueLabel.text = [NSString stringWithFormat:@"+%.1f dB", effPreamp];
    } else if (std::fabs(effPreamp) <= 0.05f) {
        self.eqPreampValueLabel.text = @"0.0 dB";
    } else {
        self.eqPreampValueLabel.text = [NSString stringWithFormat:@"%.1f dB", effPreamp];
    }

    self.eqAutoPreampButton.backgroundColor = autoPreamp ? [UIColor systemGreenColor] : [UIColor tertiarySystemFillColor];
    [self.eqAutoPreampButton setTitleColor:(autoPreamp ? [UIColor whiteColor] : [UIColor labelColor])
                                  forState:UIControlStateNormal];

    if (!self.eqPreampSlider.isTracking && std::fabs(self.eqPreampSlider.value - effPreamp) > 1e-2f) {
        self.eqPreampSlider.value = effPreamp;
    }
    self.eqPreampSlider.alpha = autoPreamp ? 0.55 : 1.0;

    const int currentPreset = spatial::EQSettingsStore::CurrentPresetIndex();
    for (UIButton *btn in self.eqPresetButtons) {
        BOOL selected = (static_cast<int>(btn.tag) == currentPreset);
        btn.backgroundColor = selected ? [UIColor systemBlueColor] : [UIColor tertiarySystemFillColor];
        [btn setTitleColor:(selected ? [UIColor whiteColor] : [UIColor labelColor])
                  forState:UIControlStateNormal];
    }
    BOOL isCustom = (currentPreset < 0);
    self.eqCustomPresetButton.backgroundColor = isCustom ? [UIColor systemBlueColor] : [UIColor tertiarySystemFillColor];
    [self.eqCustomPresetButton setTitleColor:(isCustom ? [UIColor whiteColor] : [UIColor secondaryLabelColor])
                                    forState:UIControlStateNormal];

    for (int i = 0; i < spatial::kEQBandCount && i < static_cast<int>(self.eqBandSliders.count); ++i) {
        const float gain = spatial::EQSettingsStore::BandGainDb(i);
        SpatialEQVerticalSlider *sl = self.eqBandSliders[static_cast<NSUInteger>(i)];
        if (!sl.isTracking) {
            [sl setValue:gain];
        }
        UILabel *lbl = self.eqBandValueLabels[static_cast<NSUInteger>(i)];
        if (std::fabs(gain) < 0.05f) {
            lbl.text = @"0";
            lbl.textColor = [UIColor secondaryLabelColor];
        } else if (gain > 0.0f) {
            lbl.text = [NSString stringWithFormat:@"+%.1f", gain];
            lbl.textColor = [UIColor systemGreenColor];
        } else {
            lbl.text = [NSString stringWithFormat:@"%.1f", gain];
            lbl.textColor = [UIColor systemBlueColor];
        }
    }
}

- (void)refreshAllState {
    const bool enabled = spatial::SpatialConfig::IsEnabled();
    const bool eqEnabled = spatial::EQSettingsStore::IsEQEnabled();
    const bool anyDspEnabled = enabled || eqEnabled;
    const spatial::SpatialMode mode = spatial::SpatialConfig::CurrentMode();
    const spatial::HrirSource hrirSrc = spatial::SpatialConfig::ActiveHrirSource();
    const spatial::HookSelectionMode hookMode = spatial::SpatialConfig::HookMode();
    const spatial::RouteSnapshot snap = spatial::RouteMonitor::GetSnapshot();
    const bool active = anyDspEnabled && snap.routeEligible;

    // 1. Floating button dot color
    if (!anyDspEnabled) {
        self.statusDotView.backgroundColor = [UIColor systemGrayColor];
    } else if (active) {
        self.statusDotView.backgroundColor = [UIColor systemGreenColor];
    } else {
        self.statusDotView.backgroundColor = [UIColor systemOrangeColor];
    }

    // 1b. Floating button hide/show footer button label
    BOOL btnVisible = spatial::SpatialConfig::IsFloatingButtonVisible() ? YES : NO;
    [self.floatingVisibilityButton setTitle:(btnVisible ? @"Hide Floating Button" : @"Show Floating Button")
                                   forState:UIControlStateNormal];

    // 2. Enable & HRIR profile / mode controls
    if (self.enableSwitch.isOn != (enabled ? YES : NO)) {
        [self.enableSwitch setOn:(enabled ? YES : NO) animated:self.panelVisible];
    }

    NSInteger hrirIdx = (hrirSrc == spatial::HrirSource::CustomWav && spatial::HasLoadedCustomProfile()) ? 1 : 0;
    if (self.hrirSegmentedControl.selectedSegmentIndex != hrirIdx) {
        self.hrirSegmentedControl.selectedSegmentIndex = hrirIdx;
    }

    NSString *wavName = spatial::SpatialConfig::CustomWavFileName();
    if (wavName.length > 0 && spatial::HasLoadedCustomProfile()) {
        self.customWavLabel.text = [NSString stringWithFormat:@"File: %@", wavName];
    } else {
        self.customWavLabel.text = @"No custom .wav imported";
    }

    NSInteger segIdx = (mode == spatial::SpatialMode::Front) ? 1 : 0;
    if (self.modeSegmentedControl.selectedSegmentIndex != segIdx) {
        self.modeSegmentedControl.selectedSegmentIndex = segIdx;
    }
    self.modeDescriptionLabel.text = (mode == spatial::SpatialMode::Front)
        ? @"Pure 1:1 front left/right binaural HRIR without surround upmix."
        : @"14-channel surround upmix with full HeSuVi binaural room cues.";

    // 3. DSP Tuning sliders
    const float mix = spatial::SpatialConfig::SpatialMix();
    const float gainDb = spatial::SpatialConfig::OutputGainDb();
    const float width = spatial::SpatialConfig::SpatialWidth();
    if (!self.mixSlider.isTracking && std::fabs(self.mixSlider.value - mix) > 1e-3f) {
        self.mixSlider.value = mix;
    }
    if (!self.gainSlider.isTracking && std::fabs(self.gainSlider.value - gainDb) > 1e-2f) {
        self.gainSlider.value = gainDb;
    }
    if (!self.widthSlider.isTracking && std::fabs(self.widthSlider.value - width) > 1e-3f) {
        self.widthSlider.value = width;
    }
    [self refreshTuningLabelsOnly];

    // 4. Hook / Pipeline mode & switches
    NSInteger hookIdx = 0;
    if (hookMode == spatial::HookSelectionMode::ForceBridge) {
        hookIdx = 1;
    } else if (hookMode == spatial::HookSelectionMode::Custom) {
        hookIdx = 2;
    }
    if (self.hookModeSegmentedControl.selectedSegmentIndex != hookIdx) {
        self.hookModeSegmentedControl.selectedSegmentIndex = hookIdx;
    }
    const BOOL isCustomHook = (hookMode == spatial::HookSelectionMode::Custom);
    self.hookAutoHintLabel.hidden = isCustomHook;
    if (hookMode == spatial::HookSelectionMode::ForceBridge) {
        self.hookAutoHintLabel.text = @"Routes YouTube Music (SampleBufferRenderer) via low-latency RemoteIO AudioUnit on headphones; falls back automatically on Speaker/AirPlay/Calls.";
    } else {
        self.hookAutoHintLabel.text = @"Automatically locks onto the active audio pipeline.";
    }
    self.customHooksStack.hidden = !isCustomHook;
    for (UISwitch *sw in self.pipelineSwitches) {
        BOOL allowed = spatial::SpatialConfig::IsPipelineEnabledInCustom(static_cast<int>(sw.tag)) ? YES : NO;
        if (sw.isOn != allowed) {
            [sw setOn:allowed animated:NO];
        }
    }

    // 5. Header badge
    if (!anyDspEnabled) {
        self.headerBadgeLabel.text = @"OFF";
        self.headerBadgeLabel.textColor = [UIColor secondaryLabelColor];
        self.headerBadgeContainer.backgroundColor = [UIColor tertiarySystemFillColor];
    } else if (active) {
        self.headerBadgeLabel.text = @"ACTIVE";
        self.headerBadgeLabel.textColor = [UIColor systemGreenColor];
        self.headerBadgeContainer.backgroundColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.16];
    } else {
        self.headerBadgeLabel.text = @"BYPASSED";
        self.headerBadgeLabel.textColor = [UIColor systemOrangeColor];
        self.headerBadgeContainer.backgroundColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.16];
    }

    // 6. Live status labels
    self.stateValueLabel.text = [self formatBypassStateText:anyDspEnabled snapshot:snap];
    if (!anyDspEnabled) {
        self.stateValueLabel.textColor = [UIColor secondaryLabelColor];
    } else if (active) {
        self.stateValueLabel.textColor = [UIColor systemGreenColor];
    } else {
        self.stateValueLabel.textColor = [UIColor systemOrangeColor];
    }

    NSString *routeLabel = [NSString stringWithUTF8String:snap.routeLabel] ?: @"Unknown";
    NSString *portName = [NSString stringWithUTF8String:snap.portName] ?: @"";
    if (portName.length > 0 && ![portName isEqualToString:routeLabel]) {
        self.routeValueLabel.text = [NSString stringWithFormat:@"%@ (%@)", routeLabel, portName];
    } else {
        self.routeValueLabel.text = routeLabel;
    }

    self.pipelineValueLabel.text = [self formatPipelineText];
    self.sampleRateValueLabel.text = [self formatSampleRateText:snap.sampleRate];

    // 7. 10-Band EQ controls
    [self refreshEQControlsOnly];
}

#pragma mark - Panel & Toast Presentation

- (void)togglePanel {
    if (self.panelVisible) {
        [self hidePanelAnimated:YES];
    } else {
        [self showPanelAnimated:YES];
    }
}

- (void)showPanelAnimated:(BOOL)animated {
    if (self.panelVisible) return;
    self.panelVisible = YES;
    [self refreshAllState];
    [self startLiveRefreshTimer];

    self.panelBackdropView.hidden = NO;
    if (animated) {
        self.panelBackdropView.alpha = 0.0;
        self.panelCardShadowView.transform = CGAffineTransformMakeScale(0.94, 0.94);
        [UIView animateWithDuration:0.24
                              delay:0.0
             usingSpringWithDamping:0.84
              initialSpringVelocity:0.4
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.panelBackdropView.alpha = 1.0;
            self.panelCardShadowView.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        self.panelBackdropView.alpha = 1.0;
        self.panelCardShadowView.transform = CGAffineTransformIdentity;
    }
}

- (void)hidePanelAnimated:(BOOL)animated {
    if (!self.panelVisible) return;
    self.panelVisible = NO;
    [self stopLiveRefreshTimer];

    if (animated) {
        [UIView animateWithDuration:0.18 animations:^{
            self.panelBackdropView.alpha = 0.0;
            self.panelCardShadowView.transform = CGAffineTransformMakeScale(0.95, 0.95);
        } completion:^(__unused BOOL finished) {
            if (!self.panelVisible) {
                self.panelBackdropView.hidden = YES;
                self.panelCardShadowView.transform = CGAffineTransformIdentity;
            }
        }];
    } else {
        self.panelBackdropView.alpha = 0.0;
        self.panelBackdropView.hidden = YES;
    }
    [self scheduleIdleDim];
}

- (void)showToast:(NSString *)message {
    self.toastToken += 1;
    NSUInteger token = self.toastToken;
    self.toastLabel.text = message;
    self.toastBlurView.hidden = NO;

    [UIView animateWithDuration:0.18 animations:^{
        self.toastBlurView.alpha = 1.0;
    }];

    __weak SpatialOverlayController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SpatialOverlayController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.toastToken != token) return;
        [UIView animateWithDuration:0.25 animations:^{
            strongSelf.toastBlurView.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            if (strongSelf.toastToken == token) {
                strongSelf.toastBlurView.hidden = YES;
            }
        }];
    });
}

- (void)startLiveRefreshTimer {
    [self stopLiveRefreshTimer];
    __weak SpatialOverlayController *weakSelf = self;
    self.liveRefreshTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(__unused NSTimer *timer) {
        SpatialOverlayController *strongSelf = weakSelf;
        if (strongSelf && strongSelf.panelVisible) {
            [strongSelf refreshAllState];
        }
    }];
}

- (void)stopLiveRefreshTimer {
    if (self.liveRefreshTimer) {
        [self.liveRefreshTimer invalidate];
        self.liveRefreshTimer = nil;
    }
}

#pragma mark - WAV Document Picker

- (void)presentWavDocumentPicker {
    UTType *wavType = [UTType typeWithFilenameExtension:@"wav" conformingToType:UTTypeAudio];
    NSArray<UTType *> *types = wavType ? @[wavType, UTTypeAudio] : @[UTTypeAudio];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *pickedUrl = urls.firstObject;
    if (!pickedUrl) {
        [self refreshAllState];
        return;
    }

    NSString *origName = pickedUrl.lastPathComponent ?: @"custom_hrir.wav";
    NSString *destPath = spatial::SpatialConfig::CustomWavStoragePath();
    NSString *tmpPath = [destPath stringByAppendingString:@".tmp"];

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:tmpPath error:nil];

    NSError *copyErr = nil;
    if (![fm copyItemAtURL:pickedUrl toURL:[NSURL fileURLWithPath:tmpPath] error:&copyErr]) {
        [self showErrorAlertWithTitle:@"Import Failed"
                              message:(copyErr.localizedDescription ?: @"Unable to copy selected WAV file.")];
        [self refreshAllState];
        return;
    }

    std::string loadErr;
    if (spatial::LoadCustomWavProfile([tmpPath fileSystemRepresentation], loadErr)) {
        [fm removeItemAtPath:destPath error:nil];
        [fm moveItemAtPath:tmpPath toPath:destPath error:nil];
        spatial::SpatialConfig::SetCustomWavFileName(origName);
        spatial::SpatialConfig::SetActiveHrirSource(spatial::HrirSource::CustomWav);
        [self refreshAllState];
        [self showToast:[NSString stringWithFormat:@"Loaded: %@", origName]];
    } else {
        [fm removeItemAtPath:tmpPath error:nil];
        NSString *msg = [NSString stringWithUTF8String:loadErr.c_str()] ?: @"Unsupported WAV file.";
        [self showErrorAlertWithTitle:@"Unsupported WAV File" message:msg];
        [self refreshAllState];
    }
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
    [self refreshAllState];
}

- (void)showErrorAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Actions & Gestures

- (void)handleExternalStateUpdate:(NSNotification *)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self applyFloatingButtonVisibilityAnimated:YES];
        [self refreshAllState];
        [self wakeFloatingButton];
    });
}

- (void)onFloatingButtonTapped:(UITapGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateEnded) return;
    [self wakeFloatingButton];
    [self togglePanel];
}

- (void)onFloatingButtonLongPressed:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;

    spatial::SpatialConfig::ToggleEnabled();

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic prepare];
    [haptic impactOccurred];

    [self wakeFloatingButton];
    [self refreshAllState];

    [UIView animateWithDuration:0.12 animations:^{
        self.floatingButtonContainer.transform = CGAffineTransformMakeScale(1.16, 1.16);
    } completion:^(__unused BOOL finished) {
        [UIView animateWithDuration:0.22
                              delay:0.0
             usingSpringWithDamping:0.65
              initialSpringVelocity:0.6
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.floatingButtonContainer.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];

    const bool enabled = spatial::SpatialConfig::IsEnabled();
    const spatial::RouteSnapshot snap = spatial::RouteMonitor::GetSnapshot();
    if (!enabled) {
        [self showToast:@"Spatial Audio: OFF"];
    } else if (snap.routeEligible) {
        const char *modeStr = (spatial::SpatialConfig::CurrentMode() == spatial::SpatialMode::Front) ? "Front" : "Matrix";
        [self showToast:[NSString stringWithFormat:@"Spatial Audio: ON (%s)", modeStr]];
    } else {
        [self showToast:@"Spatial Audio: ON (Auto-Bypassed)"];
    }
}

- (void)onFloatingButtonPanned:(UIPanGestureRecognizer *)gr {
    CGPoint translation = [gr translationInView:self.view];
    [gr setTranslation:CGPointZero inView:self.view];

    CGRect track = [self safeFloatingFrameBounds];

    if (gr.state == UIGestureRecognizerStateBegan) {
        self.isDraggingButton = YES;
        [self wakeFloatingButton];
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        CGRect f = self.floatingButtonContainer.frame;
        f.origin.x = std::max(CGRectGetMinX(track), std::min(CGRectGetMaxX(track), f.origin.x + translation.x));
        f.origin.y = std::max(CGRectGetMinY(track), std::min(CGRectGetMaxY(track), f.origin.y + translation.y));
        self.floatingButtonContainer.frame = f;
        [self wakeFloatingButton];
    } else if (gr.state == UIGestureRecognizerStateEnded ||
               gr.state == UIGestureRecognizerStateCancelled ||
               gr.state == UIGestureRecognizerStateFailed) {
        self.isDraggingButton = NO;
        CGRect f = self.floatingButtonContainer.frame;
        CGFloat midX = CGRectGetMidX(f);
        CGFloat trackMidX = CGRectGetMidX(track) + kButtonSize * 0.5;
        spatial::ButtonEdge edge = (midX < trackMidX) ? spatial::ButtonEdge::Left : spatial::ButtonEdge::Right;

        CGFloat targetX = (edge == spatial::ButtonEdge::Left) ? CGRectGetMinX(track) : CGRectGetMaxX(track);
        CGFloat targetY = std::max(CGRectGetMinY(track), std::min(CGRectGetMaxY(track), f.origin.y));
        float normY = (CGRectGetHeight(track) > 1.0)
            ? static_cast<float>((targetY - CGRectGetMinY(track)) / CGRectGetHeight(track))
            : 0.42f;
        spatial::SpatialConfig::SaveButtonPosition(edge, normY);

        [UIView animateWithDuration:0.32
                              delay:0.0
             usingSpringWithDamping:0.78
              initialSpringVelocity:0.4
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.floatingButtonContainer.frame = CGRectMake(targetX, targetY, kButtonSize, kButtonSize);
        } completion:^(__unused BOOL finished) {
            [self scheduleIdleDim];
        }];
    }
}

- (void)onBackdropTapped:(UITapGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateEnded) {
        [self hidePanelAnimated:YES];
    }
}

- (void)onCloseButtonTapped:(UIButton *)sender {
    (void)sender;
    [self hidePanelAnimated:YES];
}

- (void)onEnableSwitchChanged:(UISwitch *)sender {
    spatial::SpatialConfig::SetEnabled(sender.isOn);
    [self refreshAllState];
    [self wakeFloatingButton];
}

- (void)onHrirSegmentChanged:(UISegmentedControl *)sender {
    if (sender.selectedSegmentIndex == 1) {
        if (spatial::UseCustomProfile()) {
            spatial::SpatialConfig::SetActiveHrirSource(spatial::HrirSource::CustomWav);
        } else {
            NSString *savedPath = spatial::SpatialConfig::CustomWavStoragePath();
            std::string err;
            if (savedPath && spatial::LoadCustomWavProfile([savedPath fileSystemRepresentation], err)) {
                spatial::SpatialConfig::SetActiveHrirSource(spatial::HrirSource::CustomWav);
            } else {
                [self presentWavDocumentPicker];
                return;
            }
        }
    } else {
        spatial::UseBuiltInProfile();
        spatial::SpatialConfig::SetActiveHrirSource(spatial::HrirSource::BuiltIn);
    }
    [self refreshAllState];
    [self wakeFloatingButton];
}

- (void)onImportWavTapped:(UIButton *)sender {
    (void)sender;
    [self presentWavDocumentPicker];
}

- (void)onModeSegmentChanged:(UISegmentedControl *)sender {
    spatial::SpatialMode mode = (sender.selectedSegmentIndex == 1)
        ? spatial::SpatialMode::Front
        : spatial::SpatialMode::Matrix;
    spatial::SpatialConfig::SetMode(mode);
    [self refreshAllState];
    [self wakeFloatingButton];
}

- (void)onMixSliderChanged:(UISlider *)sender {
    spatial::SpatialConfig::SetSpatialMix(sender.value);
    [self refreshTuningLabelsOnly];
}

- (void)onGainSliderChanged:(UISlider *)sender {
    float snapped = std::roundf(sender.value * 2.0f) * 0.5f;
    spatial::SpatialConfig::SetOutputGainDb(snapped);
    [self refreshTuningLabelsOnly];
}

- (void)onWidthSliderChanged:(UISlider *)sender {
    spatial::SpatialConfig::SetSpatialWidth(sender.value);
    [self refreshTuningLabelsOnly];
}

- (void)onResetTuningTapped:(UIButton *)sender {
    (void)sender;
    spatial::SpatialConfig::ResetTuning();
    [self refreshAllState];
    [self showToast:@"Tuning reset to HeSuVi defaults"];
}

- (void)onHookModeChanged:(UISegmentedControl *)sender {
    spatial::HookSelectionMode mode = spatial::HookSelectionMode::Auto;
    if (sender.selectedSegmentIndex == 1) {
        mode = spatial::HookSelectionMode::ForceBridge;
    } else if (sender.selectedSegmentIndex == 2) {
        mode = spatial::HookSelectionMode::Custom;
    }
    spatial::SpatialConfig::SetHookMode(mode);
    [self refreshAllState];
}

- (void)onCustomPipelineSwitchChanged:(UISwitch *)sender {
    spatial::SpatialConfig::SetPipelineEnabledInCustom(static_cast<int>(sender.tag), sender.isOn);
    [self refreshAllState];
}

- (void)onPanelTabChanged:(UISegmentedControl *)sender {
    BOOL showEQ = (sender.selectedSegmentIndex == 1);
    self.spatialTabStack.hidden = showEQ;
    self.eqTabStack.hidden = !showEQ;
    if (showEQ) {
        [self refreshEQControlsOnly];
    }
}

- (void)onEQEnableSwitchChanged:(UISwitch *)sender {
    spatial::EQSettingsStore::SetEQEnabled(sender.isOn);
    [self refreshAllState];
    [self wakeFloatingButton];
}

- (void)onEQPresetTapped:(UIButton *)sender {
    spatial::EQSettingsStore::ApplyPreset(static_cast<int>(sender.tag));
    [self refreshEQControlsOnly];
}

- (void)onEQAutoPreampTapped:(UIButton *)sender {
    (void)sender;
    spatial::EQSettingsStore::SetAutoPreampEnabled(!spatial::EQSettingsStore::IsAutoPreampEnabled());
    [self refreshEQControlsOnly];
}

- (void)onEQResetFlatTapped:(UIButton *)sender {
    (void)sender;
    spatial::EQSettingsStore::ResetFlat();
    [self refreshEQControlsOnly];
    [self showToast:@"EQ reset to Flat"];
}

- (void)onEQPreampSliderChanged:(UISlider *)sender {
    float snapped = std::roundf(sender.value * 2.0f) * 0.5f;
    spatial::EQSettingsStore::SetPreampDb(snapped);
    [self refreshEQControlsOnly];
}

- (void)onToggleFloatingButtonTapped:(UIButton *)sender {
    (void)sender;
    const bool nowVisible = !spatial::SpatialConfig::IsFloatingButtonVisible();
    spatial::SpatialConfig::SetFloatingButtonVisible(nowVisible);
    [self refreshAllState];
    if (!nowVisible) {
        [self hidePanelAnimated:YES];
        [self showToast:@"Button hidden • 3-finger tap anywhere to open panel"];
    } else {
        [self showToast:@"Floating button shown"];
    }
}

- (void)handleThreeFingerTap {
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic prepare];
    [haptic impactOccurred];
    [self togglePanel];
}

@end

// Global coordinator living on the main thread for scene/window observation.
@interface SpatialOverlayCoordinator : NSObject
@property (nonatomic, strong) SpatialPassthroughWindow *overlayWindow;
@property (nonatomic, strong) SpatialOverlayController *overlayController;
@property (nonatomic, strong) SpatialHostGestureDelegate *hostGestureDelegate;
@end

@implementation SpatialOverlayCoordinator

+ (instancetype)shared {
    static SpatialOverlayCoordinator *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[SpatialOverlayCoordinator alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _hostGestureDelegate = [[SpatialHostGestureDelegate alloc] init];
    }
    return self;
}

- (void)startObserving {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(onLifecycleNotification:) name:UIApplicationDidFinishLaunchingNotification object:nil];
    [nc addObserver:self selector:@selector(onLifecycleNotification:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(onLifecycleNotification:) name:UISceneDidActivateNotification object:nil];
    [nc addObserver:self selector:@selector(onLifecycleNotification:) name:UIWindowDidBecomeKeyNotification object:nil];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureOverlayAttached];
    });
}

- (void)onLifecycleNotification:(NSNotification *)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureOverlayAttached];
    });
}

- (UIWindowScene *)findActiveApplicationScene {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return nil;

    UIWindowScene *fallback = nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.session.role && ![ws.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) {
            continue;
        }
        if (ws.activationState == UISceneActivationStateForegroundActive) {
            return ws;
        }
        if (ws.activationState == UISceneActivationStateForegroundInactive && !fallback) {
            fallback = ws;
        }
    }
    return fallback;
}

- (void)attachThreeFingerTapToWindow:(UIWindow *)window {
    if (!window || [window isKindOfClass:[SpatialPassthroughWindow class]]) return;
    if (objc_getAssociatedObject(window, kHostTapInstalledKey)) return;

    UITapGestureRecognizer *tap3 = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onHostThreeFingerTap:)];
    tap3.numberOfTouchesRequired = 3;
    tap3.numberOfTapsRequired = 1;
    tap3.cancelsTouchesInView = NO;
    tap3.delaysTouchesBegan = NO;
    tap3.delaysTouchesEnded = NO;
    tap3.delegate = self.hostGestureDelegate;
    [window addGestureRecognizer:tap3];

    objc_setAssociatedObject(window, kHostTapInstalledKey, tap3, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)onHostThreeFingerTap:(UITapGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateEnded) {
        [self.overlayController handleThreeFingerTap];
    }
}

- (void)ensureOverlayAttached {
    UIWindowScene *scene = [self findActiveApplicationScene];
    if (!scene) return;

    if (!self.overlayWindow || self.overlayWindow.windowScene != scene) {
        if (self.overlayWindow) {
            self.overlayWindow.hidden = YES;
        }
        SpatialOverlayController *vc = [[SpatialOverlayController alloc] init];
        SpatialPassthroughWindow *win = [[SpatialPassthroughWindow alloc] initWithWindowScene:scene];
        win.windowLevel = UIWindowLevelStatusBar + 100.0;
        win.backgroundColor = [UIColor clearColor];
        win.overlayController = vc;
        win.rootViewController = vc;
        win.hidden = NO;

        self.overlayController = vc;
        self.overlayWindow = win;
    } else if (self.overlayWindow.hidden) {
        self.overlayWindow.hidden = NO;
    }

    for (UIWindow *win in scene.windows) {
        [self attachThreeFingerTapToWindow:win];
    }
}

@end

namespace spatial {

void InstallOverlayUI() {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [[SpatialOverlayCoordinator shared] startObserving];
        });
    });
}

} // namespace spatial
