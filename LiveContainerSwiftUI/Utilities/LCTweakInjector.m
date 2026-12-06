//
//  LCTweakInjector.m
//  LiveContainerSwiftUI
//

#import "LCTweakInjector.h"
#import "LCMachOLoadCommands.h"

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <mach/machine.h>
#include <mach-o/fat.h>

typedef NS_ENUM(int, LCSliceAccess) {
    LCSliceAccessRead,
    // Writable, but the changes are dropped: to check an edit fits every slice first.
    LCSliceAccessTrial,
    LCSliceAccessWrite,
};

// Returns NO to stop.
typedef BOOL (^LCSliceBlock)(struct mach_header_64 *header, size_t size);

// Maps the file and calls `block` with each of its arm64 slices. Returns nil, or what went wrong.
static NSString *LCForEachArm64Slice(NSString *path, LCSliceAccess access, NS_NOESCAPE LCSliceBlock block) {
    NSString *name = path.lastPathComponent;
    int fd = open(path.fileSystemRepresentation, access == LCSliceAccessWrite ? O_RDWR : O_RDONLY);
    if (fd < 0) {
        return [NSString stringWithFormat:@"Couldn't open %@: %s", name, strerror(errno)];
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return [NSString stringWithFormat:@"%@ is not a Mach-O file", name];
    }
    size_t fileSize = (size_t)st.st_size;
    int protection = access == LCSliceAccessRead ? PROT_READ : (PROT_READ | PROT_WRITE);
    int flags = access == LCSliceAccessWrite ? MAP_SHARED : MAP_PRIVATE;
    uint8_t *map = mmap(NULL, fileSize, protection, flags, fd, 0);
    if (map == MAP_FAILED) {
        NSString *error = [NSString stringWithFormat:@"Couldn't map %@: %s", name, strerror(errno)];
        close(fd);
        return error;
    }

    NSString *error = nil;
    NSUInteger sliceCount = 0;
    uint32_t magic = *(uint32_t *)map;
    if (magic == FAT_CIGAM || magic == FAT_CIGAM_64) {
        BOOL fat64 = magic == FAT_CIGAM_64;
        uint32_t archCount = OSSwapBigToHostInt32(((struct fat_header *)map)->nfat_arch);
        size_t archSize = fat64 ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
        if (sizeof(struct fat_header) + (uint64_t)archCount * archSize > fileSize) {
            error = [NSString stringWithFormat:@"%@ is damaged", name];
            archCount = 0;
        }
        for (uint32_t i = 0; i < archCount; i++) {
            uint8_t *arch = map + sizeof(struct fat_header) + i * archSize;
            cpu_type_t cpuType;
            uint64_t offset, size;
            if (fat64) {
                struct fat_arch_64 *arch64 = (struct fat_arch_64 *)arch;
                cpuType = (cpu_type_t)OSSwapBigToHostInt32((uint32_t)arch64->cputype);
                offset = OSSwapBigToHostInt64(arch64->offset);
                size = OSSwapBigToHostInt64(arch64->size);
            } else {
                struct fat_arch *arch32 = (struct fat_arch *)arch;
                cpuType = (cpu_type_t)OSSwapBigToHostInt32((uint32_t)arch32->cputype);
                offset = OSSwapBigToHostInt32(arch32->offset);
                size = OSSwapBigToHostInt32(arch32->size);
            }
            if (cpuType != CPU_TYPE_ARM64) {
                continue;
            }
            if (offset > fileSize || size > fileSize - offset || size < sizeof(struct mach_header_64)) {
                error = [NSString stringWithFormat:@"%@ is damaged", name];
                break;
            }
            struct mach_header_64 *header = (struct mach_header_64 *)(map + offset);
            if (header->magic != MH_MAGIC_64) {
                continue;
            }
            sliceCount++;
            if (!block(header, (size_t)size)) {
                break;
            }
        }
    } else if (magic == MH_MAGIC_64) {
        struct mach_header_64 *header = (struct mach_header_64 *)map;
        if (header->cputype == CPU_TYPE_ARM64) {
            sliceCount++;
            block(header, fileSize);
        }
    } else {
        error = [NSString stringWithFormat:@"%@ is not a Mach-O file", name];
    }

    if (access == LCSliceAccessWrite) {
        msync(map, fileSize, MS_SYNC);
    }
    munmap(map, fileSize);
    close(fd);
    if (!error && sliceCount == 0) {
        error = [NSString stringWithFormat:@"%@ has no arm64 code", name];
    }
    return error;
}

static void LCCollectDependency(const char *name, uint32_t cmd, void *context) {
    NSMutableArray<NSString *> *dependencies = (__bridge NSMutableArray<NSString *> *)context;
    NSString *dependency = [NSString stringWithUTF8String:name];
    if (dependency) {
        [dependencies addObject:dependency];
    }
}

NSArray<NSString *> *LCMachODylibDependencies(NSString *path, NSString **error) {
    NSMutableArray<NSString *> *dependencies = [NSMutableArray new];
    __block BOOL malformed = NO;
    NSString *sliceError = LCForEachArm64Slice(path, LCSliceAccessRead, ^BOOL(struct mach_header_64 *header, size_t size) {
        malformed = LCForEachDylibDependency(header, size, LCCollectDependency, (__bridge void *)dependencies) != LCMachOEditOK;
        return NO;
    });
    if (!sliceError && malformed) {
        sliceError = [NSString stringWithFormat:@"%@ is damaged", path.lastPathComponent];
    }
    if (sliceError) {
        if (error) {
            *error = sliceError;
        }
        return nil;
    }
    return dependencies;
}

NSString *LCMachOEditDylibs(NSString *path, NSDictionary<NSString *, NSString *> *replacements, NSString *addPath, BOOL weak) {
    // The strings stay alive as long as the dictionary and addPath do.
    NSUInteger count = replacements.count;
    LCDylibReplacement *list = count ? calloc(count, sizeof(LCDylibReplacement)) : NULL;
    if (count && !list) {
        return @"Out of memory";
    }
    __block NSUInteger index = 0;
    [replacements enumerateKeysAndObjectsUsingBlock:^(NSString *oldName, NSString *newName, BOOL *stop) {
        list[index].oldName = oldName.UTF8String;
        list[index].newName = newName.UTF8String;
        index++;
    }];
    const char *add = addPath.UTF8String;

    NSString *error = nil;
    // First on a throwaway copy, so a slice without room leaves the file untouched.
    const LCSliceAccess passes[] = {LCSliceAccessTrial, LCSliceAccessWrite};
    for (int pass = 0; pass < 2 && !error; pass++) {
        __block LCMachOEditResult result = LCMachOEditOK;
        error = LCForEachArm64Slice(path, passes[pass], ^BOOL(struct mach_header_64 *header, size_t size) {
            result = LCEditDylibCommands(header, size, list, count, add, weak);
            return result == LCMachOEditOK;
        });
        if (!error && result == LCMachOEditNoSpace) {
            error = [NSString stringWithFormat:@"There's no room left in %@ for more load commands", path.lastPathComponent];
        } else if (!error && result != LCMachOEditOK) {
            error = [NSString stringWithFormat:@"%@ is damaged", path.lastPathComponent];
        }
    }
    free(list);
    return error;
}

BOOL LCMachOIsEncrypted(NSString *path) {
    __block BOOL encrypted = NO;
    LCForEachArm64Slice(path, LCSliceAccessRead, ^BOOL(struct mach_header_64 *header, size_t size) {
        encrypted = LCSliceIsEncrypted(header, size);
        return !encrypted;
    });
    return encrypted;
}
