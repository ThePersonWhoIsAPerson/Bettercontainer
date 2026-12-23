//
//  mac_adi.cpp
//  Union: Apple's Mac CoreADI (x86_64) under Unicorn, for on-device anisette.
//
//  Apple refuses Android ADI identities at Apple Account sign-in, so Union
//  runs the Mac library instead. C++ port of adi-core from
//  https://github.com/sacca97/os-findmy-e (native/adi-core), which is:
//
//  MIT License. Copyright (c) 2026 sacca
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions: The above copyright
//  notice and this permission notice shall be included in all copies or
//  substantial portions of the Software. THE SOFTWARE IS PROVIDED "AS IS",
//  WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
//  TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
//  NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE
//  FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
//  TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR
//  THE USE OR OTHER DEALINGS IN THE SOFTWARE.
//

#include "mac_adi.h"

#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include <algorithm>
#include <map>
#include <memory>
#include <mutex>
#include <random>
#include <set>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

#include <unicorn/unicorn.h>

namespace {

typedef std::vector<uint8_t> Bytes;

constexpr uint64_t kPage = 0x1000;
constexpr uint64_t kReturn = 0x40000000;
constexpr uint64_t kHeap = 0x40010000, kHeapSize = 0x01000000;
constexpr uint64_t kStack = 0x50000000, kStackSize = 0x00200000;
constexpr uint64_t kStub = 0x60000000, kStubSize = 0x20000;
constexpr uint64_t kData = 0x60020000, kDataSize = 0x20000;
constexpr uint64_t kScratch = 0x60040000, kScratchSize = 0x40000;
constexpr uint64_t kObject = 0x60080000, kObjectSize = 0x40000;
constexpr uint64_t kSlot = 0x10;
constexpr uint64_t kFail = UINT64_MAX;

// iTunes 12.8.3, CoreADI 4.19, x86_64 slice: offset of _vdfut768ig. Union
// checks the file's SHA-256 before it gets here.
constexpr uint64_t kDispatch = 0x979A0;

const char *const kStoreDir = "/Users/Shared/adi";

struct AdiError : std::runtime_error {
    int32_t code;
    AdiError(int32_t c, const std::string &m) : std::runtime_error(m), code(c) {}
};

std::string base64_encode(const uint8_t *p, size_t n) {
    static const char table[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    for (size_t i = 0; i < n; i += 3) {
        uint32_t v = (uint32_t)p[i] << 16 | (i + 1 < n ? (uint32_t)p[i + 1] << 8 : 0) | (i + 2 < n ? p[i + 2] : 0);
        out.push_back(table[v >> 18 & 63]);
        out.push_back(table[v >> 12 & 63]);
        out.push_back(i + 1 < n ? table[v >> 6 & 63] : '=');
        out.push_back(i + 2 < n ? table[v & 63] : '=');
    }
    return out;
}

[[noreturn]] void fail(const std::string &message) { throw AdiError(MAC_ADI_ERR_LOAD, message); }

void check(uc_err err, const char *what) {
    if (err != UC_ERR_OK) fail(std::string(what) + ": " + uc_strerror(err));
}

// MARK: Mach-O

struct Segment { uint64_t vmaddr, vmsize, fileoff, filesize; bool writable; };
struct Bind { uint64_t address; std::string symbol; int64_t addend; };

struct MachO {
    const Bytes &d;
    std::vector<Segment> segments;
    std::vector<Bind> binds;

    template <typename T> T at(size_t o) const {
        if (o > d.size() || d.size() - o < sizeof(T)) fail("CoreADI is truncated");
        T v;
        memcpy(&v, d.data() + o, sizeof(T));
        return v;
    }

    uint64_t uleb(size_t &o) const {
        uint64_t v = 0;
        for (unsigned shift = 0;; shift += 7) {
            uint8_t b = at<uint8_t>(o++);
            if (shift < 64) v |= (uint64_t)(b & 0x7F) << shift;
            if (!(b & 0x80)) return v;
        }
    }

    int64_t sleb(size_t &o) const {
        uint64_t v = 0;
        unsigned shift = 0;
        for (;;) {
            uint8_t b = at<uint8_t>(o++);
            if (shift < 64) v |= (uint64_t)(b & 0x7F) << shift;
            shift += 7;
            if (!(b & 0x80)) {
                if (shift < 64 && (b & 0x40)) v |= ~0ULL << shift;
                return (int64_t)v;
            }
        }
    }

    explicit MachO(const Bytes &image) : d(image) {
        if (at<uint32_t>(0) != 0xFEEDFACF) fail("CoreADI is not a 64-bit Mach-O");
        uint32_t ncmds = at<uint32_t>(16);
        uint32_t bind[2] = {0, 0}, lazy[2] = {0, 0};
        size_t off = 32;
        for (uint32_t i = 0; i < ncmds; i++) {
            uint32_t cmd = at<uint32_t>(off), size = at<uint32_t>(off + 4);
            if (size < 8) fail("CoreADI has a bad load command");
            if (cmd == 0x19) {
                segments.push_back({at<uint64_t>(off + 24), at<uint64_t>(off + 32), at<uint64_t>(off + 40),
                                    at<uint64_t>(off + 48), (at<uint32_t>(off + 60) & 2) != 0});
            } else if (cmd == 0x22 || cmd == 0x80000022) {
                bind[0] = at<uint32_t>(off + 16); bind[1] = at<uint32_t>(off + 20);
                lazy[0] = at<uint32_t>(off + 32); lazy[1] = at<uint32_t>(off + 36);
            }
            off += size;
        }
        read_binds(bind[0], bind[1], false);
        read_binds(lazy[0], lazy[1], true);
    }

    void read_binds(size_t o, size_t len, bool lazy) {
        size_t end = o + len, seg = 0;
        uint64_t seg_off = 0;
        int64_t addend = 0;
        std::string symbol;
        auto push = [&] {
            if (seg >= segments.size()) fail("CoreADI has a bad bind segment");
            binds.push_back({segments[seg].vmaddr + seg_off, symbol, addend});
        };
        while (o < end) {
            uint8_t byte = at<uint8_t>(o++), op = byte & 0xF0, imm = byte & 0x0F;
            switch (op) {
                case 0x00: if (!lazy) return; break;
                case 0x10: case 0x30: case 0x50: break;
                case 0x20: uleb(o); break;
                case 0x40:
                    symbol.clear();
                    while (char c = (char)at<uint8_t>(o++)) symbol.push_back(c);
                    break;
                case 0x60: addend = sleb(o); break;
                case 0x70: seg = imm; seg_off = uleb(o); break;
                case 0x80: seg_off += uleb(o); break;
                case 0x90: push(); seg_off += 8; break;
                case 0xA0: push(); seg_off += uleb(o) + 8; break;
                case 0xB0: push(); seg_off += (uint64_t)imm * 8 + 8; break;
                case 0xC0: {
                    uint64_t count = uleb(o), skip = uleb(o);
                    for (uint64_t i = 0; i < count; i++) { push(); seg_off += skip + 8; }
                    break;
                }
                default: fail("CoreADI has an unsupported bind opcode");
            }
        }
    }
};

std::string norm(const std::string &s) {
    size_t i = s.find_first_not_of('_');
    return i == std::string::npos ? "" : s.substr(i);
}

const std::set<std::string> kDataSymbols = {
    "stack_chk_guard", "kCFAllocatorDefault", "kCFBooleanFalse", "kCFBooleanTrue", "kCFErrorDomainOSStatus",
    "kCFURLFileSecurityKey", "kCFURLIsDirectoryKey", "kCFURLIsHiddenKey", "kCFURLTypeIdentifierKey", "kUTTypePlainText",
};

// MARK: Virtual Mac

class Vm;
typedef uint64_t (*Handler)(Vm &);

const std::unordered_map<std::string, Handler> &handlers();

class Vm {
public:
    uc_engine *uc = nullptr;
    std::map<std::string, Bytes> files;
    std::set<std::string> dirs{"/", "/Users", "/Users/Shared", kStoreDir};
    uint8_t host_uuid[16] = {0};
    std::string fault;

    struct Fd { std::string path; size_t off; };
    std::map<uint64_t, Fd> fds;
    std::map<uint64_t, std::string> urls;
    std::unordered_map<uint64_t, Handler> stubs;
    std::map<std::string, uint64_t> object_of, env_addr;
    std::map<uint64_t, std::string> key_by_object;
    uint64_t heap_cur = kHeap, scratch_cur = kScratch, obj_cur = kObject, next_url = kObject, next_fd = 3, errno_addr = 0;

    explicit Vm(const Bytes &image) {
        MachO macho(image);
        check(uc_open(UC_ARCH_X86, UC_MODE_64, &uc), "Emulator");
        try { load(image, macho); } catch (...) { uc_close(uc); uc = nullptr; throw; }
    }
    ~Vm() { if (uc) uc_close(uc); }
    Vm(const Vm &) = delete;
    Vm &operator=(const Vm &) = delete;

    void write(uint64_t a, const void *p, size_t n) { if (n) check(uc_mem_write(uc, a, p, n), "Emulator write"); }
    Bytes read(uint64_t a, size_t n) { Bytes b(n); if (n) check(uc_mem_read(uc, a, b.data(), n), "Emulator read"); return b; }
    uint64_t r64(uint64_t a) { uint64_t v = 0; check(uc_mem_read(uc, a, &v, 8), "Emulator read"); return v; }
    uint32_t r32(uint64_t a) { uint32_t v = 0; check(uc_mem_read(uc, a, &v, 4), "Emulator read"); return v; }
    void w64(uint64_t a, uint64_t v) { write(a, &v, 8); }
    void w32(uint64_t a, uint32_t v) { write(a, &v, 4); }

    uint64_t arg(int i) {
        static const int regs[6] = {UC_X86_REG_RDI, UC_X86_REG_RSI, UC_X86_REG_RDX, UC_X86_REG_RCX, UC_X86_REG_R8, UC_X86_REG_R9};
        uint64_t v = 0;
        uc_reg_read(uc, regs[i], &v);
        return v;
    }
    std::string cstr(uint64_t a) {
        std::string s;
        char c = 0;
        while (s.size() < 4096 && uc_mem_read(uc, a + s.size(), &c, 1) == UC_ERR_OK && c) s.push_back(c);
        return s;
    }
    uint64_t scratch(uint64_t size) {
        uint64_t a = scratch_cur;
        scratch_cur += (size + 0xF) & ~0xFULL;
        if (scratch_cur > kScratch + kScratchSize) fail("Request is too large");
        return a;
    }
    uint64_t error(uint32_t e) { w32(errno_addr, e); return kFail; }
    void stop(const std::string &why) { fault = why; uc_emu_stop(uc); }
    uint64_t object(const char *n) { auto it = object_of.find(n); return it == object_of.end() ? 0 : it->second; }

    void stat_into(uint64_t a, const std::string &path, bool dir, int64_t size) {
        uint32_t crc = ~0u;
        for (unsigned char c : path) {
            crc ^= c;
            for (int i = 0; i < 8; i++) crc = (crc >> 1) ^ (0xEDB88320u & (0u - (crc & 1)));
        }
        uint8_t b[144] = {0};
        auto put = [&](size_t o, auto v) { memcpy(b + o, &v, sizeof(v)); };
        put(0, (uint32_t)0x1000003);
        put(4, (uint16_t)((dir ? 0040000 : 0100000) | 0755));
        put(6, (uint16_t)(dir ? 2 : 1));
        put(8, (uint64_t)(0x10000 + (~crc & 0xFFFFF)));
        put(16, (uint32_t)501);
        put(20, (uint32_t)20);
        put(96, size);
        put(104, (int64_t)((size + 511) / 512));
        put(112, (int32_t)4096);
        write(a, b, sizeof(b));
    }

    uint64_t invoke(uint64_t address, uint64_t a0, uint64_t a1) {
        uint64_t rsp = kStack + kStackSize - 0x1000, zero = 0, rax = 0, rip = 0;
        uc_reg_write(uc, UC_X86_REG_RDI, &a0);
        uc_reg_write(uc, UC_X86_REG_RSI, &a1);
        w64(rsp, kReturn);
        uc_reg_write(uc, UC_X86_REG_RSP, &rsp);
        uc_reg_write(uc, UC_X86_REG_RBP, &zero);
        fault.clear();
        uc_err err = uc_emu_start(uc, address, kReturn, 0, 0);
        uc_reg_read(uc, UC_X86_REG_RIP, &rip);
        if (!fault.empty()) fail("Mac library stopped: " + fault);
        if (err != UC_ERR_OK || rip != kReturn) {
            char where[64];
            snprintf(where, sizeof(where), " at 0x%llx", (unsigned long long)rip);
            fail(std::string("Mac library stopped: ") + uc_strerror(err) + where);
        }
        uc_reg_read(uc, UC_X86_REG_RAX, &rax);
        return rax;
    }

private:
    static void on_stub(uc_engine *uc, uint64_t address, uint32_t, void *self) {
        Vm &vm = *(Vm *)self;
        auto it = vm.stubs.find(address);
        if (it == vm.stubs.end()) return;
        // Exceptions must not cross Unicorn's C frames.
        try {
            uint64_t v = it->second(vm);
            uc_reg_write(uc, UC_X86_REG_RAX, &v);
        } catch (const std::exception &e) {
            vm.stop(e.what());
        }
    }
    static bool on_fault(uc_engine *uc, uc_mem_type type, uint64_t address, int, int64_t, void *self) {
        uint64_t rip = 0;
        uc_reg_read(uc, UC_X86_REG_RIP, &rip);
        char m[96];
        snprintf(m, sizeof(m), "bad memory access %d at 0x%llx, rip 0x%llx", (int)type, (unsigned long long)address, (unsigned long long)rip);
        ((Vm *)self)->fault = m;
        return false;
    }

    void load(const Bytes &image, const MachO &macho) {
        const uint64_t regions[][2] = {{kReturn, kPage}, {kHeap, kHeapSize}, {kStack, kStackSize}, {kStub, kStubSize},
                                       {kData, kDataSize}, {kScratch, kScratchSize}, {kObject, kObjectSize}};
        for (auto &r : regions) check(uc_mem_map(uc, r[0], r[1], UC_PROT_ALL), "Emulator memory");
        for (auto &s : macho.segments) {
            uint64_t size = (s.vmsize + kPage - 1) / kPage * kPage;
            if (!size) continue;
            check(uc_mem_map(uc, s.vmaddr, size, UC_PROT_ALL), "CoreADI segment");
            if (s.fileoff > image.size() || image.size() - s.fileoff < s.filesize) fail("CoreADI segment is outside the file");
            write(s.vmaddr, image.data() + s.fileoff, s.filesize);
        }
        Bytes rets(kStubSize, 0xC3);
        write(kStub, rets.data(), rets.size());

        std::map<std::string, uint64_t> target;
        uint64_t i = 0;
        for (auto &b : macho.binds) {
            auto it = target.find(b.symbol);
            if (it == target.end()) {
                std::string n = norm(b.symbol);
                uint64_t a;
                if ((i + 1) * kSlot > kStubSize) fail("CoreADI imports too many symbols");
                if (kDataSymbols.count(n)) {
                    a = kData + i * kSlot;
                    uint64_t obj = kObject + i * kSlot;
                    w64(a, obj);
                    object_of[n] = obj;
                    key_by_object[obj] = n;
                } else {
                    a = kStub + i * kSlot;
                    auto h = handlers().find(n);
                    if (h != handlers().end()) stubs[a] = h->second;
                }
                i++;
                it = target.emplace(b.symbol, a).first;
            }
            w64(b.address, it->second + (uint64_t)b.addend);
        }
        obj_cur = kObject + i * kSlot;

        errno_addr = scratch(8);
        for (auto &e : std::map<std::string, std::string>{{"HOME", "/Users/union"}, {"USER", "union"}, {"TMPDIR", "/tmp/"}}) {
            uint64_t a = scratch(e.second.size() + 1);
            write(a, e.second.c_str(), e.second.size() + 1);
            env_addr[e.first] = a;
        }

        uc_hook hook;
        check(uc_hook_add(uc, &hook, UC_HOOK_CODE, (void *)on_stub, this, kStub, kStub + kStubSize - 1), "Emulator hook");
        check(uc_hook_add(uc, &hook, UC_HOOK_MEM_READ_UNMAPPED | UC_HOOK_MEM_WRITE_UNMAPPED | UC_HOOK_MEM_FETCH_UNMAPPED,
                          (void *)on_fault, this, 1, 0), "Emulator hook");
    }
};

void random_bytes(uint8_t *p, size_t n) {
    std::random_device rd;
    for (size_t i = 0; i < n; i++) p[i] = (uint8_t)rd();
}

template <uint64_t V> uint64_t ret(Vm &) { return V; }

uint64_t h_stat(Vm &vm) {
    std::string path = vm.cstr(vm.arg(0));
    auto f = vm.files.find(path);
    if (f != vm.files.end()) { vm.stat_into(vm.arg(1), path, false, (int64_t)f->second.size()); return 0; }
    if (vm.dirs.count(path)) { vm.stat_into(vm.arg(1), path, true, 0); return 0; }
    return vm.error(2);
}

const std::unordered_map<std::string, Handler> &handlers() {
    static const std::unordered_map<std::string, Handler> table = {
        {"stack_chk_fail", [](Vm &vm) -> uint64_t { vm.stop("stack check failed"); return 0; }},
        {"pthread_rwlock_init", ret<0>}, {"pthread_rwlock_rdlock", ret<0>}, {"pthread_rwlock_wrlock", ret<0>},
        {"pthread_rwlock_unlock", ret<0>}, {"pthread_rwlock_destroy", ret<0>},
        {"getuid", ret<501>}, {"umask", ret<0022>},
        {"arc4random", [](Vm &) -> uint64_t { uint32_t v; random_bytes((uint8_t *)&v, 4); return v; }},
        {"arc4random_buf", [](Vm &vm) -> uint64_t {
            Bytes b((size_t)std::min<uint64_t>(vm.arg(1), 0x10000));
            random_bytes(b.data(), b.size());
            vm.write(vm.arg(0), b.data(), b.size());
            return 0;
        }},
        {"gethostuuid", [](Vm &vm) -> uint64_t { vm.write(vm.arg(0), vm.host_uuid, 16); return 0; }},
        {"gettimeofday", [](Vm &vm) -> uint64_t {
            struct timeval tv;
            gettimeofday(&tv, nullptr);
            if (uint64_t a = vm.arg(0)) { vm.w64(a, (uint64_t)tv.tv_sec); vm.w64(a + 8, (uint64_t)tv.tv_usec); }
            return 0;
        }},
        {"error", [](Vm &vm) -> uint64_t { return vm.errno_addr; }},
        {"objc_msgSend", [](Vm &vm) -> uint64_t {
            std::string sel = vm.cstr(vm.arg(1));
            if (sel == "processInfo") { uint64_t a = vm.obj_cur; vm.obj_cur += 0x100; return a; }
            if (sel == "operatingSystem") return 0x0D;
            return sel == "isOperatingSystemAtLeastVersion:" ? 1 : 0;
        }},
        {"NSVersionOfRunTimeLibrary", ret<0x100000000>},
        {"CFErrorGetCode", ret<0>}, {"CFErrorGetDomain", ret<0>}, {"CFRelease", ret<0>},
        {"CSBackupIsItemExcluded", ret<0>}, {"notify_post", ret<0>},
        {"CSBackupSetItemExcluded", ret<1>}, {"CFFileSecuritySetMode", ret<1>}, {"CFURLSetResourcePropertyForKey", ret<1>},
        {"malloc", [](Vm &vm) -> uint64_t {
            // Nothing is freed: every request gets a fresh emulator.
            uint64_t want = vm.arg(0), size = ((want < 0x20 ? 0x20 : want) + 0xF) & ~0xFULL, a = vm.heap_cur;
            if (want > kHeapSize || a + size > kHeap + kHeapSize) { vm.stop("out of memory"); return 0; }
            vm.heap_cur = a + size;
            return a;
        }},
        {"free", ret<0>}, {"fchmod", ret<0>}, {"fcntl", ret<0>}, {"lockf", ret<0>},
        {"open", [](Vm &vm) -> uint64_t {
            std::string path = vm.cstr(vm.arg(0));
            uint64_t flags = vm.arg(1);
            auto f = vm.files.find(path);
            if (f != vm.files.end()) { if (flags & 0x400) f->second.clear(); }
            else if (flags & 0x200) vm.files[path] = {};
            else return vm.error(vm.dirs.count(path) ? 21 : 2);
            vm.fds[vm.next_fd] = {path, 0};
            return vm.next_fd++;
        }},
        {"close", [](Vm &vm) -> uint64_t { vm.fds.erase(vm.arg(0)); return 0; }},
        {"read", [](Vm &vm) -> uint64_t {
            auto fd = vm.fds.find(vm.arg(0));
            if (fd == vm.fds.end()) return vm.error(9);
            const Bytes &data = vm.files[fd->second.path];
            size_t start = std::min(fd->second.off, data.size());
            size_t n = (size_t)std::min<uint64_t>(vm.arg(2), data.size() - start);
            vm.write(vm.arg(1), data.data() + start, n);
            fd->second.off += n;
            return n;
        }},
        {"write", [](Vm &vm) -> uint64_t {
            auto fd = vm.fds.find(vm.arg(0));
            if (fd == vm.fds.end()) return vm.error(9);
            uint64_t n = vm.arg(2);
            if (n > kHeapSize) return vm.error(22);
            Bytes payload = vm.read(vm.arg(1), (size_t)n);
            Bytes &data = vm.files[fd->second.path];
            size_t end = fd->second.off + payload.size();
            if (end > data.size()) data.resize(end, 0);
            std::copy(payload.begin(), payload.end(), data.begin() + (long)fd->second.off);
            fd->second.off = end;
            return n;
        }},
        {"lstat$INODE64", h_stat}, {"stat$INODE64", h_stat},
        {"fstat$INODE64", [](Vm &vm) -> uint64_t {
            auto fd = vm.fds.find(vm.arg(0));
            if (fd == vm.fds.end()) return vm.error(9);
            vm.stat_into(vm.arg(1), fd->second.path, false, (int64_t)vm.files[fd->second.path].size());
            return 0;
        }},
        {"statfs$INODE64", [](Vm &vm) -> uint64_t {
            Bytes raw(2168, 0);
            uint32_t v = 0x1000003;
            memcpy(raw.data(), &v, 4);
            vm.write(vm.arg(1), raw.data(), raw.size());
            return 0;
        }},
        {"mkdir", [](Vm &vm) -> uint64_t {
            std::string path = vm.cstr(vm.arg(0));
            if (vm.files.count(path) || !vm.dirs.insert(path).second) return vm.error(17);
            return 0;
        }},
        {"unlink", [](Vm &vm) -> uint64_t { return vm.files.erase(vm.cstr(vm.arg(0))) ? 0 : vm.error(2); }},
        {"chmod", [](Vm &vm) -> uint64_t {
            std::string path = vm.cstr(vm.arg(0));
            return vm.files.count(path) || vm.dirs.count(path) ? 0 : vm.error(2);
        }},
        {"ftruncate", [](Vm &vm) -> uint64_t {
            auto fd = vm.fds.find(vm.arg(0));
            if (fd == vm.fds.end()) return vm.error(9);
            if (vm.arg(1) > kHeapSize) return vm.error(22);
            vm.files[fd->second.path].resize((size_t)vm.arg(1), 0);
            return 0;
        }},
        {"getenv", [](Vm &vm) -> uint64_t {
            auto e = vm.env_addr.find(vm.cstr(vm.arg(0)));
            return e == vm.env_addr.end() ? 0 : e->second;
        }},
        {"CFURLCreateFromFileSystemRepresentation", [](Vm &vm) -> uint64_t {
            Bytes b = vm.read(vm.arg(1), (size_t)std::min<uint64_t>(vm.arg(2), 4096));
            vm.next_url += 0x10;
            vm.urls[vm.next_url] = std::string(b.begin(), b.end());
            return vm.next_url;
        }},
        {"CFURLCopyResourcePropertyForKey", [](Vm &vm) -> uint64_t {
            auto key = vm.key_by_object.find(vm.arg(1));
            if (key == vm.key_by_object.end()) return 0;
            const std::string &k = key->second;
            uint64_t v;
            if (k == "kCFURLIsDirectoryKey") v = vm.object(vm.dirs.count(vm.urls[vm.arg(0)]) ? "kCFBooleanTrue" : "kCFBooleanFalse");
            else if (k == "kCFURLIsHiddenKey") v = vm.object("kCFBooleanFalse");
            else if (k == "kCFURLFileSecurityKey" || k == "kCFURLTypeIdentifierKey") v = kObject;
            else return 0;
            vm.w64(vm.arg(2), v);
            return 1;
        }},
    };
    return table;
}

// MARK: CoreADI calls

struct Message {
    Bytes b;
    Message &u32(uint32_t v) { for (int i = 3; i >= 0; i--) b.push_back((uint8_t)(v >> (i * 8))); return *this; }
    Message &u64(uint64_t v) { for (int i = 7; i >= 0; i--) b.push_back((uint8_t)(v >> (i * 8))); return *this; }
};

constexpr uint32_t kInitialize = 0x12DB31C5, kIsProvisioned = 0xB0EDA7AF, kProvisioningStart = 0x716BD86C,
                   kProvisioningEnd = 0x0B2B3196, kSetRouting = 0x632B8D6E, kGetRouting = 0x85FE63B0, kRequestOTP = 0xCFE0B46A;
constexpr uint64_t kDsid = (uint64_t)-2;

struct CoreADI {
    Vm vm;
    CoreADI(const Bytes &image, const uint8_t *uuid) : vm(image) { memcpy(vm.host_uuid, uuid, 16); }

    /// The operation's status: 0, or a negative ADI error.
    int32_t call(uint32_t code, const Message &m = {}) {
        Bytes buf(std::max<size_t>(0x800, 8 + m.b.size()), 0);
        buf[3] = 1;
        buf[7] = 1;
        std::copy(m.b.begin(), m.b.end(), buf.begin() + 8);
        uint64_t a = vm.scratch(buf.size()), params = vm.scratch(0x20);
        vm.write(a, buf.data(), buf.size());
        uint8_t zero[0x20] = {0};
        vm.write(params, zero, sizeof(zero));
        vm.w64(params, a);
        vm.w32(params + 8, (uint32_t)(8 + m.b.size()));
        vm.w32(params + 12, 4);
        int32_t rc = (int32_t)vm.invoke(kDispatch, code, params);
        Bytes r = vm.read(a, 4);
        int32_t result = (int32_t)((uint32_t)r[0] << 24 | (uint32_t)r[1] << 16 | (uint32_t)r[2] << 8 | r[3]);
        return rc < 0 ? rc : result;
    }
    void require(const char *what, int32_t r) {
        if (r < 0) throw AdiError(r, std::string(what) + " failed: " + std::to_string(r));
    }
    uint64_t cell() { uint64_t a = vm.scratch(8); vm.w64(a, 0); return a; }
    uint64_t input(const uint8_t *p, size_t n) { uint64_t a = vm.scratch(n < 16 ? 16 : n); vm.write(a, p, n); return a; }
    Bytes slice(uint64_t ptr, uint64_t len) {
        uint64_t p = vm.r64(ptr);
        uint32_t n = vm.r32(len);
        if (n > 0x10000) fail("Mac library returned bad data");
        return p && n ? vm.read(p, n) : Bytes();
    }
};

std::mutex g_mutex;
std::unique_ptr<CoreADI> g_provisioning;

std::string escape(const std::string &s) {
    std::string o;
    for (char c : s) {
        if (c == '"' || c == '\\') o.push_back('\\');
        if ((unsigned char)c >= 32) o.push_back(c);
    }
    return o;
}

Bytes read_file(const std::string &path) {
    Bytes b;
    FILE *f = fopen(path.c_str(), "rb");
    if (!f) fail("Could not read " + path);
    uint8_t chunk[16384];
    while (size_t n = fread(chunk, 1, sizeof(chunk), f)) b.insert(b.end(), chunk, chunk + n);
    fclose(f);
    return b;
}

void load_store(Vm &vm, const std::string &dir) {
    DIR *d = opendir(dir.c_str());
    if (!d) return;
    while (struct dirent *e = readdir(d)) {
        std::string n = e->d_name;
        size_t dot = n.rfind(".store");
        if (dot == std::string::npos || dot == 0 || dot + 6 != n.size()) continue;
        vm.files[std::string(kStoreDir) + "/" + n.substr(0, dot)] = read_file(dir + "/" + n);
    }
    closedir(d);
}

void save_store(Vm &vm, const std::string &dir) {
    mkdir(dir.c_str(), 0700);
    std::string prefix = std::string(kStoreDir) + "/";
    for (auto &f : vm.files) {
        if (f.first.rfind(prefix, 0) != 0) continue;
        std::string n = f.first.substr(prefix.size());
        // A whole-machine adi.pb would hide the per-user store that sign-in uses.
        if (n.empty() || n == "adi.pb" || n.find('/') != std::string::npos) continue;
        std::string path = dir + "/" + n + ".store", tmp = path + ".tmp";
        FILE *o = fopen(tmp.c_str(), "wb");
        if (!o) fail("Could not save the anisette identity");
        bool ok = fwrite(f.second.data(), 1, f.second.size(), o) == f.second.size();
        ok = fclose(o) == 0 && ok;
        if (!ok || rename(tmp.c_str(), path.c_str()) != 0) fail("Could not save the anisette identity");
    }
}

template <typename F> int32_t guarded(char **out, F body) {
    if (!out) return -1;
    std::lock_guard<std::mutex> lock(g_mutex);
    int32_t code = 0;
    std::string json;
    try {
        json = body();
    } catch (const AdiError &e) {
        code = e.code;
        json = "{\"error\":\"" + escape(e.what()) + "\"}";
    } catch (const std::exception &e) {
        code = MAC_ADI_ERR_LOAD;
        json = "{\"error\":\"" + escape(e.what()) + "\"}";
    }
    *out = strdup(json.c_str());
    return code;
}

std::unique_ptr<CoreADI> open_adi(const char *library, const char *store, const uint8_t *uuid) {
    std::unique_ptr<CoreADI> adi(new CoreADI(read_file(library), uuid));
    load_store(adi->vm, store);
    adi->require("Initialize", adi->call(kInitialize));
    return adi;
}

} // namespace

extern "C" {

int32_t mac_adi_headers(const char *library, const char *store_dir, const uint8_t *host_uuid, char **out_json) {
    return guarded(out_json, [&]() -> std::string {
        auto adi = open_adi(library, store_dir, host_uuid);
        if (adi->call(kIsProvisioned, Message().u64(kDsid)) != 0) throw AdiError(MAC_ADI_ERR_NOT_PROVISIONED, "Not provisioned");
        uint64_t mp = adi->cell(), ml = adi->cell(), op = adi->cell(), ol = adi->cell(), rp = adi->cell();
        adi->require("RequestOTP", adi->call(kRequestOTP, Message().u64(kDsid).u64(mp).u64(ml).u64(op).u64(ol)));
        Bytes mid = adi->slice(mp, ml), otp = adi->slice(op, ol);
        if (mid.empty() || otp.empty()) fail("Mac library returned no anisette data");
        adi->require("GetIDMSRouting", adi->call(kGetRouting, Message().u64(kDsid).u64(rp)));
        uint64_t routing = adi->vm.r64(rp);
        save_store(adi->vm, store_dir);
        return "{\"X-Apple-I-MD\":\"" + base64_encode(otp.data(), otp.size()) + "\",\"X-Apple-I-MD-M\":\"" +
               base64_encode(mid.data(), mid.size()) + "\",\"X-Apple-I-MD-RINFO\":\"" + std::to_string(routing) + "\"}";
    });
}

int32_t mac_adi_provision_start(const char *library, const char *store_dir, const uint8_t *host_uuid,
                                const uint8_t *spim, uint32_t spim_len, char **out_json) {
    return guarded(out_json, [&]() -> std::string {
        g_provisioning.reset();
        auto adi = open_adi(library, store_dir, host_uuid);
        uint64_t in = adi->input(spim, spim_len), cp = adi->cell(), cl = adi->cell(), sp = adi->cell();
        adi->require("ProvisioningStart",
                     adi->call(kProvisioningStart, Message().u64(kDsid).u64(in).u32(spim_len).u64(cp).u64(cl).u64(sp)));
        Bytes cpim = adi->slice(cp, cl);
        uint32_t session = adi->vm.r32(sp);
        if (cpim.empty()) fail("Mac library returned no provisioning data");
        g_provisioning = std::move(adi);
        return "{\"cpim_base64\":\"" + base64_encode(cpim.data(), cpim.size()) + "\",\"session\":" + std::to_string(session) + "}";
    });
}

int32_t mac_adi_provision_end(const char *store_dir, uint32_t session, const uint8_t *ptm, uint32_t ptm_len,
                              const uint8_t *tk, uint32_t tk_len, uint64_t routing, char **out_json) {
    return guarded(out_json, [&]() -> std::string {
        std::unique_ptr<CoreADI> adi = std::move(g_provisioning);
        if (!adi) fail("No provisioning in progress");
        uint64_t p = adi->input(ptm, ptm_len), t = adi->input(tk, tk_len);
        adi->require("ProvisioningEnd", adi->call(kProvisioningEnd, Message().u32(session).u64(p).u32(ptm_len).u64(t).u32(tk_len)));
        adi->require("SetIDMSRouting", adi->call(kSetRouting, Message().u64(kDsid).u64(routing)));
        save_store(adi->vm, store_dir);
        return "{}";
    });
}

void mac_adi_reset(void) {
    std::lock_guard<std::mutex> lock(g_mutex);
    g_provisioning.reset();
}

}
