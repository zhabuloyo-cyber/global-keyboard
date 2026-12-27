// Independent adapter; reference evidence and deliberate adaptations: SOURCE-MAP.md.
#ifndef CCA_LAYOUT_GEOMETRY_H
#define CCA_LAYOUT_GEOMETRY_H
#include <math.h>
typedef enum { CCACompact, CCAWide1, CCAWide2, CCAWide4, CCAThreeByTwo, CCATwoByThree } CCALayoutMode;
typedef struct { double x,y,w,h; } CCARect;
typedef struct { CCARect artwork,label,route,transport,time,volume; int showsTime,showsVolume; } CCAGeometry;
static inline CCALayoutMode CCAModeForGrid(unsigned columns,unsigned rows) {
    if (columns==3 && rows==2) return CCAThreeByTwo;
    if (columns==2 && rows==3) return CCATwoByThree;
    if (columns==4 && rows==1) return CCAWide1;
    if (columns==4 && rows==2) return CCAWide2;
    if (columns==4 && rows==4) return CCAWide4;
    return CCACompact;
}
static inline CCARect CCABoundedRect(double x,double y,double w,double h,double W,double H) {
    W=fmax(0,W); H=fmax(0,H); x=fmin(fmax(0,x),W); y=fmin(fmax(0,y),H);
    return (CCARect){x,y,fmin(fmax(0,w),W-x),fmin(fmax(0,h),H-y)};
}
// New modes use three equal available cells; native button frames fit each cell.
static inline CCARect CCANewTransportButton(double W,double H,int index) {
    W=fmax(0,W); H=fmax(0,H);
    double side=fmin(44,fmin(W/3,H));
    return CCABoundedRect(W*(index+.5)/3-side/2,(H-side)/2,side,side,W,H);
}
static inline CCAGeometry CCANewGeometry(CCALayoutMode mode,double W,double H) {
    CCAGeometry g={0}; W=fmax(0,W); H=fmax(0,H);
    double side,route=fmin(32,fmin(W,H)),labelH=fmin(34,H*.24),stripH=fmin(44,H*.24);
    if (mode==CCAThreeByTwo) {
        // Reference defaults: artwork 88; x=1/16,y=3/32; metadata x=11/24;
        // transport center=(35/48,1/2); progress x=1/16,y=5/8,width=7/8.
        side=fmin(88,fmin(W*.35,H*.53));
        g.artwork=CCABoundedRect(W/16,H*3/32,side,side,W,H);
        double labelX=W*11/24, routeX=W*.8791666666666667-route/2;
        g.route=CCABoundedRect(routeX,H*.18125-route/2,route,route,W,H);
        g.label=CCABoundedRect(labelX,H*3/32,fmax(0,routeX-4-labelX),labelH,W,H);
        double tw=fmax(0,W*23/48);
        g.transport=CCABoundedRect(W*35/48-tw/2,H*.5-stripH/2,tw,stripH,W,H);
        g.time=CCABoundedRect(W/16,H*5/8,W*7/8,fmin(44,H*3/8),W,H);
        g.showsTime=1;
    } else if (mode==CCATwoByThree) {
        // Reference fixed defaults at d398-d408: 128/125 artwork, x=3/32,
        // y=1/16, metadata y=29/48, width=.85, transport center y=211/240.
        side=fmin(128,fmin(W*.8125,H*.5));
        g.artwork=CCABoundedRect(W*3/32,H/16,side,side,W,H);
        route=fmin(28,H*.12);
        g.label=CCABoundedRect(W*3/32,H*29/48,fmax(0,W*.8125-route-4),labelH,W,H);
        double tw=W*.8125;
        g.transport=CCABoundedRect((W-tw)/2,H*211/240-stripH/2,tw,stripH,W,H);
        // Adapter: one native route button beside metadata, no duplicate.
        g.route=CCABoundedRect(W-route-W*3/32,H*29/48,route,route,W,H);
    }
    return g;
}
#endif
