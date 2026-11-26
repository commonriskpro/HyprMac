#include "../shared/protocol.h"
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <sys/event.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <fcntl.h>
#include <pthread.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <stdarg.h>
#include <errno.h>
#include <os/lock.h>
#include <signal.h>
#include <setjmp.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <servers/bootstrap.h>
#include <bootstrap.h>
#include <dispatch/dispatch.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>

static void diag_log(const char *fmt, ...) {
#ifndef NDEBUG
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int len = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (len > 0) {
        int fd = open("/tmp/hyprserver-diag.log", O_WRONLY | O_CREAT | O_APPEND, 0666);
        if (fd >= 0) {
            write(fd, buf, len);
            write(fd, "\n", 1);
            close(fd);
        }
    }
#else
    (void)fmt;
#endif
}

#define CLIENT_WRITE_BUF_SIZE 4096
#define HYPR_MANAGED_WINDOWS_CAPACITY 4096
#define HYPR_MAX_DISPLAYS 8
#define HYPR_TIMER_SPACE_DEBOUNCE 1001
#define HYPR_TIMER_DISPLAY_DEBOUNCE 1002

#ifndef kCGDisplayBeginConfigurationFlag
#define kCGDisplayBeginConfigurationFlag (1 << 0)
#endif
#ifndef kCGDisplayMovedFlag
#define kCGDisplayMovedFlag (1 << 1)
#endif
#ifndef kCGDisplaySetMainFlag
#define kCGDisplaySetMainFlag (1 << 2)
#endif
#ifndef kCGDisplaySetModeFlag
#define kCGDisplaySetModeFlag (1 << 3)
#endif
#ifndef kCGDisplayAddFlag
#define kCGDisplayAddFlag (1 << 4)
#endif
#ifndef kCGDisplayRemoveFlag
#define kCGDisplayRemoveFlag (1 << 5)
#endif
#ifndef kCGDisplayEnabledFlag
#define kCGDisplayEnabledFlag (1 << 8)
#endif
#ifndef kCGDisplayDisabledFlag
#define kCGDisplayDisabledFlag (1 << 9)
#endif

/* ---- Logging & Rotation (Task 1.8) --------------------------------------- */

static __attribute__((unused)) os_unfair_lock g_log_lock = OS_UNFAIR_LOCK_INIT;

static void hypr_log(const char *fmt, ...) {
#ifndef NDEBUG
    char buf[1024];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);

    os_unfair_lock_lock(&g_log_lock);
    FILE *f = fopen(HYPR_LOG_PATH, "a");
    if (f) {
        int fd = fileno(f);
        struct stat st;
        if (fstat(fd, &st) == 0 && st.st_size > HYPR_LOG_MAX_SIZE) {
            fclose(f);
            rename(HYPR_LOG_PATH, HYPR_LOG_PATH_ROTATED);
            f = fopen(HYPR_LOG_PATH, "a");
        }
        if (f) {
            fprintf(f, "%s\n", buf);
            fflush(f);
            fclose(f);
        }
    }
    os_unfair_lock_unlock(&g_log_lock);
#else
    (void)fmt;
#endif
}

/* ---- Private Types & Symbol Function Signatures (Task 3.1) --------------- */

typedef int32_t CGSConnectionID;
typedef int32_t CGError;
typedef CGError CGSError;

#ifndef kCGMenuBarWindowLevel
#define kCGMenuBarWindowLevel 24
#endif

typedef CGSConnectionID (*fn_SLSMainConnectionID)(void);
typedef CGError (*fn_SLSGetWindowCount)(CGSConnectionID cid, CGSConnectionID targetCID, int32_t *count);
typedef CGError (*fn_SLSGetWindowList)(CGSConnectionID cid, CGSConnectionID targetCID, int32_t capacity, uint32_t *list, int32_t *actualCount);
typedef CGError (*fn_SLSSetWindowProperty)(CGSConnectionID cid, uint32_t wid, CFStringRef key, CFTypeRef value);
typedef CGError (*fn_SLSSetWindowTags)(CGSConnectionID cid, uint32_t wid, const uint32_t *tags, int tagSize);
typedef CGError (*fn_SLSClearWindowTags)(CGSConnectionID cid, uint32_t wid, const uint32_t *tags, int tagSize);
typedef CGError (*fn_SLSGetWindowTags)(CGSConnectionID cid, uint32_t wid, uint32_t *tags, int tagSize);
typedef CGError (*fn_SLSMoveWindow)(CGSConnectionID cid, uint32_t wid, const CGPoint *point);
typedef CGError (*fn_SLSFlushSurface)(CGSConnectionID cid, uint32_t wid, uint32_t flags);
typedef CGError (*fn_SLSGetWindowBounds)(CGSConnectionID cid, uint32_t wid, CGRect *outRect);
typedef CGError (*fn_SLSSetWindowCornerMask)(CGSConnectionID cid, CFTypeRef mask, uint32_t wid, float d0, float d1, float d2, float d3);
typedef CGError (*fn_SLSWindowSetCornerRadius)(CGSConnectionID cid, uint32_t wid, float radius);
typedef CGError (*fn_SLSSetWindowShadowParameters)(CGSConnectionID cid, uint32_t wid, float standard_deviation, float density, int offset_x, int offset_y);
typedef CGError (*fn_SLSNewWindow)(CGSConnectionID cid, int type, float x, float y, void *shape, uint32_t *outWid);
// Transaction API (macOS 27+)
typedef void *SLSTransactionRef;
typedef SLSTransactionRef (*fn_SLSTransactionCreate)(CGSConnectionID cid);
typedef CGError (*fn_SLSTransactionCommit)(SLSTransactionRef tx, uint32_t flags);
typedef CGError (*fn_SLSSetWindowTransform)(CGSConnectionID cid, uint32_t wid, CGAffineTransform transform);
typedef void (*fn_SLSTransactionSetWindowTransform)(SLSTransactionRef tx, uint32_t wid, int32_t f0, int32_t f1, const CGAffineTransform *transform);
typedef void (*fn_SLSTransactionSetWindowCornerRadius)(void *transaction, uint32_t wid, double radius);
typedef void (*fn_SLSTransactionClearWindowCornerRadius)(void *transaction, uint32_t wid);
typedef void (*fn_SLSTransactionInvalidateWindowShadow)(void *transaction, uint32_t wid);
typedef void (*fn_SLSTransactionSetWindowShadowProperties)(void *transaction, uint32_t wid, CFDictionaryRef dict);
typedef CGError (*fn_SLSInvalidateWindowShadow)(CGSConnectionID cid, uint32_t wid);
typedef CGSError (*fn_SLSTransactionSetMenuBarOverrideMaximumReveal)(void *transaction, double reveal);
typedef CGSError (*fn_SLSSetMenuBarSystemOverrideAlpha)(CGSConnectionID cid, uint32_t flags, float alpha);
typedef CGSError (*fn_SLSResetMenuBarSystemOverrideAlphas)(CGSConnectionID cid);
typedef CGSError (*fn_SLSInterruptMenuBarReveal)(CGSConnectionID cid, uint32_t flags);
typedef CGSError (*fn_SLSSetWindowAlpha)(CGSConnectionID cid, uint32_t wid, float alpha);
typedef void *CGSRegion;
typedef CGSConnectionID (*fn_CGSDefaultConnection)(void);
typedef CGError (*fn_CGSNewRegionWithRect)(const CGRect *rect, CGSRegion *outRegion);
typedef CGError (*fn_CGSReleaseRegion)(CGSRegion region);
typedef CGError (*fn_CGSOrderWindow)(CGSConnectionID cid, uint32_t wid, int mode, uint32_t relativeToWid);
typedef CGError (*fn_CGSGetWindowLevel)(CGSConnectionID cid, uint32_t wid, int32_t *level);
typedef CGError (*fn_CGSSetWindowLevel)(CGSConnectionID cid, uint32_t wid, int32_t level);
typedef CGError (*fn_CGSReleaseWindow)(CGSConnectionID cid, uint32_t wid);
typedef CGContextRef (*fn_CGWindowContextCreate)(CGSConnectionID cid, uint32_t wid, CFDictionaryRef options);
typedef void (*fn_CGContextSetRGBFillColor)(CGContextRef c, CGFloat red, CGFloat green, CGFloat blue, CGFloat alpha);
typedef void (*fn_CGContextFillRect)(CGContextRef c, CGRect rect);
typedef void (*fn_CGContextFlush)(CGContextRef c);
typedef void (*fn_CGContextRelease)(CGContextRef c);
typedef void *fn_generic;

typedef uint32_t CGDisplayChangeSummaryFlags;
typedef void (*CGDisplayReconfigurationCallBack)(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo);
typedef CGError (*fn_CGDisplayRegisterReconfigurationCallback)(CGDisplayReconfigurationCallBack proc, void *userInfo);
typedef CGError (*fn_CGDisplayRemoveReconfigurationCallback)(CGDisplayReconfigurationCallBack proc, void *userInfo);
typedef CGError (*fn_CGGetActiveDisplayList)(uint32_t maxDisplays, CGDirectDisplayID *activeDisplays, uint32_t *displayCount);
typedef CGRect (*fn_CGDisplayBounds)(CGDirectDisplayID display);
typedef CGDisplayModeRef (*fn_CGDisplayCopyDisplayMode)(CGDirectDisplayID display);
typedef double (*fn_CGDisplayModeGetRefreshRate)(CGDisplayModeRef mode);
typedef void (*fn_CGDisplayModeRelease)(CGDisplayModeRef mode);
typedef CGDirectDisplayID (*fn_CGMainDisplayID)(void);

typedef uint64_t (*fn_SLSGetActiveSpace)(CGSConnectionID cid);
typedef int32_t (*fn_SLSSpaceGetType)(CGSConnectionID cid, uint64_t space_id);
typedef CFArrayRef (*fn_SLSCopyManagedDisplaySpaces)(CGSConnectionID cid);
typedef void (*CGSConnectionNotifyProc)(int data1, int data2, int data3, void *userParameter);
typedef CGError (*fn_CGSRegisterConnectionNotifyProc)(CGSConnectionID cid, CGSConnectionNotifyProc proc, int event, void *userParameter);
typedef void (*CGSNotifyProcPtr)(int type, void *data, size_t dataLength, void *userData);
typedef CGError (*fn_CGSRegisterNotifyProc)(CGSNotifyProcPtr proc, int type, void *userData);

struct hypr_symbols {
    bool resolved;
    fn_SLSMainConnectionID   MainConnectionID;
    fn_SLSGetWindowCount     GetWindowCount;
    fn_SLSGetWindowList      GetWindowList;
    fn_SLSSetWindowProperty  SetWindowProperty;
    fn_generic               SetWindowCornerRadius;
    const char              *CornerRadiusSymbolName;
    fn_generic               SetWindowShadowProperties;
    const char              *ShadowPropertiesSymbolName;
    fn_SLSMoveWindow         MoveWindow;
    fn_SLSFlushSurface       FlushSurface;
    fn_SLSGetWindowBounds    GetWindowBounds;
    fn_SLSSetWindowTags      SetWindowTags;
    fn_SLSClearWindowTags    ClearWindowTags;
    fn_SLSGetWindowTags      GetWindowTags;
    fn_SLSNewWindow          NewWindow;
    // Transaction API (macOS 27+)
    fn_SLSTransactionCreate                   TransactionCreate;
    fn_SLSTransactionCommit                   TransactionCommit;
    fn_SLSTransactionSetWindowCornerRadius    TransactionSetCornerRadius;
    fn_SLSTransactionClearWindowCornerRadius  TransactionClearCornerRadius;
    fn_SLSTransactionInvalidateWindowShadow   TransactionInvalidateShadow;
    fn_SLSTransactionSetWindowShadowProperties TransactionSetShadowProps;
    fn_SLSTransactionSetWindowTransform       TransactionSetWindowTransform;
    fn_SLSSetWindowTransform                  SetWindowTransform;
    fn_SLSInvalidateWindowShadow              InvalidateWindowShadow;
    // Menu bar suppression APIs
    fn_SLSTransactionSetMenuBarOverrideMaximumReveal TransactionSetMenuBarOverrideMaximumReveal;
    fn_SLSSetMenuBarSystemOverrideAlpha       SetMenuBarSystemOverrideAlpha;
    fn_SLSResetMenuBarSystemOverrideAlphas     ResetMenuBarSystemOverrideAlphas;
    fn_SLSInterruptMenuBarReveal              InterruptMenuBarReveal;
    fn_SLSSetWindowAlpha                      SetWindowAlpha;
    // Display APIs (Task 4.9)
    fn_CGDisplayRegisterReconfigurationCallback DisplayRegisterReconfigurationCallback;
    fn_CGDisplayRemoveReconfigurationCallback   DisplayRemoveReconfigurationCallback;
    fn_CGGetActiveDisplayList                   GetActiveDisplayList;
    fn_CGDisplayBounds                          DisplayBounds;
    fn_CGDisplayCopyDisplayMode                 DisplayCopyDisplayMode;
    fn_CGDisplayModeGetRefreshRate              DisplayModeGetRefreshRate;
    fn_CGDisplayModeRelease                     DisplayModeRelease;
    fn_CGMainDisplayID                          MainDisplayID;
    // Space & Notification APIs (Task 4.10)
    fn_SLSGetActiveSpace                        GetActiveSpace;
    fn_SLSSpaceGetType                          SpaceGetType;
    fn_SLSCopyManagedDisplaySpaces              CopyManagedDisplaySpaces;
    fn_CGSRegisterConnectionNotifyProc          RegisterConnectionNotifyProc;
    fn_CGSRegisterNotifyProc                    RegisterNotifyProc;
    // In-situ border rendering APIs (Task 4.3)
    fn_CGSDefaultConnection                     DefaultConnection;
    fn_CGSNewRegionWithRect                     NewRegionWithRect;
    fn_CGSReleaseRegion                         ReleaseRegion;
    fn_CGSOrderWindow                           OrderWindow;
    fn_CGSGetWindowLevel                        GetWindowLevel;
    fn_CGSSetWindowLevel                        SetWindowLevel;
    fn_CGSReleaseWindow                         ReleaseWindow;
    fn_CGWindowContextCreate                    WindowContextCreate;
    fn_CGContextSetRGBFillColor                 ContextSetRGBFillColor;
    fn_CGContextFillRect                        ContextFillRect;
    fn_CGContextFlush                           ContextFlush;
    fn_CGContextRelease                         ContextRelease;
};

typedef struct hypr_symbols HyprSymbols;
#define HyprSymbols hypr_symbols

static struct hypr_symbols g_symbols = {0};
static _Atomic bool g_menubar_suppressed = false;
static uint32_t g_suppressed_menubar_wids[32] = {0};
static int32_t g_suppressed_menubar_orig_levels[32] = {0};
static _Atomic size_t g_suppressed_menubar_count = 0;
static _Atomic uint32_t g_exempt_bar_wid = 0;
static os_unfair_lock g_menubar_lock = OS_UNFAIR_LOCK_INIT;

/* Static function pointer globals */
static fn_SLSMainConnectionID   g_SLSMainConnectionID = NULL;
static fn_SLSGetWindowCount     g_SLSGetWindowCount = NULL;
static fn_SLSGetWindowList      g_SLSGetWindowList = NULL;
static fn_SLSSetWindowProperty  g_SLSSetWindowProperty = NULL;
static fn_generic               g_SLSSetWindowCornerRadius = NULL;
static const char              *g_corner_sym_name = NULL;
static fn_generic               g_SLSSetWindowShadowProperties = NULL;
static const char              *g_shadow_sym_name = NULL;
static fn_SLSMoveWindow         g_SLSMoveWindow = NULL;
static fn_SLSFlushSurface       g_SLSFlushSurface = NULL;
static fn_SLSGetWindowBounds    g_SLSGetWindowBounds = NULL;
static fn_SLSSetWindowTags      g_SLSSetWindowTags = NULL;
static fn_SLSClearWindowTags    g_SLSClearWindowTags = NULL;
static fn_SLSGetWindowTags      g_SLSGetWindowTags = NULL;
static fn_SLSNewWindow          g_orig_SLSNewWindow = NULL;
static fn_CGSOrderWindow        g_orig_SLSOrderWindow = NULL;
static fn_SLSMoveWindow         g_orig_SLSMoveWindow = NULL;
static fn_SLSSetWindowAlpha     g_orig_SLSSetWindowAlpha = NULL;
static fn_CGSReleaseWindow      g_orig_SLSReleaseWindow = NULL;

static void *safe_resolve_symbol(const char *name);

