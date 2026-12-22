#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import <mach/mach.h>
#import <mach/arm/thread_status.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <pthread.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <fcntl.h>
#import <unistd.h>
#import <time.h>
#import <math.h>
#import <limits.h>

// Only this app's process and its Documents directory are accessed.
// Version 0.6 validates the executable from the live method address, not dyld index.
// Scalar tap processing is preferred; guarded point-snapshot fallback is tap-only.
// Real drags are completed synchronously.
// It never changes GPS, maps, account data, licensing, networking, or the app executable.
static int logFD = -1;
static _Atomic unsigned int lineCount;
static _Atomic bool mainPingPending;
static _Atomic bool appActive;
static _Atomic uint64_t lastMainNS;
static _Atomic uint64_t uiEvents;
static _Atomic uint64_t renderFrames;
static _Atomic uintptr_t mainThreadPort;
static dispatch_source_t watchdog;
static _Thread_local unsigned int uiDispatchDepth;
static BOOL hasSendEventHook;
static BOOL hasTouchHook;
static BOOL hasScalarHook;
static NSString *touchStatus = @"WAIT";
static NSString *lastPath = @"--";
static __weak UILabel *statusLabel;
static Ivar receiverIvar, touchesIvar, countIvar;
static IMP updateTouchesIMP;
static BOOL hasGPSHook;
static BOOL shownLoadBadge;
static _Thread_local unsigned int deferredCompletionDepth;
static uintptr_t navImageBase;
static _Atomic unsigned int gpsEmptyReturns;
static const unsigned int maxLines = 2400;

static uint64_t monotonicNS(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) return 0;
    return (uint64_t)t.tv_sec * 1000000000ULL + (uint64_t)t.tv_nsec;
}

static void trace(const char *fmt, ...) {
    if (logFD < 0) return;
    if (atomic_fetch_add_explicit(&lineCount, 1, memory_order_relaxed) >= maxLines) return;
    char line[640];
    int prefix = snprintf(line, sizeof(line), "%.3f ", monotonicNS() / 1e9);
    if (prefix < 0 || prefix >= (int)sizeof(line) - 2) return;
    va_list args;
    va_start(args, fmt);
    int body = vsnprintf(line + prefix, sizeof(line) - (size_t)prefix - 1, fmt, args);
    va_end(args);
    if (body < 0) return;
    size_t n = strnlen(line, sizeof(line) - 2);
    line[n++] = '\n';
    // A single append write per line; no Objective-C calls or locks in the logger.
    (void)write(logFD, line, n);
}

static Method ownMethod(Class cls, SEL sel) {
    if (!cls) return NULL;
    unsigned int n = 0;
    Method *methods = class_copyMethodList(cls, &n);
    Method found = NULL;
    for (unsigned int i = 0; i < n; i++) {
        if (method_getName(methods[i]) == sel) { found = methods[i]; break; }
    }
    free(methods);
    return found;
}

static BOOL returnTypeIs(Method method, char expected) {
    char buf[128] = {0};
    method_getReturnType(method, buf, sizeof(buf));
    return buf[0] == expected;
}

static BOOL objectArg(Method method, unsigned int position) {
    char buf[128] = {0};
    method_getArgumentType(method, position, buf, sizeof(buf));
    return buf[0] == '@';
}

static void hookSendEvent(void) {
    Class cls = [UIApplication class];
    SEL sel = @selector(sendEvent:);
    Method m = ownMethod(cls, sel);
    if (!m || method_getNumberOfArguments(m) != 3 || !returnTypeIs(m, 'v') || !objectArg(m, 2)) {
        trace("skip UIApplication.sendEvent: ABI mismatch");
        return;
    }
    IMP original = method_getImplementation(m);
    IMP hook = imp_implementationWithBlock(^(id self, UIEvent *event) {
        // Do not record text, coordinates, route details, or touch contents.
        BOOL touchEvent = (event.type == UIEventTypeTouches);
        BOOL boundary = NO;
        if (touchEvent) {
            atomic_fetch_add_explicit(&uiEvents, 1, memory_order_relaxed);
            for (UITouch *touch in event.allTouches) {
                if (touch.phase == UITouchPhaseBegan || touch.phase == UITouchPhaseEnded ||
                    touch.phase == UITouchPhaseCancelled) { boundary = YES; break; }
            }
        }
        if (boundary) trace("UIApplication sendEvent begin");
        ++uiDispatchDepth;
        @try {
            ((void (*)(id, SEL, id))original)(self, sel, event);
        } @finally {
            --uiDispatchDepth;
        }
        if (boundary) trace("UIApplication sendEvent returned");
    });
    if (hook) {
        method_setImplementation(m, hook);
        hasSendEventHook = YES;
        trace("hook UIApplication.sendEvent:");
    }
}

