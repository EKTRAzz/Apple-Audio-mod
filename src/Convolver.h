#pragma once

#include <cstdint>
#include <memory>

namespace spatial {

void InitializeSharedSpectra();

class StereoConvolver {
public:
    StereoConvolver();
    ~StereoConvolver();
    void Reset();
    void Process(float *left, float *right, uint32_t frames, bool at44100);

private:
    struct History;
    std::unique_ptr<History> history_;
};

} // namespace spatial
