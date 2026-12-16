#pragma once

#include <string>

namespace klua::locking {

// RAII advisory lock for state-changing commands. The lock file lives in the
// XDG cache directory and is shared by every klua process on this machine.
// Nested calls in one process are no-ops so dependency installs can reuse the
// command-level lock without deadlocking on a second descriptor.
class ProcessLock {
public:
    ProcessLock(const std::string& path, std::string& error);
    ~ProcessLock();

    ProcessLock(const ProcessLock&) = delete;
    ProcessLock& operator=(const ProcessLock&) = delete;

    bool ok() const { return ok_; }

private:
    int fd_ = -1;
    bool held_ = false;
    bool nested_ = false;
    bool ok_ = false;
};

} // namespace klua::locking
