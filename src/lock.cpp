#include "lock.hpp"

#include <cerrno>
#include <cstring>
#include <filesystem>
#include <fcntl.h>
#include <iostream>
#include <sys/file.h>
#include <unistd.h>

namespace klua::locking {

namespace {

// CLI commands are single-threaded; dependency installs call the Lua helper
// recursively and must not try to re-acquire the same advisory lock.
int lock_depth = 0;

} // namespace

ProcessLock::ProcessLock(const std::string& path, std::string& error) {
    if (lock_depth > 0) {
        nested_ = true;
        ok_ = true;
        return;
    }

    const std::filesystem::path file{path};
    std::error_code ec;
    if (file.has_parent_path()) {
        std::filesystem::create_directories(file.parent_path(), ec);
        if (ec) {
            error = "could not create lock directory: " + file.parent_path().string();
            return;
        }
    }

    fd_ = ::open(file.c_str(), O_CREAT | O_RDWR, 0600);
    if (fd_ < 0) {
        error = "could not open lock file " + path + ": " + std::strerror(errno);
        return;
    }

    if (::flock(fd_, LOCK_EX | LOCK_NB) != 0) {
        if (errno != EWOULDBLOCK && errno != EAGAIN) {
            error = std::string{"could not acquire lock: "} + std::strerror(errno);
            ::close(fd_);
            fd_ = -1;
            return;
        }
        std::cout << "Waiting for lock..." << std::endl;
        if (::flock(fd_, LOCK_EX) != 0) {
            error = std::string{"could not acquire lock: "} + std::strerror(errno);
            ::close(fd_);
            fd_ = -1;
            return;
        }
    }

    held_ = true;
    ok_ = true;
    ++lock_depth;
}

ProcessLock::~ProcessLock() {
    if (!held_) {
        return;
    }
    ::flock(fd_, LOCK_UN);
    ::close(fd_);
    if (lock_depth > 0) {
        --lock_depth;
    }
}

} // namespace klua::locking
