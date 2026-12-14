#!/usr/bin/env bash

set -e

test_build_settings=()
if [[ "${TIX_FORCE_INDIRECT_TEST:-0}" == "1" ]]; then
    test_build_settings+=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) TIX_FORCE_INDIRECT_TEST')
    test_build_settings+=('INFOPLIST_KEY_CFBundleDisplayName=间接安装测试')
fi

xcodebuild -configuration Release -derivedDataPath DerivedData/TrollInstallerX -destination 'generic/platform=iOS' -scheme TrollInstallerX CODE_SIGNING_ALLOWED="NO" CODE_SIGNING_REQUIRED="NO" CODE_SIGN_IDENTITY="" "${test_build_settings[@]}"
cp Resources/ents.plist DerivedData/TrollInstallerX/Build/Products/Release-iphoneos/
pushd DerivedData/TrollInstallerX/Build/Products/Release-iphoneos
rm -rf Payload TrollInstallerX.ipa
mkdir Payload
cp -r TrollInstallerX.app Payload
ldid -Sents.plist Payload/TrollInstallerX.app
zip -qry TrollInstallerX.ipa Payload
popd
cp DerivedData/TrollInstallerX/Build/Products/Release-iphoneos/TrollInstallerX.ipa .
rm -rf Payload
if [[ "${CI:-}" != "true" ]] && command -v open >/dev/null 2>&1; then
    open -R TrollInstallerX.ipa
fi
