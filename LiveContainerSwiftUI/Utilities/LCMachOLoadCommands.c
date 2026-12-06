//
//  LCMachOLoadCommands.c
//  LiveContainerSwiftUI
//

#include "LCMachOLoadCommands.h"

#include <stdlib.h>
#include <string.h>

#ifndef LC_LOAD_UPWARD_DYLIB
#define LC_LOAD_UPWARD_DYLIB (0x23 | LC_REQ_DYLD)
#endif

static bool LCIsDylibCommand(uint32_t cmd) {
    switch (cmd) {
        case LC_LOAD_DYLIB:
        case LC_LOAD_WEAK_DYLIB:
        case LC_REEXPORT_DYLIB:
        case LC_LAZY_LOAD_DYLIB:
        case LC_LOAD_UPWARD_DYLIB:
            return true;
        default:
            return false;
    }
}

// The load commands of a 64-bit slice, checked to lie inside it.
static const uint8_t *LCLoadCommands(const struct mach_header_64 *header, size_t sliceSize) {
    if (sliceSize < sizeof(struct mach_header_64) || header->magic != MH_MAGIC_64) {
        return NULL;
    }
    if (header->sizeofcmds > sliceSize - sizeof(struct mach_header_64)) {
        return NULL;
    }
    const uint8_t *commands = (const uint8_t *)header + sizeof(struct mach_header_64);
    uint32_t offset = 0;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (header->sizeofcmds - offset < sizeof(struct load_command)) {
            return NULL;
        }
        const struct load_command *command = (const struct load_command *)(commands + offset);
        if (command->cmdsize < sizeof(struct load_command) || command->cmdsize > header->sizeofcmds - offset) {
            return NULL;
        }
        offset += command->cmdsize;
    }
    return commands;
}

// The name a dylib load command carries, or NULL when it isn't a terminated string inside it.
static const char *LCDylibName(const struct load_command *command) {
    if (command->cmdsize < sizeof(struct dylib_command)) {
        return NULL;
    }
    const struct dylib_command *dylib = (const struct dylib_command *)command;
    uint32_t offset = dylib->dylib.name.offset;
    if (offset < sizeof(struct dylib_command) || offset >= command->cmdsize) {
        return NULL;
    }
    const char *name = (const char *)command + offset;
    if (memchr(name, 0, command->cmdsize - offset) == NULL) {
        return NULL;
    }
    return name;
}

LCMachOEditResult LCForEachDylibDependency(const struct mach_header_64 *header, size_t sliceSize,
                                           LCDylibDependencyCallback callback, void *context) {
    const uint8_t *command = LCLoadCommands(header, sliceSize);
    if (!command) {
        return LCMachOEditMalformed;
    }
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *loadCommand = (const struct load_command *)command;
        if (LCIsDylibCommand(loadCommand->cmd)) {
            const char *name = LCDylibName(loadCommand);
            if (name) {
                callback(name, loadCommand->cmd, context);
            }
        }
        command += loadCommand->cmdsize;
    }
    return LCMachOEditOK;
}

// Where load commands have to end: the first byte of section or segment data in the file.
static uint64_t LCLoadCommandsLimit(const struct mach_header_64 *header) {
    uint64_t limit = UINT64_MAX;
    const uint8_t *command = (const uint8_t *)header + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *loadCommand = (const struct load_command *)command;
        if (loadCommand->cmd == LC_SEGMENT_64 && loadCommand->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
            if (segment->fileoff != 0 && segment->filesize != 0 && segment->fileoff < limit) {
                limit = segment->fileoff;
            }
            uint32_t maxSections = (loadCommand->cmdsize - sizeof(struct segment_command_64)) / sizeof(struct section_64);
            uint32_t sectionCount = segment->nsects < maxSections ? segment->nsects : maxSections;
            const struct section_64 *sections = (const struct section_64 *)(segment + 1);
            for (uint32_t j = 0; j < sectionCount; j++) {
                uint32_t type = sections[j].flags & SECTION_TYPE;
                if (type == S_ZEROFILL || type == S_GB_ZEROFILL || type == S_THREAD_LOCAL_ZEROFILL) {
                    continue;
                }
                if (sections[j].offset != 0 && sections[j].size != 0 && sections[j].offset < limit) {
                    limit = sections[j].offset;
                }
            }
        }
        command += loadCommand->cmdsize;
    }
    return limit;
}

