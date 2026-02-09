#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

All arguments are optional. Missing values will be prompted interactively.

Options:
  --type TYPE          Repository type: client, server, or pentesting
  --host HOST          Host name (flake output) to install
  --disk DISK          Target disk (e.g., /dev/nvme0n1)
  --repo URL           Flake URL (default: github:QF0xB/dotfiles)
  --rev REV            Flake ref/rev (default: master)
  --swap SIZE          Swap size (e.g., 16G) or 0 for none (default: 0)
  --encrypt            Use LUKS encryption for ZFS partition
  --half-disk          Use only half of the disk (50% for root partition)
  --restore FILE       Restore /persist from ZFS snapshot stream file
  --interactive        Explicitly enable interactive mode (prompts for all values)
  --yes                Skip confirmation prompts
  --help               Show this help message

Examples:
  # Fully interactive (all prompts)
  $0

  # Partially interactive (some values provided)
  $0 --type client --host QPC

  # Non-interactive (all values provided)
  $0 --type client --host QPC --disk /dev/nvme0n1 --yes

  # Explicitly interactive
  $0 --interactive
EOF
  exit 1
}

yesno() {
  local prompt="$1"
  local default="${2:-}"
  
  # If --yes flag is set, return default or yes
  if [[ "${SKIP_PROMPTS:-0}" == "1" ]]; then
    [[ "$default" == "y" ]] && return 0 || return 1
  fi
  
  while true; do
    local prompt_text="$prompt [y/n]"
    [[ -n "$default" ]] && prompt_text="$prompt_text (default: $default)"
    read -rp "$prompt_text " yn
    yn="${yn:-$default}"
    case "$yn" in
      [Yy]*) return 0;;
      [Nn]*) return 1;;
      *) echo "Please answer yes or no.";;
    esac
  done
}

# Validate and set defaults based on repo type
configure_for_type() {
  local repo_type="$1"
  
  case "$repo_type" in
    client|pentesting)
      # Client/pentesting: Use impermanence (tmpfs root, persistent /nix and /persist)
      # These are handled by the disko config from the repo
      echo "Configuring for $repo_type: Using impermanence setup" >&2
      ;;
    server)
      # Server: Normal ZFS without impermanence
      echo "Configuring for server: Using standard ZFS (no impermanence)" >&2
      # Servers typically don't need encryption by default, but allow override
      ENCRYPT="${ENCRYPT:-0}"
      ;;
    *)
      echo "Error: Invalid repository type: $repo_type" >&2
      echo "Valid types: client, server, pentesting" >&2
      exit 1
      ;;
  esac
}

