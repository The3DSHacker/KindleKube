#!/usr/bin/env bash
# =============================================================================
# KindleKube build script  -  ClassiCube for jailbroken Kindles (e-ink, software renderer)
#
# Run on a Linux machine (or GitHub Actions), NOT on the Kindle. It will:
#   1. take ClassiCube source (ClassiCube-master.zip next to this script, else git clone)
#   2. add the Kindle backend (src/Window_KindleFB.c, embedded below)
#   3. build FBInk (e-ink library) and ClassiCube with koxtoolchain
#   4. package a Kindle scriptlet + game folder -> kindlekube-build/dist/KindleKube.zip
#
# Usage:   ARCH=hf ./kindlekube.sh
#   ARCH=hf   arm-kindlehf-linux-gnueabihf   (modern firmware, e.g. Kindle 11th gen C2V2L3)
#   ARCH=pw2  arm-kindlepw2-linux-gnueabi
#   ARCH=k5   arm-kindle5-linux-gnueabi
#   ARCH=k2   arm-kindle-linux-gnueabi
#   GFX=SOFTMIN   optional: much faster renderer, rougher picture (default SOFTGPU)
#   TCDIR     koxtoolchain install dir (default ~/x-tools)
#
# What was verified: the whole game compiles and links with this backend on a PC and
# renders/dithers frames correctly against a stand-in for FBInk (see notes in the chat).
# NOT verified: the real FBInk calls, the e-ink output, and the touch device on a real
# Kindle. Marked FBINK-API below if a signature differs in your FBInk revision.
# =============================================================================
set -euo pipefail

ARCH="${ARCH:-hf}"
GFX="${GFX:-SOFTGPU}"   # SOFTGPU = best looking, SOFTMIN = much faster but rough, SOFTFP = fixed-point
case "$GFX" in SOFTGPU|SOFTMIN|SOFTFP) ;; *) echo "GFX must be SOFTGPU, SOFTMIN or SOFTFP"; exit 1 ;; esac
TCDIR="${TCDIR:-$HOME/x-tools}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${WORK:-$PWD/kindlekube-build}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"

case "$ARCH" in
  hf)  TRIPLET=arm-kindlehf-linux-gnueabihf; CPU_DEF="-march=armv7-a -mtune=cortex-a9 -mfpu=neon -mfloat-abi=hard" ;;
  pw2) TRIPLET=arm-kindlepw2-linux-gnueabi;  CPU_DEF="-march=armv7-a -mtune=cortex-a9 -mfpu=neon -mfloat-abi=softfp" ;;
  k5)  TRIPLET=arm-kindle5-linux-gnueabi;    CPU_DEF="-march=armv7-a -mtune=cortex-a8 -mfpu=neon -mfloat-abi=softfp" ;;
  k2)  TRIPLET=arm-kindle-linux-gnueabi;     CPU_DEF="-march=armv6j -mtune=arm1136j-s -mfpu=vfp -mfloat-abi=softfp" ;;
  *) echo "Unknown ARCH=$ARCH (use hf|pw2|k5|k2)"; exit 1 ;;
esac

# These can be overridden from the environment (e.g. to build with another compiler)
CC="${CC:-$TCDIR/$TRIPLET/bin/$TRIPLET-gcc}"
STRIP="${STRIP:-$TCDIR/$TRIPLET/bin/$TRIPLET-strip}"
CPU="${CPU-$CPU_DEF}"
[ -x "$CC" ] || command -v "$CC" >/dev/null || { echo "Missing compiler: $CC"; echo "Build koxtoolchain first (./gen-tc.sh kindlehf)."; exit 1; }
command -v unzip >/dev/null || command -v git >/dev/null || { echo "Need unzip or git"; exit 1; }

mkdir -p "$WORK"; cd "$WORK"

# ---- 1. ClassiCube source ---------------------------------------------------
if [ ! -d ClassiCube ]; then
  if   [ -f "$HERE/ClassiCube-master.zip" ]; then
    echo ">> using $HERE/ClassiCube-master.zip"
    unzip -q "$HERE/ClassiCube-master.zip"
    mv ClassiCube-master ClassiCube
  else
    echo ">> cloning ClassiCube (no ClassiCube-master.zip next to the script)"
    git clone --depth 1 https://github.com/ClassiCube/ClassiCube.git
  fi
fi

