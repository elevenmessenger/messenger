#!/bin/bash
# Native emulator/device smoke gate. The fixture comes ONLY from mobile-rig.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
fixture="${1:?usage: tools/dev test android /absolute/synthetic-fixture.json [serial]}"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
adb="$ANDROID_HOME/platform-tools/adb"
serial="${2:-emulator-5554}"
cd "$root/android"
./gradlew assembleDebug assembleDebugAndroidTest
"$adb" -s "$serial" install -r app/build/outputs/apk/debug/app-debug.apk
"$adb" -s "$serial" install -r app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk
# Fixture tokens never appear on argv or in test logs. The target's app-private
# file is created over stdin with run-as, then removed after instrumentation.
python3 - "$fixture" "$adb" "$serial" <<'PY'
import json,sys,subprocess
from urllib.parse import urlparse
fixture,adb,serial=sys.argv[1:]
raw=open(fixture,'rb').read();value=json.loads(raw)
base=urlparse(value['session']['base'])
assert base.hostname=='127.0.0.1', 'Device rig must be loopback, never a real account'
subprocess.run([adb,'-s',serial,'reverse',f'tcp:{base.port}',f'tcp:{base.port}'],check=True)
subprocess.run([adb,'-s',serial,'shell','run-as','com.elevenmessenger.messenger.android.preview','mkdir','-p','files'],check=True)
subprocess.run([adb,'-s',serial,'shell','run-as','com.elevenmessenger.messenger.android.preview','sh','-c',"'cat > files/mobile-fixture.json'"],input=raw,check=True)
PY
trap '"$adb" -s "$serial" shell run-as com.elevenmessenger.messenger.android.preview rm -f files/mobile-fixture.json' EXIT
python3 - "$adb" "$serial" <<'PYTEST'
import subprocess,sys
result=subprocess.run([sys.argv[1],'-s',sys.argv[2],'shell','am','instrument','-w','com.elevenmessenger.messenger.android.preview.test/androidx.test.runner.AndroidJUnitRunner'],capture_output=True,text=True)
print(result.stdout,end='');print(result.stderr,end='',file=sys.stderr)
if result.returncode or 'OK (' not in result.stdout or 'FAILURES!!!' in result.stdout:sys.exit(1)
PYTEST
