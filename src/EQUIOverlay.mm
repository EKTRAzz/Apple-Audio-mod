#include "EQUIOverlay.h"
#include "EqualizerEngine.h"
#include "PipelineCoordinator.h"
#include "RouteMonitor.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#include <algorithm>
#include <cmath>

// ============================================================================
// Custom Vertical Fader Control (0 dB center-fill, double-tap to reset)
// ============================================================================
@interface EQVerticalSlider : UIControl
@property (nonatomic, assign) float value;
@property (nonatomic, copy) void (^onValueChanged)(float value);
@end

@implementation EQVerticalSlider {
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
        _trackView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        _trackView.layer.cornerRadius = 2.0;
        _trackView.userInteractionEnabled = NO;
        [self addSubview:_trackView];

        _zeroTickView = [[UIView alloc] init];
        _zeroTickView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.38];
        _zeroTickView.layer.cornerRadius = 0.75;
        _zeroTickView.userInteractionEnabled = NO;
        [self addSubview:_zeroTickView];

        _fillView = [[UIView alloc] init];
        _fillView.backgroundColor = [UIColor colorWithRed:0.04 green:0.52 blue:1.0 alpha:1.0];
        _fillView.layer.cornerRadius = 2.0;
        _fillView.userInteractionEnabled = NO;
        [self addSubview:_fillView];

        _thumbView = [[UIView alloc] init];
        _thumbView.backgroundColor = [UIColor whiteColor];
        _thumbView.layer.cornerRadius = 8.5;
        _thumbView.layer.shadowColor = [UIColor blackColor].CGColor;
        _thumbView.layer.shadowOpacity = 0.35f;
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
    const CGFloat padY = 10.0;
    const CGFloat usableH = std::max(static_cast<CGFloat>(1.0), h - padY * 2.0);
    const CGFloat centerX = w * 0.5;
    const CGFloat centerY = padY + usableH * 0.5;

    _trackView.frame = CGRectMake(centerX - 2.0, padY, 4.0, usableH);
    _zeroTickView.frame = CGRectMake(centerX - 6.0, centerY - 0.75, 12.0, 1.5);

    const float range = spatial::kEQMaxGainDb - spatial::kEQMinGainDb;
    const float norm = (spatial::kEQMaxGainDb - _value) / range; // 0.0 at +12dB (top), 1.0 at -12dB (bottom)
    const CGFloat thumbY = padY + usableH * static_cast<CGFloat>(norm);

    const CGFloat fillTop = std::min(centerY, thumbY);
    const CGFloat fillHeight = std::fabs(thumbY - centerY);
    _fillView.frame = CGRectMake(centerX - 2.0, fillTop, 4.0, fillHeight);
    _fillView.backgroundColor = (_value >= 0.0f)
        ? [UIColor colorWithRed:0.18 green:0.82 blue:0.45 alpha:1.0]
        : [UIColor colorWithRed:0.35 green:0.75 blue:1.0 alpha:1.0];

    _thumbView.frame = CGRectMake(centerX - 8.5, thumbY - 8.5, 17.0, 17.0);
}

- (void)updateValueFromPoint:(CGPoint)pt {
    const CGFloat h = CGRectGetHeight(self.bounds);
    const CGFloat padY = 10.0;
    const CGFloat usableH = std::max(static_cast<CGFloat>(1.0), h - padY * 2.0);

    CGFloat ratio = (pt.y - padY) / usableH;
    ratio = std::max(static_cast<CGFloat>(0.0), std::min(static_cast<CGFloat>(1.0), ratio));

    const float range = spatial::kEQMaxGainDb - spatial::kEQMinGainDb;
    float raw = spatial::kEQMaxGainDb - static_cast<float>(ratio) * range;

    // Gentle magnetic snap at 0.0 dB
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

// ============================================================================
// Passthrough Overlay Window
// ============================================================================
@interface EQOverlayWindow : UIWindow
@end

@implementation EQOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (!hit || hit == self || hit == self.rootViewController.view) {
        return nil;
    }
    return hit;
}

@end

// ============================================================================
// Overlay Root View Controller (Floating Button + Modal EQ Card)
// ============================================================================
@interface EQOverlayViewController : UIViewController
- (void)togglePanel;
- (void)refreshFloatingButtonVisibility;
@end

@implementation EQOverlayViewController {
    UIButton *_floatingBtn;
    UIView *_backdropView;
    UIVisualEffectView *_panelCard;
    UILabel *_statusLabel;
    UISwitch *_spatialSwitch;
    UISwitch *_eqSwitch;
    UIScrollView *_presetScrollView;
    NSMutableArray<UIButton *> *_presetButtons;
    UIButton *_customPresetButton;
    UISlider *_preampSlider;
    UILabel *_preampValueLabel;
    UIButton *_autoPreampButton;
    NSMutableArray<EQVerticalSlider *> *_bandSliders;
    NSMutableArray<UILabel *> *_bandValueLabels;
    UIButton *_hideBtnButton;
    UILabel *_toastLabel;
    NSTimer *_statusTimer;
    BOOL _panelVisible;
    BOOL _initialButtonPosApplied;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    _presetButtons = [NSMutableArray array];
    _bandSliders = [NSMutableArray array];
    _bandValueLabels = [NSMutableArray array];

    [self buildFloatingButton];
    [self buildPanelOverlay];
    [self buildToastLabel];
    [self refreshFloatingButtonVisibility];
    [self syncControlsFromStore];
}

