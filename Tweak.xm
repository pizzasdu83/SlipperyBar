#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <ImageIO/ImageIO.h>
#import <math.h>

#define HBT_DOMAIN CFSTR("com.pizzasdu83.homebartint")
#define HBT_NOTIFY "com.pizzasdu83.homebartint/reload"
#define HBT_LOGPATH @"/var/mobile/Documents/HomeBarTint-classdump.txt"
#define HBT_ORIENT_LOGPATH @"/var/mobile/Documents/HomeBarTint-orientation.txt"
#define HBT_TREE_LOGPATH @"/var/mobile/Documents/HomeBarTint-tree.txt"
#define HBT_ERROR_LOGPATH @"/var/mobile/Documents/HomeBarTint-errors.txt"

// ---- Safety net ----
// Every entry point from the system into this tweak runs inside HBT_TRY/HBT_CATCH.
// An Objective-C exception (a failed assertion, an invalid CALayer value...) is
// caught, written with its call stack to HBT_ERROR_LOGPATH, and ignored instead of
// taking SpringBoard down.
static void HBTAppendToFile(NSString *path, NSString *text) {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (attrs.fileSize > 200 * 1024) return;   // hard cap
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [text writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [fh seekToEndOfFile];
    [fh writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

static void HBTReportException(NSString *where, NSException *e) {
    static int reported = 0;
    if (reported >= 15) return;   // don't flood the file if something repeats every second
    reported++;
    NSMutableString *s = [NSMutableString stringWithFormat:
        @"[%@] exception caught in %@\nname: %@\nreason: %@\nuserInfo: %@\n",
        [NSDate date], where, e.name, e.reason, e.userInfo];
    for (NSString *line in e.callStackSymbols) [s appendFormat:@"  %@\n", line];
    [s appendString:@"\n"];
    HBTAppendToFile(HBT_ERROR_LOGPATH, s);
    NSLog(@"[SlipperyBar] exception in %@: %@ - %@", where, e.name, e.reason);
}

#define HBT_TRY @try {
#define HBT_CATCH(where) } @catch (NSException *hbtException) { HBTReportException(@where, hbtException); }

// ---- Preference state (refreshed on darwin notification) ----
static BOOL hbtEnabled = YES;
static BOOL hbtIsGradient = NO;
static UIColor *hbtColor1;
static UIColor *hbtColor2;
static CGFloat hbtAngleDegrees = 0.0f;
static CGFloat hbtNormalOpacity = 1.0f;
static CGFloat hbtDimmedOpacityPref = 0.4f;
static CGFloat hbtSleepDelay = 1.5f;      // seconds without touch before the bar goes to its Sleep opacity
static CGFloat hbtSleepFade = 0.6f;       // seconds the fade to Sleep opacity takes
static CGFloat hbtBarWidthPortrait = 150.0f;
static CGFloat hbtBarWidthLandscape = 150.0f;

// ---- Custom image state ----
// ---- Replace mode (CornBar-style): the real pill views render our content ----
static BOOL hbtReplaceBar = NO;           // real-bar mode wanted (i.e. Legacy Mode is off)
static BOOL hbtReplaceHooked = NO;        // the MT pill classes exist in this process
static BOOL hbtLandscapeHint = NO;        // last orientation seen on a home bar view
static double hbtBarHeight = 5.0, hbtBarHeightL = NAN, hbtEdge = NAN, hbtEdgeL = NAN;
#define HBTReplaceActive() (hbtReplaceBar && hbtReplaceHooked && hbtEnabled)

static BOOL hbtDebugLog = NO;             // writes HBT_TREE_LOGPATH (view hierarchy diagnostics)
static BOOL hbtImageEnabled = NO;
static BOOL hbtImageStretch = NO;         // non-calibrated mode: stretch instead of fill
static BOOL hbtImageCalibrate = NO;       // calibrated ("custom") mode
static BOOL hbtImageCrop = YES;           // clip the image to the bar shape
static BOOL hbtImageFlip = NO;
static CGFloat hbtImageRotation = 0.0f;   // degrees
static CGFloat hbtImageSpeed = 1.0f;      // animation speed multiplier
// Portrait values; the *L variants are landscape overrides (NAN = same as portrait).
static double hbtImgSizeX = 150.0, hbtImgSizeY = 0.0, hbtImgOffX = 0.0, hbtImgOffY = 0.0;
static double hbtImgSizeXL = NAN, hbtImgSizeYL = NAN, hbtImgOffXL = NAN, hbtImgOffYL = NAN;
static NSArray<UIImage *> *hbtImageFrames;     // 1 frame = static, more = animated
static NSArray<NSNumber *> *hbtImageDelays;
static NSString *hbtImageSig;                  // what the current frames were decoded from
static NSUInteger hbtImageGen = 0;
static NSUInteger hbtImageFailures = 0;       // consecutive failed loads of the stored image (retried a few times)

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


// Numeric pref that may be stored as a number or as text typed in Settings
// ("," accepted as decimal separator). Empty/missing -> fallback.
static double HBTReadNumber(CFStringRef key, double fallback) {
    CFPropertyListRef ref = CFPreferencesCopyAppValue(key, HBT_DOMAIN);
    if (!ref) return fallback;
    double value = fallback;
    id obj = (__bridge id)ref;
    if ([obj isKindOfClass:[NSNumber class]]) {
        value = [(NSNumber *)obj doubleValue];
    } else if ([obj isKindOfClass:[NSString class]]) {
        NSString *t = [(NSString *)obj stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        t = [t stringByReplacingOccurrencesOfString:@"," withString:@"."];
        if (t.length > 0) value = t.doubleValue;
    }
    CFRelease(ref);
    return value;
}

// Renders one frame into a fresh bitmap (so SpringBoard doesn't decode it lazily while
// the animation runs) and optionally recolors it. Core Graphics only, no UIKit: it is
// safe on any thread and very early in SpringBoard's launch, when UIKit's renderer
// classes may not be usable yet.
// strength 0 = untouched, 1 = full tint. keepShading keeps the image's lights and
// darks (only hue/saturation change); otherwise the pixels become a flat color.
static UIImage *HBTRenderFrame(CGImageRef source, UIColor *tint, CGFloat strength, BOOL keepShading) {
    size_t width = CGImageGetWidth(source);
    size_t height = CGImageGetHeight(source);
    if (width == 0 || height == 0) return nil;

    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, width, height, 8, 0, space,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!ctx) return nil;

    CGRect rect = CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height);
    CGContextDrawImage(ctx, rect, source);
    if (strength > 0.0f && tint) {
        CGColorRef color = CGColorCreateCopyWithAlpha(tint.CGColor, MIN(1.0f, strength));
        if (color) {
            if (keepShading) {
                CGContextSetBlendMode(ctx, kCGBlendModeColor);
                CGContextSetFillColorWithColor(ctx, color);
                CGContextFillRect(ctx, rect);
                // The fill also covered transparent pixels: cut them out again.
                CGContextSetBlendMode(ctx, kCGBlendModeDestinationIn);
                CGContextDrawImage(ctx, rect, source);
            } else {
                CGContextSetBlendMode(ctx, kCGBlendModeSourceAtop);
                CGContextSetFillColorWithColor(ctx, color);
                CGContextFillRect(ctx, rect);
            }
            CGColorRelease(color);
        }
    }
    CGImageRef output = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!output) return nil;
    UIImage *image = [UIImage imageWithCGImage:output scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(output);
    return image;
}

static NSTimeInterval HBTFrameDelay(CGImageSourceRef src, size_t index, NSTimeInterval maxDelay) {
    NSTimeInterval delay = 0.1;
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, index, NULL));
    NSDictionary *gif = props[(__bridge NSString *)kCGImagePropertyGIFDictionary];
    NSDictionary *png = props[(__bridge NSString *)kCGImagePropertyPNGDictionary];
    NSNumber *n = gif[(__bridge NSString *)kCGImagePropertyGIFUnclampedDelayTime];
    if (!n) n = gif[(__bridge NSString *)kCGImagePropertyGIFDelayTime];
    if (!n) n = png[(__bridge NSString *)kCGImagePropertyAPNGUnclampedDelayTime];
    if (!n) n = png[(__bridge NSString *)kCGImagePropertyAPNGDelayTime];
    if (n) delay = n.doubleValue;
    if (delay < 0.02) delay = 0.1;   // same fallback browsers use for 0-delay frames
    if (maxDelay > 0.0 && delay > maxDelay) delay = maxDelay;
    return delay;
}

