#import "HBTPrefsListController.h"
#import "HBTPrefsHeaderView.h"
#import <Preferences/PSSpecifier.h>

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

/// Donne leur image aux lignes qui ont une clé "sharedIcon" dans Root.plist
static void ApplySharedIcons(NSArray<PSSpecifier *> *specifiers) {
    for (PSSpecifier *specifier in specifiers) {
        NSString *iconName = [specifier propertyForKey:@"sharedIcon"];
        UIImage *icon = iconName ? SlipperySharedIcon(iconName) : nil;
        if (icon) {
            [specifier setProperty:icon forKey:@"iconImage"];
        }
    }
}

@interface HBTPrefsListController ()
@property (nonatomic, strong) HBTPrefsHeaderView *hbtHeaderView;
@end

@implementation HBTPrefsListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        ApplySharedIcons(_specifiers);
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.hbtHeaderView = [[HBTPrefsHeaderView alloc] initWithTitle:@"Slippery Bar"];
    self.table.tableHeaderView = self.hbtHeaderView;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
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
