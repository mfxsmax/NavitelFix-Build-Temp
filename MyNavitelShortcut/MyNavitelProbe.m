#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <stdint.h>
#import <stdbool.h>
#import <string.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>

static const uint8_t kExpectedUUID[16] = {
    0x45,0x86,0x80,0x7c,0x13,0x08,0x3d,0x12,
    0xb2,0xf4,0x4a,0x33,0x49,0x96,0x26,0x3a
};

typedef struct {
    char magic[8];
    uint32_t version;
    uint32_t sectionCount;
    uint8_t imageUUID[16];
    int64_t imageSlide;
} NVProbeHeader;

typedef struct {
    char segment[16];
    char section[16];
    uint64_t vmaddr;
    uint64_t size;
} NVProbeSection;

typedef struct {
    NVProbeSection header;
    const uint8_t *mapped;
} NVProbeRecord;

static BOOL nvReadableRange(const void *ptr, size_t length) {
    if (!ptr || !length) return NO;
    vm_address_t region = (vm_address_t)ptr;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info = {0};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &region, &regionSize,
        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    uintptr_t start = (uintptr_t)ptr;
    return kr == KERN_SUCCESS && (info.protection & VM_PROT_READ) &&
        start >= (uintptr_t)region &&
        start - (uintptr_t)region <= regionSize &&
        length <= regionSize - (start - (uintptr_t)region);
}

static BOOL nvWriteAll(int fd, const void *bytes, size_t length) {
    const uint8_t *p = (const uint8_t *)bytes;
    while (length) {
        ssize_t n = write(fd, p, length);
        if (n <= 0) return NO;
        p += (size_t)n;
        length -= (size_t)n;
    }
    return YES;
}

static BOOL nvWantedSection(const char *segment, const char *section) {
    if (strcmp(segment, "__TEXT") == 0) {
        static const char *textWanted[] = {
            "__cstring", "__objc_methname", "__objc_classname", "__objc_ivarname"
        };
        for (size_t i = 0; i < sizeof(textWanted) / sizeof(textWanted[0]); ++i)
            if (strcmp(section, textWanted[i]) == 0) return YES;
        return NO;
    }
    if (strcmp(segment, "__DATA") != 0 && strcmp(segment, "__DATA_CONST") != 0)
        return NO;
    static const char *wanted[] = {
        "__const", "__objc_classlist", "__objc_nlclslist",
        "__objc_catlist", "__objc_nlcatlist", "__objc_protolist",
        "__objc_protorefs", "__objc_const", "__objc_selrefs",
        "__objc_classrefs", "__objc_superrefs", "__objc_ivar",
        "__objc_data"
    };
    for (size_t i = 0; i < sizeof(wanted) / sizeof(wanted[0]); ++i)
        if (strcmp(section, wanted[i]) == 0) return YES;
    return NO;
}

static void nvWriteStatus(NSString *documents, NSString *message) {
    NSString *path = [documents stringByAppendingPathComponent:@"MyNavitelProbe.log"];
    int fd = open(path.fileSystemRepresentation,
        O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) return;
    NSData *data = [message dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length) (void)nvWriteAll(fd, data.bytes, data.length);
    (void)write(fd, "\n", 1);
    (void)fsync(fd);
    close(fd);
}

