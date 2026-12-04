//
//  vivostyle.h
//  VivoStyle (Gyro-driven wallpaper flipper)
//
//  Re-implements the vivo OriginOS "flip-card" lock/home screen wallpaper for
//  Cyanide using its RemoteCall architecture (no jailbreak, no dylib injection).
//
//  Data flow:
//   1. User drops N photos into Documents/VivoStyleImages (via Files app or the
//      in-app photo picker).
//   2. vivostyle_apply_in_session() loads them into N CALayers, one set attached
//      to SBCoverSheetWindow (lock) and one to the home screen window.
//   3. The Cyanide settings controller reads CMMotionManager gravity and calls
//      vivostyle_update_tilt_in_session(tiltX) on every sample; the layers are
//      crossfaded + parallax-shifted in response to the tilt.
//
//  Implementation strategy mirrors livewp.m (window discovery + layer insertion)
//  and gravitylite.m (angle steering via RemoteCall). No new frameworks.
//

#ifndef vivostyle_h
#define vivostyle_h

#import <stdbool.h>
#import <Foundation/Foundation.h>

// Maximum number of wallpapers. Keep it small: every image becomes a full-screen
// CALayer in SpringBoard, so memory grows quickly with photo count/resolution.
#define VIVOSTYLE_MAX_IMAGES 8

typedef struct {
    double sensitivity; // 1.0 = normal. Higher = fewer tilt degrees to flip.
    bool   parallax;    // true = shift the image slightly with tilt (vivo style).
} VivoStyleConfig;

// Standard tweak entry points (called from the Cyanide settings controller).
bool     vivostyle_apply_in_session(VivoStyleConfig config);
bool     vivostyle_stop_in_session(void);
bool     vivostyle_update_tilt_in_session(double tiltX);
void     vivostyle_forget_remote_state(void);

// Directory that holds the user's wallpaper images.
NSString *vivostyle_images_directory(void);

#endif /* vivostyle_h */
