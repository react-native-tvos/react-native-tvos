/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "RCTScrollViewComponentView.h"

#import <React/RCTAssert.h>
#import <React/RCTConstants.h>
#import <React/RCTScrollEvent.h>
#import <React/RCTSurfaceTouchHandler+Internal.h>
#import <React/RCTUtils.h>

#import <react/featureflags/ReactNativeFeatureFlags.h>
#import <react/renderer/components/scrollview/RCTComponentViewHelpers.h>
#import <react/renderer/components/scrollview/ScrollViewComponentDescriptor.h>
#import <react/renderer/components/scrollview/ScrollViewEventEmitter.h>
#import <react/renderer/components/scrollview/ScrollViewProps.h>
#import <react/renderer/components/scrollview/ScrollViewState.h>
#import <react/renderer/components/scrollview/conversions.h>

#import "RCTConversions.h"
#import "RCTCustomPullToRefreshViewProtocol.h"
#import "RCTEnhancedScrollView.h"
#import "RCTFabricComponentsPlugins.h"
#import "RCTScrollContentViewComponentView.h"
#import "RCTVirtualViewContainerState.h"

#if TARGET_OS_TV
#import <React/RCTTVNavigationEventNotification.h>
#import <React/RCTTVRemoteHandler.h>
#import "RCTViewComponentView.h"
#import "React/RCTI18nUtil.h"
#endif

using namespace facebook::react;

static NSString *kOnScrollEvent = @"onScroll";

static NSString *kOnScrollEndEvent = @"onScrollEnded";

static const CGFloat kClippingLeeway = 44.0;
static const float TV_DEFAULT_SWIPE_DURATION = 0.3;
static const CGPoint NO_PREFERRED_CONTENT_OFFSET = CGPointMake(CGFLOAT_MIN, CGFLOAT_MIN);
// Well past UIKit's fixed-duration `setContentOffset:animated:` animation.
static const NSTimeInterval kProgrammaticScrollEndFallbackDelay = 1.0;

static UIScrollViewKeyboardDismissMode RCTUIKeyboardDismissModeFromProps(const ScrollViewProps &props)
{
  switch (props.keyboardDismissMode) {
    case ScrollViewKeyboardDismissMode::None:
      return UIScrollViewKeyboardDismissModeNone;
    case ScrollViewKeyboardDismissMode::OnDrag:
      return UIScrollViewKeyboardDismissModeOnDrag;
    case ScrollViewKeyboardDismissMode::Interactive:
      return UIScrollViewKeyboardDismissModeInteractive;
  }
}

static UIScrollViewIndicatorStyle RCTUIScrollViewIndicatorStyleFromProps(const ScrollViewProps &props)
{
  switch (props.indicatorStyle) {
    case ScrollViewIndicatorStyle::Default:
      return UIScrollViewIndicatorStyleDefault;
    case ScrollViewIndicatorStyle::Black:
      return UIScrollViewIndicatorStyleBlack;
    case ScrollViewIndicatorStyle::White:
      return UIScrollViewIndicatorStyleWhite;
  }
}

// Once Fabric implements proper NativeAnimationDriver, this should be removed.
// This is just a workaround to allow animations based on onScroll event.
// This is only used to animate sticky headers in ScrollViews, and only the contentOffset and tag is used.
// TODO: T116850910 [Fabric][iOS] Make Fabric not use legacy RCTEventDispatcher for native-driven AnimatedEvents
static void
RCTSendScrollEventForNativeAnimations_DEPRECATED(UIScrollView *scrollView, NSInteger tag, NSString *eventName)
{
  if (ReactNativeFeatureFlags::cxxNativeAnimatedEnabled()) {
    return;
  }
  static uint16_t coalescingKey = 0;
  RCTScrollEvent *scrollEvent = [[RCTScrollEvent alloc] initWithEventName:eventName
                                                                 reactTag:[NSNumber numberWithInt:tag]
                                                  scrollViewContentOffset:scrollView.contentOffset
                                                   scrollViewContentInset:scrollView.contentInset
                                                    scrollViewContentSize:scrollView.contentSize
                                                          scrollViewFrame:scrollView.frame
                                                      scrollViewZoomScale:scrollView.zoomScale
                                                                 userData:nil
                                                            coalescingKey:coalescingKey];
  NSDictionary *userInfo = [NSDictionary dictionaryWithObjectsAndKeys:scrollEvent, @"event", nil];
  [[NSNotificationCenter defaultCenter] postNotificationName:RCTNotifyEventDispatcherObserversOfEvent_DEPRECATED
                                                      object:nil
                                                    userInfo:userInfo];
}

/*
 * Whether React Native pads the content container by the safe area across the scrollable axis. Along-axis insets
 * still come from UIKit for every value except `never`.
 */
static BOOL RCTPadsContentForSafeArea(ContentInsetAdjustmentBehavior contentInsetAdjustmentBehavior)
{
  return contentInsetAdjustmentBehavior == ContentInsetAdjustmentBehavior::Automatic ||
      contentInsetAdjustmentBehavior == ContentInsetAdjustmentBehavior::Always;
}

static UIEdgeInsets RCTWindowSafeAreaInsetsInView(UIView *view)
{
  UIWindow *window = view.window;
  if (window == nil) {
    return UIEdgeInsetsZero;
  }
  UIEdgeInsets insets = window.safeAreaInsets;
  CGRect frame = [view convertRect:view.bounds toView:nil];
  CGRect bounds = window.bounds;
  return UIEdgeInsetsMake(
      MAX(0, insets.top - CGRectGetMinY(frame)),
      MAX(0, insets.left - CGRectGetMinX(frame)),
      MAX(0, insets.bottom - (CGRectGetMaxY(bounds) - CGRectGetMaxY(frame))),
      MAX(0, insets.right - (CGRectGetMaxX(bounds) - CGRectGetMaxX(frame))));
}

static CGFloat RCTWindowSafeAreaContentInset(CGFloat contentInset, CGFloat windowSafeAreaInset)
{
  return RCTRoundPixelValue(contentInset) > RCTRoundPixelValue(windowSafeAreaInset) ? 0 : contentInset;
}

@interface RCTScrollViewComponentView () <
    UIScrollViewDelegate,
    RCTScrollViewProtocol,
    RCTScrollableProtocol,
    RCTEnhancedScrollViewOverridingDelegate>

@property (nonatomic, assign) CGPoint preferredContentOffset;

@end

@implementation RCTScrollViewComponentView {
  ScrollViewShadowNode::ConcreteState::Shared _state;
  CGSize _contentSize;
  NSTimeInterval _lastScrollEventDispatchTime;
  NSTimeInterval _scrollEventThrottle;
  // Flag indicating whether the scrolling that is currently happening
  // is triggered by user or not.
  // This helps to only update state from `scrollViewDidScroll` in case
  // some other part of the system scrolls scroll view.
  BOOL _isUserTriggeredScrolling;
  // Whether an animated programmatic scroll has dispatched `onMomentumScrollBegin` and still owes
  // its `onMomentumScrollEnd`.
  BOOL _isProgrammaticScrollAnimating;
  // Identifies the latest animated programmatic scroll, so a stale end fallback is ignored.
  NSUInteger _programmaticScrollGeneration;
  BOOL _shouldUpdateContentInsetAdjustmentBehavior;
  BOOL _automaticallyAdjustKeyboardInsets;

  CGPoint _contentOffsetWhenClipped;

  __weak UIView *_contentView;

  CGRect _prevFirstVisibleFrame;
  __weak UIView *_firstVisibleView;
  NSInteger _firstVisibleViewTag;

  CGFloat _endDraggingSensitivityMultiplier;

  BOOL _blockFirstTouch;
  NSMutableDictionary *_tvRemoteGestureRecognizers;

  // A flag indicating that accessibility API is used.
  // It is not restored to the default value in prepareForRecycle.
  // Once an accessibility API is used, view culling will be disabled for the entire session.
  BOOL _isAccessibilityAPIUsed;

  // Flag to temporarily disable maintainVisibleContentPosition adjustments during immediate state updates
  // to prevent conflicts between immediate content offset updates and visible content position logic
  BOOL _avoidAdjustmentForMaintainVisibleContentPosition;

  RCTVirtualViewContainerState *_virtualViewContainerState;
}

+ (RCTScrollViewComponentView *_Nullable)findScrollViewComponentViewForView:(UIView *)view
{
  do {
    view = view.superview;
  } while (view != nil && ![view isKindOfClass:[RCTScrollViewComponentView class]]);
  return (RCTScrollViewComponentView *)view;
}

- (instancetype)initWithFrame:(CGRect)frame
{
  if (self = [super initWithFrame:frame]) {
    _props = ScrollViewShadowNode::defaultSharedProps();
    _scrollView = [[RCTEnhancedScrollView alloc] initWithFrame:self.bounds];
    _scrollView.clipsToBounds = _props->getClipsContentToBounds();
    _scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _scrollView.delaysContentTouches = NO;
    ((RCTEnhancedScrollView *)_scrollView).overridingDelegate = self;
    _isUserTriggeredScrolling = NO;
    _shouldUpdateContentInsetAdjustmentBehavior = YES;
    _automaticallyAdjustKeyboardInsets = NO;
    _isAccessibilityAPIUsed = NO;
    [self addSubview:_scrollView];

    _containerView = [[UIView alloc] initWithFrame:CGRectZero];
    [_scrollView addSubview:_containerView];

    [self.scrollViewDelegateSplitter addDelegate:self];
#if TARGET_OS_IOS
    [self _registerKeyboardListener];
#endif

    _scrollEventThrottle = 0;
    _endDraggingSensitivityMultiplier = 1;

    _tvRemoteGestureRecognizers = [NSMutableDictionary new];
    _preferredContentOffset = NO_PREFERRED_CONTENT_OFFSET;
  }

  return self;
}

- (void)dealloc
{
  // Removing all delegates from the splitter nils the actual delegate which prevents a crash on UIScrollView
  // deallocation.
  [self.scrollViewDelegateSplitter removeAllDelegates];
}

#if TARGET_OS_IOS
- (void)_registerKeyboardListener
{
  // According to Apple docs, we don't need to explicitly unregister the observer, it's done automatically.
  // See the Apple documentation:
  // https://developer.apple.com/documentation/foundation/nsnotificationcenter/1413994-removeobserver?language=objc
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(_keyboardWillChangeFrame:)
                                               name:UIKeyboardWillChangeFrameNotification
                                             object:nil];
}

