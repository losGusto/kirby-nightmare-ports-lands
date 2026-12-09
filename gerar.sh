#!/usr/bin/env bash
# Kirby Nightmare Port - gera o projeto Android completo (GBA via núcleo mGBA/libretro)
# Coloque na raiz do repositório: gerar.sh, .github/workflows/build.yml e a ROM .gba
# Opcionais: icone.png, capa.png, pasta arte/ (a.png b.png l.png r.png select.png start.png dpad.png gear.png)
set -e

PKG_DIR="app/src/main/java/com/gustavo/kirbynightmare"
mkdir -p "$PKG_DIR" app/src/main/cpp app/src/main/assets/ui app/src/main/res/drawable-nodpi \
         app/src/main/res/drawable app/src/main/jniLibs/arm64-v8a

# ---------- núcleo mGBA ----------
echo ">> Baixando núcleo mGBA..."
curl -fL --retry 4 -o /tmp/mgba.zip \
  "https://buildbot.libretro.com/nightly/android/latest/arm64-v8a/mgba_libretro_android.so.zip"
unzip -o /tmp/mgba.zip -d /tmp/mgba_core
cp /tmp/mgba_core/mgba_libretro_android.so app/src/main/jniLibs/arm64-v8a/libmgba_core.so

# ---------- ROM e artes ----------
ROM=$(find . -maxdepth 1 -iname '*.gba' | head -n 1)
if [ -n "$ROM" ]; then cp "$ROM" app/src/main/assets/rom.gba; echo ">> ROM: $ROM"; else echo ">> Sem ROM no repo (escolha pelo app)"; fi
if [ -d arte ]; then cp arte/*.png app/src/main/assets/ui/ 2>/dev/null || true; fi
if [ -f capa.png ]; then cp capa.png app/src/main/res/drawable-nodpi/capa.png; fi
if [ -f icone.png ]; then
  cp icone.png app/src/main/res/drawable-nodpi/ic_launcher.png
else
cat > app/src/main/res/drawable/ic_launcher.xml <<'EOF'
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="108dp" android:height="108dp" android:viewportWidth="108" android:viewportHeight="108">
    <path android:fillColor="#FFB3C7" android:pathData="M54,54m-48,0a48,48 0,1 1,96 0a48,48 0,1 1,-96 0"/>
    <path android:fillColor="#7A2E52" android:pathData="M40,46m-4,0a4,8 0,1 1,8 0a4,8 0,1 1,-8 0"/>
    <path android:fillColor="#7A2E52" android:pathData="M68,46m-4,0a4,8 0,1 1,8 0a4,8 0,1 1,-8 0"/>
</vector>
EOF
fi

# ---------- gradle ----------
cat > settings.gradle.kts <<'EOF'
pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositories { google(); mavenCentral() }
}
rootProject.name = "KirbyNightmarePort"
include(":app")
EOF

cat > build.gradle.kts <<'EOF'
plugins {
    id("com.android.application") version "8.5.2" apply false
    id("org.jetbrains.kotlin.android") version "1.9.24" apply false
}
EOF

cat > gradle.properties <<'EOF'
org.gradle.jvmargs=-Xmx3g
android.useAndroidX=false
android.nonTransitiveRClass=true
EOF

cat > app/build.gradle.kts <<'EOF'
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.gustavo.kirbynightmare"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.gustavo.kirbynightmare"
        minSdk = 24
        targetSdk = 34
        versionCode = 1
        versionName = "1.0"
        ndk { abiFilters += listOf("arm64-v8a") }
        externalNativeBuild { cmake { cppFlags += "-std=c++17" } }
    }

    externalNativeBuild { cmake { path = file("src/main/cpp/CMakeLists.txt") } }

    packaging { jniLibs { useLegacyPackaging = true } }
    androidResources { noCompress += listOf("gba") }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}
EOF

# ---------- manifest ----------
cat > app/src/main/AndroidManifest.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <application
        android:label="Kirby Nightmare Port"
        android:icon="@drawable/ic_launcher"
        android:extractNativeLibs="true"
        android:allowBackup="true"
        android:theme="@android:style/Theme.Material.Light.NoActionBar">

        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:screenOrientation="sensorLandscape">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>

        <activity
            android:name=".GameActivity"
            android:exported="false"
            android:screenOrientation="sensorLandscape"
            android:configChanges="orientation|screenSize|keyboardHidden|screenLayout"
            android:theme="@android:style/Theme.Black.NoTitleBar.Fullscreen" />
    </application>
</manifest>
EOF

# ---------- C++ (ponte libretro) ----------
cat > app/src/main/cpp/CMakeLists.txt <<'EOF'
cmake_minimum_required(VERSION 3.18)
project(bridge CXX)
add_library(bridge SHARED bridge.cpp)
find_library(log-lib log)
target_link_libraries(bridge ${log-lib} dl)
EOF

cat > app/src/main/cpp/bridge.cpp <<'EOF'
#include <jni.h>
#include <dlfcn.h>
#include <android/log.h>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include <mutex>

#define LOG(...) __android_log_print(ANDROID_LOG_INFO, "KirbyBridge", __VA_ARGS__)

struct retro_game_info { const char* path; const void* data; size_t size; const char* meta; };
struct retro_game_geometry { unsigned base_width, base_height, max_width, max_height; float aspect_ratio; };
struct retro_system_timing { double fps, sample_rate; };
struct retro_system_av_info { retro_game_geometry geometry; retro_system_timing timing; };

typedef bool (*env_t)(unsigned, void*);
typedef void (*video_t)(const void*, unsigned, unsigned, size_t);
typedef void (*asample_t)(int16_t, int16_t);
typedef size_t (*abatch_t)(const int16_t*, size_t);
typedef void (*poll_t)();
typedef int16_t (*input_t)(unsigned, unsigned, unsigned, unsigned);

#define FN(ret, name, args) static ret (*name) args = nullptr;
FN(void, retro_init, ())
FN(void, retro_deinit, ())
FN(void, retro_set_environment, (env_t))
FN(void, retro_set_video_refresh, (video_t))
FN(void, retro_set_audio_sample, (asample_t))
FN(void, retro_set_audio_sample_batch, (abatch_t))
FN(void, retro_set_input_poll, (poll_t))
FN(void, retro_set_input_state, (input_t))
FN(void, retro_get_system_av_info, (retro_system_av_info*))
FN(bool, retro_load_game, (const retro_game_info*))
FN(void, retro_unload_game, ())
FN(void, retro_run, ())
FN(size_t, retro_serialize_size, ())
FN(bool, retro_serialize, (void*, size_t))
FN(bool, retro_unserialize, (const void*, size_t))
FN(void*, retro_get_memory_data, (unsigned))
FN(size_t, retro_get_memory_size, (unsigned))

#define SYM(n) n = (decltype(n))dlsym(g_lib, #n); if (!n) { LOG("faltou %s", #n); return -2; }

static void* g_lib = nullptr;
static std::mutex g_mx;
static std::string g_sysdir, g_sramPath, g_romPath;
static std::vector<uint8_t> g_rom;
static std::vector<uint32_t> g_frame;
static std::vector<int16_t> g_aud;
static unsigned g_w = 0, g_h = 0;
static int g_fmt = 2;
static int g_btn = 0;
static double g_rate = 32768.0;

static bool env_cb(unsigned cmd, void* data) {
    switch (cmd) {
        case 3: if (data) *(bool*)data = true; return true;                       // CAN_DUPE
        case 9: case 31: if (data) *(const char**)data = g_sysdir.c_str(); return true; // system/save dir
        case 10: { int f = *(int*)data; if (f == 1 || f == 2) { g_fmt = f; return true; } return false; }
        case 17: if (data) *(bool*)data = false; return true;                     // VARIABLE_UPDATE
        default: return false;
    }
}

static void video_cb(const void* d, unsigned w, unsigned h, size_t pitch) {
    if (!d || !w || !h) return;
    std::lock_guard<std::mutex> lk(g_mx);
    g_w = w; g_h = h;
    g_frame.resize((size_t)w * h);
    for (unsigned y = 0; y < h; y++) {
        const uint8_t* row = (const uint8_t*)d + y * pitch;
        uint32_t* out = &g_frame[(size_t)y * w];
        if (g_fmt == 2) {
            const uint16_t* s = (const uint16_t*)row;
            for (unsigned x = 0; x < w; x++) {
                uint16_t p = s[x];
                uint32_t r = (p >> 11) & 31, g = (p >> 5) & 63, b = p & 31;
                r = (r << 3) | (r >> 2); g = (g << 2) | (g >> 4); b = (b << 3) | (b >> 2);
                out[x] = 0xFF000000u | (r << 16) | (g << 8) | b;
            }
        } else {
            const uint32_t* s = (const uint32_t*)row;
            for (unsigned x = 0; x < w; x++) out[x] = s[x] | 0xFF000000u;
        }
    }
}

static void push_audio(const int16_t* d, size_t frames) {
    std::lock_guard<std::mutex> lk(g_mx);
    g_aud.insert(g_aud.end(), d, d + frames * 2);
    if (g_aud.size() > 96000) g_aud.erase(g_aud.begin(), g_aud.end() - 96000);
}
static size_t abatch_cb(const int16_t* d, size_t f) { push_audio(d, f); return f; }
static void asample_cb(int16_t l, int16_t r) { int16_t s[2] = {l, r}; push_audio(s, 1); }
static void poll_cb() {}
static int16_t input_cb(unsigned port, unsigned dev, unsigned idx, unsigned id) {
    if (port != 0 || dev != 1) return 0;
    if (id == 256) return (int16_t)(g_btn & 0xFFFF);
    if (id < 16) return (g_btn >> id) & 1;
    return 0;
}

static std::string str(JNIEnv* e, jstring s) {
    const char* c = e->GetStringUTFChars(s, nullptr);
    std::string r = c ? c : "";
    if (c) e->ReleaseStringUTFChars(s, c);
    return r;
}

extern "C" {

JNIEXPORT jint JNICALL Java_com_gustavo_kirbynightmare_Native_coreStart(JNIEnv* env, jobject, jstring jcore, jstring jrom, jstring jsys, jstring jsram) {
    std::string core = str(env, jcore);
    g_romPath = str(env, jrom);
    g_sysdir = str(env, jsys);
    g_sramPath = str(env, jsram);
    g_lib = dlopen(core.c_str(), RTLD_NOW);
    if (!g_lib) { LOG("dlopen: %s", dlerror()); return -1; }
    SYM(retro_init) SYM(retro_deinit) SYM(retro_set_environment) SYM(retro_set_video_refresh)
    SYM(retro_set_audio_sample) SYM(retro_set_audio_sample_batch) SYM(retro_set_input_poll)
    SYM(retro_set_input_state) SYM(retro_get_system_av_info) SYM(retro_load_game)
    SYM(retro_unload_game) SYM(retro_run) SYM(retro_serialize_size) SYM(retro_serialize)
    SYM(retro_unserialize) SYM(retro_get_memory_data) SYM(retro_get_memory_size)

    retro_set_environment(env_cb);
    retro_init();
    retro_set_video_refresh(video_cb);
    retro_set_audio_sample(asample_cb);
    retro_set_audio_sample_batch(abatch_cb);
    retro_set_input_poll(poll_cb);
    retro_set_input_state(input_cb);

    FILE* f = fopen(g_romPath.c_str(), "rb");
    if (!f) return -3;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    g_rom.resize(n > 0 ? n : 0);
    size_t rd = fread(g_rom.data(), 1, g_rom.size(), f);
    fclose(f);
    if (rd == 0) return -3;

    retro_game_info gi{g_romPath.c_str(), g_rom.data(), g_rom.size(), nullptr};
    if (!retro_load_game(&gi)) return -4;

    retro_system_av_info av{};
    retro_get_system_av_info(&av);
    if (av.timing.sample_rate > 8000) g_rate = av.timing.sample_rate;

    size_t sz = retro_get_memory_size(0);
    void* p = retro_get_memory_data(0);
    if (p && sz) {
        FILE* s = fopen(g_sramPath.c_str(), "rb");
        if (s) { size_t r = fread(p, 1, sz, s); (void)r; fclose(s); }
    }
    return 1;
}

JNIEXPORT void JNICALL Java_com_gustavo_kirbynightmare_Native_coreStep(JNIEnv*, jobject) { if (g_lib) retro_run(); }

JNIEXPORT jint JNICALL Java_com_gustavo_kirbynightmare_Native_coreFrame(JNIEnv* env, jobject, jintArray out) {
    std::lock_guard<std::mutex> lk(g_mx);
    if (!g_w || !g_h) return 0;
    jsize len = env->GetArrayLength(out);
    jsize n = (jsize)std::min<size_t>((size_t)len, g_frame.size());
    env->SetIntArrayRegion(out, 0, n, (const jint*)g_frame.data());
    return (jint)((g_w << 16) | g_h);
}

JNIEXPORT jint JNICALL Java_com_gustavo_kirbynightmare_Native_coreAudio(JNIEnv* env, jobject, jshortArray out) {
    std::lock_guard<std::mutex> lk(g_mx);
    size_t len = (size_t)env->GetArrayLength(out);
    size_t n = std::min(len, g_aud.size());
    n &= ~(size_t)1;
    if (!n) return 0;
    env->SetShortArrayRegion(out, 0, (jsize)n, (const jshort*)g_aud.data());
    g_aud.erase(g_aud.begin(), g_aud.begin() + n);
    return (jint)n;
}

JNIEXPORT void JNICALL Java_com_gustavo_kirbynightmare_Native_coreButtons(JNIEnv*, jobject, jint m) { g_btn = m; }
JNIEXPORT jdouble JNICALL Java_com_gustavo_kirbynightmare_Native_coreRate(JNIEnv*, jobject) { return g_rate; }

JNIEXPORT void JNICALL Java_com_gustavo_kirbynightmare_Native_coreSaveSram(JNIEnv*, jobject) {
    if (!g_lib) return;
    size_t sz = retro_get_memory_size(0);
    void* p = retro_get_memory_data(0);
    if (!p || !sz) return;
    FILE* f = fopen(g_sramPath.c_str(), "wb");
    if (f) { fwrite(p, 1, sz, f); fclose(f); }
}

JNIEXPORT jboolean JNICALL Java_com_gustavo_kirbynightmare_Native_coreSaveState(JNIEnv* env, jobject, jstring jpath) {
    if (!g_lib) return JNI_FALSE;
    std::string path = str(env, jpath);
    size_t sz = retro_serialize_size();
    if (!sz) return JNI_FALSE;
    std::vector<uint8_t> buf(sz);
    if (!retro_serialize(buf.data(), sz)) return JNI_FALSE;
    FILE* f = fopen(path.c_str(), "wb");
    if (!f) return JNI_FALSE;
    fwrite(buf.data(), 1, sz, f); fclose(f);
    return JNI_TRUE;
}

JNIEXPORT jboolean JNICALL Java_com_gustavo_kirbynightmare_Native_coreLoadState(JNIEnv* env, jobject, jstring jpath) {
    if (!g_lib) return JNI_FALSE;
    std::string path = str(env, jpath);
    FILE* f = fopen(path.c_str(), "rb");
    if (!f) return JNI_FALSE;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    if (n <= 0) { fclose(f); return JNI_FALSE; }
    std::vector<uint8_t> buf(n);
    size_t rd = fread(buf.data(), 1, n, f); fclose(f);
    if (rd != (size_t)n) return JNI_FALSE;
    return retro_unserialize(buf.data(), buf.size()) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL Java_com_gustavo_kirbynightmare_Native_coreStop(JNIEnv*, jobject) {
    if (!g_lib) return;
    retro_unload_game();
    retro_deinit();
    dlclose(g_lib);
    g_lib = nullptr;
    std::lock_guard<std::mutex> lk(g_mx);
    g_w = g_h = 0; g_frame.clear(); g_aud.clear(); g_btn = 0;
}

}
EOF

# ---------- Kotlin: Native ----------
cat > "$PKG_DIR/Native.kt" <<'EOF'
package com.gustavo.kirbynightmare

object Native {
    init { System.loadLibrary("bridge") }
    @JvmField var ready = false

    external fun coreStart(core: String, rom: String, sys: String, sram: String): Int
    external fun coreStep()
    external fun coreFrame(out: IntArray): Int
    external fun coreAudio(out: ShortArray): Int
    external fun coreButtons(mask: Int)
    external fun coreRate(): Double
    external fun coreSaveSram()
    external fun coreSaveState(path: String): Boolean
    external fun coreLoadState(path: String): Boolean
    external fun coreStop()
}
EOF

# ---------- Kotlin: Art (controles em pixel art pastel) ----------
cat > "$PKG_DIR/Art.kt" <<'EOF'
package com.gustavo.kirbynightmare

import android.content.Context
import android.graphics.*

object Art {
    private val cache = HashMap<String, Bitmap>()

    private fun custom(ctx: Context, name: String): Bitmap? = try {
        ctx.assets.open("ui/$name.png").use {
            val o = BitmapFactory.Options(); o.inScaled = false
            BitmapFactory.decodeStream(it, null, o)
        }
    } catch (e: Exception) { null }

    private fun dark(b: Bitmap): Bitmap {
        val o = Bitmap.createBitmap(b.width, b.height, Bitmap.Config.ARGB_8888)
        val p = Paint()
        p.colorFilter = ColorMatrixColorFilter(ColorMatrix().apply { setScale(.7f, .7f, .7f, 1f) })
        Canvas(o).drawBitmap(b, 0f, 0f, p)
        return o
    }

    private fun shade(c: Int) = Color.rgb(
        (Color.red(c) * .82f).toInt(), (Color.green(c) * .82f).toInt(), (Color.blue(c) * .82f).toInt())

    /** down: para o dpad é a máscara (cima1 baixo2 esq4 dir8); para os outros 0/1 */
    fun get(ctx: Context, id: String, down: Int): Bitmap {
        val key = "$id:$down"
        return cache.getOrPut(key) {
            val base = custom(ctx, id)
            if (base != null) {
                if (down == 0) base else (custom(ctx, id + "_p") ?: dark(base))
            } else make(id, down)
        }
    }

    private fun make(id: String, down: Int): Bitmap = when (id) {
        "a" -> round("A", 0xFFFFB3C7.toInt(), 0xFFB5517A.toInt(), 0xFF7A2E52.toInt(), down != 0)
        "b" -> round("B", 0xFFB5EAD7.toInt(), 0xFF4F9A7E.toInt(), 0xFF2E6B54.toInt(), down != 0)
        "l" -> pill(36, 20, "L", 13f, 0xFFD7C4F7.toInt(), 0xFF7C62B5.toInt(), 0xFF4B3A7A.toInt(), down != 0)
        "r" -> pill(36, 20, "R", 13f, 0xFFD7C4F7.toInt(), 0xFF7C62B5.toInt(), 0xFF4B3A7A.toInt(), down != 0)
        "select" -> pill(40, 20, "SELECT", 8f, 0xFFFFF1B0.toInt(), 0xFFB89B3E.toInt(), 0xFF7A6420.toInt(), down != 0)
        "start" -> pill(40, 20, "START", 8f, 0xFFFFF1B0.toInt(), 0xFFB89B3E.toInt(), 0xFF7A6420.toInt(), down != 0)
        "dpad" -> dpad(down)
        else -> gear(down != 0)
    }

    private fun newPaint() = Paint().apply { isAntiAlias = false; isFilterBitmap = false }

    private fun round(letter: String, fill: Int, out: Int, txt: Int, down: Boolean): Bitmap {
        val bm = Bitmap.createBitmap(24, 24, Bitmap.Config.ARGB_8888)
        val c = Canvas(bm); val p = newPaint()
        p.color = out; c.drawCircle(12f, 12f, 11.5f, p)
        p.color = if (down) shade(fill) else fill; c.drawCircle(12f, 12f, 9.5f, p)
        if (!down) { p.color = Color.WHITE; c.drawRect(7f, 6f, 11f, 8f, p); c.drawRect(6f, 8f, 8f, 10f, p) }
        p.color = txt; p.typeface = Typeface.DEFAULT_BOLD; p.textSize = 13f; p.textAlign = Paint.Align.CENTER
        c.drawText(letter, 12f, if (down) 17.5f else 16.5f, p)
        return bm
    }

    private fun pill(w: Int, h: Int, label: String, ts: Float, fill: Int, out: Int, txt: Int, down: Boolean): Bitmap {
        val bm = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val c = Canvas(bm); val p = newPaint()
        p.color = out; c.drawRoundRect(RectF(0f, 0f, w.toFloat(), h.toFloat()), h / 2f, h / 2f, p)
        p.color = if (down) shade(fill) else fill
        c.drawRoundRect(RectF(2f, 2f, w - 2f, h - 2f), h / 2f - 2f, h / 2f - 2f, p)
        if (!down) { p.color = Color.WHITE; c.drawRect(h / 2f, 3f, w - h / 2f, 5f, p) }
        p.color = txt; p.typeface = Typeface.DEFAULT_BOLD; p.textSize = ts; p.textAlign = Paint.Align.CENTER
        c.drawText(label, w / 2f, h / 2f + ts * 0.35f + (if (down) 1f else 0f), p)
        return bm
    }

    private fun dpad(d: Int): Bitmap {
        val bm = Bitmap.createBitmap(30, 30, Bitmap.Config.ARGB_8888)
        val c = Canvas(bm); val p = newPaint()
        val fill = 0xFFBFE3FF.toInt(); val out = 0xFF5A8FBF.toInt(); val ar = 0xFF3A6A94.toInt()
        p.color = out; c.drawRect(9f, 1f, 21f, 29f, p); c.drawRect(1f, 9f, 29f, 21f, p)
        fun arm(on: Boolean, l: Float, t: Float, r: Float, b: Float) {
            p.color = if (on) shade(fill) else fill; c.drawRect(l, t, r, b, p)
        }
        arm((d and 1) != 0, 10f, 2f, 20f, 11f)
        arm((d and 2) != 0, 10f, 19f, 20f, 28f)
        arm((d and 4) != 0, 2f, 10f, 11f, 20f)
        arm((d and 8) != 0, 19f, 10f, 28f, 20f)
        arm(false, 10f, 10f, 20f, 20f)
        p.color = ar
        fun tri(x1: Float, y1: Float, x2: Float, y2: Float, x3: Float, y3: Float) {
            val path = Path(); path.moveTo(x1, y1); path.lineTo(x2, y2); path.lineTo(x3, y3); path.close()
            c.drawPath(path, p)
        }
        tri(15f, 4f, 12f, 8f, 18f, 8f)
        tri(15f, 26f, 12f, 22f, 18f, 22f)
        tri(4f, 15f, 8f, 12f, 8f, 18f)
        tri(26f, 15f, 22f, 12f, 22f, 18f)
        return bm
    }

    private fun gear(down: Boolean): Bitmap {
        val bm = Bitmap.createBitmap(24, 24, Bitmap.Config.ARGB_8888)
        val c = Canvas(bm); val p = newPaint()
        val out = 0xFFBF7F4A.toInt(); val fill = 0xFFFFD9B8.toInt()
        p.color = out
        for (i in 0 until 8) { c.save(); c.rotate(i * 45f, 12f, 12f); c.drawRect(10f, 0f, 14f, 5f, p); c.restore() }
        c.drawCircle(12f, 12f, 8.5f, p)
        p.color = if (down) shade(fill) else fill; c.drawCircle(12f, 12f, 6.5f, p)
        p.color = out; c.drawCircle(12f, 12f, 2.5f, p)
        return bm
    }
}
EOF