# ---- 2. FBInk (handles every Kindle's e-ink refresh quirks) -----------------
if [ -z "${FBLIB:-}" ]; then
  [ -d FBInk ] || git clone --depth 1 --recurse-submodules --shallow-submodules https://github.com/NiLuJe/FBInk.git
  echo ">> building FBInk"
  ( export PATH="$(dirname "$CC"):$PATH"
    make -C FBInk -j"$JOBS" staticlib KINDLE=1 CROSS_TC="$TRIPLET" > fbink-build.log 2>&1 ) \
    || { echo "FBInk build failed, last lines of fbink-build.log:"; tail -n 25 fbink-build.log; exit 1; }
  FBLIB="$(find "$PWD/FBInk" -name 'libfbink.a' | head -n1)"
  FBINK_INC="$PWD/FBInk"
fi
[ -n "$FBLIB" ] && [ -n "${FBINK_INC:-}" ] || { echo "libfbink.a / fbink.h not found"; exit 1; }

cd ClassiCube

# ---- 3. register the backend + add the source file --------------------------
if ! grep -q CC_WIN_BACKEND_KINDLE src/Core.h; then
  perl -0pi -e 's/(#define CC_WIN_BACKEND_WIN32CE\s+9\r?\n)/$1#define CC_WIN_BACKEND_KINDLE   10\n/' src/Core.h
fi
grep -q CC_WIN_BACKEND_KINDLE src/Core.h || { echo "Could not patch src/Core.h (ClassiCube layout changed?)"; exit 1; }
[ -f src/Graphics_SoftGPU.c ] || { echo "ClassiCube is missing Graphics_SoftGPU.c; use the zip you gave me."; exit 1; }

cat > src/Window_KindleFB.c <<'KK_EOF'
#include "Core.h"
#if CC_WIN_BACKEND == CC_WIN_BACKEND_KINDLE
/* KindleKube window backend.
 *   Output: software framebuffer -> grayscale + ordered dither -> FBInk -> e-ink panel
 *   Input : evdev touchscreen -> ClassiCube's built-in touch UI (CC_BUILD_TOUCH)
 *
 * Runtime tuning via environment variables (set them in launch.sh):
 *   KK_DIV=2         render at 1/N of the panel resolution (bigger = faster, blurrier)
 *   KK_LANDSCAPE=1   0 = portrait, 1 or 2 = rotate the game 90 degrees (1 = top of game at panel's right edge, 2 = left edge)
 *   KK_WFM=A2        e-ink waveform: A2 / DU (2 shades, fast), GL16 / GC16 / REAGL (16 shades, slower)
 *   KK_MIN_MS=120    minimum milliseconds between screen updates
 *   KK_FULL_EVERY=200  flash a full-screen refresh every N updates (clears ghosting, 0 = never)
 *   KK_UISCALE=150   UI scale in percent
 *   KK_TOUCH_DEV=    force a touch device path (default: auto-detect /dev/input/event*)
 *   KK_SWAPXY / KK_FLIPX / KK_FLIPY   fix rotated/mirrored touch axes
 *   KK_W / KK_H      override detected panel size
 */
#include "_WindowBase.h"
#include "String_.h"
#include "Funcs.h"
#include "Bitmap.h"
#include "Options.h"
#include "Errors.h"
#include "Utils.h"
#include "Gui.h"
#include "VirtualKeyboard.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include <sys/ioctl.h>
#include <linux/input.h>
#include <fbink.h>

/*########################################################################################################################*
*---------------------------------------------------------Settings--------------------------------------------------------*
*#########################################################################################################################*/
static int EnvInt(const char* name, int def) {
	const char* v = getenv(name);
	return (v && *v) ? atoi(v) : def;
}
static int EnvSet(const char* name) { return getenv(name) != NULL; }

static int fbfd = -1;
static int scr_w, scr_h;           /* physical panel size  */
static int render_div = 2;         /* panel pixels per game pixel */
static int landscape;
static int dither_levels = 2;
static int min_ms = 120, full_every = 200;
static FBInkConfig fbcfg;

static volatile int pendingClose;
static void sig_handler(int sig) { pendingClose = 1; }

static long NowMs(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (long)(t.tv_sec * 1000L + t.tv_nsec / 1000000L);
}


