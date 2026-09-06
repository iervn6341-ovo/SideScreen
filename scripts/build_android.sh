#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "🔨 Building Android Client..."
cd "$ROOT_DIR/AndroidClient"

is_java_17() {
    [ -x "$1/bin/java" ] || return 1
    "$1/bin/java" -version 2>&1 | grep -q 'version "17\.'
}

# Prefer Java 17 explicitly. Android Gradle Plugin 8.x is not ready for very
# new JDKs such as Java 26, even when JAVA_HOME points at one.
if [ -n "${JAVA_HOME:-}" ] && is_java_17 "$JAVA_HOME"; then
    :
elif is_java_17 "/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"; then
    export JAVA_HOME="/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"
elif is_java_17 "/usr/local/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"; then
    export JAVA_HOME="/usr/local/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"
elif is_java_17 "/Applications/Android Studio.app/Contents/jbr/Contents/Home"; then
    export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
else
    DETECTED_JAVA_HOME=$(/usr/libexec/java_home -v 17 2>/dev/null || true)
    if [ -n "$DETECTED_JAVA_HOME" ] && is_java_17 "$DETECTED_JAVA_HOME"; then
        export JAVA_HOME="$DETECTED_JAVA_HOME"
    fi
fi

if [ -z "${JAVA_HOME:-}" ] || [ ! -x "$JAVA_HOME/bin/java" ]; then
    echo "❌ Java 17 not found"
    echo "   Please install Android Studio or a JDK 17, then rerun this script"
    exit 1
fi

echo "☕ Using JAVA_HOME: $JAVA_HOME"

is_android_sdk() {
    [ -d "$1/platforms/android-34" ] && [ -d "$1/build-tools" ]
}

if [ -n "${ANDROID_HOME:-}" ] && is_android_sdk "$ANDROID_HOME"; then
    :
elif is_android_sdk "$HOME/Library/Android/sdk"; then
    export ANDROID_HOME="$HOME/Library/Android/sdk"
elif is_android_sdk "/opt/homebrew/share/android-commandlinetools"; then
    export ANDROID_HOME="/opt/homebrew/share/android-commandlinetools"
else
    echo "❌ Android SDK not found"
    echo "   Please install Android SDK Platform 34 and Build Tools, then rerun this script"
    exit 1
fi

export ANDROID_SDK_ROOT="$ANDROID_HOME"
echo "🤖 Using ANDROID_HOME: $ANDROID_HOME"

./gradlew assembleDebug

echo ""
echo "✅ Build successful!"
echo ""
echo "📦 APK: $ROOT_DIR/AndroidClient/app/build/outputs/apk/debug/app-debug.apk"
echo ""
echo "To install on device:"
echo "  adb install -r $ROOT_DIR/AndroidClient/app/build/outputs/apk/debug/app-debug.apk"
echo ""
echo "Or run: ./scripts/install_android.sh"