- (void)buildFloatingButton {
    _floatingBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _floatingBtn.frame = CGRectMake(0.0, 0.0, 44.0, 44.0);
    _floatingBtn.backgroundColor = [UIColor colorWithRed:0.10 green:0.10 blue:0.13 alpha:0.86];
    _floatingBtn.tintColor = [UIColor whiteColor];
    _floatingBtn.layer.cornerRadius = 22.0;
    _floatingBtn.layer.borderWidth = 1.0;
    _floatingBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    _floatingBtn.layer.shadowColor = [UIColor blackColor].CGColor;
    _floatingBtn.layer.shadowOpacity = 0.45f;
    _floatingBtn.layer.shadowRadius = 6.0;
    _floatingBtn.layer.shadowOffset = CGSizeMake(0.0, 3.0);

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17.0 weight:UIImageSymbolWeightSemibold];
    UIImage *icon = [UIImage systemImageNamed:@"slider.horizontal.3" withConfiguration:cfg];
    [_floatingBtn setImage:icon forState:UIControlStateNormal];

    [_floatingBtn addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleButtonPan:)];
    [_floatingBtn addGestureRecognizer:pan];

    [self.view addSubview:_floatingBtn];
}

- (void)buildToastLabel {
    _toastLabel = [[UILabel alloc] init];
    _toastLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _toastLabel.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.92];
    _toastLabel.textColor = [UIColor whiteColor];
    _toastLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    _toastLabel.textAlignment = NSTextAlignmentCenter;
    _toastLabel.numberOfLines = 2;
    _toastLabel.layer.cornerRadius = 12.0;
    _toastLabel.clipsToBounds = YES;
    _toastLabel.alpha = 0.0;
    _toastLabel.userInteractionEnabled = NO;
    [self.view addSubview:_toastLabel];

    [NSLayoutConstraint activateConstraints:@[
        [_toastLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_toastLabel.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-24.0],
        [_toastLabel.widthAnchor constraintLessThanOrEqualToAnchor:self.view.widthAnchor constant:-40.0],
        [_toastLabel.heightAnchor constraintGreaterThanOrEqualToConstant:36.0]
    ]];
}

- (void)showToast:(NSString *)message {
    _toastLabel.text = [NSString stringWithFormat:@"  %@  ", message];
    [UIView animateWithDuration:0.2 animations:^{
        self->_toastLabel.alpha = 1.0;
    } completion:^(BOOL finished) {
        (void)finished;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.3 animations:^{
                self->_toastLabel.alpha = 0.0;
            }];
        });
    }];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    if (CGRectGetWidth(safe) < 10.0 || CGRectGetHeight(safe) < 10.0) return;

    const CGFloat half = 22.0;
    const CGFloat minX = CGRectGetMinX(safe) + half + 6.0;
    const CGFloat maxX = CGRectGetMaxX(safe) - half - 6.0;
    const CGFloat minY = CGRectGetMinY(safe) + half + 6.0;
    const CGFloat maxY = CGRectGetMaxY(safe) - half - 6.0;

    if (!_initialButtonPosApplied) {
        _initialButtonPosApplied = YES;
        float savedX = 0.0f, savedY = 0.0f;
        bool hasSaved = false;
        spatial::EQSettingsStore::GetFloatingButtonPosition(savedX, savedY, hasSaved);
        if (hasSaved) {
            _floatingBtn.center = CGPointMake(
                std::max(minX, std::min(maxX, static_cast<CGFloat>(savedX))),
                std::max(minY, std::min(maxY, static_cast<CGFloat>(savedY)))
            );
        } else {
            _floatingBtn.center = CGPointMake(maxX, CGRectGetMidY(safe));
        }
    } else {
        CGPoint c = _floatingBtn.center;
        _floatingBtn.center = CGPointMake(
            std::max(minX, std::min(maxX, c.x)),
            std::max(minY, std::min(maxY, c.y))
        );
    }
}

