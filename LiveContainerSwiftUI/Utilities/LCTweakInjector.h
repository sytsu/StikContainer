//
//  LCTweakInjector.h
//  LiveContainerSwiftUI
//
//  File-level helpers for injecting tweaks into an app before it is sideloaded. They work on
//  every arm64 slice of a thin or fat Mach-O file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The dylibs the file loads, in load command order, read from its first arm64 slice.
// nil, with `error` set, when it isn't a Mach-O file with an arm64 slice.
NSArray<NSString *> * _Nullable LCMachODylibDependencies(NSString *path, NSString * _Nullable * _Nullable error);

// Points the dependencies named in `replacements` (old name to new name) at their new name and,
// when `addPath` is given and not loaded yet, adds a load command for it after all the others.
// Every arm64 slice is changed, or none is. Returns nil, or what went wrong.
NSString * _Nullable LCMachOEditDylibs(NSString *path, NSDictionary<NSString *, NSString *> *replacements,
                                       NSString * _Nullable addPath, BOOL weak);

// Whether an arm64 slice of the file is still FairPlay-encrypted.
BOOL LCMachOIsEncrypted(NSString *path);

NS_ASSUME_NONNULL_END
