#!/bin/bash
# Release binary for the ranker comparison. Compiles the production index
# sources as they are on this branch. The app target is not built.
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$(pwd)"
stage="$root/Benchmarks/retrieval_rankers/.build-stage"
out="$root/Benchmarks/retrieval_rankers/out"
rm -rf "$stage"
mkdir -p "$stage/Sources/RetrievalRankers" "$out"

cp "$root/Cauchy/Services/DocumentIndex.swift" "$stage/Sources/RetrievalRankers/DocumentIndex.swift"
cp "$root/Cauchy/Services/LexicalDocumentIndex.swift" "$stage/Sources/RetrievalRankers/LexicalDocumentIndex.swift"
cp "$root/Cauchy/Services/SentenceEmbedder.swift" "$stage/Sources/RetrievalRankers/SentenceEmbedder.swift"
cp "$root/Benchmarks/retrieval_rankers/RetrievalRankersMain.swift" "$stage/Sources/RetrievalRankers/RetrievalRankersMain.swift"

cat > "$stage/Package.swift" <<'EOF'
// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "RetrievalRankers",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "RetrievalRankers",
            path: "Sources/RetrievalRankers",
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

echo "swift: $(xcrun --sdk macosx swift --version | head -n 2)" >&2
export MACOSX_DEPLOYMENT_TARGET=26.0
if ! xcrun --sdk macosx swift build -c release --package-path "$stage" --build-path "$stage/build" >&2; then
  echo "swift build failed" >&2
  exit 1
fi
bin_dir="$(xcrun --sdk macosx swift build -c release --package-path "$stage" --build-path "$stage/build" --show-bin-path | tail -n 1)"
binary="${bin_dir}/RetrievalRankers"
if [[ ! -x "$binary" ]]; then
  echo "binary missing at $binary" >&2
  exit 1
fi
echo "$binary" | tee "$out/binary.txt"
