#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#define HBT_DOMAIN CFSTR("com.pizzasdu83.homebartint")
#define HBT_NOTIFY "com.pizzasdu83.homebartint/reload"
#define HBT_LOGPATH @"/var/mobile/Documents/HomeBarTint-classdump.txt"
#define HBT_ORIENT_LOGPATH @"/var/mobile/Documents/HomeBarTint-orientation.txt"

// ---- Preference state (refreshed on darwin notification) ----
static BOOL hbtEnabled = YES;
static BOOL hbtIsGradient = NO;
static UIColor *hbtColor1;
static UIColor *hbtColor2;
static CGFloat hbtAngleDegrees = 0.0f;
static CGFloat hbtNormalOpacity = 1.0f;
static CGFloat hbtDimmedOpacityPref = 0.4f;
static CGFloat hbtBarWidthPortrait = 150.0f;
static CGFloat hbtBarWidthLandscape = 150.0f;
static BOOL hbtImageEnabled = NO;
static BOOL hbtImageStretch = NO;
static UIImage *hbtImage;                 // decoded custom image (nil if none)
static long long hbtImageVersion = -1;    // stamp written by the prefs when the image changes

static CGFloat HBTReadChannel(CFStringRef key, CGFloat fallback) {
    CFPropertyListRef ref = CFPreferencesCopyAppValue(key, HBT_DOMAIN);
    if (!ref) return fallback;
    CGFloat value = [(__bridge id)ref floatValue];
    CFRelease(ref);
    return value;
}

// Returns nil if the string isn't a valid 6-digit hex color, so callers can
// fall back to the RGB sliders instead.
static UIColor *HBTColorFromHex(NSString *hex) {
    if (!hex) return nil;
    NSString *s = [hex stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s hasPrefix:@"#"]) s = [s substringFromIndex:1];
    if (s.length != 6) return nil;
    unsigned int rgbValue = 0;
    NSScanner *scanner = [NSScanner scannerWithString:s];
    if (![scanner scanHexInt:&rgbValue] || !scanner.isAtEnd) return nil;
    CGFloat r = ((rgbValue & 0xFF0000) >> 16) / 255.0f;
    CGFloat g = ((rgbValue & 0x00FF00) >> 8) / 255.0f;
    CGFloat b = (rgbValue & 0x0000FF) / 255.0f;
    return [UIColor colorWithRed:r green:g blue:b alpha:1.0f];
}

static UIColor *HBTReadColor(CFStringRef hexKey, CFStringRef rKey, CFStringRef gKey,
                              CFStringRef bKey, CGFloat rDefault, CGFloat gDefault, CGFloat bDefault) {
    CFPropertyListRef hexRef = CFPreferencesCopyAppValue(hexKey, HBT_DOMAIN);
    UIColor *fromHex = hexRef ? HBTColorFromHex((__bridge NSString *)hexRef) : nil;
    if (hexRef) CFRelease(hexRef);
    if (fromHex) return fromHex;

    return [UIColor colorWithRed:HBTReadChannel(rKey, rDefault) / 255.0f
                            green:HBTReadChannel(gKey, gDefault) / 255.0f
                             blue:HBTReadChannel(bKey, bDefault) / 255.0f
                            alpha:1.0f];
}