static void hookTouch(Class cls, const char *selectorName) {
    if (!cls) return;
    SEL sel = sel_registerName(selectorName);
    Method m = ownMethod(cls, sel);
    if (!m) return;
    if (method_getNumberOfArguments(m) != 4 || !returnTypeIs(m, 'v') ||
        !objectArg(m, 2) || !objectArg(m, 3)) {
        trace("skip %s.%s ABI mismatch", class_getName(cls), selectorName);
        return;
    }
    IMP original = method_getImplementation(m);
    const char *className = class_getName(cls);
    IMP hook = imp_implementationWithBlock(^(id self, id touches, id event) {
        trace("%s %s begin", className, selectorName);
        ((void (*)(id, SEL, id, id))original)(self, sel, touches, event);
        trace("%s %s returned", className, selectorName);
    });
    if (hook) {
        method_setImplementation(m, hook);
        trace("hook %s.%s", className, selectorName);
    }
}

static void hookAppTouchMethods(void) {
    const char *classes[] = {"ApplicationView", "ApplicationWindow", "ApplicationViewController"};
    const char *selectors[] = {
        "touchesBegan:withEvent:", "touchesEnded:withEvent:", "touchesCancelled:withEvent:",
        "proceedTouchesBegan:withEvent:"
    };
    for (size_t i = 0; i < sizeof(classes) / sizeof(classes[0]); ++i) {
        Class cls = objc_getClass(classes[i]);
        trace("class %s %s", classes[i], cls ? "found" : "not present");
        if (cls) {
            for (size_t j = 0; j < sizeof(selectors) / sizeof(selectors[0]); ++j)
                hookTouch(cls, selectors[j]);
        }
    }
}


// Crash trace: UIApplication -> ApplicationView touchesEnded -> app modal
// handler -> nested CFRunLoopRunInMode, which waits for a completion flag.
// Do not bypass or mutate the app's modal state. Deliver its original touch
// completion once, outside the active UIKit sendEvent call.
static void completeAfterUIKit(dispatch_block_t callback, unsigned int attempt) {
    CFRunLoopTimerRef timer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.002, 0, 0, 0,
        ^(CFRunLoopTimerRef unused) {
            (void)unused;
            if (uiDispatchDepth != 0 && attempt < 25) {
                completeAfterUIKit(callback, attempt + 1);
                return;
            }
            if (uiDispatchDepth != 0)
                trace("deferral fallback: UIKit still dispatching");
            callback();
        });
    if (!timer) {
        trace("deferral fallback: timer allocation failed");
        callback();
        return;
    }
    CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
    CFRelease(timer);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

// Same verified one-touch end path as ApplicationView: read the current point,
// clear the stored touch, update count, and call the receiver's actual vtable
// entry at +32. No vtable writes and no deferred UITouch/UIEvent objects.
typedef void (*NVTouchUp)(void *, int32_t, int32_t);
static BOOL verifyNavitelImage(const struct mach_header_64 *h);
static uintptr_t touchImageBase;
static __weak UIView *trackedView;
static __weak UITouch *trackedTouch;
static CGPoint startPoint;
static BOOL dragging;
static uint64_t gestureSerial;

static BOOL methodInApp(Method m) {
    if (!m) return NO;
    Dl_info info = {0};
    IMP imp = method_getImplementation(m);
    return dladdr((const void *)imp, &info) && (uintptr_t)info.dli_fbase == touchImageBase;
}

static void refreshStatus(void) {
    if (statusLabel)
        statusLabel.text = [NSString stringWithFormat:@"NavitelFix 0.6 | Touch:%@ GPS:%@\nLast:%@",
            touchStatus, hasGPSHook ? @"OK" : @"SKIP", lastPath];
}
static void reportPath(NSString *path) {
    if (!pthread_main_np()) return;
    lastPath=path;
    refreshStatus();
}

static void *ivarAddress(UIView *view, Ivar ivar, size_t n) {
    if (!view || !ivar) return NULL;
    ptrdiff_t offset = ivar_getOffset(ivar);
    size_t size = class_getInstanceSize(object_getClass(view));
    if (offset < 0 || (size_t)offset > size || size-(size_t)offset < n) return NULL;
    return (unsigned char *)(__bridge void *)view + offset;
}

static void *receiverForView(UIView *view) {
    void *receiver = NULL;
    void *address = ivarAddress(view, receiverIvar, sizeof(receiver));
    if (address) memcpy(&receiver, address, sizeof(receiver));
    return receiver;
}

