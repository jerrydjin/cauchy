#!/bin/bash
# Records why Cauchy.app cannot be launched on this runner.
# Run 46480258124 already built the app with MACOSX_DEPLOYMENT_TARGET=26.0
# and failed: FoundationModels types (LanguageModel, LanguageModelSession)
# are marked macOS 27 only, and the product sources do not guard them.
# A binary whose minimum OS stays 27 cannot be dyld-loaded here either.
# This step does not rebuild, and it does not invent a launch time.
set -u
cd "$(dirname "$0")/.."
mkdir -p PerfAudit/out
log="PerfAudit/out/probe.log"
exec > >(tee "$log") 2>&1
echo "PROBE begin $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "PROBE os $(sw_vers -productVersion) $(uname -m)"
echo "PROBE result not_launchable"
echo "PROBE reason deployment target 27. Lowering it to 26.0 failed in https://github.com/jerrydjin/cauchy/actions/runs/46480258124 because LanguageModel and LanguageModelSession are macOS 27 only."
echo "PERF_NOTE app_launch_to_first_page not measured. The real app cannot be built for this runner's OS, and a macOS 27 binary cannot be launched on it."
exit 0