/* Static CGS/CoreGraphics dispatch wrappers */
static inline __attribute__((unused)) CGSConnectionID _CGSDefaultConnection(void) {
    if (g_symbols.DefaultConnection) return g_symbols.DefaultConnection();
    if (g_symbols.MainConnectionID) return g_symbols.MainConnectionID();
    return 0;
}
static inline __attribute__((unused)) CGError CGSGetWindowBounds(CGSConnectionID cid, uint32_t wid, CGRect *outRect) {
    return g_symbols.GetWindowBounds ? g_symbols.GetWindowBounds(cid, wid, outRect) : -1;
}
static inline __attribute__((unused)) CGError CGSMoveWindow(CGSConnectionID cid, uint32_t wid, const CGPoint *point) {
    return g_symbols.MoveWindow ? g_symbols.MoveWindow(cid, wid, point) : -1;
}
static inline __attribute__((unused)) CGError CGSNewRegionWithRect(const CGRect *rect, CGSRegion *outRegion) {
    return g_symbols.NewRegionWithRect ? g_symbols.NewRegionWithRect(rect, outRegion) : -1;
}
static inline __attribute__((unused)) CGError CGSReleaseRegion(CGSRegion region) {
    return g_symbols.ReleaseRegion ? g_symbols.ReleaseRegion(region) : -1;
}
static inline __attribute__((unused)) CGError CGSNewWindow(CGSConnectionID cid, int type, float x, float y, CGSRegion region, uint32_t *outWid) {
    return g_symbols.NewWindow ? g_symbols.NewWindow(cid, type, x, y, region, outWid) : -1;
}
static inline __attribute__((unused)) CGError CGSReleaseWindow(CGSConnectionID cid, uint32_t wid) {
    return g_symbols.ReleaseWindow ? g_symbols.ReleaseWindow(cid, wid) : -1;
}
static inline __attribute__((unused)) CGError CGSOrderWindow(CGSConnectionID cid, uint32_t wid, int mode, uint32_t relativeToWid) {
    return g_symbols.OrderWindow ? g_symbols.OrderWindow(cid, wid, mode, relativeToWid) : -1;
}
static inline __attribute__((unused)) CGError CGSGetWindowLevel(CGSConnectionID cid, uint32_t wid, int32_t *outLevel) {
    return g_symbols.GetWindowLevel ? g_symbols.GetWindowLevel(cid, wid, outLevel) : -1;
}
static inline __attribute__((unused)) CGError CGSSetWindowLevel(CGSConnectionID cid, uint32_t wid, int32_t level) {
    return g_symbols.SetWindowLevel ? g_symbols.SetWindowLevel(cid, wid, level) : -1;
}
static inline __attribute__((unused)) CGContextRef CGWindowContextCreate(CGSConnectionID cid, uint32_t wid, CFDictionaryRef options) {
    return g_symbols.WindowContextCreate ? g_symbols.WindowContextCreate(cid, wid, options) : NULL;
}
static inline __attribute__((unused)) void CGContextSetRGBFillColor_p(CGContextRef ctx, CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    if (g_symbols.ContextSetRGBFillColor) g_symbols.ContextSetRGBFillColor(ctx, r, g, b, a);
}
static inline __attribute__((unused)) void CGContextFillRect_p(CGContextRef ctx, CGRect rect) {
    if (g_symbols.ContextFillRect) g_symbols.ContextFillRect(ctx, rect);
}
static inline __attribute__((unused)) void CGContextFlush_p(CGContextRef ctx) {
    if (g_symbols.ContextFlush) g_symbols.ContextFlush(ctx);
}
static inline __attribute__((unused)) void CGContextRelease_p(CGContextRef ctx) {
    if (g_symbols.ContextRelease) g_symbols.ContextRelease(ctx);
}

/* ---- Managed Window Registry & Global Policy State (Tasks 4.6, 4.7) ------ */

typedef struct {
    uint32_t wid;
    bool     active;
    float    corner_radius;
    uint8_t  shadow_enabled;
    uint8_t  titlebar_stripped;
    float    border_width;
    uint32_t color_active;
    uint32_t color_inactive;
    bool     is_focused;
    uint32_t drawn_color;
    bool     drawn_valid;
    uint32_t border_wid;    // CGS window ID of border overlay (0 = none)
} HyprManagedWindow;

typedef struct {
    uint8_t  auto_square_corners;
    uint8_t  auto_strip_shadow;
    uint8_t  auto_strip_titlebar;
    uint8_t  auto_set_border;
    float    border_width;
    uint32_t border_color_active;
    uint32_t border_color_inactive;
} HyprGlobalPolicyState;

static HyprManagedWindow g_managed_windows[HYPR_MANAGED_WINDOWS_CAPACITY];
static size_t g_managed_window_count = 0;
static os_unfair_lock g_state_lock = OS_UNFAIR_LOCK_INIT;
static mach_port_t g_bootstrap_service_port = MACH_PORT_NULL;
static uint8_t g_auth_token[16] = {0};

/* ---- Multi-Monitor & State Tracking (Tasks 4.9, 4.10) ------------------- */

typedef struct {
    CGDirectDisplayID display_id;
    CGRect            bounds;
    double            refresh_rate;
    bool              active;
    bool              is_promotion;
} HyprDisplayInfo;

static HyprDisplayInfo g_displays[HYPR_MAX_DISPLAYS];
static size_t g_display_count = 0;

static volatile bool g_safe_mode = false;
static bool g_display_callback_registered = false;
static bool g_space_callback_registered = false;
static int g_kq = -1;

static inline bool is_safe_mode_active(void) {
    if (g_safe_mode) return true;
    if (access(HYPR_SAFEMODE_PATH, F_OK) == 0) {
        g_safe_mode = true;
        return true;
    }
    return false;
}

static inline bool rect_intersects(CGRect r1, CGRect r2, CGFloat *out_area) {
    CGFloat x1 = r1.origin.x > r2.origin.x ? r1.origin.x : r2.origin.x;
    CGFloat y1 = r1.origin.y > r2.origin.y ? r1.origin.y : r2.origin.y;
    CGFloat x2 = (r1.origin.x + r1.size.width) < (r2.origin.x + r2.size.width) ?
                 (r1.origin.x + r1.size.width) : (r2.origin.x + r2.size.width);
    CGFloat y2 = (r1.origin.y + r1.size.height) < (r2.origin.y + r2.size.height) ?
                 (r1.origin.y + r1.size.height) : (r2.origin.y + r2.size.height);

    if (x2 > x1 && y2 > y1) {
        if (out_area) *out_area = (x2 - x1) * (y2 - y1);
        return true;
    }
    if (out_area) *out_area = 0.0;
    return false;
}

static HyprGlobalPolicyState g_global_policy = {
    .auto_square_corners = 0,
    .auto_strip_shadow = 1,
    .auto_strip_titlebar = 1,
    .auto_set_border = 1,
    .border_width = 1.0f,
    .border_color_active = 0xFF00AAFF,
    .border_color_inactive = 0xFF444444
};

static inline uint32_t hash_wid(uint32_t wid) {
    return (wid * 2654435761u) & (HYPR_MANAGED_WINDOWS_CAPACITY - 1);
}

/* ---- Border Overlay Management (Task 4.3) -------------------------------- */

#define BORDER_SET_CAPACITY 8192
#define BORDER_SET_MASK (BORDER_SET_CAPACITY - 1)

static uint32_t g_border_wids_set[BORDER_SET_CAPACITY];
static _Atomic int g_border_active_count = 0;
static os_unfair_lock g_border_wids_lock = OS_UNFAIR_LOCK_INIT;
static _Thread_local bool g_creating_border_overlay = false;

static inline uint32_t hash_border_wid(uint32_t wid) {
    return (wid * 2654435761u) & BORDER_SET_MASK;
}

static void mark_as_border_wid(uint32_t wid) {
    if (wid == 0 || wid == UINT32_MAX) return;
    os_unfair_lock_lock(&g_border_wids_lock);
    uint32_t h = hash_border_wid(wid);
    int first_tombstone = -1;
    for (size_t i = 0; i < BORDER_SET_CAPACITY; i++) {
        uint32_t slot = (h + i) & BORDER_SET_MASK;
        uint32_t val = g_border_wids_set[slot];
        if (val == wid) {
            os_unfair_lock_unlock(&g_border_wids_lock);
            return;
        }
        if (val == UINT32_MAX && first_tombstone == -1) {
            first_tombstone = (int)slot;
        }
        if (val == 0) {
            uint32_t insert_slot = (first_tombstone != -1) ? (uint32_t)first_tombstone : slot;
            g_border_wids_set[insert_slot] = wid;
            atomic_fetch_add_explicit(&g_border_active_count, 1, memory_order_release);
            os_unfair_lock_unlock(&g_border_wids_lock);
            return;
        }
    }
    if (first_tombstone != -1) {
        g_border_wids_set[first_tombstone] = wid;
        atomic_fetch_add_explicit(&g_border_active_count, 1, memory_order_release);
    }
    os_unfair_lock_unlock(&g_border_wids_lock);
}

static void unmark_border_wid(uint32_t wid) {
    if (wid == 0 || wid == UINT32_MAX) return;
    if (atomic_load_explicit(&g_border_active_count, memory_order_relaxed) == 0) return;
    os_unfair_lock_lock(&g_border_wids_lock);
    uint32_t h = hash_border_wid(wid);
    for (size_t i = 0; i < BORDER_SET_CAPACITY; i++) {
        uint32_t slot = (h + i) & BORDER_SET_MASK;
        uint32_t val = g_border_wids_set[slot];
        if (val == wid) {
            g_border_wids_set[slot] = UINT32_MAX;
            if (atomic_fetch_sub_explicit(&g_border_active_count, 1, memory_order_release) == 1) {
                memset(g_border_wids_set, 0, sizeof(g_border_wids_set));
            }
            break;
        }
        if (val == 0) {
            break;
        }
    }
    os_unfair_lock_unlock(&g_border_wids_lock);
}

static bool is_border_wid(uint32_t wid) {
    if (wid == 0 || wid == UINT32_MAX) return false;
    if (atomic_load_explicit(&g_border_active_count, memory_order_acquire) == 0) return false;
    os_unfair_lock_lock(&g_border_wids_lock);
    uint32_t h = hash_border_wid(wid);
    for (size_t i = 0; i < BORDER_SET_CAPACITY; i++) {
        uint32_t slot = (h + i) & BORDER_SET_MASK;
        uint32_t val = g_border_wids_set[slot];
        if (val == wid) {
            os_unfair_lock_unlock(&g_border_wids_lock);
            return true;
        }
        if (val == 0) {
            break;
        }
    }
    os_unfair_lock_unlock(&g_border_wids_lock);
    return false;
}

static bool draw_border_fill(CGSConnectionID cid, uint32_t bwid, CGSize size, uint32_t argb_color) {
    if (bwid == 0 || size.width <= 0.0 || size.height <= 0.0) return false;
    CGContextRef ctx = CGWindowContextCreate(cid, bwid, NULL);
    if (!ctx) {
        hypr_log("draw_border_fill: CGWindowContextCreate returned NULL for bwid=%u", bwid);
        return false;
    }

    CGFloat a = ((argb_color >> 24) & 0xFF) / 255.0;
    CGFloat r = ((argb_color >> 16) & 0xFF) / 255.0;
    CGFloat g = ((argb_color >> 8) & 0xFF) / 255.0;
    CGFloat b = (argb_color & 0xFF) / 255.0;
    if (a == 0.0 && (argb_color & 0x00FFFFFF) != 0) {
        a = 1.0;
    }

    CGContextSetRGBFillColor_p(ctx, r, g, b, a);
    CGContextFillRect_p(ctx, CGRectMake(0, 0, size.width, size.height));
    CGContextFlush_p(ctx);
    CGContextRelease_p(ctx);
    return true;
}

static HyprManagedWindow *managed_window_find(uint32_t wid);

static void destroy_border_overlay_wid(CGSConnectionID cid, uint32_t bwid, uint32_t wid) {
    if (bwid == 0) return;
    unmark_border_wid(bwid);
    CGSConnectionID conn = cid ? cid : _CGSDefaultConnection();
    CGSOrderWindow(conn, bwid, 0 /* kCGSOrderOut */, 0);
    CGSReleaseWindow(conn, bwid);
    hypr_log("destroy_border_overlay: released border overlay wid=%u for window wid=%u", bwid, wid);
}

static void create_or_update_border_overlay(CGSConnectionID cid, uint32_t wid) {
    if (wid == 0 || is_border_wid(wid)) return;

    os_unfair_lock_lock(&g_state_lock);
    HyprManagedWindow *win = managed_window_find(wid);
    if (!win || !win->active) {
        os_unfair_lock_unlock(&g_state_lock);
        return;
    }

    float border_width = win->border_width;
    uint32_t border_wid = win->border_wid;
    bool is_focused = win->is_focused;
    uint32_t color = is_focused ? win->color_active : win->color_inactive;
    bool needs_redraw = border_wid == 0 || !win->drawn_valid || win->drawn_color != color;
    os_unfair_lock_unlock(&g_state_lock);
    bool recreated = false;

    CGSConnectionID conn = cid ? cid : _CGSDefaultConnection();

    if (border_width <= 0.0f) {
        if (border_wid != 0) {
            destroy_border_overlay_wid(conn, border_wid, wid);
            os_unfair_lock_lock(&g_state_lock);
            HyprManagedWindow *w = managed_window_find(wid);
            if (w && w->border_wid == border_wid) {
                w->border_wid = 0;
                w->drawn_valid = false;
                w->drawn_color = 0;
            }
            os_unfair_lock_unlock(&g_state_lock);
        }
        return;
    }

    CGRect targetBounds;
    memset(&targetBounds, 0, sizeof(targetBounds));
    CGError b_err = CGSGetWindowBounds(conn, wid, &targetBounds);
    if (b_err != 0 || targetBounds.size.width <= 0.0 || targetBounds.size.height <= 0.0) {
        hypr_log("create_or_update_border_overlay: GetWindowBounds failed for wid=%u (err=%d)", wid, b_err);
        return;
    }

    CGRect borderBounds = CGRectMake(
        targetBounds.origin.x - border_width,
        targetBounds.origin.y - border_width,
        targetBounds.size.width + border_width * 2.0f,
        targetBounds.size.height + border_width * 2.0f
    );

    if (border_wid != 0) {
        CGRect existingBounds;
        memset(&existingBounds, 0, sizeof(existingBounds));
        CGError eb_err = CGSGetWindowBounds(conn, border_wid, &existingBounds);
        if (eb_err != 0 ||
            existingBounds.size.width != borderBounds.size.width ||
            existingBounds.size.height != borderBounds.size.height) {
            destroy_border_overlay_wid(conn, border_wid, wid);
            uint32_t old_bwid = border_wid;
            border_wid = 0;
            recreated = true;
            os_unfair_lock_lock(&g_state_lock);
            HyprManagedWindow *w = managed_window_find(wid);
            if (w && w->border_wid == old_bwid) {
                w->border_wid = 0;
                w->drawn_valid = false;
                w->drawn_color = 0;
            }
            os_unfair_lock_unlock(&g_state_lock);
        }
    }

    if (border_wid == 0) {
        CGRect shapeRect = CGRectMake(0, 0, borderBounds.size.width, borderBounds.size.height);
        CGSRegion region = NULL;
        CGError r_err = CGSNewRegionWithRect(&shapeRect, &region);
        if (r_err != 0 || !region) {
            hypr_log("create_or_update_border_overlay: CGSNewRegionWithRect failed for wid=%u (err=%d)", wid, r_err);
            return;
        }

        uint32_t bwid = 0;
        g_creating_border_overlay = true;
        CGError w_err = CGSNewWindow(conn, 2 /* kCGSBackingStoreBuffered */,
                                     borderBounds.origin.x, borderBounds.origin.y,
                                     region, &bwid);
        g_creating_border_overlay = false;
        CGSReleaseRegion(region);

        if (w_err != 0 || bwid == 0) {
            hypr_log("create_or_update_border_overlay: CGSNewWindow failed for wid=%u (err=%d)", wid, w_err);
            return;
        }

        mark_as_border_wid(bwid);

        uint32_t orphan_bwid = 0;
        os_unfair_lock_lock(&g_state_lock);
        HyprManagedWindow *w = managed_window_find(wid);
        if (w && w->active) {
            w->border_wid = bwid;
            w->drawn_valid = false;
            w->drawn_color = 0;
        } else {
            orphan_bwid = bwid;
        }
        os_unfair_lock_unlock(&g_state_lock);

        if (orphan_bwid != 0) {
            destroy_border_overlay_wid(conn, orphan_bwid, wid);
            return;
        }

        border_wid = bwid;

        int32_t level = 0;
        if (CGSGetWindowLevel(conn, wid, &level) == 0) {
            CGSSetWindowLevel(conn, border_wid, level);
        }

        CGSOrderWindow(conn, border_wid, -1 /* kCGSOrderBelow */, wid);
    } else {
        CGSMoveWindow(conn, border_wid, &borderBounds.origin);
        int32_t level = 0;
        if (CGSGetWindowLevel(conn, wid, &level) == 0) {
            CGSSetWindowLevel(conn, border_wid, level);
        }
        CGSOrderWindow(conn, border_wid, -1 /* kCGSOrderBelow */, wid);
    }

    if (needs_redraw || recreated) {
        if (draw_border_fill(conn, border_wid, borderBounds.size, color)) {
            os_unfair_lock_lock(&g_state_lock);
            HyprManagedWindow *w = managed_window_find(wid);
            if (w && w->border_wid == border_wid) {
                w->drawn_color = color;
                w->drawn_valid = true;
            }
            os_unfair_lock_unlock(&g_state_lock);
        }
    }
}

static HyprManagedWindow *managed_window_find(uint32_t wid) {
    if (wid == 0) return NULL;
    uint32_t idx = hash_wid(wid);
    for (size_t i = 0; i < HYPR_MANAGED_WINDOWS_CAPACITY; i++) {
        uint32_t slot = (idx + i) & (HYPR_MANAGED_WINDOWS_CAPACITY - 1);
        if (g_managed_windows[slot].active && g_managed_windows[slot].wid == wid) {
            return &g_managed_windows[slot];
        }
        if (!g_managed_windows[slot].active && g_managed_windows[slot].wid == 0) {
            return NULL;
        }
    }
    return NULL;
}

static HyprManagedWindow *managed_window_get_or_create(uint32_t wid) {
    if (wid == 0) return NULL;
    uint32_t idx = hash_wid(wid);
    int first_inactive_slot = -1;

    for (size_t i = 0; i < HYPR_MANAGED_WINDOWS_CAPACITY; i++) {
        uint32_t slot = (idx + i) & (HYPR_MANAGED_WINDOWS_CAPACITY - 1);
        if (g_managed_windows[slot].active) {
            if (g_managed_windows[slot].wid == wid) {
                return &g_managed_windows[slot];
            }
        } else {
            if (first_inactive_slot < 0) {
                first_inactive_slot = (int)slot;
            }
            if (g_managed_windows[slot].wid == 0) {
                break;
            }
        }
    }

    if (first_inactive_slot >= 0) {
        uint32_t slot = (uint32_t)first_inactive_slot;
        memset(&g_managed_windows[slot], 0, sizeof(HyprManagedWindow));
        g_managed_windows[slot].wid = wid;
        g_managed_windows[slot].active = true;
        g_managed_window_count++;
        return &g_managed_windows[slot];
    }
    return NULL;
}

static uint32_t managed_window_evict_locked(uint32_t wid) {
    HyprManagedWindow *win = managed_window_find(wid);
    uint32_t border_wid = 0;
    if (win && win->active) {
        border_wid = win->border_wid;
        win->border_wid = 0;
        win->active = false;
        if (g_managed_window_count > 0) {
            g_managed_window_count--;
        }
    }
    return border_wid;
}