static BOOL readableRange(const void *ptr, size_t bytes) {
    if (!ptr) return NO;
    vm_address_t address = (vm_address_t)ptr;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info = {0};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &address, &size,
        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    uintptr_t p = (uintptr_t)ptr;
    return kr == KERN_SUCCESS && (info.protection & VM_PROT_READ) &&
        p >= (uintptr_t)address && p-(uintptr_t)address <= size &&
        bytes <= size-(p-(uintptr_t)address);
}

// Check the exact instructions of the original end path that we reproduce.
// This intentionally does not depend on the GPS import table's layout.
static BOOL verifiedEndInstructions(IMP imp) {
    static const uint32_t prologue[] = {0x6dbb23e9,0xa9015ff8,0xa90257f6,0xa9034ff4,0xa9047bfd};
    static const uint32_t dispatch[] = {0xf8776a60,0xf9400008,0x1e780101,0xf9401103,0x1e780122,0x14000031};
    const void *body=(const void *)imp;
    const void *call=(const void *)((uintptr_t)imp + 0xe4);
    return readableRange(body,sizeof(prologue)) && readableRange(call,sizeof(dispatch)) &&
        memcmp(body,prologue,sizeof(prologue))==0 && memcmp(call,dispatch,sizeof(dispatch))==0;
}

static NVTouchUp verifiedReceiverUp(void *receiver) {
    uintptr_t table = 0, target = 0;
    if (!readableRange(receiver,sizeof(table))) {trace("touch: receiver unreadable");return NULL;}
    memcpy(&table,receiver,sizeof(table));
    if (table < touchImageBase+0x1064000ULL || table >= touchImageBase+0x1240000ULL ||
        !readableRange((const void *)table,5*sizeof(uintptr_t))) {
        trace("touch: receiver table unavailable");return NULL;
    }
    // Exact entry used by the verified ARM64 original. Check that the target
    // is executable code in this same app, not an unrelated injected method.
    memcpy(&target,(const void *)(table+32),sizeof(target));
    Dl_info info={0};
    if (target < touchImageBase+0x4000ULL || target >= touchImageBase+0x1064000ULL ||
        (target&3) || !dladdr((const void *)target,&info) ||
        (uintptr_t)info.dli_fbase!=touchImageBase) {
        trace("touch: unexpected receiver entry");return NULL;
    }
    trace("touch: actual completion offset=0x%llx",(unsigned long long)(target-touchImageBase));
    return (NVTouchUp)target;
}

static BOOL validPoint(CGPoint p) {
    return isfinite(p.x) && isfinite(p.y) && fabs(p.x) < INT32_MAX && fabs(p.y) < INT32_MAX;
}

static double pointDistance(CGPoint a, CGPoint b) {
    return hypot(a.x-b.x, a.y-b.y);
}

static UITouch *singleTouch(NSSet *touches, UIEvent *event) {
    if (![NSThread isMainThread] || uiDispatchDepth == 0 ||
        ![touches isKindOfClass:[NSSet class]] || touches.count != 1 ||
        ![event isKindOfClass:[UIEvent class]] || event.type != UIEventTypeTouches) return nil;
    id candidate = touches.anyObject;
    return [candidate isKindOfClass:[UITouch class]] ? candidate : nil;
}

static int activeCount(UIView *view) {
    int n = -1;
    void *address = ivarAddress(view, countIvar, sizeof(n));
    if (address) memcpy(&n, address, sizeof(n));
    return n;
}

static BOOL matchingSingleTouch(UIView *view, UITouch *touch) {
    if (activeCount(view) != 1 || !touch) return NO;
    void *slots = ivarAddress(view, touchesIvar, 2*sizeof(void *));
    if (!slots) return NO;
    const void *stored[2] = {NULL, NULL};
    memcpy(stored, slots, sizeof(stored));
    return stored[0] == (__bridge const void *)touch && stored[1] == NULL;
}

static void clearTracking(void) {
    trackedView = nil;
    trackedTouch = nil;
    dragging = NO;
}

// If the native scalar layout cannot be proven, keep the original app code,
// but snapshot the point before UIKit returns. The override is consumed by
// exactly one matching locationInView: read; it cannot remain active through
// the nested modal event loop. No global change to other touches.
static BOOL hasSnapshotHook;
static __unsafe_unretained UITouch *snapshotTouch;
static __unsafe_unretained UIView *snapshotView;
static CGPoint snapshotPoint;
static BOOL snapshotActive;

