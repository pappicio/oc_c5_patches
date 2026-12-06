#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../common.sh"

[ "$EUID" -eq 0 ] || {
    echo "ERROR: Run this installer through sudo."
    exit 1
}

PATCH_DIR="$BASE/patches"
DROPIN_DIR="/etc/systemd/system/klipper.service.d"
DROPIN="$DROPIN_DIR/c5-patches.conf"
UNIT="oc-c5-patch-links.service"

for f in oc_c5_pickup_patch.py oc_afc_restore_patch.py oc_kalico_runtime_patch.py; do
    [ -f "$PATCH_DIR/$f" ] || {
        echo "ERROR: Missing patch file: $PATCH_DIR/$f"
        exit 1
    }
done

[ -d "$KLIPPER_DIR/.git" ] || {
    echo "ERROR: Klipper repository not found: $KLIPPER_DIR"
    exit 1
}
[ -d "$MOONRAKER_DIR/.git" ] || {
    echo "ERROR: Moonraker repository not found: $MOONRAKER_DIR"
    exit 1
}

for f in "$CONFIG_DIR/printer.cfg" "$CONFIG_DIR/moonraker.conf"; do
    [ -f "$f" ] || {
        echo "ERROR: Required configuration file not found: $f"
        exit 1
    }
done

# Migrate only this plugin's Klipper sections to my-printer.cfg.
CONFIG_DIR="$CONFIG_DIR" python3 - <<'PYCONFIG'
import os
import re
import shutil
import time
from pathlib import Path

config = Path(os.environ["CONFIG_DIR"])
base = config / "printer.base.cfg"
my_cfg = config / "my-printer.cfg"
printer_cfg = config / "printer.cfg"
moonraker = config / "moonraker.conf"

mapping = {
    "c5_pickup_patch": "oc_c5_pickup_patch",
    "afc_restore_patch": "oc_afc_restore_patch",
}
moon_mapping = {"kalico_runtime_patch": "oc_kalico_runtime_patch"}

def read(path):
    return path.read_text(encoding="utf-8").splitlines(keepends=True) if path.exists() else []

def split_sections(lines):
    starts = [
        i for i, line in enumerate(lines)
        if re.match(r"^\s*\[[^\]]+\]\s*(?:[#;].*)?$", line)
    ]
    blocks = {}
    for n, start in enumerate(starts):
        end = starts[n + 1] if n + 1 < len(starts) else len(lines)
        name = re.match(r"^\s*\[([^\]]+)\]", lines[start]).group(1).strip()
        blocks.setdefault(name, []).append((start, end, lines[start:end]))
    return starts, blocks

def is_empty_block(block):
    return all(
        not line.strip() or line.lstrip().startswith(("#", ";"))
        for line in block[1:]
    )

def backup(path):
    stamp = time.strftime("%Y%m%d-%H%M%S")
    candidate = Path(str(path) + ".before-oc-c5-patches-" + stamp)
    index = 1
    while candidate.exists():
        candidate = Path(str(path) + ".before-oc-c5-patches-" + stamp + f"-{index}")
        index += 1
    shutil.copy2(path, candidate)
    print(f"Backup: {candidate}")

def write_if_changed(path, old_lines, new_lines):
    if old_lines == new_lines:
        return
    if path.exists():
        backup(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(new_lines), encoding="utf-8")
    print(f"Updated: {path}")

# Read and validate all files before writing anything.
base_lines = read(base)
my_lines = read(my_cfg)
printer_lines = read(printer_cfg)
moon_lines = read(moonraker)

base_starts, base_blocks = split_sections(base_lines)
my_starts, my_blocks = split_sections(my_lines)
moon_starts, moon_blocks = split_sections(moon_lines)

