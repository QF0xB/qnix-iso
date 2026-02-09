import sys
import os
import re
import argparse
import getpass
import tempfile
import shutil
import shlex

import subprocess
from pathlib import Path


STATE_FILE = Path("/tmp/.qnix-install-state")


def get_state_file() -> Path:
    """
    Return the path to the state file used to track completed steps.
    
    Uses /tmp/.qnix-install-state which persists for the current boot session.
    """
    STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
    STATE_FILE.touch(exist_ok=True)
    return STATE_FILE


def has_done(step: str) -> bool:
    """Check if a step name is recorded as completed."""
    state_file = get_state_file()
    try:
        return any(line.strip() == step for line in state_file.read_text().splitlines())
    except Exception:
        return False


def mark_done(step: str) -> None:
    """Append a completed step to the state file."""
    state_file = get_state_file()
    try:
        with state_file.open("a") as f:
            f.write(step + "\n")
    except Exception:
        # Failing to record progress should not abort the install
        print(f"Warning: failed to record step '{step}' in {state_file}", file=sys.stderr)


def run_step(name: str, func, *args, **kwargs) -> bool:
    """
    Run a named step exactly once; on re-run, skip if already completed.

    The step function should return 0 on success, non‑zero on failure.
    """
    if has_done(name):
        print(f"[SKIP] {name}")
        return True

    print(f"[RUN ] {name}")
    rc = func(*args, **kwargs)
    if rc == 0:
        mark_done(name)
        return True

    print(f"[FAIL] {name} (code {rc})", file=sys.stderr)
    return False

def prompt_for_value(prompt: str, default: str | None = None) -> str:
    full_prompt = prompt
    if default is not None:
        full_prompt += f" [default: {default}]: "
    else:
        full_prompt += ": "
    result = input(full_prompt)
    return result if result else (default or "")


def prompt_for_choice(title: str, choices: list[tuple[str, str]], default: int | None = None) -> int:
    """
    Prompt for a choice from a numbered list with descriptions.
    
    Args:
        title: The title/header for the prompt
        choices: List of (name, description) tuples
        default: Default choice index (1-based)
    
    Returns:
        Selected choice index (1-based)
    """
    print(f"{title}:")
    for i, (name, description) in enumerate(choices, 1):
        print(f"  {i}) {name} {f"({description})" if description else ""}")
    
    print()
    prompt = f"Select {title.lower()} [1-{len(choices)}]"
    if default is not None:
        prompt += f" (default: {default})"
    prompt += ": "
    
    while True:
        result = input(prompt).strip()
        if not result and default is not None:
            return default
        if result.isdigit():
            choice = int(result)
            if 1 <= choice <= len(choices):
                return choice
        print(f"Invalid choice: {result}. Please enter a number between 1 and {len(choices)}.")

def prompt_for_boolean(prompt: str, default: bool = False) -> bool:
    full_prompt = f"{prompt} [{"Y" if default else "y"}/{"N" if not default else "n"}]: "
    
    result = input(full_prompt)
    if result == "y" or result == "Y":
        return True
    elif result == "n" or result == "N":
        return False
    else:
        print(f"Invalid choice: {result}")
        return prompt_for_boolean(prompt, default)

def prompt_for_int(prompt: str, min: int = 1, max: int = 3) -> int:
    full_prompt = f"{prompt} [1-3]: "
    
    result = input(full_prompt)
    if not result.isdigit():
        print(f"Invalid input: {result}")
        return prompt_for_int(prompt, min, max)
    result = int(result)
    if result < min or result > max:
        print(f"Invalid choice: {result}")
        return prompt_for_int(prompt, min, max)
    return result