static void managed_window_evict(uint32_t wid) {
    os_unfair_lock_lock(&g_state_lock);
    uint32_t border_wid = managed_window_evict_locked(wid);
    os_unfair_lock_unlock(&g_state_lock);

    if (border_wid != 0) {
        destroy_border_overlay_wid(_CGSDefaultConnection(), border_wid, wid);
    }
}

static bool is_window_alive(CGSConnectionID cid, uint32_t wid) {
    if (wid == 0) return false;
    if (is_border_wid(wid)) return false;
    if (g_symbols.GetWindowBounds) {
        CGRect rect;
        memset(&rect, 0, sizeof(rect));
        CGError err = g_symbols.GetWindowBounds(cid, wid, &rect);
        if (err == 0) return true;
        hypr_log("is_window_alive: wid=%u cid=%d GetWindowBounds err=%d (server context bypass)", wid, cid, err);
    }
    /* Inside WindowServer, client query APIs may return errors with cid=0,
     * but server-level mutations (tags, corner radius, shadow) succeed. */
    return true;
}

/* ---- Compositor Surface Invalidation (Task 4.8) -------------------------- */

static void invalidate_window(CGSConnectionID cid, uint32_t wid) {
    if (!cid && g_symbols.MainConnectionID) {
        cid = g_symbols.MainConnectionID();
    }
    if (g_symbols.InvalidateWindowShadow) {
        CGError err = g_symbols.InvalidateWindowShadow(cid, wid);
        if (err != 0) {
            hypr_log("InvalidateWindowShadow wid=%u err=%d", wid, err);
        }
    }
}

static void set_corner_radius_transaction(CGSConnectionID cid, uint32_t wid, float radius) {
    if (!cid && g_symbols.MainConnectionID) {
        cid = g_symbols.MainConnectionID();
    }
    if (!cid) {
        cid = _CGSDefaultConnection();
    }
    if (g_symbols.TransactionCreate && g_symbols.TransactionCommit && g_symbols.TransactionSetCornerRadius) {
        void *tx = g_symbols.TransactionCreate(cid);
        if (tx) {
            g_symbols.TransactionSetCornerRadius(tx, wid, (double)radius);
            CGError err = g_symbols.TransactionCommit(tx, 0);
            if (err != 0) {
                hypr_log("TransactionCommit(corner_radius) wid=%u err=%d", wid, err);
            }
            CFRelease(tx);
            return;
        }
    }
    // Fallback to legacy API (pre-macOS 27)
    if (g_symbols.SetWindowCornerRadius) {
        if (g_symbols.CornerRadiusSymbolName && strstr(g_symbols.CornerRadiusSymbolName, "Mask")) {
            fn_SLSSetWindowCornerMask fn = (fn_SLSSetWindowCornerMask)g_symbols.SetWindowCornerRadius;
            fn(cid, NULL, wid, radius, radius, radius, radius);
        } else {
            fn_SLSWindowSetCornerRadius fn = (fn_SLSWindowSetCornerRadius)g_symbols.SetWindowCornerRadius;
            fn(cid, wid, radius);
        }
    }
}

/* ---- Auto-Decoration of New Windows (Task 4.6) --------------------------- */

static void apply_global_policy_to_window(CGSConnectionID cid, uint32_t wid) {
    if (wid == 0) return;
    if (is_safe_mode_active()) return;
    if (is_border_wid(wid)) return;

    // When entering or in native fullscreen, skip decoration (REQ-WSP-002)
    if (g_symbols.GetWindowTags) {
        uint32_t tags[2] = {0, 0};
        if (g_symbols.GetWindowTags(cid, wid, tags, 64) == 0) {
            if (tags[0] & (1 << 14)) {
                hypr_log("Window wid=%u is native fullscreen; skipping global policy decoration", wid);
                return;
            }
        }
    }

    os_unfair_lock_lock(&g_state_lock);
    HyprManagedWindow *win = managed_window_get_or_create(wid);
    if (win) {
        win->corner_radius = g_global_policy.auto_square_corners ? 0.0f : 10.0f;
        win->shadow_enabled = g_global_policy.auto_strip_shadow ? 0 : 1;
        win->titlebar_stripped = g_global_policy.auto_strip_titlebar ? 1 : 0;
        if (g_global_policy.auto_set_border) {
            win->border_width = g_global_policy.border_width;
            win->color_active = g_global_policy.border_color_active;
            win->color_inactive = g_global_policy.border_color_inactive;
        } else {
            win->border_width = 0.0f;
            win->color_active = 0;
            win->color_inactive = 0;
        }
        win->is_focused = false;
    }
    uint8_t square = g_global_policy.auto_square_corners;
    uint8_t shadow = g_global_policy.auto_strip_shadow;
    uint8_t titlebar = g_global_policy.auto_strip_titlebar;
    float bwidth = g_global_policy.auto_set_border ? g_global_policy.border_width : 0.0f;
    uint8_t auto_border = g_global_policy.auto_set_border;
    os_unfair_lock_unlock(&g_state_lock);

    if (square != 0) {
        set_corner_radius_transaction(cid, wid, 0.0f);
    }

    if (shadow != 0) {
        uint32_t tags[2] = { 1 << 3, 0 };
        if (g_symbols.SetWindowTags) {
            g_symbols.SetWindowTags(cid, wid, tags, 64);
        }
        if (g_symbols.SetWindowShadowProperties) {
            fn_SLSSetWindowShadowParameters fn = (fn_SLSSetWindowShadowParameters)g_symbols.SetWindowShadowProperties;
            fn(cid, wid, 0.0f, 0.0f, 0, 0);
        }
    }

    if (titlebar != 0) {
        uint32_t tags[2] = { (1 << 9) | (1 << 18), 0 };
        if (g_symbols.SetWindowTags) {
            g_symbols.SetWindowTags(cid, wid, tags, 64);
        }
    }

    if (auto_border) {
        create_or_update_border_overlay(cid ? cid : _CGSDefaultConnection(), wid);
    }

    invalidate_window(cid, wid);
    hypr_log("Auto-decorated newly created window wid=%u (square=%u, strip_shadow=%u, strip_titlebar=%u, border_width=%.1f)",
             wid, square, shadow, titlebar, bwidth);
}

/* ---- Window Decoration Re-application & Helpers -------------------------- */

static void reapply_decorations_to_window(CGSConnectionID cid, uint32_t wid) {
    if (wid == 0) return;
    if (is_safe_mode_active()) return;
    if (is_border_wid(wid)) return;

    // Detect fullscreen enter/exit (window tag bit for fullscreen: 1 << 14)
    bool is_fullscreen = false;
    bool is_sticky = false;
    if (g_symbols.GetWindowTags) {
        uint32_t tags[2] = {0, 0};
        if (g_symbols.GetWindowTags(cid, wid, tags, 64) == 0) {
            if (tags[0] & (1 << 14)) {
                is_fullscreen = true;
            }
            if (tags[0] & (1 << 11)) {
                is_sticky = true;
            }
        }
    }

    if (is_fullscreen) {
        os_unfair_lock_lock(&g_state_lock);
        HyprManagedWindow *w = managed_window_find(wid);
        uint32_t bwid = 0;
        if (w) {
            bwid = w->border_wid;
            w->border_wid = 0;
        }
        os_unfair_lock_unlock(&g_state_lock);
        if (bwid != 0) {
            destroy_border_overlay_wid(cid ? cid : _CGSDefaultConnection(), bwid, wid);
        }
        hypr_log("Window wid=%u is native fullscreen; skipping decoration", wid);
        return;
    }

    os_unfair_lock_lock(&g_state_lock);
    HyprManagedWindow *win = managed_window_find(wid);
    if (!win || !win->active) {
        os_unfair_lock_unlock(&g_state_lock);
        return;
    }

    float radius = win->corner_radius;
    uint8_t shadow = win->shadow_enabled;
    uint8_t titlebar = win->titlebar_stripped;
    os_unfair_lock_unlock(&g_state_lock);

    set_corner_radius_transaction(cid, wid, radius);

    if (shadow == 0) {
        uint32_t tags[2] = { 1 << 3, 0 };
        if (g_symbols.SetWindowTags) {
            g_symbols.SetWindowTags(cid, wid, tags, 64);
        }
        if (g_symbols.SetWindowShadowProperties) {
            fn_SLSSetWindowShadowParameters fn = (fn_SLSSetWindowShadowParameters)g_symbols.SetWindowShadowProperties;
            fn(cid, wid, 0.0f, 0.0f, 0, 0);
        }
    }

    if (titlebar != 0) {
        uint32_t tags[2] = { (1 << 9) | (1 << 18), 0 };
        if (g_symbols.SetWindowTags) {
            g_symbols.SetWindowTags(cid, wid, tags, 64);
        }
    }

    create_or_update_border_overlay(cid ? cid : _CGSDefaultConnection(), wid);

    invalidate_window(cid, wid);
    if (is_sticky) {
        hypr_log("Re-applied decorations to sticky window wid=%u (spans multiple spaces)", wid);
    }
}

/* ---- Multi-Monitor & Display Reconfiguration (Task 4.9) ------------------ */

static void update_display_topology(void);

static CGDirectDisplayID find_display_for_bounds(CGRect bounds) {
    os_unfair_lock_lock(&g_state_lock);
    bool need_lazy_init = (g_display_count == 0);
    os_unfair_lock_unlock(&g_state_lock);

    if (need_lazy_init) {
        update_display_topology();
    }

    os_unfair_lock_lock(&g_state_lock);
    CGDirectDisplayID best_id = 0;
    CGFloat max_area = 0.0;

    for (size_t i = 0; i < g_display_count; i++) {
        if (!g_displays[i].active) continue;
        CGFloat area = 0.0;
        if (rect_intersects(bounds, g_displays[i].bounds, &area)) {
            if (area > max_area) {
                max_area = area;
                best_id = g_displays[i].display_id;
            }
        }
    }
    if (best_id == 0 && g_display_count > 0) {
        best_id = g_displays[0].display_id;
    }
    os_unfair_lock_unlock(&g_state_lock);
    return best_id;
}

static void update_display_topology(void) {
    if (is_safe_mode_active()) return;
    if (!g_symbols.resolved) {
        hypr_log("update_display_topology: core symbols unresolved, skipping");
        return;
    }
    if (!g_symbols.GetActiveDisplayList && !g_symbols.MainDisplayID) {
        hypr_log("update_display_topology: no display enumeration symbols available, skipping");
        return;
    }

    CGDirectDisplayID active_displays[HYPR_MAX_DISPLAYS];
    memset(active_displays, 0, sizeof(active_displays));
    uint32_t count = 0;
    CGError err = -1;

    if (g_symbols.GetActiveDisplayList) {
        err = g_symbols.GetActiveDisplayList(HYPR_MAX_DISPLAYS, active_displays, &count);
        if (err != 0) {
            hypr_log("Warning: GetActiveDisplayList returned error %d; falling back to main display", err);
        }
    }

    if (err != 0 || count == 0) {
        if (g_symbols.MainDisplayID) {
            CGDirectDisplayID mid = g_symbols.MainDisplayID();
            if (mid != 0) {
                active_displays[0] = mid;
                count = 1;
            } else {
                hypr_log("Warning: MainDisplayID returned 0; skipping topology update");
                return;
            }
        } else {
            hypr_log("Warning: No display fallback available; skipping topology update");
            return;
        }
    }

    if (count > HYPR_MAX_DISPLAYS) count = HYPR_MAX_DISPLAYS;

    os_unfair_lock_lock(&g_state_lock);
    memset(g_displays, 0, sizeof(g_displays));
    g_display_count = count;

    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID did = active_displays[i];
        if (did == 0) continue;
        g_displays[i].display_id = did;
        g_displays[i].active = true;

        if (g_symbols.DisplayBounds) {
            g_displays[i].bounds = g_symbols.DisplayBounds(did);
        }

        double rate = 0.0;
        if (g_symbols.DisplayCopyDisplayMode && g_symbols.DisplayModeGetRefreshRate) {
            CGDisplayModeRef mode = g_symbols.DisplayCopyDisplayMode(did);
            if (mode) {
                rate = g_symbols.DisplayModeGetRefreshRate(mode);
                if (g_symbols.DisplayModeRelease) {
                    g_symbols.DisplayModeRelease(mode);
                }
            }
        }
        g_displays[i].refresh_rate = rate;
        g_displays[i].is_promotion = (rate >= 119.0);

        if (rate > 0.0) {
            hypr_log("Display [%u/%u] ID 0x%x: bounds=(%.0f, %.0f, %.0f, %.0f), refresh=%.1f Hz%s",
                     i + 1, count, did,
                     g_displays[i].bounds.origin.x, g_displays[i].bounds.origin.y,
                     g_displays[i].bounds.size.width, g_displays[i].bounds.size.height,
                     rate,
                     g_displays[i].is_promotion ? " [ProMotion]" : "");
        } else {
            hypr_log("Display [%u/%u] ID 0x%x: bounds=(%.0f, %.0f, %.0f, %.0f), refresh=auto/variable",
                     i + 1, count, did,
                     g_displays[i].bounds.origin.x, g_displays[i].bounds.origin.y,
                     g_displays[i].bounds.size.width, g_displays[i].bounds.size.height);
        }
    }
    os_unfair_lock_unlock(&g_state_lock);
}

static void handle_display_reconfiguration_settled(void) {
    if (is_safe_mode_active()) return;
    if (!g_symbols.resolved || !g_symbols.MainConnectionID) return;

    hypr_log("Display reconfiguration settled, updating topology and managed windows");

    update_display_topology();

    CGSConnectionID cid = g_symbols.MainConnectionID();

    for (size_t offset = 0; offset < HYPR_MANAGED_WINDOWS_CAPACITY; ) {
        uint32_t batch[64];
        size_t count = 0;
        os_unfair_lock_lock(&g_state_lock);
        while (offset < HYPR_MANAGED_WINDOWS_CAPACITY && count < 64) {
            if (g_managed_windows[offset].active && g_managed_windows[offset].wid != 0) {
                batch[count++] = g_managed_windows[offset].wid;
            }
            offset++;
        }
        os_unfair_lock_unlock(&g_state_lock);

        for (size_t i = 0; i < count; i++) {
            uint32_t wid = batch[i];

            // Display disconnect safety: probe with is_window_alive (uses SLSGetWindowBounds)
            if (!is_window_alive(cid, wid)) {
                managed_window_evict(wid);
                hypr_log("Display disconnect safety: window wid=%u no longer valid, evicted", wid);
                continue;
            }

            CGRect bounds = {0};
            if (g_symbols.GetWindowBounds) {
                g_symbols.GetWindowBounds(cid, wid, &bounds);
            }
            CGDirectDisplayID win_display = find_display_for_bounds(bounds);
            hypr_log("Display reconfiguration: window wid=%u on display 0x%x (bounds: %.0f, %.0f, %.0f, %.0f)",
                     wid, win_display, bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height);

            reapply_decorations_to_window(cid, wid);
        }
    }
}

static void on_display_reconfiguration(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    (void)userInfo;
    if (is_safe_mode_active()) return;

    bool is_begin = (flags & kCGDisplayBeginConfigurationFlag) != 0;
    bool is_add = (flags & kCGDisplayAddFlag) != 0;
    bool is_remove = (flags & kCGDisplayRemoveFlag) != 0;
    bool is_moved = (flags & kCGDisplayMovedFlag) != 0;
    bool is_mode = (flags & kCGDisplaySetModeFlag) != 0;

    hypr_log("Display reconfiguration event: id=0x%x flags=0x%08x (begin=%d, add=%d, remove=%d, moved=%d, mode=%d)",
             display, flags, is_begin, is_add, is_remove, is_moved, is_mode);

    if (is_begin) {
        return;
    }

    if (g_kq >= 0) {
        struct kevent ev;
        EV_SET(&ev, HYPR_TIMER_DISPLAY_DEBOUNCE, EVFILT_TIMER, EV_ADD | EV_ENABLE | EV_ONESHOT, 0, 150, NULL);
        kevent(g_kq, &ev, 1, NULL, 0, NULL);
    } else {
        handle_display_reconfiguration_settled();
    }
}

/* ---- Spaces, Mission Control & Fullscreen Transitions (Task 4.10) -------- */

static void handle_space_transition_settled(void) {
    if (is_safe_mode_active()) return;
    if (!g_symbols.resolved || !g_symbols.MainConnectionID) return;

    CGSConnectionID cid = g_symbols.MainConnectionID();

    uint64_t active_space = 0;
    int32_t space_type = 0;
    if (g_symbols.GetActiveSpace) {
        active_space = g_symbols.GetActiveSpace(cid);
        if (g_symbols.SpaceGetType) {
            space_type = g_symbols.SpaceGetType(cid, active_space);
        }
    }
    hypr_log("Space transition settled: active space=%llu (type=%d)", (unsigned long long)active_space, space_type);

    // Mission Control / Stage Manager awareness (REQ-WSP-001):
    // Type 4 is system space / Mission Control. During Mission Control animation or active view,
    // avoid applying decorations to prevent clipping distortion on scaled windows.
    if (space_type == 4) {
        hypr_log("Mission Control is active (space type=4); deferring window decoration");
        return;
    }

    // 1. Re-apply decorations to all existing managed windows in small batches
    for (size_t offset = 0; offset < HYPR_MANAGED_WINDOWS_CAPACITY; ) {
        uint32_t batch[64];
        size_t count = 0;
        os_unfair_lock_lock(&g_state_lock);
        while (offset < HYPR_MANAGED_WINDOWS_CAPACITY && count < 64) {
            if (g_managed_windows[offset].active && g_managed_windows[offset].wid != 0) {
                batch[count++] = g_managed_windows[offset].wid;
            }
            offset++;
        }
        os_unfair_lock_unlock(&g_state_lock);

        for (size_t i = 0; i < count; i++) {
            uint32_t wid = batch[i];
            if (!is_window_alive(cid, wid)) {
                managed_window_evict(wid);
                continue;
            }
            reapply_decorations_to_window(cid, wid);
        }
    }

    // 2. Re-query visible windows on current space and auto-decorate newly visible windows
    if (g_symbols.GetWindowList) {
        uint32_t wids[256];
        int32_t actual = 0;
        CGError err = g_symbols.GetWindowList(cid, 0, 256, wids, &actual);
        if (err == 0 && actual > 0) {
            for (int32_t i = 0; i < actual; i++) {
                uint32_t wid = wids[i];
                if (wid == 0) continue;
                if (is_border_wid(wid)) continue;

                os_unfair_lock_lock(&g_state_lock);
                HyprManagedWindow *existing = managed_window_find(wid);
                bool already_managed = (existing && existing->active);
                os_unfair_lock_unlock(&g_state_lock);

                if (already_managed) continue;

                if (g_symbols.GetWindowTags) {
                    uint32_t tags[2] = {0, 0};
                    if (g_symbols.GetWindowTags(cid, wid, tags, 64) == 0) {
                        if (tags[0] & (1 << 14)) continue; // skip fullscreen windows
                    }
                }

                if (g_symbols.GetWindowBounds) {
                    CGRect r = {0};
                    if (g_symbols.GetWindowBounds(cid, wid, &r) == 0) {
                        if (r.size.width <= 50.0f || r.size.height <= 50.0f) {
                            continue; // skip tiny or invisible utility windows
                        }
                    }
                }

                apply_global_policy_to_window(cid, wid);
                hypr_log("Auto-decorated newly visible window wid=%u on space %llu",
                         wid, (unsigned long long)active_space);
            }
        }
    }
}

