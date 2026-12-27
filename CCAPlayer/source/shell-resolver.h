#pragma once
#include <cstddef>
#include <cmath>
#include <cstring>
// Shared by the runtime resolver and executable structure tests. Exact geometry,
// never size tolerance or a global material search.
struct CCAShellCandidateFacts {
    const char *className;
    bool differentFromPlayer, sameParent, sameFrame, sameBoundsSize;
    bool sourceOwned, sameWindow;
};
inline const char *CCAShellCandidateRejection(const CCAShellCandidateFacts &f) {
    if (!f.className || (!std::strstr(f.className,"MediaControlsMaterialView") &&
                         !std::strstr(f.className,"MTMaterialView"))) return "class-not-whitelisted";
    if (!f.differentFromPlayer) return "player-not-sibling";
    if (!f.sameParent) return "parent-mismatch";
    if (!f.sameFrame) return "frame-mismatch";
    if (!f.sameBoundsSize) return "bounds-size-mismatch";
    if (!f.sourceOwned) return "source-owner-mismatch";
    if (!f.sameWindow) return "window-mismatch-or-detached";
    return nullptr;
}
// Runtime and tests share the exact source-token decision, including expired weak sources.
struct CCAShellTokenFacts {
    bool activeTransition, currentGeneration, moduleIdentity, ownerMatch;
    bool sourceLive, sourceMatch;
};
inline const char *CCAShellTokenRejection(const CCAShellTokenFacts &f) {
    if (!f.activeTransition) return "inactive-transition";
    if (!f.currentGeneration) return "new-generation-token-stale";
    if (!f.moduleIdentity) return "module-identity-mismatch";
    if (!f.ownerMatch) return "controller-or-nowplaying-owner-mismatch";
    if (f.sourceLive && !f.sourceMatch) return "live-source-owner-mismatch";
    return nullptr; // A missing source is safe ONLY after all strict active-owner gates.
}
inline bool CCAShellUniqueCandidate(size_t accepted) { return accepted == 1; }
inline bool CCAShellValidatedNativeRadius(double radius, double width, double height) {
    return std::isfinite(radius) && std::isfinite(width) && std::isfinite(height) &&
        radius > 0 && width > 0 && height > 0 && radius <= std::fmin(width,height)/2;
}