def flake_to_git_url(url: str) -> str:
    """Convert flake URL to git SSH URL."""
    if url.startswith("github:"):
        # github:user/repo -> git@github.com:user/repo.git
        parts = url.split(":", 1)[1]
        return f"git@github.com:{parts}.git"
    elif url.startswith("git+ssh://git@github.com/"):
        # git+ssh://git@github.com/user/repo -> git@github.com:user/repo.git
        parts = url.replace("git+ssh://git@github.com/", "").split("?")[0]
        return f"git@github.com:{parts}.git" if not parts.endswith(".git") else f"git@github.com:{parts}"
    elif url.startswith("git@github.com:"):
        # Already in correct format, just ensure .git suffix
        return url if url.endswith(".git") else f"{url}.git"
    elif url.startswith("https://github.com/"):
        # https://github.com/user/repo -> git@github.com:user/repo.git
        parts = url.replace("https://github.com/", "").split("/")
        return f"git@github.com:{parts[0]}/{parts[1]}.git"
    else:
        # Return as-is (might be a path or other format)
        return url

def git(cmd: list[str], cwd: Path | None = None, capture_output: bool = True):
    """Run a git command."""
    result = subprocess.run(
        ["git", *cmd],
        cwd=cwd,
        check=False,
        stdout=subprocess.PIPE if capture_output else None,
        stderr=subprocess.PIPE if capture_output else None,
        text=True,
    )
    return result

def validate_repo_and_branch(git_url: str, rev: str) -> bool:
    """Check if repository and branch/rev exist."""

    target_dir = Path(git_url.split("/")[-1].replace(".git", ""))
    if target_dir.exists():
        return True

    print(f"Validating repository and branch...")
    print(f"Testing if repository is accessible: {git_url}")
    
    # Check if repository is accessible
    result = git(["ls-remote", "--exit-code", git_url], capture_output=True)
    if result.returncode != 0:
        print(f"Error: Repository not found or not accessible: {git_url}")
        print("Please check:")
        print("  - The repository URL is correct")
        print("  - You have SSH access to the repository (for private repos)")
        print("  - Your SSH keys are set up correctly")
        return False
    
    print(f"Testing if branch/rev exists: {rev}")
    
    # Check if branch/rev exists
    result = git(["ls-remote", "--exit-code", "--heads", "--tags", git_url, rev], capture_output=True)
    if result.returncode != 0:
        # Try as a commit hash
        result = git(["ls-remote", "--exit-code", git_url, rev], capture_output=True)
        if result.returncode != 0:
            print(f"Error: Branch/tag/commit '{rev}' not found in repository: {git_url}")
            print("Please check that the branch, tag, or commit exists.")
            return False
    
    print("✓ Repository and branch validated successfully")
    return True

def clone_repository(git_url: str, rev: str, target_dir: Path | None = None) -> Path | None:
    """Clone repository to target directory and checkout the specified branch/rev."""
    if target_dir is None:
        # Extract repo name from git URL
        repo_name = git_url.split("/")[-1].replace(".git", "")
        target_dir = Path(repo_name)
    
    if target_dir.exists():
        print(f"✓ Repository already cloned to {target_dir}")
        return target_dir

    print(f"Cloning repository: {git_url} (rev: {rev}) to {target_dir}")
    
    # Try cloning with branch first
    result = git(["clone", "--depth", "1", "--branch", rev, git_url, str(target_dir)], capture_output=False)
    if result.returncode != 0:
        # Try without branch (might be a commit hash or tag)
        result = git(["clone", "--depth", "1", git_url, str(target_dir)], capture_output=False)
        if result.returncode != 0:
            print(f"Error: Failed to clone repository: {git_url}")
            return None
    
    # Ensure we're on the correct branch/rev
    if target_dir.exists() and (target_dir / ".git").exists():
        # Fetch the specific rev if we don't have it
        result = git(["fetch", "--depth", "1", "origin", rev], cwd=target_dir, capture_output=True)
        if result.returncode == 0:
            # Checkout the specific rev
            result = git(["checkout", rev], cwd=target_dir, capture_output=False)
            if result.returncode == 0:
                print(f"✓ Checked out {rev}")
            else:
                print(f"Warning: Failed to checkout {rev}, but repository was cloned")
        else:
            print(f"Warning: Could not fetch {rev}, repository may be on default branch")
    
    return target_dir if target_dir.exists() else None

