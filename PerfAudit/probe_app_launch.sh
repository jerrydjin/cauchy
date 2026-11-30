#!/bin/bash
# Cold launch of the real Cauchy.app on this runner.
# The app deploys to macOS 27. Run 46482157989 reported the runner OS as
# 27.0.1, so this build keeps the project deployment target and tries to
# open the app. First page drawn is not instrumented in the product, so
# this records process appearance and a few RSS/CPU samples only.
set -u
cd "$(dirname "$0")/.."
mkdir -p PerfAudit/out
log="PerfAudit/out/probe.log"
exec > >(tee "$log") 2>&1
echo "PROBE begin $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "PROBE os $(sw_vers -productVersion) $(uname -m)"

if [[ ! -f Packages/SwiftMath/Package.swift ]]; then
  echo "PROBE result swiftmath_missing"
  exit 0
fi

python3 scripts/generate_xcodeproj.py
set +e
xcodebuild build \
  -project Cauchy.xcodeproj \
  -scheme Cauchy \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath PerfAudit/out/DerivedData \
  CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO
build_rc=$?
set -e
echo "PROBE build_exit ${build_rc}"
if [[ "$build_rc" -ne 0 ]]; then
  echo "PROBE result build_failed"
  exit 0
fi

app="$(find PerfAudit/out/DerivedData -name 'Cauchy.app' -type d | head -n 1)"
if [[ -z "$app" ]]; then
  echo "PROBE result no_app"
  exit 0
fi
bin="$app/Contents/MacOS/Cauchy"
echo "PROBE app $app"
otool -l "$bin" | awk '/LC_BUILD_VERSION/{p=1} p && /minos|sdk|platform /{print}'
minos="$(otool -l "$bin" | awk '/minos /{print $2; exit}')"
echo "PROBE minos ${minos}"

pdf="$(ls -S PerfAudit/papers/*.pdf 2>/dev/null | head -n 1 || true)"
if [[ -z "$pdf" ]]; then
  echo "PROBE result no_pdf"
  exit 0
fi
echo "PROBE pdf $pdf"

pkill -x Cauchy >/dev/null 2>&1 || true
sleep 0.3
PROBE_APP="$app" PROBE_PDF="$pdf" python3 - <<'PY'
import os, subprocess, time
app = os.environ["PROBE_APP"]
pdf = os.environ["PROBE_PDF"]
start = time.perf_counter()
# A path in argv is ignored. open(app, pdf) delivers the file URL.
subprocess.run(["open", "-n", app, pdf], check=False)
seen = None
pid = ""
deadline = time.perf_counter() + 25
while time.perf_counter() < deadline:
    found = subprocess.run(["pgrep", "-x", "Cauchy"], capture_output=True, text=True)
    text = found.stdout.strip()
    if text:
        seen = time.perf_counter()
        pid = text.split()[0]
        break
    time.sleep(0.02)
if seen is None:
    print("PERF process_up_s none")
    print("PROBE result process_never_started")
else:
    print(f"PERF app_process_up_s {seen - start:.3f} s open -n until pgrep Cauchy. not first-page-drawn")
    print(f"PROBE pid {pid}")
    time.sleep(0.5)
    for i in range(20):
        ps = subprocess.run(["ps", "-o", "pcpu=,rss=", "-p", pid], capture_output=True, text=True)
        line = " ".join(ps.stdout.split())
        print(f"PROBE sample {i} t={time.perf_counter() - start:.3f} pcpu_rss {line}")
        time.sleep(1.0)
    subprocess.run(["pkill", "-x", "Cauchy"], check=False)
    print("PROBE result launch_attempted")
PY

echo "PROBE end"