static void installPointSnapshot(void) {
    SEL sel=@selector(locationInView:);
    Method m=class_getInstanceMethod([UITouch class],sel);
    if (!m || method_getNumberOfArguments(m)!=3 || !objectArg(m,2)) return;
    char result[128]={0};
    method_getReturnType(m,result,sizeof(result));
    if (strncmp(result,"{CGPoint=",9)!=0) return;
    IMP original=method_getImplementation(m);
    IMP hook=imp_implementationWithBlock(^CGPoint(UITouch *self,UIView *view) {
        if (pthread_main_np() && snapshotActive && snapshotTouch==self && snapshotView==view) {
            snapshotActive=NO;
            trace("touch: snapshot point consumed");
            reportPath(@"POINT-OK");
            return snapshotPoint;
        }
        return ((CGPoint(*)(id,SEL,id))original)(self,sel,view);
    });
    if (hook) {method_setImplementation(m,hook);hasSnapshotHook=YES;}
}

static BOOL touchMethodABI(Method m) {
    return m && method_getNumberOfArguments(m)==4 && returnTypeIs(m,'v') &&
        objectArg(m,2) && objectArg(m,3);
}

static void hookTouchCompletion(void) {
    Class cls=objc_getClass("ApplicationView");
    SEL beginSel=sel_registerName("proceedTouchesBegan:withEvent:");
    SEL moveSel=sel_registerName("proceedTouchesMoved:withEvent:");
    SEL endSel=sel_registerName("proceedTouchesEnd:withEvent:");
    SEL updateSel=sel_registerName("updateActiveTouches");
    Method begin=ownMethod(cls,beginSel), move=ownMethod(cls,moveSel),
        end=ownMethod(cls,endSel), update=ownMethod(cls,updateSel);
    if (!hasSendEventHook || !touchMethodABI(end)) {
        touchStatus=@"SKIP-E";trace("touch: end ABI unavailable");return;
    }
    // v0.4's end hook used dladdr on this actual implementation. The image
    // index/GPS section test in 0.5 incorrectly prevented touch hook setup.
    IMP endIMP=method_getImplementation(end);
    Dl_info info={0};
    if (!dladdr((const void *)endIMP,&info) || !info.dli_fbase ||
        (uintptr_t)endIMP-(uintptr_t)info.dli_fbase != 0xa8fe1cULL) {
        touchStatus=@"SKIP-O";trace("touch: end offset changed");return;
    }
    touchImageBase=(uintptr_t)info.dli_fbase;
    if (!touchMethodABI(begin) || !touchMethodABI(move) ||
        !methodInApp(begin) || !methodInApp(move)) {
        touchStatus=@"SKIP-B";trace("touch: begin/move ABI or image mismatch");return;
    }
    receiverIvar=class_getInstanceVariable(cls,"m_pEventReciever");
    touchesIvar=class_getInstanceVariable(cls,"m_pTouches");
    countIvar=class_getInstanceVariable(cls,"m_nActiveTouches");
    const char *rt=receiverIvar?ivar_getTypeEncoding(receiverIvar):NULL;
    const char *tt=touchesIvar?ivar_getTypeEncoding(touchesIvar):NULL;
    const char *ct=countIvar?ivar_getTypeEncoding(countIvar):NULL;
    BOOL ivarsOK=rt && rt[0]=='^' && tt && !strncmp(tt,"[2@",3) &&
        tt[strlen(tt)-1]==']' && ct && !strcmp(ct,"i") &&
        ivar_getOffset(touchesIvar)==ivar_getOffset(receiverIvar)+16 &&
        ivar_getOffset(countIvar)==ivar_getOffset(touchesIvar)+16;
    BOOL updateOK=methodInApp(update) && method_getNumberOfArguments(update)==2 && returnTypeIs(update,'v');
    BOOL signatureOK=verifiedEndInstructions(endIMP);
    hasScalarHook=ivarsOK && updateOK && signatureOK;
    if (hasScalarHook) updateTouchesIMP=method_getImplementation(update);
    trace("touch: real method base; ivars=%d update=%d instructions=%d",ivarsOK,updateOK,signatureOK);
    installPointSnapshot();
    touchStatus=hasScalarHook ? @"LIVE" : (hasSnapshotHook ? @"POINT" : @"TAP");
    IMP oldBegin = method_getImplementation(begin), oldMove = method_getImplementation(move),
        oldEnd = method_getImplementation(end);

    IMP newBegin = imp_implementationWithBlock(^(UIView *self, NSSet *touches, UIEvent *event) {
        UITouch *t = singleTouch(touches,event);
        ++gestureSerial;
        clearTracking();
        if (t && t.phase == UITouchPhaseBegan && (!hasScalarHook || activeCount(self)==0)) {
            CGPoint p = [t locationInView:t.view];
            if (validPoint(p)) { trackedView=self; trackedTouch=t; startPoint=p; }
        }
        ((void(*)(id,SEL,id,id))oldBegin)(self,beginSel,touches,event);
    });
    IMP newMove = imp_implementationWithBlock(^(UIView *self, NSSet *touches, UIEvent *event) {
        UITouch *t = singleTouch(touches,event);
        if (t && self==trackedView && t==trackedTouch && (!hasScalarHook || matchingSingleTouch(self,t))) {
            CGPoint p = [t locationInView:t.view];
            if (validPoint(p)) {
                // Below this small radius, keep normal finger jitter from
                // becoming a scroll. Once classified as a drag, never filter it.
                if (!dragging && pointDistance(startPoint,p)<=5.0) return;
                dragging = YES;
            }
        } else if (self==trackedView) {
            clearTracking();
        }
        ((void(*)(id,SEL,id,id))oldMove)(self,moveSel,touches,event);
    });
    IMP newEnd=imp_implementationWithBlock(^(UIView *self,NSSet *touches,UIEvent *event) {
        void (*invoke)(id,SEL,id,id)=(void(*)(id,SEL,id,id))oldEnd;
        UITouch *t=singleTouch(touches,event);
        BOOL tracked=t && self==trackedView && t==trackedTouch;
        UIView *coordinateView=t.view;
        CGPoint point=t?[t locationInView:coordinateView]:CGPointZero;
        BOOL tap=tracked && !dragging && validPoint(point) && pointDistance(startPoint,point)<=5.0;
        if (tap) point=startPoint;
        if (self==trackedView) clearTracking();

        if (!t || t.phase!=UITouchPhaseEnded || !validPoint(point)) {
            reportPath(@"PASS");invoke(self,endSel,touches,event);return;
        }
        // Never defer a known drag or unclassified/multitouch completion.
        if (!tap) {
            reportPath(tracked?@"DRAG":@"PASS");
            trace("touch: non-tap end synchronous tracked=%d",tracked);
            invoke(self,endSel,touches,event);return;
        }

        uint64_t serial=gestureSerial;
        if (hasScalarHook && matchingSingleTouch(self,t)) {
            void *receiver=receiverForView(self);
            NVTouchUp callback=verifiedReceiverUp(receiver);
            void *slots=ivarAddress(self,touchesIvar,2*sizeof(void *));
            if (callback && slots) {
                const void *empty=NULL;
                memcpy(slots,&empty,sizeof(empty));
                ((void(*)(id,SEL))updateTouchesIMP)(self,updateSel);
                int32_t x=(int32_t)point.x, y=(int32_t)point.y;
                reportPath(@"XY");
                trace("touch: native tap captured");
                completeAfterUIKit(^{
                    if (serial!=gestureSerial || receiverForView(self)!=receiver ||
                        verifiedReceiverUp(receiver)!=callback) {
                        reportPath(@"STALE");trace("touch: obsolete tap skipped");return;
                    }
                    ++deferredCompletionDepth;
                    @try {callback(receiver,x,y);}
                    @finally {--deferredCompletionDepth;}
                    trace("touch: native tap returned");
                },0);
                return;
            }
        }

        // A tap-only fallback to the proven 0.3 menu workaround. Use the
        // captured original point for the one deferred coordinate read.
        // If another gesture started, do not apply a stale release.
        NSSet *held=[touches copy];
        UIEvent *heldEvent=event;
        reportPath(hasSnapshotHook?@"POINT":@"TAP");
        trace("touch: tap-only compatibility fallback");
        completeAfterUIKit(^{
            if (serial!=gestureSerial) {reportPath(@"STALE");trace("touch: stale fallback skipped");return;}
            snapshotTouch=t;
            snapshotView=coordinateView;
            snapshotPoint=point;
            snapshotActive=hasSnapshotHook;
            ++deferredCompletionDepth;
            @try {invoke(self,endSel,held,heldEvent);}
            @finally {
                if (snapshotActive) reportPath(@"POINT-MISS");
                snapshotActive=NO;snapshotTouch=nil;snapshotView=nil;
                --deferredCompletionDepth;
            }
            trace("touch: tap fallback returned");
        },0);
    });
    if (!newBegin || !newMove || !newEnd) {touchStatus=@"SKIP-H";trace("touch: hook allocation");return;}
    method_setImplementation(begin,newBegin);
    method_setImplementation(move,newMove);
    method_setImplementation(end,newEnd);
    hasTouchHook = YES;
    trace("compat: tap-only path installed scalar=%d snapshot=%d",hasScalarHook,hasSnapshotHook);
    NSLog(@"[NavitelFix] 0.6.0 tap-only path installed");
}