def autodetect_host_options(cloned_dir: Path) -> list[str]:
    """Autodetect host options from the cloned repository."""
    print("Autodetecting host options...")
    hosts_path = cloned_dir / "hosts"
    if not hosts_path.exists():
        print(f"Error: Hosts directory not found in {cloned_dir}")
        return []
    hosts = list(hosts_path.glob("*"))
    valid_hosts = [host.name for host in hosts if host.is_dir()]
    print(f"Found {len(valid_hosts)} valid hosts in {hosts_path}")

    return valid_hosts

def detect_available_disks() -> list[tuple[str, str]]:
    """Detect all available disks on the system."""
    disks = []
    
    # Use lsblk to get disk information
    result = subprocess.run(
        ["lsblk", "-ndo", "NAME,SIZE,MODEL,TYPE"],
        capture_output=True,
        text=True
    )
    if result.returncode == 0:
        # Parse lsblk output
        for line in result.stdout.strip().split("\n"):
            if not line:
                continue
            parts = line.split()
            if len(parts) > 0 and parts[-1] == "disk":
                name = parts[0]
                size = parts[1] if len(parts) > 1 else "unknown"
                model = " ".join(parts[2:-1]) if len(parts) > 3 else "unknown"
                disk_path = f"/dev/{name}"
                # Only include if it's a block device
                if Path(disk_path).is_block_device():
                    description = f"{size} - {model}" if model != "unknown" else size
                    disks.append((disk_path, description))
    else:
        # Fallback: check /dev for common disk names
        common_disk_patterns = ["nvme*n*", "sd[a-z]", "vd[a-z]", "hd[a-z]"]
        for pattern in common_disk_patterns:
            for disk_path in Path("/dev").glob(pattern):
                if disk_path.is_block_device():
                    # Try to get size using blockdev if available
                    size_result = subprocess.run(
                        ["blockdev", "--getsize64", str(disk_path)],
                        capture_output=True,
                        text=True
                    )
                    if size_result.returncode == 0:
                        try:
                            size_bytes = int(size_result.stdout.strip())
                            size_gb = size_bytes / (1024**3)
                            description = f"{size_gb:.1f} GB"
                        except ValueError:
                            description = "unknown size"
                    else:
                        description = "unknown size"
                    disks.append((str(disk_path), description))
    
    return sorted(disks, key=lambda x: x[0])

def run_subprocess_streaming(cmd: list[str], description: str) -> int:
    """Run a subprocess and stream its output in real-time."""
    print(f"{description}...")
    process = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,  # Line buffered
        universal_newlines=True
    )
    
    # Stream output line by line
    for line in process.stdout:
        print(line, end='', flush=True)
    
    # Wait for process to complete
    returncode = process.wait()
    
    if returncode != 0:
        print(f"\nError: {description} failed with exit code {returncode}", file=sys.stderr)
    
    return returncode

def parse_disko_config(disko_nix_path: Path) -> dict[str, str | bool | None]:
    """
    Parse disko.nix file to extract disk, swap, and encryption settings.
    
    Returns:
        dict with keys: 'disk', 'swap_size', 'encrypt'
    """
    try:
        content = disko_nix_path.read_text()
    except Exception:
        return {"disk": None, "swap_size": None, "encrypt": False}
    
    result = {
        "disk": None,
        "swap_size": None,
        "encrypt": False
    }
    
    # Extract disk device (look for device = "/dev/...")
    disk_match = re.search(r'device\s*=\s*"([^"]+)"', content)
    if disk_match:
        result["disk"] = disk_match.group(1)
    
    # Check for LUKS encryption
    result["encrypt"] = "type = \"luks\"" in content or "type = 'luks'" in content
    
    # Extract swap size (look for swap partition with size)
    # Pattern: swap = { ... size = "4G"; ... }
    swap_match = re.search(r'swap\s*=\s*\{[^}]*size\s*=\s*"([^"]+)"', content, re.DOTALL)
    if swap_match:
        result["swap_size"] = swap_match.group(1)
    else:
        # Check if swap partition exists at all
        if 'type = "8200"' in content or "type = '8200'" in content:
            # Swap exists but size might be in a variable or default
            result["swap_size"] = "unknown"
    
    return result