static void HBTLoadPrefs(void) {
    CFPreferencesAppSynchronize(HBT_DOMAIN);

    CFPropertyListRef enabledRef = CFPreferencesCopyAppValue(CFSTR("Enabled"), HBT_DOMAIN);
    hbtEnabled = enabledRef ? [(__bridge id)enabledRef boolValue] : YES;
    if (enabledRef) CFRelease(enabledRef);

    CFPropertyListRef gradRef = CFPreferencesCopyAppValue(CFSTR("GradientEnabled"), HBT_DOMAIN);
    hbtIsGradient = gradRef ? [(__bridge id)gradRef boolValue] : NO;
    if (gradRef) CFRelease(gradRef);

    hbtColor1 = HBTReadColor(CFSTR("Color1Hex"), CFSTR("Color1R"), CFSTR("Color1G"), CFSTR("Color1B"), 255, 255, 255);
    hbtColor2 = HBTReadColor(CFSTR("Color2Hex"), CFSTR("Color2R"), CFSTR("Color2G"), CFSTR("Color2B"), 0, 122, 255);

    CFPropertyListRef angleRef = CFPreferencesCopyAppValue(CFSTR("Angle"), HBT_DOMAIN);
    hbtAngleDegrees = angleRef ? [(__bridge id)angleRef floatValue] : 0.0f;
    if (angleRef) CFRelease(angleRef);

    hbtNormalOpacity = HBTReadChannel(CFSTR("NormalOpacity"), 100.0f) / 100.0f;
    hbtDimmedOpacityPref = HBTReadChannel(CFSTR("DimmedOpacity"), 40.0f) / 100.0f;

    CFPropertyListRef imgEnRef = CFPreferencesCopyAppValue(CFSTR("ImageEnabled"), HBT_DOMAIN);
    hbtImageEnabled = imgEnRef ? [(__bridge id)imgEnRef boolValue] : NO;
    if (imgEnRef) CFRelease(imgEnRef);

    CFPropertyListRef imgStRef = CFPreferencesCopyAppValue(CFSTR("ImageStretch"), HBT_DOMAIN);
    hbtImageStretch = imgStRef ? [(__bridge id)imgStRef boolValue] : NO;
    if (imgStRef) CFRelease(imgStRef);

    // The image itself is only re-read/decoded when its version stamp changes,
    // because this function also runs on the 1s poll tick.
    CFPropertyListRef imgVerRef = CFPreferencesCopyAppValue(CFSTR("ImageVersion"), HBT_DOMAIN);
    long long imgVersion = imgVerRef ? [(__bridge id)imgVerRef longLongValue] : 0;
    if (imgVerRef) CFRelease(imgVerRef);
    if (imgVersion != hbtImageVersion) {
        hbtImageVersion = imgVersion;
        hbtImage = nil;
        CFPropertyListRef dataRef = CFPreferencesCopyAppValue(CFSTR("ImageData"), HBT_DOMAIN);
        if (dataRef && CFGetTypeID(dataRef) == CFDataGetTypeID()) {
            hbtImage = [UIImage imageWithData:(__bridge NSData *)dataRef];
        }
        if (dataRef) CFRelease(dataRef);
    }

    hbtBarWidthPortrait = HBTReadChannel(CFSTR("BarWidth"), 150.0f);
    hbtBarWidthLandscape = HBTReadChannel(CFSTR("BarWidthLandscape"), 150.0f);
}

