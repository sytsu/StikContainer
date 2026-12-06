//
//  LCMachOLoadCommands.h
//  LiveContainerSwiftUI
//
//  Reads and edits the dylib load commands of a Mach-O file: used to inject tweaks into an app
//  before it is sideloaded. Plain C so it can be tested anywhere.
//

#ifndef LCMachOLoadCommands_h
#define LCMachOLoadCommands_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <mach-o/loader.h>

typedef enum {
    LCMachOEditOK = 0,
    // The new load commands don't fit before the first section's data.
    LCMachOEditNoSpace = 1,
    // The load commands are damaged, or it isn't a 64-bit Mach-O.
    LCMachOEditMalformed = 2,
} LCMachOEditResult;

typedef struct {
    const char *oldName;
    const char *newName;
} LCDylibReplacement;

typedef void (*LCDylibDependencyCallback)(const char *name, uint32_t cmd, void *context);

// Calls `callback` for every dylib the slice loads (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB,
// LC_REEXPORT_DYLIB, LC_LAZY_LOAD_DYLIB, LC_LOAD_UPWARD_DYLIB), in load command order.
// `sliceSize` is how many bytes from `header` belong to the slice.
LCMachOEditResult LCForEachDylibDependency(const struct mach_header_64 *header, size_t sliceSize,
                                           LCDylibDependencyCallback callback, void *context);

// Edits the slice's load commands in place. Dependencies named in `replacements` are pointed at
// the new name (their order, and so the library ordinals binds use, is kept). When `addName` is
// given and the slice doesn't load it yet, a load command for it is added after all the others.
// Nothing is changed unless everything fits.
LCMachOEditResult LCEditDylibCommands(struct mach_header_64 *header, size_t sliceSize,
                                      const LCDylibReplacement *replacements, size_t replacementCount,
                                      const char *addName, bool addWeak);

// Whether the slice is still FairPlay-encrypted (an App Store app that wasn't decrypted).
bool LCSliceIsEncrypted(const struct mach_header_64 *header, size_t sliceSize);

#endif /* LCMachOLoadCommands_h */