static void trigger_space_transition(const char *source, int event_type) {
    if (is_safe_mode_active()) return;

    hypr_log("Space transition event from %s (type=%d)", source, event_type);

    // Debounce rapid transitions using kqueue timer (e.g. swipe gestures)
    if (g_kq >= 0) {
        struct kevent ev;
        EV_SET(&ev, HYPR_TIMER_SPACE_DEBOUNCE, EVFILT_TIMER, EV_ADD | EV_ENABLE | EV_ONESHOT, 0, 300, NULL);
        kevent(g_kq, &ev, 1, NULL, 0, NULL);
    } else {
        handle_space_transition_settled();
    }
}

static void on_connection_notify(int data1, int data2, int data3, void *userParameter) {
    (void)data3;
    (void)userParameter;
    if (is_safe_mode_active()) return;

    if (data1 == 106) {
        hypr_log("Event CGSClientEnterFullscreen: wid=%d", data2);
        trigger_space_transition("CGSClientEnterFullscreen", 106);
    } else if (data1 == 107) {
        hypr_log("Event CGSClientExitFullscreen: wid=%d", data2);
        trigger_space_transition("CGSClientExitFullscreen", 107);
    } else if (data1 == 1401) {
        hypr_log("Event CGSWorkspaceChanged: data2=%d", data2);
        trigger_space_transition("CGSWorkspaceChanged", 1401);
    } else if (data1 == 100) {
        hypr_log("Event CGSScreenResolutionChanged: data2=%d", data2);
        if (g_kq >= 0) {
            struct kevent ev;
            EV_SET(&ev, HYPR_TIMER_DISPLAY_DEBOUNCE, EVFILT_TIMER, EV_ADD | EV_ENABLE | EV_ONESHOT, 0, 150, NULL);
            kevent(g_kq, &ev, 1, NULL, 0, NULL);
        } else {
            handle_display_reconfiguration_settled();
        }
    } else {
        hypr_log("Event CGSConnectionNotify: data1=%d data2=%d", data1, data2);
        trigger_space_transition("CGSConnectionNotify", data1);
    }
}

/* on_cgs_notify removed: SLSRegisterNotifyProc triggers an internal
 * assertion inside WindowServer. Space events are handled via
 * RegisterConnectionNotifyProc (event 1401) instead. */

static void on_darwin_space_notification(CFNotificationCenterRef center,
                                         void *observer,
                                         CFStringRef name,
                                         const void *object,
                                         CFDictionaryRef userInfo) {
    (void)center;
    (void)observer;
    (void)name;
    (void)object;
    (void)userInfo;
    if (is_safe_mode_active()) return;
    hypr_log("Darwin notification received: com.apple.spaces.activeSpaceDidChange");
    trigger_space_transition("DarwinNotifyCenter", 0);
}

static void on_distributed_space_notification(CFNotificationCenterRef center,
                                              void *observer,
                                              CFStringRef name,
                                              const void *object,
                                              CFDictionaryRef userInfo) {
    (void)center;
    (void)observer;
    (void)name;
    (void)object;
    (void)userInfo;
    if (is_safe_mode_active()) return;
    hypr_log("Distributed notification received: com.apple.spaces.activeSpaceDidChange");
    trigger_space_transition("DistributedNotifyCenter", 0);
}

static void register_display_callbacks(void) {
    if (g_display_callback_registered) return;
    if (is_safe_mode_active()) return;

    if (g_symbols.DisplayRegisterReconfigurationCallback) {
        CGError err = g_symbols.DisplayRegisterReconfigurationCallback(on_display_reconfiguration, NULL);
        if (err == 0) {
            g_display_callback_registered = true;
            hypr_log("Display reconfiguration callback registered successfully");
        } else {
            hypr_log("Warning: DisplayRegisterReconfigurationCallback returned err=%d", err);
        }
    } else if (g_symbols.RegisterConnectionNotifyProc && g_symbols.MainConnectionID) {
        CGSConnectionID cid = g_symbols.MainConnectionID();
        CGError err = g_symbols.RegisterConnectionNotifyProc(cid, on_connection_notify, 100, NULL);
        if (err == 0) {
            g_display_callback_registered = true;
            hypr_log("Registered SkyLight connection notify proc for screen resolution change (100)");
        }
    }
}