// Best-effort landscape detection for the view hosting the home bar.
// SpringBoard can rotate a window's bounds, rotate a parent view with a
// transform, or leave everything in portrait and only change the active app
// orientation, so we check several independent signals and accept any of them.
static BOOL HBTIsLandscape(UIView *view, NSString **debugOut) {
    UIWindow *window = view.window;
    BOOL sFixed = NO, sScene = NO, sBounds = NO, sTransform = NO, sSpringBoard = NO;
    long sbOrient = 0;

    if (window) {
        // 1) Where does the view's own x-axis point in the fixed (always
        //    portrait) screen space? Mostly vertical => rotated => landscape.
        UIScreen *screen = window.screen;
        if (screen) {
            id<UICoordinateSpace> fixed = screen.fixedCoordinateSpace;
            CGPoint a = [view convertPoint:CGPointZero toCoordinateSpace:fixed];
            CGPoint b = [view convertPoint:CGPointMake(100.0, 0.0) toCoordinateSpace:fixed];
            sFixed = fabs(b.y - a.y) > fabs(b.x - a.x);
        }
        // 2) Window scene orientation.
        UIWindowScene *scene = window.windowScene;
        if (scene) sScene = UIInterfaceOrientationIsLandscape(scene.interfaceOrientation);
        // 3) Window bounds wider than tall.
        sBounds = window.bounds.size.width > window.bounds.size.height;
        // 4) Window rotated by roughly 90 degrees.
        sTransform = fabs(window.transform.b) > 0.5;
    }

    // 5) SpringBoard's own notion of the active app orientation.
    SEL sel = NSSelectorFromString(@"activeInterfaceOrientation");
    if ([UIApplication.sharedApplication respondsToSelector:sel]) {
        sbOrient = ((long (*)(id, SEL))objc_msgSend)(UIApplication.sharedApplication, sel);
        sSpringBoard = (sbOrient == 3 || sbOrient == 4);
    }

    BOOL landscape = sFixed || sScene || sBounds || sTransform || sSpringBoard;
    if (debugOut) {
        *debugOut = [NSString stringWithFormat:
            @"landscape=%d fixed=%d scene=%d bounds=%d transform=%d springboard=%d(%ld) window=%@",
            landscape, sFixed, sScene, sBounds, sTransform, sSpringBoard, sbOrient,
            window ? NSStringFromCGRect(window.bounds) : @"nil"];
    }
    return landscape;
}

// Writes a short history to HBT_ORIENT_LOGPATH whenever the detected state or
// computed size changes (not on every poll tick). Safe to delete once the
// landscape behaviour is confirmed.
static void HBTLogOrientation(NSString *debug, CGSize viewSize, CGFloat finalWidth, CGFloat requested) {
    static NSString *lastSig;
    static NSMutableArray<NSString *> *history;
    NSString *sig = [NSString stringWithFormat:@"%@|%.0f|%.0f|%.0f|%.0f",
                     debug, viewSize.width, viewSize.height, finalWidth, requested];
    if ([sig isEqualToString:lastSig]) return;
    lastSig = sig;
    if (!history) history = [NSMutableArray array];
    [history addObject:[NSString stringWithFormat:
        @"[%.0f] %@ view=%.0fx%.0f requestedWidth=%.0f finalWidth=%.0f",
        CFAbsoluteTimeGetCurrent(), debug, viewSize.width, viewSize.height, requested, finalWidth]];
    while (history.count > 20) [history removeObjectAtIndex:0];
    [[history componentsJoinedByString:@"\n"] writeToFile:HBT_ORIENT_LOGPATH
                                                atomically:YES
                                                  encoding:NSUTF8StringEncoding
                                                     error:nil];
}

// Converts an angle in degrees to CAGradientLayer start/end points (unit square).
static void HBTGradientPointsForAngle(CGFloat degrees, CGPoint *start, CGPoint *end) {
    CGFloat radians = degrees * (CGFloat)M_PI / 180.0f;
    CGFloat dx = cosf(radians), dy = sinf(radians);
    *start = CGPointMake(0.5f - dx * 0.5f, 0.5f - dy * 0.5f);
    *end   = CGPointMake(0.5f + dx * 0.5f, 0.5f + dy * 0.5f);
}

// ---- Overlay that paints the pill shape ----
static const void *HBTOverlayKey = &HBTOverlayKey;
static const void *HBTDimmedKey = &HBTDimmedKey;

static CFAbsoluteTime hbtLastTouchTime = 0;
static const CFTimeInterval kHBTIdleDimDelay = 1.5;

// Layer that shows the custom image inside the (rounded) overlay.
static const void *HBTImageLayerKey = &HBTImageLayerKey;

