#!/bin/zsh
# Compiler regression check: do not use Photos, require a simulator, or modify app state.
set -euo pipefail
cd "${0:A:h:h}"
scratch="$(mktemp -d)"
app_sources=(ClearKeep/**/*.swift)
xcrun --sdk iphoneos swiftc -target arm64-apple-ios17.0 \
  -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -module-name ClearKeep \
  -swift-version 6 -strict-concurrency=complete -whole-module-optimization \
  -emit-silgen -o "$scratch/Stillmint.sil" "${app_sources[@]}"

awk '
  /^\/\/ closure #[0-9]+ in PhotoLibraryService\.delete\(identifiers:\)$/ { body = 1 }
  body && /^\/\/ Isolation: nonisolated$/ { nonisolated = 1 }
  body && /^sil .* @Sendable / { sendable = 1 }
  body && /PHAssetChangeRequest\.deleteAssets/ { deletes = 1 }
  body && /_checkExpectedExecutor|_swift_task_checkIsolated/ { executorCheck = 1 }
  body && /^} \/\/ end sil function/ { body = 0 }
  END { exit !(nonisolated && sendable && deletes && !executorCheck) }
' "$scratch/Stillmint.sil" || {
  print -u2 "PhotoKit delete callback isolation regression: FAIL (SIL: $scratch/Stillmint.sil)"
  exit 1
}
print "PhotoKit delete callback isolation regression: PASS (SIL: $scratch/Stillmint.sil)"