# ---------- Kotlin: Launcher ----------
cat > "$PKG_DIR/MainActivity.kt" <<'EOF'
package com.gustavo.kirbynightmare

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Bundle
import android.view.Gravity
import android.view.ViewGroup
import android.widget.*
import java.io.File

class MainActivity : Activity() {
    private lateinit var status: TextView

    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
    private fun romFile() = File(filesDir, "rom.gba")

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        if (!romFile().exists()) {
            try { assets.open("rom.gba").use { i -> romFile().outputStream().use { o -> i.copyTo(o) } } } catch (e: Exception) {}
        }

        val capaId = resources.getIdentifier("capa", "drawable", packageName).takeIf { it != 0 }
            ?: resources.getIdentifier("ic_launcher", "drawable", packageName)

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            setPadding(dp(24), dp(16), dp(24), dp(16))
            background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(0xFFFFE3EC.toInt(), 0xFFDDEBFF.toInt()))
        }

        val img = ImageView(this).apply {
            setImageResource(capaId)
            scaleType = ImageView.ScaleType.FIT_CENTER
            layoutParams = LinearLayout.LayoutParams(0, dp(240), 1f)
        }

        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }

        val titulo = TextView(this).apply {
            text = "KIRBY"; textSize = 44f; typeface = Typeface.DEFAULT_BOLD
            setTextColor(0xFFE0708F.toInt()); gravity = Gravity.CENTER
            setShadowLayer(6f, 0f, 4f, 0xFFB5517A.toInt())
        }
        val sub = TextView(this).apply {
            text = "Nightmare in Dream Land"; textSize = 18f; typeface = Typeface.DEFAULT_BOLD
            setTextColor(0xFF7C62B5.toInt()); gravity = Gravity.CENTER
        }
        status = TextView(this).apply {
            textSize = 14f; setTextColor(0xFF5A6B80.toInt()); gravity = Gravity.CENTER
            setPadding(0, dp(10), 0, dp(14))
        }

        col.addView(titulo); col.addView(sub); col.addView(status)
        col.addView(botao("▶  JOGAR", 0xFFFFB3C7.toInt(), 0xFFB5517A.toInt()) {
            if (romFile().exists()) startActivity(Intent(this, GameActivity::class.java))
            else Toast.makeText(this, "Escolha a ROM primeiro", Toast.LENGTH_SHORT).show()
        })
        col.addView(botao("ESCOLHER ROM", 0xFFB5EAD7.toInt(), 0xFF4F9A7E.toInt()) {
            val i = Intent(Intent.ACTION_OPEN_DOCUMENT).apply { addCategory(Intent.CATEGORY_OPENABLE); type = "*/*" }
            startActivityForResult(i, 1)
        })

        root.addView(img); root.addView(col)
        setContentView(ScrollView(this).apply { isFillViewport = true; addView(root) })
    }

    override fun onResume() { super.onResume(); atualizar() }

    private fun atualizar() {
        val f = romFile()
        status.text = if (f.exists()) "ROM pronta  (" + (f.length() / 1024 / 1024) + " MB)"
        else "Nenhuma ROM — toque em ESCOLHER ROM"
    }

    private fun botao(txt: String, cor: Int, borda: Int, click: () -> Unit) = TextView(this).apply {
        text = txt; textSize = 20f; typeface = Typeface.DEFAULT_BOLD
        setTextColor(0xFF5A2A45.toInt()); gravity = Gravity.CENTER
        setPadding(dp(24), dp(14), dp(24), dp(14))
        background = GradientDrawable().apply { setColor(cor); cornerRadius = dp(28).toFloat(); setStroke(dp(3), borda) }
        layoutParams = LinearLayout.LayoutParams(dp(260), ViewGroup.LayoutParams.WRAP_CONTENT).apply { setMargins(0, dp(6), 0, dp(6)) }
        setOnClickListener { click() }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(req: Int, res: Int, data: Intent?) {
        super.onActivityResult(req, res, data)
        if (req == 1 && res == RESULT_OK) {
            val uri: Uri = data?.data ?: return
            try {
                contentResolver.openInputStream(uri)?.use { i -> romFile().outputStream().use { o -> i.copyTo(o) } }
                File(filesDir, "auto.state").delete(); File(filesDir, "rom.srm").delete()
                Toast.makeText(this, "ROM carregada!", Toast.LENGTH_SHORT).show()
            } catch (e: Exception) {
                Toast.makeText(this, "Erro ao copiar a ROM", Toast.LENGTH_LONG).show()
            }
            atualizar()
        }
    }
}
EOF

