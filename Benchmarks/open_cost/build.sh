#!/bin/bash
# Two release binaries. `bm25` compiles this branch. `main` compiles the
# lexical index from origin/main, which still embeds every chunk.
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$(pwd)"
mode="${1:-bm25}"
stage="$root/Benchmarks/open_cost/.build-stage-$mode"
out="$root/Benchmarks/open_cost/out"
rm -rf "$stage"
mkdir -p "$stage/Sources/OpenCost" "$out"

if [[ "$mode" == "main" ]]; then
  git fetch origin main --depth 1
  git show origin/main:Cauchy/Services/DocumentIndex.swift > "$stage/Sources/OpenCost/DocumentIndex.swift"
  git show origin/main:Cauchy/Services/LexicalDocumentIndex.swift > "$stage/Sources/OpenCost/LexicalDocumentIndex.swift"
  git show origin/main:Cauchy/Services/SentenceEmbedder.swift > "$stage/Sources/OpenCost/SentenceEmbedder.swift"
  define='.define("MAIN_ASK"),'
  frameworks='
                .linkedFramework("PDFKit"),
                .linkedFramework("NaturalLanguage")'
else
  cp "$root/Cauchy/Services/DocumentIndex.swift" "$stage/Sources/OpenCost/DocumentIndex.swift"
  cp "$root/Cauchy/Services/LexicalDocumentIndex.swift" "$stage/Sources/OpenCost/LexicalDocumentIndex.swift"
  define=""
  frameworks='
                .linkedFramework("PDFKit")'
fi
cp "$root/Benchmarks/open_cost/OpenCostMain.swift" "$stage/Sources/OpenCost/OpenCostMain.swift"

cat > "$stage/Package.swift" <<EOF
// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "OpenCost",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "OpenCost",
            path: "Sources/OpenCost",
            swiftSettings: [
                ${define}
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [${frameworks}
            ]
        )
    ]
)
EOF

echo "swift ($mode): $(xcrun --sdk macosx swift --version | head -n 2)" >&2
export MACOSX_DEPLOYMENT_TARGET=26.0
if ! xcrun --sdk macosx swift build -c release --package-path "$stage" --build-path "$stage/build" >&2; then
  echo "swift build failed ($mode)" >&2
  exit 1
fi
bin_dir="$(xcrun --sdk macosx swift build -c release --package-path "$stage" --build-path "$stage/build" --show-bin-path | tail -n 1)"
binary="${bin_dir}/OpenCost"
if [[ ! -x "$binary" ]]; then
  echo "binary missing at $binary" >&2
  exit 1
fi
echo "$binary" | tee "$out/binary-$mode.txt"