// The CPU report identifies the GPS worker's CFRunLoopRunInMode call at
// main-image offset 0xa9556c (return address 0xa95570). Its requested timeout
// is 0.1 s, but a run loop without registered sources returns immediately.
// Preserve the original return value and actual location services; only add
// a 100 ms idle wait when that exact background call returns Finished fast.
// Rebind one verified, writable lazy-symbol pointer in the Navitel image;
// no text patching, system-wide interposition, or write-protection changes.
typedef SInt32 (*NVRunLoop)(CFRunLoopMode, CFTimeInterval, Boolean);
static NVRunLoop originalRunLoop;
static SInt32 navRunLoop(CFRunLoopMode mode, CFTimeInterval seconds, Boolean afterSource) {
    uintptr_t caller = (uintptr_t)__builtin_return_address(0);
    uintptr_t rel = caller >= navImageBase ? caller - navImageBase : UINTPTR_MAX;
    BOOL worker = rel == 0xa95570 && !pthread_main_np();
    BOOL relevantModal = rel == 0xa8e054 && pthread_main_np() &&
                         (uiDispatchDepth != 0 || deferredCompletionDepth != 0);
    if (relevantModal)
        trace("modal wait enter depth=%u deferred=%u seconds=%.3f",
              uiDispatchDepth, deferredCompletionDepth, seconds);
    uint64_t start = worker ? monotonicNS() : 0;
    SInt32 result = originalRunLoop(mode, seconds, afterSource);
    if (relevantModal)
        trace("modal wait returned result=%d", (int)result);
    if (worker && result == kCFRunLoopRunFinished && monotonicNS() - start < 10000000ULL) {
        unsigned int count = atomic_fetch_add_explicit(&gpsEmptyReturns, 1, memory_order_relaxed) + 1;
        if (count == 1 || count % 100 == 0)
            trace("GPS empty-run-loop backoff count=%u", count);
        const struct timespec delay = { .tv_sec = 0, .tv_nsec = 100000000L };
        (void)nanosleep(&delay, NULL);
    }
    return result;
}