// Decodes a static image, GIF or APNG into frames (tinted if asked).
// Frames are downscaled and capped so animations stay light in SpringBoard.
static void HBTDecodeImageData(NSData *data, UIColor *tint, CGFloat strength, BOOL keepShading,
                               NSTimeInterval maxDelay, NSArray<UIImage *> **framesOut, NSArray<NSNumber *> **delaysOut) {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return;
    size_t count = CGImageSourceGetCount(src);
    size_t use = MIN(count, (size_t)100);
    BOOL animated = (count > 1);
    NSDictionary *opts = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(animated ? 320 : 512),
    };
    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    NSMutableArray<NSNumber *> *delays = [NSMutableArray array];
    for (size_t i = 0; i < use; i++) {
        CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, i, (__bridge CFDictionaryRef)opts);
        if (!cg) continue;
        UIImage *frame = HBTRenderFrame(cg, tint, strength, keepShading);
        CGImageRelease(cg);
        if (!frame) continue;
        [frames addObject:frame];
        [delays addObject:@(HBTFrameDelay(src, i, maxDelay))];
    }
    CFRelease(src);
    *framesOut = frames;
    *delaysOut = delays;
}

// Re-decodes the stored image only when the image or the tint settings changed.
// Decoding runs off the main thread; the result is swapped in on the main thread.
static void HBTRefreshImage(void) {
    if (!hbtImageEnabled) {
        hbtImageFrames = nil;
        hbtImageDelays = nil;
        hbtImageSig = nil;
        hbtImageGen++;
        return;
    }

    CFPropertyListRef verRef = CFPreferencesCopyAppValue(CFSTR("ImageVersion"), HBT_DOMAIN);
    long long version = verRef ? [(__bridge id)verRef longLongValue] : 0;
    if (verRef) CFRelease(verRef);

    NSString *hex = @"";
    CFPropertyListRef hexRef = CFPreferencesCopyAppValue(CFSTR("ImageTintHex"), HBT_DOMAIN);
    if (hexRef && CFGetTypeID(hexRef) == CFStringGetTypeID()) hex = [(__bridge NSString *)hexRef copy];
    if (hexRef) CFRelease(hexRef);
    CGFloat strength = HBTReadChannel(CFSTR("ImageTintStrength"), 0.0f) / 100.0f;
    CFPropertyListRef keepRef = CFPreferencesCopyAppValue(CFSTR("ImageTintKeepShading"), HBT_DOMAIN);
    BOOL keepShading = keepRef ? [(__bridge id)keepRef boolValue] : NO;
    if (keepRef) CFRelease(keepRef);
    NSTimeInterval maxDelay = MAX(0.0, HBTReadNumber(CFSTR("ImageMaxDelay"), 0.0)) / 1000.0;

    NSString *sig = [NSString stringWithFormat:@"%lld|%@|%.2f|%d|%.3f", version, hex, strength, keepShading, maxDelay];
    if ([sig isEqualToString:hbtImageSig]) return;
    hbtImageSig = sig;
    NSUInteger gen = ++hbtImageGen;

    NSData *data = nil;
    CFPropertyListRef dataRef = CFPreferencesCopyAppValue(CFSTR("ImageData"), HBT_DOMAIN);
    if (dataRef && CFGetTypeID(dataRef) == CFDataGetTypeID()) data = [(__bridge NSData *)dataRef copy];
    if (dataRef) CFRelease(dataRef);
    if (!data) {
        // The preferences may not be readable yet this early in the launch: try again on
        // the next poll tick instead of staying disabled for the whole session.
        hbtImageFrames = nil;
        hbtImageDelays = nil;
        if (hbtImageFailures < 5) {
            hbtImageFailures++;
            hbtImageSig = nil;
        }
        return;
    }

    UIColor *tint = HBTColorFromHex(hex) ?: [UIColor whiteColor];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<UIImage *> *frames = nil;
        NSArray<NSNumber *> *delays = nil;
        HBT_TRY
        HBTDecodeImageData(data, tint, strength, keepShading, maxDelay, &frames, &delays);
        HBT_CATCH("image decode")
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gen != hbtImageGen) return;   // superseded by a newer change
            if (frames.count == 0) {
                hbtImageFrames = nil;
                hbtImageDelays = nil;
                if (hbtImageFailures < 5) {
                    hbtImageFailures++;
                    hbtImageSig = nil;   // retried on the next poll tick
                    HBTAppendToFile(HBT_ERROR_LOGPATH,
                        [NSString stringWithFormat:@"Custom image could not be decoded (attempt %lu), retrying.\n",
                         (unsigned long)hbtImageFailures]);
                }
                return;
            }
            hbtImageFailures = 0;
            hbtImageFrames = frames;
            hbtImageDelays = delays;
        });
    });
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
    hbtSleepDelay = (CGFloat)MIN(MAX(HBTReadNumber(CFSTR("SleepDelay"), 1.5), 0.2), 600.0);
    hbtSleepFade = (CGFloat)MIN(MAX(HBTReadNumber(CFSTR("SleepFade"), 0.6), 0.05), 10.0);

    CFPropertyListRef imgEnRef = CFPreferencesCopyAppValue(CFSTR("ImageEnabled"), HBT_DOMAIN);
    hbtImageEnabled = imgEnRef ? [(__bridge id)imgEnRef boolValue] : NO;
    if (imgEnRef) CFRelease(imgEnRef);

    CFPropertyListRef imgStRef = CFPreferencesCopyAppValue(CFSTR("ImageStretch"), HBT_DOMAIN);
    hbtImageStretch = imgStRef ? [(__bridge id)imgStRef boolValue] : NO;
    if (imgStRef) CFRelease(imgStRef);

    CFPropertyListRef calRef = CFPreferencesCopyAppValue(CFSTR("ImageCalibrate"), HBT_DOMAIN);
    hbtImageCalibrate = calRef ? [(__bridge id)calRef boolValue] : NO;
    if (calRef) CFRelease(calRef);

    CFPropertyListRef cropRef = CFPreferencesCopyAppValue(CFSTR("ImageCrop"), HBT_DOMAIN);
    hbtImageCrop = cropRef ? [(__bridge id)cropRef boolValue] : YES;
    if (cropRef) CFRelease(cropRef);

    CFPropertyListRef flipRef = CFPreferencesCopyAppValue(CFSTR("ImageFlip"), HBT_DOMAIN);
    hbtImageFlip = flipRef ? [(__bridge id)flipRef boolValue] : NO;
    if (flipRef) CFRelease(flipRef);

    // Legacy Mode (the old method: painting over the system bar) is the default.
    // Turning it off selects the experimental real-bar mode; this is only read at
    // launch (the real-bar hooks are installed only when it is wanted), so a
    // respring is needed to switch.
    CFPropertyListRef legacyRef = CFPreferencesCopyAppValue(CFSTR("LegacyMode"), HBT_DOMAIN);
    hbtReplaceBar = !(legacyRef ? [(__bridge id)legacyRef boolValue] : YES);
    if (legacyRef) CFRelease(legacyRef);
    hbtBarHeight  = MAX(0.5, HBTReadNumber(CFSTR("BarHeight"), 5.0));
    hbtBarHeightL = HBTReadNumber(CFSTR("BarHeightLandscape"), NAN);
    hbtEdge       = HBTReadNumber(CFSTR("BarEdgeSpacing"), NAN);
    hbtEdgeL      = HBTReadNumber(CFSTR("BarEdgeSpacingLandscape"), NAN);

    CFPropertyListRef dbgRef = CFPreferencesCopyAppValue(CFSTR("DebugLog"), HBT_DOMAIN);
    hbtDebugLog = dbgRef ? [(__bridge id)dbgRef boolValue] : NO;
    if (dbgRef) CFRelease(dbgRef);

    hbtImageRotation = (CGFloat)HBTReadNumber(CFSTR("ImageRotation"), 0.0);
    hbtImageSpeed = MAX(0.1f, HBTReadChannel(CFSTR("ImageSpeed"), 100.0f) / 100.0f);

    hbtImgSizeX  = HBTReadNumber(CFSTR("ImageSizeX"), 150.0);
    hbtImgSizeY  = HBTReadNumber(CFSTR("ImageSizeY"), 0.0);
    hbtImgOffX   = HBTReadNumber(CFSTR("ImageOffsetX"), 0.0);
    hbtImgOffY   = HBTReadNumber(CFSTR("ImageOffsetY"), 0.0);
    hbtImgSizeXL = HBTReadNumber(CFSTR("ImageSizeXLand"), NAN);
    hbtImgSizeYL = HBTReadNumber(CFSTR("ImageSizeYLand"), NAN);
    hbtImgOffXL  = HBTReadNumber(CFSTR("ImageOffsetXLand"), NAN);
    hbtImgOffYL  = HBTReadNumber(CFSTR("ImageOffsetYLand"), NAN);

    HBTRefreshImage();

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
static const void *HBTHostKey = &HBTHostKey;               // our host view inside a real pill view
static const void *HBTSavedStyleKey = &HBTSavedStyleKey;   // native style requested for a pill
static const void *HBTSavedColorKey = &HBTSavedColorKey;   // native color requested for a static pill

