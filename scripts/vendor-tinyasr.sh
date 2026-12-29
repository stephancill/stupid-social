#!/bin/bash
# Vendors tinyasr (https://github.com/dkaraush/tinyasr, GPL-3.0-or-later with an app store exception) into
# Vendor/TinyASR: its C headers and an XCFramework of the static library for iOS devices and arm64 simulators, built
# from source at $COMMIT and stripped of debug info. Runs on macOS and Linux; needs rustup. The speech models aren't
# vendored: the app downloads them (VoiceLanguageModels.swift).
set -euo pipefail

COMMIT="8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0"
TARGETS=(aarch64-apple-ios aarch64-apple-ios-sim)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/TinyASR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Without the models, which are over a gigabyte.
git clone --quiet --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr "$WORK/tinyasr"
git -C "$WORK/tinyasr" sparse-checkout set --no-cone '/*' '!/models' '!/web'
git -C "$WORK/tinyasr" checkout --quiet "$COMMIT"
rustup target add "${TARGETS[@]}"
# Rust's own LLVM tools: older ones misread its objects, and stripping with them breaks relocations.
rustup component add llvm-tools
OBJCOPY="$(rustc --print sysroot)/lib/rustlib/$(rustc -vV | sed -n 's/^host: //p')/bin/llvm-objcopy"

export IPHONEOS_DEPLOYMENT_TARGET=18.0
cargo build --release --features c-api "${TARGETS[@]/#/--target=}" --manifest-path "$WORK/tinyasr/Cargo.toml" \
  --target-dir "$WORK/target"

rm -rf "$OUT"
framework="$OUT/TinyASR.xcframework"

slice() { # <rust target> <library identifier>
  mkdir -p "$framework/$2/Headers"
  cp "$WORK/target/$1/release/libtinyasr.a" "$framework/$2/libtinyasr.a"
  # The Juicebox SDK is Rust too, and both define rust_eh_personality, which fails the link: it gets another name here.
  "$OBJCOPY" --strip-debug --discard-all --redefine-sym _rust_eh_personality=_tinyasr_personality \
    --remove-section __LLVM,__bitcode --remove-section __LLVM,__cmdline "$framework/$2/libtinyasr.a"
  cp "$WORK/tinyasr/include/tinyasr.h" "$WORK/tinyasr/include/tinylid.h" "$framework/$2/Headers/"
  printf 'module TinyASR {\n    header "tinyasr.h"\n    header "tinylid.h"\n    export *\n}\n' >"$framework/$2/Headers/module.modulemap"
}
slice aarch64-apple-ios ios-arm64
slice aarch64-apple-ios-sim ios-arm64-simulator

entry() { # <library identifier> <extra keys>
  cat <<PLIST
		<dict>
			<key>BinaryPath</key>
			<string>libtinyasr.a</string>
			<key>HeadersPath</key>
			<string>Headers</string>
			<key>LibraryIdentifier</key>
			<string>$1</string>
			<key>LibraryPath</key>
			<string>libtinyasr.a</string>
			<key>SupportedArchitectures</key>
			<array>
				<string>arm64</string>
			</array>
			<key>SupportedPlatform</key>
			<string>ios</string>$2
		</dict>
PLIST
}
{
  cat <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AvailableLibraries</key>
	<array>
PLIST
  entry ios-arm64 ""
  entry ios-arm64-simulator $'\n\t\t\t<key>SupportedPlatformVariant</key>\n\t\t\t<string>simulator</string>'
  cat <<'PLIST'
	</array>
	<key>CFBundlePackageType</key>
	<string>XFWK</string>
	<key>XCFrameworkFormatVersion</key>
	<string>1.0</string>
</dict>
</plist>
PLIST
} >"$framework/Info.plist"

cp "$WORK/tinyasr/LICENSE" "$WORK/tinyasr/LICENSE-EXCEPTION.md" "$OUT/"
printf 'tinyasr at commit %s, vendored by scripts/vendor-tinyasr.sh. Do not edit; re-run the script.\n' "$COMMIT" >"$OUT/README.md"
du -sh "$OUT"
