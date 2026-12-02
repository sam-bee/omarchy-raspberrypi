#!/bin/bash

set -euo pipefail

source "$(dirname "$0")/base-test.sh"

require_command python3

planner="$ROOT/install/arm64/plan.py"
wrapper="$ROOT/bin/omarchy-install-plan"
[[ -f $planner ]] || fail "ARM64 planner exists" "$planner"
[[ -x $wrapper ]] || fail "ARM64 plan wrapper is executable" "$wrapper"
[[ -f $ROOT/install/arm64/packages.tsv ]] || fail "ARM64 base policy exists"
[[ -f $ROOT/install/arm64/packages-extra.tsv ]] || fail "ARM64 extra policy exists"

test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' EXIT

stub_bin="$test_tmp/sentinel-bin"
sentinel_log="$test_tmp/sentinel.log"
mkdir -p "$stub_bin"

# A plan is a read-only local description. Put mutating or remote commands at
# the front of PATH so an accidental subprocess is visible and fails loudly.
for command in sudo pacman systemctl ssh; do
  printf '%s\n' '#!/bin/bash' \
    'printf "%s %s\n" "\${0##*/}" "$*" >>"$ARM64_PLAN_SENTINEL_LOG"' \
    'exit 97' >"$stub_bin/$command"
  chmod +x "$stub_bin/$command"
done

original_path="$PATH"
plan() {
  ARM64_PLAN_SENTINEL_LOG="$sentinel_log" \
  OMARCHY_PATH="$ROOT" \
  PATH="$stub_bin:$original_path" \
    "$wrapper" "$@"
}

expect_rejected() {
  local description="$1"
  shift
  local output

  if output=$(plan "$@" 2>&1); then
    fail "$description" "command unexpectedly succeeded: $*"
  fi
  [[ -n $output ]] || fail "$description reports an error"
  pass "$description"
}