// Size of the real bar in replace mode (points).
static double HBTReplaceWidth(void) {
    double w = hbtLandscapeHint ? hbtBarWidthLandscape : hbtBarWidthPortrait;
    return MAX(w, 0.1);
}
static double HBTReplaceHeight(void) {
    double h = (hbtLandscapeHint && !isnan(hbtBarHeightL)) ? hbtBarHeightL : hbtBarHeight;
    return MAX(h, 0.5);
}

static NSHashTable<UIView *> *hbtPillViews;   // every real pill view seen (replace mode)

// The views that carry our layers for a given home grabber view.
// Classic mode: the grabber itself. Replace mode: the host view(s) we put inside
// the real pill view(s) under that grabber; if none is found under it, every live
// host (there is normally exactly one).
static NSArray<UIView *> *HBTRenderViews(UIView *grabber) {
    if (!HBTReplaceActive()) return grabber ? @[grabber] : @[];
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    if (grabber) {
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:grabber];
        while (queue.count) {
            UIView *v = queue.firstObject;
            [queue removeObjectAtIndex:0];
            for (UIView *s in v.subviews) {
                UIView *host = objc_getAssociatedObject(s, HBTHostKey);
                if (host) [found addObject:host];
                else [queue addObject:s];
            }
        }
    }
    if (found.count == 0) {
        for (UIView *p in hbtPillViews) {
            UIView *host = objc_getAssociatedObject(p, HBTHostKey);
            if (host && !host.hidden) [found addObject:host];
        }
    }
    return found;
}

