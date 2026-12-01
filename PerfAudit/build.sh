#!/bin/bash
# Release binaries for the embedding profile. The app target is not modified
# and is not built. EMBED_PROFILE compiles the bucketed clock into a second
# binary; the stock binary is the production build path with that flag off.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)"
stage="$root/PerfAudit/.build-stage"
out="$root/PerfAudit/out"
rm -rf "$stage"
mkdir -p "$stage/Sources/EmbedProfile" "$out"

cp "$root/Cauchy/Services/DocumentIndex.swift" "$stage/Sources/EmbedProfile/DocumentIndex.swift"
cp "$root/Cauchy/Services/LexicalDocumentIndex.swift" "$stage/Sources/EmbedProfile/LexicalDocumentIndex.swift"
cp "$root/Cauchy/Services/SentenceEmbedder.swift" "$stage/Sources/EmbedProfile/SentenceEmbedder.swift"
cp "$root/PerfAudit/EmbedProfileMain.swift" "$stage/Sources/EmbedProfile/EmbedProfileMain.swift"

cat > "$stage/Package.swift" <<'EOF'
// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "EmbedProfile",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "EmbedProfile",
            path: "Sources/EmbedProfile",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("PDFKit"),
                .linkedFramework("NaturalLanguage")
            ]
        )
    ]
)
EOF

echo "swift: $(xcrun --sdk macosx swift --version | head -n 2)"
export MACOSX_DEPLOYMENT_TARGET=26.0
build_one() {
  local path="$1"
  shift
  if ! xcrun --sdk macosx swift build -c release --package-path "$stage" --build-path "$path" "$@" >&2; then
    echo "swift build failed for $path" >&2
    return 1
  fi
  local bin_dir
  bin_dir="$(xcrun --sdk macosx swift build -c release --package-path "$stage" --build-path "$path" "$@" --show-bin-path | tail -n 1)"
  echo "${bin_dir}/EmbedProfile"
}

stock="$(build_one "$stage/stock")" || exit 1
echo "$stock" | tee "$out/binary-stock.txt"
probe="$(build_one "$stage/probe" -Xswiftc -DEMBED_PROFILE)" || exit 1
echo "$probe" | tee "$out/binary-probe.txt"
echo "STOCK $stock"
echo "PROBE $probe"