static void register_space_callbacks(void) {
    if (g_space_callback_registered) return;
    if (is_safe_mode_active()) return;

    bool registered = false;

    // 1. SkyLight Connection Notifications
    if (g_symbols.RegisterConnectionNotifyProc && g_symbols.MainConnectionID) {
        CGSConnectionID cid = g_symbols.MainConnectionID();

        // 1401: CGSWorkspaceChangedEvent
        CGError e1 = g_symbols.RegisterConnectionNotifyProc(cid, on_connection_notify, 1401, NULL);
        // 106: CGSClientEnterFullscreen
        CGError e2 = g_symbols.RegisterConnectionNotifyProc(cid, on_connection_notify, 106, NULL);
        // 107: CGSClientExitFullscreen
        CGError e3 = g_symbols.RegisterConnectionNotifyProc(cid, on_connection_notify, 107, NULL);

        if (e1 == 0 || e2 == 0 || e3 == 0) {
            registered = true;
            hypr_log("Registered SkyLight connection notify procs (1401=%d, 106=%d, 107=%d)", e1, e2, e3);
        }
    }

    /* RegisterNotifyProc (SLSRegisterNotifyProc) triggers an internal
     * assertion inside WindowServer even on the main thread.
     * RegisterConnectionNotifyProc above already covers event 1401,
     * so this global variant is unnecessary. */

    // 2. Darwin Notification Center for space changes
    CFNotificationCenterRef darwin_center = CFNotificationCenterGetDarwinNotifyCenter();
    if (darwin_center) {
        CFNotificationCenterAddObserver(
            darwin_center,
            NULL,
            on_darwin_space_notification,
            CFSTR("com.apple.spaces.activeSpaceDidChange"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        registered = true;
        hypr_log("Registered Darwin notification observer for com.apple.spaces.activeSpaceDidChange");
    }

    // 3. Distributed Notification Center for space changes
    CFNotificationCenterRef dist_center = CFNotificationCenterGetDistributedCenter();
    if (dist_center) {
        CFNotificationCenterAddObserver(
            dist_center,
            NULL,
            on_distributed_space_notification,
            CFSTR("com.apple.spaces.activeSpaceDidChange"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        registered = true;
        hypr_log("Registered Distributed notification observer for com.apple.spaces.activeSpaceDidChange");
    }

    g_space_callback_registered = registered;
}

/* ---- Native Menu Bar Suppression ----------------------------------------- */

static bool is_menubar_wid(uint32_t wid) {
    if (wid == 0) return false;
    uint32_t exempt = atomic_load_explicit(&g_exempt_bar_wid, memory_order_relaxed);
    if (exempt != 0 && wid == exempt) return false;
    if (is_border_wid(wid)) return false;

    size_t supp_count = atomic_load_explicit(&g_suppressed_menubar_count, memory_order_acquire);
    if (supp_count > 0) {
        os_unfair_lock_lock(&g_menubar_lock);
        size_t count = g_suppressed_menubar_count;
        for (size_t i = 0; i < count; i++) {
            if (g_suppressed_menubar_wids[i] == wid) {
                os_unfair_lock_unlock(&g_menubar_lock);
                return true;
            }
        }
        os_unfair_lock_unlock(&g_menubar_lock);
    }

    int32_t level = 0;
    CGSConnectionID conn = _CGSDefaultConnection();
    if (CGSGetWindowLevel(conn, wid, &level) == 0 && level == kCGMenuBarWindowLevel) {
        return true;
    }
    return false;
}

static void apply_menubar_suppression(bool suppress, uint32_t exempt_wid, const uint32_t *target_wids, size_t count) {
    CGSConnectionID conn = _CGSDefaultConnection();
    if (!conn && g_symbols.MainConnectionID) {
        conn = g_symbols.MainConnectionID();
    }

    if (suppress) {
        if (g_symbols.TransactionCreate && g_symbols.TransactionSetMenuBarOverrideMaximumReveal) {
            void *tx = g_symbols.TransactionCreate(conn);
            if (tx) {
                g_symbols.TransactionSetMenuBarOverrideMaximumReveal(tx, 0.0);
                if (g_symbols.TransactionCommit) {
                    g_symbols.TransactionCommit(tx, 0);
                }
                CFRelease(tx);
            }
        }
        if (g_symbols.SetMenuBarSystemOverrideAlpha) {
            g_symbols.SetMenuBarSystemOverrideAlpha(conn, 0, 0.0f);
        }
        if (g_symbols.InterruptMenuBarReveal) {
            g_symbols.InterruptMenuBarReveal(conn, 0);
        }

        os_unfair_lock_lock(&g_menubar_lock);
        atomic_store_explicit(&g_exempt_bar_wid, exempt_wid, memory_order_release);

        // 1. Ingest explicit target window IDs (e.g. from orchestrator)
        if (target_wids && count > 0) {
            size_t limit = count > 32 ? 32 : count;
            for (size_t i = 0; i < limit && g_suppressed_menubar_count < 32; i++) {
                uint32_t wid = target_wids[i];
                if (wid == 0 || is_border_wid(wid) || (g_exempt_bar_wid != 0 && wid == g_exempt_bar_wid)) continue;

                bool already_tracked = false;
                for (size_t j = 0; j < g_suppressed_menubar_count; j++) {
                    if (g_suppressed_menubar_wids[j] == wid) {
                        already_tracked = true;
                        break;
                    }
                }
                if (already_tracked) continue;

                int32_t orig_level = 24;
                if (CGSGetWindowLevel(conn, wid, &orig_level) != 0) {
                    orig_level = 24;
                }
                g_suppressed_menubar_wids[g_suppressed_menubar_count] = wid;
                g_suppressed_menubar_orig_levels[g_suppressed_menubar_count] = orig_level;
                g_suppressed_menubar_count++;
            }
        }

        // 2. Also query SLSGetWindowList for any window at level kCGMenuBarWindowLevel (24)
        if (g_symbols.GetWindowList) {
            uint32_t wids[256];
            int32_t actual = 0;
            CGError err = g_symbols.GetWindowList(conn, 0, 256, wids, &actual);
            if (err == 0 && actual > 0) {
                for (int32_t i = 0; i < actual && g_suppressed_menubar_count < 32; i++) {
                    uint32_t wid = wids[i];
                    if (wid == 0 || is_border_wid(wid) || (g_exempt_bar_wid != 0 && wid == g_exempt_bar_wid)) continue;

                    bool already_tracked = false;
                    for (size_t j = 0; j < g_suppressed_menubar_count; j++) {
                        if (g_suppressed_menubar_wids[j] == wid) {
                            already_tracked = true;
                            break;
                        }
                    }
                    if (already_tracked) continue;

                    int32_t level = 0;
                    if (CGSGetWindowLevel(conn, wid, &level) == 0 && level == kCGMenuBarWindowLevel) {
                        g_suppressed_menubar_wids[g_suppressed_menubar_count] = wid;
                        g_suppressed_menubar_orig_levels[g_suppressed_menubar_count] = level;
                        g_suppressed_menubar_count++;
                    }
                }
            }
        }

        // 3. For each targeted window ID: order out, alpha 0.0f, demote level to -100
        for (size_t i = 0; i < g_suppressed_menubar_count; i++) {
            uint32_t wid = g_suppressed_menubar_wids[i];
            CGSOrderWindow(conn, wid, 0 /* kCGSOrderOut */, 0);
            if (g_symbols.SetWindowAlpha) {
                g_symbols.SetWindowAlpha(conn, wid, 0.0f);
            }
            if (g_symbols.SetWindowLevel) {
                g_symbols.SetWindowLevel(conn, wid, -100);
            }
            hypr_log("Evicted menubar wid=%u to level -100 alpha 0.0", wid);
        }

        atomic_store_explicit(&g_menubar_suppressed, true, memory_order_release);
        os_unfair_lock_unlock(&g_menubar_lock);

        hypr_log("apply_menubar_suppression(true): Menu bar completely suppressed (%zu windows evicted, exempt_wid=%u)", g_suppressed_menubar_count, g_exempt_bar_wid);
    } else {
        os_unfair_lock_lock(&g_menubar_lock);

        // Fallback: If no tracked windows in g_suppressed_menubar_wids but target_wids provided, restore target_wids
        if (g_suppressed_menubar_count == 0 && target_wids && count > 0) {
            size_t limit = count > 32 ? 32 : count;
            for (size_t i = 0; i < limit; i++) {
                uint32_t wid = target_wids[i];
                if (wid == 0) continue;
                if (g_symbols.SetWindowLevel) {
                    g_symbols.SetWindowLevel(conn, wid, 24);
                }
                if (g_symbols.SetWindowAlpha) {
                    g_symbols.SetWindowAlpha(conn, wid, 1.0f);
                }
                CGSOrderWindow(conn, wid, 1 /* kCGSOrderAbove */, 0);
                hypr_log("Restored menubar wid=%u to level 24 alpha 1.0 (from target_wids fallback)", wid);
            }
        } else {
            // Restore each window in g_suppressed_menubar_wids
            for (size_t i = 0; i < g_suppressed_menubar_count; i++) {
                uint32_t wid = g_suppressed_menubar_wids[i];
                int32_t orig_level = g_suppressed_menubar_orig_levels[i] != 0 ? g_suppressed_menubar_orig_levels[i] : 24;
                if (g_symbols.SetWindowLevel) {
                    g_symbols.SetWindowLevel(conn, wid, orig_level);
                }
                if (g_symbols.SetWindowAlpha) {
                    g_symbols.SetWindowAlpha(conn, wid, 1.0f);
                }
                CGSOrderWindow(conn, wid, 1 /* kCGSOrderAbove */, 0);
                hypr_log("Restored menubar wid=%u to level %d alpha 1.0", wid, orig_level);
            }
        }

        g_suppressed_menubar_count = 0;
        memset(g_suppressed_menubar_wids, 0, sizeof(g_suppressed_menubar_wids));
        memset(g_suppressed_menubar_orig_levels, 0, sizeof(g_suppressed_menubar_orig_levels));
        atomic_store_explicit(&g_exempt_bar_wid, 0, memory_order_release);
        atomic_store_explicit(&g_menubar_suppressed, false, memory_order_release);
        os_unfair_lock_unlock(&g_menubar_lock);

        if (g_symbols.TransactionCreate && g_symbols.TransactionSetMenuBarOverrideMaximumReveal) {
            void *tx = g_symbols.TransactionCreate(conn);
            if (tx) {
                g_symbols.TransactionSetMenuBarOverrideMaximumReveal(tx, 1.0);
                if (g_symbols.TransactionCommit) {
                    g_symbols.TransactionCommit(tx, 0);
                }
                CFRelease(tx);
            }
        }
        if (g_symbols.ResetMenuBarSystemOverrideAlphas) {
            g_symbols.ResetMenuBarSystemOverrideAlphas(conn);
        }
        hypr_log("apply_menubar_suppression(false): Menu bar reveal restored");
    }
}

/* ---- SkyLight SLS Compositor Primitives Interposition -------------------- */

static CGError my_SLSOrderWindow(CGSConnectionID cid, uint32_t wid, int op, uint32_t rel) {
    if (atomic_load_explicit(&g_menubar_suppressed, memory_order_relaxed)) {
        if (is_menubar_wid(wid)) {
            if (op != 0) {
                hypr_log("my_SLSOrderWindow: blocked menubar wid=%u order=%d -> forced to kCGSOrderOut", wid, op);
                op = 0; // Force kCGSOrderOut
            }
        }
    }
    fn_CGSOrderWindow orig = g_orig_SLSOrderWindow ? g_orig_SLSOrderWindow : g_symbols.OrderWindow;
    return orig ? orig(cid, wid, op, rel) : -1;
}

static CGError my_SLSMoveWindow(CGSConnectionID cid, uint32_t wid, const CGPoint *point) {
    const CGPoint *target_point = point;
    CGPoint clamped;
    if (atomic_load_explicit(&g_menubar_suppressed, memory_order_relaxed)) {
        if (is_menubar_wid(wid)) {
            if (point && point->y >= -30.0) {
                clamped = *point;
                clamped.y = -200.0;
                target_point = &clamped;
                hypr_log("my_SLSMoveWindow: clamped menubar wid=%u to offscreen y=-200", wid);
            }
        }
    }
    fn_SLSMoveWindow orig = g_orig_SLSMoveWindow ? g_orig_SLSMoveWindow : g_symbols.MoveWindow;
    return orig ? orig(cid, wid, target_point) : -1;
}

static CGSError my_SLSSetWindowAlpha(CGSConnectionID cid, uint32_t wid, float alpha) {
    if (atomic_load_explicit(&g_menubar_suppressed, memory_order_relaxed)) {
        if (is_menubar_wid(wid)) {
            alpha = 0.0f;
        }
    }
    if (g_symbols.SetWindowAlpha) {
        return g_symbols.SetWindowAlpha(cid, wid, alpha);
    }
    if (g_orig_SLSSetWindowAlpha) {
        return g_orig_SLSSetWindowAlpha(cid, wid, alpha);
    }
    return 0;
}

static CGError my_SLSNewWindow(CGSConnectionID cid, int type, float x, float y, void *shape, uint32_t *outWid) {
    CGError err = g_orig_SLSNewWindow ? g_orig_SLSNewWindow(cid, type, x, y, shape, outWid) : -1;
    if (g_creating_border_overlay) {
        return err;
    }
    if (err == 0 && outWid && *outWid != 0) {
        uint32_t wid = *outWid;
        if (is_border_wid(wid)) {
            return err;
        }
        if (atomic_load_explicit(&g_menubar_suppressed, memory_order_relaxed)) {
            if (is_menubar_wid(wid)) {
                if (g_symbols.SetWindowAlpha) {
                    g_symbols.SetWindowAlpha(cid, wid, 0.0f);
                }
            }
        }
        apply_global_policy_to_window(cid, wid);
    }
    return err;
}

static CGError my_SLSReleaseWindow(CGSConnectionID cid, uint32_t wid) {
    if (wid != 0 && !is_border_wid(wid)) {
        managed_window_evict(wid);
    }
    fn_CGSReleaseWindow orig = g_orig_SLSReleaseWindow ? g_orig_SLSReleaseWindow : g_symbols.ReleaseWindow;
    return orig ? orig(cid, wid) : 0;
}

static void rebind_section(intptr_t slide, const struct section_64 *sect,
                           const uint32_t *indirect_symtab, const struct nlist_64 *symtab,
                           const char *strtab, uint32_t strsize, uint32_t nsyms) {
    const uint32_t *indirect_symbol_indices = indirect_symtab + sect->reserved1;
    void **indirect_symbol_bindings = (void **)(slide + sect->addr);
    size_t count = sect->size / sizeof(void *);
    bool is_auth_section = (strcmp(sect->sectname, "__auth_got") == 0 || strcmp(sect->sectname, "__auth_ptr") == 0);

    for (size_t i = 0; i < count; i++) {
        uint32_t symtab_index = indirect_symbol_indices[i];
        if (symtab_index == INDIRECT_SYMBOL_ABS || symtab_index == INDIRECT_SYMBOL_LOCAL) continue;
        if (symtab_index >= nsyms) continue;

        uint32_t strx = symtab[symtab_index].n_un.n_strx;
        if (!strx || strx >= strsize) continue;

        const char *name = strtab + strx;
        void *replacement = NULL;
        if (strcmp(name, "_SLSNewWindow") == 0 || strcmp(name, "_CGSNewWindow") == 0) {
            replacement = (void *)my_SLSNewWindow;
        } else if (strcmp(name, "_SLSOrderWindow") == 0 || strcmp(name, "_CGSOrderWindow") == 0) {
            replacement = (void *)my_SLSOrderWindow;
        } else if (strcmp(name, "_SLSMoveWindow") == 0 || strcmp(name, "_CGSMoveWindow") == 0) {
            replacement = (void *)my_SLSMoveWindow;
        } else if (strcmp(name, "_SLSSetWindowAlpha") == 0 || strcmp(name, "_CGSSetWindowAlpha") == 0) {
            replacement = (void *)my_SLSSetWindowAlpha;
        } else if (strcmp(name, "_SLSReleaseWindow") == 0 || strcmp(name, "_CGSReleaseWindow") == 0) {
            replacement = (void *)my_SLSReleaseWindow;
        }

        if (replacement) {
            kern_return_t kr = vm_protect(mach_task_self(),
                                          (vm_address_t)&indirect_symbol_bindings[i],
                                          sizeof(void *),
                                          FALSE,
                                          VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
            if (kr != KERN_SUCCESS) {
                hypr_log("vm_protect failed on binding %p for %s: kr=%d", &indirect_symbol_bindings[i], name, kr);
                continue;
            }
#if __has_feature(ptrauth_calls)
            void *raw_target = ptrauth_strip(replacement, ptrauth_key_function_pointer);
            if (is_auth_section) {
                void *target = ptrauth_sign_unauthenticated(raw_target, ptrauth_key_asia, (uintptr_t)&indirect_symbol_bindings[i]);
                indirect_symbol_bindings[i] = target;
            } else {
                indirect_symbol_bindings[i] = raw_target;
            }
#else
            indirect_symbol_bindings[i] = replacement;
#endif
            hypr_log("Runtime rebind succeeded for %s at %p", name, &indirect_symbol_bindings[i]);
        }
    }
}

static void rebind_image_symbols(const struct mach_header *mh, intptr_t slide) {
    extern struct mach_header __dso_handle;
    if (mh == &__dso_handle) return;

    const struct mach_header_64 *header = (const struct mach_header_64 *)mh;
    if (!header || header->magic != MH_MAGIC_64) return;
    if (header->flags & 0x80000000) return;

    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtab_cmd = NULL;
    const struct dysymtab_command *dysymtab_cmd = NULL;

    uintptr_t cur = (uintptr_t)header + sizeof(struct mach_header_64);
    for (uint32_t j = 0; j < header->ncmds; j++) {
        const struct load_command *lc = (const struct load_command *)cur;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__LINKEDIT") == 0) linkedit = seg;
        } else if (lc->cmd == LC_SYMTAB) {
            symtab_cmd = (const struct symtab_command *)lc;
        } else if (lc->cmd == LC_DYSYMTAB) {
            dysymtab_cmd = (const struct dysymtab_command *)lc;
        }
        cur += lc->cmdsize;
    }

    if (!linkedit || !symtab_cmd || !dysymtab_cmd) return;

    uintptr_t linkedit_base = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *symtab = (const struct nlist_64 *)(linkedit_base + symtab_cmd->symoff);
    const char *strtab = (const char *)(linkedit_base + symtab_cmd->stroff);
    const uint32_t *indirect_symtab = (const uint32_t *)(linkedit_base + dysymtab_cmd->indirectsymoff);

    cur = (uintptr_t)header + sizeof(struct mach_header_64);
    for (uint32_t j = 0; j < header->ncmds; j++) {
        const struct load_command *lc = (const struct load_command *)cur;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__DATA") == 0 ||
                strcmp(seg->segname, "__DATA_CONST") == 0 ||
                strcmp(seg->segname, "__AUTH_CONST") == 0) {
                const struct section_64 *sect = (const struct section_64 *)(cur + sizeof(struct segment_command_64));
                for (uint32_t k = 0; k < seg->nsects; k++) {
                    uint8_t type = sect[k].flags & SECTION_TYPE;
                    if (type == S_LAZY_SYMBOL_POINTERS ||
                        type == S_NON_LAZY_SYMBOL_POINTERS ||
                        strcmp(sect[k].sectname, "__auth_got") == 0 ||
                        strcmp(sect[k].sectname, "__got") == 0) {
                        rebind_section(slide, &sect[k], indirect_symtab, symtab, strtab, symtab_cmd->strsize, symtab_cmd->nsyms);
                    }
                }
            }
        }
        cur += lc->cmdsize;
    }
}

static void on_dyld_image_added(const struct mach_header *mh, intptr_t vmaddr_slide) {
    rebind_image_symbols(mh, vmaddr_slide);
}

static void install_interposition(void) {
    if (!g_orig_SLSNewWindow) {
        void *sym = safe_resolve_symbol("SLSNewWindow");
        if (!sym) sym = safe_resolve_symbol("CGSNewWindow");
        g_orig_SLSNewWindow = (fn_SLSNewWindow)sym;
    }
    if (!g_orig_SLSOrderWindow) {
        void *sym = safe_resolve_symbol("SLSOrderWindow");
        if (!sym) sym = safe_resolve_symbol("CGSOrderWindow");
        g_orig_SLSOrderWindow = (fn_CGSOrderWindow)sym;
    }
    if (!g_orig_SLSMoveWindow) {
        void *sym = safe_resolve_symbol("SLSMoveWindow");
        if (!sym) sym = safe_resolve_symbol("CGSMoveWindow");
        g_orig_SLSMoveWindow = (fn_SLSMoveWindow)sym;
    }
    if (!g_orig_SLSSetWindowAlpha) {
        void *sym = safe_resolve_symbol("SLSSetWindowAlpha");
        if (!sym) sym = safe_resolve_symbol("CGSSetWindowAlpha");
        g_orig_SLSSetWindowAlpha = (fn_SLSSetWindowAlpha)sym;
    }
    if (!g_orig_SLSReleaseWindow) {
        void *sym = safe_resolve_symbol("SLSReleaseWindow");
        if (!sym) sym = safe_resolve_symbol("CGSReleaseWindow");
        g_orig_SLSReleaseWindow = (fn_CGSReleaseWindow)sym;
    }

    struct dyld_interpose_tuple {
        const void *replacement;
        const void *replacee;
    };
    typedef void (*fn_dyld_dynamic_interpose)(const struct mach_header *mh, const struct dyld_interpose_tuple tuples[], size_t count);
    fn_dyld_dynamic_interpose dyld_interpose = (fn_dyld_dynamic_interpose)safe_resolve_symbol("dyld_dynamic_interpose");
    if (dyld_interpose) {
        extern struct mach_header __dso_handle;
        struct dyld_interpose_tuple t[8];
        size_t count = 0;
        if (g_orig_SLSNewWindow) {
            t[count++] = (struct dyld_interpose_tuple){ (const void *)my_SLSNewWindow, (const void *)g_orig_SLSNewWindow };
        }
        if (g_orig_SLSOrderWindow) {
            t[count++] = (struct dyld_interpose_tuple){ (const void *)my_SLSOrderWindow, (const void *)g_orig_SLSOrderWindow };
        }
        if (g_orig_SLSMoveWindow) {
            t[count++] = (struct dyld_interpose_tuple){ (const void *)my_SLSMoveWindow, (const void *)g_orig_SLSMoveWindow };
        }
        if (g_orig_SLSSetWindowAlpha) {
            t[count++] = (struct dyld_interpose_tuple){ (const void *)my_SLSSetWindowAlpha, (const void *)g_orig_SLSSetWindowAlpha };
        }
        if (g_orig_SLSReleaseWindow) {
            t[count++] = (struct dyld_interpose_tuple){ (const void *)my_SLSReleaseWindow, (const void *)g_orig_SLSReleaseWindow };
        }
        if (count > 0) {
            dyld_interpose(&__dso_handle, t, count);
            hypr_log("Interposition: dyld_dynamic_interpose invoked for %zu symbols", count);
        }
    }

    uint32_t image_count = _dyld_image_count();
    for (uint32_t i = 0; i < image_count; i++) {
        const struct mach_header *mh = _dyld_get_image_header(i);
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        rebind_image_symbols(mh, slide);
    }

    _dyld_register_func_for_add_image(on_dyld_image_added);
    hypr_log("Interposition: window creation, release, and menubar suppression hooks registered (origNew=%p, origOrder=%p, origMove=%p, origAlpha=%p, origRel=%p)",
             (void *)g_orig_SLSNewWindow, (void *)g_orig_SLSOrderWindow, (void *)g_orig_SLSMoveWindow, (void *)g_orig_SLSSetWindowAlpha, (void *)g_orig_SLSReleaseWindow);
}

/* ---- Symbol Resolution --------------------------------------------------- */

static void *safe_resolve_symbol(const char *name) {
    return dlsym(RTLD_DEFAULT, name);
}

static void *safe_resolve_variants(const char *category, const char * const *variants, size_t count, const char **out_name) {
    if (out_name) *out_name = NULL;
    for (size_t i = 0; i < count; i++) {
        void *sym = safe_resolve_symbol(variants[i]);
        if (sym) {
            hypr_log("Symbol resolved: [%s] -> %s (%p)", category, variants[i], sym);
            if (out_name) *out_name = variants[i];
            return sym;
        } else {
            hypr_log("Symbol variant not found: %s for [%s]", variants[i], category);
        }
    }
    hypr_log("Symbol failed: [%s] (none of %zu variants resolved)", category, count);
    return NULL;
}

/* ---- Internal State Probing & Server Authority (Tasks 3.2, 3.3) ----------- */

static void probe_internal_state(void) {
    if (!g_symbols.MainConnectionID) {
        hypr_log("Probe: MainConnectionID unresolved, skipping state probe");
        return;
    }
    CGSConnectionID cid = g_symbols.MainConnectionID();
    hypr_log("Probe: Server CGSConnectionID = %d (0x%x)", cid, (uint32_t)cid);
    if (g_symbols.GetWindowCount) {
        int32_t count = 0;
        CGError err = g_symbols.GetWindowCount(cid, 0, &count);
        hypr_log("Probe: SLSGetWindowCount(cid=%d, 0, &count) -> err=%d, count=%d", cid, err, count);
    } else {
        hypr_log("Probe: SLSGetWindowCount unresolved");
    }
}

static void validate_server_authority(void) {
    if (!g_symbols.MainConnectionID) {
        hypr_log("Validate authority: MainConnectionID unresolved");
        return;
    }
    CGSConnectionID cid = g_symbols.MainConnectionID();
    if (g_symbols.GetWindowList && g_symbols.GetWindowTags) {
        uint32_t wids[16];
        int32_t actual = 0;
        CGError list_err = g_symbols.GetWindowList(cid, 0, 16, wids, &actual);
        if (list_err == 0 && actual > 0) {
            uint32_t tags[2] = {0, 0};
            CGError tag_err = g_symbols.GetWindowTags(cid, wids[0], tags, 64);
            hypr_log("Validate authority: wid=%u current tags=[0x%08x, 0x%08x] (err=%d)",
                     wids[0], tags[0], tags[1], tag_err);
        } else {
            hypr_log("Validate authority: SLSGetWindowList returned err=%d, actual=%d",
                     list_err, actual);
        }
    } else {
        hypr_log("Validate authority: GetWindowList or GetWindowTags unresolved");
    }
    if (g_symbols.SetWindowProperty) {
        hypr_log("Validate authority: SLSSetWindowProperty is available for server properties");
    }
}

static void resolve_symbols_and_probe(void) {
    dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL);
    dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_GLOBAL);


    static const char * const v_main_conn[] = { "SLSMainConnectionID", "CGSMainConnectionID" };
    g_SLSMainConnectionID = (fn_SLSMainConnectionID)safe_resolve_variants("SLSMainConnectionID", v_main_conn, 2, NULL);
    g_symbols.MainConnectionID = g_SLSMainConnectionID;

    static const char * const v_win_count[] = { "SLSGetWindowCount", "CGSGetWindowCount" };
    g_SLSGetWindowCount = (fn_SLSGetWindowCount)safe_resolve_variants("SLSGetWindowCount", v_win_count, 2, NULL);
    g_symbols.GetWindowCount = g_SLSGetWindowCount;

    static const char * const v_win_list[] = { "SLSGetWindowList", "CGSGetWindowList" };
    g_SLSGetWindowList = (fn_SLSGetWindowList)safe_resolve_variants("SLSGetWindowList", v_win_list, 2, NULL);
    g_symbols.GetWindowList = g_SLSGetWindowList;

    static const char * const v_set_prop[] = { "SLSSetWindowProperty", "CGSSetWindowProperty" };
    g_SLSSetWindowProperty = (fn_SLSSetWindowProperty)safe_resolve_variants("SLSSetWindowProperty", v_set_prop, 2, NULL);
    g_symbols.SetWindowProperty = g_SLSSetWindowProperty;

    static const char * const v_corner[] = {
        "SLSSetWindowCornerMask", "CGSSetWindowCornerMask",
        "SLSWindowSetCornerRadius", "CGSSetWindowCornerRadius", "CGSWindowSetCornerRadius",
        "SLSSetWindowCornerRadius"
    };
    g_SLSSetWindowCornerRadius = safe_resolve_variants("WindowCornerRadius", v_corner, sizeof(v_corner)/sizeof(v_corner[0]), &g_corner_sym_name);
    g_symbols.SetWindowCornerRadius = g_SLSSetWindowCornerRadius;
    g_symbols.CornerRadiusSymbolName = g_corner_sym_name;

    static const char * const v_shadow[] = {
        "SLSSetWindowShadowParameters", "CGSSetWindowShadowParameters",
        "SLSWindowSetShadowProperties", "CGSWindowSetShadowProperties", "SLSSetWindowShadowProperties", "SLSWindowSetShadowParameters"
    };
    g_SLSSetWindowShadowProperties = safe_resolve_variants("WindowShadowProperties", v_shadow, sizeof(v_shadow)/sizeof(v_shadow[0]), &g_shadow_sym_name);
    g_symbols.SetWindowShadowProperties = g_SLSSetWindowShadowProperties;
    g_symbols.ShadowPropertiesSymbolName = g_shadow_sym_name;

    static const char * const v_move[] = { "SLSMoveWindow", "CGSMoveWindow" };
    g_SLSMoveWindow = (fn_SLSMoveWindow)safe_resolve_variants("MoveWindow", v_move, 2, NULL);
    g_symbols.MoveWindow = g_SLSMoveWindow;

    static const char * const v_flush[] = { "SLSFlushSurface", "CGSFlushSurface" };
    g_SLSFlushSurface = (fn_SLSFlushSurface)safe_resolve_variants("FlushSurface", v_flush, 2, NULL);
    g_symbols.FlushSurface = g_SLSFlushSurface;

    static const char * const v_bounds[] = { "SLSGetWindowBounds", "CGSGetWindowBounds" };
    g_SLSGetWindowBounds = (fn_SLSGetWindowBounds)safe_resolve_variants("GetWindowBounds", v_bounds, 2, NULL);
    g_symbols.GetWindowBounds = g_SLSGetWindowBounds;

    static const char * const v_new_win[] = { "SLSNewWindow", "CGSNewWindow" };
    g_orig_SLSNewWindow = (fn_SLSNewWindow)safe_resolve_variants("NewWindow", v_new_win, 2, NULL);
    g_symbols.NewWindow = g_orig_SLSNewWindow;

    static const char * const v_set_tags[] = { "SLSSetWindowTags", "CGSSetWindowTags" };
    g_SLSSetWindowTags = (fn_SLSSetWindowTags)safe_resolve_variants("SetWindowTags", v_set_tags, 2, NULL);
    g_symbols.SetWindowTags = g_SLSSetWindowTags;

    static const char * const v_clear_tags[] = { "SLSClearWindowTags", "CGSClearWindowTags" };
    g_SLSClearWindowTags = (fn_SLSClearWindowTags)safe_resolve_variants("ClearWindowTags", v_clear_tags, 2, NULL);
    g_symbols.ClearWindowTags = g_SLSClearWindowTags;

    static const char * const v_get_tags[] = { "SLSGetWindowTags", "CGSGetWindowTags" };
    g_SLSGetWindowTags = (fn_SLSGetWindowTags)safe_resolve_variants("GetWindowTags", v_get_tags, 2, NULL);
    g_symbols.GetWindowTags = g_SLSGetWindowTags;

    // Display APIs (Task 4.9)
    static const char * const v_reg_disp[] = {
        "CGDisplayRegisterReconfigurationCallback", "SLSDisplayRegisterReconfigurationCallback"
    };
    g_symbols.DisplayRegisterReconfigurationCallback =
        (fn_CGDisplayRegisterReconfigurationCallback)safe_resolve_variants("DisplayRegisterReconfigurationCallback", v_reg_disp, 2, NULL);

    static const char * const v_rem_disp[] = {
        "CGDisplayRemoveReconfigurationCallback", "SLSDisplayRemoveReconfigurationCallback"
    };
    g_symbols.DisplayRemoveReconfigurationCallback =
        (fn_CGDisplayRemoveReconfigurationCallback)safe_resolve_variants("DisplayRemoveReconfigurationCallback", v_rem_disp, 2, NULL);

    static const char * const v_act_disp[] = {
        "CGGetActiveDisplayList", "SLSGetActiveDisplayList", "SLSGetDisplayList"
    };
    g_symbols.GetActiveDisplayList =
        (fn_CGGetActiveDisplayList)safe_resolve_variants("GetActiveDisplayList", v_act_disp, 3, NULL);

    static const char * const v_disp_bounds[] = {
        "CGDisplayBounds", "SLSGetDisplayBounds"
    };
    g_symbols.DisplayBounds =
        (fn_CGDisplayBounds)safe_resolve_variants("DisplayBounds", v_disp_bounds, 2, NULL);

    static const char * const v_copy_mode[] = {
        "CGDisplayCopyDisplayMode"
    };
    g_symbols.DisplayCopyDisplayMode =
        (fn_CGDisplayCopyDisplayMode)safe_resolve_variants("DisplayCopyDisplayMode", v_copy_mode, 1, NULL);

    static const char * const v_get_refresh[] = {
        "CGDisplayModeGetRefreshRate", "SLSDisplayGetRefreshRate", "SLSGetDisplayModeMinRefreshRate"
    };
    g_symbols.DisplayModeGetRefreshRate =
        (fn_CGDisplayModeGetRefreshRate)safe_resolve_variants("DisplayModeGetRefreshRate", v_get_refresh, 3, NULL);

    static const char * const v_rel_mode[] = {
        "CGDisplayModeRelease"
    };
    g_symbols.DisplayModeRelease =
        (fn_CGDisplayModeRelease)safe_resolve_variants("DisplayModeRelease", v_rel_mode, 1, NULL);

    static const char * const v_main_disp[] = {
        "CGMainDisplayID", "SLSMainDisplayID"
    };
    g_symbols.MainDisplayID =
        (fn_CGMainDisplayID)safe_resolve_variants("MainDisplayID", v_main_disp, 2, NULL);

    // Space & Notification APIs (Task 4.10)
    static const char * const v_act_space[] = {
        "SLSGetActiveSpace", "CGSGetActiveSpace"
    };
    g_symbols.GetActiveSpace =
        (fn_SLSGetActiveSpace)safe_resolve_variants("GetActiveSpace", v_act_space, 2, NULL);

    static const char * const v_space_type[] = {
        "SLSSpaceGetType", "CGSSpaceGetType"
    };
    g_symbols.SpaceGetType =
        (fn_SLSSpaceGetType)safe_resolve_variants("SpaceGetType", v_space_type, 2, NULL);

    static const char * const v_disp_spaces[] = {
        "SLSCopyManagedDisplaySpaces", "CGSCopyManagedDisplaySpaces"
    };
    g_symbols.CopyManagedDisplaySpaces =
        (fn_SLSCopyManagedDisplaySpaces)safe_resolve_variants("CopyManagedDisplaySpaces", v_disp_spaces, 2, NULL);

    static const char * const v_reg_conn_notify[] = {
        "SLSRegisterConnectionNotifyProc", "CGSRegisterConnectionNotifyProc"
    };
    g_symbols.RegisterConnectionNotifyProc =
        (fn_CGSRegisterConnectionNotifyProc)safe_resolve_variants("RegisterConnectionNotifyProc", v_reg_conn_notify, 2, NULL);

    static const char * const v_reg_notify[] = {
        "SLSRegisterNotifyProc", "CGSRegisterNotifyProc"
    };
    g_symbols.RegisterNotifyProc =
        (fn_CGSRegisterNotifyProc)safe_resolve_variants("RegisterNotifyProc", v_reg_notify, 2, NULL);

    // Border rendering APIs (Task 4.3)
    static const char * const v_new_region[] = { "CGSNewRegionWithRect", "SLSNewRegionWithRect" };
    g_symbols.NewRegionWithRect = (fn_CGSNewRegionWithRect)safe_resolve_variants("NewRegionWithRect", v_new_region, 2, NULL);

    static const char * const v_rel_region[] = { "CGSReleaseRegion", "SLSReleaseRegion" };
    g_symbols.ReleaseRegion = (fn_CGSReleaseRegion)safe_resolve_variants("ReleaseRegion", v_rel_region, 2, NULL);

    static const char * const v_order_win[] = { "SLSOrderWindow", "CGSOrderWindow" };
    g_symbols.OrderWindow = (fn_CGSOrderWindow)safe_resolve_variants("OrderWindow", v_order_win, 2, NULL);

    static const char * const v_get_level[] = { "SLSGetWindowLevel", "CGSGetWindowLevel" };
    g_symbols.GetWindowLevel = (fn_CGSGetWindowLevel)safe_resolve_variants("GetWindowLevel", v_get_level, 2, NULL);

    static const char * const v_set_level[] = { "SLSSetWindowLevel", "CGSSetWindowLevel" };
    g_symbols.SetWindowLevel = (fn_CGSSetWindowLevel)safe_resolve_variants("SetWindowLevel", v_set_level, 2, NULL);

    static const char * const v_rel_win[] = { "SLSReleaseWindow", "CGSReleaseWindow" };
    g_symbols.ReleaseWindow = (fn_CGSReleaseWindow)safe_resolve_variants("ReleaseWindow", v_rel_win, 2, NULL);

    static const char * const v_win_ctx[] = { "CGWindowContextCreate", "SLSWindowContextCreate", "CGSWindowContextCreate" };
    g_symbols.WindowContextCreate = (fn_CGWindowContextCreate)safe_resolve_variants("WindowContextCreate", v_win_ctx, 3, NULL);

    static const char * const v_def_conn[] = { "_CGSDefaultConnection", "CGSMainConnectionID", "SLSMainConnectionID" };
    g_symbols.DefaultConnection = (fn_CGSDefaultConnection)safe_resolve_variants("DefaultConnection", v_def_conn, 3, NULL);

    static const char * const v_set_rgb[] = { "CGContextSetRGBFillColor" };
    g_symbols.ContextSetRGBFillColor = (fn_CGContextSetRGBFillColor)safe_resolve_variants("ContextSetRGBFillColor", v_set_rgb, 1, NULL);

    static const char * const v_fill_rect[] = { "CGContextFillRect" };
    g_symbols.ContextFillRect = (fn_CGContextFillRect)safe_resolve_variants("ContextFillRect", v_fill_rect, 1, NULL);

    static const char * const v_flush_ctx[] = { "CGContextFlush" };
    g_symbols.ContextFlush = (fn_CGContextFlush)safe_resolve_variants("ContextFlush", v_flush_ctx, 1, NULL);

    static const char * const v_rel_ctx[] = { "CGContextRelease" };
    g_symbols.ContextRelease = (fn_CGContextRelease)safe_resolve_variants("ContextRelease", v_rel_ctx, 1, NULL);

    // Transaction API (macOS 27+)
    g_symbols.TransactionCreate = (fn_SLSTransactionCreate)dlsym(RTLD_DEFAULT, "SLSTransactionCreate");
    if (!g_symbols.TransactionCreate) {
        g_symbols.TransactionCreate = (fn_SLSTransactionCreate)dlsym(RTLD_DEFAULT, "CGSTransactionCreate");
    }
    g_symbols.TransactionCommit = (fn_SLSTransactionCommit)dlsym(RTLD_DEFAULT, "SLSTransactionCommit");
    if (!g_symbols.TransactionCommit) {
        g_symbols.TransactionCommit = (fn_SLSTransactionCommit)dlsym(RTLD_DEFAULT, "CGSTransactionCommit");
    }
    g_symbols.TransactionSetCornerRadius = (fn_SLSTransactionSetWindowCornerRadius)dlsym(RTLD_DEFAULT, "SLSTransactionSetWindowCornerRadius");
    g_symbols.TransactionClearCornerRadius = (fn_SLSTransactionClearWindowCornerRadius)dlsym(RTLD_DEFAULT, "SLSTransactionClearWindowCornerRadius");
    g_symbols.TransactionInvalidateShadow = (fn_SLSTransactionInvalidateWindowShadow)dlsym(RTLD_DEFAULT, "SLSTransactionInvalidateWindowShadow");
    g_symbols.TransactionSetShadowProps = (fn_SLSTransactionSetWindowShadowProperties)dlsym(RTLD_DEFAULT, "SLSTransactionSetWindowShadowProperties");
    g_symbols.TransactionSetWindowTransform = (fn_SLSTransactionSetWindowTransform)dlsym(RTLD_DEFAULT, "SLSTransactionSetWindowTransform");
    if (!g_symbols.TransactionSetWindowTransform) {
        g_symbols.TransactionSetWindowTransform = (fn_SLSTransactionSetWindowTransform)dlsym(RTLD_DEFAULT, "CGSTransactionSetWindowTransform");
    }
    g_symbols.SetWindowTransform = (fn_SLSSetWindowTransform)dlsym(RTLD_DEFAULT, "SLSSetWindowTransform");
    if (!g_symbols.SetWindowTransform) {
        g_symbols.SetWindowTransform = (fn_SLSSetWindowTransform)dlsym(RTLD_DEFAULT, "CGSSetWindowTransform");
    }
    g_symbols.InvalidateWindowShadow = (fn_SLSInvalidateWindowShadow)dlsym(RTLD_DEFAULT, "SLSInvalidateWindowShadow");

    // Menu bar suppression APIs
    g_symbols.TransactionSetMenuBarOverrideMaximumReveal = (fn_SLSTransactionSetMenuBarOverrideMaximumReveal)dlsym(RTLD_DEFAULT, "SLSTransactionSetMenuBarOverrideMaximumReveal");
    if (!g_symbols.TransactionSetMenuBarOverrideMaximumReveal) {
        g_symbols.TransactionSetMenuBarOverrideMaximumReveal = (fn_SLSTransactionSetMenuBarOverrideMaximumReveal)dlsym(RTLD_DEFAULT, "CGSTransactionSetMenuBarOverrideMaximumReveal");
    }
    g_symbols.SetMenuBarSystemOverrideAlpha = (fn_SLSSetMenuBarSystemOverrideAlpha)dlsym(RTLD_DEFAULT, "SLSSetMenuBarSystemOverrideAlpha");
    if (!g_symbols.SetMenuBarSystemOverrideAlpha) {
        g_symbols.SetMenuBarSystemOverrideAlpha = (fn_SLSSetMenuBarSystemOverrideAlpha)dlsym(RTLD_DEFAULT, "CGSSetMenuBarSystemOverrideAlpha");
    }
    g_symbols.ResetMenuBarSystemOverrideAlphas = (fn_SLSResetMenuBarSystemOverrideAlphas)dlsym(RTLD_DEFAULT, "SLSResetMenuBarSystemOverrideAlphas");
    if (!g_symbols.ResetMenuBarSystemOverrideAlphas) {
        g_symbols.ResetMenuBarSystemOverrideAlphas = (fn_SLSResetMenuBarSystemOverrideAlphas)dlsym(RTLD_DEFAULT, "CGSResetMenuBarSystemOverrideAlphas");
    }
    g_symbols.InterruptMenuBarReveal = (fn_SLSInterruptMenuBarReveal)dlsym(RTLD_DEFAULT, "SLSInterruptMenuBarReveal");
    if (!g_symbols.InterruptMenuBarReveal) {
        g_symbols.InterruptMenuBarReveal = (fn_SLSInterruptMenuBarReveal)dlsym(RTLD_DEFAULT, "CGSInterruptMenuBarReveal");
    }
    g_symbols.SetWindowAlpha = (fn_SLSSetWindowAlpha)dlsym(RTLD_DEFAULT, "SLSSetWindowAlpha");
    if (!g_symbols.SetWindowAlpha) {
        g_symbols.SetWindowAlpha = (fn_SLSSetWindowAlpha)dlsym(RTLD_DEFAULT, "CGSSetWindowAlpha");
    }

    hypr_log("Transaction API: Create=%p Commit=%p SetCornerRadius=%p InvalidateShadow=%p",
             (void *)g_symbols.TransactionCreate, (void *)g_symbols.TransactionCommit,
             (void *)g_symbols.TransactionSetCornerRadius, (void *)g_symbols.TransactionInvalidateShadow);
    hypr_log("Workspace Transform API: TxTransform=%p SetTransform=%p",
             (void *)g_symbols.TransactionSetWindowTransform, (void *)g_symbols.SetWindowTransform);
    hypr_log("MenuBar API: MaxReveal=%p SetAlpha=%p ResetAlphas=%p InterruptReveal=%p SetWindowAlpha=%p",
             (void *)g_symbols.TransactionSetMenuBarOverrideMaximumReveal,
             (void *)g_symbols.SetMenuBarSystemOverrideAlpha,
             (void *)g_symbols.ResetMenuBarSystemOverrideAlphas,
             (void *)g_symbols.InterruptMenuBarReveal,
             (void *)g_symbols.SetWindowAlpha);

    g_symbols.resolved = (g_symbols.MainConnectionID != NULL);
    if (!g_symbols.resolved) {
        hypr_log("Warning: Core symbols unresolved; compositor mutations unavailable");
    } else {
        hypr_log("Core symbols resolved successfully");
        probe_internal_state();
        validate_server_authority();
    }
}

