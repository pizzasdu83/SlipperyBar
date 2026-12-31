#import "HBTPrefsListController.h"
#import "HBTPrefsHeaderView.h"
#import <Preferences/PSSpecifier.h>
#import <PhotosUI/PhotosUI.h>
#import <ImageIO/ImageIO.h>

#ifndef THEOS_PACKAGE_INSTALL_PREFIX
#define THEOS_PACKAGE_INSTALL_PREFIX "/var/jb"
#endif

/// Image du dossier commun aux tweaks Slippery (paquet com.pizzasdu83.slipperyassets).
/// THEOS_PACKAGE_INSTALL_PREFIX vaut "/var/jb" en rootless (et "" en rootful).
/// Renvoie nil si le paquet n'est pas installé : la ligne s'affiche alors sans icône.
static UIImage *SlipperySharedIcon(NSString *name) {
    static NSBundle *bundle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSString stringWithUTF8String:
            THEOS_PACKAGE_INSTALL_PREFIX "/Library/Application Support/SlipperyAssets.bundle"];
        bundle = [NSBundle bundleWithPath:path];
    });
    return [UIImage imageNamed:name inBundle:bundle compatibleWithTraitCollection:nil];
}

/// Settings-style icon: white SF Symbol on a rounded colored square.
static UIImage *HBTSymbolIcon(NSString *symbol, NSString *colorName) {
    NSDictionary<NSString *, UIColor *> *colors = @{
        @"purple": [UIColor systemPurpleColor], @"blue": [UIColor systemBlueColor],
        @"indigo": [UIColor systemIndigoColor], @"orange": [UIColor systemOrangeColor],
        @"gray": [UIColor systemGrayColor], @"green": [UIColor systemGreenColor],
        @"red": [UIColor systemRedColor], @"teal": [UIColor systemTealColor],
        @"pink": [UIColor systemPinkColor],
    };
    UIColor *color = colors[colorName] ?: [UIColor systemGrayColor];
    CGSize size = CGSizeMake(29.0, 29.0);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGRect rect = CGRectMake(0.0, 0.0, size.width, size.height);
        [color setFill];
        [[UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:6.5] fill];
        UIImageSymbolConfiguration *config =
            [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
        UIImage *glyph = [[UIImage systemImageNamed:symbol withConfiguration:config]
            imageWithTintColor:[UIColor whiteColor] renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (!glyph) return;
        CGSize glyphSize = glyph.size;
        [glyph drawInRect:CGRectMake((size.width - glyphSize.width) * 0.5,
                                     (size.height - glyphSize.height) * 0.5,
                                     glyphSize.width, glyphSize.height)];
    }];
}

/// Gives their image to rows that have a "sharedIcon" key (shared Slippery assets)
/// or a "symbol" key (SF Symbol on a colored square) in their plist.
static void ApplySharedIcons(NSArray<PSSpecifier *> *specifiers) {
    for (PSSpecifier *specifier in specifiers) {
        NSString *iconName = [specifier propertyForKey:@"sharedIcon"];
        UIImage *icon = iconName ? SlipperySharedIcon(iconName) : nil;
        NSString *symbol = [specifier propertyForKey:@"symbol"];
        if (!icon && symbol) {
            icon = HBTSymbolIcon(symbol, [specifier propertyForKey:@"symbolColor"]);
        }
        if (icon) {
            [specifier setProperty:icon forKey:@"iconImage"];
        }
    }
}


// ---- Custom image ----

static const NSUInteger kHBTMaxAnimatedBytes = 2 * 1024 * 1024;

/// YES for a multi-frame GIF or APNG.
static BOOL HBTIsAnimatedData(NSData *data) {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return NO;
    NSString *type = (__bridge NSString *)CGImageSourceGetType(src);
    BOOL animated = CGImageSourceGetCount(src) > 1 &&
        ([type isEqualToString:@"com.compuserve.gif"] || [type isEqualToString:@"public.png"]);
    CFRelease(src);
    return animated;
}