- (void)handleButtonPan:(UIPanGestureRecognizer *)pan {
    CGPoint translation = [pan translationInView:self.view];
    [pan setTranslation:CGPointZero inView:self.view];

    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    const CGFloat half = 22.0;
    const CGFloat minX = CGRectGetMinX(safe) + half + 6.0;
    const CGFloat maxX = CGRectGetMaxX(safe) - half - 6.0;
    const CGFloat minY = CGRectGetMinY(safe) + half + 6.0;
    const CGFloat maxY = CGRectGetMaxY(safe) - half - 6.0;

    CGPoint next = CGPointMake(_floatingBtn.center.x + translation.x,
                               _floatingBtn.center.y + translation.y);
    next.x = std::max(minX, std::min(maxX, next.x));
    next.y = std::max(minY, std::min(maxY, next.y));
    _floatingBtn.center = next;

    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        spatial::EQSettingsStore::SetFloatingButtonPosition(static_cast<float>(next.x), static_cast<float>(next.y));
    }
}

- (UIView *)makeToggleCardWithTitle:(NSString *)title switchOut:(UISwitch * __strong *)switchOut {
    UIView *box = [[UIView alloc] init];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    box.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    box.layer.cornerRadius = 12.0;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    lbl.textColor = [UIColor whiteColor];

    UISwitch *sw = [[UISwitch alloc] init];
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    sw.onTintColor = [UIColor colorWithRed:0.04 green:0.52 blue:1.0 alpha:1.0];
    sw.transform = CGAffineTransformMakeScale(0.82, 0.82);

    [box addSubview:lbl];
    [box addSubview:sw];

    [NSLayoutConstraint activateConstraints:@[
        [lbl.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:12.0],
        [lbl.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
        [sw.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-8.0],
        [sw.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
        [lbl.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-4.0],
        [box.heightAnchor constraintEqualToConstant:44.0]
    ]];

    *switchOut = sw;
    return box;
}

- (void)buildPanelOverlay {
    _backdropView = [[UIView alloc] init];
    _backdropView.translatesAutoresizingMaskIntoConstraints = NO;
    _backdropView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.48];
    _backdropView.hidden = YES;
    _backdropView.alpha = 0.0;
    [self.view addSubview:_backdropView];

    [NSLayoutConstraint activateConstraints:@[
        [_backdropView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_backdropView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_backdropView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_backdropView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];

    UIView *dismissTapTarget = [[UIView alloc] init];
    dismissTapTarget.translatesAutoresizingMaskIntoConstraints = NO;
    dismissTapTarget.backgroundColor = [UIColor clearColor];
    [_backdropView addSubview:dismissTapTarget];
    [NSLayoutConstraint activateConstraints:@[
        [dismissTapTarget.topAnchor constraintEqualToAnchor:_backdropView.topAnchor],
        [dismissTapTarget.bottomAnchor constraintEqualToAnchor:_backdropView.bottomAnchor],
        [dismissTapTarget.leadingAnchor constraintEqualToAnchor:_backdropView.leadingAnchor],
        [dismissTapTarget.trailingAnchor constraintEqualToAnchor:_backdropView.trailingAnchor]
    ]];
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closePanel)];
    [dismissTapTarget addGestureRecognizer:dismissTap];

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    _panelCard = [[UIVisualEffectView alloc] initWithEffect:blur];
    _panelCard.translatesAutoresizingMaskIntoConstraints = NO;
    _panelCard.layer.cornerRadius = 22.0;
    _panelCard.clipsToBounds = YES;
    _panelCard.layer.borderWidth = 1.0;
    _panelCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    [_backdropView addSubview:_panelCard];

    NSLayoutConstraint *maxWidth = [_panelCard.widthAnchor constraintLessThanOrEqualToConstant:410.0];
    NSLayoutConstraint *prefWidth = [_panelCard.widthAnchor constraintEqualToAnchor:_backdropView.widthAnchor constant:-24.0];
    prefWidth.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [_panelCard.centerXAnchor constraintEqualToAnchor:_backdropView.safeAreaLayoutGuide.centerXAnchor],
        [_panelCard.centerYAnchor constraintEqualToAnchor:_backdropView.safeAreaLayoutGuide.centerYAnchor],
        maxWidth,
        prefWidth,
        [_panelCard.heightAnchor constraintLessThanOrEqualToAnchor:_backdropView.safeAreaLayoutGuide.heightAnchor constant:-20.0]
    ]];

    UIScrollView *cardScroll = [[UIScrollView alloc] init];
    cardScroll.translatesAutoresizingMaskIntoConstraints = NO;
    cardScroll.showsVerticalScrollIndicator = YES;
    [_panelCard.contentView addSubview:cardScroll];

    UIView *content = [[UIView alloc] init];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [cardScroll addSubview:content];

    NSLayoutConstraint *scrollHeight = [cardScroll.heightAnchor constraintEqualToAnchor:content.heightAnchor];
    scrollHeight.priority = UILayoutPriorityDefaultLow;

    [NSLayoutConstraint activateConstraints:@[
        [cardScroll.topAnchor constraintEqualToAnchor:_panelCard.contentView.topAnchor],
        [cardScroll.bottomAnchor constraintEqualToAnchor:_panelCard.contentView.bottomAnchor],
        [cardScroll.leadingAnchor constraintEqualToAnchor:_panelCard.contentView.leadingAnchor],
        [cardScroll.trailingAnchor constraintEqualToAnchor:_panelCard.contentView.trailingAnchor],
        scrollHeight,

        [content.topAnchor constraintEqualToAnchor:cardScroll.contentLayoutGuide.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:cardScroll.contentLayoutGuide.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:cardScroll.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:cardScroll.contentLayoutGuide.trailingAnchor],
        [content.widthAnchor constraintEqualToAnchor:cardScroll.frameLayoutGuide.widthAnchor]
    ]];

    // 1. Header
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = @"Spatial + 10-Band EQ";
    titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
    titleLabel.textColor = [UIColor whiteColor];

    _statusLabel = [[UILabel alloc] init];
    _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _statusLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    _statusLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    _statusLabel.text = @"Status: Ready";

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [closeBtn setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    closeBtn.tintColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    [closeBtn addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];

    [content addSubview:titleLabel];
    [content addSubview:_statusLabel];
    [content addSubview:closeBtn];

    // 2. Master Switches
    UIView *spatialCard = [self makeToggleCardWithTitle:@"Spatial" switchOut:&_spatialSwitch];
    UIView *eqCard = [self makeToggleCardWithTitle:@"EQ" switchOut:&_eqSwitch];
    [_spatialSwitch addTarget:self action:@selector(onSpatialSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    [_eqSwitch addTarget:self action:@selector(onEQSwitchChanged:) forControlEvents:UIControlEventValueChanged];

    UIStackView *switchStack = [[UIStackView alloc] initWithArrangedSubviews:@[spatialCard, eqCard]];
    switchStack.translatesAutoresizingMaskIntoConstraints = NO;
    switchStack.axis = UILayoutConstraintAxisHorizontal;
    switchStack.distribution = UIStackViewDistributionFillEqually;
    switchStack.spacing = 10.0;
    [content addSubview:switchStack];

    // 3. Preset Pills
    _presetScrollView = [[UIScrollView alloc] init];
    _presetScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _presetScrollView.showsHorizontalScrollIndicator = NO;
    [content addSubview:_presetScrollView];

    UIStackView *presetStack = [[UIStackView alloc] init];
    presetStack.translatesAutoresizingMaskIntoConstraints = NO;
    presetStack.axis = UILayoutConstraintAxisHorizontal;
    presetStack.spacing = 7.0;
    [_presetScrollView addSubview:presetStack];

    [NSLayoutConstraint activateConstraints:@[
        [presetStack.topAnchor constraintEqualToAnchor:_presetScrollView.contentLayoutGuide.topAnchor],
        [presetStack.bottomAnchor constraintEqualToAnchor:_presetScrollView.contentLayoutGuide.bottomAnchor],
        [presetStack.leadingAnchor constraintEqualToAnchor:_presetScrollView.contentLayoutGuide.leadingAnchor],
        [presetStack.trailingAnchor constraintEqualToAnchor:_presetScrollView.contentLayoutGuide.trailingAnchor],
        [presetStack.heightAnchor constraintEqualToAnchor:_presetScrollView.frameLayoutGuide.heightAnchor]
    ]];

    const int presetCount = spatial::GetEQPresetCount();
    const spatial::EQPreset *presets = spatial::GetEQPresets();
    for (int i = 0; i < presetCount; ++i) {
        UIButton *pill = [self makePresetButtonWithTitle:[NSString stringWithUTF8String:presets[i].name] tag:i];
        [pill addTarget:self action:@selector(onPresetTapped:) forControlEvents:UIControlEventTouchUpInside];
        [presetStack addArrangedSubview:pill];
        [_presetButtons addObject:pill];
    }
    _customPresetButton = [self makePresetButtonWithTitle:@"Custom" tag:-1];
    _customPresetButton.userInteractionEnabled = NO;
    [presetStack addArrangedSubview:_customPresetButton];

    // 4. Preamp Row
    UILabel *preampTitle = [[UILabel alloc] init];
    preampTitle.translatesAutoresizingMaskIntoConstraints = NO;
    preampTitle.text = @"Preamp";
    preampTitle.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    preampTitle.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];

    _preampSlider = [[UISlider alloc] init];
    _preampSlider.translatesAutoresizingMaskIntoConstraints = NO;
    _preampSlider.minimumValue = spatial::kEQMinGainDb;
    _preampSlider.maximumValue = spatial::kEQMaxGainDb;
    _preampSlider.minimumTrackTintColor = [UIColor colorWithRed:0.04 green:0.52 blue:1.0 alpha:1.0];
    _preampSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    [_preampSlider addTarget:self action:@selector(onPreampChanged:) forControlEvents:UIControlEventValueChanged];

    _preampValueLabel = [[UILabel alloc] init];
    _preampValueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _preampValueLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightMedium];
    _preampValueLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
    _preampValueLabel.textAlignment = NSTextAlignmentRight;

    _autoPreampButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _autoPreampButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_autoPreampButton setTitle:@"Auto" forState:UIControlStateNormal];
    _autoPreampButton.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
    [_autoPreampButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _autoPreampButton.layer.cornerRadius = 11.0;
    [_autoPreampButton addTarget:self action:@selector(onAutoPreampTapped:) forControlEvents:UIControlEventTouchUpInside];

    [content addSubview:preampTitle];
    [content addSubview:_preampSlider];
    [content addSubview:_preampValueLabel];
    [content addSubview:_autoPreampButton];

    // 5. 10-Band Vertical Faders
    UIView *faderBg = [[UIView alloc] init];
    faderBg.translatesAutoresizingMaskIntoConstraints = NO;
    faderBg.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.24];
    faderBg.layer.cornerRadius = 14.0;
    [content addSubview:faderBg];

    UIStackView *bandStack = [[UIStackView alloc] init];
    bandStack.translatesAutoresizingMaskIntoConstraints = NO;
    bandStack.axis = UILayoutConstraintAxisHorizontal;
    bandStack.distribution = UIStackViewDistributionFillEqually;
    bandStack.spacing = 2.0;
    [faderBg addSubview:bandStack];

    __weak EQOverlayViewController *weakSelf = self;
    for (int i = 0; i < spatial::kEQBandCount; ++i) {
        UIStackView *col = [[UIStackView alloc] init];
        col.axis = UILayoutConstraintAxisVertical;
        col.alignment = UIStackViewAlignmentFill;
        col.spacing = 4.0;

        UILabel *valLbl = [[UILabel alloc] init];
        valLbl.font = [UIFont monospacedDigitSystemFontOfSize:9.5 weight:UIFontWeightMedium];
        valLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
        valLbl.textAlignment = NSTextAlignmentCenter;
        valLbl.adjustsFontSizeToFitWidth = YES;
        valLbl.minimumScaleFactor = 0.75;
        valLbl.text = @"0.0";

        EQVerticalSlider *slider = [[EQVerticalSlider alloc] init];
        const int bandIdx = i;
        slider.onValueChanged = ^(float val) {
            EQOverlayViewController *strongSelf = weakSelf;
            if (!strongSelf) return;
            spatial::EQSettingsStore::SetBandGainDb(bandIdx, val);
            [strongSelf updateBandLabelAtIndex:bandIdx value:val];
            [strongSelf syncPreampControls];
            [strongSelf updatePresetButtonStyles];
        };

        UILabel *freqLbl = [[UILabel alloc] init];
        freqLbl.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightBold];
        freqLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
        freqLbl.textAlignment = NSTextAlignmentCenter;
        freqLbl.text = [NSString stringWithUTF8String:spatial::kEQBandLabels[i]];

        [col addArrangedSubview:valLbl];
        [col addArrangedSubview:slider];
        [col addArrangedSubview:freqLbl];

        [slider.heightAnchor constraintEqualToConstant:164.0].active = YES;
        [bandStack addArrangedSubview:col];

        [_bandValueLabels addObject:valLbl];
        [_bandSliders addObject:slider];
    }

    [NSLayoutConstraint activateConstraints:@[
        [bandStack.topAnchor constraintEqualToAnchor:faderBg.topAnchor constant:10.0],
        [bandStack.bottomAnchor constraintEqualToAnchor:faderBg.bottomAnchor constant:-10.0],
        [bandStack.leadingAnchor constraintEqualToAnchor:faderBg.leadingAnchor constant:6.0],
        [bandStack.trailingAnchor constraintEqualToAnchor:faderBg.trailingAnchor constant:-6.0]
    ]];

    // 6. Footer Actions & Hint
    UIButton *resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    resetBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [resetBtn setTitle:@"Reset Flat" forState:UIControlStateNormal];
    resetBtn.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    [resetBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    resetBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    resetBtn.layer.cornerRadius = 10.0;
    [resetBtn addTarget:self action:@selector(onResetTapped:) forControlEvents:UIControlEventTouchUpInside];

    _hideBtnButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _hideBtnButton.translatesAutoresizingMaskIntoConstraints = NO;
    _hideBtnButton.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    [_hideBtnButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _hideBtnButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    _hideBtnButton.layer.cornerRadius = 10.0;
    [_hideBtnButton addTarget:self action:@selector(onToggleHideFloatingTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *footerStack = [[UIStackView alloc] initWithArrangedSubviews:@[resetBtn, _hideBtnButton]];
    footerStack.translatesAutoresizingMaskIntoConstraints = NO;
    footerStack.axis = UILayoutConstraintAxisHorizontal;
    footerStack.distribution = UIStackViewDistributionFillEqually;
    footerStack.spacing = 10.0;
    [content addSubview:footerStack];

    UILabel *hintLabel = [[UILabel alloc] init];
    hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    hintLabel.text = @"Tip: 3-finger tap anywhere to toggle EQ • Double-tap slider to zero";
    hintLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightRegular];
    hintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    hintLabel.textAlignment = NSTextAlignmentCenter;
    hintLabel.adjustsFontSizeToFitWidth = YES;
    hintLabel.minimumScaleFactor = 0.8;
    [content addSubview:hintLabel];

    [NSLayoutConstraint activateConstraints:@[
        [titleLabel.topAnchor constraintEqualToAnchor:content.topAnchor constant:16.0],
        [titleLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [closeBtn.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor constant:6.0],
        [closeBtn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-14.0],
        [closeBtn.widthAnchor constraintEqualToConstant:30.0],
        [closeBtn.heightAnchor constraintEqualToConstant:30.0],

        [_statusLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2.0],
        [_statusLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [_statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:closeBtn.leadingAnchor constant:-8.0],

        [switchStack.topAnchor constraintEqualToAnchor:_statusLabel.bottomAnchor constant:12.0],
        [switchStack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [switchStack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],

        [_presetScrollView.topAnchor constraintEqualToAnchor:switchStack.bottomAnchor constant:12.0],
        [_presetScrollView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [_presetScrollView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],
        [_presetScrollView.heightAnchor constraintEqualToConstant:30.0],

        [preampTitle.topAnchor constraintEqualToAnchor:_presetScrollView.bottomAnchor constant:12.0],
        [preampTitle.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [preampTitle.widthAnchor constraintEqualToConstant:52.0],

        [_autoPreampButton.centerYAnchor constraintEqualToAnchor:preampTitle.centerYAnchor],
        [_autoPreampButton.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],
        [_autoPreampButton.widthAnchor constraintEqualToConstant:44.0],
        [_autoPreampButton.heightAnchor constraintEqualToConstant:22.0],

        [_preampValueLabel.centerYAnchor constraintEqualToAnchor:preampTitle.centerYAnchor],
        [_preampValueLabel.trailingAnchor constraintEqualToAnchor:_autoPreampButton.leadingAnchor constant:-6.0],
        [_preampValueLabel.widthAnchor constraintEqualToConstant:54.0],

        [_preampSlider.centerYAnchor constraintEqualToAnchor:preampTitle.centerYAnchor],
        [_preampSlider.leadingAnchor constraintEqualToAnchor:preampTitle.trailingAnchor constant:6.0],
        [_preampSlider.trailingAnchor constraintEqualToAnchor:_preampValueLabel.leadingAnchor constant:-6.0],

        [faderBg.topAnchor constraintEqualToAnchor:preampTitle.bottomAnchor constant:12.0],
        [faderBg.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:14.0],
        [faderBg.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-14.0],

        [footerStack.topAnchor constraintEqualToAnchor:faderBg.bottomAnchor constant:12.0],
        [footerStack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [footerStack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],
        [footerStack.heightAnchor constraintEqualToConstant:36.0],

        [hintLabel.topAnchor constraintEqualToAnchor:footerStack.bottomAnchor constant:8.0],
        [hintLabel.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:16.0],
        [hintLabel.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-16.0],
        [hintLabel.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-14.0]
    ]];
}

- (UIButton *)makePresetButtonWithTitle:(NSString *)title tag:(NSInteger)tag {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.tag = tag;
    [btn setTitle:[NSString stringWithFormat:@"  %@  ", title] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.layer.cornerRadius = 15.0;
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    return btn;
}

- (void)updateBandLabelAtIndex:(int)idx value:(float)val {
    if (idx < 0 || idx >= static_cast<int>(_bandValueLabels.count)) return;
    UILabel *lbl = _bandValueLabels[static_cast<NSUInteger>(idx)];
    if (std::fabs(val) < 0.05f) {
        lbl.text = @"0.0";
        lbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    } else if (val > 0.0f) {
        lbl.text = [NSString stringWithFormat:@"+%.1f", val];
        lbl.textColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.55 alpha:1.0];
    } else {
        lbl.text = [NSString stringWithFormat:@"%.1f", val];
        lbl.textColor = [UIColor colorWithRed:0.45 green:0.80 blue:1.0 alpha:1.0];
    }
}

- (void)updatePreampLabel:(float)val {
    if (std::fabs(val) < 0.05f) {
        _preampValueLabel.text = @"0.0 dB";
    } else {
        _preampValueLabel.text = [NSString stringWithFormat:@"%+.1f dB", val];
    }
}

- (void)updatePresetButtonStyles {
    const int active = spatial::EQSettingsStore::CurrentPresetIndex();
    UIColor *activeColor = [UIColor colorWithRed:0.04 green:0.52 blue:1.0 alpha:1.0];
    UIColor *idleColor = [UIColor colorWithWhite:1.0 alpha:0.10];

    for (UIButton *btn in _presetButtons) {
        btn.backgroundColor = (btn.tag == active) ? activeColor : idleColor;
    }
    _customPresetButton.backgroundColor = (active < 0) ? activeColor : idleColor;
}

- (void)syncPreampControls {
    const bool autoPre = spatial::EQSettingsStore::IsAutoPreampEnabled();
    const float effPreamp = spatial::EQSettingsStore::EffectivePreampDb();
    _preampSlider.value = effPreamp;
    [self updatePreampLabel:effPreamp];
    _autoPreampButton.backgroundColor = autoPre
        ? [UIColor colorWithRed:0.04 green:0.52 blue:1.0 alpha:1.0]
        : [UIColor colorWithWhite:1.0 alpha:0.12];
}

- (void)syncControlsFromStore {
    _spatialSwitch.on = spatial::EQSettingsStore::IsSpatialEnabled();
    _eqSwitch.on = spatial::EQSettingsStore::IsEQEnabled();

    [self syncPreampControls];

    for (int i = 0; i < spatial::kEQBandCount; ++i) {
        const float g = spatial::EQSettingsStore::BandGainDb(i);
        _bandSliders[static_cast<NSUInteger>(i)].value = g;
        [self updateBandLabelAtIndex:i value:g];
    }

    [self updatePresetButtonStyles];

    const bool btnHidden = spatial::EQSettingsStore::IsFloatingButtonHidden();
    [_hideBtnButton setTitle:(btnHidden ? @"Show Floating Icon" : @"Hide Floating Icon") forState:UIControlStateNormal];
    [self refreshStatusLabel];
}

- (void)refreshStatusLabel {
    const bool routeOk = spatial::RouteMonitor::ShouldProcessAudio();
    const char *routeName = spatial::RouteMonitor::CurrentRouteLabel();
    const double sr = spatial::RouteMonitor::CurrentSampleRate();

    const char *pipeName = "Idle";
    switch (spatial::PipelineCoordinator::ActivePipeline()) {
        case spatial::AudioPipelineKind::AudioUnit:  pipeName = "AudioUnit"; break;
        case spatial::AudioPipelineKind::AudioQueue: pipeName = "AudioQueue"; break;
        case spatial::AudioPipelineKind::AVPlayer:   pipeName = "AVPlayer"; break;
        case spatial::AudioPipelineKind::None:       pipeName = "Idle"; break;
    }

    if (routeOk) {
        _statusLabel.text = [NSString stringWithFormat:@"Active • %s • %.1f kHz • %s",
                             routeName, sr / 1000.0, pipeName];
        _statusLabel.textColor = [UIColor colorWithRed:0.35 green:0.90 blue:0.55 alpha:1.0];
    } else {
        _statusLabel.text = [NSString stringWithFormat:@"Bypassed • %s", routeName];
        _statusLabel.textColor = [UIColor colorWithRed:1.0 green:0.75 blue:0.30 alpha:1.0];
    }
}

- (void)refreshFloatingButtonVisibility {
    const bool hidden = spatial::EQSettingsStore::IsFloatingButtonHidden();
    _floatingBtn.hidden = (hidden || _panelVisible);
}

- (void)togglePanel {
    if (_panelVisible) {
        [self closePanel];
    } else {
        [self openPanel];
    }
}

- (void)openPanel {
    if (_panelVisible) return;
    _panelVisible = YES;
    spatial::RouteMonitor::RefreshNow();
    [self syncControlsFromStore];
    [self refreshFloatingButtonVisibility];

    _backdropView.hidden = NO;
    _panelCard.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.20 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_backdropView.alpha = 1.0;
        self->_panelCard.transform = CGAffineTransformIdentity;
    } completion:nil];

    [_statusTimer invalidate];
    __weak EQOverlayViewController *weakSelf = self;
    _statusTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
        (void)timer;
        [weakSelf refreshStatusLabel];
    }];
}

- (void)closePanel {
    if (!_panelVisible) return;
    _panelVisible = NO;
    [_statusTimer invalidate];
    _statusTimer = nil;

    [UIView animateWithDuration:0.16 delay:0.0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self->_backdropView.alpha = 0.0;
        self->_panelCard.transform = CGAffineTransformMakeScale(0.95, 0.95);
    } completion:^(BOOL finished) {
        (void)finished;
        self->_backdropView.hidden = YES;
        self->_panelCard.transform = CGAffineTransformIdentity;
        [self refreshFloatingButtonVisibility];
    }];
}

- (void)onSpatialSwitchChanged:(UISwitch *)sender {
    spatial::EQSettingsStore::SetSpatialEnabled(sender.isOn);
}

- (void)onEQSwitchChanged:(UISwitch *)sender {
    spatial::EQSettingsStore::SetEQEnabled(sender.isOn);
}

- (void)onPresetTapped:(UIButton *)sender {
    spatial::EQSettingsStore::ApplyPreset(static_cast<int>(sender.tag));
    [self syncControlsFromStore];
}

- (void)onPreampChanged:(UISlider *)sender {
    float val = std::round(sender.value * 10.0f) / 10.0f;
    if (std::fabs(val) < 0.25f) {
        val = 0.0f;
        sender.value = 0.0f;
    }
    spatial::EQSettingsStore::SetPreampDb(val);
    [self syncPreampControls];
    [self updatePresetButtonStyles];
}

- (void)onAutoPreampTapped:(UIButton *)sender {
    (void)sender;
    const bool nextAuto = !spatial::EQSettingsStore::IsAutoPreampEnabled();
    spatial::EQSettingsStore::SetAutoPreampEnabled(nextAuto);
    [self syncPreampControls];
}

- (void)onResetTapped:(UIButton *)sender {
    (void)sender;
    spatial::EQSettingsStore::ResetFlat();
    [self syncControlsFromStore];
}

- (void)onToggleHideFloatingTapped:(UIButton *)sender {
    (void)sender;
    const bool nextHidden = !spatial::EQSettingsStore::IsFloatingButtonHidden();
    spatial::EQSettingsStore::SetFloatingButtonHidden(nextHidden);
    [self syncControlsFromStore];
    if (nextHidden) {
        [self showToast:@"Floating icon hidden. 3-finger tap anywhere to reopen EQ."];
    }
}

@end

// ============================================================================
// Global Overlay Manager & Scene/Window Hooks
// ============================================================================
static EQOverlayWindow *gOverlayWindow = nil;
static EQOverlayViewController *gOverlayVC = nil;
static char kThreeFingerTapKey = 0;

@interface EQTapProxy : NSObject
+ (instancetype)shared;
- (void)handleThreeFingerTap:(UITapGestureRecognizer *)tap;
@end

@implementation EQTapProxy
+ (instancetype)shared {
    static EQTapProxy *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[EQTapProxy alloc] init];
    });
    return instance;
}