static CFAbsoluteTime hbtLastTouchTime = 0;

// Layer that shows the custom image inside the overlay.
static const void *HBTImageLayerKey = &HBTImageLayerKey;
static const void *HBTImageSigKey = &HBTImageSigKey;

static void HBTSyncImageLayer(CAGradientLayer *overlay, CGSize pill, BOOL landscape, BOOL useImage) {
    CALayer *imageLayer = objc_getAssociatedObject(overlay, HBTImageLayerKey);
    if (!useImage) {
        if (imageLayer) {
            imageLayer.hidden = YES;
            [imageLayer removeAnimationForKey:@"hbtFrames"];
            objc_setAssociatedObject(imageLayer, HBTImageSigKey, nil, OBJC_ASSOCIATION_RETAIN);
        }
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
    imageLayer.contentsScale = 1.0f;

    UIImage *first = hbtImageFrames.firstObject;
    CGFloat aspect = first.size.width > 0 ? first.size.height / first.size.width : 1.0f;

    if (hbtImageCalibrate) {
        // Calibrated mode: explicit size / offset / rotation, relative to the bar's center.
        // A landscape value overrides the portrait one when it is set.
        double sx = (landscape && !isnan(hbtImgSizeXL)) ? hbtImgSizeXL : hbtImgSizeX;
        double sy = (landscape && !isnan(hbtImgSizeYL)) ? hbtImgSizeYL : hbtImgSizeY;
        double ox = (landscape && !isnan(hbtImgOffXL))  ? hbtImgOffXL  : hbtImgOffX;
        double oy = (landscape && !isnan(hbtImgOffYL))  ? hbtImgOffYL  : hbtImgOffY;
        // Safety caps so a typo can't create a screen-sized layer.
        sx = MIN(MAX(sx, 0.0), 2000.0);
        sy = MIN(MAX(sy, 0.0), 2000.0);
        if (sx <= 0 && sy <= 0) { sx = pill.width; sy = pill.height; }
        else if (sy <= 0)       { sy = sx * aspect; }
        else if (sx <= 0)       { sx = sy / aspect; }

        overlay.masksToBounds = hbtImageCrop;   // "crop to bar shape"
        imageLayer.contentsGravity = kCAGravityResize;
        imageLayer.bounds = CGRectMake(0.0, 0.0, sx, sy);
        imageLayer.position = CGPointMake(pill.width * 0.5 + ox, pill.height * 0.5 + oy);
        CATransform3D t = CATransform3DMakeRotation(hbtImageRotation * (CGFloat)M_PI / 180.0f, 0, 0, 1);
        if (hbtImageFlip) t = CATransform3DScale(t, -1, 1, 1);
        imageLayer.transform = t;
    } else {
        // Simple mode: the image fills (or is stretched into) the bar.
        overlay.masksToBounds = YES;
        imageLayer.contentsGravity = hbtImageStretch ? kCAGravityResize : kCAGravityResizeAspectFill;
        imageLayer.bounds = CGRectMake(0.0, 0.0, pill.width, pill.height);
        imageLayer.position = CGPointMake(pill.width * 0.5, pill.height * 0.5);
        imageLayer.transform = CATransform3DIdentity;
    }

    // Contents / animation: only rebuilt when the frames or the speed change.
    NSString *animSig = [NSString stringWithFormat:@"%p|%.2f", hbtImageFrames, hbtImageSpeed];
    if (![animSig isEqualToString:objc_getAssociatedObject(imageLayer, HBTImageSigKey)]) {
        [imageLayer removeAnimationForKey:@"hbtFrames"];
        imageLayer.contents = (__bridge id)first.CGImage;
        if (hbtImageFrames.count > 1 && hbtImageDelays.count == hbtImageFrames.count) {
            NSMutableArray *values = [NSMutableArray array];
            NSMutableArray *keyTimes = [NSMutableArray array];
            double total = 0.0;
            for (NSNumber *d in hbtImageDelays) total += d.doubleValue;
            double acc = 0.0;
            for (NSUInteger i = 0; i < hbtImageFrames.count; i++) {
                [values addObject:(__bridge id)hbtImageFrames[i].CGImage];
                [keyTimes addObject:@(acc / total)];
                acc += hbtImageDelays[i].doubleValue;
            }
            CAKeyframeAnimation *anim = [CAKeyframeAnimation animationWithKeyPath:@"contents"];
            anim.values = values;
            anim.keyTimes = keyTimes;
            anim.calculationMode = kCAAnimationDiscrete;
            anim.duration = total / hbtImageSpeed;
            anim.repeatCount = HUGE_VALF;
            anim.removedOnCompletion = NO;
            [imageLayer addAnimation:anim forKey:@"hbtFrames"];
        }
        objc_setAssociatedObject(imageLayer, HBTImageSigKey, animSig, OBJC_ASSOCIATION_RETAIN);
    }
}

static void HBTApplyOverlayEx(UIView *pillView, BOOL replaceMode) {
    if (!pillView) return;
    if (replaceMode && (pillView.bounds.size.width < 1.0f || pillView.bounds.size.height < 1.0f)) return;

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
        if (!replaceMode) for (UIView *sub in pillView.subviews) sub.hidden = NO;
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
    if (!replaceMode) for (UIView *sub in pillView.subviews) sub.hidden = YES;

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
    if (replaceMode) {
        // The real pill view already has the size we want: fill it.
        w = viewW;
        h = viewH;
        targetRect = pillView.bounds;
    }
    HBTLogOrientation(orientDebug, pillView.bounds.size, w, maxPillWidth);

    BOOL useImage = (hbtImageEnabled && hbtImageFrames.count > 0);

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
        HBTSyncImageLayer(overlay, CGSizeMake(w, h), isLandscape, useImage);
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
        HBTSyncImageLayer(overlay, CGSizeMake(w, h), isLandscape, useImage);
        if (wasHidden) {
            overlay.opacity = hbtNormalOpacity;
        }
        [CATransaction commit];
    }
}

