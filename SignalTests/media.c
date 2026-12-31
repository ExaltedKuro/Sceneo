#include "SceneoSignal.h"
#include <stdio.h>
#include <stdlib.h>

// Each decoded input is a sequence of 32 x 18 grayscale frames at 10 fps.
int main(int argc, char **argv) {
    if (argc != 4) return 2;
    const int duration = atoi(argv[2]);
    const int expected = atoi(argv[3]);
    if (duration < 1 || duration > 600) return 2;
    FILE *input = NULL;
#ifdef _MSC_VER
    if (fopen_s(&input, argv[1], "rb")) return 3;
#else
    input = fopen(argv[1], "rb");
    if (!input) return 3;
#endif
    const int length = duration > 20 ? 20 : duration;
    const int span = duration - length;
    const int steps = (span + length - 1) / length;
    const int windows = steps > 7 ? 7 : steps;
    const double fractions[4] = {.1,.35,.65,.9};
    int best = -1;
    double high = -1;
    for (int i = 0; i <= windows; ++i) {
        const double start = windows ? (double)i * span / windows : 0;
        uint8_t sample[4*576];
        for (int k = 0; k < 4; ++k) {
            const long frame = (long)((start + fractions[k]*length)*10 + .5);
            if (fseek(input, frame*576, SEEK_SET) ||
                fread(sample+k*576, 1, 576, input) != 576) {
                fclose(input);
                return 4;
            }
        }
        double value = sceneo_score(sample, sizeof sample, 32, 18, 0);
        printf("  %.1fs: %.4f\n", start, value);
        if (value > high) {
            high = value;
            best = (int)(start+.5);
        }
    }
    fclose(input);
    printf("  selected %d, expected %d (-1 means unavailable)\n",best,expected);
    return best == expected ? 0 : 1;
}
