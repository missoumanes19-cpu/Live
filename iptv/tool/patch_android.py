#!/usr/bin/env python3
"""Patch the Flutter-generated Android project so ANES TV works in release builds:
INTERNET permission, cleartext (http) streams, external-player visibility,
Android TV launcher, app label, and branding resources."""
import pathlib, re, shutil

root = pathlib.Path(__file__).resolve().parent.parent
manifest = root / 'android/app/src/main/AndroidManifest.xml'
s = manifest.read_text(encoding='utf-8')

perms = ['android.permission.INTERNET', 'android.permission.ACCESS_NETWORK_STATE',
         'android.permission.WAKE_LOCK']
for p in perms:
    if p not in s:
        s = s.replace('<application', f'<uses-permission android:name="{p}"/>\n    <application', 1)

features = '''<uses-feature android:name="android.software.leanback" android:required="false"/>
    <uses-feature android:name="android.hardware.touchscreen" android:required="false"/>
    '''
if 'software.leanback' not in s:
    s = s.replace('<application', features + '<application', 1)

query_body = '''<intent>
            <action android:name="android.intent.action.VIEW"/>
            <data android:scheme="http"/>
        </intent>
        <intent>
            <action android:name="android.intent.action.VIEW"/>
            <data android:scheme="https"/>
        </intent>
        <intent>
            <action android:name="android.intent.action.VIEW"/>
            <data android:mimeType="video/*"/>
        </intent>
        <package android:name="com.mxtech.videoplayer.ad"/>
        <package android:name="com.mxtech.videoplayer.pro"/>
        <package android:name="com.ytv.pronew"/>
    '''
if 'com.ytv.pronew' not in s:
    if '</queries>' in s:  # Flutter's default manifest already has a <queries> block
        s = s.replace('</queries>', '    ' + query_body + '</queries>', 1)
    else:
        s = s.replace('<application', '<queries>\n        ' + query_body + '</queries>\n    <application', 1)

if 'usesCleartextTraffic' not in s:
    s = s.replace('<application', '<application android:usesCleartextTraffic="true"', 1)
s = re.sub(r'android:label="[^"]*"', 'android:label="ANES TV"', s, count=1)
if 'android:icon=' not in s:
    s = s.replace('<application', '<application android:icon="@mipmap/ic_launcher"', 1)

if 'LEANBACK_LAUNCHER' not in s:
    s = s.replace('<category android:name="android.intent.category.LAUNCHER"/>',
        '<category android:name="android.intent.category.LAUNCHER"/>\n'
        '                <category android:name="android.intent.category.LEANBACK_LAUNCHER"/>', 1)

if 'android:banner' not in s:
    s = s.replace('<application', '<application android:banner="@drawable/tv_banner"', 1)
if 'largeHeap' not in s:
    s = s.replace('<application', '<application android:largeHeap="true"', 1)

if 'screenOrientation' not in s:
    s = s.replace('<activity', '<activity android:screenOrientation="sensorLandscape"', 1)

manifest.write_text(s, encoding='utf-8')

res_src = root / 'branding/android-res'
res_dst = root / 'android/app/src/main/res'
if res_src.is_dir():
    shutil.copytree(res_src, res_dst, dirs_exist_ok=True)


# ---- أداة lint (lintVital) تنهار في بيئة البناء بخطأ داخلي منها (ليس في التطبيق): نعطّلها
# 1) سكربت init عام لـ Gradle  2) سطر في ملف Gradle الجذري للمشروع (احتياط)
init_dir = pathlib.Path.home() / '.gradle' / 'init.d'
init_dir.mkdir(parents=True, exist_ok=True)
(init_dir / 'no-lint-vital.gradle').write_text(
    "allprojects {\n  tasks.configureEach { t ->\n    if (t.name.startsWith('lintVital')) { t.enabled = false }\n  }\n}\n",
    encoding='utf-8')
for fname, block in (
    ('build.gradle.kts', '\nsubprojects {\n    tasks.configureEach {\n        if (name.startsWith("lintVital")) {\n            enabled = false\n        }\n    }\n}\n'),
    ('build.gradle', "\nsubprojects {\n    tasks.configureEach { t ->\n        if (t.name.startsWith('lintVital')) { t.enabled = false }\n    }\n}\n"),
):
    f = root / 'android' / fname
    if f.is_file():
        txt = f.read_text(encoding='utf-8')
        if 'lintVital' not in txt:
            f.write_text(txt + block, encoding='utf-8')
        break