static BOOL verifyNavitelImage(const struct mach_header_64 *h) {
    static const unsigned char expectedUUID[16] = {
        0x45,0x86,0x80,0x7c,0x13,0x08,0x3d,0x12,
        0xb2,0xf4,0x4a,0x33,0x49,0x96,0x26,0x3a
    };
    if (!h || h->magic != MH_MAGIC_64 || h->cputype != CPU_TYPE_ARM64 ||
        h->filetype != MH_EXECUTE || h->sizeofcmds > 1000000 || h->ncmds > 3000)
        return NO;
    const unsigned char *ptr = (const unsigned char *)(h+1);
    const unsigned char *end = ptr + h->sizeofcmds;
    BOOL uuidOK = NO, segmentOK = NO;
    for (uint32_t i=0; i<h->ncmds; ++i) {
        if (ptr + sizeof(struct load_command) > end) return NO;
        const struct load_command *lc = (const struct load_command *)ptr;
        if (lc->cmdsize < sizeof(*lc) || lc->cmdsize > (size_t)(end-ptr)) return NO;
        if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            const struct uuid_command *u = (const struct uuid_command *)lc;
            uuidOK = memcmp(u->uuid, expectedUUID, sizeof(expectedUUID)) == 0;
        } else if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (seg->nsects <= (lc->cmdsize-sizeof(*seg))/sizeof(struct section_64)) {
                const struct section_64 *sec = (const struct section_64 *)(seg+1);
                for (uint32_t j=0; j<seg->nsects; ++j) {
                    if (!strncmp(sec[j].sectname,"__la_symbol_ptr",16) &&
                        sec[j].addr == 0x101064b30ULL && sec[j].size >= 0x318ULL &&
                        (sec[j].flags & SECTION_TYPE) == S_LAZY_SYMBOL_POINTERS &&
                        (seg->initprot & VM_PROT_WRITE))
                        segmentOK = YES;
                }
            }
        }
        ptr += lc->cmdsize;
    }
    return uuidOK && segmentOK;
}

static BOOL writablePointer(const void *ptr) {
    vm_address_t address = (vm_address_t)ptr;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info = {0};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &address, &size,
                        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    uintptr_t target = (uintptr_t)ptr;
    return kr == KERN_SUCCESS && target >= (uintptr_t)address &&
           (target-(uintptr_t)address) <= size &&
           size-(target-(uintptr_t)address) >= sizeof(uintptr_t) &&
           (info.protection & VM_PROT_WRITE) != 0;
}

