#!/bin/bash
#
# setup_fedora.sh
#
# Applies Aurora Fedora Remix (KDE Plasma / Apple Silicon) customizations,
# apps, and desktop tweaks on top of setup_new.sh. Safe to re-run (idempotent).
#
# Usage:
#   ./setup_fedora.sh [--verbose]
#

set -euo pipefail

VERBOSE=false
for arg in "$@"; do
  case "$arg" in
    --verbose) VERBOSE=true ;;
  esac
done

POST_INSTALL_MESSAGES=()
WARNINGS=()
LOG_FILE="${HOME}/.local/state/setup_fedora.log"

# ==============================================================================
# Logging & Helpers
# ==============================================================================

_write_log() {
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || return 0
  printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" >>"$LOG_FILE" 2>/dev/null || true
}

log_info()       { echo -e "\033[34m[INFO]\033[0m $*"; _write_log INFO "$*"; }
log_success()    { echo -e "\033[32m[OK]\033[0m $*"; _write_log OK "$*"; }
log_warn()       { echo -e "\033[33m[WARN]\033[0m $*"; WARNINGS+=("$*"); _write_log WARN "$*"; }
log_error()      { echo -e "\033[31m[ERROR]\033[0m $*" >&2; WARNINGS+=("ERROR: $*"); _write_log ERROR "$*"; }
add_reminder()   { POST_INSTALL_MESSAGES+=("$1"); }

# Writes stdin to target file only if missing or content differs.
# Returns 0 if file was written (changed), 1 if already up to date.
write_if_changed() {
  local target="$1"
  local tmp
  tmp=$(mktemp)
  cat >"$tmp"
  if [[ -f "$target" ]] && cmp -s "$tmp" "$target"; then
    rm -f "$tmp"
    return 1
  fi
  mkdir -p "$(dirname "$target")"
  mv "$tmp" "$target"
  return 0
}

# Sets a KDE config key only if its current value differs.
# Returns 0 if changed, 1 if already set.
kwrite_if_changed() {
  local file="$1"
  local group="$2"
  local key="$3"
  local value="$4"
  local current=""
  if command -v kreadconfig6 >/dev/null 2>&1; then
    current=$(kreadconfig6 --file "$file" --group "$group" --key "$key" 2>/dev/null || true)
  fi
  if [[ -f "$file" && "$current" == "$value" ]]; then
    return 1
  fi
  kwriteconfig6 --file "$file" --group "$group" --key "$key" "$value"
  return 0
}

run_cmd() {
  if [[ "$VERBOSE" == "true" ]]; then
    if "$@"; then
      return 0
    else
      local rc=$?
      log_error "Command failed (exit $rc): $*"
      return $rc
    fi
  else
    local tmp
    tmp=$(mktemp)
    if "$@" >"$tmp" 2>&1; then
      rm -f "$tmp"
      return 0
    else
      local rc=$?
      log_error "Command failed (exit $rc): $*"
      cat "$tmp" >&2
      cat "$tmp" >>"$LOG_FILE" 2>/dev/null || true
      rm -f "$tmp"
      return $rc
    fi
  fi
}

is_aurora_fedora_remix() {
  [[ -r /etc/os-release ]] \
    && grep -qi '^ID=fedora$' /etc/os-release \
    && grep -qi '^NAME="Aurora Fedora Remix"' /etc/os-release
}

is_aurora() {
  is_aurora_fedora_remix || [[ -f /etc/yum.repos.d/aurora.repo ]]
}

is_aarch64() {
  [[ "$(uname -m)" == "aarch64" ]]
}

is_apple_silicon() {
  [[ -r /proc/device-tree/compatible ]] && tr '\0' '\n' < /proc/device-tree/compatible | grep -q '^apple,'
}

has_kde() {
  command -v kwriteconfig6 >/dev/null 2>&1
}

reconfigure_kwin() {
  if command -v busctl >/dev/null 2>&1; then
    busctl --user call org.kde.KWin /KWin org.kde.KWin reconfigure >/dev/null 2>&1 || true
  elif command -v qdbus-qt6 >/dev/null 2>&1; then
    qdbus-qt6 org.kde.KWin /KWin reconfigure >/dev/null 2>&1 || true
  fi
}

# ==============================================================================
# 1. Guard ~/.profile for POSIX sh (Fish + plasmalogin blank-screen fix)
# ==============================================================================

guard_profile() {
  local profile="$HOME/.profile"
  if [[ ! -f "$profile" ]]; then
    return 0
  fi

  log_info "Checking ~/.profile for POSIX sh safety (plasmalogin + fish)..."
  local changed
  changed=$(python3 - "$profile" <<'PY'
import pathlib, re, sys

p = pathlib.Path(sys.argv[1])
orig = p.read_text()
text = orig

replacements = [
    (r'(?m)^\. "\$HOME/\.cargo/env"$', '[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"'),
    (r'(?m)^\. "\$HOME/\.atuin/bin/env"$', '[ -f "$HOME/.atuin/bin/env" ] && . "$HOME/.atuin/bin/env"'),
    (r'(?m)^eval "\$\(pyenv init -\)"$', 'command -v pyenv >/dev/null && eval "$(pyenv init -)"'),
]
for pat, rep in replacements:
    text = re.sub(pat, rep, text)

# Replace common bash-only [[ ... ]] PATH check with POSIX case
bash_block = '''if [[ ":${PATH}:" != *":${HOME}/.local/bin:"* ]]; then
    PATH="${HOME}/.local/bin:${PATH}"
fi'''
posix_block = '''if [ -d "${HOME}/.local/bin" ]; then
    case ":${PATH}:" in
        *":${HOME}/.local/bin:"*) ;;
        *) PATH="${HOME}/.local/bin:${PATH}" ;;
    esac
fi'''
if bash_block in text:
    text = text.replace(bash_block, posix_block)

if text != orig:
    p.write_text(text)
    print("CHANGED")
else:
    print("UNCHANGED")
PY
  )

  if [[ "$changed" == "CHANGED" ]]; then
    log_success "Updated ~/.profile with POSIX guards"
    add_reminder "~/.profile was patched with POSIX guards; commit & push it to dotfiles-config.git so setup_new.sh/pulldotfiles won't revert it."
  else
    log_success "~/.profile already POSIX-safe"
  fi

  if [[ -x /etc/plasmalogin/wayland-session ]]; then
    if SHELL=/usr/bin/fish /etc/plasmalogin/wayland-session /usr/bin/true >/dev/null 2>&1; then
      log_success "Verified plasmalogin wayland-session exits 0 with fish + ~/.profile"
    else
      log_warn "SHELL=/usr/bin/fish /etc/plasmalogin/wayland-session failed — inspect ~/.profile before logging out"
    fi
  fi
}

# ==============================================================================
# 2. Fast DNF Settings & Extra Repositories
# ==============================================================================

