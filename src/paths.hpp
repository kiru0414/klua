#pragma once

#include <filesystem>

namespace klua::paths {

// XDG-aware directory layout (Linux & macOS). Environment overrides follow
// the XDG Base Directory Specification; the defaults match AGENTS.md.

std::filesystem::path home_dir();

// $XDG_CONFIG_HOME/klua or ~/.config/klua
std::filesystem::path config_dir();

// $XDG_DATA_HOME/klua/store or ~/.local/share/klua/store
std::filesystem::path store_dir();

// ~/.local/bin (symlink entrypoints; intentionally not XDG-overridable)
std::filesystem::path bin_dir();

// $XDG_CACHE_HOME/klua or ~/.cache/klua
std::filesystem::path cache_dir();

// $XDG_CACHE_HOME/klua/shards (cached registry shards)
std::filesystem::path shards_dir();

// Individual files inside config_dir().
std::filesystem::path user_init();       // init.lua
std::filesystem::path packages_file();   // packages.yaml
std::filesystem::path lock_file();       // packages.lock.yaml
std::filesystem::path taps_file();       // taps.yaml

// Cross-process mutex for state-changing commands (cache_dir()/klua.lock)
// and the compact rollback history (data dir/history.yaml).
std::filesystem::path process_lock_file();
std::filesystem::path history_file();

// Create a directory (and parents) if missing. Returns false on failure.
bool ensure_dir(const std::filesystem::path& dir);

} // namespace klua::paths