/*########################################################################################################################*
*-----------------------------------------------------E-ink presentation--------------------------------------------------*
*#########################################################################################################################*/
static cc_uint8 bayer[64];
static cc_uint8 lut_base[256], lut_thr[256], lut_out[24];
static cc_uint8 *lg, *lgprev, *tile;     /* gray planes at GAME resolution + output tile */
static int lg_w, lg_h, tile_cap;
static int *map_col, *map_row;
static cc_bool have_prev;
static int sends;
static long last_send;

static void InitBayer(void) {
	int x, y;
	for (y = 0; y < 8; y++)
	{
		for (x = 0; x < 8; x++)
		{
			int a = x ^ y, b = y;
			bayer[y * 8 + x] = (cc_uint8)(((a & 1) << 5) | ((b & 1) << 4) | ((a & 2) << 2) | ((b & 2) << 1) | ((a & 4) >> 1) | ((b & 4) >> 2));
		}
	}
}

/* Per-gray-level tables so the per-panel-pixel work is just lookups */
static void InitLuts(void) {
	int g, lv = dither_levels - 1;
	for (g = 0; g < 256; g++)
	{
		int scaled = g * lv;
		lut_base[g] = (cc_uint8)(scaled / 255);
		lut_thr[g]  = (cc_uint8)(((scaled % 255) * 64) / 255);
	}
	for (g = 0; g < 24; g++) lut_out[g] = (cc_uint8)(g >= lv ? 255 : g * 255 / lv);
}

static int ParseWfm(const char* s) {
	if (!strcmp(s, "DU"))    { dither_levels = 2;  return WFM_DU;    }
	if (!strcmp(s, "GL16"))  { dither_levels = 16; return WFM_GL16;  }
	if (!strcmp(s, "GC16"))  { dither_levels = 16; return WFM_GC16;  }
	if (!strcmp(s, "REAGL")) { dither_levels = 16; return WFM_REAGL; }
	dither_levels = 2;
	return WFM_A2;
}

static void Eink_Open(void) {
	FBInkState st;
	const char* wfm = getenv("KK_WFM");
	int i, n;

	fbfd = fbink_open();
	if (fbfd < 0) { fprintf(stderr, "KindleKube: fbink_open failed\n"); exit(1); }

	memset(&fbcfg, 0, sizeof(fbcfg));
	fbcfg.is_quiet = true;
	if (fbink_init(fbfd, &fbcfg) < 0) { fprintf(stderr, "KindleKube: fbink_init failed\n"); exit(1); }

	memset(&st, 0, sizeof(st));
	fbink_get_state(&fbcfg, &st);
	scr_w = EnvSet("KK_W") ? EnvInt("KK_W", 0) : (int)st.screen_width;
	scr_h = EnvSet("KK_H") ? EnvInt("KK_H", 0) : (int)st.screen_height;
	if (scr_w <= 0 || scr_h <= 0) { fprintf(stderr, "KindleKube: bad panel size\n"); exit(1); }

	fbcfg.wfm_mode    = ParseWfm(wfm ? wfm : "A2");
	fbcfg.is_flashing = false;
	fbink_cls(fbfd, &fbcfg, NULL, false);

	InitBayer();
	InitLuts();

	/* panel pixel -> game pixel lookup tables (depend on orientation) */
	n = scr_w > scr_h ? scr_w : scr_h;
	map_col = (int*)malloc(sizeof(int) * n);
	map_row = (int*)malloc(sizeof(int) * n);
	if (!map_col || !map_row) { fprintf(stderr, "KindleKube: out of memory\n"); exit(1); }
	for (i = 0; i < scr_w; i++) map_col[i] = (landscape == 1) ? (scr_w - 1 - i) / render_div : i / render_div;
	for (i = 0; i < scr_h; i++) map_row[i] = (landscape == 2) ? (scr_h - 1 - i) / render_div : i / render_div;
}

static void Eink_FullRefresh(void) {
	FBInkConfig c = fbcfg;
	c.wfm_mode    = WFM_GC16;
	c.is_flashing = true;
	fbink_refresh(fbfd, 0, 0, 0, 0, &c);
}

/* panel coordinates -> game coordinates (used for touch) */
static void Eink_ToLogical(int px, int py, int* lx, int* ly) {
	if (landscape == 1)      { *lx = py / render_div;                *ly = (scr_w - 1 - px) / render_div; }
	else if (landscape == 2) { *lx = (scr_h - 1 - py) / render_div;  *ly = px / render_div; }
	else                     { *lx = px / render_div;                *ly = py / render_div; }
}