for old, new in mapping.items():
    if len(base_blocks.get(old, [])) > 1 or len(my_blocks.get(new, [])) > 1:
        raise SystemExit(f"ERROR: Duplicate [{old}] or [{new}] section found.")
    if len(my_blocks.get(old, [])) > 1:
        raise SystemExit(f"ERROR: Duplicate legacy [{old}] sections in {my_cfg}.")

# Move legacy sections from printer.base.cfg, without touching unrelated sections.
base_remove = set()
my_replacements = {}

for old, new in mapping.items():
    legacy = base_blocks.get(old, [])
    current = my_blocks.get(new, [])

    if legacy and current:
        if not is_empty_block(current[0][2]):
            raise SystemExit(
                f"ERROR: Both legacy [{old}] in {base} and configured "
                f"[{new}] in {my_cfg} exist. Resolve the conflict manually."
            )
        block = legacy[0][2].copy()
        block[0] = re.sub(
            rf"^\\s*\\[{re.escape(old)}\\]",
            f"[{new}]",
            block[0],
            count=1,
        )
        my_replacements[new] = block
        base_remove.update(range(legacy[0][0], legacy[0][1]))
        print(f"Migrating [{old}] to [{new}]")
    elif legacy:
        block = legacy[0][2].copy()
        block[0] = re.sub(
            rf"^\s*\[{re.escape(old)}\]",
            f"[{new}]",
            block[0],
            count=1,
        )
        my_replacements[new] = block
        base_remove.update(range(legacy[0][0], legacy[0][1]))
        print(f"Migrating [{old}] to [{new}]")
    elif not current:
        my_replacements[new] = [f"[{new}]\n", "\n"]
        print(f"Creating [{new}]")

# Build my-printer.cfg, replacing only the plugin's own section blocks.
result_my = []
i = 0
while i < len(my_lines):
    match = re.match(r"^\s*\[([^\]]+)\]", my_lines[i])
    if match and match.group(1).strip() in my_replacements:
        name = match.group(1).strip()
        _, end, _ = next(
            item for item in my_blocks[name] if item[0] == i
        )
        result_my.extend(my_replacements.pop(name))
        i = end
    else:
        result_my.append(my_lines[i])
        i += 1

for block in my_replacements.values():
    if result_my and result_my[-1].strip():
        result_my.append("\n")
    result_my.extend(block)

result_base = [line for i, line in enumerate(base_lines) if i not in base_remove]

# Ensure the shared include appears exactly once, immediately before SAVE_CONFIG.
include = "[include my-printer.cfg]"
result_printer = [
    line for line in printer_lines
    if line.strip() != include
]
save_index = next(
    (i for i, line in enumerate(result_printer) if "SAVE_CONFIG" in line),
    None,
)
if save_index is None:
    if result_printer and result_printer[-1].strip():
        result_printer.append("\n")
    result_printer.append(include + "\n")
else:
    result_printer.insert(save_index, include + "\n")

# Preserve the existing Moonraker section migration behavior.
result_moon = moon_lines[:]
_, current_moon_blocks = split_sections(result_moon)

for old, new in moon_mapping.items():
    old_blocks = current_moon_blocks.get(old, [])
    new_blocks = current_moon_blocks.get(new, [])

    if len(old_blocks) > 1 or len(new_blocks) > 1:
        raise SystemExit(f"ERROR: Duplicate [{old}] or [{new}] in {moonraker}.")
    if old_blocks and new_blocks:
        raise SystemExit(
            f"ERROR: Both [{old}] and [{new}] exist in {moonraker}."
        )
    if old_blocks:
        start, end, _ = old_blocks[0]
        result_moon[start] = re.sub(
            rf"^\s*\[{re.escape(old)}\]",
            f"[{new}]",
            result_moon[start],
            count=1,
        )
        print(f"Renamed [{old}] to [{new}] in {moonr}")
    elif not new_blocks:
        if result_moon and result_moon[-1].strip():
            result_moon.append("\n")
        result_moon.extend([f"[{new}]\n", "\n"])
        print(f"Creating [{new}] in {moonr}")