// Grabber-level entry point. Classic mode paints over the native bar; in replace
// mode the real pill views render our content instead (see HBTReplacePillLayout).
static void HBTApplyOverlay(UIView *pillView) {
    if (!pillView) return;
    if (HBTReplaceActive()) {
        CAGradientLayer *old = objc_getAssociatedObject(pillView, HBTOverlayKey);
        if (old && !old.hidden) {
            old.hidden = YES;
            for (UIView *sub in pillView.subviews) sub.hidden = NO;
        }
        return;
    }
    HBTApplyOverlayEx(pillView, NO);
}

// ---- Touch feedback: slight scale-up while pressed, back to normal on release.
static void HBTHandleTouchDown(UIView *grabber) {
    for (UIView *pillView in HBTRenderViews(grabber)) {
        CAGradientLayer *overlay = objc_getAssociatedObject(pillView, HBTOverlayKey);
        if (!overlay || overlay.hidden) continue;
        [CATransaction begin];
        [CATransaction setAnimationDuration:0.15];
        [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut]];
        overlay.transform = CATransform3DMakeScale(1.15f, 1.3f, 1.0f);
        overlay.opacity = hbtNormalOpacity;
        [CATransaction commit];
    }
}

static void HBTHandleTouchUp(UIView *grabber) {
    for (UIView *pillView in HBTRenderViews(grabber)) {
        CAGradientLayer *overlay = objc_getAssociatedObject(pillView, HBTOverlayKey);
        if (!overlay) continue;
        [CATransaction begin];
        [CATransaction setAnimationDuration:0.2];
        [CATransaction setAnimationTimingFunction:[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]];
        overlay.transform = CATransform3DIdentity;
        [CATransaction commit];
    }
}

// ---- Sleep: called from the 1s poll tick. The opacity always follows the state
// (recently touched -> Normal, idle for Sleep Delay -> Sleep), so changes made
// in the settings apply live instead of waiting for the next touch.
static void HBTApplySleepToView(UIView *renderView) {
    CAGradientLayer *overlay = objc_getAssociatedObject(renderView, HBTOverlayKey);
    if (!overlay || overlay.hidden || !hbtEnabled) return;
    BOOL asleep = (CFAbsoluteTimeGetCurrent() - hbtLastTouchTime) >= hbtSleepDelay;
    CGFloat target = asleep ? hbtDimmedOpacityPref : hbtNormalOpacity;
    if (fabs(overlay.opacity - target) < 0.005) return;
    [CATransaction begin];
    [CATransaction setAnimationDuration:asleep ? hbtSleepFade : 0.2];
    overlay.opacity = target;
    [CATransaction commit];
}