/* Converts the game's frame to gray, finds what changed, dithers + upscales ONLY that
 * region to the panel and sends it. Cost depends on how much changed, not on panel size. */
static void Eink_Present(struct Bitmap* bmp) {
	int lw = bmp->width, lh = bmp->height;
	int x, y, px, py, d = render_div;
	int lx0 = lw, lx1 = -1, ly0 = lh, ly1 = -1;
	int px0, px1, py0, py1, w, h;

	if (lw != lg_w || lh != lg_h) {
		free(lg); free(lgprev);
		lg     = (cc_uint8*)malloc((size_t)lw * lh);
		lgprev = (cc_uint8*)malloc((size_t)lw * lh);
		if (!lg || !lgprev) { fprintf(stderr, "KindleKube: out of memory\n"); exit(1); }
		lg_w = lw; lg_h = lh; have_prev = false;
	}

	/* 1. gray plane at game resolution */
	for (y = 0; y < lh; y++)
	{
		const BitmapCol* src = bmp->scan0 + (size_t)y * lw;
		cc_uint8* dst = lg + (size_t)y * lw;
		for (x = 0; x < lw; x++)
		{
			BitmapCol c = src[x];
			dst[x] = (cc_uint8)((BitmapCol_R(c) * 77 + BitmapCol_G(c) * 151 + BitmapCol_B(c) * 28) >> 8);
		}
	}

	/* 2. what changed since the last update we sent? */
	if (!have_prev) {
		lx0 = 0; ly0 = 0; lx1 = lw - 1; ly1 = lh - 1;
		px0 = 0; py0 = 0; px1 = scr_w - 1; py1 = scr_h - 1;   /* first frame: whole panel */
	} else {
		for (y = 0; y < lh; y++)
		{
			const cc_uint8* a = lg     + (size_t)y * lw;
			const cc_uint8* b = lgprev + (size_t)y * lw;
			if (!memcmp(a, b, lw)) continue;

			if (y < ly0) ly0 = y;
			ly1 = y;
			for (x = 0; x < lx0 && a[x] == b[x]; x++) { }
			if (x < lx0) lx0 = x;
			for (x = lw - 1; x > lx1 && a[x] == b[x]; x--) { }
			if (x > lx1) lx1 = x;
		}
		if (ly1 < 0) return; /* nothing changed: no work, no screen update */

		/* game-pixel rectangle -> panel-pixel rectangle */
		if (landscape == 1) {
			py0 = lx0 * d;              py1 = (lx1 + 1) * d - 1;
			px0 = scr_w - (ly1 + 1) * d; px1 = scr_w - 1 - ly0 * d;
		} else if (landscape == 2) {
			py0 = scr_h - (lx1 + 1) * d; py1 = scr_h - 1 - lx0 * d;
			px0 = ly0 * d;              px1 = (ly1 + 1) * d - 1;
		} else {
			px0 = lx0 * d; px1 = (lx1 + 1) * d - 1;
			py0 = ly0 * d; py1 = (ly1 + 1) * d - 1;
		}
		if (px0 < 0) px0 = 0;
		if (py0 < 0) py0 = 0;
		if (px1 >= scr_w) px1 = scr_w - 1;
		if (py1 >= scr_h) py1 = scr_h - 1;
	}
	if (px1 < px0 || py1 < py0) return;

	for (y = ly0; y <= ly1; y++) memcpy(lgprev + (size_t)y * lw + lx0, lg + (size_t)y * lw + lx0, lx1 - lx0 + 1);
	have_prev = true;

	/* 3. dither + upscale just that region straight into the output tile */
	w = px1 - px0 + 1;
	h = py1 - py0 + 1;
	if (w * h > tile_cap) {
		tile_cap = w * h;
		tile = (cc_uint8*)realloc(tile, tile_cap);
		if (!tile) { fprintf(stderr, "KindleKube: out of memory\n"); exit(1); }
	}

	for (py = py0; py <= py1; py++)
	{
		cc_uint8* out = tile + (size_t)(py - py0) * w;
		const cc_uint8* brow = bayer + (py & 7) * 8;

		for (px = px0; px <= px1; px++)
		{
			int lx = landscape ? map_row[py] : map_col[px];
			int ly = landscape ? map_col[px] : map_row[py];
			int g;
			if (lx >= lw || ly >= lh) { out[px - px0] = 255; continue; }
			g = lg[(size_t)ly * lw + lx];
			out[px - px0] = lut_out[lut_base[g] + (lut_thr[g] > brow[px & 7])];
		}
	}

	fbink_print_raw_data(fbfd, tile, w, h, (size_t)w * h, (short)px0, (short)py0, &fbcfg);
	if (full_every > 0 && ++sends >= full_every) { Eink_FullRefresh(); sends = 0; }
}