- (void)_keyboardWillChangeFrame:(NSNotification *)notification
{
  if (!_automaticallyAdjustKeyboardInsets) {
    return;
  }
  BOOL isHorizontal = _scrollView.contentSize.width > self.frame.size.width;
  if (isHorizontal) {
    return;
  }

  bool isInverted = [self isInverted];
  double duration = [notification.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];

  UIViewAnimationCurve curve =
      (UIViewAnimationCurve)[notification.userInfo[UIKeyboardAnimationCurveUserInfoKey] unsignedIntegerValue];
  CGRect keyboardEndFrame = [notification.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
  CGRect keyboardBeginFrame = [notification.userInfo[UIKeyboardFrameBeginUserInfoKey] CGRectValue];

  CGPoint absoluteViewOrigin = [self convertPoint:self.bounds.origin toView:nil];
  CGFloat scrollViewLowerY = isInverted ? absoluteViewOrigin.y : absoluteViewOrigin.y + self.bounds.size.height;

  auto *enhancedScrollView = (RCTEnhancedScrollView *)_scrollView;
  UIEdgeInsets newEdgeInsets =
      enhancedScrollView.padsContentForSafeArea ? enhancedScrollView.baseContentInset : enhancedScrollView.contentInset;
  CGFloat inset = MAX(scrollViewLowerY - keyboardEndFrame.origin.y, 0);
  const auto &props = static_cast<const ScrollViewProps &>(*_props);
  if (isInverted) {
    newEdgeInsets.top = MAX(inset, props.contentInset.top);
  } else {
    newEdgeInsets.bottom = MAX(inset, props.contentInset.bottom);
  }

  CGPoint newContentOffset = _scrollView.contentOffset;
  self.firstResponderFocus = CGRectNull;

  CGFloat contentDiff = 0;
  if ([[UIApplication sharedApplication] sendAction:@selector(reactUpdateResponderOffsetForScrollView:)
                                                 to:nil
                                               from:self
                                           forEvent:nil]) {
    if (CGRectEqualToRect(_firstResponderFocus, CGRectNull)) {
      UIView *inputAccessoryView = _firstResponderViewOutsideScrollView.inputAccessoryView;
      if (inputAccessoryView) {
        // Text input view is within the inputAccessoryView.
        contentDiff = keyboardEndFrame.origin.y - keyboardBeginFrame.origin.y;
      }
    } else {
      // Inner text field focused
      CGFloat focusEnd = CGRectGetMaxY(self.firstResponderFocus);
      if (focusEnd > keyboardEndFrame.origin.y) {
        // Text field active region is below visible area with keyboard - update diff to bring into view
        contentDiff = keyboardEndFrame.origin.y - focusEnd;
      }
    }
  }

  if (isInverted) {
    newContentOffset.y += contentDiff;
  } else {
    newContentOffset.y -= contentDiff;
  }

  if (@available(iOS 14.0, *)) {
    // On iOS when Prefer Cross-Fade Transitions is enabled, the keyboard position
    // & height is reported differently (0 instead of Y position value matching height of frame)
    // Fixes similar issue we saw with https://github.com/facebook/react-native/pull/34503
    if (UIAccessibilityPrefersCrossFadeTransitions() && keyboardEndFrame.size.height == 0) {
      newContentOffset.y = 0;
      newEdgeInsets.bottom = 0;
    }
  }

  [UIView animateWithDuration:duration
                        delay:0.0
                      options:animationOptionsWithCurve(curve)
                   animations:^{
                     ((RCTEnhancedScrollView *)self->_scrollView).baseContentInset = newEdgeInsets;
                     self->_scrollView.verticalScrollIndicatorInsets = newEdgeInsets;
                     [self scrollTo:newContentOffset.x y:newContentOffset.y animated:NO];
                   }
                   completion:nil];
}

static inline UIViewAnimationOptions animationOptionsWithCurve(UIViewAnimationCurve curve)
{
  // UIViewAnimationCurve #7 is used for keyboard and therefore private - so we can't use switch/case here.
  // source: https://stackoverflow.com/a/7327374/5281431
  RCTAssert(
      UIViewAnimationCurveLinear << 16 == UIViewAnimationOptionCurveLinear,
      @"Unexpected implementation of UIViewAnimationCurve");
  return curve << 16;
}
#endif

- (RCTGenericDelegateSplitter<id<UIScrollViewDelegate>> *)scrollViewDelegateSplitter
{
  return ((RCTEnhancedScrollView *)_scrollView).delegateSplitter;
}

#pragma mark - RCTMountingTransactionObserving

- (void)mountingTransactionWillMount:(const facebook::react::MountingTransaction &)transaction
                withSurfaceTelemetry:(const facebook::react::SurfaceTelemetry &)surfaceTelemetry
{
  [self _prepareForMaintainVisibleScrollPosition];
}

- (void)mountingTransactionDidMount:(const MountingTransaction &)transaction
               withSurfaceTelemetry:(const facebook::react::SurfaceTelemetry &)surfaceTelemetry
{
  // Adjust before clipping: clipping at the stale offset would detach an
  // anchor that a large prepend pushed out of view, and the adjustment bails
  // on a detached anchor.
  [self _adjustForMaintainVisibleContentPosition];
  [self _remountChildren];
}

#pragma mark - RCTComponentViewProtocol

+ (ComponentDescriptorProvider)componentDescriptorProvider
{
  return concreteComponentDescriptorProvider<ScrollViewComponentDescriptor>();
}

- (void)updateLayoutMetrics:(const LayoutMetrics &)layoutMetrics
           oldLayoutMetrics:(const LayoutMetrics &)oldLayoutMetrics
{
  [super updateLayoutMetrics:layoutMetrics oldLayoutMetrics:oldLayoutMetrics];
  if (layoutMetrics.layoutDirection != oldLayoutMetrics.layoutDirection) {
    CGAffineTransform transform = (layoutMetrics.layoutDirection == LayoutDirection::LeftToRight)
        ? CGAffineTransformIdentity
        : CGAffineTransformMakeScale(-1, 1);

    _containerView.transform = transform;
    _scrollView.transform = transform;
  }
}

- (bool)isInverted
{
  // Look into the entry at position 2,2 to check if scaleY is applied
  return self.layer.transform.m22 == -1;
}

- (void)updateProps:(const Props::Shared &)props oldProps:(const Props::Shared &)oldProps
{
  const auto &oldScrollViewProps = static_cast<const ScrollViewProps &>(*_props);
  const auto &newScrollViewProps = static_cast<const ScrollViewProps &>(*props);

#define REMAP_PROP(reactName, localName, target)                      \
  if (oldScrollViewProps.reactName != newScrollViewProps.reactName) { \
    target.localName = newScrollViewProps.reactName;                  \
  }

#define REMAP_VIEW_PROP(reactName, localName) REMAP_PROP(reactName, localName, self)
#define MAP_VIEW_PROP(name) REMAP_VIEW_PROP(name, name)
#define REMAP_SCROLL_VIEW_PROP(reactName, localName) \
  REMAP_PROP(reactName, localName, ((RCTEnhancedScrollView *)_scrollView))
#define MAP_SCROLL_VIEW_PROP(name) REMAP_SCROLL_VIEW_PROP(name, name)

  // FIXME: Commented props are not supported yet.
  MAP_SCROLL_VIEW_PROP(alwaysBounceHorizontal);
  MAP_SCROLL_VIEW_PROP(alwaysBounceVertical);
  MAP_SCROLL_VIEW_PROP(bounces);
  MAP_SCROLL_VIEW_PROP(bouncesZoom);
  MAP_SCROLL_VIEW_PROP(canCancelContentTouches);
  MAP_SCROLL_VIEW_PROP(centerContent);
  MAP_SCROLL_VIEW_PROP(horizontal);
  // MAP_SCROLL_VIEW_PROP(automaticallyAdjustContentInsets);
  MAP_SCROLL_VIEW_PROP(decelerationRate);
  MAP_SCROLL_VIEW_PROP(directionalLockEnabled);
  MAP_SCROLL_VIEW_PROP(maximumZoomScale);
  MAP_SCROLL_VIEW_PROP(minimumZoomScale);
  MAP_SCROLL_VIEW_PROP(scrollEnabled);
#if !TARGET_OS_TV
  MAP_SCROLL_VIEW_PROP(pagingEnabled);
  MAP_SCROLL_VIEW_PROP(pinchGestureEnabled);
  MAP_SCROLL_VIEW_PROP(scrollsToTop);
#endif
  MAP_SCROLL_VIEW_PROP(showsHorizontalScrollIndicator);
  MAP_SCROLL_VIEW_PROP(showsVerticalScrollIndicator);

  _automaticallyAdjustKeyboardInsets = newScrollViewProps.automaticallyAdjustKeyboardInsets;

  if (oldScrollViewProps.scrollIndicatorInsets != newScrollViewProps.scrollIndicatorInsets) {
    _scrollView.scrollIndicatorInsets = RCTUIEdgeInsetsFromEdgeInsets(newScrollViewProps.scrollIndicatorInsets);
  }

  if (oldScrollViewProps.indicatorStyle != newScrollViewProps.indicatorStyle) {
    _scrollView.indicatorStyle = RCTUIScrollViewIndicatorStyleFromProps(newScrollViewProps);
  }

#if TARGET_OS_TV
  if (oldScrollViewProps.showsScrollIndex != newScrollViewProps.showsScrollIndex) {
    _scrollView.indexDisplayMode = newScrollViewProps.showsScrollIndex ? UIScrollViewIndexDisplayModeAutomatic
                                                                       : UIScrollViewIndexDisplayModeAlwaysHidden;
  }
#endif

  _endDraggingSensitivityMultiplier = newScrollViewProps.endDraggingSensitivityMultiplier;

  if (oldScrollViewProps.scrollEventThrottle != newScrollViewProps.scrollEventThrottle) {
    // Zero means "send value only once per significant logical event".
    // Prop value is in milliseconds.
    // iOS implementation uses `NSTimeInterval` (in seconds).
    CGFloat throttleInSeconds = newScrollViewProps.scrollEventThrottle / 1000.0;
    CGFloat msPerFrame = 1.0 / 60.0;
    if (throttleInSeconds < 0) {
      _scrollEventThrottle = INFINITY;
    } else if (throttleInSeconds <= msPerFrame) {
      _scrollEventThrottle = 0;
    } else {
      _scrollEventThrottle = throttleInSeconds;
    }
  }

  // Overflow prop
  if (oldScrollViewProps.getClipsContentToBounds() != newScrollViewProps.getClipsContentToBounds()) {
    _scrollView.clipsToBounds = newScrollViewProps.getClipsContentToBounds();
  }

  MAP_SCROLL_VIEW_PROP(zoomScale);

  // When disabling centerContent, reset inset to prop value
  // (enabling is handled automatically by the setCenterContent: setter)
  if (oldScrollViewProps.centerContent && !newScrollViewProps.centerContent) {
    ((RCTEnhancedScrollView *)_scrollView).baseContentInset =
        RCTUIEdgeInsetsFromEdgeInsets(newScrollViewProps.contentInset);
  }

  // Only apply contentInset from props if centerContent is disabled
  // When centerContent is enabled, the inset is calculated by centerContentIfNeeded
  if (oldScrollViewProps.contentInset != newScrollViewProps.contentInset && !newScrollViewProps.centerContent) {
    ((RCTEnhancedScrollView *)_scrollView).baseContentInset =
        RCTUIEdgeInsetsFromEdgeInsets(newScrollViewProps.contentInset);
  }
  if (oldScrollViewProps.contentOffset != newScrollViewProps.contentOffset) {
    _scrollView.contentOffset = RCTCGPointFromPoint(newScrollViewProps.contentOffset);
  }

  // RCTEnhancedScrollView specific props

  auto *scrollView = (RCTEnhancedScrollView *)_scrollView;
  if (oldScrollViewProps.snapToAlignment != newScrollViewProps.snapToAlignment) {
    scrollView.snapToAlignment =
        RCTNSStringFromString(toString(newScrollViewProps.snapToAlignment.value_or(ScrollViewSnapToAlignment::Start)));
  }

  scrollView.snapToStart = newScrollViewProps.snapToStart;
  scrollView.snapToEnd = newScrollViewProps.snapToEnd;
#if TARGET_OS_TV
  scrollView.scrollAnimationEnabled = newScrollViewProps.scrollAnimationEnabled;
#endif

  if (oldScrollViewProps.snapToOffsets != newScrollViewProps.snapToOffsets) {
    NSMutableArray<NSNumber *> *snapToOffsets = [NSMutableArray array];
    for (const auto &snapToOffset : newScrollViewProps.snapToOffsets) {
      [snapToOffsets addObject:[NSNumber numberWithFloat:snapToOffset]];
    }
    scrollView.snapToOffsets = snapToOffsets;
  }

  if (oldScrollViewProps.automaticallyAdjustsScrollIndicatorInsets !=
      newScrollViewProps.automaticallyAdjustsScrollIndicatorInsets) {
    scrollView.automaticallyAdjustsScrollIndicatorInsets = newScrollViewProps.automaticallyAdjustsScrollIndicatorInsets;
  }

  if ((oldScrollViewProps.contentInsetAdjustmentBehavior != newScrollViewProps.contentInsetAdjustmentBehavior) ||
      _shouldUpdateContentInsetAdjustmentBehavior) {
    const auto contentInsetAdjustmentBehavior = newScrollViewProps.contentInsetAdjustmentBehavior;
    if (contentInsetAdjustmentBehavior == ContentInsetAdjustmentBehavior::Never) {
      scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    } else if (contentInsetAdjustmentBehavior == ContentInsetAdjustmentBehavior::Automatic) {
      scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    } else if (contentInsetAdjustmentBehavior == ContentInsetAdjustmentBehavior::ScrollableAxes) {
      scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentScrollableAxes;
    } else if (contentInsetAdjustmentBehavior == ContentInsetAdjustmentBehavior::Always) {
      scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAlways;
    }
    ((RCTEnhancedScrollView *)_scrollView).padsContentForSafeArea =
        RCTPadsContentForSafeArea(contentInsetAdjustmentBehavior);
    _shouldUpdateContentInsetAdjustmentBehavior = NO;
  }

  MAP_SCROLL_VIEW_PROP(disableIntervalMomentum);
  MAP_SCROLL_VIEW_PROP(snapToInterval);

  if (oldScrollViewProps.keyboardDismissMode != newScrollViewProps.keyboardDismissMode) {
    scrollView.keyboardDismissMode = RCTUIKeyboardDismissModeFromProps(newScrollViewProps);
  }

#if TARGET_OS_TV
  if (oldScrollViewProps.snapToAlignment != newScrollViewProps.snapToAlignment) {
    scrollView.scrollSnapEnabled = newScrollViewProps.snapToAlignment == ScrollViewSnapToAlignment::Item;
  }
#endif

  [super updateProps:props oldProps:oldProps];

  // Must run after `super updateProps:` so it is based on the latest calculated view.
  ((RCTEnhancedScrollView *)_scrollView).inverted = [self isInverted];
  [self _updateContentViewSafeAreaPadding];
}

- (void)updateState:(const State::Shared &)state oldState:(const State::Shared &)oldState
{
  assert(std::dynamic_pointer_cast<const ScrollViewShadowNode::ConcreteState>(state));
  _state = std::static_pointer_cast<const ScrollViewShadowNode::ConcreteState>(state);
  auto &data = _state->getData();

  auto contentOffset = RCTCGPointFromPoint(data.contentOffset);
  if (!oldState && !CGPointEqualToPoint(contentOffset, CGPointZero)) {
    /*
     * When <ScrollView /> is suspended, it is removed from view hierarchy and its offset is stored in
     * state. We want to restore this offset from the state but it must be snapped to be within UIScrollView's
     * content to remove any overscroll.
     *
     * This can happen, for example, with pull to refresh. The UIScrollView will be overscrolled into negative offset.
     * If the offset is not adjusted to be within the content area, it leads to a gap and UIScrollView does not adjust
     * its offset until user scrolls.
     */

    // Adjusting overscroll on the top.
    contentOffset.y = fmax(contentOffset.y, -_scrollView.contentInset.top);

    // Adjusting overscroll on the left.
    contentOffset.x = fmax(contentOffset.x, -_scrollView.contentInset.left);

    // TODO: T190695447 - Protect against over scroll on the bottom and right as well.
    // This is not easily done because we need to flip the order of method calls for
    // ShadowViewMutation::Insert. updateLayout must come before updateState.

    _scrollView.contentOffset = contentOffset;
  }

  CGSize contentSize = RCTCGSizeFromSize(data.getContentSize());

  if (CGSizeEqualToSize(_contentSize, contentSize)) {
    return;
  }

  _contentSize = contentSize;
  _containerView.frame = CGRect{RCTCGPointFromPoint(data.contentBoundingRect.origin), contentSize};

  [self _preserveContentOffsetIfNeededWithBlock:^{
    self->_scrollView.contentSize = contentSize;
  }];
}

- (UIView *)betterHitTest:(CGPoint)point withEvent:(UIEvent *)event
{
  // This is the same algorithm as in the RCTViewComponentView with the exception of
  // skipping the immediate child (_containerView) and checking grandchildren instead.
  // This prevents issues with touches outside of _containerView being ignored even
  // if they are within the bounds of the _containerView's children.

  if (!self.userInteractionEnabled || self.hidden || self.alpha < 0.01) {
    return nil;
  }

  BOOL isPointInside = [self pointInside:point withEvent:event];

  BOOL clipsToBounds = _containerView.clipsToBounds;

  clipsToBounds = clipsToBounds || _layoutMetrics.overflowInset == EdgeInsets{};

  if (clipsToBounds && !isPointInside) {
    return nil;
  }

  for (UIView *subview in [_containerView.subviews reverseObjectEnumerator]) {
    UIView *hitView = [subview hitTest:[subview convertPoint:point fromView:self] withEvent:event];
    if (hitView) {
      return hitView;
    }
  }

  return isPointInside ? _scrollView : nil;
}

/*
 * Disables programmatical changing of ScrollView's `contentOffset` if a touch gesture is in progress.
 */
- (void)_preserveContentOffsetIfNeededWithBlock:(void (^)())block
{
  if (!block) {
    return;
  }

  if (!_isUserTriggeredScrolling) {
    return block();
  }

  [((RCTEnhancedScrollView *)_scrollView) preserveContentOffsetWithBlock:block];
}

- (void)mountChildComponentView:(UIView<RCTComponentViewProtocol> *)childComponentView index:(NSInteger)index
{
  [_containerView insertSubview:childComponentView atIndex:index];
  if (![childComponentView conformsToProtocol:@protocol(RCTCustomPullToRefreshViewProtocol)]) {
    _contentView = childComponentView;
    [self _updateContentViewSafeAreaPadding];
  }
}

- (void)unmountChildComponentView:(UIView<RCTComponentViewProtocol> *)childComponentView index:(NSInteger)index
{
  [childComponentView removeFromSuperview];
  if (![childComponentView conformsToProtocol:@protocol(RCTCustomPullToRefreshViewProtocol)] &&
      _contentView == childComponentView) {
    _contentView = nil;
  }
}

/*
 * Returns whether or not the scroll view interaction should be blocked because
 * JavaScript was found to be the responder. A scroll view that is the
 * responder does not block the scroll views inside it.
 */
- (BOOL)_shouldDisableScrollInteraction
{
  UIView *ancestorJSResponder = [self _ancestorJSResponder];
  return ancestorJSResponder != nil && ![ancestorJSResponder isKindOfClass:[RCTScrollViewComponentView class]];
}

- (UIView *)_ancestorJSResponder
{
  UIView *ancestorView = self.superview;

  while (ancestorView) {
    if ([ancestorView respondsToSelector:@selector(isJSResponder)]) {
      BOOL isJSResponder = ((UIView<RCTComponentViewProtocol> *)ancestorView).isJSResponder;
      if (isJSResponder) {
        return ancestorView;
      }
    }

    ancestorView = ancestorView.superview;
  }

  return nil;
}

/*
 * Cancels the touches that began inside this scroll view when a scroll view
 * above it is the JavaScript responder, so that the responder is terminated
 * when this scroll view takes the gesture. The responder system does not ask
 * a view inside the responder whether it wants to take over, so this scroll
 * view's `onScrollShouldSetResponder` is not called. The responder reaches
 * its view asynchronously: one granted after the gesture began is not
 * terminated.
 */
- (void)_cancelTouchesUnderScrollViewJSResponder
{
#if !TARGET_OS_TV
  UIView *ancestorView = [self _ancestorJSResponder];
  if (![ancestorView isKindOfClass:[RCTScrollViewComponentView class]]) {
    return;
  }

  // Cancel through the nearest touch handler above the responder, which is the one that sent it its touches.
  // A modal and an input accessory view attach their own to views outside the surface's view.
  while (ancestorView) {
    for (UIGestureRecognizer *gestureRecognizer in ancestorView.gestureRecognizers) {
      if ([gestureRecognizer isKindOfClass:[RCTSurfaceTouchHandler class]]) {
        [(RCTSurfaceTouchHandler *)gestureRecognizer cancelTouchesInView:self];
        return;
      }
    }

    ancestorView = ancestorView.superview;
  }
#endif
}

- (ScrollViewEventEmitter::Metrics)_scrollViewMetrics
{
  auto metrics = ScrollViewEventEmitter::Metrics{};
  metrics.contentSize = RCTSizeFromCGSize(_scrollView.contentSize);
  metrics.contentOffset = RCTPointFromCGPoint(_scrollView.contentOffset);
  auto *scrollView = (RCTEnhancedScrollView *)_scrollView;
  metrics.contentInset = RCTEdgeInsetsFromUIEdgeInsets(
      scrollView.padsContentForSafeArea ? scrollView.baseContentInset : scrollView.contentInset);
  metrics.containerSize = RCTSizeFromCGSize(_scrollView.bounds.size);
  metrics.zoomScale = _scrollView.zoomScale;
  metrics.timestamp = CACurrentMediaTime();
  metrics.responderIgnoreScroll = !_isUserTriggeredScrolling;

  if (_layoutMetrics.layoutDirection == LayoutDirection::RightToLeft) {
    metrics.contentOffset.x = metrics.contentSize.width - metrics.containerSize.width - metrics.contentOffset.x;
  }

  return metrics;
}

- (ScrollViewEventEmitter::EndDragMetrics)_scrollViewMetricsWithVelocity:(CGPoint)velocity
                                                  andTargetContentOffset:(CGPoint)targetContentOffset
{
  ScrollViewEventEmitter::EndDragMetrics metrics = [self _scrollViewMetrics];
  metrics.targetContentOffset.x = targetContentOffset.x;
  metrics.targetContentOffset.y = targetContentOffset.y;
  metrics.velocity.x = velocity.x;
  metrics.velocity.y = velocity.y;
  return metrics;
}

/**
 * When use of accessibility APIs is detected, view culling is disabled to make accessibility work correctly.
 */
- (void)_disableViewCullingIfNecessary
{
  if (!_isAccessibilityAPIUsed) {
    _isAccessibilityAPIUsed = YES;
    [self _updateStateWithContentOffset];
  }
}

- (NSInteger)accessibilityElementCount
{
  // From empirical testing, method `accessibilityElementCount` is called lazily only
  // when accessibility is used.
  // Why we don't use UIAccessibilitySwitchControlStatusDidChangeNotification and
  // UIAccessibilityVoiceOverStatusDidChangeNotification? The notifications are not called when using Accessibility
  // Inspector. We anticipate developers will want to debug accessbility with Accessibility Inspector and don't want to
  // break that developer workflow with view culling. Therefore, we are using API use detection to disable view culling
  // instead of the notifications.
  [self _disableViewCullingIfNecessary];
  return [super accessibilityElementCount];
}

- (NSArray<id<UIFocusItem>> *)focusItemsInRect:(CGRect)rect
{
  // From empirical testing, method `focusItemsInRect:` is called lazily only
  // when keyboard navigation is used.
  [self _disableViewCullingIfNecessary];
  return [super focusItemsInRect:rect];
}

- (void)_updateStateWithContentOffset
{
  if (!_state) {
    return;
  }

  BOOL enableImmediateUpdateModeForContentOffsetChanges =
      ReactNativeFeatureFlags::enableImmediateUpdateModeForContentOffsetChanges();

  _avoidAdjustmentForMaintainVisibleContentPosition = enableImmediateUpdateModeForContentOffsetChanges;

  auto contentOffset = RCTPointFromCGPoint(_scrollView.contentOffset);
  BOOL isAccessibilityAPIUsed = _isAccessibilityAPIUsed;
  _state->updateState(
      [contentOffset, isAccessibilityAPIUsed](
          const ScrollViewShadowNode::ConcreteState::Data &oldData) -> ScrollViewShadowNode::ConcreteState::SharedData {
        if (oldData.contentOffset == contentOffset && oldData.disableViewCulling == isAccessibilityAPIUsed) {
          // avoid doing a state update if content offset and use of accessibility didn't change.
          return nullptr;
        }
        auto newData = oldData;
        newData.contentOffset = contentOffset;
        newData.disableViewCulling =
            UIAccessibilityIsVoiceOverRunning() || UIAccessibilityIsSwitchControlRunning() || isAccessibilityAPIUsed;
        return std::make_shared<const ScrollViewShadowNode::ConcreteState::Data>(newData);
      },
      enableImmediateUpdateModeForContentOffsetChanges ? EventQueue::UpdateMode::unstable_Immediate
                                                       : EventQueue::UpdateMode::Asynchronous);

  _avoidAdjustmentForMaintainVisibleContentPosition = NO;
}

- (void)prepareForRecycle
{
  [super prepareForRecycle];
  // Must invalidate state before setting contentOffset on ScrollView.
  // Otherwise the state will be propagated to shadow tree.
  _state.reset();

  const auto &props = static_cast<const ScrollViewProps &>(*_props);
  // Reset zoom scale to default. This must happen before resetting contentOffset:
  // in RTL the mirroring transform makes UIKit report zoomScale == -1, and changing
  // it to 1 makes UIKit move contentOffset.
  _scrollView.zoomScale = 1.0;
  _scrollView.contentOffset = RCTCGPointFromPoint(props.contentOffset);
  // Invalidate cached content size so that updateState: recalculates the
  // container frame after zoomScale reset (which may have mutated it in RTL).
  _contentSize = CGSizeZero;
  ((RCTEnhancedScrollView *)_scrollView).baseContentInset = RCTUIEdgeInsetsFromEdgeInsets(props.contentInset);
  // We set the default behavior to "never" so that iOS
  // doesn't do weird things to UIScrollView insets automatically
  // and keeps it as an opt-in behavior.
  _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
  ((RCTEnhancedScrollView *)_scrollView).padsContentForSafeArea = NO;
  _shouldUpdateContentInsetAdjustmentBehavior = YES;
  _automaticallyAdjustKeyboardInsets = NO;
  _isUserTriggeredScrolling = NO;
  _isProgrammaticScrollAnimating = NO;
  _programmaticScrollGeneration++;
  CGRect oldFrame = self.frame;
  self.frame = CGRectZero;
  self.frame = oldFrame;
  _contentView = nil;
  _prevFirstVisibleFrame = CGRectZero;
  _firstVisibleView = nil;
  _firstVisibleViewTag = 0;
  _virtualViewContainerState = nil;
  _scrollView.frame = self.bounds;
}

#pragma mark - UIScrollViewDelegate

- (void)scrollViewWillEndDragging:(UIScrollView *)scrollView
                     withVelocity:(CGPoint)velocity
              targetContentOffset:(inout CGPoint *)targetContentOffset
{
  if (!CGPointEqualToPoint(self.preferredContentOffset, NO_PREFERRED_CONTENT_OFFSET)) {
    *targetContentOffset = self.preferredContentOffset;
  } else if (fabs(_endDraggingSensitivityMultiplier - 1) > 0.0001f) {
    if (targetContentOffset->y > 0) {
      const CGFloat travel = targetContentOffset->y - scrollView.contentOffset.y;
      targetContentOffset->y = scrollView.contentOffset.y + travel * _endDraggingSensitivityMultiplier;
    }
  }

  if (!_eventEmitter) {
    return;
  }

  auto metrics = [self _scrollViewMetricsWithVelocity:velocity andTargetContentOffset:*targetContentOffset];

  static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onScrollEndDrag(metrics);
}

- (BOOL)touchesShouldCancelInContentView:(__unused UIView *)view
{
  // Historically, `UIScrollView`s in React Native do not cancel touches
  // started on `UIControl`-based views (as normal iOS `UIScrollView`s do).
  return ![self _shouldDisableScrollInteraction];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView
{
  auto scrollMetrics = [self _scrollViewMetrics];

  [self _updateStateWithContentOffset];

  NSTimeInterval now = CACurrentMediaTime();
  if ((_lastScrollEventDispatchTime == 0) || (now - _lastScrollEventDispatchTime > _scrollEventThrottle)) {
    _lastScrollEventDispatchTime = now;
    if (_eventEmitter) {
      static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onScroll(scrollMetrics);
    }

    RCTSendScrollEventForNativeAnimations_DEPRECATED(scrollView, self.tag, kOnScrollEvent);
  }

  [self _remountChildrenIfNeeded];
}

- (void)scrollViewDidZoom:(UIScrollView *)scrollView
{
  [self scrollViewDidScroll:scrollView];
}

- (BOOL)scrollViewShouldScrollToTop:(UIScrollView *)scrollView
{
  _isUserTriggeredScrolling = YES;
  return YES;
}

- (void)scrollViewDidScrollToTop:(UIScrollView *)scrollView
{
  if (!_eventEmitter) {
    return;
  }

  _isUserTriggeredScrolling = NO;
  static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onScrollToTop([self _scrollViewMetrics]);
  [self _updateStateWithContentOffset];
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView
{
  [self _cancelTouchesUnderScrollViewJSResponder];
  [self _forceDispatchNextScrollEvent];

  // A drag interrupts an animated programmatic scroll without `scrollViewDidEndScrollingAnimation`.
  BOOL interruptedProgrammaticScroll = _isProgrammaticScrollAnimating;
  _isProgrammaticScrollAnimating = NO;

  if (!_eventEmitter) {
    return;
  }

  if (interruptedProgrammaticScroll) {
    static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onMomentumScrollEnd([self _scrollViewMetrics]);
  }
  static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onScrollBeginDrag([self _scrollViewMetrics]);
  _isUserTriggeredScrolling = YES;
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate
{
  [self _forceDispatchNextScrollEvent];

  if (!_eventEmitter) {
    return;
  }

  [self _updateStateWithContentOffset];

  if (!decelerate) {
    // ScrollView will not decelerate and `scrollViewDidEndDecelerating` will not be called.
    // `_isUserTriggeredScrolling` must be set to NO here.
    _isUserTriggeredScrolling = NO;
    RCTSendScrollEventForNativeAnimations_DEPRECATED(scrollView, self.tag, kOnScrollEndEvent);
  }
}

- (void)scrollViewWillBeginDecelerating:(UIScrollView *)scrollView
{
  [self _forceDispatchNextScrollEvent];

  if (!_eventEmitter) {
    return;
  }

  static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onMomentumScrollBegin([self _scrollViewMetrics]);
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView
{
  [self _forceDispatchNextScrollEvent];

  if (!_eventEmitter) {
    return;
  }

  static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onMomentumScrollEnd([self _scrollViewMetrics]);
  [self _updateStateWithContentOffset];
  _isUserTriggeredScrolling = NO;

  RCTSendScrollEventForNativeAnimations_DEPRECATED(scrollView, self.tag, kOnScrollEndEvent);
}

- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scrollView
{
  [self _handleFinishedScrolling:scrollView];
}

- (void)didMoveToWindow
{
  [super didMoveToWindow];

  if (!self.window) {
    // The view is being removed, ensure that the scroll end event is dispatched
    [self _handleScrollEndIfNeeded];
  }
  [self _updateContentViewSafeAreaPadding];
}

- (void)safeAreaInsetsDidChange
{
  [super safeAreaInsetsDidChange];
  [self _updateContentViewSafeAreaPadding];
}

- (void)layoutSubviews
{
  [super layoutSubviews];
  // Moving or resizing the view changes its insets without `safeAreaInsetsDidChange` firing; that only reports
  // window-level changes.
  [self _updateContentViewSafeAreaPadding];
}

- (void)scrollViewDidChangeAdjustedContentInset:(UIScrollView *)scrollView
{
  [self _updateContentViewSafeAreaPadding];
}

/*
 * Hands the content container the safe area to lay its content out clear of.
 *
 * Along the scrollable axis, UIKit adds the safe area as a content inset unless `contentInsetAdjustmentBehavior` is
 * `never`. On an edge where the window's safe area (the status bar, sensor housing or home indicator) alone makes up
 * that inset, the content container's padding counts toward it. On an edge where a view controller's navigation bar,
 * tab bar or toolbar adds to it, the padding adds on top, keeping the content's spacing from that bar.
 *
 * Across the axis, for `automatic` and `always`, the content container is padded by the whole safe area.
 */
- (void)_updateContentViewSafeAreaPadding
{
  if (![_contentView isKindOfClass:[RCTScrollContentViewComponentView class]]) {
    return;
  }
  const auto &props = static_cast<const ScrollViewProps &>(*_props);
  auto *scrollView = (RCTEnhancedScrollView *)_scrollView;
  UIEdgeInsets padding = UIEdgeInsetsZero;
  UIEdgeInsets contentInset = UIEdgeInsetsZero;
  if (props.contentInsetAdjustmentBehavior != ContentInsetAdjustmentBehavior::Never) {
    UIEdgeInsets adjusted = scrollView.adjustedContentInset;
    UIEdgeInsets current = scrollView.contentInset;
    UIEdgeInsets window = RCTWindowSafeAreaInsetsInView(scrollView);
    if (props.horizontal) {
      contentInset.left = RCTWindowSafeAreaContentInset(adjusted.left - current.left, window.left);
      contentInset.right = RCTWindowSafeAreaContentInset(adjusted.right - current.right, window.right);
    } else {
      contentInset.top = RCTWindowSafeAreaContentInset(adjusted.top - current.top, window.top);
      contentInset.bottom = RCTWindowSafeAreaContentInset(adjusted.bottom - current.bottom, window.bottom);
    }
  }
  if (scrollView.padsContentForSafeArea) {
    UIEdgeInsets insets = self.safeAreaInsets;
    if (props.horizontal) {
      padding.top = insets.top;
      padding.bottom = insets.bottom;
    } else {
      padding.left = insets.left;
      padding.right = insets.right;
    }
  }
  [(RCTScrollContentViewComponentView *)_contentView setSafeAreaPadding:padding contentInsetAdjustment:contentInset];
}

- (void)_handleScrollEndIfNeeded
{
  if (_scrollView.isDecelerating || !_scrollView.isTracking) {
    _isProgrammaticScrollAnimating = NO;
    if (!_eventEmitter) {
      return;
    }
    static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onMomentumScrollEnd([self _scrollViewMetrics]);

    [self _updateStateWithContentOffset];
    _isUserTriggeredScrolling = NO;
  }
}

- (void)_handleFinishedScrolling:(UIScrollView *)scrollView
{
  [self _forceDispatchNextScrollEvent];
  [self scrollViewDidScroll:scrollView];

  BOOL finishedProgrammaticScroll = _isProgrammaticScrollAnimating;
  _isProgrammaticScrollAnimating = NO;

  if (!_eventEmitter) {
    return;
  }

  if (finishedProgrammaticScroll || !ReactNativeFeatureFlags::fixProgrammaticScrollMomentumEventsIOS()) {
    static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onMomentumScrollEnd([self _scrollViewMetrics]);
  }
  [self _updateStateWithContentOffset];
}

- (void)scrollViewWillBeginZooming:(UIScrollView *)scrollView withView:(nullable UIView *)view
{
#if !TARGET_OS_TV
  // Cancel only for a pinch. UIKit also calls this method for a zoom that a command animates.
  UIGestureRecognizerState pinchState = scrollView.pinchGestureRecognizer.state;
  if (pinchState == UIGestureRecognizerStateBegan || pinchState == UIGestureRecognizerStateChanged) {
    [self _cancelTouchesUnderScrollViewJSResponder];
  }
#endif
  [self _forceDispatchNextScrollEvent];

  if (!_eventEmitter) {
    return;
  }

  static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onScrollBeginDrag([self _scrollViewMetrics]);
}

- (void)scrollViewDidEndZooming:(UIScrollView *)scrollView withView:(nullable UIView *)view atScale:(CGFloat)scale
{
  [self _forceDispatchNextScrollEvent];

  if (!_eventEmitter) {
    return;
  }

  auto metrics = [self _scrollViewMetricsWithVelocity:{} andTargetContentOffset:{}];
  static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onScrollEndDrag(metrics);

  [self _updateStateWithContentOffset];
}

- (UIView *)viewForZoomingInScrollView:(__unused UIScrollView *)scrollView
{
  return _containerView;
}

#pragma mark -

- (void)_forceDispatchNextScrollEvent
{
  _lastScrollEventDispatchTime = 0;
}

#pragma mark - Native commands

- (void)handleCommand:(const NSString *)commandName args:(const NSArray *)args
{
  RCTScrollViewHandleCommand(self, commandName, args);
}

- (void)flashScrollIndicators
{
  [_scrollView flashScrollIndicators];
}

- (void)scrollTo:(double)x y:(double)y animated:(BOOL)animated
{
  CGPoint offset = CGPointMake(x, y);
  CGRect maxRect = CGRectMake(
      fmin(-_scrollView.contentInset.left, 0),
      fmin(-_scrollView.contentInset.top, 0),
      fmax(
          _scrollView.contentSize.width - _scrollView.bounds.size.width + _scrollView.contentInset.right +
              fmax(_scrollView.contentInset.left, 0),
          0.01),
      fmax(
          _scrollView.contentSize.height - _scrollView.bounds.size.height + _scrollView.contentInset.bottom +
              fmax(_scrollView.contentInset.top, 0),
          0.01)); // Make width and height greater than 0

  const auto &props = static_cast<const ScrollViewProps &>(*_props);
  if (!CGRectContainsPoint(maxRect, offset) && !props.scrollToOverflowEnabled) {
    CGFloat localX = fmax(offset.x, CGRectGetMinX(maxRect));
    localX = fmin(localX, CGRectGetMaxX(maxRect));
    CGFloat localY = fmax(offset.y, CGRectGetMinY(maxRect));
    localY = fmin(localY, CGRectGetMaxY(maxRect));
    offset = CGPointMake(localX, localY);
  }

  [self scrollToOffset:offset animated:animated];
}

- (void)scrollToEnd:(BOOL)animated
{
  BOOL isHorizontal = _scrollView.contentSize.width > self.frame.size.width;
  CGPoint offset;
  if (isHorizontal) {
    CGFloat offsetX = _scrollView.contentSize.width - _scrollView.bounds.size.width + _scrollView.contentInset.right;
    offset = CGPointMake(fmax(offsetX, 0), 0);
  } else {
    CGFloat offsetY = _scrollView.contentSize.height - _scrollView.bounds.size.height + _scrollView.contentInset.bottom;
    offset = CGPointMake(0, fmax(offsetY, 0));
  }

  [self scrollToOffset:offset animated:animated];
}

#pragma mark - Child views mounting

- (void)updateClippedSubviewsWithClipRect:(CGRect)clipRect relativeToView:(UIView *)clipView
{
  // Do nothing. ScrollView manages its subview clipping individually in `_remountChildren`.
}

- (void)_remountChildrenIfNeeded
{
  if (ReactNativeFeatureFlags::enableViewCulling()) {
    return;
  }

  CGPoint contentOffset = _scrollView.contentOffset;

  if (std::abs(_contentOffsetWhenClipped.x - contentOffset.x) < kClippingLeeway &&
      std::abs(_contentOffsetWhenClipped.y - contentOffset.y) < kClippingLeeway) {
    return;
  }

  _contentOffsetWhenClipped = contentOffset;

  [self _remountChildren];
}

- (void)_remountChildren
{
  if (ReactNativeFeatureFlags::enableViewCulling()) {
    return;
  }

  [_scrollView updateClippedSubviewsWithClipRect:CGRectInset(_scrollView.bounds, -kClippingLeeway, -kClippingLeeway)
                                  relativeToView:_scrollView];
}

#pragma mark - RCTScrollableProtocol

- (CGSize)contentSize
{
  return _contentSize;
}

- (void)scrollToOffset:(CGPoint)offset
{
  [self scrollToOffset:offset animated:YES];
}

- (void)scrollToOffset:(CGPoint)offset animated:(BOOL)animated
{
  if (_layoutMetrics.layoutDirection == LayoutDirection::RightToLeft) {
    // Adjusting offset.x in right to left layout direction.
    offset.x = self.contentSize.width - _scrollView.frame.size.width - offset.x;
  }

  if (CGPointEqualToPoint(_scrollView.contentOffset, offset)) {
    return;
  }

  [self _forceDispatchNextScrollEvent];

  if (!ReactNativeFeatureFlags::fixProgrammaticScrollMomentumEventsIOS()) {
    [_scrollView setContentOffset:offset animated:animated];
    if (!animated) {
      [self _handleFinishedScrolling:_scrollView];
    }
    return;
  }

  if (!animated) {
    [_scrollView setContentOffset:offset animated:NO];
    // When not animated, the expected workflow in ``scrollViewDidEndScrollingAnimation`` after scrolling is not going
    // to get triggered. We will need to manually execute here.
    [self _handleFinishedScrolling:_scrollView];
    return;
  }

  // Dispatch begin before starting the animation: UIKit can finish it synchronously, and the end event must never
  // precede its begin event.
  if (!_isProgrammaticScrollAnimating && _eventEmitter) {
    static_cast<const ScrollViewEventEmitter &>(*_eventEmitter).onMomentumScrollBegin([self _scrollViewMetrics]);
  }
  _isProgrammaticScrollAnimating = YES;
  NSUInteger generation = ++_programmaticScrollGeneration;

  [_scrollView setContentOffset:offset animated:YES];

  if (_isProgrammaticScrollAnimating &&
      (self.window == nil || CGPointEqualToPoint(_scrollView.contentOffset, offset))) {
    // UIKit applied the offset without animating, so ``scrollViewDidEndScrollingAnimation`` will not be called.
    [self _handleFinishedScrolling:_scrollView];
    return;
  }

  // An unmatched begin event makes the JS scroll view capture every touch, so guarantee the end event even if UIKit
  // stops the animation without calling ``scrollViewDidEndScrollingAnimation``.
  __weak RCTScrollViewComponentView *weakSelf = self;
  dispatch_after(
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kProgrammaticScrollEndFallbackDelay * NSEC_PER_SEC)),
      dispatch_get_main_queue(),
      ^{
        [weakSelf _finishProgrammaticScrollIfStalled:generation];
      });
}

- (void)_finishProgrammaticScrollIfStalled:(NSUInteger)generation
{
  if (_isProgrammaticScrollAnimating && generation == _programmaticScrollGeneration) {
    [self _handleFinishedScrolling:_scrollView];
  }
}

- (void)zoomToRect:(CGRect)rect animated:(BOOL)animated
{
  [_scrollView zoomToRect:rect animated:animated];
}

- (void)addScrollListener:(NSObject<UIScrollViewDelegate> *)scrollListener
{
  [self.scrollViewDelegateSplitter addDelegate:scrollListener];
}

- (void)removeScrollListener:(NSObject<UIScrollViewDelegate> *)scrollListener
{
  [self.scrollViewDelegateSplitter removeDelegate:scrollListener];
}

#pragma mark - Maintain visible content position

- (void)_prepareForMaintainVisibleScrollPosition
{
  _firstVisibleView = nil;

  const auto &props = static_cast<const ScrollViewProps &>(*_props);
  if (!props.maintainVisibleContentPosition || _avoidAdjustmentForMaintainVisibleContentPosition) {
    return;
  }

  BOOL horizontal = _scrollView.contentSize.width > self.frame.size.width;
  int minIndex = props.maintainVisibleContentPosition.value().minIndexForVisible;
  NSArray<UIView *> *subviews =
      minIndex > 0 ? [self _sortedContentSubviewsWithHorizontal:horizontal] : _contentView.subviews;
  if ((NSUInteger)minIndex >= subviews.count) {
    return;
  }

  CGFloat currentScroll = horizontal ? _scrollView.contentOffset.x : _scrollView.contentOffset.y;
  UIView *firstVisibleView = nil;
  // We cannot assume that the views will be in position order because of things like z-index
  // which will change the order of views in their parent. This means we need to iterate through
  // the full children array and find the view with the smallest position that is bigger than
  // the scroll position.
  CGFloat firstVisibleViewPosition = CGFLOAT_MAX;
  for (NSUInteger index = minIndex; index < subviews.count; ++index) {
    UIView *subview = subviews[index];

    // Compute the position of the end of the child
    CGFloat position = horizontal ? subview.frame.origin.x + subview.frame.size.width
                                  : subview.frame.origin.y + subview.frame.size.height;

    // If we encounter a zero-sized view as the first subview, assume it's the anchor without
    // checking anything else.
    //
    // This is the easiest way to accommodate LegendList without introducing new APIs. LegendList
    // renders a zero-sized, absolutely positioned `ScrollAdjust` view as the first child of the
    // scroll content. It sits at a large biased offset and moves by the amount the list wants
    // the scroll position adjusted. Because its end position is past every other child, the
    // smallest-end scan below would otherwise pick a stationary sibling and skip the adjustment.
    // See:
    // https://github.com/react/react-native/pull/57959#issuecomment-6341492122
    // https://github.com/LegendApp/legend-list/blob/v3.7.0/src/components/ScrollAdjust.native.tsx#L15-L24
    // https://github.com/LegendApp/legend-list/blob/v3.7.0/src/components/ListComponent.tsx#L246-L257
    if (index == (NSUInteger)minIndex && CGSizeEqualToSize(subview.frame.size, CGSizeZero) &&
        position > currentScroll) {
      firstVisibleView = subview;
      break;
    }

    // If the child is partially visible or this is the last child, select it as the anchor.
    if ((position > currentScroll && position < firstVisibleViewPosition) ||
        (firstVisibleView == nil && index == subviews.count - 1)) {
      firstVisibleView = subview;
      firstVisibleViewPosition = position;
    }
  }

  if (firstVisibleView == nil) {
    return;
  }

  _prevFirstVisibleFrame = firstVisibleView.frame;
  _firstVisibleView = firstVisibleView;
  _firstVisibleViewTag = firstVisibleView.tag;
}

/// Returns scroll content subviews sorted by layout position along the scroll axis.
///
/// Call this only when minIndexForVisible > 0. In those cases, we need to skip in-order items, and
/// sorting allows us to do that.
- (NSArray<UIView *> *)_sortedContentSubviewsWithHorizontal:(BOOL)horizontal
{
  NSArray<UIView *> *subviews = _contentView.subviews;
  return [subviews sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
    CGFloat offsetA = horizontal ? CGRectGetMinX(a.frame) : CGRectGetMinY(a.frame);
    CGFloat offsetB = horizontal ? CGRectGetMinX(b.frame) : CGRectGetMinY(b.frame);
    if (offsetA != offsetB) {
      return offsetA < offsetB ? NSOrderedAscending : NSOrderedDescending;
    }
    // Stable ordering for ties.
    return [@([subviews indexOfObject:a]) compare:@([subviews indexOfObject:b])];
  }];
}

- (void)_adjustForMaintainVisibleContentPosition
{
  const auto &props = static_cast<const ScrollViewProps &>(*_props);
  if (!props.maintainVisibleContentPosition || _avoidAdjustmentForMaintainVisibleContentPosition) {
    return;
  }

  // Abort if no first visible view (e.g., list was empty during mount)
  if (!_firstVisibleView) {
    return;
  }

  // Abort if the first visible view has been recycled for a different item.
  // The tag was captured in _prepareForMaintainVisibleScrollPosition (before
  // mounting), and RCTComponentViewRegistry assigns new tags during dequeue
  // (mounting) and resets them to 0 during enqueue (unmounting). When items
  // are removed and re-added, recycled views get new tags based on their
  // position, so the view at position 0 may have a different tag than before.
  // If the tag changed, we bail out to avoid applying the MVCP delta to the
  // wrong view, which would produce incorrect scroll offsets.
  if (_firstVisibleView.tag != _firstVisibleViewTag) {
    return;
  }

  // Abort if the first visible view was deleted during mount (not recycled)
  // This prevents MVCP from applying a delta after scrollToOffset(0) during reset/clear
  if (_firstVisibleView.superview != _contentView) {
    return;
  }

  std::optional<int> autoscrollThreshold = props.maintainVisibleContentPosition.value().autoscrollToTopThreshold;
  BOOL horizontal = _scrollView.contentSize.width > self.frame.size.width;
  if (horizontal) {
    CGFloat deltaX = _firstVisibleView.frame.origin.x - _prevFirstVisibleFrame.origin.x;
    if (ABS(deltaX) > 0.5) {
      CGFloat x = _scrollView.contentOffset.x;
      [self _forceDispatchNextScrollEvent];
      _scrollView.contentOffset = CGPointMake(_scrollView.contentOffset.x + deltaX, _scrollView.contentOffset.y);
      if (autoscrollThreshold) {
        // If the offset WAS within the threshold of the start, animate to the start.
        if (x <= autoscrollThreshold.value()) {
          [self scrollToOffset:CGPointMake(0, _scrollView.contentOffset.y) animated:YES];
        }
      }
    }
  } else {
    CGRect newFrame = _firstVisibleView.frame;
    CGFloat deltaY = newFrame.origin.y - _prevFirstVisibleFrame.origin.y;
    if (ABS(deltaY) > 0.5) {
      CGFloat y = _scrollView.contentOffset.y;
      [self _forceDispatchNextScrollEvent];
      _scrollView.contentOffset = CGPointMake(_scrollView.contentOffset.x, _scrollView.contentOffset.y + deltaY);
      if (autoscrollThreshold) {
        // If the offset WAS within the threshold of the start, animate to the start.
        if (y <= autoscrollThreshold.value()) {
          [self scrollToOffset:CGPointMake(_scrollView.contentOffset.x, 0) animated:YES];
        }
      }
    }
  }
}

#pragma mark Apple TV swipe and focus handling

#if TARGET_OS_TV
- (void)sendFocusEvent
{
  self->_eventEmitter->onFocus();
}

- (void)sendBlurEvent
{
  self->_eventEmitter->onBlur();
}

// Focus marker helper: traverses view hierarchy to find either scrollSnapAlign
// or scrollSnapOffset. Returns the view that has the property via the output
// parameter and the marker type via outAlign/outOffset (exactly one non-nil on
// return). Walk is inner→outer, latest marker wins (same as PR-1068's
// scrollSnapAlign behavior). On a single view declaring both, scrollSnapOffset
// wins as the more specific config.
- (UIView *)findScrollSnapInView:(UIView *)view outAlign:(NSString **)outAlign outOffset:(NSNumber **)outOffset
{
  UIView *testView = view;
  UIView *snapTarget;
  NSString *align;
  NSNumber *offset;

  while (testView && testView != self) {
    if (![testView isKindOfClass:RCTViewComponentView.class]) {
      testView = [testView superview];
      continue;
    }
    RCTViewComponentView *componentView = (RCTViewComponentView *)testView;

    const auto &viewProps = static_cast<const facebook::react::BaseViewProps &>(*componentView.props);
    if (viewProps.scrollSnapOffset.has_value()) {
      offset = @(viewProps.scrollSnapOffset.value());
      align = nil;
      snapTarget = componentView;
    } else if (viewProps.scrollSnapAlign.has_value() && !viewProps.scrollSnapAlign.value().empty()) {
      align = [NSString stringWithUTF8String:viewProps.scrollSnapAlign.value().c_str()];
      offset = nil;
      snapTarget = componentView;
    }

    testView = [testView superview];
  }
  *outAlign = align;
  *outOffset = offset;
  return snapTarget;
}

- (void)_handleScrollSnapForFocusedView:(UIView *)focusedView
{
  const auto &scrollProps = static_cast<const ScrollViewProps &>(*_props);

  NSString *scrollSnapAlign = nil;
  NSNumber *scrollSnapOffset = nil;
  UIView *snapTargetView = [self findScrollSnapInView:focusedView
                                             outAlign:&scrollSnapAlign
                                            outOffset:&scrollSnapOffset];
  if (snapTargetView == nil || (scrollSnapAlign == nil && scrollSnapOffset == nil)) {
    return;
  }
  RCTEnhancedScrollView *scrollView = (RCTEnhancedScrollView *)_scrollView;
  CGRect focusedFrame = [snapTargetView convertRect:snapTargetView.bounds toView:_scrollView];
  CGFloat targetOffset;
  CGFloat snapToItemPadding = scrollProps.snapToItemPadding;

  BOOL isHorizontalSnap = _scrollView.contentSize.width > self.frame.size.width;
  // Determine axis-specific properties
  CGFloat viewportSize, focusedOrigin, focusedSize, currentOffset, maxContentSize;
  if (isHorizontalSnap) {
    viewportSize = scrollView.bounds.size.width;
    focusedOrigin = focusedFrame.origin.x;
    focusedSize = focusedFrame.size.width;
    currentOffset = scrollView.contentOffset.x;
    maxContentSize = scrollView.contentSize.width;
  } else {
    viewportSize = scrollView.bounds.size.height;
    focusedOrigin = focusedFrame.origin.y;
    focusedSize = focusedFrame.size.height;
    currentOffset = scrollView.contentOffset.y;
    maxContentSize = scrollView.contentSize.height;
  }

  if (scrollSnapOffset != nil) {
    // Per-item pixel offset path: land the snap target's leading edge
    // at viewport coordinate = scrollSnapOffset.
    targetOffset = focusedOrigin - scrollSnapOffset.doubleValue;
  } else if ([scrollSnapAlign isEqualToString:@"start"]) {
    targetOffset = focusedOrigin - snapToItemPadding;
  } else if ([scrollSnapAlign isEqualToString:@"center"]) {
    CGFloat viewportCenter = viewportSize / 2;
    CGFloat focusedCenter = focusedOrigin + (focusedSize / 2);
    targetOffset = focusedCenter - viewportCenter + (snapToItemPadding / 2);
  } else if ([scrollSnapAlign isEqualToString:@"end"]) {
    targetOffset = (focusedOrigin + focusedSize) - viewportSize + snapToItemPadding;
  } else {
    targetOffset = currentOffset;
  }

  // Apply snap-to-interval if configured
  if (scrollView.snapToInterval > 0) {
    CGFloat interval = scrollView.snapToInterval;
    targetOffset = floor(targetOffset / interval) * interval;
  }

  // Clamp to valid range
  CGFloat maxOffset = MAX(maxContentSize - viewportSize, 0);
  targetOffset = MAX(0, MIN(targetOffset, maxOffset));
  CGPoint targetContentOffset = isHorizontalSnap ? CGPointMake(targetOffset, scrollView.contentOffset.y)
                                                 : CGPointMake(scrollView.contentOffset.x, targetOffset);
  // Where the focused item should snap to. We don't scroll to it here: this view's
  // scrollViewWillEndDragging:withVelocity:targetContentOffset: override sets
  // *targetContentOffset = preferredContentOffset. On tvOS the focus engine routes its
  // focus-driven scroll through that delegate, so the item snaps to this offset via the
  // engine's own scroll, even when it's already on screen. An explicit setContentOffset here
  // would just scroll a second time.
  // https://developer.apple.com/documentation/uikit/uiscrollviewdelegate/scrollviewwillenddragging(_:withvelocity:targetcontentoffset:)
  // https://developer.apple.com/forums/thread/22103?answerId=73300022#73300022
  self.preferredContentOffset = targetContentOffset;
  if (!scrollProps.scrollAnimationEnabled) {
    // Animations off: RCTEnhancedScrollView.didUpdateFocusInContext blocks the engine's
    // scroll, so the delegate never fires — set the offset directly.
    scrollView.contentOffset = targetContentOffset;
  }
}

- (void)didUpdateFocusInContext:(UIFocusUpdateContext *)context
       withAnimationCoordinator:(UIFocusAnimationCoordinator *)coordinator
{
  self.preferredContentOffset = NO_PREFERRED_CONTENT_OFFSET;
  const auto &scrollProps = static_cast<const ScrollViewProps &>(*_props);
  BOOL hasItemSnapAlignment = scrollProps.snapToAlignment == ScrollViewSnapToAlignment::Item;
  if (context.previouslyFocusedView == context.nextFocusedView) {
    return;
  }
  if (!_props->isTVSelectable && !hasItemSnapAlignment) {
    if (!scrollProps.scrollAnimationEnabled && [context.nextFocusedView isDescendantOfView:_scrollView]) {
      // When animations are disabled and there's no snap alignment, manually scroll
      // the focused view into view instantly. We can't let UIScrollView's default
      // focus handling do this because it uses deceleration (timer-based) that can't
      // be blocked by the animation-blocking layer.
      CGRect targetRect = [context.nextFocusedView convertRect:context.nextFocusedView.bounds toView:_scrollView];
      [_scrollView scrollRectToVisible:targetRect animated:NO];
    }
    return;
  }
  if (_props->isTVSelectable && context.nextFocusedView == self) {
    [self becomeFirstResponder];
    [self addSwipeGestureRecognizers];
    [self sendFocusEvent];
    // if we enter the scroll view from different view then block first touch event since it is the event that triggered
    // the focus
    _blockFirstTouch = (unsigned long)context.focusHeading != 0;
    [self addArrowsListeners];
  } else if (_props->isTVSelectable && context.previouslyFocusedView == self) {
    [self removeArrowsListeners];
    [self sendBlurEvent];
    [self removeSwipeGestureRecognizers];
    [self resignFirstResponder];
    // If scrolling is enabled:
    // - Scroll to the top when moving up and to the bottom when moving down.
    // - Similarly, scroll towards leading edge when moving towards leading edge and to the trailing edge when moving
    // towards the trailing edge.
    BOOL isRTL = [[RCTI18nUtil sharedInstance] isRTL];
    BOOL isMovingTowardsLeadingEdge =
        (isRTL ? context.focusHeading == UIFocusHeadingRight : context.focusHeading == UIFocusHeadingLeft);
    BOOL isMovingTowardsTrailingEdge =
        (isRTL ? context.focusHeading == UIFocusHeadingLeft : context.focusHeading == UIFocusHeadingRight);
    RCTEnhancedScrollView *scrollView = (RCTEnhancedScrollView *)_scrollView;
    if (scrollView.isScrollEnabled) {
      if (context.focusHeading == UIFocusHeadingUp && scrollView.snapToStart) {
        [self scrollToVerticalOffset:0.0];
      } else if (context.focusHeading == UIFocusHeadingDown && scrollView.snapToEnd) {
        [self scrollToVerticalOffset:scrollView.contentSize.height];
      } else if (isMovingTowardsLeadingEdge && scrollView.snapToStart) {
        [self scrollToHorizontalOffset:0.0];
      } else if (isMovingTowardsTrailingEdge && scrollView.snapToEnd) {
        [self scrollToHorizontalOffset:scrollView.contentSize.width];
      }
    }
  } else if ([context.nextFocusedView isDescendantOfView:_scrollView]) {
    [self _handleScrollSnapForFocusedView:context.nextFocusedView];
  }
}

- (void)addArrowsListeners
{
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(handleTVNavigationEventNotification:)
                                               name:RCTTVNavigationEventNotificationName
                                             object:nil];
}

- (void)removeArrowsListeners
{
  [[NSNotificationCenter defaultCenter] removeObserver:self name:RCTTVNavigationEventNotificationName object:nil];
}

- (void)handleTVNavigationEventNotification:(NSNotification *)notif
{
  NSArray *supportedEvents = @[ RCTTVRemoteEventUp, RCTTVRemoteEventDown, RCTTVRemoteEventLeft, RCTTVRemoteEventRight ];

  if (notif.object == nil || notif.object[RCTTVNavigationEventNotificationKeyEventType] == nil ||
      ![supportedEvents containsObject:notif.object[RCTTVNavigationEventNotificationKeyEventType]]) {
    return;
  }

  if (_blockFirstTouch) {
    _blockFirstTouch = NO;
    return;
  }

  BOOL isHorizontal = _scrollView.contentSize.width > self.frame.size.width;
  if (!isHorizontal) {
    if ([notif.object[RCTTVNavigationEventNotificationKeyEventType] isEqual:RCTTVRemoteEventDown]) {
      [self swipedDown];
      return;
    }

    if ([notif.object[RCTTVNavigationEventNotificationKeyEventType] isEqual:RCTTVRemoteEventUp]) {
      [self swipedUp];
      return;
    }
  }

  if ([notif.object[RCTTVNavigationEventNotificationKeyEventType] isEqual:RCTTVRemoteEventLeft]) {
    [self swipedLeft];
    return;
  }

  if ([notif.object[RCTTVNavigationEventNotificationKeyEventType] isEqual:RCTTVRemoteEventRight]) {
    [self swipedRight];
    return;
  }
}

- (BOOL)shouldUpdateFocusInContext:(UIFocusUpdateContext *)context
{
  // If the previously focused item is this view and scrolling is disabled, defer to the superclass
  if (context.previouslyFocusedItem == self && !self.scrollView.isScrollEnabled) {
    return [super shouldUpdateFocusInContext:context];
  }

  // Determine if the layout is Right-to-Left
  BOOL isRTL = [[RCTI18nUtil sharedInstance] isRTL];
  BOOL isHorizontal = _scrollView.contentSize.width > self.frame.size.width;
  // Adjust for horizontal scrolling with RTL support
  if (isHorizontal) {
    BOOL isMovingTowardsLeadingEdge =
        (isRTL ? context.focusHeading == UIFocusHeadingRight : context.focusHeading == UIFocusHeadingLeft);
    BOOL isMovingTowardsTrailingEdge =
        (isRTL ? context.focusHeading == UIFocusHeadingLeft : context.focusHeading == UIFocusHeadingRight);

    BOOL isScrollingToLeading = (isMovingTowardsLeadingEdge && self.scrollView.contentOffset.x > 0);
    BOOL isScrollingToTrailing =
        (isMovingTowardsTrailingEdge &&
         self.scrollView.contentOffset.x <
             self.scrollView.contentSize.width - MAX(self.scrollView.visibleSize.width, 1));

    if (isScrollingToLeading || isScrollingToTrailing) {
      return (context.nextFocusedItem && [UIFocusSystem environment:self containsEnvironment:context.nextFocusedItem]);
    }
  } else {
    // Handle vertical scrolling as before
    BOOL isMovingUp = (context.focusHeading == UIFocusHeadingUp && self.scrollView.contentOffset.y > 0);
    BOOL isMovingDown =
        (context.focusHeading == UIFocusHeadingDown &&
         self.scrollView.contentOffset.y <
             self.scrollView.contentSize.height - MAX(self.scrollView.visibleSize.height, 1));

    if (isMovingUp || isMovingDown) {
      return (context.nextFocusedItem && [UIFocusSystem environment:self containsEnvironment:context.nextFocusedItem]);
    }
  }
  return [super shouldUpdateFocusInContext:context];
}

- (NSInteger)swipeVerticalInterval
{
  RCTEnhancedScrollView *scrollView = (RCTEnhancedScrollView *)_scrollView;
  if (scrollView.snapToInterval) {
    return scrollView.snapToInterval;
  }
  return scrollView.visibleSize.height / 2;
}

- (NSInteger)swipeHorizontalInterval
{
  RCTEnhancedScrollView *scrollView = (RCTEnhancedScrollView *)_scrollView;
  if (scrollView.snapToInterval) {
    return scrollView.snapToInterval;
  }
  return scrollView.visibleSize.width / 2;
}

- (NSTimeInterval)swipeDuration
{
  auto pressDuration = _props->tvParallaxProperties.pressDuration;
  auto duration = pressDuration.has_value() ? pressDuration.value() : TV_DEFAULT_SWIPE_DURATION;
  if (duration == 0.0) {
    duration = TV_DEFAULT_SWIPE_DURATION;
  }
  return duration;
}

- (void)scrollToVerticalOffset:(CGFloat)yOffset
{
  _blockFirstTouch = NO;
  dispatch_async(dispatch_get_main_queue(), ^{
    CGFloat limitedOffset = yOffset;

    // Ensure content size and visible size are non-negative
    CGFloat contentHeight = MAX(self.scrollView.contentSize.height, 0.0);
    CGFloat visibleHeight = MAX(self.scrollView.visibleSize.height, 0.0);

    // Compute the maximum offset, ensuring it's non-negative
    CGFloat maxOffset = MAX(contentHeight - visibleHeight, 0.0);

    // Clamp the offset within valid bounds
    limitedOffset = MAX(limitedOffset, 0.0);
    limitedOffset = MIN(limitedOffset, maxOffset);

    const auto &scrollProps = static_cast<const ScrollViewProps &>(*self->_props);
    if (scrollProps.scrollAnimationEnabled) {
      [UIView animateWithDuration:[self swipeDuration]
                       animations:^{
                         self.scrollView.contentOffset = CGPointMake(self.scrollView.contentOffset.x, limitedOffset);
                       }];
    } else {
      self.scrollView.contentOffset = CGPointMake(self.scrollView.contentOffset.x, limitedOffset);
    }
  });
}

- (void)scrollToHorizontalOffset:(CGFloat)xOffset
{
  _blockFirstTouch = NO;
  dispatch_async(dispatch_get_main_queue(), ^{
    CGFloat limitedOffset = xOffset;

    // Ensure content size and visible size are non-negative
    CGFloat contentWidth = MAX(self.scrollView.contentSize.width, 0.0);
    CGFloat visibleWidth = MAX(self.scrollView.visibleSize.width, 0.0);

    // Compute the maximum offset, ensuring it's non-negative
    CGFloat maxOffset = MAX(contentWidth - visibleWidth, 0.0);

    // Clamp the offset within valid bounds
    limitedOffset = MAX(limitedOffset, 0.0);
    limitedOffset = MIN(limitedOffset, maxOffset);

    const auto &scrollProps = static_cast<const ScrollViewProps &>(*self->_props);
    if (scrollProps.scrollAnimationEnabled) {
      [UIView animateWithDuration:[self swipeDuration]
                       animations:^{
                         self.scrollView.contentOffset = CGPointMake(limitedOffset, self.scrollView.contentOffset.y);
                       }];
    } else {
      self.scrollView.contentOffset = CGPointMake(limitedOffset, self.scrollView.contentOffset.y);
    }
  });
}

- (void)swipedUp
{
  if (!self.scrollView.scrollEnabled) {
    return;
  }

  CGFloat newOffset = self.scrollView.contentOffset.y - [self swipeVerticalInterval];
  // NSLog(@"Swiped up to %f", newOffset);
  [self scrollToVerticalOffset:newOffset];
}

- (void)swipedDown
{
  if (!self.scrollView.scrollEnabled) {
    return;
  }

  CGFloat newOffset = self.scrollView.contentOffset.y + [self swipeVerticalInterval];
  // NSLog(@"Swiped down to %f", newOffset);
  [self scrollToVerticalOffset:newOffset];
}

- (void)swipedLeft
{
  if (!self.scrollView.scrollEnabled) {
    return;
  }

  BOOL isRTL = [[RCTI18nUtil sharedInstance] isRTL];
  NSInteger horizontalInterval = [self swipeHorizontalInterval];
  CGFloat newOffset = self.scrollView.contentOffset.x + (isRTL ? horizontalInterval : -horizontalInterval);
  // NSLog(@"Swiped left to %f", newOffset);
  [self scrollToHorizontalOffset:newOffset];
}

- (void)swipedRight
{
  if (!self.scrollView.scrollEnabled) {
    return;
  }

  BOOL isRTL = [[RCTI18nUtil sharedInstance] isRTL];
  NSInteger horizontalInterval = [self swipeHorizontalInterval];
  CGFloat newOffset = self.scrollView.contentOffset.x + (isRTL ? -horizontalInterval : horizontalInterval);
  // NSLog(@"Swiped right to %f", newOffset);
  [self scrollToHorizontalOffset:newOffset];
}

- (void)addSwipeGestureRecognizers
{
  [self addSwipeGestureRecognizerWithSelector:@selector(swipedUp)
                                    direction:UISwipeGestureRecognizerDirectionUp
                                         name:RCTTVRemoteEventSwipeUp];
  [self addSwipeGestureRecognizerWithSelector:@selector(swipedDown)
                                    direction:UISwipeGestureRecognizerDirectionDown
                                         name:RCTTVRemoteEventSwipeDown];
  [self addSwipeGestureRecognizerWithSelector:@selector(swipedLeft)
                                    direction:UISwipeGestureRecognizerDirectionLeft
                                         name:RCTTVRemoteEventSwipeLeft];
  [self addSwipeGestureRecognizerWithSelector:@selector(swipedRight)
                                    direction:UISwipeGestureRecognizerDirectionRight
                                         name:RCTTVRemoteEventSwipeRight];
}

- (void)addSwipeGestureRecognizerWithSelector:(nonnull SEL)selector
                                    direction:(UISwipeGestureRecognizerDirection)direction
                                         name:(NSString *)name
{
  UISwipeGestureRecognizer *recognizer = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:selector];
  recognizer.direction = direction;

  _tvRemoteGestureRecognizers[name] = recognizer;
  [self.scrollView addGestureRecognizer:recognizer];
}

- (void)removeSwipeGestureRecognizers
{
  NSArray *names = [self->_tvRemoteGestureRecognizers allKeys];
  for (NSString *name in names) {
    UIGestureRecognizer *r = self->_tvRemoteGestureRecognizers[name];
    [self.scrollView removeGestureRecognizer:r];
    [self->_tvRemoteGestureRecognizers removeObjectForKey:name];
  }
}
#endif // TARGET_OS_TV

#pragma mark - RCTVirtualViewContainerProtocol

- (RCTVirtualViewContainerState *)virtualViewContainerState
{
  if (!_virtualViewContainerState) {
    _virtualViewContainerState = [[RCTVirtualViewContainerState alloc] initWithScrollView:self];
  }
  return _virtualViewContainerState;
}

@end

Class<RCTComponentViewProtocol> RCTScrollViewCls(void)
{
  return RCTScrollViewComponentView.class;
}