json_contract() {
  local json_path="$1"
  local profile="$2"

  if ! python3 - "$json_path" "$profile" "$ROOT" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
profile = sys.argv[2]
root = Path(sys.argv[3])
data = json.loads(path.read_text())

def check(condition, message):
    if not condition:
        raise SystemExit(message)

check(data.get("schema_version") == 2, "schema_version is not 2")
check(data.get("mode") == "plan-only", "mode is not plan-only")
check(data.get("baseline") == "947e2fc002d6831c7888b29b5761d59d29e69727", "baseline is not pinned")
check(data.get("ready_to_apply") is False, "plan is marked ready to apply")
check(data.get("allowed_system_changes") == [], "allowed_system_changes is not empty")
check(data.get("target") == {"architecture": "aarch64", "profile": profile, "source": "explicit"}, "explicit target metadata is wrong")
boot_policy = data.get("boot_policy")
if profile == "rpi5":
    check(boot_policy["external_pcie_generation"] == 1, "Pi 5 default is not Gen1")
    check(boot_policy["selection"] == "default", "Pi 5 default selection is not labeled")
    check(boot_policy["supported_generations"] == [1, 2], "Pi 5 supported generations drifted")
    check(boot_policy["config_stanza"] == ["[pi5]", "dtparam=pciex1_gen=1", "[all]"], "Pi 5 Gen1 config stanza is wrong")
    check("Gen2 is an explicit opt-in" in boot_policy["gen2_opt_in_warning"], "Pi 5 Gen2 warning is missing")
else:
    check(boot_policy is None, "generic ARM plan has Pi-specific boot policy")
check(isinstance(data.get("preserve"), list) and data["preserve"], "preserve policy is empty")
check(isinstance(data.get("blockers"), list) and data["blockers"], "blockers are empty")

profiles = data.get("package_profiles")
check(isinstance(profiles, dict) and "still-image-desktop" in profiles, "still-image-desktop profile is missing")
everyday = profiles["everyday-desktop"]
check(set(everyday["roots"]) >= {"gtk3", "wl-clipboard", "wtype", "grim", "slurp", "libnotify", "jq", "python"}, "everyday desktop runtime roots are incomplete")
for source_path in everyday["integration"].values():
    check((root / source_path).is_file(), f"everyday integration source is missing: {source_path}")
image_profile = profiles["still-image-desktop"]
check(image_profile["roots"] == ["imv", "rav1e", "libvips", "qt6-imageformats", "nautilus", "python-gobject", "xdg-desktop-portal-gtk", "jq", "imagemagick", "pipewire-jack"], "still-image-desktop roots drifted")
check(image_profile["file_chooser_roots"] == ["python-gobject", "xdg-desktop-portal-gtk"], "file chooser roots drifted")
check(image_profile["not_required"] == ["ffmpegthumbnailer"], "still-image profile scope drifted")
check(image_profile["integration"]["viewer_desktop_entry"] == "applications/imv.desktop", "image viewer desktop entry path drifted")
check(image_profile["integration"]["mime_defaults"] == "default/applications/mimeapps.list", "image MIME defaults path drifted")
check(image_profile["integration"]["thumbnail_command"] == "vipsthumbnail", "still thumbnail command drifted")
for source_path in (image_profile["integration"]["viewer_desktop_entry"], image_profile["integration"]["mime_defaults"], image_profile["integration"]["session_bindings"], image_profile["integration"]["background_plugin"]):
    check((root / source_path).is_file(), f"image integration source is missing: {source_path}")
desktop_entry = (root / image_profile["integration"]["viewer_desktop_entry"]).read_text()
mime_defaults = (root / image_profile["integration"]["mime_defaults"]).read_text()
check("Exec=imv %F" in desktop_entry, "imv desktop entry does not accept files")
for mime in ("image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp", "image/tiff"):
    check(f"{mime}=imv.desktop" in mime_defaults, f"image MIME default is missing: {mime}")

packages = data.get("packages")
check(isinstance(packages, list) and packages, "package policy is empty")
actions = {"candidate", "replace", "defer", "exclude"}
names = []
for row in packages:
    check(set(("package", "action", "replacement", "reason")) <= set(row), "package row is missing a required field")
    check(isinstance(row["package"], str) and row["package"], "package row has no package name")
    check(row["action"] in actions, f"invalid package action: {row['action']!r}")
    check(isinstance(row["reason"], str) and row["reason"].strip(), f"missing reason for {row['package']}")
    if row["action"] == "replace":
        check(isinstance(row["replacement"], str) and row["replacement"] and row["replacement"] != row["package"], f"replacement missing for {row['package']}")
    else:
        check(row["replacement"] == "-", f"non-replacement row has a replacement: {row['package']}")
    names.append(row["package"])
check(len(names) == len(set(names)), "package policy output contains duplicate rows")

base = []
for line in (root / "install/omarchy-base.packages").read_text().splitlines():
    name = line.split("#", 1)[0].strip()
    if name:
        base.append(name)
check(set(base) <= set(names), "a base package is missing from the plan")
for root in image_profile["roots"] + image_profile["file_chooser_roots"]:
    row = next(row for row in packages if row["package"] == root)
    check(row["action"] in {"candidate", "replace"}, f"still-image profile root is not installable: {root}")
PY
  then
    fail "$profile JSON plan contract" "$(python3 -m json.tool "$json_path" 2>&1 || cat "$json_path")"
  fi
  pass "$profile JSON plan contract"
}

rpi_json="$test_tmp/rpi5.json"
if ! (cd /tmp && plan --target rpi5 --format json >"$rpi_json"); then
  fail "rpi5 JSON plan succeeds from /tmp"
fi
json_contract "$rpi_json" rpi5

if ! python3 - "$rpi_json" <<'PY'
import json
import sys

rows = {row["package"]: row for row in json.load(open(sys.argv[1]))["packages"]}
assert rows["chromium"]["action"] == "candidate"
assert rows["fakeroot"]["action"] == "candidate"
assert rows["xdg-desktop-portal-gtk"]["action"] == "candidate"
assert rows["ttf-liberation"]["action"] == "candidate"
PY
then
  fail "browser, update checker, GTK portal, and fallback-font packages are selected in the Pi plan"
fi
pass "browser, update checker, GTK portal, and fallback-font packages are selected in the Pi plan"

gen1_json="$test_tmp/rpi5-gen1.json"
if ! plan --target rpi5 --pcie-gen 1 --format json >"$gen1_json"; then
  fail "explicit Gen1 plan succeeds"
fi
if ! python3 - "$gen1_json" <<'PY'
import json
import sys
policy = json.load(open(sys.argv[1]))["boot_policy"]
assert policy["external_pcie_generation"] == 1
assert policy["selection"] == "explicit"
PY
then
  fail "explicit Gen1 is represented as an operator selection"