/*########################################################################################################################*
*------------------------------------------------------Window common------------------------------------------------------*
*#########################################################################################################################*/
void Window_PreInit(void) {
	DisplayInfo.CursorVisible = true;
}

static void UpdateLogicalSize(void) {
	int lw = (landscape ? scr_h : scr_w) / render_div;
	int lh = (landscape ? scr_w : scr_h) / render_div;

	DisplayInfo.Width  = lw;
	DisplayInfo.Height = lh;
	Window_Main.Width  = lw;
	Window_Main.Height = lh;
}

void Window_Init(void) {
	float uiscale;

	render_div = EnvInt("KK_DIV", 2);
	if (render_div < 1) render_div = 1;
	landscape  = EnvInt("KK_LANDSCAPE", 1);
	min_ms     = EnvInt("KK_MIN_MS", 120);
	full_every = EnvInt("KK_FULL_EVERY", 200);
	uiscale    = EnvInt("KK_UISCALE", 150) / 100.0f;

	Eink_Open();
	UpdateLogicalSize();

	DisplayInfo.Depth  = 32;
	DisplayInfo.ScaleX = uiscale;
	DisplayInfo.ScaleY = uiscale;

	Window_Main.Focused      = true;
	Window_Main.Exists       = true;
	Window_Main.UIScaleX     = DEFAULT_UI_SCALE_X;
	Window_Main.UIScaleY     = DEFAULT_UI_SCALE_Y;
	Window_Main.SoftKeyboard = SOFT_KEYBOARD_VIRTUAL;

	Input.Sources = INPUT_SOURCE_NORMAL;
	Input_SetTouchMode(true);
	Gui_SetTouchUI(true);

	signal(SIGTERM, sig_handler);
	signal(SIGINT,  sig_handler);
	Platform_Flags |= PLAT_FLAG_SINGLE_PROCESS;
}

void Window_Free(void) {
	if (fbfd < 0) return;
	Eink_FullRefresh();
	fbink_close(fbfd);
	fbfd = -1;
}

static void DoCreateWindow(int width, int height) {
	UpdateLogicalSize();
	Window_Main.Exists   = true;
	Window_Main.Focused  = true;
	Window_Main.UIScaleX = DEFAULT_UI_SCALE_X;
	Window_Main.UIScaleY = DEFAULT_UI_SCALE_Y;
}
void Window_Create2D(int width, int height) { DoCreateWindow(width, height); }
void Window_Create3D(int width, int height) { DoCreateWindow(width, height); }
void Window_Destroy(void) { }

void Window_SetTitle(const cc_string* title) { }
void Clipboard_GetText(cc_string* value)     { }
void Clipboard_SetText(const cc_string* value) { }

int Window_GetWindowState(void) { return WINDOW_STATE_FULLSCREEN; }
cc_result Window_EnterFullscreen(void) { return 0; }
cc_result Window_ExitFullscreen(void)  { return 0; }
int Window_IsObscured(void) { return 0; }

void Window_Show(void) { }
void Window_SetSize(int width, int height) { }
void Window_RequestClose(void) { pendingClose = 1; }

void Gamepads_PreInit(void) { }
void Gamepads_Init(void)    { }
void Gamepads_Process(float delta) { }

static void Cursor_GetRawPos(int* x, int* y) { *x = 0; *y = 0; }
void Cursor_SetPosition(int x, int y) { }
static void Cursor_DoSetVisible(cc_bool visible) { }

static void ShowDialogCore(const char* title, const char* msg) {
	Platform_LogConst(title);
	Platform_LogConst(msg);
}

cc_result Window_OpenFileDialog(const struct OpenFileDialogArgs* args) { return ERR_NOT_SUPPORTED; }
cc_result Window_SaveFileDialog(const struct SaveFileDialogArgs* args) { return ERR_NOT_SUPPORTED; }

