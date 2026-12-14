#include "SymbolHook.h"
#include "AudioDiagnostics.h"

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <algorithm>
#include <cstring>
#include <iterator>
#include <mutex>

namespace spatial {
namespace {
AudioImport imports[32]{};
size_t importCount = 0;
const void *ownHeader = nullptr;

std::mutex &ProtectMutex() {
    static std::mutex m;
    return m;
}

void *AudioLookup(void *handle, const char *name) {
    // Null symbol names cannot resolve to anything and crash dyld on macOS 26 if forwarded.
    // Pseudo-handles RTLD_NEXT/RTLD_SELF use the caller's return address via musttail.
    if (!name) {
        return nullptr;
    }
    if (handle == RTLD_NEXT || handle == RTLD_SELF) {
        [[clang::musttail]] return dlsym(handle, name);
    }
    for (size_t i = 0; i < importCount; ++i) {
        const auto &entry = imports[i];
        if (entry.wrapper != reinterpret_cast<void *>(&AudioLookup) && std::strcmp(name, entry.name) == 0) {
            void *address = dlsym(handle, name);
            return address == entry.system ? entry.wrapper : address;
        }
    }
    return dlsym(handle, name);
}

bool Inside(uint64_t offset, uint64_t length, uint64_t limit) {
    return offset <= limit && length <= limit - offset;
}

struct Image {
    const mach_header_64 *header;
    intptr_t slide;
    const segment_command_64 *linkedit{};
    const symtab_command *symbols{};
    const dysymtab_command *dynamic{};
    uintptr_t helper{};
    uint64_t helperSize{};

