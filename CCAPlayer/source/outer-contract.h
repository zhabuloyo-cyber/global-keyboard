#pragma once
#include <stddef.h>
#include <math.h>
namespace cca_outer {
inline double radius(double width, double height) {
    double edge=fmin(width,height);
    if (!isfinite(edge) || edge<=0) return 0;
    if (fabs(width-height)<3 && edge<=76) return edge/2;
    return fmin(32,fmax(22,edge/2-6));
}
inline bool scalarSlot(char type,size_t size,ptrdiff_t offset,size_t instanceSize) {
    size_t expected=type=='d' ? sizeof(double) : type=='f' ? sizeof(float) : 0;
    return expected && size==expected && offset>=0 && (size_t)offset<=instanceSize && expected<=instanceSize-(size_t)offset;
}
inline bool current(unsigned long task,unsigned long now,bool sameSource,bool mediaOwned) {
    return task==now && sameSource && mediaOwned;
}
}
