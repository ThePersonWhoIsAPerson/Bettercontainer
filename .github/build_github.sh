# Union: package the archive as Union.ipa.



# move the app to the working folder
mv "$archive_path.xcarchive/Products/Applications" Payload
APP=Payload/LiveContainer.app

# The SideStoreSupport framework is no longer part of Union.
rm -rf "$APP/Frameworks/SideStoreSupport.framework"

# Built-in StikJIT (loaded on demand, iOS 17.4+): JIT for apps in Union and on the Home Screen
bash .github/build_stikjit_bridge.sh "$APP"

# Union Device: on-device pairing, installing and launching (StikDebug's idevice)
bash .github/build_union_pairing.sh "$APP"

# Union Engine: Apple Account sign-in, certificates and signing (isideload)
bash .github/build_union_engine.sh "$APP" || exit 1

# Union Anisette: optional on-device anisette (AnisetteKit); never fails the build
bash .github/build_union_anisette.sh "$APP" || true

# package
find Payload -name "._*" -delete
zip -qr "Union.ipa" "Payload" -x "._*" -x ".DS_Store" -x "__MACOSX"
ls -la Union.ipa
