#import "HBTCalibrationListController.h"

@implementation HBTCalibrationListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Calibration" target:self];
    }
    return _specifiers;
}

@end