static void hookGPSRunLoop(void) {
    const struct mach_header_64 *h = touchImageBase ? (const struct mach_header_64 *)touchImageBase : (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!verifyNavitelImage(h)) { trace("skip GPS hook: image verification"); return; }
    navImageBase = (uintptr_t)h;
    uintptr_t *slot = (uintptr_t *)(navImageBase + 0x1064e40ULL);
    if (!writablePointer(slot)) { trace("skip GPS hook: import slot not writable"); return; }
    void *real = dlsym(RTLD_DEFAULT, "CFRunLoopRunInMode");
    Dl_info info = {0};
    if (!real || !dladdr(real, &info) || !info.dli_fname ||
        !strstr(info.dli_fname, "CoreFoundation")) {
        trace("skip GPS hook: no CoreFoundation implementation");
        return;
    }

    uintptr_t current = __atomic_load_n(slot, __ATOMIC_ACQUIRE);
    if (current != (uintptr_t)real && current != navImageBase + 0xcc49fcULL) {
        trace("skip GPS hook: import already redirected");
        return;
    }
    originalRunLoop = (NVRunLoop)real;
    // Avoid overwriting a concurrent change to the import entry.
    if (!__atomic_compare_exchange_n(slot, &current, (uintptr_t)&navRunLoop, false,
                                     __ATOMIC_RELEASE, __ATOMIC_RELAXED)) {
        trace("skip GPS hook: import changed during setup");
        return;
    }
    hasGPSHook = YES;
    trace("GPS run-loop hook installed for exact worker callsite");
}

static void showLoadBadge(unsigned int retry) {
    if (shownLoadBadge) return;
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    if (!window || !window.bounds.size.width) {
        if (retry < 8) {
            CFRunLoopTimerRef timer = CFRunLoopTimerCreateWithHandler(
                kCFAllocatorDefault, CFAbsoluteTimeGetCurrent()+0.5, 0, 0, 0,
                ^(CFRunLoopTimerRef t){ (void)t; showLoadBadge(retry+1); });
            if (timer) {
                CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
                CFRelease(timer);
            }
        }
        return;
    }
    shownLoadBadge = YES;
    CGFloat width = MIN(window.bounds.size.width - 20.0, 300.0);
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(
        (window.bounds.size.width-width)/2.0,
        MAX(window.safeAreaInsets.top+4.0, 30.0), width, 40.0)];
    statusLabel=label;
    label.numberOfLines=2;
    refreshStatus();
    label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.84];
    label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont boldSystemFontOfSize:12];
    label.adjustsFontSizeToFitWidth = YES;
    label.minimumScaleFactor = 0.7;
    label.userInteractionEnabled = NO;
    label.accessibilityElementsHidden = YES;
    label.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin|UIViewAutoresizingFlexibleRightMargin;
    [window addSubview:label];
    [window bringSubviewToFront:label];
    trace("visible load marker touch=%d scalar=%d gps=%d", hasTouchHook, hasScalarHook, hasGPSHook);
    CFRunLoopTimerRef removeTimer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent()+5.0, 0, 0, 0,
        ^(CFRunLoopTimerRef t){ (void)t; [label removeFromSuperview]; });
    if (removeTimer) {
        CFRunLoopAddTimer(CFRunLoopGetMain(), removeTimer, kCFRunLoopCommonModes);
        CFRelease(removeTimer);
    } else [label removeFromSuperview];
}

static void hookRender(void) {
    Class cls = objc_getClass("EAGLContext");
    SEL sel = sel_registerName("presentRenderbuffer:");
    Method m = ownMethod(cls, sel);
    char arg[128] = {0};
    if (m && method_getNumberOfArguments(m) == 3)
        method_getArgumentType(m, 2, arg, sizeof(arg));
    if (!m || method_getNumberOfArguments(m) != 3 ||
        !(returnTypeIs(m, 'B') || returnTypeIs(m, 'c')) || arg[0] != 'I') {
        trace("skip EAGLContext.presentRenderbuffer: absent or ABI mismatch");
        return;
    }
    IMP original = method_getImplementation(m);
    IMP hook = imp_implementationWithBlock(^BOOL(id self, unsigned int target) {
        BOOL result = ((BOOL (*)(id, SEL, unsigned int))original)(self, sel, target);
        if (result) atomic_fetch_add_explicit(&renderFrames, 1, memory_order_relaxed);
        return result;
    });
    if (hook) {
        method_setImplementation(m, hook);
        trace("hook EAGLContext.presentRenderbuffer:");
    }
}