# Convert flake URL to SSH format for nixos-install (git+ssh://)
# This ensures private repos work without using HTTPS/API
flake_to_install_url() {
  local flake_url="$1"
  local rev="$2"
  
  # Handle github:user/repo format - convert to git+ssh://
  if [[ "$flake_url" =~ ^github:([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git+ssh://git@github.com/${user}/${repo}?ref=${rev}"
    return 0
  fi
  
  # If already in git+ssh:// format, just add ref if not present
  if [[ "$flake_url" =~ ^git\+ssh:// ]]; then
    if [[ "$flake_url" =~ \?ref= ]]; then
      echo "$flake_url"
    else
      echo "${flake_url}?ref=${rev}"
    fi
    return 0
  fi
  
  # If it's already in git@ format, convert to git+ssh://
  if [[ "$flake_url" =~ ^git@github\.com:([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    echo "git+ssh://git@github.com/${user}/${repo}?ref=${rev}"
    return 0
  fi
  
  # Handle git+https:// format - convert to SSH
  if [[ "$flake_url" =~ ^git\+https?://github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git+ssh://git@github.com/${user}/${repo}?ref=${rev}"
    return 0
  fi
  
  # Handle https://github.com format - convert to SSH
  if [[ "$flake_url" =~ ^https?://github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git+ssh://git@github.com/${user}/${repo}?ref=${rev}"
    return 0
  fi
  
  # Fallback: return as-is (might be a path or other format)
  echo "$flake_url"
}

# Convert flake URL to git URL (for git clone operations)
# Always use SSH format (git@github.com) for GitHub repos to support private repos
flake_to_git_url() {
  local flake_url="$1"
  
  # Handle github:user/repo format - always convert to SSH (git@github.com)
  if [[ "$flake_url" =~ ^github:([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    # Remove .git suffix if present, and any query parameters
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git@github.com:${user}/${repo}.git"
    return 0
  fi
  
  # Handle git+https:// format - convert to SSH
  if [[ "$flake_url" =~ ^git\+https?://github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git@github.com:${user}/${repo}.git"
    return 0
  fi
  
  # Handle https://github.com format - convert to SSH
  if [[ "$flake_url" =~ ^https?://github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git@github.com:${user}/${repo}.git"
    return 0
  fi
  
  # Handle git+ssh://git@github.com/user/repo format (for private repos with SSH keys)
  # Convert git+ssh://git@github.com/user/repo.git to git@github.com:user/repo.git
  if [[ "$flake_url" =~ ^git\+ssh://git@github\.com/([^/]+)/(.+)$ ]]; then
    local user="${BASH_REMATCH[1]}"
    local repo="${BASH_REMATCH[2]}"
    # Remove .git suffix if present, and any query parameters
    repo="${repo%%.git*}"
    repo="${repo%%\?*}"
    echo "git@github.com:${user}/${repo}.git"
    return 0
  fi
  
  # Handle git+ssh:// format (generic)
  if [[ "$flake_url" =~ ^git\+ssh:// ]]; then
    # Remove git+ssh:// prefix and convert to git@ format if needed
    local ssh_url="${flake_url#git+ssh://}"
    # If it's already in git@ format, use it directly
    if [[ "$ssh_url" =~ ^git@ ]]; then
      echo "$ssh_url"
    else
      # Otherwise, try to convert ssh://git@host/path to git@host:path
      if [[ "$ssh_url" =~ ^git@([^/]+)/(.+)$ ]]; then
        echo "git@${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"
      else
        echo "$ssh_url"
      fi
    fi
    return 0
  fi
  
  # If it's already in git@ format, return as-is
  if [[ "$flake_url" =~ ^git@ ]]; then
    echo "$flake_url"
    return 0
  fi
  
  # If it's ssh:// format, try to convert to git@ format
  if [[ "$flake_url" =~ ^ssh:// ]]; then
    echo "$flake_url"
    return 0
  fi
  
  # If we can't convert it, return as-is and let git handle it
  echo "$flake_url"
}

# Get disko config from repository
get_disko_config() {
  local repo_type="$1"
  local repo_url="$2"
  local rev="$3"
  local host="$4"
  # Use appropriate cache directory (works for both regular user and root)
  local cache_dir
  if [[ -n "${SUDO_USER:-}" ]] && [[ -w "${HOME}/.cache" ]] 2>/dev/null; then
    cache_dir="${HOME}/.cache/qnix-iso"
  else
    # Use root's home or /tmp if HOME is not writable
    cache_dir="${HOME:-/root}/.cache/qnix-iso"
    [[ -w "$(dirname "$cache_dir")" ]] 2>/dev/null || cache_dir="/tmp/qnix-iso-cache"
  fi
  local temp_repo="${cache_dir}/repo-temp-$$"
  local disko_config="${cache_dir}/disko-${repo_type}-${host}.nix"
  
  mkdir -p "$cache_dir"
  
  # Convert flake URL to git URL
  local git_url
  git_url=$(flake_to_git_url "$repo_url")
  
  echo "Fetching disko configuration from repository: $git_url (rev: $rev)..." >&2
  
  # Clean up any existing temp repo
  rm -rf "$temp_repo"
  
  # Clone the repository
  # First try with branch (for branch names like master, main, etc.)
  if ! git clone --depth 1 --branch "$rev" "$git_url" "$temp_repo" 2>/dev/null; then
    # Try without branch (might be a commit hash or tag)
    if ! git clone --depth 1 "$git_url" "$temp_repo" 2>/dev/null; then
      echo "Warning: Could not clone repository. Using generic disko config." >&2
      create_generic_disko_config "$disko_config"
      echo "$disko_config"
      return 0
    fi
    
    # If we cloned without branch, try to checkout the specific rev
    if [[ -d "$temp_repo/.git" ]]; then
      (cd "$temp_repo" && git fetch --depth 1 origin "$rev" 2>/dev/null && git checkout "$rev" 2>/dev/null || true)
    fi
  fi
  
  # Look for disko.nix in common locations:
  # 1. hosts/<host>/disko.nix (host-specific)
  # 2. disko.nix (root)
  # 3. Any disko.nix file in the repo
  
  local found_disko=""
  
  # Try host-specific first
  if [[ -n "$host" ]] && [[ -f "$temp_repo/hosts/$host/disko.nix" ]]; then
    found_disko="$temp_repo/hosts/$host/disko.nix"
  # Try root disko.nix
  elif [[ -f "$temp_repo/disko.nix" ]]; then
    found_disko="$temp_repo/disko.nix"
  # Search for any disko.nix
  else
    local match_file
    match_file=$(find "$temp_repo" -name "disko.nix" -type f 2>/dev/null | head -1)
    if [[ -n "$match_file" ]] && [[ -f "$match_file" ]]; then
      found_disko="$match_file"
    fi
  fi
  
  if [[ -n "$found_disko" ]] && [[ -f "$found_disko" ]]; then
    cp "$found_disko" "$disko_config"
    echo "Using disko config from repository: $found_disko" >&2
  else
    echo "Warning: No disko.nix found in repository. Using generic config." >&2
    create_generic_disko_config "$disko_config"
  fi
  
  # Clean up temp repo
  rm -rf "$temp_repo"
  
  echo "$disko_config"
}

# Create a generic disko config
create_generic_disko_config() {
  local config_path="$1"
  cat > "$config_path" <<'DISKO_EOF'
{ lib, ... }:

let
  disk = builtins.getEnv "DISK";
  swapSize = builtins.getEnv "SWAP_SIZE";
  haveSwap = swapSize != "" && swapSize != "0";
  halfSize = (builtins.getEnv "HALF_SIZE") == "1";
  encrypt = (builtins.getEnv "ENCRYPT") == "1";
in
{
  assertions = [{
    assertion = disk != "";
    message = "Set DISK=/dev/<disk> when running disko.";
  }];

  disko.devices = {
    disk.main = {
      type = "disk";
      device = disk;

      content = {
        type = "gpt";
        partitions =
          {
            ESP = {
              size = "1G";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };
          }
          // lib.optionalAttrs haveSwap {
            swap = {
              size = swapSize;
              type = "8200";
              content = { type = "swap"; };
            };
          }
          // {
            root = {
              size = if halfSize then "50%" else "100%";
              type = if encrypt then "8309" else "BF01";
              content =
                if encrypt then {
                  type = "luks";
                  name = "cryptroot";
                  content = {
                    type = "zfs";
                    pool = "zroot";
                  };
                } else {
                  type = "zfs";
                  pool = "zroot";
                };
            };
          };
      };
    };

    zpool.zroot = {
      type = "zpool";
      options = {
        ashift = "12";
        autotrim = "on";
      };
      rootFsOptions = {
        compression = "zstd";
        acltype = "posixacl";
        atime = "off";
        xattr = "sa";
        normalization = "formD";
      };
      datasets = {
        root = { type = "zfs_fs"; mountpoint = "/"; };
        persist = { type = "zfs_fs"; mountpoint = "/persist"; };
        nix = { type = "zfs_fs"; mountpoint = "/nix"; };
        cache = { type = "zfs_fs"; mountpoint = "/cache"; };
      };
    };
  };
}
DISKO_EOF
}

# Check if we need to enter nix shell (before argument parsing to preserve args)
if ! command -v disko >/dev/null 2>&1; then
  # Re-execute with nix shell, preserving all original arguments
  exec nix shell \
    nixpkgs#util-linux \
    nixpkgs#zfs \
    nixpkgs#cryptsetup \
    nixpkgs#git \
    --command bash "$0" "$@"
fi

# Parse command-line arguments
REPO_TYPE=""
HOST=""
DISK=""
REPO=""
REV=""
SWAP_SIZE=""
ENCRYPT=""
HALF_SIZE=0
RESTORE=0
SNAPSHOT_FILE=""
SKIP_PROMPTS=0
INTERACTIVE=0

while [[ $# -gt 0 ]]; do
  case $1 in
    --type)
      REPO_TYPE="$2"
      shift 2
      ;;
    --host)
      HOST="$2"
      shift 2
      ;;
    --disk)
      DISK="$2"
      shift 2
      ;;
    --repo)
      REPO="$2"
      shift 2
      ;;
    --rev)
      REV="$2"
      shift 2
      ;;
    --swap)
      SWAP_SIZE="$2"
      shift 2
      ;;
    --encrypt)
      ENCRYPT=1
      shift
      ;;
    --half-disk)
      HALF_SIZE=1
      shift
      ;;
    --restore)
      RESTORE=1
      SNAPSHOT_FILE="$2"
      shift 2
      ;;
    --interactive)
      INTERACTIVE=1
      shift
      ;;
    --yes)
      SKIP_PROMPTS=1
      shift
      ;;
    --help|-h)
      usage
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      ;;
  esac
done

# Prompt for missing values (or all if --interactive is set)
if [[ "$INTERACTIVE" == "1" ]] || [[ -z "$REPO_TYPE" ]]; then
    default_choice=""
    if [[ -n "$REPO_TYPE" ]]; then
      case "$REPO_TYPE" in
        client) default_choice="1";;
        server) default_choice="2";;
        pentesting) default_choice="3";;
      esac
    fi
    echo "Repository type:"
    echo "  1) client (desktop/laptop with impermanence)"
    echo "  2) server (standard ZFS, no impermanence)"
    echo "  3) pentesting (with impermanence)"
    prompt="Select type [1-3]"
    [[ -n "$default_choice" ]] && prompt="$prompt (default: $default_choice)"
    prompt="$prompt: "
    while true; do
      read -rp "$prompt" choice
      choice="${choice:-$default_choice}"
      case "$choice" in
        1) REPO_TYPE="client"; break;;
        2) REPO_TYPE="server"; break;;
        3) REPO_TYPE="pentesting"; break;;
        *) echo "Please enter 1, 2, or 3.";;
      esac
    done
fi

if [[ "$INTERACTIVE" == "1" ]] || [[ -z "$HOST" ]]; then
  default_host=""
  [[ -n "$HOST" ]] && default_host="$HOST"
  prompt="Host (flake output) to install"
  [[ -n "$default_host" ]] && prompt="$prompt [default: $default_host]"
  prompt="$prompt: "
  read -rp "$prompt" input_host
  HOST="${input_host:-$default_host}"
  [[ -n "$HOST" ]] || { echo "Error: Host must not be empty." >&2; exit 1; }
fi

if [[ "$INTERACTIVE" == "1" ]] || [[ -z "$DISK" ]]; then
  if [[ -z "$DISK" ]]; then
    # VM special-case
    if [[ -b "/dev/vda" ]]; then
      DISK="/dev/vda"
      echo "Detected VM disk: $DISK"
      if [[ "$INTERACTIVE" == "1" ]]; then
        read -rp "Use /dev/vda? [Y/n]: " confirm
        [[ "$confirm" =~ ^[Nn]$ ]] && DISK=""
      fi
    fi
    
    if [[ -z "$DISK" ]]; then
      echo "Available disks:"
      lsblk -ndo NAME,SIZE,MODEL,TYPE | awk '$4=="disk"{printf "  /dev/%s  %s  %s\n",$1,$2,$3}'
      echo
      read -rp "Enter disk to install to (e.g. /dev/nvme0n1): " DISK
    fi
  elif [[ "$INTERACTIVE" == "1" ]]; then
    # Even if DISK is set, prompt in interactive mode
    prompt="Target disk [default: $DISK]: "
    read -rp "$prompt" input_disk
    [[ -n "$input_disk" ]] && DISK="$input_disk"
  fi
fi

[[ -b "$DISK" ]] || { echo "Error: Not a block device: $DISK" >&2; exit 1; }

# Set defaults for optional values
REPO="${REPO:-github:QF0xB/qnix-client}"
REV="${REV:-main}"
SWAP_SIZE="${SWAP_SIZE:-0}"
ENCRYPT="${ENCRYPT:-0}"

# Prompt for optional values if interactive mode or missing
if [[ "$INTERACTIVE" == "1" ]]; then
  read -rp "Flake URL [default: $REPO]: " input_repo
  [[ -n "$input_repo" ]] && REPO="$input_repo"
  
  read -rp "Flake ref/rev [default: $REV]: " input_rev
  [[ -n "$input_rev" ]] && REV="$input_rev"
  
  read -rp "Swap size (e.g., 16G) or 0 for none [default: $SWAP_SIZE]: " input_swap
  [[ -n "$input_swap" ]] && SWAP_SIZE="$input_swap"
  
  if yesno "Use LUKS encryption for ZFS partition?" "$([ "$ENCRYPT" == "1" ] && echo "y" || echo "n")"; then
    ENCRYPT=1
  else
    ENCRYPT=0
  fi
  
  if yesno "Use only half of the disk (50% for root partition)?" "$([ "$HALF_SIZE" == "1" ] && echo "y" || echo "n")"; then
    HALF_SIZE=1
  else
    HALF_SIZE=0
  fi
  
  if yesno "Restore /persist from a ZFS snapshot stream file?" "$([ "$RESTORE" == "1" ] && echo "y" || echo "n")"; then
    RESTORE=1
    prompt="Path to snapshot stream file"
    [[ -n "$SNAPSHOT_FILE" ]] && prompt="$prompt [default: $SNAPSHOT_FILE]"
    prompt="$prompt: "
    read -rp "$prompt" input_file
    SNAPSHOT_FILE="${input_file:-$SNAPSHOT_FILE}"
    [[ -f "$SNAPSHOT_FILE" ]] || { echo "Error: No such file: $SNAPSHOT_FILE" >&2; exit 1; }
  else
    RESTORE=0
    SNAPSHOT_FILE=""
  fi
fi

# Validate restore file if specified
if [[ "$RESTORE" == "1" ]] && [[ -n "$SNAPSHOT_FILE" ]]; then
  [[ -f "$SNAPSHOT_FILE" ]] || { echo "Error: No such file: $SNAPSHOT_FILE" >&2; exit 1; }
fi

# Configure defaults based on repo type
configure_for_type "$REPO_TYPE"

# Confirm before proceeding
if [[ "$SKIP_PROMPTS" != "1" ]]; then
  echo
  echo "Installation configuration:"
  echo "  Type: $REPO_TYPE"
  echo "  Host: $HOST"
  echo "  Disk: $DISK"
  echo "  Repository: $REPO"
  echo "  Revision: $REV"
  echo "  Swap: $SWAP_SIZE"
  echo "  Encryption: $([ "$ENCRYPT" == "1" ] && echo "yes" || echo "no")"
  echo "  Half disk: $([ "$HALF_SIZE" == "1" ] && echo "yes (50%)" || echo "no (100%)")"
  [[ "$RESTORE" == "1" ]] && echo "  Restore from: $SNAPSHOT_FILE"
  echo
  echo "This will irreversibly wipe the entire disk: $DISK"
  yesno "Proceed?" "n" || exit 0
fi

SUDO="sudo"
[[ -x /run/wrappers/bin/sudo ]] && SUDO="/run/wrappers/bin/sudo"

# Validate DISK is set and is an absolute path
if [[ -z "$DISK" ]]; then
  echo "Error: DISK is not set." >&2
  exit 1
fi

if [[ "$DISK" != /* ]]; then
  echo "Error: DISK must be an absolute path (e.g., /dev/nvme0n1), got: $DISK" >&2
  exit 1
fi

# Get disko config from repository
echo "Fetching disko configuration from repository..."
DISKO_CONFIG=$(get_disko_config "$REPO_TYPE" "$REPO" "$REV" "$HOST")

# Export environment variables for disko
export DISK SWAP_SIZE ENCRYPT HALF_SIZE

# Verify environment variables are set
echo "Environment variables:"
echo "  DISK=$DISK"
echo "  SWAP_SIZE=$SWAP_SIZE"
echo "  ENCRYPT=$ENCRYPT"
echo "  HALF_SIZE=$HALF_SIZE"

# Ensure environment variables are available to disko
# Set them explicitly in the environment that disko will use
echo
echo "Running disko (ENCRYPT=$ENCRYPT, SWAP_SIZE=$SWAP_SIZE, HALF_SIZE=$HALF_SIZE) ..."
"$SUDO" env DISK="$DISK" SWAP_SIZE="$SWAP_SIZE" ENCRYPT="$ENCRYPT" HALF_SIZE="$HALF_SIZE" disko --mode disko "$DISKO_CONFIG"
"$SUDO" env DISK="$DISK" SWAP_SIZE="$SWAP_SIZE" ENCRYPT="$ENCRYPT" HALF_SIZE="$HALF_SIZE" disko --mode mount "$DISKO_CONFIG"

# Create blank snapshot
"$SUDO" zfs snapshot zroot/root@blank 2>/dev/null || true

# Optional /persist restore
if [[ "$RESTORE" == "1" ]]; then
  echo "Restoring zroot/persist from stream: $SNAPSHOT_FILE"
  "$SUDO" zfs umount -f zroot/persist >/dev/null 2>&1 || true
  "$SUDO" zfs destroy -r zroot/persist
  "$SUDO" zfs receive -o mountpoint=/persist zroot/persist < "$SNAPSHOT_FILE"
fi

# Convert flake URL to SSH format for nixos-install (private repos require SSH, not HTTPS/API)
FLAKE_URL_FOR_INSTALL=$(flake_to_install_url "$REPO" "$REV")

# Ensure github.com is in known_hosts to avoid interactive prompt
if [[ ! -f /root/.ssh/known_hosts ]] || ! grep -q "github.com" /root/.ssh/known_hosts 2>/dev/null; then
  mkdir -p /root/.ssh
  ssh-keyscan -t ed25519 github.com >> /root/.ssh/known_hosts 2>/dev/null || true
  chmod 600 /root/.ssh/known_hosts 2>/dev/null || true
fi

echo
echo "Installing NixOS: ${FLAKE_URL_FOR_INSTALL}#${HOST}"
# Use --no-write-lock-file to avoid lock file write errors during installation
"$SUDO" nixos-install --no-root-password --no-write-lock-file --flake "${FLAKE_URL_FOR_INSTALL}#${HOST}" --option tarball-ttl 0

echo
echo "Installation complete. It is now safe to reboot."