static void HBTApplyIdleDim(UIView *grabber) {
    for (UIView *renderView in HBTRenderViews(grabber)) HBTApplySleepToView(renderView);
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

// ---- Replace mode machinery (the approach CornBar uses, written from scratch) ----
// The native pill view (MTLumaDodgePillView / MTStaticColorPillView) is kept but
// made invisible, resized through MTLumaDodgePillSettings, and our content is
// drawn in a host view INSIDE it. Because we live inside the real pill view, the
// system's own fades and show/hide logic apply to us automatically.
@interface MTPillView : UIView
@end
@interface MTLumaDodgePillView : MTPillView
- (long long)style;
- (void)setStyle:(long long)style;
@end
@interface MTStaticColorPillView : MTPillView
- (id)pillColor;
- (void)setPillColor:(id)color;
@end
@interface MTLumaDodgePillSettings : NSObject
@end

// The system's pill views (and a few ancestors) clip their content. With
// "Crop to Bar Shape" off the image must be allowed to overflow the bar, so clipping
// is switched off on them and restored when no longer wanted.
static const void *HBTSavedClipKey = &HBTSavedClipKey;
static void HBTAllowOverflow(UIView *start, BOOL allow) {
    int depth = 0;
    for (UIView *v = start; v && depth < 5; v = v.superview, depth++) {
        if ([v isKindOfClass:[UIWindow class]]) break;
        if (allow) {
            if (!objc_getAssociatedObject(v, HBTSavedClipKey)) {
                objc_setAssociatedObject(v, HBTSavedClipKey,
                    @[@(v.clipsToBounds), @(v.layer.masksToBounds)], OBJC_ASSOCIATION_RETAIN);
            }
            v.clipsToBounds = NO;
            v.layer.masksToBounds = NO;
        } else {
            NSArray *saved = objc_getAssociatedObject(v, HBTSavedClipKey);
            if (saved) {
                v.clipsToBounds = [saved[0] boolValue];
                v.layer.masksToBounds = [saved[1] boolValue];
                objc_setAssociatedObject(v, HBTSavedClipKey, nil, OBJC_ASSOCIATION_RETAIN);
            }
        }
    }
}

static void HBTReplacePillLayoutUnsafe(UIView *pill) {
    if (!hbtPillViews) hbtPillViews = [NSHashTable weakObjectsHashTable];
    [hbtPillViews addObject:pill];

    UIView *host = objc_getAssociatedObject(pill, HBTHostKey);
    BOOL isLuma = [pill isKindOfClass:NSClassFromString(@"MTLumaDodgePillView")];
    BOOL isStatic = [pill isKindOfClass:NSClassFromString(@"MTStaticColorPillView")];

    if (!HBTReplaceActive()) {
        // Give the native pill its own look back.
        if (host && !host.hidden) host.hidden = YES;
        HBTAllowOverflow(pill, NO);
        if (isLuma) {
            NSNumber *saved = objc_getAssociatedObject(pill, HBTSavedStyleKey);
            if (saved && [(MTLumaDodgePillView *)pill style] == 40 && saved.longLongValue != 40)
                [(MTLumaDodgePillView *)pill setStyle:saved.longLongValue];
        } else if (isStatic) {
            UIColor *saved = objc_getAssociatedObject(pill, HBTSavedColorKey);
            if (saved) [(MTStaticColorPillView *)pill setPillColor:saved];
        }
        return;
    }

    // Make the native pill invisible (style 40 is the "invisible" style).
    if (isLuma) {
        if ([(MTLumaDodgePillView *)pill style] != 40) [(MTLumaDodgePillView *)pill setStyle:40];
    } else if (isStatic) {
        id current = [(MTStaticColorPillView *)pill pillColor];
        if (current) [(MTStaticColorPillView *)pill setPillColor:current];   // hook swaps in clear
    }

    if (!host) {
        host = [[UIView alloc] initWithFrame:pill.bounds];
        host.userInteractionEnabled = NO;
        host.backgroundColor = [UIColor clearColor];
        [pill addSubview:host];
        objc_setAssociatedObject(pill, HBTHostKey, host, OBJC_ASSOCIATION_RETAIN);
    }
    host.hidden = NO;
    host.frame = pill.bounds;
    HBTAllowOverflow(pill, hbtImageEnabled && hbtImageCalibrate && !hbtImageCrop && hbtImageFrames.count > 0);
    if (pill.subviews.lastObject != host) [pill bringSubviewToFront:host];
    HBTApplyOverlayEx(host, YES);
}

// Any exception here must never take SpringBoard down.
static void HBTReplacePillLayout(UIView *pill) {
    @try {
        HBTReplacePillLayoutUnsafe(pill);
    } @catch (NSException *exception) {
        NSLog(@"[SlipperyBar] real-bar layout error: %@", exception);
    }
}

// Re-reads the orientation and, when anything that changes the real bar's size
// changed, asks the bar views to lay out again so the new sizes are picked up.
static void HBTUpdateReplaceState(UIView *grabber) {
    if (!grabber.window) return;
    BOOL active = HBTReplaceActive();
    if (active) {
        NSString *dbg = nil;
        hbtLandscapeHint = HBTIsLandscape(grabber, &dbg);
    }
    double edge = (hbtLandscapeHint && !isnan(hbtEdgeL)) ? hbtEdgeL : hbtEdge;
    NSString *sig = [NSString stringWithFormat:@"%d|%d|%.2f|%.2f|%.2f", active, hbtLandscapeHint,
                     HBTReplaceWidth(), HBTReplaceHeight(), isnan(edge) ? -999.0 : edge];
    static NSString *lastSig;
    if ([sig isEqualToString:lastSig]) return;
    lastSig = sig;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIView *g in hbtTrackedViews) [g setNeedsLayout];
        for (UIView *p in hbtPillViews) [p setNeedsLayout];
    });
}

%group ReplLuma
%hook MTLumaDodgePillView
- (void)setStyle:(long long)style {
    if (style != 40) objc_setAssociatedObject(self, HBTSavedStyleKey, @(style), OBJC_ASSOCIATION_RETAIN);
    %orig(HBTReplaceActive() ? 40 : style);
}
- (void)layoutSubviews {
    %orig;
    HBTReplacePillLayout(self);
}
- (void)didMoveToWindow {
    %orig;
    HBTReplacePillLayout(self);
}
%end
%end

%group ReplStatic
%hook MTStaticColorPillView
- (void)setPillColor:(id)color {
    BOOL isClear = !color || CGColorGetAlpha([(UIColor *)color CGColor]) <= 0.001;
    if (!HBTReplaceActive() || !isClear) objc_setAssociatedObject(self, HBTSavedColorKey, color, OBJC_ASSOCIATION_RETAIN);
    %orig(HBTReplaceActive() ? [UIColor clearColor] : color);
}
- (void)layoutSubviews {
    %orig;
    HBTReplacePillLayout(self);
}
- (void)didMoveToWindow {
    %orig;
    HBTReplacePillLayout(self);
}
%end
%end

// Real bar size / distance from the bottom edge. Both the getters and the
// setters are covered, so it works whichever way the pill reads its settings.
%group ReplSettings
%hook MTLumaDodgePillSettings
- (double)minWidth { return HBTReplaceActive() ? HBTReplaceWidth() : %orig; }
- (double)maxWidth { return HBTReplaceActive() ? HBTReplaceWidth() : %orig; }
- (double)height { return HBTReplaceActive() ? HBTReplaceHeight() : %orig; }
- (double)edgeSpacing {
    double e = (hbtLandscapeHint && !isnan(hbtEdgeL)) ? hbtEdgeL : hbtEdge;
    return (HBTReplaceActive() && !isnan(e)) ? e : %orig;
}
- (void)setMinWidth:(double)value { %orig(HBTReplaceActive() ? HBTReplaceWidth() : value); }
- (void)setMaxWidth:(double)value { %orig(HBTReplaceActive() ? HBTReplaceWidth() : value); }
- (void)setHeight:(double)value { %orig(HBTReplaceActive() ? HBTReplaceHeight() : value); }
- (void)setEdgeSpacing:(double)value {
    double e = (hbtLandscapeHint && !isnan(hbtEdgeL)) ? hbtEdgeL : hbtEdge;
    %orig((HBTReplaceActive() && !isnan(e)) ? e : value);
}
%end
%end


// ---- Diagnostics: how does the native home bar hide / show itself? ----
// Enabled by the "Write Debug Log" switch. Writes HBT_TREE_LOGPATH with
//  1) a full dump of each home bar view the first time it is seen (class chain,
//     ivars, interesting methods, subview tree, ancestors, related classes), and
//  2) one line every time the visible state of a bar changes (window, effective
//     alpha, subview alphas...), so the log shows what the system does when the
//     bar should disappear (Control Center, pull-down menu, Game Mode popup...).
static const void *HBTDumpedKey = &HBTDumpedKey;
static const void *HBTStateKey = &HBTStateKey;
static NSUInteger hbtDumpCount = 0;
static BOOL hbtGlobalDumped = NO;