fi
pass "explicit Gen1 plan is accepted and marked"

gen2_json="$test_tmp/rpi5-gen2.json"
if ! plan --target rpi5 --pcie-gen 2 --format json >"$gen2_json"; then
  fail "explicit Gen2 plan succeeds"
fi
if ! python3 - "$gen2_json" <<'PY'
import json
import sys
policy = json.load(open(sys.argv[1]))["boot_policy"]
assert policy["external_pcie_generation"] == 2
assert policy["selection"] == "explicit"
assert policy["config_stanza"] == ["[pi5]", "dtparam=pciex1_gen=2", "[all]"]
warning = policy["gen2_opt_in_warning"]
for phrase in ("read corruption", "NVMe I/O stalls", "boot/desktop failures", "does not establish a universal Pi 5 hardware defect", "recovery route"):
    assert phrase in warning, phrase
PY
then
  fail "explicit Gen2 plan carries system-specific warning, recovery, and rollback context"
fi
pass "explicit Gen2 plan carries a scoped risk warning"

gen2_text="$test_tmp/rpi5-gen2.txt"
if ! plan --target rpi5 --pcie-gen 2 >"$gen2_text"; then
  fail "explicit Gen2 text plan succeeds"
fi
grep -Fq "External PCIe: Gen2 (explicit; default Gen1)" "$gen2_text" || fail "text plan identifies explicit Gen2 selection"
grep -Fq "Gen2 is an explicit opt-in" "$gen2_text" || fail "text plan prints the Gen2 warning"
pass "explicit Gen2 text plan prints selection and warning"

# Re-running from a different cwd must not change a plan whose source is the
# pinned checkout. This catches accidental relative-path reads in the wrapper
# or planner.
rpi_json_again="$test_tmp/rpi5-again.json"
if ! (cd "$ROOT" && plan --target rpi5 --format json >"$rpi_json_again"); then
  fail "rpi5 JSON plan succeeds from the checkout"
fi
cmp -s "$rpi_json" "$rpi_json_again" || fail "JSON output is deterministic independent of cwd"
pass "JSON output is deterministic independent of cwd"

arm_json="$test_tmp/arm64.json"
if ! plan --target arm64 --format json >"$arm_json"; then
  fail "generic arm64 JSON plan succeeds"
fi
json_contract "$arm_json" arm64
if ! python3 - "$arm_json" <<'PY'
import json
import sys
assert all(row["package"] != "vulkan-broadcom" for row in json.load(open(sys.argv[1]))["packages"])
PY
then
  fail "generic arm64 plan omits Pi-only Vulkan candidate"
fi
pass "generic arm64 plan omits Pi-only Vulkan candidate"

text_output="$test_tmp/plan.txt"
if ! plan --target rpi5 --format text >"$text_output"; then
  fail "text plan succeeds"
fi
grep -Fq "Omarchy ARM64 compatibility plan — PLAN ONLY" "$text_output" || fail "text plan identifies plan-only mode"
grep -Fq "Official baseline: 947e2fc002d6831c7888b29b5761d59d29e69727" "$text_output" || fail "text plan names the pinned baseline"
grep -Fq "Allowed system changes: none. Ready to apply: no." "$text_output" || fail "text plan reports no allowed system changes"
grep -Fq "External PCIe: Gen1 (default)" "$text_output" || fail "text plan reports Gen1 as the Pi 5 default"
grep -Fq "dtparam=pciex1_gen=1" "$text_output" || fail "text plan shows the new-base Gen1 stanza"
pass "text plan renders the read-only policy"

expect_rejected "invalid target is rejected" --target nope
expect_rejected "invalid format is rejected" --target rpi5 --format yaml
expect_rejected "--apply is rejected" --target rpi5 --apply
expect_rejected "unknown option is rejected" --target rpi5 --unknown
expect_rejected "Gen3 is rejected" --target rpi5 --pcie-gen 3
expect_rejected "invalid PCIe generation is rejected" --target rpi5 --pcie-gen fast
expect_rejected "explicit Pi PCIe policy is rejected for generic ARM Gen1" --target arm64 --pcie-gen 1
expect_rejected "explicit Pi PCIe policy is rejected for generic ARM Gen2" --target arm64 --pcie-gen 2