# ---- LibVLC packaging compatibility ----
# flutter_vlc_player bundles native libVLC binaries. Keep the shared C++
# runtime deterministic when another plugin packages the same soname.
app_gradle_kts = root / 'android/app/build.gradle.kts'
app_gradle = root / 'android/app/build.gradle'
if app_gradle_kts.is_file():
    txt = app_gradle_kts.read_text(encoding='utf-8')
    if 'libc++_shared.so' not in txt:
        marker = 'android {'
        block = (
            'android {\n'
            '    packaging {\n'
            '        jniLibs {\n'
            '            pickFirsts += "**/libc++_shared.so"\n'
            '        }\n'
            '    }'
        )
        txt = txt.replace(marker, block, 1)
        app_gradle_kts.write_text(txt, encoding='utf-8')
elif app_gradle.is_file():
    txt = app_gradle.read_text(encoding='utf-8')
    if 'libc++_shared.so' not in txt:
        txt = txt.replace('android {',
            "android {\n    packagingOptions {\n        pickFirst 'lib/**/libc++_shared.so'\n    }", 1)
        app_gradle.write_text(txt, encoding='utf-8')

proguard = root / 'android/app/proguard-rules.pro'
proguard.parent.mkdir(parents=True, exist_ok=True)
existing = proguard.read_text(encoding='utf-8') if proguard.exists() else ''
rule = '-keep class org.videolan.libvlc.** { *; }'
if rule not in existing:
    proguard.write_text((existing.rstrip() + '\n' + rule + '\n').lstrip(), encoding='utf-8')


# ---- FFmpegKit (ffmpeg_kit_flutter_new_https) requires Android API 24+ ----
for _g in (root / 'android/app/build.gradle.kts', root / 'android/app/build.gradle'):
    if _g.is_file():
        _t = _g.read_text(encoding='utf-8')
        _n = re.sub(r'minSdk(Version)?(\s*=\s*|\s+)flutter\.minSdkVersion',
                    lambda m: 'minSdk' + ('Version' if m.group(1) else '') + m.group(2) + '24', _t)
        if _n == _t and not re.search(r'minSdk(Version)?\s*=?\s*(2[4-9]|3\d)', _t):
            _n = re.sub(r'minSdk(Version)?(\s*=\s*|\s+)\d+',
                        lambda m: 'minSdk' + ('Version' if m.group(1) else '') + m.group(2) + '24', _t, count=1)
        if _n != _t:
            _g.write_text(_n, encoding='utf-8')
        break


# ---- R8/ProGuard: the rules file must be REFERENCED from the release build type,
# otherwise libVLC / FFmpegKit classes are stripped and playback silently fails in release APKs ----
_pg = root / 'android/app/proguard-rules.pro'
_pg.parent.mkdir(parents=True, exist_ok=True)
_pg_txt = _pg.read_text(encoding='utf-8') if _pg.exists() else ''
for _rule in ('-keep class org.videolan.libvlc.** { *; }',
              '-keep class com.arthenica.ffmpegkit.** { *; }',
              '-keep class com.arthenica.smartexception.** { *; }',
              '-keep class com.antonkarpenko.ffmpegkit.** { *; }',
              '-dontwarn org.videolan.**',
              '-dontwarn com.arthenica.**',
              '-dontwarn com.antonkarpenko.**'):
    if _rule not in _pg_txt:
        _pg_txt = _pg_txt.rstrip() + '\n' + _rule + '\n'
_pg.write_text(_pg_txt.lstrip(), encoding='utf-8')

for _g, _line in (
    (root / 'android/app/build.gradle.kts',
     '\n            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")'),
    (root / 'android/app/build.gradle',
     "\n            proguardFiles getDefaultProguardFile('proguard-android-optimize.txt'), 'proguard-rules.pro'"),
):
    if _g.is_file():
        _t = _g.read_text(encoding='utf-8')
        if 'proguard-rules.pro' not in _t:
            _n = re.sub(r'(buildTypes\s*\{\s*(?:getByName\("release"\)|release)\s*\{)', lambda m: m.group(1) + _line, _t, count=1)
            if _n != _t:
                _g.write_text(_n, encoding='utf-8')
        break

print('Android project patched OK')
