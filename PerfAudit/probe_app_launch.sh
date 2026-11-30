#!/bin/bash
# Best-effort cold launch of the real Cauchy.app. The committed app target
# requires macOS 27, which this runner cannot execute. The build overrides
# the deployment target to 26. If that override does not stick, or the
# compile fails, this script records that and exits without inventing a time.
set -u
cd "$(dirname "$0")/.."
mkdir -p PerfAudit/out
log="PerfAudit/out/probe.log"
exec > >(tee "$log") 2>&1
echo "PROBE begin $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "PROBE os $(sw_vers -productVersion) $(uname -m)"

if [[ ! -f Packages/SwiftMath/Package.swift ]]; then
  mkdir -p Packages
  rm -rf Packages/SwiftMath
  git clone --depth 1 --branch 1.7.3 https://github.com/mgriebling/SwiftMath.git Packages/SwiftMath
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
  CODE_SIGNING_ALLOWED=NO \
  MACOSX_DEPLOYMENT_TARGET=26.0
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
otool -l "$bin" | awk '/LC_BUILD_VERSION/{p=1} p{print} /minos /{if(p){exit}}'
minos="$(otool -l "$bin" | awk '/minos /{print $2; exit}')"
echo "PROBE minos ${minos}"
major="${minos%%.*}"
if [[ -n "$major" && "$major" -ge 27 ]]; then
  echo "PROBE result binary_still_requires_macos_${major}_not_launched"
  exit 0
fi

pdf="$(ls PerfAudit/papers/*.pdf 2>/dev/null | head -n 1 || true)"
if [[ -z "$pdf" && -f PerfAudit/out/synthetic-dense.pdf ]]; then
  pdf="PerfAudit/out/synthetic-dense.pdf"
fi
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
start = time.time()
subprocess.run(["open", "-n", app, pdf], check=False)
seen = None
pid = ""
deadline = time.time() + 20
while time.time() < deadline:
    found = subprocess.run(["pgrep", "-x", "Cauchy"], capture_output=True, text=True)
    if found.stdout.strip():
        seen = time.time()
        pid = found.stdout.strip().split()[0]
        break
    time.sleep(0.05)
if seen is None:
    print("PROBE process_up_s none")
    print("PROBE result process_never_started")
else:
    print(f"PROBE process_up_s {seen - start:.3f}")
    time.sleep(1.0)
    alive = 0
    for i in range(8):
        ps = subprocess.run(["ps", "-o", "pcpu=,rss=", "-p", pid], capture_output=True, text=True)
        line = ps.stdout.strip()
        print(f"PROBE idle_sample {i} t={time.time() - start:.3f} {line}")
        if line:
            alive += 1
        time.sleep(0.5)
    print(f"PROBE idle_samples_alive {alive}")
    subprocess.run(["pkill", "-x", "Cauchy"], check=False)
print("PROBE result launch_attempted")
PY

echo "PROBE crash_reports"
ls -1 "$HOME/Library/Logs/DiagnosticReports" 2>/dev/null | grep -i Cauchy || echo "PROBE no_crash_reports"
echo "PROBE end"