static void HBTSyncImageLayer(CAGradientLayer *overlay, CGSize size, BOOL useImage) {
    CALayer *imageLayer = objc_getAssociatedObject(overlay, HBTImageLayerKey);
    if (!useImage) {
        if (imageLayer) imageLayer.hidden = YES;
        overlay.masksToBounds = NO;
        return;
    }
    if (!imageLayer) {
        imageLayer = [CALayer layer];
        imageLayer.masksToBounds = YES;
        [overlay addSublayer:imageLayer];
        objc_setAssociatedObject(overlay, HBTImageLayerKey, imageLayer, OBJC_ASSOCIATION_RETAIN);
    }
    imageLayer.hidden = NO;
    overlay.masksToBounds = YES;   // clips the image to the pill's rounded corners
    imageLayer.frame = CGRectMake(0.0f, 0.0f, size.width, size.height);
    imageLayer.contentsGravity = hbtImageStretch ? kCAGravityResize : kCAGravityResizeAspectFill;
    id contents = (__bridge id)hbtImage.CGImage;
    if (imageLayer.contents != contents) imageLayer.contents = contents;
    imageLayer.contentsScale = hbtImage.scale;
}

static void HBTApplyOverlay(UIView *pillView) {
    if (!pillView) return;

    CAGradientLayer *overlay = objc_getAssociatedObject(pillView, HBTOverlayKey);
    if (!hbtEnabled) {
        if (overlay && !overlay.hidden) {
            [CATransaction begin];
            [CATransaction setCompletionBlock:^{ overlay.hidden = YES; }];
            CABasicAnimation *fadeOut = [CABasicAnimation animationWithKeyPath:@"opacity"];
            fadeOut.fromValue = @(overlay.opacity);
            fadeOut.toValue = @0.0;
            fadeOut.duration = 0.2;
            overlay.opacity = 0.0f;
            [overlay addAnimation:fadeOut forKey:@"hbtFadeOut"];
            [CATransaction commit];
        }
        // Restore whatever native rendering subviews draw the stock pill.
        for (UIView *sub in pillView.subviews) sub.hidden = NO;
        return;
    }

    BOOL isNewOverlay = (overlay == nil);
    if (isNewOverlay) {
        overlay = [CAGradientLayer layer];
        overlay.opacity = 0.0f;
        [pillView.layer addSublayer:overlay];
        objc_setAssociatedObject(pillView, HBTOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN);
    }
    BOOL wasHidden = overlay.hidden;
    overlay.hidden = NO;
    // Force front-most regardless of when/how native content gets (re)added to
    // this layer on subsequent layout passes.
    overlay.zPosition = 1000;

    // Hide the native pill's own rendering subviews (whatever their class),
    // rather than only painting over them - otherwise the stock white/adaptive
    // pill stays visible underneath until its own fade-out finishes. These are
    // purely cosmetic child views; SBHomeGrabberView itself (not these
    // children) is what handles the system gesture, so hiding them is safe.
    for (UIView *sub in pillView.subviews) sub.hidden = YES;

    // SAFETY: never trust pillView.bounds directly. On-device, the hooked view
    // can temporarily grow far beyond the visible pill (e.g. to host a larger
    // touch-catching area for system gestures). If we ever painted that full
    // area, it would blank out whatever is behind it - including foreground
    // app content. So we always compute a small pill-shaped rect ourselves,
    // anchored at the bottom-center of whatever bounds we're given, capped at
    // a sane maximum size, and never larger than the view actually is.
    NSString *orientDebug = nil;
    BOOL isLandscape = HBTIsLandscape(pillView, &orientDebug);
    CGFloat maxPillWidth = isLandscape ? hbtBarWidthLandscape : hbtBarWidthPortrait;
    CGFloat pillHeight = 5.0f;
    CGFloat viewW = pillView.bounds.size.width;
    CGFloat viewH = pillView.bounds.size.height;
    CGFloat w = MIN(maxPillWidth, viewW);
    CGFloat h = MIN(pillHeight, viewH);
    CGRect targetRect = CGRectMake((viewW - w) * 0.5f, MAX(0, viewH - h - 8.0f), w, h);
    HBTLogOrientation(orientDebug, pillView.bounds.size, w, maxPillWidth);

    BOOL useImage = (hbtImageEnabled && hbtImage != nil);

    NSArray *newColors;
    CGPoint newStart, newEnd;
    if (useImage) {
        // The image layer paints the pill; keep the gradient layer transparent.
        newColors = @[(id)[UIColor clearColor].CGColor, (id)[UIColor clearColor].CGColor];
        newStart = CGPointMake(0, 0.5f);
        newEnd = CGPointMake(1, 0.5f);
    } else if (hbtIsGradient) {
        newColors = @[(id)hbtColor1.CGColor, (id)hbtColor2.CGColor];
        HBTGradientPointsForAngle(hbtAngleDegrees, &newStart, &newEnd);
    } else {
        newColors = @[(id)hbtColor1.CGColor, (id)hbtColor1.CGColor];
        newStart = CGPointMake(0, 0.5f);
        newEnd = CGPointMake(1, 0.5f);
    }

    // First appearance: set geometry/colors immediately (no animation), then
    // fade opacity in. Animating "colors" from its default nil value can
    // otherwise fail to render at all instead of just skipping the transition.
    if (isNewOverlay) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        overlay.frame = targetRect;
        overlay.cornerRadius = h * 0.5f;
        overlay.colors = newColors;
        overlay.startPoint = newStart;
        overlay.endPoint = newEnd;
        HBTSyncImageLayer(overlay, CGSizeMake(w, h), useImage);
        [CATransaction commit];

        [CATransaction begin];
        [CATransaction setAnimationDuration:0.25];
        overlay.opacity = hbtNormalOpacity;
        [CATransaction commit];
    } else {
        [CATransaction begin];
        [CATransaction setAnimationDuration:0.25];
        [CATransaction setAnimationTimingFunction:
            [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]];
        overlay.frame = targetRect;
        overlay.cornerRadius = h * 0.5f;
        overlay.colors = newColors;
        overlay.startPoint = newStart;
        overlay.endPoint = newEnd;
        HBTSyncImageLayer(overlay, CGSizeMake(w, h), useImage);
        if (wasHidden) {
            overlay.opacity = hbtNormalOpacity;
        }
        [CATransaction commit];
    }
}

