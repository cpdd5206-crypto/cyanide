//
//  vivostyle.m
//  VivoStyle (Gyro-driven wallpaper flipper) implementation
//
//  Pure RemoteCall implementation. No code injection: everything runs inside
//  the Cyanide process and drives SpringBoard's windows/layers through
//  do_remote_call_stable (the same mechanism livewp.m and gravitylite.m use).
//

#import "vivostyle.h"
#import "remote_objc.h"
#import "../TaskRop/RemoteCall.h"
#import "../LogTextView.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>

// ============================================================================
// MARK: - Global State (pointers live in the SpringBoard process)
// ============================================================================

// One layer per image, per surface. Lock uses SBCoverSheetWindow, home uses the
// window that hosts SBHomeScreenView.
static uint64_t g_vs_lock_layers[VIVOSTYLE_MAX_IMAGES];
static uint64_t g_vs_home_layers[VIVOSTYLE_MAX_IMAGES];
static uint64_t g_vs_lock_window = 0;
static uint64_t g_vs_home_window = 0;

static int    g_vs_count      = 0;   // number of images actually loaded
static int    g_vs_current     = 0;   // discrete index last rendered
static bool   g_vs_configured  = false;

// Cached geometry for parallax (window bounds center + max shift).
static double g_vs_lock_cx = 0, g_vs_lock_cy = 0, g_vs_lock_px = 0;
static double g_vs_home_cx = 0, g_vs_home_cy = 0, g_vs_home_px = 0;

static VivoStyleConfig g_vs_config;

// Verbose logging switch (set true while debugging on device).
static const bool kVivoStyleDebugLogging = false;

#define VS_DEBUG(fmt, ...) do { \
    if (kVivoStyleDebugLogging) printf(fmt, ##__VA_ARGS__); \
} while (0)

// ============================================================================
// MARK: - Tiny geometry helpers
// ============================================================================

typedef struct { double x, y; }         VSPoint;
typedef struct { double x, y, w, h; }   VSRect;

static bool vs_is_kind_of_class_fast(uint64_t obj, uint64_t cls)
{
    if (!r_is_objc_ptr(obj) || !r_is_objc_ptr(cls)) return false;

    uint64_t cur = r_dlsym_call(R_TIMEOUT, "object_getClass", obj, 0, 0, 0, 0, 0, 0, 0);
    for (int depth = 0; r_is_objc_ptr(cur) && depth < 16; depth++) {
        if (cur == cls) return true;
        cur = r_dlsym_call(R_TIMEOUT, "class_getSuperclass", cur, 0, 0, 0, 0, 0, 0, 0);
    }
    return false;
}

// CALayer.opacity is a float; pass a 4-byte value through the raw bridge.
static void vs_set_opacity(uint64_t layer, float value)
{
    if (!r_is_objc_ptr(layer)) return;
    float v = value;
    r_msg2_main_raw(layer, "setOpacity:", &v, sizeof(v),
                    NULL, 0, NULL, 0, NULL, 0);
}

// CALayer.position is a CGPoint (two CGFloat == two double).
static void vs_set_position(uint64_t layer, double x, double y)
{
    if (!r_is_objc_ptr(layer)) return;
    VSPoint p = { x, y };
    r_msg2_main_raw(layer, "setPosition:", &p, sizeof(p),
                    NULL, 0, NULL, 0, NULL, 0);
}

// CALayer.frame is a CGRect (origin + size == four double).
static void vs_set_frame(uint64_t layer, VSRect r)
{
    if (!r_is_objc_ptr(layer)) return;
    r_msg2_main_raw(layer, "setFrame:", &r, sizeof(r),
                    NULL, 0, NULL, 0, NULL, 0);
}

// CALayer.contentsScale is a CGFloat (double).
static void vs_set_contents_scale(uint64_t layer, double scale)
{
    if (!r_is_objc_ptr(layer)) return;
    r_msg2_main_raw(layer, "setContentsScale:", &scale, sizeof(scale),
                    NULL, 0, NULL, 0, NULL, 0);
}