# ---------- Kotlin: GameActivity ----------
cat > "$PKG_DIR/GameActivity.kt" <<'EOF'
package com.gustavo.kirbynightmare

import android.app.Activity
import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.WindowManager

class GameActivity : Activity() {
    private lateinit var view: GameView

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (Build.VERSION.SDK_INT >= 28) {
            window.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
        view = GameView(this)
        setContentView(view)
    }

    @Suppress("DEPRECATION")
    override fun onWindowFocusChanged(f: Boolean) {
        super.onWindowFocusChanged(f)
        if (f) window.decorView.systemUiVisibility = (View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_FULLSCREEN
                or View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN)
    }

    @Suppress("DEPRECATION")
    override fun onBackPressed() { view.openMenu() }

    override fun onDestroy() {
        super.onDestroy()
        view.stopEmu()
        if (Native.ready) { try { Native.coreStop() } catch (t: Throwable) {}; Native.ready = false }
    }
}
EOF

# ---------- Kotlin: GameView (emulação, tela, HUD editável, configurações) ----------
cat > "$PKG_DIR/GameView.kt" <<'EOF'
package com.gustavo.kirbynightmare

import android.app.AlertDialog
import android.content.Context
import android.graphics.*
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.widget.Toast
import java.io.File

class GameView(private val act: GameActivity) : SurfaceView(act), SurfaceHolder.Callback {

