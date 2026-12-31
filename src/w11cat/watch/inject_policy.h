// Small pure policy helpers shared by the watcher, the PowerShell injector
// helper and unit tests.
#pragma once
#include <windows.h>

namespace w11policy {

// Remote parameter memory may only be released after we have proof the remote
// thread has finished (WAIT_OBJECT_0). On WAIT_TIMEOUT the thread may still be
// reading the path string, so freeing it would be a use-after-free.
inline bool ShouldFreeRemoteMemoryAfterWait(DWORD waitResult) {
    return waitResult == WAIT_OBJECT_0;
}

inline bool IsWaitTimeout(DWORD waitResult) {
    return waitResult == WAIT_TIMEOUT;
}

inline bool IsWaitFailed(DWORD waitResult) {
    return waitResult == WAIT_FAILED;
}

// What to do with a deferred remote-memory cleanup record.
//  - WaitFinished:       remote thread provably ended and process alive -> free remote memory, close handles, drop record.
//  - DropProcessGone:    target process no longer exists (or pid reused) -> memory is gone with the process; close handles, drop record.
//  - Retain:             cannot prove the thread ended (WAIT_TIMEOUT / WAIT_FAILED / unexpected) and process alive -> keep handles + memory record for a later retry.
enum class PendingCleanupAction { WaitFinished, DropProcessGone, Retain };

inline PendingCleanupAction DecidePendingCleanup(DWORD waitResult, bool processGone) {
    if (processGone) return PendingCleanupAction::DropProcessGone;
    if (waitResult == WAIT_OBJECT_0) return PendingCleanupAction::WaitFinished;
    // WAIT_TIMEOUT, WAIT_FAILED and any unexpected result: target is still alive,
    // the remote thread may still use the buffer; never free, never drop the record.
    return PendingCleanupAction::Retain;
}

// Startup decision for the resident watcher's single-instance mutex.
//  - mutex handle NULL            -> the mutex could not be created: log error and exit non-zero
//                                    (never keep running without the single-instance guarantee).
//  - ERROR_ALREADY_EXISTS          -> another watcher of this install dir owns it: exit 0 normally.
//  - otherwise                     -> we own the mutex: keep the handle for the process lifetime.
enum class WatcherStartup { Run, ExitAlreadyRunning, ExitMutexError };

inline WatcherStartup DecideWatcherStartup(void* mutexHandle, unsigned long lastError) {
    if (!mutexHandle) return WatcherStartup::ExitMutexError;
    if (lastError == ERROR_ALREADY_EXISTS) return WatcherStartup::ExitAlreadyRunning;
    return WatcherStartup::Run;
}

// Result of a wait for a synchronously-created remote thread.
//  - Finished:            WAIT_OBJECT_0 -> inspect exit code, verify module, free remote memory.
//  - RetainForCleanup:    WAIT_TIMEOUT / WAIT_FAILED / unexpected -> keep a PendingCleanup record
//                         (handles + remote memory) instead of dropping it; retry later.
inline bool ShouldRetainAfterWait(DWORD waitResult) {
    return waitResult != WAIT_OBJECT_0;
}

} // namespace w11policy