static uint8_t *g_shm_base = NULL;

/* ---- Shared Memory Ring Buffer IPC --------------------------------------- */

static int shm_ring_write(uint8_t *ring_base, uint32_t ring_size,
                           const uint32_t *read_pos, uint32_t *write_pos,
                           const void *data, uint32_t len) {
    if (!ring_base || !read_pos || !write_pos || !data || len == 0) return -1;

    uint32_t total_len = (uint32_t)sizeof(uint32_t) + len;
    if (total_len + sizeof(uint32_t) > ring_size) return -1;

    uint32_t rpos = __atomic_load_n(read_pos, __ATOMIC_ACQUIRE);
    uint32_t wpos = __atomic_load_n(write_pos, __ATOMIC_RELAXED);

    if (rpos >= ring_size || wpos >= ring_size) return -1;

    if (wpos >= rpos) {
        // Space to the end of the ring buffer
        if (wpos + total_len < ring_size || (wpos + total_len == ring_size && rpos > 0)) {
            uint32_t msg_len = len;
            memcpy(ring_base + wpos, &msg_len, sizeof(uint32_t));
            memcpy(ring_base + wpos + sizeof(uint32_t), data, len);

            uint32_t next_wpos = wpos + total_len;
            if (next_wpos >= ring_size) next_wpos = 0;
            __atomic_store_n(write_pos, next_wpos, __ATOMIC_RELEASE);
            return 0;
        }

        // Does not fit before ring end; must wrap to offset 0.
        // Check space at offset 0 before rpos.
        if (total_len >= rpos) {
            return -1; // Ring buffer full
        }

        // Write skip marker (msg_len = 0) at current pos
        if (wpos + sizeof(uint32_t) <= ring_size) {
            uint32_t skip = 0;
            memcpy(ring_base + wpos, &skip, sizeof(uint32_t));
        }

        // Write message at offset 0
        uint32_t msg_len = len;
        memcpy(ring_base + 0, &msg_len, sizeof(uint32_t));
        memcpy(ring_base + sizeof(uint32_t), data, len);

        __atomic_store_n(write_pos, total_len, __ATOMIC_RELEASE);
        return 0;
    } else {
        // wpos < rpos: free space is strictly [wpos, rpos)
        if (wpos + total_len >= rpos) {
            return -1; // Ring buffer full
        }

        uint32_t msg_len = len;
        memcpy(ring_base + wpos, &msg_len, sizeof(uint32_t));
        memcpy(ring_base + wpos + sizeof(uint32_t), data, len);

        uint32_t next_wpos = wpos + total_len;
        if (next_wpos >= ring_size) next_wpos = 0;
        __atomic_store_n(write_pos, next_wpos, __ATOMIC_RELEASE);
        return 0;
    }
}

static int shm_ring_read(const uint8_t *ring_base, uint32_t ring_size,
                          uint32_t *read_pos, const uint32_t *write_pos,
                          uint8_t *out_buf, uint32_t *out_len, uint32_t max_len) {
    if (!ring_base || !read_pos || !write_pos || !out_buf || !out_len) return -1;

    uint32_t wpos = __atomic_load_n(write_pos, __ATOMIC_ACQUIRE);
    uint32_t rpos = __atomic_load_n(read_pos, __ATOMIC_RELAXED);

    if (rpos == wpos) {
        return -1; // No data available
    }

    if (rpos >= ring_size || wpos >= ring_size) return -1;

    if (rpos + sizeof(uint32_t) > ring_size) {
        rpos = 0;
        if (rpos == wpos) {
            __atomic_store_n(read_pos, 0, __ATOMIC_RELEASE);
            return -1;
        }
    }

    uint32_t msg_len = 0;
    memcpy(&msg_len, ring_base + rpos, sizeof(uint32_t));

    if (msg_len == 0) {
        rpos = 0;
        if (rpos == wpos) {
            __atomic_store_n(read_pos, 0, __ATOMIC_RELEASE);
            return -1;
        }
        if (rpos + sizeof(uint32_t) > ring_size) return -1;
        memcpy(&msg_len, ring_base + 0, sizeof(uint32_t));
        if (msg_len == 0) return -1;
    }

    if (rpos + sizeof(uint32_t) + msg_len > ring_size) return -1;
    if (msg_len > max_len) return -1;

    memcpy(out_buf, ring_base + rpos + sizeof(uint32_t), msg_len);
    *out_len = msg_len;

    uint32_t next_rpos = rpos + sizeof(uint32_t) + msg_len;
    if (next_rpos >= ring_size) next_rpos = 0;

    __atomic_store_n(read_pos, next_rpos, __ATOMIC_RELEASE);
    return 0;
}