    class Ctl(val id: String, val asp: Float, val dx: Float, val dy: Float, val ds: Float) {
        var x = dx; var y = dy; var s = ds
    }

    private val prefs = act.getSharedPreferences("hud", Context.MODE_PRIVATE)
    private val ctls = listOf(
        Ctl("dpad", 1f, .15f, .66f, .40f),
        Ctl("a", 1f, .93f, .58f, .20f),
        Ctl("b", 1f, .80f, .78f, .20f),
        Ctl("l", 1.8f, .10f, .12f, .15f),
        Ctl("r", 1.8f, .90f, .12f, .15f),
        Ctl("select", 2f, .40f, .92f, .09f),
        Ctl("start", 2f, .60f, .92f, .09f),
        Ctl("gear", 1f, .50f, .07f, .09f)
    )
    private val gear = ctls.first { it.id == "gear" }

    @Volatile private var fullScreen = prefs.getBoolean("full", true)
    @Volatile var paused = false
    @Volatile private var surfaceOk = false
    @Volatile private var mask = 0
    @Volatile private var pendSave = false
    @Volatile private var pendLoad = false
    @Volatile private var editing = false
    @Volatile private var sel = -1
    @Volatile private var runFlag = false
    private var offX = 0f
    private var offY = 0f
    private var emu: Thread? = null
    private val ui = Handler(Looper.getMainLooper())
    private val density = resources.displayMetrics.density
    private val gamePaint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val hudPaint = Paint().apply { isFilterBitmap = false; isAntiAlias = false; alpha = 215 }
    private val linePaint = Paint().apply { style = Paint.Style.STROKE; strokeWidth = 3f * density; color = 0xFFFFE066.toInt() }
    private val barPaint = Paint().apply { color = 0xCCFFFFFF.toInt() }
    private val txtPaint = Paint().apply { color = Color.BLACK; textSize = 20f * density; textAlign = Paint.Align.CENTER; isFakeBoldText = true; isAntiAlias = true }

