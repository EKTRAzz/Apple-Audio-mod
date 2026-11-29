#pragma once

#include <cstddef>

namespace spatial {

struct AudioImport {
    const char *name;
    void *system;
    void *wrapper;
};
template<class Function>
AudioImport BindAudio(const char *name, Function system, Function wrapper) {
    return {name, reinterpret_cast<void *>(system), reinterpret_cast<void *>(wrapper)};
}

// Register the SDK entry points during startup, then publish the immutable table once.
class SymbolHook {
public:
    static void Register(const AudioImport *imports, size_t count);
    static void ObserveImages();
};

} // namespace spatial
