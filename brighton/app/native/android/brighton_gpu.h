#ifndef BRIGHTON_GPU_H
#define BRIGHTON_GPU_H
#include <android/native_window.h>
#include <stdint.h>
/* turns is the ipod's quarter turns counterclockwise, as in BrightonRotation.java: the frame is drawn
   rotated into a window buffer of the turned shape, because a SurfaceView ignores its view's rotation */
/* the panels of the ipod touch 3, the ipod touch 4 and the ipad */
int brighton_gpu_panel_supported(int width, int height);
int brighton_gpu_draw_panel(ANativeWindow *window, const uint8_t *pixels, int turns, int width, int height);
int brighton_gpu_draw(ANativeWindow *window, const uint8_t *pixels, int turns);
int brighton_gpu_release(void);
/* a directory the app can write, see dump_frame in brighton_gpu.c */
void brighton_gpu_set_dump_directory(const char *directory);
const char *brighton_gpu_renderer(void);
/* vendor, renderer, version, shading language and largest texture, one per line */
const char *brighton_gpu_info(void);
#endif
