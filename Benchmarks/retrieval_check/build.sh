#!/bin/bash
# Release binary for the passage-retrieval check. Compiles the production
# index sources as they are on this branch. The app target is not built.
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$(pwd)"
stage="$root/Benchmarks/retrieval_check/.build-stage"
out="$root/Benchmarks/retrieval_check/out"
rm -rf "$stage"
mkdir -p "$stage/Sources/RetrievalCheck" "$out"

cp "$root/Cauchy/Services/DocumentIndex.swift" "$stage/Sources/RetrievalCheck/DocumentIndex.swift"
cp "$root/Cauchy/Services/LexicalDocumentIndex.swift" "$stage/Sources/RetrievalCheck/LexicalDocumentIndex.swift"
cp "$root/Cauchy/Services/SentenceEmbedder.swift" "$stage/Sources/RetrievalCheck/SentenceEmbedder.swift"
cp "$root/Benchmarks/retrieval_check/RetrievalCheckMain.swift" "$stage/Sources/RetrievalCheck/RetrievalCheckMain.swift"

cat > "$stage/Package.swift" <<'EOF'
// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "RetrievalCheck",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "RetrievalCheck",
            path: "Sources/RetrievalCheck",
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
binary="${bin_dir}/RetrievalCheck"
if [[ ! -x "$binary" ]]; then
  echo "binary missing at $binary" >&2
  exit 1
fi
echo "$binary" | tee "$out/binary.txt"
