// SPDX-License-Identifier: AGPL-3.0-or-later

#include "my_application.h"

#include <dirent.h>
#include <limits.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <string>

namespace {

constexpr const char* kApplicationId = "space.opensocial.rarounic";
constexpr const char* kRendererModeFile = "linux_renderer_mode.txt";

bool PathExists(const std::string& path) {
  struct stat st;
  return ::stat(path.c_str(), &st) == 0;
}

bool DirExists(const std::string& path) {
  struct stat st;
  return ::stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

std::string GetExecutableDir() {
  char buf[PATH_MAX];
  ssize_t len = ::readlink("/proc/self/exe", buf, sizeof(buf) - 1);
  if (len <= 0) return "";
  buf[len] = '\0';
  std::string full(buf);
  std::size_t slash = full.find_last_of('/');
  if (slash == std::string::npos) return "";
  return full.substr(0, slash);
}

// Mirrors Dart's `resolveAppDataDirectory()` precedence so normal & portable
// Linux builds share the exact same renderer preference file.
std::string ResolveDataDir() {
  const char* env_dir = std::getenv("RAROUNIC_DATA_DIR");
  if (env_dir && env_dir[0] != '\0') {
    return std::string(env_dir);
  }

  std::string exe_dir = GetExecutableDir();
  if (!exe_dir.empty()) {
    std::string marker = exe_dir + "/portable.txt";
    std::string portable_dir = exe_dir + "/RarounicData";
    if (PathExists(marker) || DirExists(portable_dir)) {
      return portable_dir;
    }
  }

  const char* xdg_data = std::getenv("XDG_DATA_HOME");
  if (xdg_data && xdg_data[0] != '\0') {
    return std::string(xdg_data) + "/" + kApplicationId;
  }

  const char* home = std::getenv("HOME");
  if (home && home[0] != '\0') {
    return std::string(home) + "/.local/share/" + kApplicationId;
  }
  return "";
}

std::string TrimAscii(const std::string& input) {
  std::size_t start = 0;
  while (start < input.size() &&
         (input[start] == ' ' || input[start] == '\t' ||
          input[start] == '\r' || input[start] == '\n')) {
    ++start;
  }
  std::size_t end = input.size();
  while (end > start &&
         (input[end - 1] == ' ' || input[end - 1] == '\t' ||
          input[end - 1] == '\r' || input[end - 1] == '\n')) {
    --end;
  }
  return input.substr(start, end - start);
}

std::string ReadSavedRendererMode() {
  std::string data_dir = ResolveDataDir();
  if (data_dir.empty()) return "auto";

  std::ifstream in(data_dir + "/" + kRendererModeFile);
  if (!in.is_open()) return "auto";

  std::string line;
  if (!std::getline(in, line)) return "auto";

  std::string val = TrimAscii(line);
  if (val == "software" || val == "gpu" || val == "auto") {
    return val;
  }
  return "auto";
}

bool IsRunningUnderX11() {
  const char* wayland = std::getenv("WAYLAND_DISPLAY");
  if (wayland && wayland[0] != '\0') return false;
  const char* xdg_session = std::getenv("XDG_SESSION_TYPE");
  if (xdg_session && std::strcmp(xdg_session, "wayland") == 0) return false;
  return true;
}

// Detects the open-source NVIDIA `nouveau` kernel DRM driver, which is known
// to trigger Xorg/Mesa Glamor SIGSEGV crashes under X11 with OpenGL apps.
bool HasNouveauDrmDriver() {
  DIR* dir = ::opendir("/sys/class/drm");
  if (!dir) return false;

  bool found = false;
  struct dirent* ent = nullptr;
  while ((ent = ::readdir(dir)) != nullptr) {
    if (std::strncmp(ent->d_name, "card", 4) != 0) continue;
    // Skip connector entries like "card0-HDMI-A-1"; only inspect card0, card1...
    if (std::strchr(ent->d_name, '-') != nullptr) continue;

    std::string uevent_path =
        std::string("/sys/class/drm/") + ent->d_name + "/device/uevent";
    std::ifstream in(uevent_path);
    if (!in.is_open()) continue;

    std::string line;
    while (std::getline(in, line)) {
      if (TrimAscii(line) == "DRIVER=nouveau") {
        found = true;
        break;
      }
    }
    if (found) break;
  }

  ::closedir(dir);
  return found;
}

// Configures OpenGL rendering before GTK/Mesa initializes.
// Precedence: CLI flags > explicit LIBGL_ALWAYS_SOFTWARE env > saved pref > auto Nouveau/X11 guard.
void ConfigureLinuxRenderer(int argc, char** argv) {
  for (int i = 1; i < argc; ++i) {
    if (!argv[i]) continue;
    if (std::strcmp(argv[i], "--software-gl") == 0) {
      ::setenv("LIBGL_ALWAYS_SOFTWARE", "1", 1);
      ::setenv("RAROUNIC_RENDERER_ACTIVE", "software_cli", 1);
      return;
    }
    if (std::strcmp(argv[i], "--gpu") == 0 ||
        std::strcmp(argv[i], "--force-gpu") == 0) {
      ::setenv("RAROUNIC_RENDERER_ACTIVE", "gpu_cli", 1);
      return;
    }
  }

  const char* env_sw = std::getenv("LIBGL_ALWAYS_SOFTWARE");
  if (env_sw && env_sw[0] != '\0') {
    bool is_sw = (std::strcmp(env_sw, "1") == 0 ||
                  std::strcmp(env_sw, "true") == 0);
    ::setenv("RAROUNIC_RENDERER_ACTIVE", is_sw ? "software_env" : "gpu_env", 1);
    return;
  }

  std::string mode = ReadSavedRendererMode();
  if (mode == "software") {
    ::setenv("LIBGL_ALWAYS_SOFTWARE", "1", 1);
    ::setenv("RAROUNIC_RENDERER_ACTIVE", "software_pref", 1);
    return;
  }
  if (mode == "gpu") {
    ::setenv("RAROUNIC_RENDERER_ACTIVE", "gpu_pref", 1);
    return;
  }

  if (IsRunningUnderX11() && HasNouveauDrmDriver()) {
    ::setenv("LIBGL_ALWAYS_SOFTWARE", "1", 1);
    ::setenv("RAROUNIC_RENDERER_ACTIVE", "software_auto_nouveau", 1);
    std::fprintf(
        stderr,
        "[Rarounic] Nouveau DRM driver detected under X11; enabling "
        "LIBGL_ALWAYS_SOFTWARE=1 to prevent Xorg/Mesa Glamor crashes. "
        "Pass --gpu or switch Renderer in Settings to override.\n");
    return;
  }

  ::setenv("RAROUNIC_RENDERER_ACTIVE", "gpu_auto", 1);
}

}  // namespace

int main(int argc, char** argv) {
  ConfigureLinuxRenderer(argc, argv);
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