static void nvDumpMetadata(void) {
    const struct mach_header_64 *mh = NULL;
    intptr_t slide = 0;
    const char *imagePath = NULL;
    uint32_t imageCount = _dyld_image_count();

    for (uint32_t i = 0; i < imageCount; ++i) {
        const char *candidate = _dyld_get_image_name(i);
        if (candidate && strstr(candidate, "/navitel.app/navitel")) {
            const struct mach_header *h = _dyld_get_image_header(i);
            if (h && h->magic == MH_MAGIC_64) {
                mh = (const struct mach_header_64 *)h;
                slide = _dyld_get_image_vmaddr_slide(i);
                imagePath = candidate;
                break;
            }
        }
    }

    NSString *documents = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!documents.length) return;
    if (!mh || !imagePath) {
        nvWriteStatus(documents, @"ERROR: Navitel main image not found");
        return;
    }

    uint8_t uuid[16] = {0};
    BOOL uuidFound = NO;
    const uint8_t *cursor = (const uint8_t *)(mh + 1);
    const uint8_t *commandsEnd = cursor + mh->sizeofcmds;
    for (uint32_t i = 0; i < mh->ncmds; ++i) {
        if (cursor + sizeof(struct load_command) > commandsEnd) break;
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmdsize < sizeof(*lc) || lc->cmdsize > (size_t)(commandsEnd - cursor)) break;
        if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            const struct uuid_command *uc = (const struct uuid_command *)lc;
            memcpy(uuid, uc->uuid, sizeof(uuid));
            uuidFound = YES;
            break;
        }
        cursor += lc->cmdsize;
    }

    if (!uuidFound || memcmp(uuid, kExpectedUUID, sizeof(uuid)) != 0) {
        nvWriteStatus(documents, @"ERROR: Navitel executable UUID does not match 9.10.1715.0 expected build");
        return;
    }

    const struct load_command *command =
        (const struct load_command *)((const uint8_t *)mh + sizeof(struct mach_header_64));
    NVProbeRecord records[64];
    memset(records, 0, sizeof(records));
    uint32_t count = 0;
    uint64_t total = 0;

    for (uint32_t c = 0; c < mh->ncmds; ++c) {
        if ((const uint8_t *)command + sizeof(*command) >
            (const uint8_t *)mh + sizeof(struct mach_header_64) + mh->sizeofcmds)
            break;
        if (command->cmdsize < sizeof(*command)) break;
        if (command->cmd == LC_SEGMENT_64 &&
            command->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *segment =
                (const struct segment_command_64 *)command;
            size_t required = sizeof(*segment) +
                (size_t)segment->nsects * sizeof(struct section_64);
            if (required <= command->cmdsize) {
                const struct section_64 *sections =
                    (const struct section_64 *)(segment + 1);
                for (uint32_t s = 0; s < segment->nsects; ++s) {
                    char segName[17] = {0}, secName[17] = {0};
                    memcpy(segName, segment->segname, 16);
                    memcpy(secName, sections[s].sectname, 16);
                    uint64_t size = sections[s].size;

                    // Export only two narrowly scoped __data windows around
                    // the My Navitel callback/class vtable candidates found
                    // in the verified 9.10.1715 __TEXT disassembly. Do not
                    // export the full writable __data section.
                    if (strcmp(segName, "__DATA") == 0 && strcmp(secName, "__data") == 0) {
                        const uint64_t targets[] = {0x101180388ULL, 0x1011808c8ULL};
                        const char *names[] = {"__data_cb_vtable", "__data_mkt_vtbl"};
                        for (size_t k = 0; k < 2; ++k) {
                            const uint64_t sliceSize = 0x200;
                            const uint64_t sliceStart = targets[k] - 0x20;
                            if (sliceStart < sections[s].addr ||
                                sliceStart + sliceSize > sections[s].addr + sections[s].size ||
                                count >= 64 || total + sliceSize > 12ULL * 1024ULL * 1024ULL)
                                continue;
                            const uint8_t *slice = (const uint8_t *)(uintptr_t)
                                ((intptr_t)sliceStart + slide);
                            if (!nvReadableRange(slice, (size_t)sliceSize)) continue;
                            NVProbeRecord *record = &records[count++];
                            memcpy(record->header.segment, "__DATA", 6);
                            memcpy(record->header.section, names[k], strlen(names[k]));
                            record->header.vmaddr = sliceStart;
                            record->header.size = sliceSize;
                            record->mapped = slice;
                            total += sliceSize;
                        }
                    }

                    if (!nvWantedSection(segName, secName) || !size ||
                        size > 4ULL * 1024ULL * 1024ULL || count >= 64 ||
                        total + size > 12ULL * 1024ULL * 1024ULL)
                        continue;

                    const uint8_t *mapped = (const uint8_t *)(uintptr_t)
                        ((intptr_t)sections[s].addr + slide);
                    if (!nvReadableRange(mapped, (size_t)size)) continue;

                    NVProbeRecord *record = &records[count++];
                    memcpy(record->header.segment, segName, strlen(segName));
                    memcpy(record->header.section, secName, strlen(secName));
                    record->header.vmaddr = sections[s].addr;
                    record->header.size = size;
                    record->mapped = mapped;
                    total += size;
                }
            }
        }
        command = (const struct load_command *)
            ((const uint8_t *)command + command->cmdsize);
    }

    if (!count) {
        nvWriteStatus(documents, @"ERROR: no readable metadata sections found");
        return;
    }

    NSString *output = [documents stringByAppendingPathComponent:
        @"MyNavitelProbe-metadata.bin"];
    int fd = open(output.fileSystemRepresentation,
        O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) {
        nvWriteStatus(documents, [NSString stringWithFormat:
            @"ERROR: cannot create metadata file (errno=%d)", errno]);
        return;
    }

    NVProbeHeader header = {{'N','V','M','Y','N','A','V','1'}, 3, count, {0}, (int64_t)slide};
    memcpy(header.imageUUID, uuid, sizeof(uuid));
    BOOL ok = nvWriteAll(fd, &header, sizeof(header));
    for (uint32_t i = 0; ok && i < count; ++i) {
        ok = nvWriteAll(fd, &records[i].header, sizeof(records[i].header));
        uint64_t offset = 0;
        while (ok && offset < records[i].header.size) {
            size_t chunk = (size_t)MIN(64ULL * 1024ULL,
                records[i].header.size - offset);
            ok = nvWriteAll(fd, records[i].mapped + (size_t)offset, chunk);
            offset += chunk;
        }
    }
    (void)fsync(fd);
    close(fd);

    if (ok) {
        nvWriteStatus(documents, [NSString stringWithFormat:
            @"OK: sections=%u bytes=%llu UUID=4586807c-1308-3d12-b2f4-4a334996263a",
            count, (unsigned long long)total]);
    } else {
        unlink(output.fileSystemRepresentation);
        nvWriteStatus(documents, @"ERROR: metadata write failed; partial file removed");
    }
}

__attribute__((constructor))
static void MyNavitelProbeInit(void) {
    @autoreleasepool {
        NSBundle *bundle = [NSBundle mainBundle];
        if (![bundle.bundleIdentifier isEqualToString:@"su.navitel.app"]) return;
        NSString *version = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (![version isEqualToString:@"9.10.1715"]) return;

        // Read-only probe: no UI hooks, touch hooks, GPS hooks, swizzling,
        // event injection, network access, or changes to Navitel state.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool { nvDumpMetadata(); }
            });
    }
}
