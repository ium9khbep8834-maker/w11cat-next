// Opt-in performance diagnostics for w11cat.
// Disabled by default: when disabled, Scope() only performs one relaxed atomic
// load and Record/Add/Gauge return immediately. Enabled only while the file
// <dataDir>\perf.enable exists at worker initialization. Dumps are written to
// <dataDir>\perf-latest.json on request (<dataDir>\perf.dump) or shutdown; no
// per-call log lines are produced.
#pragma once
#include <cstdint>
#include <string>

namespace w11perf {

uint64_t NowUs();
bool Enabled();
void Init(std::wstring const& dataDir);
void Shutdown();
void Tick();
void ResetStats();

void Record(char const* path, uint64_t us, bool ok = true);
void Add(char const* path, uint64_t n);
void Gauge(char const* path, double value);

class Scope {
public:
    explicit Scope(char const* path) : path_(path), enabled_(Enabled()) {
        if (enabled_) start_ = NowUs();
    }
    ~Scope() {
        if (enabled_) Record(path_, NowUs() - start_, ok_);
    }
    void fail() { ok_ = false; }
    Scope(Scope const&) = delete;
    Scope& operator=(Scope const&) = delete;
private:
    char const* path_;
    bool enabled_;
    bool ok_ = true;
    uint64_t start_ = 0;
};

} // namespace w11perf