def check_disko_uses_luks(disko_nix_path: Path) -> bool:
    """Check if disko.nix uses LUKS encryption."""
    config = parse_disko_config(disko_nix_path)
    return config.get("encrypt", False)

def chown_recursive(path: Path, user: str, target_root: Path = Path("/mnt")) -> bool:
    """Change ownership of a file or directory to the specified user using nixos-enter."""
    try:
        # Convert path to relative path inside the installed system
        # e.g., /mnt/persist/home/user -> /persist/home/user
        relative_path = str(path).replace(str(target_root), "")
        if not relative_path:
            relative_path = "/"
        
        # Use nixos-enter to run chown inside the installed system
        # Use 'users' group by default
        result = subprocess.run(
            ["nixos-enter", "--root", str(target_root), "-c",
             f"chown -R {shlex.quote(user)}:users {shlex.quote(relative_path)}"],
            check=False,
            capture_output=True,
            text=True
        )
        return result.returncode == 0
    except Exception as e:
        print(f"Warning: Failed to change ownership: {e}", file=sys.stderr)
        return False

def extract_user_from_qnix_config(cloned_dir: Path, host: str) -> str | None:
    """Extract the first user from qnix.nix configuration."""
    qnix_nix_path = cloned_dir / "hosts" / host / "qnix.nix"
    if not qnix_nix_path.exists():
        # Try root-level qnix.nix
        qnix_nix_path = cloned_dir / "qnix.nix"
        if not qnix_nix_path.exists():
            return None
    
    try:
        content = qnix_nix_path.read_text()
        # Look for users = { "username" = { ... } }
        # Match pattern: users = { "username" = or users = { username =
        user_match = re.search(r'users\s*=\s*\{\s*"([^"]+)"\s*=|users\s*=\s*\{\s*([a-zA-Z0-9._-]+)\s*=', content)
        if user_match:
            return user_match.group(1) or user_match.group(2)
    except Exception:
        pass
    
    return None

def run_disko_config(
    cloned_dir: Path,
    host: str,
) -> int:
    """Run the disko configuration directly."""
    # Find disko.nix file
    disko_nix_path = cloned_dir / "hosts" / host / "disko.nix"
    if not disko_nix_path.exists():
        # Try root-level disko.nix
        disko_nix_path = cloned_dir / "disko.nix"
        if not disko_nix_path.exists():
            print(f"Error: disko.nix not found for host {host}", file=sys.stderr)
            return 1
    
    # Check if LUKS encryption is used
    uses_luks = check_disko_uses_luks(disko_nix_path)
    password_file = None
    
    if uses_luks:
        # Prompt for LUKS encryption password
        print("\nLUKS encryption detected. Please set the encryption password:")
        password = getpass.getpass("Enter LUKS encryption password: ")
        password_confirm = getpass.getpass("Confirm LUKS encryption password: ")
        
        if password != password_confirm:
            print("Error: Passwords do not match.", file=sys.stderr)
            return 1
        
        if not password:
            print("Error: Password cannot be empty.", file=sys.stderr)
            return 1
        
        # Write password to secure temporary file
        password_file = Path("/tmp/luks-password")
        password_file.write_text(password)
        password_file.chmod(0o600)  # Read/write for owner only
        print(f"Password file created at {password_file} (permissions: {oct(password_file.stat().st_mode)[-3:]})\n")
        
        # Verify file is readable
        if not password_file.is_file() or not os.access(password_file, os.R_OK):
            print(f"Error: Password file {password_file} is not readable", file=sys.stderr)
            return 1
    
    try:
        # Run disko with the disko.nix file directly
        # The passwordFile in settings should tell disko to read from /tmp/luks-password
        if run_subprocess_streaming(
            ["disko", "--mode", "disko", str(disko_nix_path)],
            f"Running disko configuration for {host}"
        ) != 0:
            return 1
        
        # Also run mount mode
        if run_subprocess_streaming(
            ["disko", "--mode", "mount", str(disko_nix_path)],
            "Mounting filesystems"
        ) != 0:
            return 1
    finally:
        # Clean up password file
        if password_file and password_file.exists():
            password_file.unlink()
    
    return 0