if [[ -s $sentinel_log ]]; then
  fail "planning invokes no sudo, pacman, systemctl, or ssh" "$(cat "$sentinel_log")"
fi
pass "planning invokes no sudo, pacman, systemctl, or ssh"

# Import the planner directly for deterministic host/model detection checks.
# The fake device-tree path returns a NUL-terminated model exactly as Linux
# exposes it; the Pi 5 match must stop at a model boundary.
if ! PYTHONDONTWRITEBYTECODE=1 python3 - "$planner" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("omarchy_arm64_plan", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

assert module.detect_target("auto", machine="arm64", model="generic board") == {
    "architecture": "aarch64", "profile": "arm64", "source": "host", "model": "generic board"
}
assert module.detect_target("auto", machine="aarch64", model="Raspberry Pi 5 Model B")["profile"] == "rpi5"
assert module.detect_target("auto", machine="aarch64", model="Raspberry Pi Compute Module 5")["profile"] == "rpi5"
assert module.detect_target("auto", machine="aarch64", model="Raspberry Pi Compute Module 5 Lite")["profile"] == "rpi5"
assert module.detect_target("auto", machine="aarch64", model="Raspberry Pi CM5")["profile"] == "rpi5"
assert module.detect_target("auto", machine="aarch64", model="Raspberry Pi 50")["profile"] == "arm64"
assert module.detect_target("auto", machine="aarch64", model="Raspberry Pi Compute Module 50")["profile"] == "arm64"
try:
    module.detect_target("auto", machine="x86_64", model="Raspberry Pi 5 Model B")
except ValueError:
    pass
else:
    raise AssertionError("x86_64 auto detection was accepted")

class FakePath:
    def __init__(self, filename):
        self.filename = filename

    def read_bytes(self):
        if self.filename == "/sys/firmware/devicetree/base/model":
            return b"Raspberry Pi 5 Model B\0"
        raise FileNotFoundError(self.filename)

module.Path = FakePath
assert module.detect_target("auto", machine="aarch64")["profile"] == "rpi5"
PY
then
  fail "ARM64 host and Raspberry Pi target detection"
fi
pass "ARM64 host and Raspberry Pi target detection"

copy_fixture() {
  local fixture="$1"
  mkdir -p "$fixture/install" "$fixture/bin"
  cp -a "$ROOT/install/arm64" "$fixture/install/"
  cp "$ROOT/install/omarchy-base.packages" "$fixture/install/"
  cp "$wrapper" "$fixture/bin/"
}

fixture_fails() {
  local description="$1"
  local fixture="$2"
  local output="$test_tmp/fixture-output"

  if (cd /tmp && ARM64_PLAN_SENTINEL_LOG="$sentinel_log" OMARCHY_PATH="$fixture" \
      PATH="$stub_bin:$original_path" "$fixture/bin/omarchy-install-plan" \
      --target rpi5 --format json >"$output" 2>&1); then
    fail "$description" "fixture unexpectedly produced a plan"
  fi
  pass "$description"
}

# Adding an official base package without a policy row must stop planning.
drift_fixture="$test_tmp/fixture-drift"
copy_fixture "$drift_fixture"
printf '%s\n' 'arm64-plan-unclassified' >>"$drift_fixture/install/omarchy-base.packages"
fixture_fails "base manifest drift is rejected" "$drift_fixture"

# A duplicate policy row is ambiguous even when its package is classified.
duplicate_fixture="$test_tmp/fixture-duplicate"
copy_fixture "$duplicate_fixture"
first_row=$(awk 'NF && $1 !~ /^#/ { print; exit }' "$duplicate_fixture/install/arm64/packages.tsv")
printf '%s\n' "$first_row" >>"$duplicate_fixture/install/arm64/packages.tsv"
fixture_fails "duplicate policy rows are rejected" "$duplicate_fixture"

# A malformed row must never be silently treated as a package candidate.
malformed_fixture="$test_tmp/fixture-malformed"
copy_fixture "$malformed_fixture"
printf '%s\n' $'arm64-plan-malformed\tcandidate\t-' >>"$malformed_fixture/install/arm64/packages.tsv"
fixture_fails "malformed policy rows are rejected" "$malformed_fixture"

pass "ARM64 plan tests complete"