    init {
        holder.addCallback(this)
        for (c in ctls) {
            c.x = prefs.getFloat(c.id + "_x", c.dx)
            c.y = prefs.getFloat(c.id + "_y", c.dy)
            c.s = prefs.getFloat(c.id + "_s", c.ds)
        }
    }

    // ---------- ciclo da superfície ----------
    override fun surfaceCreated(h: SurfaceHolder) { surfaceOk = true; startEmu() }
    override fun surfaceChanged(h: SurfaceHolder, f: Int, w: Int, hh: Int) {}
    override fun surfaceDestroyed(h: SurfaceHolder) { surfaceOk = false; stopEmu() }

    private fun startEmu() {
        if (emu != null) return
        runFlag = true
        emu = Thread { loop() }.also { it.start() }
    }

    fun stopEmu() {
        runFlag = false
        try { emu?.join() } catch (e: InterruptedException) {}
        emu = null
    }

    private fun toast(msg: String) = ui.post { Toast.makeText(act, msg, Toast.LENGTH_LONG).show() }

    // ---------- loop de emulação ----------
    private fun loop() {
        var track: AudioTrack? = null
        try {
            if (!Native.ready) {
                val core = File(act.applicationInfo.nativeLibraryDir, "libmgba_core.so").absolutePath
                val rom = File(act.filesDir, "rom.gba").absolutePath
                val sram = File(act.filesDir, "rom.srm").absolutePath
                val r = Native.coreStart(core, rom, act.filesDir.absolutePath, sram)
                if (r != 1) { toast("Falha ao iniciar o núcleo (código $r)"); ui.post { act.finish() }; return }
                Native.ready = true
                val st = File(act.filesDir, "auto.state")
                if (st.exists()) Native.coreLoadState(st.absolutePath)
            }

            val sr = Native.coreRate().toInt().coerceAtLeast(8000)
            try {
                val minBuf = AudioTrack.getMinBufferSize(sr, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
                track = AudioTrack.Builder()
                    .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_GAME)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                    .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(sr).setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build())
                    .setBufferSizeInBytes(minBuf * 2)
                    .setTransferMode(AudioTrack.MODE_STREAM).build()
                track.play()
            } catch (e: Exception) { track = null }

            val abuf = ShortArray(4096)
            val ibuf = IntArray(256 * 256)
            var bmp: Bitmap? = null
            var lastSave = System.currentTimeMillis()

            while (runFlag) {
                if (pendSave) {
                    pendSave = false
                    val ok = Native.coreSaveState(File(act.filesDir, "slot1.state").absolutePath)
                    toast(if (ok) "Estado salvo" else "Falha ao salvar o estado")
                }
                if (pendLoad) {
                    pendLoad = false
                    val f = File(act.filesDir, "slot1.state")
                    val ok = f.exists() && Native.coreLoadState(f.absolutePath)
                    toast(if (ok) "Estado carregado" else "Nenhum estado salvo")
                }
                if (paused) {
                    draw(bmp); Thread.sleep(33); continue
                }

                Native.coreButtons(if (editing) 0 else mask)
                Native.coreStep()

                val wh = Native.coreFrame(ibuf)
                val w = wh shr 16; val h = wh and 0xFFFF
                if (w > 0 && h > 0) {
                    if (bmp == null || bmp.width != w || bmp.height != h) bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                    bmp.setPixels(ibuf, 0, w, 0, 0, w, h)
                }
                draw(bmp)

                val n = Native.coreAudio(abuf)
                if (track != null && n > 0) track.write(abuf, 0, n) else Thread.sleep(16)

                val now = System.currentTimeMillis()
                if (now - lastSave > 5000) { Native.coreSaveSram(); lastSave = now }
            }
        } catch (t: Throwable) {
            toast("Erro: $t")
        } finally {
            try {
                if (Native.ready) {
                    Native.coreSaveSram()
                    Native.coreSaveState(File(act.filesDir, "auto.state").absolutePath)
                }
            } catch (t: Throwable) {}
            try { track?.stop(); track?.release() } catch (t: Throwable) {}
        }
    }

    // ---------- desenho ----------
    private fun draw(bmp: Bitmap?) {
        if (!surfaceOk) return
        val c = try { holder.lockCanvas() } catch (e: Exception) { null } ?: return
        try {
            c.drawColor(Color.BLACK)
            drawGame(c, bmp)
            drawHud(c)
        } finally {
            try { holder.unlockCanvasAndPost(c) } catch (e: Exception) {}
        }
    }

    private fun drawGame(c: Canvas, bmp: Bitmap?) {
        if (bmp == null) return
        val W = width.toFloat(); val H = height.toFloat()
        val dst = if (fullScreen) RectF(0f, 0f, W, H) else {
            val sc = minOf(W / bmp.width, H / bmp.height)
            val w = bmp.width * sc; val h = bmp.height * sc
            RectF((W - w) / 2, (H - h) / 2, (W + w) / 2, (H + h) / 2)
        }
        c.drawBitmap(bmp, null, dst, gamePaint)
    }

    private fun rect(c: Ctl): RectF {
        val m = minOf(width, height).toFloat()
        val h = c.s * m; val w = h * c.asp
        val cx = c.x * width; val cy = c.y * height
        return RectF(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2)
    }

    private fun bitOf(id: String) = when (id) {
        "a" -> 8; "b" -> 0; "l" -> 10; "r" -> 11; "select" -> 2; "start" -> 3; else -> -1
    }

    private fun drawHud(c: Canvas) {
        val m = mask
        for ((i, ct) in ctls.withIndex()) {
            val down = if (ct.id == "dpad") {
                ((m shr 4) and 1) or (((m shr 5) and 1) shl 1) or (((m shr 6) and 1) shl 2) or (((m shr 7) and 1) shl 3)
            } else {
                val b = bitOf(ct.id)
                if (b >= 0 && ((m shr b) and 1) == 1) 1 else 0
            }
            val r = rect(ct)
            c.drawBitmap(Art.get(act, ct.id, down), null, r, hudPaint)
            if (editing) {
                linePaint.strokeWidth = (if (i == sel) 5f else 2f) * density
                c.drawRect(r, linePaint)
            }
        }
        if (editing) {
            for (k in 0 until 4) {
                val r = barRect(k)
                c.drawRoundRect(r, 14f * density, 14f * density, barPaint)
                c.drawText(arrayOf("−", "+", "Padrão", "OK")[k], r.centerX(), r.centerY() + 7f * density, txtPaint)
            }
            c.drawText("Arraste para mover • toque para escolher • − / + muda o tamanho", width / 2f, 30f * density, txtPaint.apply { color = Color.WHITE })
            txtPaint.color = Color.BLACK
        }
    }

    private fun barRect(k: Int): RectF {
        val bw = 90f * density; val bh = 50f * density; val gap = 10f * density
        val total = 4 * bw + 3 * gap
        val left = (width - total) / 2 + k * (bw + gap)
        val top = height / 2f - bh / 2
        return RectF(left, top, left + bw, top + bh)
    }

    // ---------- toque ----------
    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (editing) return editTouch(e)
        val a = e.actionMasked
        if (a == MotionEvent.ACTION_DOWN || a == MotionEvent.ACTION_POINTER_DOWN) {
            val i = e.actionIndex
            if (rect(gear).contains(e.getX(i), e.getY(i))) { mask = 0; openMenu(); return true }
        }
        var m = 0
        if (a != MotionEvent.ACTION_UP && a != MotionEvent.ACTION_CANCEL) {
            for (i in 0 until e.pointerCount) {
                if (a == MotionEvent.ACTION_POINTER_UP && i == e.actionIndex) continue
                m = m or hit(e.getX(i), e.getY(i))
            }
        }
        mask = m
        return true
    }

    private fun hit(x: Float, y: Float): Int {
        var m = 0
        for (c in ctls) {
            if (c.id == "gear") continue
            val r = rect(c)
            val g = r.width() * 0.08f
            val inf = RectF(r); inf.inset(-g, -g)
            if (!inf.contains(x, y)) continue
            if (c.id == "dpad") {
                val hx = (x - r.centerX()) / (r.width() / 2)
                val hy = (y - r.centerY()) / (r.height() / 2)
                val t = 0.28f
                if (hx < -t) m = m or (1 shl 6)
                if (hx > t) m = m or (1 shl 7)
                if (hy < -t) m = m or (1 shl 4)
                if (hy > t) m = m or (1 shl 5)
            } else {
                m = m or (1 shl bitOf(c.id))
            }
        }
        return m
    }

    private fun editTouch(e: MotionEvent): Boolean {
        val x = e.x; val y = e.y
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                for (k in 0 until 4) {
                    if (barRect(k).contains(x, y)) {
                        val s = sel
                        when (k) {
                            0 -> if (s >= 0) ctls[s].s = (ctls[s].s * 0.92f).coerceAtLeast(0.04f)
                            1 -> if (s >= 0) ctls[s].s = (ctls[s].s * 1.08f).coerceAtMost(0.7f)
                            2 -> for (c in ctls) { c.x = c.dx; c.y = c.dy; c.s = c.ds }
                            3 -> { saveHud(); editing = false; sel = -1 }
                        }
                        return true
                    }
                }
                sel = -1
                for (i in ctls.indices.reversed()) {
                    if (rect(ctls[i]).contains(x, y)) {
                        sel = i
                        offX = x - ctls[i].x * width
                        offY = y - ctls[i].y * height
                        break
                    }
                }
            }
            MotionEvent.ACTION_MOVE -> {
                val s = sel
                if (s >= 0) {
                    ctls[s].x = ((x - offX) / width).coerceIn(0.02f, 0.98f)
                    ctls[s].y = ((y - offY) / height).coerceIn(0.02f, 0.98f)
                }
            }
        }
        return true
    }

    private fun saveHud() {
        val ed = prefs.edit()
        for (c in ctls) { ed.putFloat(c.id + "_x", c.x); ed.putFloat(c.id + "_y", c.y); ed.putFloat(c.id + "_s", c.s) }
        ed.apply()
    }

    // ---------- configurações (engrenagem) ----------
    fun openMenu() {
        if (editing) return
        paused = true; mask = 0
        val items = arrayOf(
            "Tela: " + (if (fullScreen) "cheia (esticada)" else "como está (proporção original)") + " — trocar",
            "Editar HUD (mover e redimensionar)",
            "Salvar estado",
            "Carregar estado",
            "Continuar",
            "Sair do jogo"
        )
        AlertDialog.Builder(act)
            .setTitle("Configurações")
            .setItems(items) { _, w ->
                when (w) {
                    0 -> { fullScreen = !fullScreen; prefs.edit().putBoolean("full", fullScreen).apply() }
                    1 -> { sel = -1; editing = true }
                    2 -> pendSave = true
                    3 -> pendLoad = true
                    5 -> act.finish()
                }
            }
            .setOnDismissListener { paused = false }
            .show()
    }
}
EOF

echo ">> Projeto gerado. Rode: gradle assembleDebug"