setup_fast_dnf_mirrors() {
  if [[ ! -d /etc/dnf/libdnf5.conf.d || ! -d /etc/dnf/repos.override.d ]]; then
    return 0
  fi

  local changed=false
  local tmp

  tmp=$(mktemp)
  cat >"$tmp" <<'EOF'
[main]
max_parallel_downloads=10
EOF
  if [[ ! -f /etc/dnf/libdnf5.conf.d/99-parallel-downloads.conf ]] \
     || ! cmp -s "$tmp" /etc/dnf/libdnf5.conf.d/99-parallel-downloads.conf; then
    sudo install -m 0644 "$tmp" /etc/dnf/libdnf5.conf.d/99-parallel-downloads.conf
    changed=true
  fi
  rm -f "$tmp"

  tmp=$(mktemp)
  cat >"$tmp" <<'EOF'
# Pin fast HTTPS Fedora mirrors (primary: constant.com, fallback: Fedora CloudFront CDN).
# Remove this file to revert to default metalink mirror selection.
[fedora]
metalink=
baseurl=https://fedora.mirror.constant.com/fedora/linux/releases/$releasever/Everything/$basearch/os/,https://d2lzkl7pfhq30w.cloudfront.net/pub/fedora/linux/releases/$releasever/Everything/$basearch/os/

[updates]
metalink=
baseurl=https://fedora.mirror.constant.com/fedora/linux/updates/$releasever/Everything/$basearch/,https://d2lzkl7pfhq30w.cloudfront.net/pub/fedora/linux/updates/$releasever/Everything/$basearch/
EOF
  if [[ ! -f /etc/dnf/repos.override.d/99-fast-mirrors.repo ]] \
     || ! cmp -s "$tmp" /etc/dnf/repos.override.d/99-fast-mirrors.repo; then
    sudo install -m 0644 "$tmp" /etc/dnf/repos.override.d/99-fast-mirrors.repo
    changed=true
  fi
  rm -f "$tmp"

  if [[ "$changed" == "true" ]]; then
    log_success "Configured parallel DNF downloads and fast Fedora mirrors (constant.com + CloudFront)"
  else
    log_success "Fast DNF mirror config already up to date"
  fi
}

setup_fedora_repos() {
  log_info "Configuring extra DNF repositories..."

  if [[ ! -f /etc/yum.repos.d/tailscale.repo ]]; then
    log_info "Adding tailscale-stable repo"
    run_cmd sudo dnf config-manager addrepo --overwrite --from-repofile=https://pkgs.tailscale.com/stable/fedora/tailscale.repo \
      || log_warn "Failed to add tailscale-stable repo"
  fi

  if ! rpm -q terra-release >/dev/null 2>&1; then
    log_info "Adding terra repo"
    run_cmd sudo dnf install -y --nogpgcheck \
      --repofrompath "terra,https://repos.fyralabs.com/terra\$releasever" terra-release \
      || log_warn "Failed to add terra repo"
  fi

  if [[ ! -f /etc/yum.repos.d/ladybird.repo ]]; then
    log_info "Adding ladybird repo"
    sudo tee /etc/yum.repos.d/ladybird.repo >/dev/null <<'EOF'
[ladybird]
name=Ladybird
baseurl=https://rpm.ladybird.org/
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://rpm.ladybird.org/RPM-GPG-KEY-ladybird
metadata_expire=6h
EOF
  fi

  if [[ ! -f /etc/yum.repos.d/firefoxpwa.repo ]]; then
    log_info "Adding firefoxpwa repo"
    sudo tee /etc/yum.repos.d/firefoxpwa.repo >/dev/null <<'EOF'
[firefoxpwa]
name=FirefoxPWA
metadata_expire=7d
baseurl=https://packagecloud.io/filips/FirefoxPWA/rpm_any/rpm_any/$basearch
gpgkey=https://packagecloud.io/filips/FirefoxPWA/gpgkey
       https://packagecloud.io/filips/FirefoxPWA/gpgkey/filips-FirefoxPWA-912AD9BE47FEB404.pub.gpg
repo_gpgcheck=1
gpgcheck=1
enabled=1
EOF
  fi

  log_success "Extra DNF repositories configured"
}

# ==============================================================================
# 3. Additional DNF Packages
# ==============================================================================

