# Contributing to klua

Thank you for your interest in contributing to `klua`!

## Development Setup

### Prerequisites
- CMake 3.16+ and a C++17 compiler
- OpenSSL development libraries
  - **Ubuntu / Debian**: `sudo apt-get install -y libssl-dev unzip`
  - **macOS**: `brew install openssl@3`

### Build

**Linux:**
```bash
cmake -S . -B build -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_BUILD_TYPE=Release
cmake --build build -j 4