static void HBTAppendLog(NSString *text) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:HBT_TREE_LOGPATH error:nil];
    if (attrs.fileSize > 300 * 1024) return;   // hard cap so the file can never grow forever
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:HBT_TREE_LOGPATH];
    if (!fh) {
        [text writeToFile:HBT_TREE_LOGPATH atomically:NO encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [fh seekToEndOfFile];
    [fh writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

static void HBTDescribeView(UIView *v, int depth, int maxDepth, NSMutableString *out) {
    NSString *indent = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];
    [out appendFormat:@"%@%@ %p frame=%@ alpha=%.2f hidden=%d clips=%d layer=%@ op=%.2f sublayers=%lu\n",
        indent, NSStringFromClass(v.class), v, NSStringFromCGRect(v.frame), v.alpha, v.hidden,
        v.clipsToBounds, NSStringFromClass(v.layer.class), v.layer.opacity,
        (unsigned long)v.layer.sublayers.count];
    if (depth >= maxDepth) return;
    for (UIView *s in v.subviews) HBTDescribeView(s, depth + 1, maxDepth, out);
}

static void HBTDescribeClassChain(Class cls, Class stopAt, NSMutableString *out) {
    NSArray<NSString *> *keys = @[@"pill", @"alpha", @"hidden", @"visib", @"fade", @"hide", @"style",
                                  @"edge", @"settings", @"auto", @"game", @"indicator", @"affordance"];
    for (Class c = cls; c && c != stopAt && c != [NSObject class]; c = class_getSuperclass(c)) {
        [out appendFormat:@"class %s\n", class_getName(c)];
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned int i = 0; i < n; i++)
            [out appendFormat:@"  ivar %s %s\n", ivar_getName(ivars[i]), ivar_getTypeEncoding(ivars[i])];
        free(ivars);
        Method *methods = class_copyMethodList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            NSString *name = NSStringFromSelector(method_getName(methods[i]));
            NSString *lower = name.lowercaseString;
            for (NSString *k in keys) {
                if ([lower containsString:k]) { [out appendFormat:@"  method %@\n", name]; break; }
            }
        }
        free(methods);
    }
}

static void HBTDumpGlobalInfo(NSMutableString *out) {
    [out appendString:@"== Related classes present in this process ==\n"];
    NSArray<NSString *> *wanted = @[@"MTLumaDodgePillView", @"MTStaticColorPillView", @"MTPillView",
                                    @"MTLumaDodgePillSettings", @"SBFHomeGrabberSettings",
                                    @"SBHomeGrabberSettings", @"SBHomeGrabberView"];
    for (NSString *name in wanted) {
        Class c = NSClassFromString(name);
        if (!c) { [out appendFormat:@"%@: MISSING\n", name]; continue; }
        NSMutableArray *chain = [NSMutableArray array];
        for (Class k = c; k; k = class_getSuperclass(k)) [chain addObject:NSStringFromClass(k)];
        [out appendFormat:@"%@: present (%@)\n", name, [chain componentsJoinedByString:@" > "]];
    }
    int count = objc_getClassList(NULL, 0);
    Class *classes = (Class *)malloc(sizeof(Class) * (unsigned long)count);
    count = objc_getClassList(classes, count);
    [out appendString:@"== Every class whose name contains Pill / HomeGrabber / GameMode ==\n"];
    for (int i = 0; i < count; i++) {
        NSString *name = NSStringFromClass(classes[i]);
        if ([name containsString:@"Pill"] || [name containsString:@"HomeGrabber"] ||
            [name containsString:@"GameMode"]) {
            [out appendFormat:@"%@\n", name];
        }
    }
    free(classes);
}

static NSString *HBTStateLine(UIView *v) {
    CGFloat effective = 1.0f;
    BOOL anyHidden = NO;
    for (UIView *a = v; a; a = a.superview) {
        effective *= a.alpha;
        if (a.hidden) anyHidden = YES;
    }
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"win=%@ lvl=%.0f effAlpha=%.2f anyHidden=%d size=%@ |",
        v.window ? NSStringFromClass(v.window.class) : @"nil", v.window.windowLevel,
        effective, anyHidden, NSStringFromCGSize(v.bounds.size)];
    for (UIView *sub in v.subviews) {
        [s appendFormat:@" [%@ a=%.2f", NSStringFromClass(sub.class), sub.alpha];
        for (UIView *sub2 in sub.subviews)
            [s appendFormat:@" (%@ a=%.2f h=%d)", NSStringFromClass(sub2.class), sub2.alpha, sub2.hidden];
        [s appendString:@"]"];
    }
    CALayer *ours = objc_getAssociatedObject(v, HBTOverlayKey);
    [s appendFormat:@" | ours op=%.2f hidden=%d", ours.opacity, ours.hidden];
    return s;
}