static void sampleMainThread(void) {
#if defined(__arm64__) || defined(__aarch64__)
    thread_t thread = (thread_t)atomic_load_explicit(&mainThreadPort, memory_order_relaxed);
    if (thread == MACH_PORT_NULL) return;
    arm_thread_state64_t state;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    kern_return_t kr = thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &count);
    if (kr != KERN_SUCCESS) {
        trace("main thread sample unavailable (%d)", kr);
        return;
    }
    uintptr_t pc = (uintptr_t)arm_thread_state64_get_pc(state);
    Dl_info info = {0};
    if (pc && dladdr((const void *)pc, &info) && info.dli_fname && info.dli_fbase) {
        const char *base = strrchr(info.dli_fname, '/');
        trace("main thread sample image=%s offset=0x%llx symbol=%s",
              base ? base + 1 : info.dli_fname,
              (unsigned long long)(pc - (uintptr_t)info.dli_fbase),
              info.dli_sname ? info.dli_sname : "(stripped)");
    } else {
        trace("main thread sample pc=0x%llx", (unsigned long long)pc);
    }
#endif
}

static void startWatchdog(void) {
    dispatch_queue_t queue = dispatch_queue_create("com.mfxsmax.navitelfix.watchdog", DISPATCH_QUEUE_SERIAL);
    watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(watchdog, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              NSEC_PER_SEC, NSEC_PER_SEC / 10);
    __block uint64_t previousFrames = 0;
    __block uint64_t previousEvents = 0;
    __block unsigned int stuckTicks = 0;
    dispatch_source_set_event_handler(watchdog, ^{
        if (atomic_load_explicit(&lineCount, memory_order_relaxed) >= maxLines) {
            dispatch_source_cancel(watchdog);
            return;
        }
        if (!atomic_load_explicit(&appActive, memory_order_relaxed)) { stuckTicks = 0; return; }
        uint64_t now = monotonicNS();
        uint64_t last = atomic_load_explicit(&lastMainNS, memory_order_relaxed);
        uint64_t age = now >= last ? now - last : 0;
        uint64_t frames = atomic_load_explicit(&renderFrames, memory_order_relaxed);
        uint64_t events = atomic_load_explicit(&uiEvents, memory_order_relaxed);
        trace("tick main_age_ms=%llu events_delta=%llu frames_delta=%llu",
              (unsigned long long)(age / 1000000ULL),
              (unsigned long long)(events - previousEvents),
              (unsigned long long)(frames - previousFrames));
        previousFrames = frames; previousEvents = events;
        if (last && age >= 3000000000ULL) {
            if (++stuckTicks <= 3 || stuckTicks % 5 == 0) sampleMainThread();
        } else stuckTicks = 0;
        // At most one pending ping if the main queue is actually blocked.
        if (!atomic_exchange_explicit(&mainPingPending, true, memory_order_relaxed)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                atomic_store_explicit(&lastMainNS, monotonicNS(), memory_order_relaxed);
                atomic_store_explicit(&mainPingPending, false, memory_order_relaxed);
            });
        }
    });
    dispatch_resume(watchdog);
}

static void openLocalLog(void) {
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!documents.length) return;
    NSString *current = [documents stringByAppendingPathComponent:@"NavitelFix-diagnostic.log"];
    NSString *previous = [documents stringByAppendingPathComponent:@"NavitelFix-diagnostic.previous.log"];
    // Overwrite only this tweak's own previous recording; never other documents.
    if ([[NSFileManager defaultManager] fileExistsAtPath:current]) {
        (void)rename(current.fileSystemRepresentation, previous.fileSystemRepresentation);
    }
    logFD = open(current.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0600);
}

__attribute__((constructor)) static void NavitelFixInit(void) {
    @autoreleasepool {
        if (![[NSBundle mainBundle].bundleIdentifier isEqualToString:@"su.navitel.app"]) return;
        NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (![version isEqualToString:@"9.10.1715"]) return;
        openLocalLog();
        trace("NavitelFix 0.6.0 loaded; tap-only compatibility with point snapshot");
        dispatch_async(dispatch_get_main_queue(), ^{
            atomic_store_explicit(&mainThreadPort, (uintptr_t)mach_thread_self(), memory_order_relaxed);
            atomic_store_explicit(&lastMainNS, monotonicNS(), memory_order_relaxed);
            atomic_store_explicit(&appActive, [UIApplication sharedApplication].applicationState == UIApplicationStateActive,
                                  memory_order_relaxed);
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil
                         usingBlock:^(NSNotification *note) {
                (void)note;
                atomic_store_explicit(&lastMainNS, monotonicNS(), memory_order_relaxed);
                atomic_store_explicit(&appActive, true, memory_order_relaxed);
                trace("application active");
                showLoadBadge(0);
            }];
            [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
                         usingBlock:^(NSNotification *note) {
                (void)note;
                atomic_store_explicit(&appActive, false, memory_order_relaxed);
                trace("application inactive");
            }];
            hookSendEvent();
            hookTouchCompletion();
            hookAppTouchMethods();
            hookGPSRunLoop();
            hookRender();
            trace("diagnostic ready");
            startWatchdog();
            showLoadBadge(0);
        });
    }
}