static void shm_send_response(const void *hdr, size_t hdr_len, const void *payload, size_t payload_len) {
    if (!g_shm_base) {
        hypr_log("shm_send_response: g_shm_base is NULL, dropping response");
        return;
    }

    size_t total_len = hdr_len + payload_len;
    uint8_t buf[CLIENT_WRITE_BUF_SIZE];
    if (total_len > sizeof(buf)) {
        hypr_log("shm_send_response: message too large (%zu bytes), dropping", total_len);
        return;
    }

    memcpy(buf, hdr, hdr_len);
    if (payload && payload_len > 0) {
        memcpy(buf + hdr_len, payload, payload_len);
    }

    HyprShmHeader *shm_hdr = (HyprShmHeader *)(void *)g_shm_base;
    uint8_t *rsp_ring_base = g_shm_base + HYPR_SHM_RSP_RING_OFF;

    int res = shm_ring_write(rsp_ring_base, HYPR_RSP_RING_SIZE,
                             (const uint32_t *)(const void *)&shm_hdr->rsp_read_pos,
                             (uint32_t *)(void *)&shm_hdr->rsp_write_pos,
                             buf, (uint32_t)total_len);
    if (res != 0) {
        hypr_log("shm_send_response: response ring buffer write failed (len=%zu)", total_len);
    }
}

static void send_ack(uint32_t seq, uint32_t status, const char *msg) {
    HyprMessageHeader header;
    memset(&header, 0, sizeof(header));
    header.magic = HYPR_MAGIC;
    header.version = HYPR_PROTO_VERSION;
    header.command_id = (status == HYPR_ERR_SUCCESS) ? HYPR_CMD_ACK : HYPR_CMD_ERROR;
    header.sequence = seq;
    header.payload_size = sizeof(HyprPayloadAck);

    HyprPayloadAck ack;
    memset(&ack, 0, sizeof(ack));
    ack.status = status;
    if (msg) snprintf(ack.message, sizeof(ack.message), "%s", msg);

    shm_send_response(&header, sizeof(header), &ack, sizeof(ack));
}

static void send_pong(uint32_t seq) {
    HyprMessageHeader header;
    memset(&header, 0, sizeof(header));
    header.magic = HYPR_MAGIC;
    header.version = HYPR_PROTO_VERSION;
    header.command_id = HYPR_CMD_PONG;
    header.sequence = seq;
    header.payload_size = sizeof(HyprPayloadPong);

    HyprPayloadPong pong;
    memset(&pong, 0, sizeof(pong));
    pong.server_version = (1 << 16);
    os_unfair_lock_lock(&g_state_lock);
    pong.active_windows = (uint32_t)g_managed_window_count;
    os_unfair_lock_unlock(&g_state_lock);

    if (pong.active_windows == 0 && g_symbols.resolved && g_symbols.MainConnectionID && g_symbols.GetWindowCount) {
        int32_t cid = g_symbols.MainConnectionID();
        int32_t count = 0;
        if (g_symbols.GetWindowCount(cid, 0, &count) == 0 && count >= 0) {
            pong.active_windows = (uint32_t)count;
        }
    }

    shm_send_response(&header, sizeof(header), &pong, sizeof(pong));
}

static void dispatch_command(const uint8_t *payload, uint32_t len) {
    if (!payload || len < sizeof(HyprMessageHeader)) {
        return;
    }

    const HyprMessageHeader *hdr = (const HyprMessageHeader *)payload;

    if (hdr->magic != HYPR_MAGIC) {
        hypr_log("dispatch_command: bad magic 0x%08x", hdr->magic);
        send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Bad magic");
        return;
    }
    if (hdr->version != HYPR_PROTO_VERSION) {
        hypr_log("dispatch_command: bad version %u", hdr->version);
        send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Bad version");
        return;
    }
    if (hdr->payload_size > HYPR_MAX_PAYLOAD_SIZE ||
        sizeof(HyprMessageHeader) + hdr->payload_size > len) {
        hypr_log("dispatch_command: bad payload size %u (len=%u)", hdr->payload_size, len);
        send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Payload size error");
        return;
    }

    const uint8_t *cmd_payload = (hdr->payload_size > 0)
                                 ? (payload + sizeof(HyprMessageHeader)) : NULL;


    switch (hdr->command_id) {
        case HYPR_CMD_AUTH: {
            if (hdr->payload_size != sizeof(HyprPayloadAuth)) {
                hypr_log("HYPR_CMD_AUTH bad payload size %u", hdr->payload_size);
                send_ack(hdr->sequence, HYPR_ERR_UNAUTHORIZED, "Unauthorized");
                return;
            }
            const HyprPayloadAuth *auth = (const HyprPayloadAuth *)cmd_payload;
            if (memcmp(auth->token, g_auth_token, sizeof(g_auth_token)) == 0) {
                hypr_log("Client successfully authenticated");
                send_ack(hdr->sequence, HYPR_ERR_SUCCESS, "Authenticated");
            } else {
                hypr_log("Client authentication failed (token mismatch)");
                send_ack(hdr->sequence, HYPR_ERR_UNAUTHORIZED, "Unauthorized");
            }
            break;
        }
        case HYPR_CMD_PING:
            send_pong(hdr->sequence);
            break;
        case HYPR_CMD_SET_CORNER_RADIUS: {
            if (hdr->payload_size != sizeof(HyprPayloadCornerRadius)) {
                send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Bad payload size");
                return;
            }
            HyprPayloadCornerRadius p;
            memcpy(&p, cmd_payload, sizeof(p));
            if (!g_symbols.resolved || !g_symbols.MainConnectionID) {
                hypr_log("SET_CORNER_RADIUS wid=%u: compositor mutations unavailable", hdr->window_id);
                send_ack(hdr->sequence, HYPR_ERR_HOOK_UNAVAIL, "Compositor unavailable");
                return;
            }
            CGSConnectionID cid = g_symbols.MainConnectionID();
            if (!is_window_alive(cid, hdr->window_id)) {
                managed_window_evict(hdr->window_id);
                hypr_log("SET_CORNER_RADIUS wid=%u: invalid or destroyed window", hdr->window_id);
                send_ack(hdr->sequence, HYPR_ERR_INVALID_WID, "Invalid window ID");
                return;
            }
            os_unfair_lock_lock(&g_state_lock);
            HyprManagedWindow *win = managed_window_get_or_create(hdr->window_id);
            if (win) {
                win->corner_radius = p.corner_radius;
            }
            os_unfair_lock_unlock(&g_state_lock);
            set_corner_radius_transaction(cid, hdr->window_id, p.corner_radius);

            invalidate_window(cid, hdr->window_id);
            hypr_log("SET_CORNER_RADIUS wid=%u r=%.2f: OK", hdr->window_id, p.corner_radius);
            send_ack(hdr->sequence, HYPR_ERR_SUCCESS, "OK");
            break;
        }
        case HYPR_CMD_SET_SHADOW_STATE: {
            if (hdr->payload_size != sizeof(HyprPayloadShadow)) {
                send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Bad payload size");
                return;
            }
            HyprPayloadShadow p;
            memcpy(&p, cmd_payload, sizeof(p));
            if (!g_symbols.resolved || !g_symbols.MainConnectionID) {
                hypr_log("SET_SHADOW wid=%u: compositor mutations unavailable", hdr->window_id);
                send_ack(hdr->sequence, HYPR_ERR_HOOK_UNAVAIL, "Compositor unavailable");
                return;
            }
            CGSConnectionID cid = g_symbols.MainConnectionID();
            if (!is_window_alive(cid, hdr->window_id)) {
                managed_window_evict(hdr->window_id);
                hypr_log("SET_SHADOW wid=%u: invalid or destroyed window", hdr->window_id);
                send_ack(hdr->sequence, HYPR_ERR_INVALID_WID, "Invalid window ID");
                return;
            }
            os_unfair_lock_lock(&g_state_lock);
            HyprManagedWindow *win = managed_window_get_or_create(hdr->window_id);
            if (win) {
                win->shadow_enabled = p.shadow_enabled;
            }
            os_unfair_lock_unlock(&g_state_lock);
            uint32_t tags[2] = { 1 << 3, 0 };
            if (p.shadow_enabled == 0) {
                if (g_symbols.SetWindowTags) {
                    CGError err = g_symbols.SetWindowTags(cid, hdr->window_id, tags, 64);
                    hypr_log("SetWindowTags wid=%u tag=0x%x err=%d", hdr->window_id, tags[0], err);
                }
                if (g_symbols.SetWindowShadowProperties) {
                    fn_SLSSetWindowShadowParameters fn = (fn_SLSSetWindowShadowParameters)g_symbols.SetWindowShadowProperties;
                    fn(cid, hdr->window_id, 0.0f, 0.0f, 0, 0);
                }
            } else {
                if (g_symbols.ClearWindowTags) {
                    CGError err = g_symbols.ClearWindowTags(cid, hdr->window_id, tags, 64);
                    hypr_log("ClearWindowTags wid=%u tag=0x%x err=%d", hdr->window_id, tags[0], err);
                }
            }

            invalidate_window(cid, hdr->window_id);
            hypr_log("SET_SHADOW wid=%u en=%u: OK", hdr->window_id, p.shadow_enabled);
            send_ack(hdr->sequence, HYPR_ERR_SUCCESS, "OK");
            break;
        }
        case HYPR_CMD_SET_WINDOW_BORDER: {
            if (hdr->payload_size != sizeof(HyprPayloadBorder)) {
                send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Bad payload size");
                return;
            }
            HyprPayloadBorder p;
            memcpy(&p, cmd_payload, sizeof(p));
            if (!g_symbols.resolved || !g_symbols.MainConnectionID) {
                hypr_log("SET_BORDER wid=%u: compositor mutations unavailable", hdr->window_id);
                send_ack(hdr->sequence, HYPR_ERR_HOOK_UNAVAIL, "Compositor unavailable");
                return;
            }
            CGSConnectionID cid = g_symbols.MainConnectionID();
            if (!is_window_alive(cid, hdr->window_id)) {
                managed_window_evict(hdr->window_id);
                hypr_log("SET_BORDER wid=%u: invalid or destroyed window", hdr->window_id);
                send_ack(hdr->sequence, HYPR_ERR_INVALID_WID, "Invalid window ID");
                return;
            }
            os_unfair_lock_lock(&g_state_lock);
            HyprManagedWindow *win = managed_window_get_or_create(hdr->window_id);
            if (win) {
                win->border_width = p.border_width;
                win->color_active = p.color_active;
                win->color_inactive = p.color_inactive;
            }
            os_unfair_lock_unlock(&g_state_lock);
            create_or_update_border_overlay(_CGSDefaultConnection(), hdr->window_id);

            invalidate_window(cid, hdr->window_id);
            hypr_log("SET_BORDER wid=%u w=%.2f a=0x%08x i=0x%08x",
                     hdr->window_id, p.border_width, p.color_active, p.color_inactive);
            send_ack(hdr->sequence, HYPR_ERR_SUCCESS, "OK");
            break;
        }
        case HYPR_CMD_STRIP_TITLEBAR: {
            if (hdr->payload_size != sizeof(HyprPayloadStripTitlebar)) {
                send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Bad payload size");
                return;
            }
            HyprPayloadStripTitlebar p;
            memcpy(&p, cmd_payload, sizeof(p));
            if (!g_symbols.resolved || !g_symbols.MainConnectionID) {
                hypr_log("STRIP_TITLEBAR wid=%u: compositor mutations unavailable", hdr->window_id);
                send_ack(hdr->sequence, HYPR_ERR_HOOK_UNAVAIL, "Compositor unavailable");
                return;
            }
            CGSConnectionID cid = g_symbols.MainConnectionID();
            if (!is_window_alive(cid, hdr->window_id)) {
                managed_window_evict(hdr->window_id);
                hypr_log("STRIP_TITLEBAR wid=%u: invalid or destroyed window", hdr->window_id);
                send_ack(hdr->sequence, HYPR_ERR_INVALID_WID, "Invalid window ID");
                return;
            }
            os_unfair_lock_lock(&g_state_lock);
            HyprManagedWindow *win = managed_window_get_or_create(hdr->window_id);
            if (win) {
                win->titlebar_stripped = p.strip;
            }
            os_unfair_lock_unlock(&g_state_lock);
            uint32_t tags[2] = { (1 << 9) | (1 << 18), 0 };
            if (p.strip != 0) {
                if (g_symbols.SetWindowTags) {
                    g_symbols.SetWindowTags(cid, hdr->window_id, tags, 64);
                }
            } else {
                if (g_symbols.ClearWindowTags) {
                    g_symbols.ClearWindowTags(cid, hdr->window_id, tags, 64);
                }
            }

            invalidate_window(cid, hdr->window_id);
            hypr_log("STRIP_TITLEBAR wid=%u s=%u: OK", hdr->window_id, p.strip);
            send_ack(hdr->sequence, HYPR_ERR_SUCCESS, "OK");
            break;
        }
        case HYPR_CMD_QUERY_WINDOW: {
            if (!g_symbols.resolved || !g_symbols.MainConnectionID) {
                send_ack(hdr->sequence, HYPR_ERR_HOOK_UNAVAIL, "Compositor unavailable");
                return;
            }
            CGSConnectionID cid = g_symbols.MainConnectionID();
            if (!is_window_alive(cid, hdr->window_id)) {
                managed_window_evict(hdr->window_id);
                send_ack(hdr->sequence, HYPR_ERR_INVALID_WID, "Window not found");
                return;
            }
            os_unfair_lock_lock(&g_state_lock);
            HyprManagedWindow *win = managed_window_find(hdr->window_id);
            if (!win || !win->active) {
                os_unfair_lock_unlock(&g_state_lock);
                send_ack(hdr->sequence, HYPR_ERR_INVALID_WID, "Window not managed");
                return;
            }
            HyprPayloadQueryResponse resp;
            memset(&resp, 0, sizeof(resp));
            resp.corner_radius = win->corner_radius;
            resp.shadow_enabled = win->shadow_enabled;
            resp.titlebar_stripped = win->titlebar_stripped;
            resp.border_color = win->is_focused ? win->color_active : win->color_inactive;
            resp.border_width = win->border_width;
            os_unfair_lock_unlock(&g_state_lock);

            HyprMessageHeader header;
            memset(&header, 0, sizeof(header));
            header.magic = HYPR_MAGIC;
            header.version = HYPR_PROTO_VERSION;
            header.command_id = HYPR_CMD_ACK;
            header.sequence = hdr->sequence;
            header.window_id = hdr->window_id;
            header.payload_size = sizeof(HyprPayloadQueryResponse);
            shm_send_response(&header, sizeof(header), &resp, sizeof(resp));
            break;
        }
        case HYPR_CMD_SET_WINDOW_FOCUS: {
            uint32_t target_wid = hdr->window_id;
            if (hdr->payload_size >= sizeof(uint32_t) && cmd_payload) {
                target_wid = *(const uint32_t *)cmd_payload;
            }
            if (!g_symbols.resolved || !g_symbols.MainConnectionID) {
                send_ack(hdr->sequence, HYPR_ERR_HOOK_UNAVAIL, "Compositor unavailable");
                return;
            }
            CGSConnectionID cid = g_symbols.MainConnectionID();
            uint32_t stack_wids[128];
            uint32_t *wids_to_update = stack_wids;
            size_t update_capacity = sizeof(stack_wids) / sizeof(stack_wids[0]);
            size_t update_count = 0;

            os_unfair_lock_lock(&g_state_lock);
            if (g_managed_window_count > update_capacity) {
                wids_to_update = (uint32_t *)malloc(g_managed_window_count * sizeof(uint32_t));
                if (!wids_to_update) {
                    wids_to_update = stack_wids;
                    update_capacity = sizeof(stack_wids) / sizeof(stack_wids[0]);
                } else {
                    update_capacity = g_managed_window_count;
                }
            }
            size_t scanned_active = 0;
            for (size_t i = 0; i < HYPR_MANAGED_WINDOWS_CAPACITY && scanned_active < g_managed_window_count; i++) {
                if (g_managed_windows[i].active) {
                    scanned_active++;
                    bool was_focused = g_managed_windows[i].is_focused;
                    bool now_focused = (g_managed_windows[i].wid == target_wid);
                    g_managed_windows[i].is_focused = now_focused;
                    if (was_focused != now_focused || (now_focused && g_managed_windows[i].border_wid == 0)) {
                        if (update_count < update_capacity) {
                            wids_to_update[update_count++] = g_managed_windows[i].wid;
                        }
                    }
                }
            }
            os_unfair_lock_unlock(&g_state_lock);

            for (size_t i = 0; i < update_count; i++) {
                create_or_update_border_overlay(_CGSDefaultConnection(), wids_to_update[i]);
            }
            if (wids_to_update != stack_wids) {
                free(wids_to_update);
            }

            if (target_wid != 0) {
                invalidate_window(cid, target_wid);
            }
            hypr_log("SET_WINDOW_FOCUS focused wid=%u: OK", target_wid);
            send_ack(hdr->sequence, HYPR_ERR_SUCCESS, "OK");
            break;
        }
        case HYPR_CMD_SET_GLOBAL_POLICY: {
            if (hdr->payload_size != sizeof(HyprPayloadGlobalPolicy)) {
                send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Bad payload size");
                return;
            }
            HyprPayloadGlobalPolicy p;
            memcpy(&p, cmd_payload, sizeof(p));
            os_unfair_lock_lock(&g_state_lock);
            g_global_policy.auto_square_corners = p.auto_square_corners;
            g_global_policy.auto_strip_shadow = p.auto_strip_shadow;
            g_global_policy.auto_strip_titlebar = p.auto_strip_titlebar;
            g_global_policy.auto_set_border = p.auto_set_border;
            g_global_policy.border_width = p.border_width;
            g_global_policy.border_color_active = p.border_color_active;
            g_global_policy.border_color_inactive = p.border_color_inactive;
            os_unfair_lock_unlock(&g_state_lock);

            hypr_log("SET_GLOBAL_POLICY square=%u shadow=%u titlebar=%u border=%u (w=%.1f act=0x%08x inact=0x%08x): OK",
                     p.auto_square_corners, p.auto_strip_shadow, p.auto_strip_titlebar, p.auto_set_border,
                     p.border_width, p.border_color_active, p.border_color_inactive);
            send_ack(hdr->sequence, HYPR_ERR_SUCCESS, "OK");
            break;
        }
        case HYPR_CMD_SET_MENUBAR_SUPPRESSION: {
            if (hdr->payload_size < 1) {
                send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Bad payload size");
                return;
            }
            uint32_t suppress = 0;
            uint32_t exempt_wid = 0;
            uint32_t count = 0;
            const uint32_t *wids = NULL;

            if (hdr->payload_size == 1) {
                suppress = ((const uint8_t *)cmd_payload)[0] != 0 ? 1 : 0;
            } else if (hdr->payload_size == sizeof(uint32_t)) {
                suppress = ((const uint32_t *)cmd_payload)[0] != 0 ? 1 : 0;
            } else if (hdr->payload_size >= 12) {
                const HyprPacketMenuBarSuppression *packet = (const HyprPacketMenuBarSuppression *)cmd_payload;
                suppress = packet->suppress != 0 ? 1 : 0;
                exempt_wid = packet->exempt_wid;
                count = packet->count;
                if (count > 32) count = 32;
                size_t max_count_by_payload = (hdr->payload_size - 12) / sizeof(uint32_t);
                if (count > max_count_by_payload) count = (uint32_t)max_count_by_payload;
                wids = packet->wids;
            } else if (hdr->payload_size >= 8) {
                suppress = ((const uint32_t *)cmd_payload)[0] != 0 ? 1 : 0;
                exempt_wid = ((const uint32_t *)cmd_payload)[1];
            } else {
                suppress = ((const uint8_t *)cmd_payload)[0] != 0 ? 1 : 0;
            }
            apply_menubar_suppression(suppress != 0, exempt_wid, wids, count);
            send_ack(hdr->sequence, HYPR_ERR_SUCCESS, "OK");
            break;
        }
        case HYPR_CMD_SET_WORKSPACE_TRANSFORM: {
            if (hdr->payload_size != sizeof(HyprPayloadWorkspaceTransform)) {
                hypr_log("HYPR_CMD_SET_WORKSPACE_TRANSFORM bad payload size %u expected %zu",
                         hdr->payload_size, sizeof(HyprPayloadWorkspaceTransform));
                send_ack(hdr->sequence, HYPR_ERR_INTERNAL, "Bad payload size");
                return;
            }
            const HyprPayloadWorkspaceTransform *p = (const HyprPayloadWorkspaceTransform *)cmd_payload;
            CGSConnectionID cid = 0;
            if (g_symbols.MainConnectionID) {
                cid = g_symbols.MainConnectionID();
            }
            if (!cid) {
                cid = _CGSDefaultConnection();
            }

            SLSTransactionRef tx = NULL;
            if (cid && g_symbols.TransactionCreate) {
                tx = g_symbols.TransactionCreate(cid);
            }

            uint32_t count = p->count;
            if (count > 32) count = 32;

            for (uint32_t i = 0; i < count; i++) {
                const HyprWindowTransformEntry *e = &p->entries[i];
                CGAffineTransform xf = CGAffineTransformMake(
                    (CGFloat)e->a, (CGFloat)e->b,
                    (CGFloat)e->c, (CGFloat)e->d,
                    (CGFloat)e->tx, (CGFloat)e->ty
                );
                if (tx && g_symbols.TransactionSetWindowTransform) {
                    g_symbols.TransactionSetWindowTransform(tx, e->window_id, 0, 0, &xf);
                } else if (cid && g_symbols.SetWindowTransform) {
                    g_symbols.SetWindowTransform(cid, e->window_id, xf);
                }
                if (e->alpha >= 0.0f && g_symbols.SetWindowAlpha && cid) {
                    g_symbols.SetWindowAlpha(cid, e->window_id, e->alpha);
                }
            }

            if (tx) {
                if (g_symbols.TransactionCommit) {
                    g_symbols.TransactionCommit(tx, 0);
                }
                CFRelease(tx);
            }

            send_ack(hdr->sequence, HYPR_ERR_SUCCESS, "OK");
            break;
        }
        default:
            send_ack(hdr->sequence, HYPR_ERR_INVALID_CMD, "Unknown");
            break;
    }
}