static void HBTDebugObserve(UIView *v) {
    if (!hbtDebugLog || !v.window) return;

    if (!hbtGlobalDumped) {
        hbtGlobalDumped = YES;
        NSMutableString *g = [NSMutableString stringWithFormat:@"######## %@ ########\n", [NSDate date]];
        HBTDumpGlobalInfo(g);
        HBTAppendLog(g);
    }

    if (!objc_getAssociatedObject(v, HBTDumpedKey) && hbtDumpCount < 4) {
        objc_setAssociatedObject(v, HBTDumpedKey, @YES, OBJC_ASSOCIATION_RETAIN);
        hbtDumpCount++;
        NSMutableString *d = [NSMutableString stringWithFormat:
            @"\n======== bar view #%lu %p  %@ ========\n", (unsigned long)hbtDumpCount, v, [NSDate date]];
        [d appendString:@"-- ancestors (view up to window) --\n"];
        for (UIView *a = v; a; a = a.superview)
            [d appendFormat:@"%@ %p frame=%@ alpha=%.2f hidden=%d\n", NSStringFromClass(a.class), a,
                NSStringFromCGRect(a.frame), a.alpha, a.hidden];
        [d appendString:@"-- subview tree --\n"];
        HBTDescribeView(v, 0, 5, d);
        [d appendString:@"-- class chain (ivars + interesting methods) --\n"];
        HBTDescribeClassChain(v.class, [UIView class], d);
        HBTAppendLog(d);
    }

    NSString *state = HBTStateLine(v);
    NSString *last = objc_getAssociatedObject(v, HBTStateKey);
    if (![state isEqualToString:last]) {
        objc_setAssociatedObject(v, HBTStateKey, state, OBJC_ASSOCIATION_RETAIN);
        HBTAppendLog([NSString stringWithFormat:@"[%.1f] %p %@\n", CFAbsoluteTimeGetCurrent(), v, state]);
    }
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
    HBT_TRY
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
    HBT_CATCH("touch gesture")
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
    HBT_TRY
    HBTTrackView(self);
    HBTAttachTouchWatcher(self);
    HBTUpdateReplaceState(self);
    HBTApplyOverlay(self);
    HBT_CATCH("SBHomeGrabberView layoutSubviews")
}

- (void)didMoveToWindow {
    %orig;
    HBT_TRY
    if (self.window) {
        HBTTrackView(self);
        HBTAttachTouchWatcher(self);
        HBTUpdateReplaceState(self);
        HBTApplyOverlay(self);
    }
    HBT_CATCH("SBHomeGrabberView didMoveToWindow")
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
    HBT_TRY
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
    HBT_CATCH("UIApplication sendEvent")
}

%end

static void HBTReloadCallback(CFNotificationCenterRef center, void *observer,
                               CFStringRef name, const void *object,
                               CFDictionaryRef userInfo) {
    HBT_TRY
    HBTLoadPrefs();
    HBT_CATCH("reload notification")
}

// ---- Respring on request ("Apply Changes (Respring)" button) ----
// The button writes a timestamp to the preferences (reliable even when Darwin
// notifications don't cross the sandbox). The value is compared with the one seen at
// launch, so a respring only happens when the button is pressed again afterwards.
static double hbtRespringStampAtLaunch = 0.0;

static void HBTRespring(void) {
    // Plain objc_msgSend calls with exact signatures (performSelector: with an
    // unknown selector is rejected by -Werror,-Warc-performSelector-leaks).
    Class actionClass = NSClassFromString(@"SBSRelaunchAction");
    Class serviceClass = NSClassFromString(@"FBSSystemService");
    if (actionClass && serviceClass) {
        id (*makeAction)(Class, SEL, NSString *, NSUInteger, NSURL *) =
            (id (*)(Class, SEL, NSString *, NSUInteger, NSURL *))objc_msgSend;
        id action = makeAction(actionClass, NSSelectorFromString(@"actionWithReason:options:targetURL:"),
                               @"SlipperyBarRespring", 4, nil);   // 4 = fade-to-black transition
        id (*getService)(Class, SEL) = (id (*)(Class, SEL))objc_msgSend;
        id service = getService(serviceClass, NSSelectorFromString(@"sharedService"));
        if (action && service) {
            void (*sendActions)(id, SEL, NSSet *, id) = (void (*)(id, SEL, NSSet *, id))objc_msgSend;
            sendActions(service, NSSelectorFromString(@"sendActions:withResult:"),
                        [NSSet setWithObject:action], nil);
            return;
        }
    }
    UIApplication *app = [UIApplication sharedApplication];
    SEL relaunch = NSSelectorFromString(@"_relaunchSpringBoardNow");
    if ([app respondsToSelector:relaunch]) {
        void (*relaunchNow)(id, SEL) = (void (*)(id, SEL))objc_msgSend;
        relaunchNow(app, relaunch);
    }
}

static void HBTPollTick(CFRunLoopTimerRef timer, void *info) {
    HBT_TRY
    double stamp = HBTReadNumber(CFSTR("RespringRequest"), 0.0);
    if (stamp != hbtRespringStampAtLaunch) {
        hbtRespringStampAtLaunch = stamp;
        HBTRespring();
        return;
    }
    HBT_CATCH("poll tick / respring")
    HBT_TRY
    HBTLoadPrefs();
    HBT_CATCH("poll tick / prefs")
    HBT_TRY
    for (UIView *p in hbtPillViews) {
        HBTReplacePillLayout(p);
        UIView *host = objc_getAssociatedObject(p, HBTHostKey);
        if (host && HBTReplaceActive()) HBTApplySleepToView(host);
    }
    for (UIView *v in hbtTrackedViews) {
        HBTUpdateReplaceState(v);
        HBTApplyOverlay(v);
        HBTApplyIdleDim(v);
        HBTDebugObserve(v);
    }
    HBT_CATCH("poll tick / views")
}

%ctor {
    HBT_TRY
    HBTLoadPrefs();
    hbtRespringStampAtLaunch = HBTReadNumber(CFSTR("RespringRequest"), 0.0);
    HBT_CATCH("ctor / prefs")
    %init;
    // The real-bar hooks touch system classes, so they are only installed when
    // the user asked for that mode (Legacy Mode off). Default launches never
    // touch them.
    if (hbtReplaceBar) {
        BOOL hasLuma = (NSClassFromString(@"MTLumaDodgePillView") != nil);
        BOOL hasStatic = (NSClassFromString(@"MTStaticColorPillView") != nil);
        if (hasLuma) { %init(ReplLuma); }
        if (hasStatic) { %init(ReplStatic); }
        if (NSClassFromString(@"MTLumaDodgePillSettings")) { %init(ReplSettings); }
        hbtReplaceHooked = (hasLuma || hasStatic);
        if (!hbtReplaceHooked) {
            HBTAppendToFile(HBT_ERROR_LOGPATH, @"Real-bar mode was requested but MTLumaDodgePillView / MTStaticColorPillView were not found, so Legacy Mode is used.\n");
        }
    }
    HBT_TRY
    HBTDumpCandidateClasses();
    HBT_CATCH("ctor / class dump")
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