void Window_EnableRawMouse(void)  { Input.RawMode = true;  }
void Window_UpdateRawMouse(void)  { }
void Window_DisableRawMouse(void) { Input.RawMode = false; }

void OnscreenKeyboard_Open(struct OpenKeyboardArgs* args) { VirtualKeyboard_Open(args); }
void OnscreenKeyboard_SetText(const cc_string* text)      { VirtualKeyboard_SetText(text); }
void OnscreenKeyboard_Close(void)                         { VirtualKeyboard_Close(); }


/*########################################################################################################################*
*---------------------------------------------------------Framebuffer-----------------------------------------------------*
*#########################################################################################################################*/
void Window_AllocFramebuffer(struct Bitmap* bmp, int width, int height) {
	bmp->scan0  = (BitmapCol*)Mem_Alloc(width * height, BITMAPCOLOR_SIZE, "window pixels");
	bmp->width  = width;
	bmp->height = height;
}

void Window_FreeFramebuffer(struct Bitmap* bmp) {
	Mem_Free(bmp->scan0);
	bmp->scan0 = NULL;
}

void Window_DrawFramebuffer(Rect2D r, struct Bitmap* bmp) {
	long now = NowMs();
	if (now - last_send < min_ms) return; /* e-ink can't keep up; skip this frame */

	Eink_Present(bmp);
	last_send = NowMs();
}


/*########################################################################################################################*
*-----------------------------------------------------------Touch---------------------------------------------------------*
*#########################################################################################################################*/
#define MAX_SLOTS 10
enum { TS_NONE, TS_DOWN, TS_HELD, TS_UP };

struct Slot { int state, x, y, moved, lx, ly; };
static struct Slot slots[MAX_SLOTS];
static int tfd = -1, cur_slot;
static int abs_min_x, abs_max_x = 1, abs_min_y, abs_max_y = 1;
static int swapxy, flipx, flipy, touch_tried;

#define BITS_LONG (8 * sizeof(long))
static int TestBit(const unsigned long* bits, int bit) {
	return (bits[bit / BITS_LONG] >> (bit % BITS_LONG)) & 1;
}

static void Touch_Open(void) {
	char path[64];
	const char* forced = getenv("KK_TOUCH_DEV");
	int i;

	touch_tried = 1;
	swapxy = EnvSet("KK_SWAPXY");
	flipx  = EnvSet("KK_FLIPX");
	flipy  = EnvSet("KK_FLIPY");

	for (i = 0; i < 12 && tfd < 0; i++)
	{
		unsigned long bits[(ABS_MAX + BITS_LONG) / BITS_LONG + 1];
		struct input_absinfo ai;
		int fd, mt, st;

		if (forced && *forced) snprintf(path, sizeof(path), "%s", forced);
		else                   snprintf(path, sizeof(path), "/dev/input/event%d", i);

		fd = open(path, O_RDONLY | O_NONBLOCK);
		if (fd < 0) { if (forced && *forced) break; continue; }

		memset(bits, 0, sizeof(bits));
		ioctl(fd, EVIOCGBIT(EV_ABS, sizeof(bits)), bits);
		mt = TestBit(bits, ABS_MT_POSITION_X);
		st = TestBit(bits, ABS_X);

		if (mt || st) {
			int ax = mt ? ABS_MT_POSITION_X : ABS_X;
			int ay = mt ? ABS_MT_POSITION_Y : ABS_Y;
			if (ioctl(fd, EVIOCGABS(ax), &ai) == 0) { abs_min_x = ai.minimum; abs_max_x = ai.maximum > ai.minimum ? ai.maximum : ai.minimum + 1; }
			if (ioctl(fd, EVIOCGABS(ay), &ai) == 0) { abs_min_y = ai.minimum; abs_max_y = ai.maximum > ai.minimum ? ai.maximum : ai.minimum + 1; }
			tfd = fd;
			fprintf(stderr, "KindleKube: touch device %s (x %d..%d, y %d..%d)\n", path, abs_min_x, abs_max_x, abs_min_y, abs_max_y);
		} else {
			close(fd);
		}
	}
	if (tfd < 0) fprintf(stderr, "KindleKube: no touch device found (set KK_TOUCH_DEV)\n");
}