# Write destinations first; remove migrated legacy sections only afterwards.
write_if_changed(my_cfg, my_lines, result_my)
write_if_changed(printer_cfg, printer_lines, result_printer)
write_if_changed(moonraker, moon_lines, result_moon)
if base.exists():
    write_if_changed(base, base_lines, result_base)

print("Plugin configuration migration completed.")
PYCONFIG

# Install a dedicated service without modifying the legacy service.
cat > "/etc/systemd/system/$UNIT" <<SERVICE
[Unit]
Description=Restore OpenCreator Creator 5 custom patch links
After=local-fs.target
Before=klipper.service moonraker.service

[Service]
Type=oneshot
User=$OWNER
ExecStart=/bin/bash $PATCH_DIR/oc_c5_patches.restore_links.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SERVICE

# Update only the managed ExecStartPre entry.
mkdir -p "$DROPIN_DIR"
DROPIN="$DROPIN" BASE="$BASE" python3 - <<'PY'
import os
import shutil
import time

path = os.environ["DROPIN"]
base = os.environ["BASE"]
new_line = f'/bin/bash "{base}/patches/oc_c5_patches.restore_links.sh"'

def backup_name(path, label):
    candidate = path + label + time.strftime("%Y%m%d-%H%M%S")
    index = 1
    while os.path.lexists(candidate):
        candidate = path + label + time.strftime("%Y%m%d-%H%M%S") + f"-{index}"
        index += 1
    return candidate

os.makedirs(os.path.dirname(path), exist_ok=True)

# Preserve a dangling symlink instead of following it during file creation.
if os.path.islink(path) and not os.path.exists(path):
    backup = backup_name(path, ".broken-symlink.before-oc-c5-patches-")
    os.replace(path, backup)
    print(f"Preserved broken drop-in symlink: {backup}")

if os.path.lexists(path) and not os.path.isfile(path):
    raise SystemExit(f"ERROR: Drop-in path is not a regular file: {path}")

lines = []
if os.path.isfile(path):
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()

updated = False
result = []

for line in lines:
    if line.lstrip().startswith("ExecStartPre=") and (
        "c5_patches/restore_patch_links.sh" in line
        or "oc_c5_patches/patches/oc_c5_patches.restore_links.sh" in line
    ):
        result.append("ExecStartPre=" + new_line + "\n")
        updated = True
    else:
        result.append(line)

if not updated:
    if not any(line.strip() == "[Service]" for line in result):
        result.extend(["\n", "[Service]\n"])
    result.append("ExecStartPre=" + new_line + "\n")

if os.path.isfile(path):
    backup = backup_name(path, ".before-oc-c5-patches-")
    shutil.copy2(path, backup)
    print(f"Drop-in backup: {backup}")

with open(path, "w", encoding="utf-8") as f:
    f.writelines(result)

print(f"Updated Klipper drop-in: {path}")

PY

chmod 755 "$PATCH_DIR/oc_c5_patches.restore_links.sh"

runuser -u "$OWNER" -- /bin/bash "$PATCH_DIR/oc_c5_patches.restore_links.sh"

systemctl daemon-reload
systemctl enable --now "$UNIT"

# Retire the legacy patch-link service only after the replacement is active.
if ! systemctl is-active --quiet "$UNIT"; then
    echo "ERROR: Replacement patch-link service is not active. Legacy setup was left untouched."
    exit 1
fi

LEGACY_UNIT="c5-patch-links-clean.service"
LEGACY_FILE="/etc/systemd/system/$LEGACY_UNIT"

if [ -f "$LEGACY_FILE" ]; then
    if ! grep -Fq 'c5_patches/groups/patches/restore_links.sh' "$LEGACY_FILE"; then
        echo "ERROR: Unexpected legacy service definition: $LEGACY_FILE"
        echo "The legacy service was not removed."
        exit 1
    fi
    cp -a "$LEGACY_FILE" "$LEGACY_FILE.before-oc-c5-patches-$(date +%Y%m%d-%H%M%S)"