install_dnf_packages_if_missing() {
  local label="$1"
  shift
  local missing=()
  for pkg in "$@"; do
    if ! rpm -q "$pkg" >/dev/null 2>&1; then
      missing+=("$pkg")
    fi
  done

  if [[ ${#missing[@]} -eq 0 ]]; then
    log_success "${label}: all packages already installed"
    return 0
  fi

  log_info "Installing ${label} (${#missing[@]} packages): ${missing[*]}"
  if run_cmd sudo dnf install -y "${missing[@]}"; then
    log_success "${label} installed"
  else
    log_warn "Some ${label} failed to install; trying individually..."
    for pkg in "${missing[@]}"; do
      if run_cmd sudo dnf install -y "$pkg"; then
        log_success "Installed $pkg"
      else
        log_warn "Could not install $pkg — skipping"
      fi
    done
  fi
}

install_fedora_extra_packages() {
  local extra_pkgs=(
    # GUI apps & browsers
    chromium
    firefoxpwa
    ghostty
    heroic-games-launcher
    ladybird
    # CLI & system utilities
    git
    libnotify
    playerctl
    qrencode
    snapd
    strace
    tailscale
    vte291
    widevine-installer
    # Toshy / desktop input build & runtime deps
    cairo-devel
    cairo-gobject-devel
    dbus-daemon
    dbus-devel
    evtest
    gobject-introspection-devel
    libinput-utils
    libjpeg-turbo-devel
    libxkbcommon-devel
    libxkbfile-devel
    python3-devel
    python3-pip
    python3-tkinter
    systemd-devel
    wayland-devel
    wayland-protocols-devel
    xset
  )
  install_dnf_packages_if_missing "Fedora extra packages" "${extra_pkgs[@]}"
}

# ==============================================================================
# 4. Aurora Gaming Stack (Steam, Aurora Proton, FEX, Heroic symlink, Steam icon)
# ==============================================================================

install_aurora_gaming() {
  if ! is_aurora || ! is_aarch64; then
    return 0
  fi

  if [[ ! -f /etc/yum.repos.d/aurora.repo && ! -f /usr/share/dnf5/repos.d/aurora.repo ]]; then
    log_warn "Aurora repo not configured — skipping Aurora gaming stack (steam, aurora-steam-native, aurora-proton, fex-emu-thunks, mesa-aurora-fex-guest)"
    return 0
  fi

  local aurora_pkgs=(
    steam
    aurora-steam-native
    aurora-proton
    fex-emu-thunks
    mesa-aurora-fex-guest
  )
  install_dnf_packages_if_missing "Aurora gaming stack" "${aurora_pkgs[@]}"

  # Symlink Aurora Proton into Heroic's Proton tools directory
  local proton_src=""
  if [[ -d "$HOME/.local/share/aurora-proton" ]]; then
    proton_src=$(find "$HOME/.local/share/aurora-proton" -maxdepth 1 -mindepth 1 -type d -name 'Aurora-Proton*' | sort -V | tail -n 1 || true)
  fi
  if [[ -n "$proton_src" ]]; then
    local proton_name proton_link
    proton_name=$(basename "$proton_src")
    proton_link="$HOME/.config/heroic/tools/proton/${proton_name}"
    if [[ "$(readlink "$proton_link" 2>/dev/null || true)" == "$proton_src" ]]; then
      log_success "Heroic symlink for ${proton_name} already up to date"
    else
      mkdir -p "$HOME/.config/heroic/tools/proton"
      ln -sfn "$proton_src" "$proton_link"
      log_success "Symlinked ${proton_name} into Heroic tools directory"
    fi
  else
    add_reminder "After launching Steam once (downloads Aurora Proton), symlink ~/.local/share/aurora-proton/Aurora-Proton* into ~/.config/heroic/tools/proton/ and enable GameMode in Heroic settings."
  fi

  # Fix blank Steam icon if CrossOver icon set is available locally
  if [[ ! -f "$HOME/.local/share/icons/hicolor/256x256/apps/steam.png" ]] \
     && [[ -f "$HOME/.cxoffice/Steam/windata/cxmenu/icons/hicolor/256x256/apps/5026_steam.0.png" ]]; then
    log_info "Copying Steam icons into local hicolor theme..."
    local s
    for s in 16x16 20x20 24x24 32x32 40x40 48x48 64x64 256x256; do
      if [[ -f "$HOME/.cxoffice/Steam/windata/cxmenu/icons/hicolor/$s/apps/5026_steam.0.png" ]]; then
        mkdir -p "$HOME/.local/share/icons/hicolor/$s/apps"
        cp "$HOME/.cxoffice/Steam/windata/cxmenu/icons/hicolor/$s/apps/5026_steam.0.png" \
           "$HOME/.local/share/icons/hicolor/$s/apps/steam.png"
      fi
    done
    rm -f "$HOME/.cache/icon-cache.kcache"
    command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
    log_success "Steam icons installed"
  elif [[ ! -f "$HOME/.local/share/icons/hicolor/256x256/apps/steam.png" ]]; then
    add_reminder "Aurora's steam RPM omits icons; place official steam.png icons into ~/.local/share/icons/hicolor/<size>/apps/steam.png and run kbuildsycoca6 --noincremental."
  fi
}

# ==============================================================================
# 5. Flatpak Apps (Flathub) & 1Password Wayland Clipboard Fix
# ==============================================================================

install_flatpak_apps() {
  if ! command -v flatpak >/dev/null 2>&1; then
    log_warn "flatpak not found — skipping Flatpak apps"
    return 0
  fi

  if ! flatpak remotes --system --columns=name 2>/dev/null | grep -qx 'flathub'; then
    log_info "Adding Flathub system remote..."
    run_cmd sudo flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true
  fi

  local apps=(
    app.zen_browser.zen
    com.bilingify.readest
    com.hunterwittenborn.Alto
    com.onepassword.OnePassword
    dev.diegovsky.Riff
    dev.vencord.Vesktop
    it.mijorus.gearlever
    md.obsidian.Obsidian
    org.signal.Signal
  )

  local missing=()
  for app in "${apps[@]}"; do
    if ! flatpak info "$app" >/dev/null 2>&1; then
      missing+=("$app")
    fi
  done

  if [[ ${#missing[@]} -eq 0 ]]; then
    log_success "Flatpaks: all apps already installed"
  else
    log_info "Installing Flatpak apps (${#missing[@]}): ${missing[*]}"
    if run_cmd sudo flatpak install --system -y --noninteractive flathub "${missing[@]}"; then
      log_success "Flatpak apps installed"
    else
      log_warn "Failed to install some Flatpak apps"
    fi
  fi

  # Fix 1Password Flatpak clipboard copy on KDE/Wayland
  if flatpak info com.onepassword.OnePassword >/dev/null 2>&1; then
    local override
    override=$(flatpak override --user --show com.onepassword.OnePassword 2>/dev/null || true)
    if ! grep -q '!fallback-x11' <<<"$override" || ! grep -q 'x11;' <<<"$override"; then
      log_info "Applying 1Password Flatpak X11 clipboard override..."
      flatpak override --user --socket=x11 --nosocket=fallback-x11 com.onepassword.OnePassword
      log_success "1Password Flatpak clipboard override applied"
    else
      log_success "1Password Flatpak clipboard override already set"
    fi
  fi
}

# ==============================================================================
# 6. System Services (sshd)
# ==============================================================================

enable_services() {
  if command -v sshd >/dev/null 2>&1 || systemctl list-unit-files sshd.service >/dev/null 2>&1; then
    if systemctl is-enabled sshd.service >/dev/null 2>&1 && systemctl is-active sshd.service >/dev/null 2>&1; then
      log_success "sshd already enabled and active"
    else
      log_info "Enabling and starting sshd..."
      run_cmd sudo systemctl enable --now sshd.service && log_success "sshd enabled" || log_warn "Failed to enable sshd"
    fi
  fi

  if [[ ! -f "$HOME/.ssh/authorized_keys" ]]; then
    add_reminder "Add your SSH public key(s) to ~/.ssh/authorized_keys for key-based SSH login."
  fi

  if command -v tailscale >/dev/null 2>&1 && ! systemctl is-enabled tailscaled.service >/dev/null 2>&1; then
    add_reminder "Run 'sudo systemctl enable --now tailscaled && sudo tailscale up' to connect Tailscale."
  fi
}

# ==============================================================================
# 7. Touch ID / Fingerprint Authentication
# ==============================================================================

setup_fingerprint() {
  if [[ ! -e /dev/sep-bio ]] && ! lsusb 2>/dev/null | grep -qiE 'fingerprint|goodix|synaptics|validity|elan'; then
    return 0
  fi

  install_dnf_packages_if_missing "Fingerprint packages" fprintd fprintd-pam

  if command -v authselect >/dev/null 2>&1; then
    if ! authselect current 2>/dev/null | grep -q 'with-fingerprint'; then
      log_info "Enabling with-fingerprint via authselect..."
      run_cmd sudo authselect enable-feature with-fingerprint \
        && run_cmd sudo authselect apply-changes \
        && log_success "Fingerprint auth enabled" \
        || log_warn "Failed to enable with-fingerprint via authselect"
    else
      log_success "authselect with-fingerprint already enabled"
    fi
  fi

  if command -v fprintd-list >/dev/null 2>&1; then
    if ! fprintd-list "$USER" 2>/dev/null | grep -q ' - #'; then
      add_reminder "Enroll your fingerprint with 'fprintd-enroll' (or System Settings -> Users -> Configure Fingerprint Authentication)."
    fi
  fi
}

# ==============================================================================
# 8. Toshy: Install & Cmd+Shift+S -> Spectacle Rectangular Region Capture
# ==============================================================================

install_toshy() {
  if ! is_apple_silicon; then
    return 0
  fi

  if [[ -f "$HOME/.config/toshy/toshy_config.py" ]]; then
    log_success "Toshy already installed"
    return 0
  fi

  local tmp_dir archive src_dir
  tmp_dir=$(mktemp -d /tmp/toshy-XXXXXX)
  archive="${tmp_dir}/toshy.tar.gz"
  src_dir="${tmp_dir}/src"
  mkdir -p "$src_dir"

  log_info "Downloading Toshy from GitHub..."
  if ! run_cmd curl -fsSL -o "$archive" "https://codeload.github.com/RedBearAK/toshy/tar.gz/main" \
     || ! run_cmd tar -xzf "$archive" -C "$src_dir" --strip-components=1; then
    rm -rf "$tmp_dir"
    log_warn "Failed to download/extract Toshy"
    add_reminder "Install Toshy manually: sh -c \"\$(curl -L https://raw.githubusercontent.com/RedBearAK/toshy/main/scripts/bootstrap.sh)\""
    return 0
  fi

  log_info "Installing Toshy (non-interactive)..."
  # --admin-capable yes & --skip-update-check bypass bootstrap prompts;
  # piped 'y' answers the KDE grouped window-switcher KWin script prompt.
  if run_cmd bash -c "cd '$src_dir' && printf 'y\n' | python3 ./setup_toshy.py install --admin-capable yes --skip-update-check"; then
    log_success "Toshy installed"
  else
    log_warn "Toshy automated install failed (may have hit an interactive prompt)"
    add_reminder "Install Toshy manually: sh -c \"\$(curl -L https://raw.githubusercontent.com/RedBearAK/toshy/main/scripts/bootstrap.sh)\""
  fi
  rm -rf "$tmp_dir"
}

setup_toshy_screenshot_remap() {
  local cfg="$HOME/.config/toshy/toshy_config.py"
  if [[ ! -f "$cfg" ]]; then
    if is_apple_silicon; then
      add_reminder "Toshy is not installed yet; after installing it, re-run ./setup_fedora.sh to apply the Cmd+Shift+S -> Spectacle remap."
    fi
    return 0
  fi

  if grep -q 'C("Shift-RC-s")' "$cfg"; then
    log_success "Toshy Cmd+Shift+S remap already present"
    return 0
  fi

  log_info "Adding Cmd+Shift+S -> Spectacle region capture remap to Toshy..."
  local updated
  updated=$(python3 - "$cfg" <<'PY'
import pathlib, sys

p = pathlib.Path(sys.argv[1])
text = p.read_text()
start_mark = "###  SLICE_MARK_START: user_apps"
end_mark = "###  SLICE_MARK_END: user_apps"
if start_mark not in text or end_mark not in text:
    print("MISSING_SLICE")
    sys.exit(0)

s = text.index(start_mark)
e = text.index(end_mark, s)
section = text[s:e]

anchor = '    # KEYMAP WILL BE ACTIVE IN ALL DESKTOP ENVIRONMENTS/DISTROS\n'
if anchor not in section:
    print("MISSING_ANCHOR")
    sys.exit(0)

line = '    C("Shift-RC-s"):            C("Shift-Super-Print"),         # Cmd+Shift+S -> Spectacle rectangular region capture\n'
section = section.replace(anchor, anchor + line, 1)
p.write_text(text[:s] + section + text[e:])
print("UPDATED")
PY
  )

  if [[ "$updated" == "UPDATED" ]]; then
    local py="$HOME/.config/toshy/.venv/bin/python"
    [[ -x "$py" ]] || py="python3"
    if "$py" -m py_compile "$cfg"; then
      systemctl --user restart toshy-config.service >/dev/null 2>&1 || true
      log_success "Toshy Cmd+Shift+S remap added and restarted"
    else
      log_warn "Toshy config failed py_compile after edit — please inspect $cfg"
    fi
  else
    log_warn "Could not auto-insert Toshy remap (${updated}); add C(\"Shift-RC-s\"): C(\"Shift-Super-Print\") inside user_apps slice manually."
  fi
}

# ==============================================================================
# 9. KDE Plasma Task Switcher: Hover-to-Select & Single-Click (big_icons_hover)
# ==============================================================================

setup_kde_task_switcher() {
  if ! has_kde || [[ ! -f /usr/share/kwin/tabbox/big_icons/contents/ui/main.qml ]]; then
    return 0
  fi

  local dest="$HOME/.local/share/kwin/tabbox/big_icons_hover"
  local changed=false
  mkdir -p "$dest"
  if [[ ! -d "$dest/contents" ]]; then
    cp -r /usr/share/kwin/tabbox/big_icons/contents "$dest/"
    changed=true
  fi

  if write_if_changed "$dest/metadata.json" <<'EOF'
{
    "KPackageStructure": "KWin/WindowSwitcher",
    "KPlugin": {
        "Authors": [
            {
                "Email": "mgraesslin@kde.org",
                "Name": "Martin Gräßlin"
            }
        ],
        "Description": "Large icons window switcher with hover selection and single-click activation",
        "Icon": "preferences-system-windows-switcher-big-icons",
        "Id": "big_icons_hover",
        "License": "GPL",
        "Name": "Large Icons (Hover Select)"
    }
}
EOF
  then
    changed=true
  fi

  local patch_status
  patch_status=$(python3 - "$dest/contents/ui/main.qml" <<'PY'
import pathlib, sys

p = pathlib.Path(sys.argv[1])
text = p.read_text()
if "id: hoverHandler" in text:
    print("ALREADY_PATCHED")
    sys.exit(0)

anchor_hover = """                flow: GridView.LeftToRight
                keyNavigationWraps: true
"""
hover_block = anchor_hover + """
                HoverHandler {
                    id: hoverHandler
                    property point initialPoint: Qt.point(-1, -1)
                    property bool hasMoved: false

                    onHoveredChanged: {
                        if (hovered && !hasMoved) {
                            initialPoint = point.position;
                        }
                    }

                    onPointChanged: {
                        if (!hovered) {
                            return;
                        }
                        if (!hasMoved) {
                            if (initialPoint.x < 0) {
                                initialPoint = point.position;
                                return;
                            }
                            const dx = point.position.x - initialPoint.x;
                            const dy = point.position.y - initialPoint.y;
                            if (dx * dx + dy * dy < 16) {
                                return;
                            }
                            hasMoved = true;
                        }
                        const idx = icons.indexAt(point.position.x + icons.contentX, point.position.y + icons.contentY);
                        if (idx >= 0 && idx !== icons.currentIndex) {
                            icons.currentIndex = idx;
                        }
                    }
                }
"""
old_tap = """                    TapHandler {
                        onSingleTapped: {
                            if (index === icons.currentIndex) {
                                icons.model.activate(index);
                                return;
                            }
                            icons.currentIndex = index;
                        }
                        onDoubleTapped: icons.model.activate(index)
                    }"""
new_tap = """                    TapHandler {
                        onSingleTapped: icons.model.activate(index)
                    }"""

if anchor_hover not in text or old_tap not in text:
    print("ANCHOR_MISMATCH")
    sys.exit(0)

text = text.replace(anchor_hover, hover_block, 1).replace(old_tap, new_tap, 1)
p.write_text(text)
print("PATCHED")
PY
  )

  if [[ "$patch_status" == "ANCHOR_MISMATCH" ]]; then
    log_warn "big_icons/main.qml changed upstream; could not auto-patch big_icons_hover"
    return 0
  fi
  [[ "$patch_status" == "PATCHED" ]] && changed=true

  kwrite_if_changed "$HOME/.config/kwinrc" TabBox ApplicationsMode 1 && changed=true || true
  kwrite_if_changed "$HOME/.config/kwinrc" TabBox DelayTime 0 && changed=true || true
  kwrite_if_changed "$HOME/.config/kwinrc" TabBox HighlightWindows false && changed=true || true
  kwrite_if_changed "$HOME/.config/kwinrc" TabBox LayoutName big_icons_hover && changed=true || true
  kwrite_if_changed "$HOME/.config/kwinrc" TabBox OrderMinimizedMode 1 && changed=true || true

  if [[ "$changed" == "true" ]]; then
    reconfigure_kwin
    log_success "big_icons_hover task switcher updated (${patch_status})"
  else
    log_success "big_icons_hover task switcher already configured"
  fi
}

# ==============================================================================
# 10. KDE Steam Window Borders (kwinrulesrc) & XWayland Scaling
# ==============================================================================

setup_kde_steam_rules() {
  if ! has_kde; then
    return 0
  fi

  local rules_file="$HOME/.config/kwinrulesrc"
  local changed=false
  kwrite_if_changed "$rules_file" steam-borders Description "Show titlebar and border for Steam" && changed=true || true
  kwrite_if_changed "$rules_file" steam-borders decorationpolicy server && changed=true || true
  kwrite_if_changed "$rules_file" steam-borders decorationpolicyrule 2 && changed=true || true
  kwrite_if_changed "$rules_file" steam-borders types 1 && changed=true || true
  kwrite_if_changed "$rules_file" steam-borders wmclass steam && changed=true || true
  kwrite_if_changed "$rules_file" steam-borders wmclasscomplete false && changed=true || true
  kwrite_if_changed "$rules_file" steam-borders wmclassmatch 1 && changed=true || true

  local order_status
  order_status=$(python3 - "$rules_file" <<'PY'
import configparser, pathlib, sys

p = pathlib.Path(sys.argv[1])
cp = configparser.ConfigParser(interpolation=None)
cp.optionxform = str
cp.read(p)
if not cp.has_section("General"):
    cp.add_section("General")
order = [x.strip() for x in cp.get("General", "Order", fallback="").split(",") if x.strip()]
if "steam-borders" in order:
    print("UNCHANGED")
    sys.exit(0)
order.append("steam-borders")
cp.set("General", "Order", ",".join(order))
with p.open("w") as f:
    cp.write(f, space_around_delimiters=False)
print("CHANGED")
PY
  )
  [[ "$order_status" == "CHANGED" ]] && changed=true

  # Legacy Applications (X11) -> Scaled by the compositor
  kwrite_if_changed "$HOME/.config/kdeglobals" KScreen XwaylandClientsScale false && changed=true || true

  if [[ "$changed" == "true" ]]; then
    reconfigure_kwin
    log_success "KWin Steam border rule and XWayland scaling updated"
  else
    log_success "KWin Steam border rule and XWayland scaling already configured"
  fi
}

# ==============================================================================
# 11. MPRIS Audio Track Notifier (track-notifier + systemd user service)
# ==============================================================================

setup_track_notifier() {
  local script="$HOME/.local/bin/track-notifier"
  local unit="$HOME/.config/systemd/user/track-notifier.service"
  local script_changed=false
  local unit_changed=false

  if write_if_changed "$script" <<'EOF'
#!/usr/bin/env python3
"""Show transient desktop notifications when any MPRIS player changes track."""

from __future__ import annotations

import hashlib
import html
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import urllib.parse
import urllib.request

SEP = "|||"
MAX_ART_BYTES = 2 * 1024 * 1024
FALLBACK_ICON = "multimedia-player"
APP_NAME = "Now Playing"
EXPIRE_MS = 4000


def cache_dir() -> Path:
    base = Path(os.environ.get("XDG_RUNTIME_DIR") or "/tmp") / "track-notifier"
    base.mkdir(parents=True, exist_ok=True)
    return base


def fetch_icon(art_url: str) -> str:
    if not art_url:
        return FALLBACK_ICON
    parsed = urllib.parse.urlparse(art_url)
    if parsed.scheme == "file":
        local_path = urllib.parse.unquote(parsed.path)
        return local_path if os.path.isfile(local_path) else FALLBACK_ICON
    if parsed.scheme not in ("http", "https"):
        return FALLBACK_ICON

    digest = hashlib.sha1(art_url.encode("utf-8")).hexdigest()[:16]
    suffix = Path(parsed.path).suffix.lower()
    if suffix not in (".jpg", ".jpeg", ".png", ".webp", ".gif"):
        suffix = ".img"
    dest = cache_dir() / f"{digest}{suffix}"
    if dest.is_file() and dest.stat().st_size > 0:
        return str(dest)

    try:
        req = urllib.request.Request(art_url, headers={"User-Agent": "track-notifier/1.0"})
        with urllib.request.urlopen(req, timeout=3) as resp:
            data = resp.read(MAX_ART_BYTES + 1)
        if not data or len(data) > MAX_ART_BYTES:
            return FALLBACK_ICON
        tmp = dest.with_suffix(dest.suffix + ".tmp")
        tmp.write_bytes(data)
        tmp.replace(dest)
        return str(dest)
    except Exception:
        return FALLBACK_ICON


def send_notification(
    player: str,
    title: str,
    artist: str,
    album: str,
    art_url: str,
    replace_id: int | None = None,
) -> int | None:
    lines = []
    if artist:
        lines.append(html.escape(artist))
    if album:
        lines.append(f"<i>{html.escape(album)}</i>")
    body = "\n".join(lines)
    icon = fetch_icon(art_url)

    cmd = [
        shutil.which("notify-send") or "/usr/bin/notify-send",
        "--print-id",
        "--app-name", APP_NAME,
        "--icon", icon,
        "--expire-time", str(EXPIRE_MS),
        "--transient",
    ]
    if replace_id:
        cmd.extend(["--replace-id", str(replace_id)])
    cmd.extend(["--", title])
    if body:
        cmd.append(body)
    result = subprocess.run(cmd, check=False, capture_output=True, text=True)
    if result.returncode == 0:
        out = result.stdout.strip()
        if out.isdigit():
            return int(out)
    return None


def main() -> int:
    playerctl = shutil.which("playerctl") or "/usr/bin/playerctl"
    fmt = SEP.join([
        "{{playerInstance}}",
        "{{status}}",
        "{{xesam:title}}",
        "{{xesam:artist}}",
        "{{xesam:album}}",
        "{{mpris:artUrl}}",
    ])
    proc = subprocess.Popen(
        [playerctl, "--all-players", "--follow", "metadata", "--format", fmt],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        bufsize=1,
    )

    last_track: dict[str, tuple[str, str, str]] = {}
    last_had_art: dict[str, bool] = {}
    last_notif: dict[str, tuple[int, float]] = {}

    assert proc.stdout is not None
    try:
        for raw_line in proc.stdout:
            line = raw_line.rstrip("\r\n")
            if not line:
                continue
            parts = line.split(SEP)
            if len(parts) < 6:
                continue
            player, status, title, artist, album, art_url = [p.strip() for p in parts[:6]]
            if not player:
                continue

            if status == "Stopped" or not status:
                last_track.pop(player, None)
                last_had_art.pop(player, None)
                last_notif.pop(player, None)
                continue

            if status != "Playing":
                continue

            if not title or title == "Not playing":
                continue

            now = time.monotonic()
            key = (title, artist, album)
            if key == last_track.get(player):
                # Refresh popup in place only if album art arrives while still visible (avoids KDE Bug 513275).
                if art_url and not last_had_art.get(player, False):
                    prev = last_notif.get(player)
                    rid = prev[0] if prev and (now - prev[1]) < (EXPIRE_MS / 1000.0) else None
                    new_id = send_notification(player, title, artist, album, art_url, replace_id=rid)
                    if new_id:
                        last_notif[player] = (new_id, now)
                    last_had_art[player] = True
                continue

            last_track[player] = key
            last_had_art[player] = bool(art_url)
            new_id = send_notification(player, title, artist, album, art_url)
            if new_id:
                last_notif[player] = (new_id, now)
            print(f"notify: {player}: {title}", flush=True)
    except KeyboardInterrupt:
        pass
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            proc.kill()
    return 0


if __name__ == "__main__":
    sys.exit(main())
EOF
  then
    script_changed=true
  fi
  [[ -x "$script" ]] || chmod +x "$script"

  if write_if_changed "$unit" <<'EOF'
[Unit]
Description=Desktop notifications for MPRIS track changes
PartOf=graphical-session.target
After=graphical-session.target

[Service]
Type=simple
ExecStart=%h/.local/bin/track-notifier
Restart=on-failure
RestartSec=3

[Install]
WantedBy=graphical-session.target
EOF
  then
    unit_changed=true
  fi

  if ! systemctl --user show-environment >/dev/null 2>&1; then
    log_warn "User systemd bus unavailable; run 'systemctl --user enable --now track-notifier.service' after logging in"
    return 0
  fi

  local enabled=false active=false
  systemctl --user is-enabled track-notifier.service >/dev/null 2>&1 && enabled=true || true
  systemctl --user is-active track-notifier.service >/dev/null 2>&1 && active=true || true

  if [[ "$unit_changed" == "true" ]]; then
    systemctl --user daemon-reload
  fi

  if [[ "$enabled" == "false" || "$active" == "false" ]]; then
    systemctl --user enable --now track-notifier.service >/dev/null 2>&1 || true
    log_success "track-notifier.service enabled and started"
  elif [[ "$script_changed" == "true" || "$unit_changed" == "true" ]]; then
    systemctl --user restart track-notifier.service >/dev/null 2>&1 || true
    log_success "track-notifier.service updated and restarted"
  else
    log_success "track-notifier.service already up to date and active"
  fi
}

# ==============================================================================
# 12. Antigravity App (ARM64 AppImage) KDE Integration
# ==============================================================================

install_antigravity_app() {
  if ! is_aarch64; then
    return 0
  fi

  local appimage="$HOME/.local/opt/antigravity/Antigravity.AppImage"
  local desktop="$HOME/.local/share/applications/antigravity-app.desktop"
  local icon="$HOME/.local/share/icons/hicolor/512x512/apps/antigravity-app.png"
  local version="2.43.1"
  local url="https://storage.googleapis.com/antigravity-public/antigravity-hub/2.43.1-4643048328658944/linux-arm/Antigravity.AppImage"

  mkdir -p "$(dirname "$appimage")" "$(dirname "$desktop")" "$(dirname "$icon")"

  if [[ ! -f "$appimage" ]]; then
    log_info "Downloading Antigravity App (${version}, ARM64 AppImage)..."
    local appimage_tmp="${appimage}.tmp"
    if run_cmd curl -fL -o "$appimage_tmp" "$url"; then
      chmod +x "$appimage_tmp"
      mv "$appimage_tmp" "$appimage"
      log_success "Antigravity App downloaded"
    else
      rm -f "$appimage_tmp"
      log_warn "Failed to download Antigravity App — download manually from https://antigravity.google/download"
      return 0
    fi
  else
    log_success "Antigravity AppImage already present"
  fi

  if [[ ! -f "$icon" ]]; then
    local tmp
    tmp=$(mktemp -d)
    if (cd "$tmp" && "$appimage" --appimage-extract usr/share/icons/hicolor/512x512/apps/antigravity-app.png >/dev/null 2>&1); then
      cp "$tmp/squashfs-root/usr/share/icons/hicolor/512x512/apps/antigravity-app.png" "$icon"
      log_success "Extracted Antigravity App icon"
    else
      log_warn "Could not extract Antigravity App icon"
    fi
    rm -rf "$tmp"
  fi

  if [[ ! -f "$desktop" ]]; then
    cat >"$desktop" <<EOF
[Desktop Entry]
Name=Antigravity App
GenericName=Agentic Desktop Application
Comment=Antigravity - Agentic Desktop Application
Exec=${appimage} %U
TryExec=${appimage}
Terminal=false
Type=Application
Icon=antigravity-app
StartupWMClass=antigravity-app
StartupNotify=true
MimeType=x-scheme-handler/antigravity;
Categories=Development;IDE;
Keywords=Antigravity;Google;AI;Agent;Coding;
X-AppImage-Version=${version}
EOF
    command -v xdg-mime >/dev/null 2>&1 && xdg-mime default antigravity-app.desktop x-scheme-handler/antigravity || true
    command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$HOME/.local/share/applications" >/dev/null 2>&1 || true
    command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" >/dev/null 2>&1 || true
    command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 --noincremental >/dev/null 2>&1 || true
    log_success "Antigravity App desktop entry registered"
  else
    log_success "Antigravity App desktop entry already present"
  fi
}

# ==============================================================================
# 12b. Direct-Download Apps & Official Installers (Little Snitch, Slack,
#      Reolink, Vicinae, Antigravity CLI, Hermes)
# ==============================================================================

install_slack() {
  if rpm -q slack >/dev/null 2>&1; then
    log_success "Slack already installed"
    return 0
  fi

  if ! is_aarch64; then
    add_reminder "Install Slack Desktop RPM from https://slack.com/downloads/linux."
    return 0
  fi

  local build_deps=(
    rpm-build
    gcc-c++
    make
    cpio
    unzip
    patch
    binutils
    file
    jq
    libX11-devel
    libxkbfile-devel
  )
  install_dnf_packages_if_missing "Slack ARM64 build deps" "${build_deps[@]}"

  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    install_dnf_packages_if_missing "Node/npm for Slack build" nodejs npm
  fi

  local repo_dir="$HOME/src/slack-linux-arm64"
  if [[ ! -d "$repo_dir/.git" ]]; then
    log_info "Cloning slack-linux-arm64 into ${repo_dir}..."
    mkdir -p "$(dirname "$repo_dir")"
    if ! run_cmd git clone https://github.com/AlJohri/slack-linux-arm64.git "$repo_dir"; then
      log_warn "Failed to clone slack-linux-arm64"
      add_reminder "Build Slack ARM64 RPM manually from https://github.com/AlJohri/slack-linux-arm64."
      return 0
    fi
  fi

  log_info "Building Slack ARM64 RPM (this takes a minute or two)..."
  if run_cmd bash -c "cd '$repo_dir' && ./build.sh"; then
    local rpm_path
    rpm_path=$(find "$repo_dir/dist" -maxdepth 1 -name 'slack-*.aarch64.rpm' | sort -V | tail -n 1 || true)
    if [[ -n "$rpm_path" ]] && run_cmd sudo dnf install -y "$rpm_path"; then
      log_success "Slack installed (${rpm_path})"
      return 0
    fi
  fi

  log_warn "Failed to build/install Slack ARM64 RPM"
  add_reminder "Build Slack ARM64 RPM manually from https://github.com/AlJohri/slack-linux-arm64."
}

install_reolink() {
  local arch
  arch=$(uname -m)

  if ! command -v flatpak >/dev/null 2>&1; then
    log_warn "flatpak not found — skipping Reolink Linux Client"
    return 0
  fi

  if flatpak info --arch="$arch" io.github.todesengelx.ReolinkLinux >/dev/null 2>&1; then
    log_success "Reolink Linux Client (${arch}) already installed"
    return 0
  fi

  if ! is_aarch64; then
    add_reminder "Install Reolink Linux Client Flatpak/AppImage from https://github.com/TodesengelX/reolink-native-linux/releases/latest."
    return 0
  fi

  if ! flatpak remotes --system --columns=name 2>/dev/null | grep -qx 'flathub'; then
    log_info "Adding Flathub system remote..."
    run_cmd sudo flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true
  fi

  local repo_dir="$HOME/src/reolink-native-linux"
  if [[ ! -d "$repo_dir/.git" ]]; then
    log_info "Cloning reolink-native-linux into ${repo_dir}..."
    mkdir -p "$(dirname "$repo_dir")"
    if ! run_cmd git clone https://github.com/TodesengelX/reolink-native-linux.git "$repo_dir"; then
      log_warn "Failed to clone reolink-native-linux"
      add_reminder "Build Reolink Linux Client ARM64 Flatpak manually from https://github.com/TodesengelX/reolink-native-linux."
      return 0
    fi
  fi

  local manifest="packaging/flatpak/io.github.todesengelx.ReolinkLinux.yml"
  local rt_ver
  rt_ver=$(sed -n "s/^runtime-version:[[:space:]]*['\"]\\{0,1\\}\\([^'\"]*\\)['\"]\\{0,1\\}$/\\1/p" "${repo_dir}/${manifest}" | head -n 1)
  [[ -n "$rt_ver" ]] || rt_ver="6.11"

  local build_refs=(
    org.flatpak.Builder
    "org.kde.Platform//${rt_ver}"
    "org.kde.Sdk//${rt_ver}"
  )
  local missing_refs=()
  local ref
  for ref in "${build_refs[@]}"; do
    if ! flatpak info --arch="$arch" "$ref" >/dev/null 2>&1; then
      missing_refs+=("$ref")
    fi
  done

  if [[ ${#missing_refs[@]} -gt 0 ]]; then
    log_info "Installing Flatpak build deps for Reolink (${missing_refs[*]})..."
    if ! run_cmd sudo flatpak install --system -y --noninteractive flathub "${missing_refs[@]}"; then
      log_warn "Failed to install Flatpak build dependencies for Reolink Linux Client"
      add_reminder "Install org.flatpak.Builder, org.kde.Platform//${rt_ver}, and org.kde.Sdk//${rt_ver}, then build ${repo_dir}/${manifest}."
      return 0
    fi
  fi

  log_info "Building Reolink Linux Client ARM64 Flatpak (this takes a few minutes)..."
  if run_cmd bash -c "cd '$repo_dir' && flatpak run org.flatpak.Builder --user --install --force-clean -y build-flatpak '$manifest'"; then
    log_success "Reolink Linux Client (${arch}) built and installed"
  else
    log_warn "Failed to build/install Reolink Linux Client ARM64 Flatpak"
    add_reminder "Build Reolink Linux Client ARM64 Flatpak manually: cd ${repo_dir} && flatpak run org.flatpak.Builder --user --install --force-clean -y build-flatpak ${manifest}"
  fi
}

install_littlesnitch() {
  if rpm -q littlesnitch >/dev/null 2>&1; then
    log_success "Little Snitch already installed"
    return 0
  fi

  local arch rel
  arch=$(uname -m)
  rel=$(curl -fsSL https://obdev.at/products/littlesnitch-linux/download.html 2>/dev/null \
    | grep -oE "/downloads/littlesnitch-linux/littlesnitch-[^\"]+\\.${arch}\\.rpm" \
    | head -n 1 || true)

  if [[ -z "$rel" ]]; then
    log_warn "Could not resolve Little Snitch RPM URL for ${arch} — install manually from https://obdev.at/littlesnitch-linux"
    add_reminder "Install Little Snitch for Linux RPM from https://obdev.at/littlesnitch-linux."
    return 0
  fi

  local tmp
  tmp=$(mktemp /tmp/littlesnitch-XXXXXX.rpm)
  log_info "Downloading and installing Little Snitch (${arch})..."
  if run_cmd curl -fL -o "$tmp" "https://obdev.at${rel}" && run_cmd sudo dnf install -y "$tmp"; then
    log_success "Little Snitch installed"
  else
    log_warn "Failed to install Little Snitch — install manually from https://obdev.at/littlesnitch-linux"
    add_reminder "Install Little Snitch for Linux RPM from https://obdev.at/littlesnitch-linux."
  fi
  rm -f "$tmp"
}

install_vicinae() {
  if command -v vicinae >/dev/null 2>&1; then
    log_success "Vicinae already installed"
    return 0
  fi

  log_info "Installing Vicinae via official installer..."
  local tmp
  tmp=$(mktemp)
  if run_cmd curl -fsSL -o "$tmp" "https://vicinae.com/install" && run_cmd sudo -E bash "$tmp"; then
    log_success "Vicinae installed"
  else
    log_warn "Failed to install Vicinae — install manually from https://docs.vicinae.com"
    add_reminder "Install Vicinae launcher (https://docs.vicinae.com)."
  fi
  rm -f "$tmp"
}

install_agy_cli() {
  if [[ -x "$HOME/.local/bin/agy" ]] || command -v agy >/dev/null 2>&1; then
    log_success "Antigravity CLI (agy) already installed"
    return 0
  fi

  log_info "Installing Antigravity CLI (agy) via official installer..."
  local tmp
  tmp=$(mktemp)
  if run_cmd curl -fsSL -o "$tmp" "https://antigravity.google/cli/install.sh" && run_cmd bash "$tmp"; then
    log_success "Antigravity CLI (agy) installed"
  else
    log_warn "Failed to install Antigravity CLI (agy) — install manually from https://antigravity.google"
    add_reminder "Install Antigravity CLI (agy) to ~/.local/bin/agy."
  fi
  rm -f "$tmp"
}

install_hermes() {
  if [[ -x "$HOME/.local/bin/hermes" ]] || command -v hermes >/dev/null 2>&1; then
    log_success "Hermes already installed"
    return 0
  fi

  log_info "Installing Hermes agent via official installer..."
  local tmp
  tmp=$(mktemp)
  if run_cmd curl -fsSL -o "$tmp" "https://hermes-agent.nousresearch.com/install.sh" && run_cmd bash "$tmp" --non-interactive; then
    log_success "Hermes installed"
  else
    log_warn "Failed to install Hermes — install manually from https://github.com/NousResearch/hermes-agent"
    add_reminder "Install Hermes Desktop / Agent if wanted."
  fi
  rm -f "$tmp"
}

# ==============================================================================
# 13. Vicinae Default Config
# ==============================================================================

setup_vicinae_config() {
  local cfg="$HOME/.config/vicinae/settings.json"
  if [[ -f "$cfg" ]]; then
    log_success "Vicinae settings.json already exists (leaving untouched)"
    return 0
  fi

  log_info "Writing default Vicinae settings.json..."
  mkdir -p "$(dirname "$cfg")"
  cat >"$cfg" <<EOF
{
   "\$schema": "https://vicinae.com/schemas/config.json",
   "close_on_focus_loss": true,
   "pop_to_root_on_close": false,
   "pop_to_root_timeout": 90,
   "activate_on_single_click": true,
   "encrypt_sensitive_data": true,
   "escape_key_behavior": "",
   "tray": {
      "enabled": true
   },
   "telemetry": {
      "system_info": false
   },
   "launcher_window": {
      "compact_mode": {
         "enabled": true
      }
   },
   "providers": {
      "ai": {
         "enabled": true,
         "preferences": {
            "providers": {
               "antigravity": {
                  "type": "antigravity",
                  "fields": {
                     "command": "${HOME}/.local/bin/agy acp"
                  }
               }
            },
            "defaultModel": "antigravity:gemini-helium",
            "instructions": "",
            "enableTools": true
         }
      },
      "clipboard": {
         "preferences": {
            "monitoring": true,
            "ignorePasswords": true,
            "preserveTagged": true,
            "ignoredApps": [
               "com.onepassword.OnePassword.desktop"
            ],
            "evictionThreshold": "86400",
            "eraseOnStartup": true,
            "imageTaggingModel": "none"
         }
      },
      "dictation": {
         "preferences": {
            "model": "none",
            "language": "auto",
            "sound": true,
            "pauseMedia": true,
            "dictationAction": "paste"
         }
      }
   }
}
EOF
  log_success "Vicinae settings.json created"
  add_reminder "Install Vicinae (if missing) and the 'store.raycast.translate' extension."
}

# ==============================================================================
# 13a. Custom Vicinae Extensions (people-app, life-dashboard)
# ==============================================================================

install_vicinae_extensions() {
  local ext_root="${XDG_DATA_HOME:-$HOME/.local/share}/vicinae/extensions"
  local specs=(
    "people|people-app|git@github.com:nl0-wetsnow/people-app.git"
    "life-dashboard|life-dashboard|git@github.com:nl0-wetsnow/life-dashboard.git"
  )

  local missing=()
  local spec ext_name repo_name repo_url
  for spec in "${specs[@]}"; do
    IFS='|' read -r ext_name repo_name repo_url <<<"$spec"
    if [[ -f "${ext_root}/${ext_name}/package.json" ]]; then
      log_success "Vicinae extension '${ext_name}' already installed"
    else
      missing+=("$spec")
    fi
  done

  if [[ ${#missing[@]} -eq 0 ]]; then
    return 0
  fi

  local task_bin=""
  if command -v task >/dev/null 2>&1; then
    task_bin=$(command -v task)
  elif [[ -x /home/linuxbrew/.linuxbrew/bin/task ]]; then
    task_bin="/home/linuxbrew/.linuxbrew/bin/task"
  elif command -v brew >/dev/null 2>&1 || [[ -x /home/linuxbrew/.linuxbrew/bin/brew ]]; then
    local brew_bin
    brew_bin=$(command -v brew 2>/dev/null || echo /home/linuxbrew/.linuxbrew/bin/brew)
    log_info "Installing go-task via Homebrew..."
    if run_cmd "$brew_bin" install go-task/tap/go-task; then
      task_bin=$(command -v task 2>/dev/null || echo /home/linuxbrew/.linuxbrew/bin/task)
    fi
  fi

  if [[ -z "$task_bin" || ! -x "$task_bin" ]]; then
    log_warn "go-task (task) not found — cannot build custom Vicinae extensions"
    add_reminder "Install go-task, clone people-app & life-dashboard into ~/src, and run 'task vicinae-install' in each."
    return 0
  fi

  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    if [[ -x /home/linuxbrew/.linuxbrew/bin/node && -x /home/linuxbrew/.linuxbrew/bin/npm ]]; then
      export PATH="/home/linuxbrew/.linuxbrew/bin:$PATH"
    else
      install_dnf_packages_if_missing "Node/npm for Vicinae extensions" nodejs npm
    fi
  fi

  for spec in "${missing[@]}"; do
    IFS='|' read -r ext_name repo_name repo_url <<<"$spec"
    local repo_dir="$HOME/src/${repo_name}"

    if [[ ! -d "$repo_dir/.git" ]]; then
      if [[ ! -f "$HOME/.ssh/identity.git" && ! -f "$HOME/.ssh/id_ed25519" && ! -f "$HOME/.ssh/id_rsa" && -z "${SSH_AUTH_SOCK:-}" ]]; then
        log_warn "No GitHub SSH key found — skipping clone of private repo ${repo_name}"
        add_reminder "After configuring GitHub SSH auth, clone ${repo_url} to ${repo_dir} and run 'task vicinae-install'."
        continue
      fi

      log_info "Cloning ${repo_name} into ${repo_dir}..."
      mkdir -p "$(dirname "$repo_dir")"
      local clone_env=()
      if [[ -f "$HOME/.ssh/identity.git" ]] && ! grep -qi 'github\.com' "$HOME/.ssh/config" 2>/dev/null; then
        clone_env=(env GIT_SSH_COMMAND="ssh -i $HOME/.ssh/identity.git -o IdentitiesOnly=yes")
      fi
      if ! run_cmd "${clone_env[@]}" git clone "$repo_url" "$repo_dir"; then
        log_warn "Failed to clone ${repo_name} (private repo requires GitHub SSH access)"
        add_reminder "Clone ${repo_url} to ${repo_dir} and run 'task vicinae-install'."
        continue
      fi
    fi

    log_info "Installing Vicinae extension '${ext_name}' via 'task vicinae-install'..."
    if run_cmd bash -c "cd '$repo_dir' && '$task_bin' vicinae-install"; then
      log_success "Vicinae extension '${ext_name}' installed"
      add_reminder "Configure preferences (Server URL & token) for the '${ext_name}' Vicinae extension."
    else
      log_warn "Failed to build/install Vicinae extension '${ext_name}'"
      add_reminder "Run 'cd ${repo_dir} && task vicinae-install' to install the '${ext_name}' Vicinae extension."
    fi
  done
}

# ==============================================================================
# 13b. Built-In Speakers (Apple Silicon / aurora-speaker-upgrade)
# ==============================================================================

setup_speakers() {
  if ! is_apple_silicon || ! command -v aurora-speaker-upgrade >/dev/null 2>&1; then
    return 0
  fi

  if [[ -s /run/speakerguardd-graph/speakerguardd-owns-speakers ]] \
     && grep -qx 'result=pass' /run/speakerguardd-graph/state 2>/dev/null \
     && systemctl is-active speakerguardd-v2.service >/dev/null 2>&1; then
    log_success "Built-in speakers already enabled (speakerguardd-v2 active)"
    return 0
  fi

  log_info "Checking built-in speaker upgrade (aurora-speaker-upgrade --check)..."
  if run_cmd sudo aurora-speaker-upgrade --check; then
    log_info "Check passed — enabling built-in speakers (aurora-speaker-upgrade run)..."
    if run_cmd sudo aurora-speaker-upgrade run; then
      log_success "Built-in speakers enabled (speakerguardd-v2)"
      return 0
    fi
  fi

  log_warn "Could not automatically enable built-in speakers"
  add_reminder "Built-in speakers are not switched to speakerguardd-v2 yet; run: sudo aurora-speaker-upgrade status && sudo aurora-speaker-upgrade --check && sudo aurora-speaker-upgrade run"
}

# ==============================================================================
# Manual Reminders
# ==============================================================================

collect_manual_reminders() {
  [[ -f "$HOME/AppImages/bionic.appimage" ]] || add_reminder "Download Bionic AppImage from https://lmstudio.ai and add via Gear Lever (no static URL)."
  [[ -f "$HOME/AppImages/lmstudio.appimage" ]] || add_reminder "Download LM Studio AppImage from https://lmstudio.ai/download and add via Gear Lever (no static URL)."

  if flatpak info com.hunterwittenborn.Alto >/dev/null 2>&1; then
    add_reminder "Alto + Dropbox: sync specific subfolders (not the entire root) and optionally use your own Dropbox App ID to avoid rate limits & 5-minute timeouts."
  fi

  if command -v flatpak >/dev/null 2>&1 && flatpak info --arch="$(uname -m)" io.github.todesengelx.ReolinkLinux >/dev/null 2>&1; then
    add_reminder "Reolink Linux Client SSH tunnel (fish):
      set -x CAMERA_IP 192.168.86.64
      sudo ssh -F ${HOME}/.ssh/config -i ${HOME}/.ssh/identity.git -N -L 80:\$CAMERA_IP:80 -L 9000:\$CAMERA_IP:9000 -L 1935:\$CAMERA_IP:1935 -L 8443:\$CAMERA_IP:443 -L 554:\$CAMERA_IP:554 pi-dacha"
  fi
}

# ==============================================================================
# Main
# ==============================================================================

main() {
  if ! is_aurora_fedora_remix; then
    log_info "Not running Aurora Fedora Remix — skipping setup_fedora.sh"
    exit 0
  fi

  log_info "Starting Aurora Fedora Remix setup (arch=$(uname -m))..."

  guard_profile
  setup_fast_dnf_mirrors
  setup_fedora_repos
  install_fedora_extra_packages
  install_aurora_gaming
  install_flatpak_apps
  enable_services
  setup_fingerprint
  install_toshy
  setup_toshy_screenshot_remap
  setup_kde_task_switcher
  setup_kde_steam_rules
  setup_track_notifier
  install_antigravity_app
  install_littlesnitch
  install_slack
  install_reolink
  install_vicinae
  install_agy_cli
  install_hermes
  setup_vicinae_config
  install_vicinae_extensions
  setup_speakers
  collect_manual_reminders

  if [[ ${#WARNINGS[@]} -eq 0 ]]; then
    log_success "Fedora setup complete (0 warnings/errors). Log: ${LOG_FILE}"
  else
    echo ""
    log_warn "Fedora setup finished with ${#WARNINGS[@]} warning(s)/error(s) (log: ${LOG_FILE}):"
    for w in "${WARNINGS[@]}"; do
      echo -e "  - \033[33m$w\033[0m"
    done
    echo ""
  fi

  if [[ ${#POST_INSTALL_MESSAGES[@]} -gt 0 ]]; then
    echo ""
    log_info "Fedora Manual / Follow-up Steps:"
    for msg in "${POST_INSTALL_MESSAGES[@]}"; do
      echo -e "  - \033[33m$msg\033[0m"
    done
    echo ""
  fi
}

main "$@"