// ---- Touch feedback: slight scale-up while pressed, back to normal on release.
static void HBTHandleTouchDown(UIView *pillView) {
    CAGradientLayer *overlay = objc_getAssociatedObject(pillView, HBTOverlayKey);
    if (!overlay || overlay.hidden) return;
    objc_setAssociatedObject(pillView, HBTDimmedKey, @NO, OBJC_ASSOCIATION_RETAIN);
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.15];
    [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]];
    overlay.transform = CATransform3DMakeScale(1.15f, 1.3f, 1.0f);
    overlay.opacity = hbtNormalOpacity;
    [CATransaction commit];
}

static void HBTHandleTouchUp(UIView *pillView) {
    CAGradientLayer *overlay = objc_getAssociatedObject(pillView, HBTOverlayKey);
    if (!overlay) return;
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.2];
    [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]];
    overlay.transform = CATransform3DIdentity;
    [CATransaction commit];
}

// ---- Idle dim: called from the existing 1s poll tick.
static void HBTApplyIdleDim(UIView *pillView) {
    CAGradientLayer *overlay = objc_getAssociatedObject(pillView, HBTOverlayKey);
    if (!overlay || overlay.hidden || !hbtEnabled) return;
    BOOL alreadyDimmed = [objc_getAssociatedObject(pillView, HBTDimmedKey) boolValue];
    CFTimeInterval idleFor = CFAbsoluteTimeGetCurrent() - hbtLastTouchTime;
    if (!alreadyDimmed && idleFor >= kHBTIdleDimDelay) {
        objc_setAssociatedObject(pillView, HBTDimmedKey, @YES, OBJC_ASSOCIATION_RETAIN);
        [CATransaction begin];
        [CATransaction setAnimationDuration:0.6];
        overlay.opacity = hbtDimmedOpacityPref;
        [CATransaction commit];
    }
}

