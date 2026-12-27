#!/bin/zsh
set -euo pipefail

# Builds a device .app with code signing disabled and packages it as an
# unsigned IPA for SideStore/AltStore-style re-signing with a free Apple ID.
# Run this on a Mac with Xcode installed, from any working directory.

SCRIPT_DIR="${0:A:h}"
PROJECT_DIR="${SCRIPT_DIR:h}"
PROJECT="${PROJECT_DIR}/SaperePotere.xcodeproj"
SCHEME="SaperePotere"
BUILD_DIR="${PROJECT_DIR}/build"
DERIVED_DATA="${BUILD_DIR}/DerivedData"
DIST_DIR="${PROJECT_DIR}/dist"
IPA_PATH="${DIST_DIR}/SaperePotere-unsigned.ipa"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Errore: questo script va eseguito su un Mac con Xcode." >&2
  exit 1
fi

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "Errore: xcodebuild non trovato. Installa Xcode dall'App Store e aprilo una volta." >&2
  exit 1
fi

if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  echo "Errore: SDK iPhone non disponibile. Apri Xcode, accetta la licenza e installa la piattaforma iOS." >&2
  exit 1
fi

# A failed build must never leave yesterday's IPA looking like today's.
mkdir -p "${DIST_DIR}"
rm -f "${IPA_PATH}"

echo "Xcode:"
xcodebuild -version
echo
echo "Compilo SaperePotere per iPhone/iPad (Release, senza firma)..."

rm -rf "${DERIVED_DATA}"
mkdir -p "${DIST_DIR}"

xcodebuild \
  -project "${PROJECT}" \
  -scheme "${SCHEME}" \
  -configuration Release \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  -derivedDataPath "${DERIVED_DATA}" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  build

APP_PATH="${DERIVED_DATA}/Build/Products/Release-iphoneos/SaperePotere.app"
if [[ ! -d "${APP_PATH}" ]]; then
  echo "Errore: app compilata non trovata in ${APP_PATH}" >&2
  exit 1
fi

EXECUTABLE="${APP_PATH}/SaperePotere"
if [[ ! -f "${EXECUTABLE}" ]]; then
  echo "Errore: eseguibile non trovato in ${EXECUTABLE}" >&2
  exit 1
fi

for required in Info.plist index.html Assets.car LICENSE NOTICE.md; do
  if [[ ! -f "${APP_PATH}/${required}" ]]; then
    echo "Errore: risorsa mancante nell'app compilata: ${required}" >&2
    exit 1
  fi
done

if ! grep -q "kipNative" "${APP_PATH}/index.html"; then
  echo "Errore: index.html non contiene il bridge nativo kipNative." >&2
  exit 1
fi

# native-net.js is inlined into index.html by scripts/prepare-web.mjs. Fail
# loudly instead of shipping stale JS if the source changed after generation.
NATIVE_NET_MARKER="$(sed -n 's/.*\(KIP_NATIVE_NET_VERSION[^<]*\).*/\1/p' "${PROJECT_DIR}/SaperePotere/Web/native-net.js" | head -n 1)"
if [[ -z "${NATIVE_NET_MARKER}" ]] || ! grep -qF "${NATIVE_NET_MARKER}" "${APP_PATH}/index.html"; then
  echo "Errore: index.html non è aggiornato rispetto a native-net.js." >&2
  echo "Rigeneralo con: node scripts/prepare-web.mjs" >&2
  exit 1
fi

echo
echo "Architetture dell'eseguibile:"
file "${EXECUTABLE}"
ARCHS="$(lipo -archs "${EXECUTABLE}")"
echo "  ${ARCHS}"
if [[ " ${ARCHS} " != *" arm64 "* ]]; then
  echo "Errore: eseguibile senza architettura arm64." >&2
  exit 1
fi

# SideStore will sign the app with the user's free Apple ID. Remove any
# signature/entitlement leftovers so the package is a clean unsigned IPA.
rm -rf "${APP_PATH}/_CodeSignature"
rm -f "${APP_PATH}/embedded.mobileprovision"

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/saperepotere-ipa.XXXXXX")"
trap 'rm -rf "${STAGING_DIR}"' EXIT
mkdir -p "${STAGING_DIR}/Payload"
ditto "${APP_PATH}" "${STAGING_DIR}/Payload/SaperePotere.app"
rm -f "${IPA_PATH}"
(
  cd "${STAGING_DIR}"
  ditto -c -k --sequesterRsrc --keepParent Payload "${IPA_PATH}"
)

echo
echo "IPA non firmata pronta:"
echo "  ${IPA_PATH}"
echo
echo "Contenuto principale:"
unzip -l "${IPA_PATH}" | sed -n '1,30p'
echo
echo "Ora trasferisci l'IPA sull'iPhone e installala con SideStore."
echo "Con account Apple gratuito andrà rinnovata ogni 7 giorni."