    template<class Visit> void Commands(Visit visit) const {
        auto bytes = reinterpret_cast<const uint8_t *>(header + 1);
        size_t remaining = header->sizeofcmds;
        for (uint32_t i = 0; i < header->ncmds && remaining >= sizeof(load_command); ++i) {
            const auto *cmd = reinterpret_cast<const load_command *>(bytes);
            if (cmd->cmdsize < sizeof(*cmd) || cmd->cmdsize > remaining) return;
            visit(cmd);
            remaining -= cmd->cmdsize;
            bytes += cmd->cmdsize;
        }
    }
    template<class Visit> void Sections(Visit visit) const {
        Commands([&](const load_command *cmd) {
            if (cmd->cmd != LC_SEGMENT_64 || cmd->cmdsize < sizeof(segment_command_64)) return;
            const auto *seg = reinterpret_cast<const segment_command_64 *>(cmd);
            if (seg->nsects > (cmd->cmdsize - sizeof(*seg)) / sizeof(section_64)) return;
            const auto *sections = reinterpret_cast<const section_64 *>(seg + 1);
            for (uint32_t i = 0; i < seg->nsects; ++i) {
                const auto &s = sections[i];
                if (s.addr >= seg->vmaddr && Inside(s.addr - seg->vmaddr, s.size, seg->vmsize)) visit(*seg, s);
            }
        });
    }
    const uint8_t *FileBytes(uint64_t off, uint64_t length) const {
        if (!linkedit || off < linkedit->fileoff) return nullptr;
        const uint64_t relative = off - linkedit->fileoff;
        if (!Inside(relative, length, std::min(linkedit->filesize, linkedit->vmsize))) return nullptr;
        return reinterpret_cast<const uint8_t *>(slide + linkedit->vmaddr + relative);
    }
    const char *LazyName(uint64_t index) const {
        if (!symbols || !dynamic || index >= dynamic->nindirectsyms) return nullptr;
        const auto *indirect = FileBytes(dynamic->indirectsymoff + index * sizeof(uint32_t), sizeof(uint32_t));
        if (!indirect) return nullptr;
        uint32_t sym = *reinterpret_cast<const uint32_t *>(indirect);
        if (sym >= symbols->nsyms) return nullptr;
        const auto *raw = FileBytes(symbols->symoff + uint64_t(sym) * sizeof(nlist_64), sizeof(nlist_64));
        if (!raw) return nullptr;
        auto str = reinterpret_cast<const nlist_64 *>(raw)->n_un.n_strx;
        if (str >= symbols->strsize) return nullptr;
        auto left = symbols->strsize - str;
        const auto *s = reinterpret_cast<const char *>(FileBytes(uint64_t(symbols->stroff) + str, left));
        return s && *s == '_' && std::memchr(s, 0, left) ? s + 1 : nullptr;
    }
};

// A const import page may have writable maximum protection. Touch only the
// matching data page in this task and restore its actual protection immediately.
// Serialize across concurrent dlopen / dyld image-added callbacks so threads
// touching slots on the same __DATA_CONST page never race on vm_protect state.
bool ReplaceImport(void **slot, void *observed, void *replacement) {
    std::lock_guard<std::mutex> lock(ProtectMutex());
    vm_address_t address = reinterpret_cast<vm_address_t>(slot), region = address;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info{};
    mach_msg_type_number_t n = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    auto task = mach_task_self();
    auto status = vm_region_64(task, &region, &size, VM_REGION_BASIC_INFO_64,
                               reinterpret_cast<vm_region_info_t>(&info), &n, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(task, object);
    if (status != KERN_SUCCESS || address < region || !Inside(address - region, sizeof(*slot), size) ||
        (info.protection & VM_PROT_EXECUTE) || !(info.max_protection & VM_PROT_WRITE)) return false;

    const bool reopen = !(info.protection & VM_PROT_WRITE);
    if (!reopen) {
        return __atomic_compare_exchange_n(slot, &observed, replacement, false, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
    }

    const auto page = address & ~(static_cast<vm_address_t>(vm_page_size) - 1);
    if (vm_protect(task, page, vm_page_size, false, info.protection | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
        return false;

    bool changed = false;
    if (__atomic_load_n(slot, __ATOMIC_ACQUIRE) == observed) {
        changed = (vm_write(task,
                            address,
                            reinterpret_cast<vm_offset_t>(&replacement),
                            static_cast<mach_msg_type_number_t>(sizeof(replacement))) == KERN_SUCCESS);
    }
    vm_protect(task, page, vm_page_size, false, info.protection);
    return changed;
}

void ImageAdded(const mach_header *mh, intptr_t slide) {
    Trace(AudioEvent::ImageVisited);
    // Skip our own dylib and dyld shared-cache system images (sealed/TPRO on modern Apple Silicon).
    if (!mh || mh == ownHeader || mh->magic != MH_MAGIC_64 || (mh->flags & MH_DYLIB_IN_CACHE) != 0) return;
    Image img{reinterpret_cast<const mach_header_64 *>(mh), slide};
    img.Commands([&](const load_command *cmd) {
        if (cmd->cmd == LC_SYMTAB && cmd->cmdsize >= sizeof(symtab_command))
            img.symbols = reinterpret_cast<const symtab_command *>(cmd);
        if (cmd->cmd == LC_DYSYMTAB && cmd->cmdsize >= sizeof(dysymtab_command))
            img.dynamic = reinterpret_cast<const dysymtab_command *>(cmd);
        if (cmd->cmd == LC_SEGMENT_64 && cmd->cmdsize >= sizeof(segment_command_64)) {
            auto seg = reinterpret_cast<const segment_command_64 *>(cmd);
            if (std::strncmp(seg->segname, "__LINKEDIT", 16) == 0) img.linkedit = seg;
        }
    });
    img.Sections([&](const segment_command_64 &seg, const section_64 &s) {
        if ((seg.initprot & VM_PROT_EXECUTE) && std::strncmp(s.sectname, "__stub_helper", 16) == 0) {
            img.helper = slide + s.addr; img.helperSize = s.size;
        }
    });
    img.Sections([&](const segment_command_64 &seg, const section_64 &s) {
        const auto type = s.flags & SECTION_TYPE;
        if (type != S_NON_LAZY_SYMBOL_POINTERS && type != S_LAZY_SYMBOL_POINTERS) return;
        if (!(seg.initprot & VM_PROT_READ) || (seg.initprot & VM_PROT_EXECUTE) ||
            std::strncmp(seg.segname, "__AUTH", 6) == 0 || std::strncmp(s.sectname, "__auth", 6) == 0) return;
        if ((s.addr % alignof(void *)) || s.size % sizeof(void *)) return;
        auto slots = reinterpret_cast<void **>(slide + s.addr);
        for (size_t j = 0; j < s.size / sizeof(void *); ++j) {
            void *value = __atomic_load_n(slots + j, __ATOMIC_ACQUIRE);
            const auto addr = reinterpret_cast<uintptr_t>(value);
            const char *lazy = nullptr;
            if (type == S_LAZY_SYMBOL_POINTERS && img.helper && addr >= img.helper && addr - img.helper < img.helperSize)
                lazy = img.LazyName(uint64_t(s.reserved1) + j);
            for (size_t k = 0; k < importCount; ++k) {
                const auto &entry = imports[k];
                if (entry.system != value && (!lazy || std::strcmp(lazy, entry.name))) continue;
                const bool changed = ReplaceImport(slots + j, value, entry.wrapper);
                Trace(changed ? AudioEvent::ImportRebound : AudioEvent::ImportReadOnly);
                break;
            }
        }
    });
}
} // namespace

void SymbolHook::Register(const AudioImport *entries, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        if (importCount >= std::size(imports)) {
            Trace(AudioEvent::ImportTableFull);
            break;
        }
        imports[importCount++] = entries[i];
    }
}

void SymbolHook::ObserveImages() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (importCount == 0) return;
        Dl_info info{};
        if (!dladdr(reinterpret_cast<void *>(&ImageAdded), &info)) return;
        ownHeader = info.dli_fbase;
        const AudioImport lookup = BindAudio("dlsym", &dlsym, &AudioLookup);
        Register(&lookup, 1);
        _dyld_register_func_for_add_image(ImageAdded);
    });
}
} // namespace spatial