static void Touch_SetAxis(int slot, int code, int value) {
	int isx = (code == ABS_MT_POSITION_X || code == ABS_X);
	struct Slot* s = &slots[slot];
	int px, py, lx, ly;

	if (swapxy) isx = !isx;
	if (isx) {
		px = (int)((long)(value - abs_min_x) * scr_w / (abs_max_x - abs_min_x + 1));
		if (flipx) px = scr_w - 1 - px;
		s->x = px;
	} else {
		py = (int)((long)(value - abs_min_y) * scr_h / (abs_max_y - abs_min_y + 1));
		if (flipy) py = scr_h - 1 - py;
		s->y = py;
	}
	Eink_ToLogical(s->x, s->y, &lx, &ly);
	s->lx = lx; s->ly = ly;
	if (s->state == TS_HELD) s->moved = 1;
}

static void Touch_Flush(void) {
	int i;
	for (i = 0; i < MAX_SLOTS; i++)
	{
		struct Slot* s = &slots[i];
		switch (s->state)
		{
		case TS_DOWN:
			Input_AddTouch(i, s->lx, s->ly);
			s->state = TS_HELD; s->moved = 0;
			break;
		case TS_HELD:
			if (s->moved) { Input_UpdateTouch(i, s->lx, s->ly); s->moved = 0; }
			break;
		case TS_UP:
			Input_RemoveTouch(i, s->lx, s->ly);
			s->state = TS_NONE;
			break;
		}
	}
}

static void Touch_Process(void) {
	struct input_event ev;
	if (!touch_tried) Touch_Open();
	if (tfd < 0) return;

	while (read(tfd, &ev, sizeof(ev)) == (ssize_t)sizeof(ev))
	{
		if (ev.type == EV_ABS) {
			if (ev.code == ABS_MT_SLOT) {
				if (ev.value >= 0 && ev.value < MAX_SLOTS) cur_slot = ev.value;
			} else if (ev.code == ABS_MT_TRACKING_ID) {
				if (ev.value < 0) { if (slots[cur_slot].state != TS_NONE) slots[cur_slot].state = TS_UP; }
				else              { slots[cur_slot].state = TS_DOWN; }
			} else if (ev.code == ABS_MT_POSITION_X || ev.code == ABS_MT_POSITION_Y || ev.code == ABS_X || ev.code == ABS_Y) {
				Touch_SetAxis(cur_slot, ev.code, ev.value);
			}
		} else if (ev.type == EV_KEY && ev.code == BTN_TOUCH) {
			/* single-touch panels */
			cur_slot = 0;
			if (ev.value) slots[0].state = TS_DOWN;
			else if (slots[0].state != TS_NONE) slots[0].state = TS_UP;
		} else if (ev.type == EV_SYN && ev.code == SYN_REPORT) {
			Touch_Flush();
		}
	}
}

void Window_ProcessEvents(float delta) {
	if (pendingClose) {
		pendingClose = 0;
		Window_Main.Exists = false;
		Event_RaiseVoid(&WindowEvents.Closing);
		return;
	}
	Touch_Process();
}
#endif
KK_EOF

# ---- 4. compile -------------------------------------------------------------
echo ">> compiling ClassiCube ($JOBS jobs)"
mkdir -p ../obj
export CC CPU FBINK_INC
export CFLAGS="$CPU -O2 -pipe -fno-math-errno -fvisibility=hidden -ffunction-sections -fdata-sections \
  -DCC_WIN_BACKEND=CC_WIN_BACKEND_KINDLE -DCC_GFX_BACKEND=CC_GFX_BACKEND_$GFX \
  -DCC_AUD_BACKEND=CC_AUD_BACKEND_NULL -DCC_BUILD_TOUCH -Isrc -Ithird_party -I$FBINK_INC"
