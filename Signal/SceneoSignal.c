#include "SceneoSignal.h"
#include <math.h>

static double unit(double value) {
    return value < 0 ? 0 : (value > 1 ? 1 : value);
}

double sceneo_score(const uint8_t *pixels, size_t count, int width, int height, int mode) {
    if (!pixels || width < 2 || height < 1 || width > 512 || height > 512 ||
        mode < 0 || mode > 2) return -1;
    const size_t size = (size_t)width * (size_t)height;
    const size_t frames = count / size;
    if (count % size || frames < 2 || frames > 64) return -1;
    double contrast = 0, motion = 0, edges = 0, cuts = 0;
    size_t usable = 0;
    for (size_t t = 0; t < frames; ++t) {
        const uint8_t *frame = pixels + t * size;
        double sum = 0, deviation = 0, delta = 0, gradient = 0;
        for (size_t i = 0; i < size; ++i) sum += frame[i];
        const double mean = sum / (double)size;
        for (size_t i = 0; i < size; ++i) {
            deviation += fabs(frame[i] - mean);
            if (i % (size_t)width) gradient += fabs((double)frame[i] - frame[i-1]);
            if (i >= (size_t)width) gradient += fabs((double)frame[i] - frame[i-width]);
            if (t) delta += fabs((double)frame[i] - pixels[(t-1)*size+i]);
        }
        deviation /= (double)size;
        if (deviation >= 2.25) ++usable;
        contrast += unit(deviation / 45);
        edges += unit(gradient / (40 * (double)size));
        if (t) {
            delta /= (double)size;
            motion += unit(delta / 24) * unit(1 - delta / 150);
            cuts += unit((delta - 85) / 65);
        }
    }
    if (usable * 2 < frames) return -1;
    const double weights[][3] = {{.55,.25,.20},{.40,.45,.15},{.55,.10,.35}};
    const double *w = weights[mode];
    return unit((w[0]*contrast + w[2]*edges) / (double)frames +
                (w[1]*motion - .25*cuts) / (double)(frames-1));
}
