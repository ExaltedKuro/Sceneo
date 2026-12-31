#include "SceneoSignal.h"
#include <assert.h>
#include <stdio.h>
#include <time.h>

int main(void) {
    uint8_t still[4*32*18], moving[sizeof still], flashing[sizeof still];
    uint8_t blank[sizeof still] = {0};
    for (size_t i = 0; i < sizeof still; ++i) {
        const int alternate = (int)(i / 576) % 2;
        still[i] = (uint8_t)((i % 32 < 16) ? 20 : 210);
        moving[i] = (uint8_t)(still[i] + 24 * alternate);
        flashing[i] = alternate ? (uint8_t)(255 - still[i]) : still[i];
    }
    assert(sceneo_score(NULL, 0, 32, 18, 0) == -1);
    assert(sceneo_score(still, 575, 32, 18, 0) == -1);
    assert(sceneo_score(still, sizeof still, 0, 18, 0) == -1);
    assert(sceneo_score(still, sizeof still, 32, 18, 3) == -1);
    assert(sceneo_score(blank, sizeof blank, 32, 18, 0) == -1);
    for (int mode = 0; mode < 3; ++mode) {
        double base = sceneo_score(still, sizeof still, 32, 18, mode);
        double active = sceneo_score(moving, sizeof moving, 32, 18, mode);
        assert(active > base && active <= 1);
        assert(base > sceneo_score(flashing, sizeof flashing, 32, 18, mode));
        assert(active == sceneo_score(moving, sizeof moving, 32, 18, mode));
    }
    assert(sceneo_score(moving,sizeof moving,32,18,1) > sceneo_score(moving,sizeof moving,32,18,2));
    const clock_t start = clock();
    volatile double total = 0;
    for (int i = 0; i < 10000; ++i)
        total += sceneo_score(moving, sizeof moving, 32, 18, i % 3);
    assert(total > 0);
    printf("Scene scoring passed. 10000 windows in %.2f ms (CPU scoring only)\n",
           1000.0 * (clock() - start) / CLOCKS_PER_SEC);
    return 0;
}