/// Shrinks the picked image (max 512 px on its longest side) and encodes it:
/// PNG if it has transparency, JPEG otherwise. It is stored directly in the
/// tweak's preferences, so SpringBoard never needs to read a file.
static NSData *HBTEncodeImage(UIImage *image) {
    CGSize size = image.size;
    if (size.width < 1.0 || size.height < 1.0) return nil;
    CGFloat scale = MIN(1.0, 512.0 / MAX(size.width, size.height));
    CGSize target = CGSizeMake(MAX(1.0, floor(size.width * scale)), MAX(1.0, floor(size.height * scale)));

    CGImageAlphaInfo alpha = image.CGImage ? CGImageGetAlphaInfo(image.CGImage) : kCGImageAlphaNone;
    BOOL hasAlpha = !(alpha == kCGImageAlphaNone || alpha == kCGImageAlphaNoneSkipFirst || alpha == kCGImageAlphaNoneSkipLast);

    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1.0;
    format.opaque = !hasAlpha;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    UIImage *out = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [image drawInRect:CGRectMake(0.0, 0.0, target.width, target.height)];
    }];
    return hasAlpha ? UIImagePNGRepresentation(out) : UIImageJPEGRepresentation(out, 0.9);
}

static void HBTPostReload(void) {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.pizzasdu83.homebartint/reload"), NULL, NULL, YES);
}

@interface HBTPrefsListController () <PHPickerViewControllerDelegate>
@property (nonatomic, strong) HBTPrefsHeaderView *hbtHeaderView;
@end

@implementation HBTPrefsListController

/// The main screen loads Root.plist. The category screens are the same controller
/// opened from a link row that carries a "plistName" (Colors, Size, Image...).
- (NSString *)hbtPlistName {
    NSString *name = [self.specifier propertyForKey:@"plistName"];
    return name.length ? name : @"Root";
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:[self hbtPlistName] target:self];
        ApplySharedIcons(_specifiers);
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // The banner is only for the main screen.
    if ([[self hbtPlistName] isEqualToString:@"Root"]) {
        self.hbtHeaderView = [[HBTPrefsHeaderView alloc] initWithTitle:@"Slippery Bar"];
        self.table.tableHeaderView = self.hbtHeaderView;
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!self.hbtHeaderView) return;
    UITableView *table = self.table;
    if (table.tableHeaderView != self.hbtHeaderView) return;

    CGFloat width = table.bounds.size.width;
    if (width <= 0.0) return;
    CGFloat height = [self.hbtHeaderView sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height;
    CGRect frame = self.hbtHeaderView.frame;
    if (fabs(frame.size.width - width) > 0.5 || fabs(frame.size.height - height) > 0.5) {
        self.hbtHeaderView.frame = CGRectMake(0.0, 0.0, width, height);
        table.tableHeaderView = self.hbtHeaderView;
    }
}

- (void)openSourceRepository {
    NSURL *url = [NSURL URLWithString:@"https://github.com/pizzasdu83/SlipperyBar"];
    if (url) [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    NSIndexPath *selected = self.table.indexPathForSelectedRow;
    if (selected) [self.table deselectRowAtIndexPath:selected animated:YES];
}

- (void)openButterfly {
    NSURL *url = [NSURL URLWithString:@"https://youtu.be/dtCZMge7oHQ"];
    if (url) [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    NSIndexPath *selected = self.table.indexPathForSelectedRow;
    if (selected) [self.table deselectRowAtIndexPath:selected animated:YES];
}

- (void)openMeInHalf {
    NSURL *url = [NSURL URLWithString:@"https://discord.gg/cHuKAXeQ7W"];
    if (url) [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    NSIndexPath *selected = self.table.indexPathForSelectedRow;
    if (selected) [self.table deselectRowAtIndexPath:selected animated:YES];
}

- (void)chooseImage {
    NSIndexPath *selected = self.table.indexPathForSelectedRow;
    if (selected) [self.table deselectRowAtIndexPath:selected animated:YES];

    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.filter = [PHPickerFilter imagesFilter];
    config.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *result = results.firstObject;
    if (!result) return;

    NSItemProvider *provider = result.itemProvider;
    __weak HBTPrefsListController *weakSelf = self;

    void (^finish)(NSData *, NSString *) = ^(NSData *data, NSString *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (data) [weakSelf hbtStoreImageData:data];
            else [weakSelf hbtShowImageError:error];
        });
    };

    // GIF / PNG: load the original bytes so animations are preserved.
    NSString *rawType = nil;
    if ([provider.registeredTypeIdentifiers containsObject:@"com.compuserve.gif"]) rawType = @"com.compuserve.gif";
    else if ([provider.registeredTypeIdentifiers containsObject:@"public.png"]) rawType = @"public.png";

    if (rawType) {
        [provider loadDataRepresentationForTypeIdentifier:rawType completionHandler:^(NSData *raw, NSError *err) {
            if (!raw) { finish(nil, nil); return; }
            if (HBTIsAnimatedData(raw)) {
                if (raw.length > kHBTMaxAnimatedBytes) finish(nil, @"This animated image is too big (2 MB max). Try a smaller or shorter one.");
                else finish(raw, nil);
                return;
            }
            UIImage *image = [UIImage imageWithData:raw];
            finish(image ? HBTEncodeImage(image) : nil, nil);
        }];
        return;
    }

    if (![provider canLoadObjectOfClass:[UIImage class]]) { finish(nil, nil); return; }
    [provider loadObjectOfClass:[UIImage class] completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
        finish([object isKindOfClass:[UIImage class]] ? HBTEncodeImage((UIImage *)object) : nil, nil);
    }];
}