def main() -> int:
    qnix_type = True
    # Parse command-line arguments
    parser = argparse.ArgumentParser(
        description="QNix Installation Script",
        formatter_class=argparse.RawDescriptionHelpFormatter
    )
    
    parser.add_argument("--type", choices=["client", "server", "pentesting", "other"],
                       help="Repository type")
    parser.add_argument("--host", help="Host name (flake output) to install")
    parser.add_argument("--disk", help="Target disk (e.g., /dev/nvme0n1)")
    parser.add_argument("--repo", help="Flake URL")
    parser.add_argument("--rev", help="Flake ref/rev (default: main)")
    parser.add_argument("--swap", help="Swap size (e.g., 16G) or 0 for none (default: 0)")
    parser.add_argument("--encrypt", action="store_true",
                       help="Use LUKS encryption for ZFS partition")
    parser.add_argument("--half-disk", action="store_true",
                       help="Use only half of the disk (50% for root partition)")
    parser.add_argument("--restore", help="Restore /persist from ZFS snapshot stream file")
    parser.add_argument("--age-key", help="Path to age key file to copy to installed system")
    parser.add_argument("--interactive", action="store_true",
                       help="Explicitly enable interactive mode")
    parser.add_argument("--yes", action="store_true",
                       help="Skip confirmation prompts")
    
    args = parser.parse_args()
    
    # Example usage
    if not args.type:
        repo_types = [
            ("client", "desktop/laptop with impermanence"),
            ("server", "standard ZFS, no impermanence"),
            ("pentesting", "with impermanence"),
            ("other", "other")
        ]
        choice = prompt_for_choice("Repository type", repo_types)
        args.type = repo_types[choice - 1][0]
        if args.type == "other":
            qnix_type = False
        print()

    if not args.repo:
        if args.type == "client":
            args.repo = prompt_for_value("Flake URL", "github:QF0xB/qnix-client")
        elif args.type == "server":
            args.repo = prompt_for_value("Flake URL", "github:QF0xB/qnix-server")
        elif args.type == "pentesting":
            args.repo = prompt_for_value("Flake URL", "github:QF0xB/qnix-pentesting")
        else:
            args.repo = prompt_for_value("Flake URL")
        print()

    if not args.rev:
        args.rev = prompt_for_value("Flake ref/rev", "main")
        print()
    
    # Convert flake URL to git URL and validate
    git_url = flake_to_git_url(args.repo)
    
    # Validate repository and branch exist
    if not validate_repo_and_branch(git_url, args.rev):
        return 1
        
    # Clone the repository
    cloned_dir = clone_repository(git_url, args.rev)
    if cloned_dir is None:
        print("Error: Failed to clone repository")
        return 1
    
    print(f"✓ Repository cloned successfully to {cloned_dir}")
    print()


    if qnix_type:
        print("QNix type detected, autodetecting host options...")
        host_options = autodetect_host_options(cloned_dir)
        if len(host_options) == 0:
            print("Error: No valid hosts found")
            return 1
        print()

        if len(host_options) == 1:
            args.host = host_options[0]
            print(f"✓ Selected only host: {args.host}")
            print()

        host_choice = prompt_for_choice("Host", [(host, "") for host in host_options])
        args.host = host_options[host_choice - 1]
        print()
    else: 
        args.host = prompt_for_value("Host")
        print()
    
    if args.interactive or args.restore is None:
        args.restore = prompt_for_value("Restore /persist from ZFS snapshot stream file (path or empty for none)", default=args.restore or "")
        if args.restore and not Path(args.restore).is_file():
            print(f"Error: Restore file '{args.restore}' not found.", file=sys.stderr)
            return 1
        print()
    
    # Prompt for age key file if not provided
    if not args.age_key:
        args.age_key = prompt_for_value("Age key file path (leave empty to skip)", default="")
        if args.age_key:
            print()
    
    # Find and parse disko.nix to get disk configuration
    disko_nix_path = cloned_dir / "hosts" / args.host / "disko.nix"
    if not disko_nix_path.exists():
        disko_nix_path = cloned_dir / "disko.nix"
    
    disko_config = {}
    if disko_nix_path.exists():
        disko_config = parse_disko_config(disko_nix_path)
    
    # Final confirmation
    if not args.yes:
        print("\nInstallation configuration:")
        print(f"  Type: {args.type}")
        print(f"  Host: {args.host}")
        print(f"  Repository: {args.repo}")
        print(f"  Revision: {args.rev}")
        
        # Display disk configuration from disko.nix
        if disko_config.get("disk"):
            print(f"  Disk: {disko_config['disk']}")
        if disko_config.get("swap_size"):
            swap_display = disko_config["swap_size"] if disko_config["swap_size"] != "unknown" else "enabled (size unknown)"
            print(f"  Swap: {swap_display}")
        elif disko_config.get("swap_size") is None:
            print(f"  Swap: none")
        print(f"  Encryption: {'yes' if disko_config.get('encrypt') else 'no'}")
        
        if args.restore:
            print(f"  Restore from: {args.restore}")
        
        disk_device = disko_config.get("disk") or "unknown"
        print(f"\nThis will irreversibly wipe the entire disk: {disk_device}")
        if not prompt_for_boolean("Proceed?", default=False):
            print("Installation cancelled.")
            return 1
        print()
    
    # Run disko configuration with progress tracking
    if not run_step("disko", run_disko_config, cloned_dir, args.host):
        return 1

    # Create blank snapshot (idempotent)
    def create_blank_snapshot() -> int:
        print("Creating ZFS blank snapshot...")
        result = subprocess.run(
            ["zfs", "snapshot", "zroot/root@blank"],
            capture_output=True,
            text=True,
        )
        if result.returncode != 0:
            print(f"Warning: Failed to create blank snapshot: {result.stderr}", file=sys.stderr)
        return 0

    if not run_step("blank-snapshot", create_blank_snapshot):
        return 1

    # Optional /persist restore
    def restore_persist() -> int:
        if not args.restore:
            print("Skipping /persist restore (no snapshot specified).")
            return 0
        print(f"Restoring zroot/persist from stream: {args.restore}")
        subprocess.run(["zfs", "umount", "-f", "zroot/persist"], check=False, capture_output=False)
        subprocess.run(["zfs", "destroy", "-r", "zroot/persist"], check=False, capture_output=False)
        with open(args.restore, "rb") as f:
            subprocess.run(
                ["zfs", "receive", "-o", "mountpoint=/persist", "zroot/persist"],
                stdin=f,
                check=True,
                capture_output=False,
            )
        return 0

    if not run_step("restore-persist", restore_persist):
        return 1
    
    # Determine user name (needed for both age key and repository copy)
    user = extract_user_from_qnix_config(cloned_dir, args.host)
    if not user:
        user = prompt_for_value("User name", default="")
        if not user:
            print("Error: User name is required", file=sys.stderr)
            return 1
    
    # Convert flake URL to SSH format for nixos-install
    def flake_to_install_url(url: str, rev: str) -> str:
        """Convert flake URL to git+ssh format for nixos-install."""
        if url.startswith("github:"):
            parts = url.split(":", 1)[1]
            return f"git+ssh://git@github.com/{parts}?ref={rev}"
        elif url.startswith("git+ssh://git@github.com/"):
            # Already in correct format, just add ref if needed
            if "?" in url:
                return f"{url}&ref={rev}"
            return f"{url}?ref={rev}"
        elif url.startswith("git@github.com:"):
            parts = url.replace("git@github.com:", "").replace(".git", "")
            return f"git+ssh://git@github.com/{parts}?ref={rev}"
        elif url.startswith("https://github.com/"):
            parts = url.replace("https://github.com/", "").split("/")
            return f"git+ssh://git@github.com/{parts[0]}/{parts[1]}?ref={rev}"
        else:
            return url
    
    install_url = flake_to_install_url(args.repo, args.rev)
    
    print(f"\nInstalling NixOS: {install_url}#{args.host}")

    def ensure_known_hosts() -> int:
        # Ensure github.com is in known_hosts to avoid interactive prompt
        ssh_dir = Path("/root/.ssh")
        ssh_dir.mkdir(parents=True, exist_ok=True)
        known_hosts_path = ssh_dir / "known_hosts"

        if not known_hosts_path.exists() or "github.com" not in known_hosts_path.read_text():
            print("Adding github.com to known_hosts...")
            with known_hosts_path.open("a") as f:
                subprocess.run(["ssh-keyscan", "-t", "ed25519", "github.com"], stdout=f, check=True)
            known_hosts_path.chmod(0o600)
        return 0

    if not run_step("known-hosts", ensure_known_hosts):
        return 1
    
    # Copy age key file to installed system if provided (after install to avoid overwrite)
    if args.age_key:
        age_key_path = Path(args.age_key)
        if not age_key_path.exists():
            print(f"Error: Age key file not found: {args.age_key}", file=sys.stderr)
            return 1
        
        # Age key should be at /mnt/persist/home/<user>/.config/age/keys.txt
        # (disko mounts to /mnt by default)
        target_age_dir_persist = Path(f"/mnt/persist/home/{user}/.config/sops/age")
        target_age_dir_persist.mkdir(parents=True, exist_ok=True)
        target_key_path_persist = target_age_dir_persist / "keys.txt"
        
        target_age_dir_home = Path(f"/mnt/home/{user}/.config/sops/age")
        target_age_dir_home.mkdir(parents=True, exist_ok=True)
        target_key_path_home = target_age_dir_home / "keys.txt"

        print(f"Copying age key file to installed system: {target_key_path_persist} and {target_key_path_home}...")
        shutil.copy2(age_key_path, target_key_path_persist)
        target_key_path_persist.chmod(0o600)  # Read/write for owner only
        shutil.copy2(age_key_path, target_key_path_home)
        target_key_path_home.chmod(0o600)  # Read/write for owner only
        
        # Change ownership to user (will be done after nixos-install)
        print(f"✓ Age key file copied to {target_key_path_persist} and {target_key_path_home}")
        print()
    
    # Copy qnix-client repository to installed system (after install to avoid overwrite)
    if args.type != "pentesting":
        target_repo_dir_persist = Path(f"/mnt/persist/home/{user}/projects/qnix")
        target_repo_dir_persist.mkdir(parents=True, exist_ok=True)
        target_repo_dir_home = Path(f"/mnt/home/{user}/projects/qnix")
        target_repo_dir_home.mkdir(parents=True, exist_ok=True)
        target_client_dir_persist = target_repo_dir_persist / "client"
        target_client_dir_home = target_repo_dir_home / "client"
        
        # Remove existing directory if it exists
        if target_client_dir_persist.exists() or target_client_dir_home.exists():
            print(f"Removing existing {target_client_dir_persist} and {target_client_dir_home}...")
            if target_client_dir_persist.exists():
                shutil.rmtree(target_client_dir_persist)
            if target_client_dir_home.exists():
                shutil.rmtree(target_client_dir_home)
            print(f"✓ Removed existing {target_client_dir_persist} and {target_client_dir_home}")
            print()
        
        print(f"Copying qnix-client repository to installed system: {target_client_dir_persist} and {target_client_dir_home}...")
        shutil.copytree(cloned_dir, target_client_dir_persist)
        target_client_dir_persist.chmod(0o755)  # drwxr-xr-x for directory
        shutil.copytree(cloned_dir, target_client_dir_home)
        target_client_dir_home.chmod(0o755)  # drwxr-xr-x for directory
        print(f"✓ Repository copied to {target_client_dir_persist} and {target_client_dir_home}")
        print()
    
    # Copy SSH keys from /root/.ssh to user's SSH folder
    root_ssh_dir = Path("/root/.ssh")
    if root_ssh_dir.exists():
        target_user_ssh_dir = Path(f"/mnt/persist/home/{user}/.ssh")
        target_user_ssh_dir.mkdir(parents=True, exist_ok=True)
        target_user_ssh_dir.chmod(0o700)  # drwx------ for .ssh directory
        
        copied_files = []
        # Copy all files from /root/.ssh
        for ssh_file in root_ssh_dir.iterdir():
            if ssh_file.is_file():
                target_file = target_user_ssh_dir / ssh_file.name
                shutil.copy2(ssh_file, target_file)
                
                # Set permissions: 0600 for private keys, 0644 for public keys and other files
                if ssh_file.name.endswith(".pub") or ssh_file.name in ["config", "authorized_keys", "known_hosts"]:
                    target_file.chmod(0o644)
                else:
                    target_file.chmod(0o600)
                
                copied_files.append(ssh_file.name)
        
        if copied_files:
            print(f"Copying SSH keys from /root/.ssh to {target_user_ssh_dir}...")
            print(f"✓ Copied SSH files: {', '.join(copied_files)}")
            print()

    # Run nixos-install
    def do_nixos_install() -> int:
        nixos_install_cmd = [
            "nixos-install",
            "--no-root-password",
            "--no-write-lock-file",
            "--flake",
            f"{install_url}#{args.host}",
            "--option",
            "tarball-ttl",
            "0",
        ]
        result = subprocess.run(nixos_install_cmd, check=False, capture_output=False)
        if result.returncode != 0:
            print(f"Error: nixos-install failed with exit code {result.returncode}", file=sys.stderr)
            return result.returncode
        return 0

    if not run_step("nixos-install", do_nixos_install):
        return 1
    
    # Ensure home directory structure exists and set ownership
    print("Setting up home directory structure and ownership...")
    
    # Create home directory structure in persist
    persist_home = Path(f"/mnt/persist/home/{user}")
    persist_home.mkdir(parents=True, exist_ok=True)
    
    # Create .config directory
    persist_config = persist_home / ".config"
    persist_config.mkdir(parents=True, exist_ok=True)
    persist_config.chmod(0o755)
    
    # Create home directory structure in /home (for non-persist systems)
    home_dir = Path(f"/mnt/home/{user}")
    if home_dir.exists() or args.type == "server":
        home_dir.mkdir(parents=True, exist_ok=True)
        home_config = home_dir / ".config"
        home_config.mkdir(parents=True, exist_ok=True)
        home_config.chmod(0o755)
    
    # Change ownership of entire home directory to the user
    if persist_home.exists():
        chown_recursive(persist_home, user)
    if home_dir.exists():
        chown_recursive(home_dir, user)
    
    # Change ownership of copied files to the user
    # Change ownership of age key files
    if args.age_key:
        target_age_dir_persist = Path(f"/mnt/persist/home/{user}/.config/sops/age")
        target_age_dir_home = Path(f"/mnt/home/{user}/.config/sops/age")
        if target_age_dir_persist.exists():
            chown_recursive(target_age_dir_persist, user)
        if target_age_dir_home.exists():
            chown_recursive(target_age_dir_home, user)
    
    # Change ownership of repository
    if args.type != "pentesting":
        target_client_dir_persist = Path(f"/mnt/persist/home/{user}/projects/qnix/client")
        target_client_dir_home = Path(f"/mnt/home/{user}/projects/qnix/client")
        if target_client_dir_persist.exists():
            chown_recursive(target_client_dir_persist, user)
        if target_client_dir_home.exists():
            chown_recursive(target_client_dir_home, user)
    
    # Change ownership of SSH directory
    target_user_ssh_dir = Path(f"/mnt/persist/home/{user}/.ssh")
    if target_user_ssh_dir.exists():
        chown_recursive(target_user_ssh_dir, user)
    
    print("✓ Home directory structure and ownership set")
    print()
    
    print("\nInstallation complete. It is now safe to reboot.")
    return 0


if __name__ == "__main__":
    sys.exit(main())