printf '%s\n' src/*.c third_party/bearssl/*.c | xargs -P "$JOBS" -I{} bash -c \
  'f="{}"; o="../obj/$(echo "$f" | tr / _).o"; $CC $CFLAGS -c "$f" -o "$o" || { echo "FAILED: $f"; exit 255; }'

echo ">> linking"
$CC $CPU ../obj/*.o "$FBLIB" -o ../KindleKube -lm -lpthread -ldl -lrt -Wl,--gc-sections
"$STRIP" ../KindleKube 2>/dev/null || true
cd ..

# ---- 5. package the KUAL extension -------------------------------------------
PKG=dist/pkg
D=$PKG/KindleKube
rm -rf dist; mkdir -p "$D/texpacks" "$PKG/documents"
cp KindleKube "$D/KindleKube"

# Texture pack: plain-HTTP download that the game saves as texpacks/classicube.zip
if command -v curl >/dev/null; then
  curl -fsSL -o "$D/texpacks/classicube.zip" http://static.classicube.net/default.zip \
    || echo "!! could not download textures; put a texture pack at KindleKube/texpacks/classicube.zip yourself"
fi

# Defaults tuned for a slow CPU + e-ink (names verified against src/Options.h)
cat > "$D/options.txt" <<'OPT'
viewdist=32
fpslimit=Limit30FPS
gfx-smoothlighting=false
gfx-mipmaps=false
viewbobbing=false
entityshadow=false
gui-showfps=false
OPT

# Tweak these without recompiling (see header of Window_KindleFB.c for all KK_* options)
cat > "$D/settings.sh" <<'SET'
# KindleKube runtime settings (shell syntax, edit and re-launch)
export KK_DIV=2            # render at half panel resolution (3 = faster/blurrier, 1 = sharp/slow)
export KK_WFM=A2           # A2/DU = fast 2-shade, GL16/GC16 = 16 shades but slower
export KK_LANDSCAPE=1      # landscape. 1 = rotate device counter-clockwise (right edge up), 2 = clockwise, 0 = portrait
export KK_MIN_MS=120       # minimum ms between screen updates
export KK_FULL_EVERY=200   # full flash refresh every N updates (0 = never)
export KK_UISCALE=150      # UI size in percent
# export KK_SWAPXY=1       # uncomment if touch axes are swapped
# export KK_FLIPX=1        # ...mirrored horizontally
# export KK_FLIPY=1        # ...mirrored vertically
# export KK_TOUCH_DEV=/dev/input/event1
SET

# Scriptlet: appears in the Kindle library as "KindleKube"; tap it to run.
# It only starts the real launcher detached, because the launcher stops the Kindle UI
# (which would otherwise kill a script started from inside that UI).
cat > "$PKG/documents/KindleKube.sh" <<'SCRIPTLET'
#!/bin/sh
# Name: KindleKube
# Author: KindleKube
D=/mnt/us/KindleKube
[ -x "$D/launch.sh" ] || exit 1
if command -v setsid >/dev/null 2>&1; then
  setsid "$D/launch.sh" >/dev/null 2>&1 </dev/null &
else
  nohup "$D/launch.sh" >/dev/null 2>&1 </dev/null &
fi
exit 0
SCRIPTLET
chmod +x "$PKG/documents/KindleKube.sh"

cat > "$D/launch.sh" <<'LAUNCH'
#!/bin/sh
# Stops the Kindle UI, runs the game, ALWAYS brings the UI back afterwards.
DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR" || exit 1
[ -f ./settings.sh ] && . ./settings.sh

ui_stop()  { if command -v stop >/dev/null 2>&1 && status lab126_gui >/dev/null 2>&1; then stop lab126_gui; else /etc/init.d/framework stop; fi; }
ui_start() { if command -v start >/dev/null 2>&1 && ! status lab126_gui 2>/dev/null | grep -q running; then start lab126_gui 2>/dev/null || /etc/init.d/framework start; else /etc/init.d/framework start 2>/dev/null; fi; }

lipc-set-prop com.lab126.powerd preventScreenSaver 1 2>/dev/null
restore() { lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null; ui_start; }
trap restore EXIT INT TERM
ui_stop
sleep 1

# Multiplayer: put a line like  mc://host:25565/Name/mppass  in server.txt. Otherwise singleplayer.
if [ -s ./server.txt ]; then ARG="$(head -n1 ./server.txt)"; else ARG="--singleplayer"; fi
./KindleKube "$ARG" > kindlekube.log 2>&1
LAUNCH
chmod +x "$D/launch.sh" "$D/KindleKube"

( cd "$PKG" && { command -v zip >/dev/null && zip -qr ../KindleKube.zip documents KindleKube || tar czf ../KindleKube.tgz documents KindleKube; } )
echo
echo "Done: $PWD/dist/KindleKube.zip"
echo "Install: unzip it, copy BOTH the 'documents' and 'KindleKube' folders onto the Kindle's root over USB (merge), eject."
echo "Run: open the library and tap 'KindleKube' (scriptlet). Quit in-game: tap '...' -> pause menu -> quit."