// Appends a dylib load command for `name` at `out`, which has room for it. Returns its size.
static uint32_t LCWriteDylibCommand(uint8_t *out, uint32_t cmd, const struct dylib *original, const char *name) {
    size_t nameLength = strlen(name);
    uint32_t size = (uint32_t)((sizeof(struct dylib_command) + nameLength + 1 + 7) & ~(size_t)7);
    memset(out, 0, size);
    struct dylib_command *command = (struct dylib_command *)out;
    command->cmd = cmd;
    command->cmdsize = size;
    command->dylib.name.offset = sizeof(struct dylib_command);
    // The library put in its place has its own versions: ask for none.
    command->dylib.timestamp = original ? original->timestamp : 2;
    command->dylib.current_version = 0;
    command->dylib.compatibility_version = 0;
    memcpy(out + sizeof(struct dylib_command), name, nameLength);
    return size;
}

static uint32_t LCDylibCommandSize(const char *name) {
    return (uint32_t)((sizeof(struct dylib_command) + strlen(name) + 1 + 7) & ~(size_t)7);
}

LCMachOEditResult LCEditDylibCommands(struct mach_header_64 *header, size_t sliceSize,
                                      const LCDylibReplacement *replacements, size_t replacementCount,
                                      const char *addName, bool addWeak) {
    const uint8_t *commands = LCLoadCommands(header, sliceSize);
    if (!commands) {
        return LCMachOEditMalformed;
    }

    // Size the new load commands first.
    uint64_t newSize = 0;
    bool alreadyLoaded = false;
    const uint8_t *command = commands;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *loadCommand = (const struct load_command *)command;
        uint32_t size = loadCommand->cmdsize;
        if (LCIsDylibCommand(loadCommand->cmd)) {
            const char *name = LCDylibName(loadCommand);
            for (size_t r = 0; name && r < replacementCount; r++) {
                if (strcmp(name, replacements[r].oldName) == 0) {
                    name = replacements[r].newName;
                    size = LCDylibCommandSize(name);
                    break;
                }
            }
            if (name && addName && strcmp(name, addName) == 0) {
                alreadyLoaded = true;
            }
        }
        newSize += size;
        command += loadCommand->cmdsize;
    }
    bool add = addName && !alreadyLoaded;
    if (add) {
        newSize += LCDylibCommandSize(addName);
    }

    uint64_t limit = LCLoadCommandsLimit(header);
    if (limit > sliceSize) {
        limit = sliceSize;
    }
    if (sizeof(struct mach_header_64) + newSize > limit) {
        return LCMachOEditNoSpace;
    }

    uint8_t *buffer = calloc(1, newSize ? newSize : 1);
    if (!buffer) {
        return LCMachOEditNoSpace;
    }
    uint32_t offset = 0;
    command = commands;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *loadCommand = (const struct load_command *)command;
        const char *replacement = NULL;
        if (LCIsDylibCommand(loadCommand->cmd)) {
            const char *name = LCDylibName(loadCommand);
            for (size_t r = 0; name && r < replacementCount; r++) {
                if (strcmp(name, replacements[r].oldName) == 0) {
                    replacement = replacements[r].newName;
                    break;
                }
            }
        }
        if (replacement) {
            const struct dylib_command *dylib = (const struct dylib_command *)command;
            offset += LCWriteDylibCommand(buffer + offset, loadCommand->cmd, &dylib->dylib, replacement);
        } else {
            memcpy(buffer + offset, command, loadCommand->cmdsize);
            offset += loadCommand->cmdsize;
        }
        command += loadCommand->cmdsize;
    }
    uint32_t ncmds = header->ncmds;
    if (add) {
        offset += LCWriteDylibCommand(buffer + offset, addWeak ? LC_LOAD_WEAK_DYLIB : LC_LOAD_DYLIB, NULL, addName);
        ncmds++;
    }

    uint8_t *destination = (uint8_t *)header + sizeof(struct mach_header_64);
    uint32_t oldSize = header->sizeofcmds;
    memcpy(destination, buffer, offset);
    if (oldSize > offset) {
        memset(destination + offset, 0, oldSize - offset);
    }
    free(buffer);
    header->ncmds = ncmds;
    header->sizeofcmds = offset;
    return LCMachOEditOK;
}

bool LCSliceIsEncrypted(const struct mach_header_64 *header, size_t sliceSize) {
    const uint8_t *command = LCLoadCommands(header, sliceSize);
    if (!command) {
        return false;
    }
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *loadCommand = (const struct load_command *)command;
        if ((loadCommand->cmd == LC_ENCRYPTION_INFO_64 && loadCommand->cmdsize >= sizeof(struct encryption_info_command_64)) ||
            (loadCommand->cmd == LC_ENCRYPTION_INFO && loadCommand->cmdsize >= sizeof(struct encryption_info_command))) {
            if (((const struct encryption_info_command *)command)->cryptid != 0) {
                return true;
            }
        }
        command += loadCommand->cmdsize;
    }
    return false;
}