// ============================================================================
// MARK: - Image directory & file listing (runs in the Cyanide process)
// ============================================================================

static NSString *vs_trim(NSString *s)
{
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

NSString *vivostyle_images_directory(void)
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *rel = vs_trim([d stringForKey:@"VivoStyleImagesDir"]);

    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                        NSUserDomainMask, YES);
    NSString *base = docs.count ? docs.firstObject : NSTemporaryDirectory();

    if (rel.length) {
        return [rel hasPrefix:@"/"] ? rel : [base stringByAppendingPathComponent:rel];
    }
    return [base stringByAppendingPathComponent:@"VivoStyleImages"];
}

static NSArray<NSString *> *vs_image_files(void)
{
    NSString *dir = vivostyle_images_directory();
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) return @[];

    NSError *err = nil;
    NSArray<NSString *> *all = [fm contentsOfDirectoryAtPath:dir error:&err];
    if (!all) return @[];

    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in all) {
        NSString *ext = name.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"jpg"]  || [ext isEqualToString:@"jpeg"] ||
            [ext isEqualToString:@"png"]  || [ext isEqualToString:@"heic"] ||
            [ext isEqualToString:@"heif"]) {
            [out addObject:[dir stringByAppendingPathComponent:name]];
        }
    }
    [out sortUsingSelector:@selector(localizedStandardCompare:)];
    if (out.count > VIVOSTYLE_MAX_IMAGES) {
        out = [[out subarrayWithRange:NSMakeRange(0, VIVOSTYLE_MAX_IMAGES)] mutableCopy];
    }
    return out;
}

// ============================================================================
// MARK: - Remote layer construction
// ============================================================================

