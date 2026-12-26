#!/usr/bin/env bash

set -e

# Build-time kernel index: resolve firmware/kernelcache ranges on CI so the
# app can range-download kernelcache directly from Apple CDN without
# querying api.appledb.dev at runtime (unreliable from mainland China).
if [ -f KernelIndex.plist ] && python3 -c "import plistlib,sys; d=plistlib.load(open('KernelIndex.plist','rb')); sys.exit(0 if d.get('schema',0)>=2 and len(d.get('entries',{}))>=500 else 1)"; then
  echo "[kernel-index] using cached KernelIndex.plist"
elif [ -f .github/scripts/kernel_index.py ]; then
  python3 .github/scripts/kernel_index.py KernelIndex.plist
fi

xcodebuild -configuration Release -derivedDataPath DerivedData/TrollInstallerX -destination 'generic/platform=iOS' -scheme TrollInstallerX CODE_SIGNING_ALLOWED="NO" CODE_SIGNING_REQUIRED="NO" CODE_SIGN_IDENTITY="" "$@"
cp Resources/ents.plist DerivedData/TrollInstallerX/Build/Products/Release-iphoneos/
pushd DerivedData/TrollInstallerX/Build/Products/Release-iphoneos
rm -rf Payload TrollInstallerX.ipa
mkdir Payload
cp -r TrollInstallerX.app Payload
if [ -f ../../../../../KernelIndex.plist ]; then cp ../../../../../KernelIndex.plist Payload/TrollInstallerX.app/; fi
ldid -Sents.plist Payload/TrollInstallerX.app
zip -qry TrollInstallerX.ipa Payload
popd
cp DerivedData/TrollInstallerX/Build/Products/Release-iphoneos/TrollInstallerX.ipa .
rm -rf Payload
open -R TrollInstallerX.ipa
