#ifndef SPATIAL_EQ_UI_OVERLAY_H
#define SPATIAL_EQ_UI_OVERLAY_H

namespace spatial {

// Installs an in-app iOS floating button + 3-finger tap EQ control panel.
// Safe to call from __attribute__((constructor)); defers UIKit setup until a UIWindowScene is active.
class EQUIOverlay {
public:
    static void Initialize();
};

} // namespace spatial

#endif // SPATIAL_EQ_UI_OVERLAY_H