static void shm_poll_loop(void *shm_base) {
    g_shm_base = (uint8_t *)shm_base;
    HyprShmHeader *hdr = (HyprShmHeader *)shm_base;
    uint8_t *cmd_ring_base = g_shm_base + HYPR_SHM_CMD_RING_OFF;

    if (g_kq < 0) {
        g_kq = kqueue();
        if (g_kq < 0) {
            hypr_log("shm_poll_loop: kqueue() failed: %s", strerror(errno));
        }
    }
    int kq = g_kq;

    // Register trigger file for event-driven wake-up via kqueue EVFILT_VNODE
    int trigger_fd = open(HYPR_TRIGGER_PATH, O_RDWR | O_CREAT | O_TRUNC, 0666);
    if (trigger_fd >= 0) {
        // WindowServer's umask leaves this 0644 owned by _windowserver, which
        // makes the desktop daemon unable to poke it. The wake-up path must be
        // writable by the logged-in session, matching the SHM ring permissions.
        fchmod(trigger_fd, 0666);
    }
    if (trigger_fd >= 0 && kq >= 0) {
        struct kevent ev;
        EV_SET(&ev, trigger_fd, EVFILT_VNODE, EV_ADD | EV_CLEAR, NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB, 0, NULL);
        if (kevent(kq, &ev, 1, NULL, 0, NULL) < 0) {
            hypr_log("shm_poll_loop: failed to register trigger vnode filter: %s", strerror(errno));
        }
    }

    static uint8_t msg_buf[sizeof(HyprMessageHeader) + HYPR_MAX_PAYLOAD_SIZE];
    uint32_t msg_len = 0;
    uint32_t idle_ticks = 0;

    diag_log("DIAG: shm_poll_loop started, polling cmd ring");
    hypr_log("HyprServer entering SHM poll loop");

    while (1) {
        int work_done = 0;

        // Self-heal hook_ready and hook_pid in shared memory header
        if (__atomic_load_n((uint32_t *)(void *)&hdr->hook_ready, __ATOMIC_ACQUIRE) == 0) {
            hdr->hook_pid = (uint32_t)getpid();
            __atomic_store_n((uint32_t *)(void *)&hdr->hook_ready, 1, __ATOMIC_RELEASE);
        }

        // Poll command ring
        while (shm_ring_read(cmd_ring_base, HYPR_CMD_RING_SIZE,
                             (uint32_t *)(void *)&hdr->cmd_read_pos,
                             (const uint32_t *)(const void *)&hdr->cmd_write_pos,
                             msg_buf, &msg_len, (uint32_t)sizeof(msg_buf)) == 0) {
            work_done = 1;
            dispatch_command(msg_buf, msg_len);
        }

        // Wait on kqueue for events or adaptive timeout
        if (kq >= 0) {
            struct timespec ts;
            if (work_done) {
                // When work was just processed, do a non-blocking check for pending timers
                ts.tv_sec = 0;
                ts.tv_nsec = 0;
            } else if (idle_ticks <= 5) {
                // Short fast poll immediately after work completes (2ms)
                ts.tv_sec = 0;
                ts.tv_nsec = 2000000;
            } else if (idle_ticks <= 10) {
                // Brief transition poll (20ms)
                ts.tv_sec = 0;
                ts.tv_nsec = 20000000;
            } else {
                // Deep idle: wake on trigger_fd EVFILT_VNODE or EVFILT_TIMER; sleep up to 2s
                ts.tv_sec = 2;
                ts.tv_nsec = 0;
            }

            struct kevent events[16];
            int nev = kevent(kq, NULL, 0, events, 16, &ts);
            for (int i = 0; i < nev; i++) {
                if (events[i].filter == EVFILT_VNODE) {
                    work_done = 1;
                } else if (events[i].filter == EVFILT_TIMER) {
                    work_done = 1;
                    if (events[i].ident == HYPR_TIMER_SPACE_DEBOUNCE) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            handle_space_transition_settled();
                        });
                    } else if (events[i].ident == HYPR_TIMER_DISPLAY_DEBOUNCE) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            handle_display_reconfiguration_settled();
                        });
                    }
                }
            }
        } else {
            // Fallback if kqueue failed
            if (!work_done) {
                useconds_t sleep_us = (idle_ticks > 10) ? 500000 : 2000;
                usleep(sleep_us);
            }
        }

        if (work_done) {
            idle_ticks = 0;
        } else {
            idle_ticks++;
        }
    }
}

static void init_auth_token(void) {
    arc4random_buf(g_auth_token, sizeof(g_auth_token));
    unlink(HYPR_AUTH_TOKEN_PATH);
    // The hook runs inside WindowServer (uid 88) while the desktop daemon runs
    // as the logged-in user, so the token follows the same session-readable
    // policy as the SHM ring and trigger file.
    int fd = open(HYPR_AUTH_TOKEN_PATH, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) {
        fchmod(fd, 0644);
        ssize_t written = write(fd, g_auth_token, sizeof(g_auth_token));
        if (written != (ssize_t)sizeof(g_auth_token)) {
            hypr_log("Failed to write complete auth token (%zd/%zu bytes)", written, sizeof(g_auth_token));
        }
        close(fd);
        hypr_log("Generated auth token and wrote to %s (session-readable)", HYPR_AUTH_TOKEN_PATH);
    } else {
        hypr_log("Failed to create auth token file %s: %s", HYPR_AUTH_TOKEN_PATH, strerror(errno));
    }
}

static void *deferred_init(void *arg) {
    (void)arg;
    diag_log("DIAG: deferred_init entered, pid=%d uid=%d", getpid(), getuid());
    usleep(500000);
    diag_log("DIAG: post-sleep, checking safe mode");
    int safe_mode = is_safe_mode_active();
    diag_log("DIAG: safe_mode=%d", safe_mode);
    if (safe_mode) {
        diag_log("DIAG: ABORT safe mode active, returning");
        return NULL;
    }

    diag_log("DIAG: calling resolve_symbols_and_probe");
    resolve_symbols_and_probe();
    diag_log("DIAG: resolve_symbols_and_probe completed");
    diag_log("DIAG: calling install_interposition");
    install_interposition();
    diag_log("DIAG: install_interposition completed");

    /* Initialize kqueue early so space and display callbacks registered below
     * can reliably enqueue timers into g_kq from the main thread. */
    if (g_kq < 0) {
        g_kq = kqueue();
        if (g_kq < 0) {
            hypr_log("deferred_init: kqueue() failed: %s", strerror(errno));
        }
    }

    /* SkyLight APIs (SLSRegisterNotifyProc, SLSRegisterConnectionNotifyProc,
     * SLSGetActiveDisplayList) assert main-thread context inside WindowServer.
     * Dispatch all SkyLight registrations to the main runloop so they execute
     * in the correct thread context. Display topology is populated lazily
     * via callbacks or on first client command. */
    diag_log("DIAG: dispatching SkyLight registrations to main runloop");
    dispatch_async(dispatch_get_main_queue(), ^{
        diag_log("DIAG: main-queue block: register_display_callbacks");
        register_display_callbacks();
        diag_log("DIAG: main-queue block: register_space_callbacks");
        register_space_callbacks();
        diag_log("DIAG: main-queue block: SkyLight registrations complete");
    });

    /* bootstrap_check_in removed: WindowServer sandbox blocks it (kr=1100).
     * Idempotency is now handled by the Swift server refusing duplicate connections. */

    // Initialize 16-byte random auth token (REQ-WS-012)
    diag_log("DIAG: calling init_auth_token");
    init_auth_token();
    diag_log("DIAG: init_auth_token completed");

    /* Shared Memory IPC (mmap-based) */
    diag_log("DIAG: initializing shared memory IPC on %s", HYPR_SHM_PATH);

    // Remove stale SHM file from prior session (safe even if missing)
    unlink(HYPR_SHM_PATH);

    int shm_fd = open(HYPR_SHM_PATH, O_CREAT | O_RDWR, 0666);
    if (shm_fd < 0) {
        hypr_log("Failed to open or create SHM file %s: %s", HYPR_SHM_PATH, strerror(errno));
        diag_log("DIAG: SHM open/create failed: %s", strerror(errno));
        /* Write readiness marker anyway so loader does not hang */
        FILE *ready = fopen(HYPR_READY_PATH, "w");
        if (ready) { fprintf(ready, "ready\n"); fclose(ready); }
        diag_log("DIAG: interposition-only mode (SHM file unavailable)");
        hypr_log("Running in interposition-only mode (SHM file unavailable)");
        return NULL;
    }
    fchmod(shm_fd, 0666);

    if (ftruncate(shm_fd, HYPR_SHM_SIZE) != 0) {
        hypr_log("ERROR: ftruncate failed for SHM: %s", strerror(errno));
        diag_log("DIAG: ftruncate failed for SHM: %s", strerror(errno));
        close(shm_fd);
        FILE *ready = fopen(HYPR_READY_PATH, "w");
        if (ready) { fprintf(ready, "ready\n"); fclose(ready); }
        return NULL;
    }

    void *base = mmap(NULL, HYPR_SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, 0);
    if (base == MAP_FAILED) {
        hypr_log("ERROR: mmap failed for SHM: %s", strerror(errno));
        diag_log("DIAG: SHM mmap failed: %s", strerror(errno));
        close(shm_fd);
        FILE *ready = fopen(HYPR_READY_PATH, "w");
        if (ready) { fprintf(ready, "ready\n"); fclose(ready); }
        diag_log("DIAG: interposition-only mode (mmap failed)");
        hypr_log("Running in interposition-only mode (mmap failed)");
        return NULL;
    }
    close(shm_fd);

    // Force-materialize all backing pages to prevent APFS pagein errors
    memset(base, 0, HYPR_SHM_SIZE);

    HyprShmHeader *hdr = (HyprShmHeader *)base;
    hdr->magic = HYPR_SHM_MAGIC;
    hdr->version = HYPR_SHM_VERSION;
    hdr->hook_pid = (uint32_t)getpid();
    __atomic_store_n((uint32_t *)(void *)&hdr->hook_ready, 1, __ATOMIC_RELEASE);

    diag_log("DIAG: SHM mapped at %p, hook_pid=%u, hook_ready=1", base, hdr->hook_pid);
    hypr_log("Shared memory IPC initialized on %s (hook_pid=%u)", HYPR_SHM_PATH, hdr->hook_pid);

    /* Write readiness marker so loader detects successful init */
    FILE *ready = fopen(HYPR_READY_PATH, "w");
    if (ready) { fprintf(ready, "ready\n"); fclose(ready); }

    /* Enter shared memory polling loop */
    shm_poll_loop(base);
    return NULL;
}

/* Constructor: register Mach bootstrap port for idempotency check and spawn deferred init.
 * The calling thread (raw Mach thread from the injector) will return
 * to a spin-loop stub after dlopen, so no unwinding issues. */
__attribute__((constructor))
static void hypr_server_init(void) {
    diag_log("DIAG: hypr_server_init constructor called, pid=%d", getpid());
    /* Keep the constructor minimal: just spawn deferred_init.
     * bootstrap_check_in is done inside deferred_init after the 500ms delay,
     * when the process environment is fully stable. */
    pthread_t t;
    if (pthread_create(&t, NULL, deferred_init, NULL) == 0) {
        diag_log("DIAG: deferred_init thread spawned");
        pthread_detach(t);
    }
}

/* Destructor: release Mach bootstrap port and clean up ephemeral artifacts. */
__attribute__((destructor))
static void hypr_server_fini(void) {
    uint32_t stack_border_wids[128];
    uint32_t stack_wids[128];
    uint32_t *border_wids = stack_border_wids;
    uint32_t *wids = stack_wids;
    size_t capacity = sizeof(stack_wids) / sizeof(stack_wids[0]);
    size_t count = 0;

    os_unfair_lock_lock(&g_state_lock);
    if (g_managed_window_count > capacity) {
        border_wids = (uint32_t *)malloc(g_managed_window_count * sizeof(uint32_t));
        wids = (uint32_t *)malloc(g_managed_window_count * sizeof(uint32_t));
        if (!border_wids || !wids) {
            if (border_wids) free(border_wids);
            if (wids) free(wids);
            border_wids = stack_border_wids;
            wids = stack_wids;
            capacity = sizeof(stack_wids) / sizeof(stack_wids[0]);
        } else {
            capacity = g_managed_window_count;
        }
    }
    size_t scanned_active = 0;
    for (size_t i = 0; i < HYPR_MANAGED_WINDOWS_CAPACITY && scanned_active < g_managed_window_count; i++) {
        if (g_managed_windows[i].active) {
            scanned_active++;
            if (g_managed_windows[i].border_wid != 0 && count < capacity) {
                border_wids[count] = g_managed_windows[i].border_wid;
                wids[count] = g_managed_windows[i].wid;
                g_managed_windows[i].border_wid = 0;
                count++;
            }
        }
    }
    os_unfair_lock_unlock(&g_state_lock);

    for (size_t i = 0; i < count; i++) {
        destroy_border_overlay_wid(_CGSDefaultConnection(), border_wids[i], wids[i]);
    }
    if (border_wids != stack_border_wids) {
        free(border_wids);
    }
    if (wids != stack_wids) {
        free(wids);
    }

    if (g_bootstrap_service_port != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), g_bootstrap_service_port);
        g_bootstrap_service_port = MACH_PORT_NULL;
    }
    unlink(HYPR_AUTH_TOKEN_PATH);
}