fi

systemctl disable --now "$LEGACY_UNIT" 2>/dev/null || true

if [ -f "$LEGACY_FILE" ]; then
    rm -f "$LEGACY_FILE"
    echo "Removed legacy service unit: $LEGACY_UNIT"
fi

remove_legacy_link() {
    local link="$1" expected_target="$2" current
    if [ -L "$link" ]; then
        current="$(readlink "$link")"
        if [ "$current" = "$expected_target" ]; then
            rm -f "$link"
            echo "Removed legacy patch link: $link"
        else
            echo "WARNING: Preserving unexpected symlink: $link -> $current"
        fi
    elif [ -e "$link" ]; then
        echo "WARNING: Preserving non-symlink path: $link"
    fi
}

remove_legacy_link "$KLIPPER_DIR/klippy/extras/c5_pickup_patch.py" \
    "$OWNER_HOME/printer_data/config/c5_patches/c5_pickup_patch.py"
remove_legacy_link "$KLIPPER_DIR/klippy/extras/afc_restore_patch.py" \
    "$OWNER_HOME/printer_data/config/c5_patches/afc_restore_patch.py"
remove_legacy_link "$MOONRAKER_DIR/moonraker/components/kalico_runtime_patch.py" \
    "$OWNER_HOME/printer_data/config/c5_patches/kalico_runtime_patch.py"

remove_legacy_exclude() {
    local file="$1" entry="$2" backup
    [ -f "$file" ] || return 0
    if grep -qxF "$entry" "$file"; then
        backup="$file.before-oc-c5-patches-$(date +%Y%m%d-%H%M%S)"
        cp -a "$file" "$backup"
        grep -vxF "$entry" "$file" > "$file.tmp"
        cat "$file.tmp" > "$file"
        rm -f "$file.tmp"
        echo "Removed legacy Git exclude: $entry"
    fi
}

remove_legacy_exclude "$KLIPPER_DIR/.git/info/exclude" \
    "klippy/extras/c5_pickup_patch.py"
remove_legacy_exclude "$KLIPPER_DIR/.git/info/exclude" \
    "klippy/extras/afc_restore_patch.py"
remove_legacy_exclude "$MOONRAKER_DIR/.git/info/exclude" \
    "moonraker/components/kalico_runtime_patch.py"

# Keep the separately installed OpenCreator Notifier module out of Klipper Git status.
NOTIFIER_MODULE="$KLIPPER_DIR/klippy/extras/oc_notifier.py"
KLIPPER_EXCLUDE="$KLIPPER_DIR/.git/info/exclude"
if [ -f "$NOTIFIER_MODULE" ]; then
    if ! grep -qxF 'klippy/extras/oc_notifier.py' "$KLIPPER_EXCLUDE" 2>/dev/null; then
        [ ! -f "$KLIPPER_EXCLUDE" ] || cp -a "$KLIPPER_EXCLUDE" "$KLIPPER_EXCLUDE.before-oc-notifier-$(date +%Y%m%d-%H%M%S)"
        printf '%s\n' 'klippy/extras/oc_notifier.py' >> "$KLIPPER_EXCLUDE"
        echo "Added local Klipper Git exclusion for oc_notifier.py"
    fi
else
    echo "Notifier module not present; no Git exclusion added."
fi

systemctl daemon-reload

echo "OpenCreator custom patches installed."
echo "Restarting Klipper and Moonraker..."

for service in klipper.service moonraker.service; do
    if systemctl restart "$service" && systemctl is-active --quiet "$service"; then
        echo "OK: $service is active."
    else
        echo "ERROR: $service failed to restart."
        systemctl --no-pager --full status "$service" || true
        exit 1
    fi
done

echo "PATCH installation completed successfully."
