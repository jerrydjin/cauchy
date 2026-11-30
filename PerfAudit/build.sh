#!/bin/bash
# Builds the perf-audit executable from the current production sources.
# The app target requires macOS 27 and cannot be launched on the GitHub
# macOS 26 runner. This tool is compiled for macOS 26 so the same runner
# can execute it. It does not replace or modify the app target.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
stage="$root/PerfAudit/.build-stage"
out="$root/PerfAudit/out"
mkdir -p "$out"

# A second build on the same runner reuses the SwiftPM stage. The production
# sources are symlinks, so swapping one file and rebuilding compiles that file
# instead of SwiftMath again. The first build still starts clean.
if [[ "${PERF_AUDIT_KEEP_STAGE:-}" == "1" && -f "$stage/Package.swift" ]]; then
  cp "$root/PerfAudit/PerfAuditMain.swift" "$stage/Sources/CauchyPerfAudit/PerfAuditMain.swift"
else
rm -rf "$stage"
mkdir -p "$stage/Sources/CauchyPerfAudit"

link() {
  local src="$1"
  local name
  name="$(printf '%s' "${src#"$root/"}" | tr '/' '_')"
  ln -s "$src" "$stage/Sources/CauchyPerfAudit/$name"
}

while IFS= read -r -d '' f; do
  link "$f"
done < <(find "$root/Cauchy/Services" "$root/Cauchy/Models" "$root/Cauchy/Utilities" \
  -name '*.swift' ! -name 'ReferenceIndexBenchmark.swift' -print0)

link "$root/Cauchy/Views/RichText/MathSegmentView.swift"
link "$root/Cauchy/Views/Conversation/ConversationChrome.swift"
cp "$root/PerfAudit/SnapshotEnvironment.swift" "$stage/Sources/CauchyPerfAudit/SnapshotEnvironment.swift"
cp "$root/PerfAudit/PerfAuditMain.swift" "$stage/Sources/CauchyPerfAudit/PerfAuditMain.swift"

swiftmath="$root/Packages/SwiftMath"
if [[ ! -f "$swiftmath/Package.swift" ]]; then
  mkdir -p "$root/Packages"
  rm -rf "$swiftmath"
  git clone --depth 1 --branch 1.7.3 https://github.com/mgriebling/SwiftMath.git "$swiftmath"
fi

cat > "$stage/Package.swift" <<EOF
// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "CauchyPerfAudit",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "${swiftmath}")
    ],
    targets: [
        .executableTarget(
            name: "CauchyPerfAudit",
            dependencies: [
                .product(name: "SwiftMath", package: "SwiftMath")
            ],
            path: "Sources/CauchyPerfAudit",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("PDFKit"),
                .linkedFramework("Vision"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("FoundationModels"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        )
    ]
)
EOF
fi

echo "swift: $(xcrun --sdk macosx swift --version | head -n 2)"
export MACOSX_DEPLOYMENT_TARGET=26.0
# Product sources call macOS 27 FoundationModels APIs with no availability
# checks, because the app target deploys to 27. The runner is macOS 26, so
# the binary must keep a 26 minimum OS. Availability checking is disabled
# only for this audit tool. Paths that call those 27 APIs are not on the
# measured suite; the on-device step is a separate process.
flags=(-Xswiftc -Xfrontend -Xswiftc -disable-availability-checking)
xcrun --sdk macosx swift build -c release --package-path "$stage" "${flags[@]}"
bin="$(xcrun --sdk macosx swift build -c release --package-path "$stage" "${flags[@]}" --show-bin-path)/CauchyPerfAudit"
echo "$bin" | tee "$out/binary-path.txt"
echo "BINARY $bin"