- (void)handleThreeFingerTap:(UITapGestureRecognizer *)tap {
    if (tap.state == UIGestureRecognizerStateEnded && gOverlayVC) {
        [gOverlayVC togglePanel];
    }
}
@end

namespace spatial {
namespace {
UIWindowScene *FindBestWindowScene() {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return nil;

    UIWindowScene *fallback = nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = static_cast<UIWindowScene *>(scene);
        if (ws.activationState == UISceneActivationStateForegroundActive) {
            return ws;
        }
        if (!fallback) {
            fallback = ws;
        }
    }
    return fallback;
}

void AttachThreeFingerTapToSceneWindows(UIWindowScene *scene) {
    if (!scene) return;
    for (UIWindow *win in scene.windows) {
        if (win == gOverlayWindow || [win isKindOfClass:[EQOverlayWindow class]]) continue;
        if (objc_getAssociatedObject(win, &kThreeFingerTapKey) != nil) continue;

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:[EQTapProxy shared]
                                                                              action:@selector(handleThreeFingerTap:)];
        tap.numberOfTouchesRequired = 3;
        tap.numberOfTapsRequired = 1;
        tap.cancelsTouchesInView = NO;
        tap.delaysTouchesBegan = NO;
        tap.delaysTouchesEnded = NO;
        [win addGestureRecognizer:tap];

        objc_setAssociatedObject(win, &kThreeFingerTapKey, tap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

void EnsureOverlayInstalledOnMainThread() {
    UIWindowScene *scene = FindBestWindowScene();
    if (!scene) return;

    if (!gOverlayWindow) {
        gOverlayVC = [[EQOverlayViewController alloc] init];
        gOverlayWindow = [[EQOverlayWindow alloc] initWithWindowScene:scene];
        gOverlayWindow.windowLevel = UIWindowLevelAlert + 10.0;
        gOverlayWindow.backgroundColor = [UIColor clearColor];
        gOverlayWindow.rootViewController = gOverlayVC;
        gOverlayWindow.hidden = NO;
    } else if (gOverlayWindow.windowScene != scene) {
        gOverlayWindow.windowScene = scene;
    }

    AttachThreeFingerTapToSceneWindows(scene);
}

void ScheduleOverlayInstall() {
    if ([NSThread isMainThread]) {
        EnsureOverlayInstalledOnMainThread();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            EnsureOverlayInstalledOnMainThread();
        });
    }
}

} // namespace

void EQUIOverlay::Initialize() {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            EnsureOverlayInstalledOnMainThread();
        }];
        [nc addObserverForName:UISceneDidActivateNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            EnsureOverlayInstalledOnMainThread();
        }];
        [nc addObserverForName:UIWindowDidBecomeVisibleNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            EnsureOverlayInstalledOnMainThread();
        }];

        // Also attempt shortly after launch in case app became active before observer attached.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            ScheduleOverlayInstall();
        });
    });
}

} // namespace spatial