// ---- Diagnostic: dump candidate class names once at launch ----
static void HBTDumpCandidateClasses(void) {
    int count = objc_getClassList(NULL, 0);
    Class *classes = (Class *)malloc(sizeof(Class) * (unsigned long)count);
    count = objc_getClassList(classes, count);
    NSMutableString *log = [NSMutableString string];
    for (int i = 0; i < count; i++) {
        NSString *name = NSStringFromClass(classes[i]);
        if ([name rangeOfString:@"Home" options:NSCaseInsensitiveSearch].location != NSNotFound &&
            ([name rangeOfString:@"Grabber"].location != NSNotFound ||
             [name rangeOfString:@"Affordance"].location != NSNotFound ||
             [name rangeOfString:@"Indicator"].location != NSNotFound ||
             [name rangeOfString:@"Pill"].location != NSNotFound)) {
            [log appendFormat:@"%@\n", name];
        }
    }
    free(classes);
    [log writeToFile:HBT_LOGPATH atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// ---- Track every live pill view so a polling fallback can re-apply colors
// even if the darwin notification never reaches SpringBoard (this device's
// SpringBoard log shows libSandy sandbox-extension issues, so cross-process
// notifications from a sandboxed Settings/TweakSettings process are not
// guaranteed to arrive). Weak references so we never keep a dead view alive.
static NSHashTable<UIView *> *hbtTrackedViews;

static void HBTTrackView(UIView *pillView) {
    if (!hbtTrackedViews) {
        hbtTrackedViews = [NSHashTable weakObjectsHashTable];
    }
    [hbtTrackedViews addObject:pillView];
}

// ---- Touch detection via our own gesture recognizer, added alongside
// whatever native recognizers already exist. touchesBegan/Ended overrides on
// the view are unreliable here since a gesture recognizer upstream likely
// claims the touch first. minimumPressDuration=0 fires on touch-down; we
// don't cancel or delay anything native, so this is purely observational.
@interface HBTTouchWatcher : NSObject <UIGestureRecognizerDelegate>
@end

@implementation HBTTouchWatcher

- (void)hbtHandle:(UILongPressGestureRecognizer *)gr {
    UIView *view = gr.view;
    if (!view) return;
    switch (gr.state) {
        case UIGestureRecognizerStateBegan:
            hbtLastTouchTime = CFAbsoluteTimeGetCurrent();
            HBTHandleTouchDown(view);
            break;
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            hbtLastTouchTime = CFAbsoluteTimeGetCurrent();
            HBTHandleTouchUp(view);
            break;
        default:
            break;
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveEvent:(UIEvent *)event {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceivePress:(UIPress *)press {
    return YES;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRequireFailureOfGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return NO;
}

@end

static HBTTouchWatcher *hbtTouchWatcher;
static const void *HBTWatcherAttachedKey = &HBTWatcherAttachedKey;

static void HBTAttachTouchWatcher(UIView *pillView) {
    if (objc_getAssociatedObject(pillView, HBTWatcherAttachedKey)) return;
    objc_setAssociatedObject(pillView, HBTWatcherAttachedKey, @YES, OBJC_ASSOCIATION_RETAIN);

    if (!hbtTouchWatcher) hbtTouchWatcher = [HBTTouchWatcher new];
    UILongPressGestureRecognizer *gr =
        [[UILongPressGestureRecognizer alloc] initWithTarget:hbtTouchWatcher action:@selector(hbtHandle:)];
    gr.minimumPressDuration = 0;
    gr.cancelsTouchesInView = NO;
    gr.delaysTouchesBegan = NO;
    gr.delaysTouchesEnded = NO;
    gr.delegate = hbtTouchWatcher;
    [pillView addGestureRecognizer:gr];
}

// ---- Known hook target, confirmed present via on-device classdump ----
@interface SBHomeGrabberView : UIView
@end

%hook SBHomeGrabberView

- (void)layoutSubviews {
    %orig;
    HBTTrackView(self);
    HBTAttachTouchWatcher(self);
    HBTApplyOverlay(self);
}

- (void)didMoveToWindow {
    %orig;
    if (self.window) {
        HBTTrackView(self);
        HBTAttachTouchWatcher(self);
        HBTApplyOverlay(self);
    }
}

%end

// Finds the tracked home bar view whose bottom strip contains this touch.
// The test is done in the pill view's OWN coordinate space (reached through the
// screen's fixed coordinate space), so it follows the bar in any orientation
// instead of assuming "bottom of the screen" in portrait terms.
static UIView *HBTViewForTouch(UITouch *touch) {
    UIWindow *touchWindow = touch.window;
    if (!touchWindow || !touchWindow.screen) return nil;
    id<UICoordinateSpace> fixed = touchWindow.screen.fixedCoordinateSpace;
    CGPoint inWindow = [touch locationInView:nil];
    CGPoint inFixed = [touchWindow convertPoint:inWindow toCoordinateSpace:fixed];

    for (UIView *v in hbtTrackedViews) {
        if (!v.window || v.hidden) continue;
        CGPoint p = [v convertPoint:inFixed fromCoordinateSpace:fixed];
        CGRect zone = CGRectMake(0.0f, v.bounds.size.height - 40.0f, v.bounds.size.width, 40.0f);
        if (CGRectContainsPoint(zone, p)) return v;
    }
    return nil;
}

%hook UIApplication


- (void)sendEvent:(UIEvent *)event {
    %orig;
    if (!hbtEnabled || hbtTrackedViews.count == 0) return;

    NSSet<UITouch *> *touches = event.allTouches;
    if (touches.count == 0) return;

    // Remember which bar each touch started on, so the release is matched to
    // it even if the finger has slid away from the bar by then.
    static NSMapTable<UITouch *, UIView *> *activeTouches;
    if (!activeTouches) activeTouches = [NSMapTable weakToWeakObjectsMapTable];

    for (UITouch *touch in touches) {
        if (touch.phase == UITouchPhaseBegan) {
            UIView *v = HBTViewForTouch(touch);
            if (!v) continue;
            [activeTouches setObject:v forKey:touch];
            hbtLastTouchTime = CFAbsoluteTimeGetCurrent();
            HBTHandleTouchDown(v);
        } else if (touch.phase == UITouchPhaseEnded || touch.phase == UITouchPhaseCancelled) {
            UIView *v = [activeTouches objectForKey:touch];
            if (!v) continue;
            [activeTouches removeObjectForKey:touch];
            hbtLastTouchTime = CFAbsoluteTimeGetCurrent();
            HBTHandleTouchUp(v);
        }
    }
}

%end

static void HBTReloadCallback(CFNotificationCenterRef center, void *observer,
                               CFStringRef name, const void *object,
                               CFDictionaryRef userInfo) {
    HBTLoadPrefs();
    // Force a re-layout pass on any live pill views next runloop turn.
}

static void HBTPollTick(CFRunLoopTimerRef timer, void *info) {
    HBTLoadPrefs();
    for (UIView *v in hbtTrackedViews) {
        HBTApplyOverlay(v);
        HBTApplyIdleDim(v);
    }
}

%ctor {
    HBTLoadPrefs();
    HBTDumpCandidateClasses();
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL, HBTReloadCallback, CFSTR(HBT_NOTIFY), NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    // Fallback path: re-check preferences once a second regardless of whether
    // the darwin notification made it across. Cheap (a couple of CFPreferences
    // reads) and immune to sandbox/IPC issues that can drop the notification.
    CFRunLoopTimerRef pollTimer = CFRunLoopTimerCreate(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent(), 1.0, 0, 0,
        HBTPollTick, NULL);
    CFRunLoopAddTimer(CFRunLoopGetMain(), pollTimer, kCFRunLoopCommonModes);
}
