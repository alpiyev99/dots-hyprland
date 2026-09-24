# This script is meant to be sourced.
# It's not for directly running.
# shellcheck shell=bash

# alpiyev: hypr, quickshell, zed keymap and user units live in this repo and are linked,
# not copied — an edit on any machine is an edit in git. The machine profile is
# dots/.config/hypr/hosts/<host>, selected by the symlink dots/.config/hypr/host.

printf "${STY_CYAN}[$0]: 4. Linking configs, host profile \"${ALPIYEV_HOST}\", hyprwssync\n${STY_RST}"

ALPIYEV_BACKUP_SUFFIX="pre-alpiyev.$(date +%Y%m%d-%H%M%S)"

# Point $2 at $1. An existing file/dir (not already our link) is moved aside, never deleted.
function alpiyev_link(){
  local src="$1" dst="$2"
  x mkdir -p "$(dirname "$dst")"
  if [[ -L "$dst" && "$(readlink -f "$dst")" == "$(readlink -f "$src")" ]]; then
    echo "[$0]: \"$dst\" already linked."
    return
  fi
  if [[ -e "$dst" || -L "$dst" ]]; then
    echo -e "${STY_YELLOW}[$0]: \"$dst\" exists, moving to \"$dst.${ALPIYEV_BACKUP_SUFFIX}\".${STY_RST}"
    x mv "$dst" "$dst.${ALPIYEV_BACKUP_SUFFIX}"
  fi
  x ln -s "$src" "$dst"
}

function alpiyev_detect_host(){
  if grep -qa 'apple,' /proc/device-tree/compatible 2>/dev/null; then echo asahi
  else echo desktop
  fi
}

function alpiyev_select_host(){
  local hosts="${REPO_ROOT}/dots/.config/hypr/hosts"
  if [[ ! -d "$hosts/${ALPIYEV_HOST}" ]]; then
    echo -e "${STY_RED}[$0]: Unknown host \"${ALPIYEV_HOST}\". Known: $(ls "$hosts" | tr '\n' ' ')${STY_RST}"
    return 1
  fi
  x ln -sfn "hosts/${ALPIYEV_HOST}" "${REPO_ROOT}/dots/.config/hypr/host"
  echo "[$0]: Host profile: ${ALPIYEV_HOST}"
}

# Build against the installed Hyprland headers. The .so is replaced with mv (a new inode):
# cp over a loaded plugin crashes Hyprland.
function alpiyev_build_hyprwssync(){
  local src="${REPO_ROOT}/dots/.config/hypr/hypr-wssync-plugin"
  local out="$HOME/.local/lib/hyprland" # path is hardcoded in custom/general.lua
  x cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release
  x cmake --build "$src/build" -j"$(nproc)"
  x mkdir -p "$out"
  x cp "$src/build/libhyprwssync.so" "$out/.libhyprwssync.so.new"
  x mv -f "$out/.libhyprwssync.so.new" "$out/libhyprwssync.so"
}

function alpiyev_install_zed(){
  if [[ -x "$HOME/.local/bin/zed" ]]; then echo "[$0]: Zed is already installed."; return; fi
  x bash -c 'curl -fsSL https://zed.dev/install.sh | sh'
}

function alpiyev_link_configs(){
  local c="${REPO_ROOT}/dots/.config"
  alpiyev_link "$c/hypr" "$XDG_CONFIG_HOME/hypr"
  alpiyev_link "$c/quickshell" "$XDG_CONFIG_HOME/quickshell"
  alpiyev_link "$c/zed/keymap.json" "$XDG_CONFIG_HOME/zed/keymap.json"
  alpiyev_link "$c/systemd/user/quickshell.service" "$XDG_CONFIG_HOME/systemd/user/quickshell.service"
  try systemctl --user daemon-reload
}

#####################################################################################
[[ -z "${ALPIYEV_HOST}" ]] && ALPIYEV_HOST="$(alpiyev_detect_host)"

showfun alpiyev_select_host
v alpiyev_select_host
showfun alpiyev_link_configs
v alpiyev_link_configs
if [[ "${ALPIYEV_SKIP_PLUGIN}" != true ]]; then
  showfun alpiyev_build_hyprwssync
  v alpiyev_build_hyprwssync
fi
if [[ "${ALPIYEV_SKIP_ZED}" != true ]]; then
  showfun alpiyev_install_zed
  v alpiyev_install_zed
fi

printf "${STY_CYAN}[$0]: alpiyev step finished (host: ${ALPIYEV_HOST}).${STY_RST}\n"