- (void)hbtStoreImageData:(NSData *)data {
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:@"com.pizzasdu83.homebartint"];
    [defaults setObject:data forKey:@"ImageData"];
    [defaults setObject:@((long long)(CFAbsoluteTimeGetCurrent() * 1000.0)) forKey:@"ImageVersion"];
    [defaults setBool:YES forKey:@"ImageEnabled"];
    [defaults synchronize];
    HBTPostReload();
    // Refresh the "Use Custom Image" switch, which was just turned on.
    _specifiers = nil;
    [self reloadSpecifiers];
}

- (void)respringNow {
    NSIndexPath *selected = self.table.indexPathForSelectedRow;
    if (selected) [self.table deselectRowAtIndexPath:selected animated:YES];

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Respring now?"
        message:@"This applies the Legacy Mode setting."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Respring" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:@"com.pizzasdu83.homebartint"];
        [defaults setObject:@((long long)(CFAbsoluteTimeGetCurrent() * 1000.0)) forKey:@"RespringRequest"];
        [defaults synchronize];
        HBTPostReload();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)removeImage {
    NSIndexPath *selected = self.table.indexPathForSelectedRow;
    if (selected) [self.table deselectRowAtIndexPath:selected animated:YES];

    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:@"com.pizzasdu83.homebartint"];
    [defaults removeObjectForKey:@"ImageData"];
    [defaults setObject:@((long long)(CFAbsoluteTimeGetCurrent() * 1000.0)) forKey:@"ImageVersion"];
    [defaults setBool:NO forKey:@"ImageEnabled"];
    [defaults synchronize];
    HBTPostReload();
    _specifiers = nil;
    [self reloadSpecifiers];
}

- (void)hbtShowImageError:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Couldn't use this image"
        message:message ?: @"Try another image."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmResetSettings {
    NSIndexPath *selected = self.table.indexPathForSelectedRow;
    if (selected) [self.table deselectRowAtIndexPath:selected animated:YES];

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Reset All Settings?"
        message:@"This restores Slippery Bar to its default colors, opacity and mode."
        preferredStyle:UIAlertControllerStyleAlert];

    __weak HBTPrefsListController *weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            [weakSelf hbtPerformReset];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)hbtPerformReset {
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:@"com.pizzasdu83.homebartint"];
    NSArray<NSString *> *keys = @[
        @"Enabled", @"GradientEnabled",
        @"Color1R", @"Color1G", @"Color1B", @"Color1Hex",
        @"Color2R", @"Color2G", @"Color2B", @"Color2Hex",
        @"Angle", @"NormalOpacity", @"DimmedOpacity", @"BarWidth", @"BarWidthLandscape",
        @"ImageEnabled", @"ImageStretch", @"ImageData", @"ImageVersion",
        @"ImageCalibrate", @"ImageSizeX", @"ImageSizeY", @"ImageOffsetX", @"ImageOffsetY",
        @"ImageRotation", @"ImageCrop", @"ImageFlip",
        @"ImageSizeXLand", @"ImageSizeYLand", @"ImageOffsetXLand", @"ImageOffsetYLand",
        @"ImageTintHex", @"ImageTintStrength", @"ImageTintKeepShading", @"ImageSpeed", @"ImageMaxDelay", @"DebugLog", @"SleepDelay", @"SleepFade",
        @"ReplaceBar", @"LegacyMode", @"BarHeight", @"BarHeightLandscape", @"BarEdgeSpacing", @"BarEdgeSpacingLandscape",
    ];
    for (NSString *key in keys) [defaults removeObjectForKey:key];
    [defaults synchronize];

    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.pizzasdu83.homebartint/reload"), NULL, NULL, YES);

    // Force this page to rebuild its rows from scratch so the sliders/switches
    // reflect the restored defaults immediately instead of stale values.
    _specifiers = nil;
    [self reloadSpecifiers];
}

@end