static uint64_t vs_screen_scale(void)
{
    uint64_t screen = r_msg2_main(r_class("UIScreen"), "mainScreen", 0, 0, 0, 0);
    if (!r_is_objc_ptr(screen)) return 2.0;

    double scale = 2.0;
    bool ok = r_msg2_main_struct_ret(screen, "scale", &scale, sizeof(scale),
                                     NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    if (!ok || scale < 1.0 || scale > 4.0) scale = 2.0;
    return scale;
}

// Builds a CALayer whose contents is the image at `path`.
static uint64_t vs_make_image_layer(NSString *path, double scale)
{
    uint64_t pathStr = r_nsstr_retained(path.UTF8String);
    if (!r_is_objc_ptr(pathStr)) return 0;

    uint64_t image = r_msg2_main(r_class("UIImage"), "imageWithContentsOfFile:", pathStr, 0, 0, 0);
    r_msg2(pathStr, "release", 0, 0, 0, 0);
    if (!r_is_objc_ptr(image)) {
        VS_DEBUG("[VIVOSTYLE] imageWithContentsOfFile failed: %s\n", path.UTF8String);
        return 0;
    }

    // CALayer.contents is a strong property: it retains the CGImage when we
    // assign it below. imageWithContentsOfFile: returns an autoreleased UIImage
    // whose lifetime comfortably covers this synchronous assignment, so no
    // explicit CGImageRetain is required (and none is released on stop).
    uint64_t cgImage = r_msg2_main(image, "CGImage", 0, 0, 0, 0);
    if (!cgImage) {
        VS_DEBUG("[VIVOSTYLE] CGImage nil: %s\n", path.UTF8String);
        return 0;
    }

    uint64_t layer = r_msg2_main(r_class("CALayer"), "layer", 0, 0, 0, 0);
    if (!r_is_objc_ptr(layer)) {
        return 0;
    }

    r_msg2_main(layer, "setContents:", cgImage, 0, 0, 0);
    vs_set_contents_scale(layer, scale);

    uint64_t gravity = r_nsstr_retained("resizeAspectFill");
    if (r_is_objc_ptr(gravity)) {
        r_msg2_main(layer, "setContentsGravity:", gravity, 0, 0, 0);
        r_msg2(gravity, "release", 0, 0, 0, 0);
    }

    VS_DEBUG("[VIVOSTYLE] made layer 0x%llx for %s\n", layer, path.UTF8String);
    return layer;
}

// ============================================================================
// MARK: - Window discovery (adapted from livewp.m)
// ============================================================================

static void vs_find_windows(uint64_t *outLock, uint64_t *outHome)
{
    if (outLock) *outLock = 0;
    if (outHome) *outHome = 0;

    uint64_t app = r_msg2_main(r_class("UIApplication"), "sharedApplication", 0, 0, 0, 0);
    if (!r_is_objc_ptr(app)) return;

    uint64_t windows = r_msg2_main(app, "windows", 0, 0, 0, 0);
    uint64_t wCount  = r_is_objc_ptr(windows) ? r_msg2_main(windows, "count", 0, 0, 0, 0) : 0;

    uint64_t coverSheetCls    = r_class("SBCoverSheetWindow");
    uint64_t homeScreenViewCls = r_class("SBHomeScreenView");

    for (uint64_t i = 0; i < wCount && i < 32; i++) {
        uint64_t w = r_msg2_main(windows, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(w)) continue;

        if (outLock && !*outLock &&
            r_is_objc_ptr(coverSheetCls) && vs_is_kind_of_class_fast(w, coverSheetCls)) {
            *outLock = w;
            continue;
        }

        if (outHome && !*outHome && r_is_objc_ptr(homeScreenViewCls)) {
            uint64_t subs = r_msg2_main(w, "subviews", 0, 0, 0, 0);
            uint64_t sCount = r_is_objc_ptr(subs) ? r_msg2_main(subs, "count", 0, 0, 0, 0) : 0;
            for (uint64_t j = 0; j < sCount && j < 4; j++) {
                uint64_t sv = r_msg2_main(subs, "objectAtIndex:", j, 0, 0, 0);
                if (r_is_objc_ptr(sv) && vs_is_kind_of_class_fast(sv, homeScreenViewCls)) {
                    *outHome = w;
                    break;
                }
            }
        }

        if ((!outLock || *outLock) && (!outHome || *outHome)) break;
    }
}

// Inserts `layer` at index 0 of `window`'s backing layer, sized to the window
// bounds (optionally inflated by `inflate` for parallax headroom). Returns the
// center + max parallax shift via out params.
static bool vs_attach_layer(uint64_t layer, uint64_t window, double inflate,
                            double *outCx, double *outCy, double *outPx)
{
    if (!r_is_objc_ptr(layer) || !r_is_objc_ptr(window)) return false;

    uint64_t winLayer = r_msg2_main(window, "layer", 0, 0, 0, 0);
    if (!r_is_objc_ptr(winLayer)) return false;

    VSRect bounds = {0};
    r_msg2_main_struct_ret(window, "bounds", &bounds, sizeof(bounds),
                           NULL, 0, NULL, 0, NULL, 0, NULL, 0);

    if (bounds.w <= 0 || bounds.h <= 0) return false;

    // Inflate the layer a bit so parallax shifting never exposes the window
    // behind it at the edges.
    VSRect frame = bounds;
    if (inflate > 0.0) {
        frame.x -= bounds.w * inflate;
        frame.y -= bounds.h * inflate;
        frame.w  = bounds.w * (1.0 + 2.0 * inflate);
        frame.h  = bounds.h * (1.0 + 2.0 * inflate);
    }
    vs_set_frame(layer, frame);

    uint64_t curSuper = r_msg2_main(layer, "superlayer", 0, 0, 0, 0);
    if (curSuper != winLayer) {
        if (r_is_objc_ptr(curSuper))
            r_msg2_main(layer, "removeFromSuperlayer", 0, 0, 0, 0);
        r_msg2_main(winLayer, "insertSublayer:atIndex:", layer, 0, 0, 0);
    }

    if (outCx) *outCx = bounds.x + bounds.w * 0.5;
    if (outCy) *outCy = bounds.y + bounds.h * 0.5;
    if (outPx) *outPx = bounds.w * inflate;
    return true;
}

// ============================================================================
// MARK: - Public interface
// ============================================================================

bool vivostyle_apply_in_session(VivoStyleConfig config)
{
    uint32_t oldSettle = r_settle_us(0);

    if (config.sensitivity <= 0.0) config.sensitivity = 1.0;
    if (config.sensitivity > 10.0)  config.sensitivity = 10.0;
    g_vs_config = config;

    (void)vivostyle_stop_in_session();

    NSArray<NSString *> *files = vs_image_files();
    int n = (int)files.count;
    if (n <= 0) {
        log_user("[VIVOSTYLE] No images in %s\n", vivostyle_images_directory().UTF8String);
        r_settle_us(oldSettle);
        return false;
    }

    uint64_t lockWin = 0, homeWin = 0;
    vs_find_windows(&lockWin, &homeWin);
    VS_DEBUG("[VIVOSTYLE] windows lock=0x%llx home=0x%llx images=%d\n", lockWin, homeWin, n);

    if (!r_is_objc_ptr(lockWin) && !r_is_objc_ptr(homeWin)) {
        log_user("[VIVOSTYLE] SpringBoard windows not found (is SpringBoard running?).\n");
        r_settle_us(oldSettle);
        return false;
    }

    double scale = vs_screen_scale();
    double inflate = config.parallax ? 0.06 : 0.0;

    int loaded = 0;
    for (int i = 0; i < n; i++) {
        uint64_t layer = vs_make_image_layer(files[i], scale);
        if (!r_is_objc_ptr(layer)) continue;

        bool attached = false;
        if (r_is_objc_ptr(lockWin)) {
            if (vs_attach_layer(layer, lockWin, inflate,
                                &g_vs_lock_cx, &g_vs_lock_cy, &g_vs_lock_px)) {
                g_vs_lock_layers[i] = layer;
                attached = true;
            }
        }
        if (r_is_objc_ptr(homeWin)) {
            uint64_t homeLayer = vs_make_image_layer(files[i], scale);
            if (r_is_objc_ptr(homeLayer)) {
                if (vs_attach_layer(homeLayer, homeWin, inflate,
                                    &g_vs_home_cx, &g_vs_home_cy, &g_vs_home_px)) {
                    g_vs_home_layers[i] = homeLayer;
                    attached = true;
                }
            }
        }

        if (attached) loaded++;
    }

    if (loaded <= 0) {
        vivostyle_stop_in_session();
        log_user("[VIVOSTYLE] Could not attach any wallpaper layer.\n");
        r_settle_us(oldSettle);
        return false;
    }

    g_vs_count = n;
    g_vs_lock_window = lockWin;
    g_vs_home_window = homeWin;
    g_vs_configured = true;

    // Render the first image immediately (full opacity, zero parallax).
    (void)vivostyle_update_tilt_in_session(0.0);

    log_user("[VIVOSTYLE] OK: %d wallpaper(s), parallax=%s.\n",
             n, config.parallax ? "on" : "off");
    r_settle_us(oldSettle);
    return true;
}

bool vivostyle_stop_in_session(void)
{
    uint32_t oldSettle = r_settle_us(0);

    for (int i = 0; i < VIVOSTYLE_MAX_IMAGES; i++) {
        uint64_t lockLayer = g_vs_lock_layers[i];
        uint64_t homeLayer = g_vs_home_layers[i];
        g_vs_lock_layers[i] = 0;
        g_vs_home_layers[i] = 0;

        if (r_is_objc_ptr(lockLayer)) {
            r_msg2_main(lockLayer, "removeFromSuperlayer", 0, 0, 0, 0);
            r_msg2_main(lockLayer, "setContents:", 0, 0, 0, 0);
        }
        if (r_is_objc_ptr(homeLayer)) {
            r_msg2_main(homeLayer, "removeFromSuperlayer", 0, 0, 0, 0);
            r_msg2_main(homeLayer, "setContents:", 0, 0, 0, 0);
        }
    }

    g_vs_count = 0;
    g_vs_current = 0;
    g_vs_lock_window = 0;
    g_vs_home_window = 0;
    g_vs_configured = false;
    VS_DEBUG("[VIVOSTYLE] stopped\n");

    r_settle_us(oldSettle);
    return true;
}

// tiltX in [-1, 1]: -1 = full left tilt, +1 = full right tilt, 0 = flat.
// Maps the tilt to a fractional image index and crossfades between the two
// neighbouring images, shifting each layer a little for parallax.
bool vivostyle_update_tilt_in_session(double tiltX)
{
    int n = g_vs_count;
    if (!g_vs_configured || n <= 0) return false;

    if (tiltX < -1.0) tiltX = -1.0;
    if (tiltX >  1.0) tiltX =  1.0;

    double sensitivity = g_vs_config.sensitivity;
    if (sensitivity <= 0.0) sensitivity = 1.0;

    // Squash + scale: sensitivity>1 means the full tilt range is reached sooner.
    double norm = (tiltX * sensitivity + 1.0) * 0.5;
    if (norm < 0.0) norm = 0.0;
    if (norm > 1.0) norm = 1.0;

    double fidx = norm * (double)(n - 1);
    int idxA = (int)fidx;
    int idxB = (idxA + 1 < n) ? (idxA + 1) : idxA;
    double alpha = fidx - (double)idxA;
    if (alpha < 0.0) alpha = 0.0;
    if (alpha > 1.0) alpha = 1.0;

    uint32_t oldSettle = r_settle_us(0);

    for (int i = 0; i < n; i++) {
        float opacity = 0.0f;
        if (i == idxA && i == idxB)      opacity = 1.0f;
        else if (i == idxA)              opacity = (float)(1.0 - alpha);
        else if (i == idxB)              opacity = (float)alpha;

        uint64_t lockLayer = g_vs_lock_layers[i];
        uint64_t homeLayer = g_vs_home_layers[i];
        if (r_is_objc_ptr(lockLayer)) vs_set_opacity(lockLayer, opacity);
        if (r_is_objc_ptr(homeLayer)) vs_set_opacity(homeLayer, opacity);
    }

    // Parallax: shift the two visible layers in opposite-ish directions.
    if (g_vs_config.parallax) {
        double shift = tiltX * sensitivity;
        if (shift < -1.0) shift = -1.0;
        if (shift >  1.0) shift =  1.0;

        double lockDx = g_vs_lock_px * shift;
        double homeDx = g_vs_home_px * shift;
        if (idxA < n && r_is_objc_ptr(g_vs_lock_layers[idxA]))
            vs_set_position(g_vs_lock_layers[idxA], g_vs_lock_cx + lockDx, g_vs_lock_cy);
        if (idxB < n && idxB != idxA && r_is_objc_ptr(g_vs_lock_layers[idxB]))
            vs_set_position(g_vs_lock_layers[idxB], g_vs_lock_cx + lockDx, g_vs_lock_cy);
        if (idxA < n && r_is_objc_ptr(g_vs_home_layers[idxA]))
            vs_set_position(g_vs_home_layers[idxA], g_vs_home_cx + homeDx, g_vs_home_cy);
        if (idxB < n && idxB != idxA && r_is_objc_ptr(g_vs_home_layers[idxB]))
            vs_set_position(g_vs_home_layers[idxB], g_vs_home_cx + homeDx, g_vs_home_cy);
    }

    g_vs_current = (alpha >= 0.5) ? idxB : idxA;
    r_settle_us(oldSettle);
    return true;
}

void vivostyle_forget_remote_state(void)
{
    memset(g_vs_lock_layers, 0, sizeof(g_vs_lock_layers));
    memset(g_vs_home_layers, 0, sizeof(g_vs_home_layers));
    g_vs_lock_window = 0;
    g_vs_home_window = 0;
    g_vs_count = 0;
    g_vs_current = 0;
    g_vs_configured = false;
}
