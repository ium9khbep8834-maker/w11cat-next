// DLL lifecycle decisions shared by the real lifecycle implementation and the
// offline unit tests. Pure header: no Windows/WinRT dependencies.
#pragma once

namespace w11life {

enum class State : int {
    Unloaded = 0,
    Initializing = 1,
    Running = 2,
    Stopping = 3,   // uninstall requested, worker stop / hooks teardown in progress
    Stopped = 4,    // uninstall completed: worker joined, hooks removed, log closed
    Failed = 5,     // uninstall incomplete (worker timeout / hooks busy / MH_Uninitialize failed); retryable
};

struct UninstallPlan {
    bool alreadyDone = false;   // Unloaded or Stopped: nothing to stop
    bool signalStop = false;
    bool disableHooks = false;
    bool stopUi = false;
    bool waitWorker = false;
    bool finalize = false;      // wait for hook callbacks, MH_Uninitialize, close log
};

inline UninstallPlan PlanUninstall(State s) {
    switch (s) {
        case State::Unloaded:
            return UninstallPlan{true, false, false, false, false, false};
        case State::Stopped:
            return UninstallPlan{true, false, false, false, false, true};
        case State::Initializing:
        case State::Running:
        case State::Stopping:
        case State::Failed:
        default:
            return UninstallPlan{false, true, true, true, true, true};
    }
}

// Re-initialization is only allowed after the previous run is fully torn down.
inline bool CanInitialize(State s) {
    return s == State::Unloaded || s == State::Stopped;
}

// Streaming state machine used by unit tests (mirrors the real code paths).
class LifecycleCore {
public:
    State Current() const { return state_; }
    bool BeginInitialize() {
        if (!CanInitialize(state_)) return false;
        state_ = State::Initializing;
        return true;
    }
    void MarkRunning() { if (state_ == State::Initializing) state_ = State::Running; }
    void AbortInitialize() { if (state_ == State::Initializing) state_ = State::Unloaded; }
    void WorkerCrashed() {
        if (state_ == State::Running || state_ == State::Initializing) state_ = State::Failed;
    }
    bool BeginUninstall() {
        if (state_ == State::Unloaded || state_ == State::Stopped) return false;
        state_ = State::Stopping;
        return true;
    }
    // Returns whether the uninstall completed; on timeout/failure state becomes Failed
    // (retryable; worker handle must be retained by caller).
    bool CompleteUninstall(bool workerExited, bool hooksIdle, bool hooksRemoved) {
        if (state_ != State::Stopping && state_ != State::Failed) return false;
        if (workerExited && hooksIdle && hooksRemoved) {
            state_ = State::Stopped;
            return true;
        }
        state_ = State::Failed;
        return false;
    }
    void OnWorkerExitSignal(bool exited) {
        // A timed-out wait does not change Stopping -> Failed until decided.
        if (!exited && (state_ == State::Stopping || state_ == State::Failed)) state_ = State::Failed;
    }
private:
    State state_ = State::Unloaded;
};

} // namespace w11life
