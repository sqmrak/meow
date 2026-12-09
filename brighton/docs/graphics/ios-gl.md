# ios gl

backboardd on ipod touch 4 (10b500) and SpringBoard's render server on ipad 1 (9b206) render through the host gl driver (`CA_ENABLE_OGL=1`). an older prepared disk is migrated before a persistent session starts. `CA_NO_ACCEL=1` keeps CoreGraphics off the separate IOSurface accelerator. no sgx driver runs in the ios.

- backend: `app/native/brighton_ios_gl.c`, `brighton_ios_gl_transfer.c`
- ios side: `engine/gl/BrightonIOSGL.swift`, firmware entry points and signatures in `BrightonIOSGLFirmware.swift`

## how it works

- a host that lacks a required egl or gles extension, an es 3.1 context, or compiles a generated shader badly is named in logcat (tag `Brighton`) with its renderer string
- `gli*` entry points of GLEngine are hooked in every process (one shared cache address). a context is the token `0xB160xxxx` plus the host id
- every slot of both dispatch tables points at an unmapped native address. a slot without an implemented call raises `GL_INVALID_OPERATION`
- host producer contexts require gles 3.1 and egl context creation with a minor version. ios shaders and api strings remain es2; es1 draws use generated glsl es 3.00, smooth lines use glsl es 3.10 and `EXT_geometry_shader`
- the host cannot allocate ios memory, so `BrightonIOSCall` runs the ios `malloc`, `memset` and `memcmp`. `glGetString` answers live in a per-context pool made that way
- CoreAnimation binds an IOSurface to a texture with `gliSetInteger` selectors `0x38e` (id, target, formats, size) and `0x399`. one EGLImage per surface id is shared by every context and the display
- `IOMobileFramebufferSwapSetLayer` presents the image of the surface it shows. surfaces the host never saw use the cpu scanout
- a surface is uploaded from ios memory when its seed or its bytes changed (bgra to rgba, L008 to opaque grayscale or, bound as `GL_RED_EXT`, to (r, 0, 0, 1), `2C08` to (l, l, l, a) or (r, g, 0, 1), 16le555 and 16le565 to opaque rgb, rgba as is, a008 shadow masks as (0, 0, 0, a), `2vuy` and `yuvs` 422 decoded to rgb, luminance alpha to (l, l, l, a)). `describeSurface` in `BrightonIOSGL.swift` holds the table of gl description and IOSurface pixel format pairs; one that is not in it is logged and stays unbacked. every cpu surface is compared by a hash of all its bytes, including surfaces larger than 4 MiB. the hash runs over the ios pages in place, in four lanes (`BrightonSurfaceHash`), so an unchanged surface costs no allocation and no copy. `hook.hash_ns` and `hook.hashed_bytes` count it
- `glBindTexture` checks a previously uploaded cpu surface once per presented frame. unreadable pages keep the current host pixels without calling back into the ios. framebuffer attachments exclude the image from these checks until its storage is recreated, including after another `gliSetInteger` bind
- rebinding a gpu surface keeps its rendered pixels when the ios cpu bytes did not change, even if the IOSurface seed advanced. page-in retries follow the same rule, while changed cpu bytes still upload
- `swapNotification:forTransaction:onLayer:` completes the transaction through the ios `IOMobileFramebufferSwapSignal` after the host finished rendering

## ios memory

NV12 iosurfaces (`420v`, `420f`) expose separate y and CbCr planes on ios 5 and 6. the plane table, dimensions, offsets, stride and allocation bounds are validated before upload. luma binds as luminance or red, CbCr as luminance-alpha or red/green; video/full range bytes stay unchanged for the application's shader. mixing luminance and red channel layouts for the same resident plane is refused, because its shared rgba backing cannot represent both at once. image keys include the plane number and cannot collide with whole surfaces or 32-bit IOSurface ids. cpu locks read gpu writes back per plane, preserve row padding and keep later cpu edits until the next draw. clearing or drawing into an attached surface marks its cpu copy stale again, even without another attachment call.

- the ios kernel drops page mappings of a process at any time. `fetch` maps and copies 128 KiB at a time, each chunk right after the `memcmp` that mapped it
- a native transfer that hits unmapped pages (`glTexImage2D`) is retried once with the range staged in `BrightonIOSGLMemory`, for that call only
- an upload converts and sends the whole surface (bgra, L008, luminance alpha and 16le555 convert in c). uploads are a fraction of a percent of the host time, so no row diff keeps stale rows possible
- images are evicted least recently bound first, at 192 images or 32 mpx. presented display buffers stay resident until destroyed
- transfers are at most 8 MiB, shader source 1 MiB and 256 strings, object arrays 4096 names, names 4095 bytes
- client vertex arrays and client indices of the default vertex array reach the host as client pointers into ios memory (a scratch copy where it cannot be mapped in place), the host driver reads them inside the draw. under a vertex array object, where es 3.1 refuses them, they are uploaded to a stream buffer for the draw. the attribute records follow the bound vertex array object. queries return the guest pointer, stride and buffer name even after a draw streamed the array through a host buffer. every enabled vbo span is checked before the draw. indices in an element buffer are scanned from a copy of its uploaded bytes. each buffer keeps eight ranges keyed by offset, count and index width; any upload through any target or shared context invalidates them. the bytes are kept for every buffer of the share group (up to 32 MiB, array buffers go first) and dropped with the buffer
- `glPixelStorei` with `UNPACK_ROW_BYTES_APPLE` and `PACK_ROW_BYTES_APPLE` sets the ios row pitch of texture uploads and reads, the host gets rows repacked by `UNPACK_ALIGNMENT`
- `glProgramUniform*EXT` uses the es 3.1 direct uniform calls, preserving the current program and pipeline. vertex array objects use `OES_vertex_array_object` of the host
- `brighton_ios_gl_arity` (generated by `scripts/gen_ios_gl_arity.py`) gives the argument word count of each implemented slot, including es1 and extensions

## display

- surface buffers are rgba textures, three per surface, context-local framebuffers imported into the display context as eglimages. storage is limited to 64 MiB, 64 contexts and 64 surfaces
- presentation publishes a fence and rotates the framebuffer. acquire imports only a completed image and release inserts a consumer fence. nothing copies pixels
- a power press on a lit panel blanks the android view at once, and 2.5 s later if the ios never sleeps the view returns. while the panel is off the android display draws black, and a dark-to-lit transition rejects queued images until the ios presents a new frame, so the pre-sleep screen cannot flash before the lock screen
- the display imports images with its own rgba texture and skips the cpu framebuffer copy. images keep their bottom-left origin

## eagl applications

an app renders into a `CAEAGLLayer`. `gliBindViewES` and `gliPresentViewES` run the layer's native window (`_EAGLNativeWindowObject` of QuartzCore, a table of ios functions: attach, detach, begin, swap, properties) through `BrightonIOSCall`:

- bind: `attach` with the bgra format and a callback record (the context token and three native callbacks), `properties` for the flags, `begin` for the first IOSurface. the bound renderbuffer becomes a host RGBA8 or RGB565 texture of the surface size (`brighton_ios_gl_drawable`), as requested by `gliBindViewES`
- `glFramebufferRenderbuffer` of that name attaches the texture, `glGetRenderbufferParameteriv` answers its size, format, component precision and zero depth/stencil/sample counts
- present: the frame is copied upside down into the host image of the surface (IOSurface rows start at the top), the window `swap`s it onto the layer and `begin` hands out the next surface. the display binds the same host image, no pixel passes through ios memory
- an IOSurface the app renders into is `rendered`: a bind from another process never uploads its ios bytes over the gpu pixels
- an IOSurface attached to a framebuffer is read back into ios memory at the first cpu lock after the attachment (`IOSurfaceClientLock`, after the lock maps it), from the context that drew, bgra only. later locks keep what the cpu drew over it. safari's tab thumbnails are drawn into such a surface by `CARenderServerRenderLayer` in backboardd. eagl drawables are never read back (`hook.readbacks`, `gl.image_reads`)

RGB565 has native 5/6/5 precision and no alpha. presentation converts its pixels to the bgra display path with opaque alpha. attaching a different format to the same renderbuffer replaces its texture storage. the existing c abi uses attachment operation 0 for RGBA8 and 3 for RGB565.

attachment queries report the guest renderbuffer type and name even when the host uses a texture. the drawable storage survives each present, so retained backing preserves untouched pixels across window buffers in RGBA8 and RGB565. rotated buffers (window flag 4) are not provided.

## es2 extension handling

- `EXT_separate_shader_objects`: separable programs, per-context program pipelines, stage bindings, the active uniform program, validation and info logs use the es 3.1 host calls. `glCreateShaderProgramvEXT` stages at most 256 source strings and 1 MiB of text before compiling. pipeline draws keep the checked client-array and index-buffer paths. a bound pipeline suppresses the es1 generated program, while `glUseProgram` takes precedence over the pipeline. failed program binds keep the actual host binding. the extension is advertised when the host has its glsl es 1.00 support
- `APPLE_copy_texture_levels`: immutable 2d and cube textures keep their guest target, sized format, dimensions and mip count in the sharegroup, up to 4096 records. all source and destination levels are checked before the first gpu copy. the host `EXT_copy_image` copies every cube face without changing texture or framebuffer bindings or applying scissor. deletion drops the record, including deletion from another context; a reused name has no old storage. this extension is advertised only with host `EXT_copy_image`
- `EXT_debug_marker`: guest event and group strings reach host `KHR_debug`, including nested and empty groups. zero lengths read bounded nul-terminated guest strings; explicit lengths copy only that span. a pop of an empty guest stack is ignored as required by `EXT_debug_marker`. strings are limited to 4096 bytes and the host's message limit; nesting is limited by the host's group stack. unsupported hosts do not advertise the extension

- `glMapBufferOES`, `glMapBufferRangeEXT`, `glFlushMappedBufferRangeEXT`, `glUnmapBufferOES`, `glGetBufferPointervOES`: a block of the ios heap holds the mapped range. it starts as the bytes of the buffer when the access does not invalidate them (always for `glMapBufferOES`, which keeps them), from the copy the driver keeps of every uploaded buffer (up to 32 mib in all), or read from the host buffer when there is no copy. `glGetBufferSubData` answers the same way. the unmap uploads the block, a flush uploads its range
- `glDrawRangeElements`, `GL_UNSIGNED_INT` indices (host `OES_element_index_uint`)
- apple fences and syncs use `EGL_KHR_fence_sync`. a test polls the fence, a client wait uses its 64-bit timeout and flush flag, a server wait uses `EGL_KHR_wait_sync`. sync handles belong to the sharegroup and stay live when their creating context is destroyed. deleted sync handles are never reused. each sharegroup holds up to 256 syncs, each context up to 256 fences
- `EXT_occlusion_query_boolean` uses the host's queries, including result availability, empty and occluded draws, and deferred deletion of active queries. queries belong to their context, with up to 256 live names
- `EXT_texture_storage` uses the core `glTexStorage2D` of the es 3 host for 2d and cube textures, so the host does not need to list the extension. the sized formats of the extension map to host formats in `brighton_ios_gl_format.c`: luminance, alpha and luminance alpha storage is red or red/green with a sampler swizzle, BGRA8 is RGBA8, 32 bit depth is 24 bit. storage is immutable, data updates use `glTexSubImage2D`, and `TEXTURE_IMMUTABLE_FORMAT_EXT` reports the host state. an unknown target or format is `GL_INVALID_ENUM`
- `APPLE_texture_max_level` sets and queries the host mip range. queries and max level are advertised only when the host supports their extension
- `glGetInteger64vAPPLE` writes every queried component as a 64-bit integer, including viewport, matrix and compressed-format arrays, and preserves pending gl errors. `glGetSyncivAPPLE` validates both output ranges before writing either
- debug labels use the host's `EXT_debug_label`. sync labels stay with their shared ios handles. label reads support truncation and length-only queries, and validate both output ranges before either write
- `glDiscardFramebufferEXT` uses native framebuffer invalidation, translating the attachments of ios framebuffer zero when it is backed by a host fbo. labels and discard are advertised only when the host has their extensions
- `APPLE_framebuffer_multisample` uses native multisample storage and independent read/draw bindings, including ios framebuffer zero. resolve validates completeness, samples, dimensions and component presence, respects scissor, and preserves bindings. differing colour formats resolve through a temporary renderbuffer before conversion. queries return the host sample counts and limits
- `APPLE_row_bytes` queries answer from driver state
- staged pixel transfers save and restore the host row layout and pixel buffer binding. failed pixel reads and parameter queries leave guest outputs untouched. `glGetError` reports the host error, or `GL_INVALID_FRAMEBUFFER_OPERATION` for an incomplete framebuffer
- es1 `glTexParameterx` and `glTexParameterxv` pass filter and wrap enums through as integers. with host `GL_EXT_texture_filter_anisotropic`, they pass anisotropy as a 16.16 value and `glGetTexParameterxv` returns it in the same form
- pvrtc1 2 and 4 bpp rgb/RGBA (`GL_IMG_texture_compression_pvrtc`) decode to rgba on upload. 2 bpp supports direct, four-neighbour, horizontal and vertical modulation, including wrapped neighbours in other blocks. rectangular morton order, colour interpolation and translucent alpha follow the [khronos format](https://github.com/KhronosGroup/DataFormat/blob/main/pvrtc.txt). `glCompressedTexImage2D` with a null pointer only specifies the level (transparent black). `glCompressedTexSubImage2D` replaces a whole level only, as the extension requires: an offset or a smaller size is an error, so no compressed bytes are kept. `glTexStorage2DEXT` with a pvrtc format makes an RGBA8 level
- `GL_EXTENSIONS` lists what the driver handles: the host ones only when the host has them

## texture formats

`brighton_ios_gl_format.c` is the one table of ios texture formats. it has no gl dependency and `make ios-gl-format-test` covers it. the host is an es 3.1 context, so the table names sized es3 formats where es2 had unsized ones.

- alpha, luminance, luminance alpha, rgb and rgba keep their unsized formats with `UNSIGNED_BYTE`, 565, 4444 and 5551.
- bgra maps to rgba after a byte swap (`GL_EXT_texture_format_BGRA8888`).
- red and red/green (`GL_EXT_texture_rg`) use `R8`, `RG8`, and 16 and 32 bit float forms.
- rgb and rgba with `FLOAT` or `HALF_FLOAT_OES` use `RGB32F`, `RGBA32F`, `RGB16F`, `RGBA16F` (the half float type is renamed to the es3 enum).
- alpha, luminance and luminance alpha with a float type use `R16F`, `R32F`, `RG16F`, `RG32F` with a sampler swizzle: (0, 0, 0, r), (r, r, r, 1), (r, r, r, g).
- short and int depth components and 24_8 depth stencil keep their unsized formats.
- `GL_RGB_422_APPLE` (also `GL_YCBCR_422_APPLE`) with `UNSIGNED_SHORT_8_8_APPLE` (`2vuy` byte order) or `_REV_APPLE` (`yuvs`) maps to RGBA8, decoded on the cpu with the bt.601 video range matrix, even widths only.

- the swizzle is set by every level 0 `glTexImage2D` (identity for the formats that need none), so a texture respecified as rgba loses the swizzle of its earlier life. a luminance or alpha byte `glTexSubImage2D` asks the host for the level format first: a level stored as red or red/green (made by `glTexStorage2DEXT`) takes the red or red/green format
- `GL_OES_compressed_paletted_texture`: the 10 `GL_PALETTE*_OES` formats expand to RGBA8. a level of 0 or less is the whole chain, `1 - level` images, the palette once and then the indices of each level; 4 bit indices start in the high nibble. there is no sub image call
- `GL_COMPRESSED_TEXTURE_FORMATS` lists the host's etc1 and s3tc formats, the 4 pvrtc formats and the 10 paletted formats
- `GL_EXTENSIONS` lists texture features that es 3.1 has in core (npot, rgb8 and rgba8, depth24, packed depth stencil, depth, float and half float textures, bgra, texture storage) whatever the host extension string says. `GL_OES_texture_float_linear` and `GL_EXT_shadow_samplers` follow the host
- `EXT_color_buffer_half_float` and `EXT_color_buffer_float` follow host support. RGBA16F and RGBA32F textures and renderbuffers preserve hdr and negative components; rgba/FLOAT reads are accepted for floating-point attachments even when the host prefers half float
- `glGetTexImage` reads framebuffer-renderable color levels of 2d textures and cube faces, preserving row padding and bindings. byte, float, half float and packed 565/4444/5551 output formats are converted explicitly. depth, YCbCr output and levels the host cannot attach to a framebuffer return unsupported
- `glGetTexLevelParameteriv/fv` query the host level with checked guest output memory
- `glShaderBinary` returns `GL_INVALID_ENUM` without reading binary or shader pointers, as the retail 10b500 handler does. the driver reports zero shader binary formats
- the real 10b500 es2 table leaves `glCompressedTexImage3D`, `glCompressedTexSubImage3D` and `glFramebufferTexture3D` on its default `GL_INVALID_OPERATION` handler. brighton returns that error too, without reading payload pointers. these exports do not establish 3d texture support

## es1

a context with no program of the app runs the fixed pipeline of `brighton_ios_gl_fixed.c`: matrix stacks, current color, normal and texture coordinates, two texture units with the modulate, replace, decal, add, blend and combine environments, lighting (eight lights, color material, normalize), fog, alpha test, points and point sprites, and the 16.16 forms of the calls. a draw made with no program compiles a shader from that state (at most 48 are kept). client arrays use the attributes position 0, normal 1, color 2, texture coordinates 3 and 4, point size 5 and the same streaming as es2.

- six clip planes store inverse-transposed eye-space equations and use native `EXT_clip_cull_distance`, including clipping of multisampled edges
- flat shading uses the provoking vertex; two-sided lighting computes both normal directions and selects the face colour in the fragment shader. normal rescaling and normalization remain separate states
- `OES_matrix_palette` has nine matrices and three vertex units, with weighted position/normal transforms, float/fixed weights, byte indices, vbo offsets and client arrays. disabled weight or index arrays suppress the draw
- all eight `OES_draw_texture` forms map window rectangles and per-texture crops, including negative crops. they bypass matrices, clipping, lighting and client arrays while retaining the fragment pipeline. a private vao preserves attribute bindings and current values
- texture crop and automatic mipmap state belong to the sharegroup. setting automatic mipmaps changes the flag. successful base-level writes regenerate the mip chain. deleted objects keep their parameters while another context holds them, and reused names start with defaults. up to 4096 such texture records are retained
- all 16 logic ops use coherent `EXT_shader_framebuffer_fetch` and the target component precision. logical writes replace blending and quantize before the operation; enabled dithering uses an ordered 4 by 4 pattern. floating-point color attachments are not supported for logic ops
- point fade stores and queries the threshold, minimum, maximum and distance attenuation in float and 16.16 forms. on a multisampled target, a point below the threshold keeps the threshold width and scales its final fragment alpha by the squared size ratio, before alpha test. triangles, draw texture and single-sample targets do not use the fade
- `EXT_multisample_compatibility` of the host supplies the es1 multisample and alpha-to-one switches when available
- fixed-point queries convert numeric state to 16.16 and return enumerants unscaled, including clip equations, lighting, material and texture parameters

single-sample smooth points multiply alpha by the disk's exact pixel coverage. smooth lines use host `EXT_geometry_shader` to expand clipped line segments into rectangles and compute their pixel coverage; culling and polygon offset are restored after each draw. smooth sizes use 1/8 pixel steps, point sizes reserve a two-pixel host fringe, line widths span 1 through 32. point sprites and multisampled primitives retain their own rasterization path.

clipping, logic ops and smooth lines cannot be enabled when their required host extension is absent. alpha-to-one and disabling multisampling on a multisampled fbo require host `EXT_multisample_compatibility`; without it, calls requesting these return errors instead of enabling ineffective state. this is not a claim of complete es1 conformance.

## not provided

- software eagl contexts and rotated drawable buffers (window flag 4)
- `gliAttachDrawable`, `gliAttachDrawableWithOptions` and the remaining `gliGetInteger` selectors
- private framebuffer parameter calls `glFramebufferParameteriAPPLE` and `glGetFramebufferParameteriAPPLE` (slots 902 and 903)

## ios 5

9b206 keeps 333 gl exports on 311 slots of a 905-word table. its shared slots match 10b500, so it uses the same host executor. the front table starts at macro context + `0x14`, the back table at `0xe38`. all writes stop at 905 words, including when ios pages need mapping.

IOSurface objects keep their client pointer at +8 on both builds. the 9b206 client has its id at +16, width/height at +24/+28, row bytes at +32, pixel offset at +36, format at +40, bytes per element at +56 and seed block at +64. 9b206 CoreAnimation draws icon labels into luminance alpha surfaces (gl format `0x190A`, no pixel format fourcc, element words `0x01010002` and `0x01010102`), a surface the driver refuses stays unbacked and shows as a black rectangle. the driver reads those fields into the same surface description used by ios 6. its a4 memset entry is the cortex-a8 implementation, the exported name is a resolver. imported images use expanded rgba storage, so binding one resets any luminance/alpha sampler swizzle from the texture’s previous storage. the gpu regression samples transparent and translucent pixels through a shader, on both the first import and a cached import.

```bash
EGL_PLATFORM=surfaceless BRIGHTON_GL_IOS5_CACHE=/path/to/9B206/dyld_shared_cache_armv7 make ios5-gl-test
```

this checks real 9b206 eagl entries, context sharing, surface uploads and readbacks, drawable formats, swap signals and pixels through the host egl driver. the table-end sentinels catch writes beyond either firmware's bounds. `BRIGHTON_GL_IOS5_CACHE` also enables the python wrapper audit regression.

for a full boot, use a disposable copy of the prepared ipad disk and its matching nor:

```bash
EGL_PLATFORM=surfaceless BRIGHTON_UI_IOS=/path/to/disposable-ipad \
    BRIGHTON_UI_PROBE=/path/to/probe-output BRIGHTON_UI_SECONDS=180 BRIGHTON_UI_REQUIRE_GL=1 \
    BRIGHTON_GL_HOST_LIBRARY="$PWD/.build/app-tests/libBrightonGLTest.so" \
    swift test --build-system native --configuration release --filter BrightonIOSUITests.testIOSApplicationProbe
```

this requires successive gpu frames with visible pixels and a clean storage flush. `gpu-frame.ppm` keeps the latest captured gpu image even after the panel sleeps; `frame.ppm` follows the panel state. the boot probe writes only to the supplied copy.

## ios 3

7C145 (ipod touch 3) uses the host driver for the system compositor and eagl applications. its eagl `dlopen`s `GLEngine.bundle` in the address space of each process and takes 15 `gli*` calls and `gliInitializeLibrary` from it with `dlsym`. the bundle is not in the shared cache, so no entry point has a fixed address. two hooks in libSystem answer instead (`dlopen` 0x31e86970, `dlsym` 0x31e86bb0, shared cache slide 0): a `dlopen` of a path with `GLEngine` made from OpenGLES.framework returns a fake handle, and `dlsym` with that handle returns a stub. no sgx code is loaded, and the sgx service the real bundle needs does not exist. the hooks are installed when the session starts, the 7C145 kernel has no `shared_region_map_and_slide_np` to wait for.

- stubs sit at 0xbff04000 (16 gli calls, in the order of eagl's name table) and the 822 slots at 0xbff00000. 7C145 executables are linked at 0x1000, so the low pages are the guest's. 0xbff00000 is near the top of its user space, below the kernel at 0xc0000000
- `gliCreateContext` and `gliDestroyContext` use the code of ios 5 and 6 (output word, pixel format, share, front table, back table and flags on the stack). the flags word is 4 for es 1 and 8 for es 2, and an es 1 context gets the version string `OpenGL ES-CM 1.1 Brighton`. the sharegroup context eagl makes first is a host context too, and the contexts made with its token as `share` share objects with it
- the front table of a context starts at its private structure + 16, the back one at + 3304 (822 words each), the macro context is tls word 0xc0 and the driver context its word 12
- the 7C145 table differs from the executor's after slot 633 (fixed point es 1 calls, draw texture and matrix palette are where 10b500 has vertex array objects, buffer mapping and program pipelines), so `BrightonIOS3GLSlots.executor` translates every slot by the name of the gl wrapper that calls it. `scripts/gen_ios3_gl_slots.py` writes it from the 7C145 cache, `tests/test_ios3_gl_slots.py` checks it is current. slots without a call, and the extensions 7C145 lacks (vertex array objects, map range, queries, syncs, multisample, labels), answer `GL_INVALID_OPERATION`
- `GL_EXTENSIONS` lists the names the sgx of 3.1 had (`GL_IMG_texture_format_BGRA8888`, pvrtc, paletted textures, draw texture, matrix palette, `GL_APPLE_texture_2D_limited_npot` and the other es 1 names) that the host handles, nothing that 7C145 has no calls for
- eagl keeps its drawable with the driver: `gliGetInteger` and `gliSetInteger` selector 920 hold the 16 byte record (QuartzCore native window, format, flags) and the function that releases it, which the driver calls when the context is destroyed. 910 binds the IOSurface the window hands out to the renderbuffer bound now (id, target, internal format, width, height), so the renderbuffer becomes host storage of that size (`brighton_ios_gl_drawable`, RGBA8 or RGB565). 922 points the renderbuffer at the next surface after a swap, 924 is the present, 921 and 923 are accepted
- without sgx, QuartzCore selects its cpu renderer factory at 0x31457290. the adapter creates a real eagl es2 context and gives it to QuartzCore’s native gles renderer factory at 0x31461d00. eagl’s default context creation reaches the host GLEngine; its explicit accelerated property would require the absent physical sgx service before loading the driver. the adapter owns that context until `CARenderOGLDestroy`, with records keyed by address space and renderer. every helper entry is checked against the 7C145 bytes
- selector 910 binds iosurfaces to textures as well as renderbuffers. texture binds use the same checked format table, uploads and gpu ownership rules as iOS 5/6. an eagl present writes its host image; QuartzCore samples that image directly. `IOMobileFramebufferSwapSetLayer` publishes only the final composited image to the display
- the 7C145 IOSurface client stores the cpu mapping at +8, id at +12, width/height at +20/+24, row bytes at +28, pixel offset at +32, format at +36, bytes per element at +52 and seed block at +60. `IOSurfaceClientLock` reads gpu pixels back only on the first cpu lock after a draw, in bgra or l565. no present copies a whole frame through guest memory
- `CA_ENABLE_OGL=1` is set when preparing 7C145, and existing prepared disks are migrated before a persistent session starts. sgx stays unmatched in the device tree; host gl does not submit work to the unmodeled physical gpu

```bash
tests/ios/gl_probe/build.sh /path/to/probe        # BRIGHTON_IOS_TOOLCHAIN and BRIGHTON_IOS_SDK (iphoneos 6.1) as for the other guest tools
make ios-gl-host-library
EGL_PLATFORM=surfaceless BRIGHTON_GL_HOST_LIBRARY="$PWD/.build/app-tests/libBrightonGLTest.so" \
    BRIGHTON_IOS3_INPUT=/path/to/prepared-ipod3 BRIGHTON_IOS3_GL_PROBE=/path/to/probe BRIGHTON_IOS3_GL_OUTPUT=/path/to/new-directory \
    swift test --build-system native --configuration release --filter BrightonIOS3GLTests.testEAGLProbe
```

the probe is a launch daemon of a disposable copy of the disk. it creates es 2 and es 1 contexts and a context in the same sharegroup, draws with a shader, client vertex arrays, a sampled texture and the fixed pipeline, renders a `CAEAGLLayer` and presents it, then looks the iosurfaces up, takes cpu read locks and checks that the top row is blue and the bottom row red. `testGLApplicationReachesTheSoftwareCompositor` is the older application-launch probe. it installs `tests/ios/gl_app` (a UIKit application with a `CAEAGLLayer`) and has SpringBoard launch it, saving the display as ppm files. the ipod touch 3 has no touch input here, so the lock screen cannot be slid away and `SBDontLockEver` does not remove it. with `BRIGHTON_IOS3_GL_CRASH=1` the launcher crashes SpringBoard once and `SBDontLockAfterCrash` brings it back on the home screen, but `SBSLaunchApplicationWithIdentifier` from a launch daemon answers 1 for every identifier (stock applications too), so the application does not start. that application-launch probe remains unverified; it does not establish application presentation through the new compositor.

```bash
BRIGHTON_IOS3_INPUT=/path/to/prepared-ipod3 BRIGHTON_IOS3_GL_OUTPUT=/path/to/new-output make ios3-gl-test
```

the system test uses a disposable disk, captures the stock lock screen as `gpu-frame.ppm`, waits for cpu sleep, wakes with home and requires a new gpu frame after the display becomes lit (`gpu-wake.ppm`). it also checks that the boot console stays hidden and session stop drops every host frame. checked on an android phone.

not provided on ios 3: `gliAttachDrawable`, `gliSwapBuffers`, `gliGetAttribute`, `gliSetAttribute`, `gliCopyAttributes`, `gliQueryRendererInfo`, the other selectors of `gliSetInteger`. cpu reads copy the whole locked surface, without a row diff.

## abi

OpenGLES exports 344 gl names on 322 distinct slots. the dispatch tables are 914 words.

- ios driver context at `0x10`.
- front dispatch table at `0x14`.
- saved dispatch table at `0xe5c`.
- tls offset `0x78` holds the macro context. a wrapper loads it, puts the driver context in `r0`, shifts the gl arguments to `r1` and up (softfp), then calls slot `(offset - 0x14) / 4`. glClear is 10, glDrawArrays 65, glBindTexture 5, glDrawElements 67, glGetString 117, glReadPixels 237, glTexImage2D 301, glShaderSource 595
- the 10b500 `glClientWaitSyncAPPLE` and `glWaitSyncAPPLE` wrappers pass the sync in `r1`, flags in `r2`, timeout low word in `r3` and high word at `sp`. their dispatch entries read four words, without aapcs padding after the hidden context
- `GLCFrontDispatch` (`0x32593db8`) returns macro context + `0x14`, `GLCBackDispatch` (`0x32593dcc`) + `0xe5c`, `GLCRestoreDispatch` (`0x32593e64`) restores 914 entries
- the es2 branch of the GLEngine initializer (`0x324d214c`) fills 221 slots
- GLEngine exports 20 entry points: `gliAttachDrawable`, `gliAttachDrawableWithOptions`, `gliBindViewES`, `gliChoosePixelFormat`, `gliCopyAttributes`, `gliCreateContext`, `gliCreateContextWithShared`, `gliDestroyContext`, `gliDestroyPixelFormat`, `gliDestroyRendererInfo`, `gliGetAttribute`, `gliGetInteger`, `gliGetVersion`, `gliInitializeLibrary`, `gliPresentViewES`, `gliQueryRendererInfo`, `gliSetAttribute`, `gliSetInteger`, `gliSwapBuffers`, `gliTerminateLibrary`
- context creation (`0x32592902` in OpenGLES): output word `r0`, pixel format `r1`, sharegroup `r2`, front table `r3`, back table and flags on the stack. eagl allocates its storage through ios `calloc`
- `IOAccelDeviceCreate` (`0x34f689cc`) and `IOAccelSharedCreate` (`0x34f68d20`) need no replacement, the ios kernel creates the objects

## audit

```bash
python3 -B scripts/audit_ios_gl.py /path/to/dyld_shared_cache_armv7 --output /path/to/new-gl-abi.json
BRIGHTON_GL_CACHE=/path/to/dyld_shared_cache_armv7 \
    python3 -B -m unittest discover -s tests -p test_ios_gl_audit.py -v
```

the cache comes from a prepared 10b500 ios, extracted read-only. sha256 `10ded3d942a87122e67406ac0cc42e6d78ade3ae2e57500ede52c0eafaab4df8`. an existing output file is refused, an unknown layout fails.

- `GLEngine` has uuid `b3fd8a93-778b-317f-ab86-30340a2d741b`.
- `OpenGLES` has uuid `f2ede6b2-06f3-36de-82cc-38619692e762`.
- `IOAccelerator` has uuid `96554643-2620-3d25-8d3d-0fc7e94651e2`.

## tests

```bash
make ios-gl-format-test
make ios-gl-capability-test
EGL_PLATFORM=surfaceless make ios-gl-stream-test
EGL_PLATFORM=surfaceless make ios-gl-shadow-test
EGL_PLATFORM=surfaceless make ios-gl-test
EGL_PLATFORM=surfaceless make ios-gl-memory-test
EGL_PLATFORM=surfaceless BRIGHTON_GL_CACHE=/path/to/dyld_shared_cache_armv7 make ios-gl-dispatch-test
EGL_PLATFORM=surfaceless BRIGHTON_GL_CACHE=/path/to/dyld_shared_cache_armv7 make ios-gl-driver-test
```

they use real egl and gles 3.1 host contexts with ios es2/ES1 calls and check rendered pixels, sharing, fences, leases, bounds and teardown. the dispatch test runs the real GLEngine initializer in private ram and compares all 914 slots with the audit. the lock screen of a booted ios reaches the host display through this path.

the drawable regression checks RGB565/RGBA8 format changes, native component precision, ios renderbuffer queries, colour quantization, alpha, flipped rows and state restoration through presentation to a separate egl consumer. `.build/app-tests/ios-gl-gpu-test --drawable-formats` runs it alone, including when the same test is cross-compiled for android. the driver test also exercises both formats through `gliBindViewES`, ios window callbacks, consecutive buffers and `gliPresentViewES` in private armv7 ram.

the gpu tests check multisample edge averaging, scissored resolves and format conversion, es1 clipping, flat and two-sided lighting, palette/client/VBO draws, every DrawTex form, retained/shared crops, every logic op and fixed-point queries. `make pvrtc-test` checks 11 reference fingerprints from imagination’s decoder, all modulation modes, rectangular and minimum-sized images, unaligned input and output guards. an additional local comparison of 1008 generated images matched [imagination’s reference decoder](https://github.com/powervr-graphics/Native_SDK/blob/master/framework/PVRCore/texture/PVRTDecompress.cpp) byte for byte.

`make ios-gl-capability-test` masks each optional copy-image, debug and separable-shader capability in the driver-facing gl string, keeping the real egl image and sync path. it checks that missing capabilities are not advertised, unsupported operations fail, and texture storage still works without copy-image.

the gpu test also checks separable glsl es 1.00 programs through the guest dispatch, pipeline pixels, active and direct uniforms, program precedence, validation, sharing and deletion. immutable mip copies cover different base dimensions, cube faces, scissor isolation, invalid ranges and name reuse. point fade checks rendered alpha, alpha-test rejection and isolation from other primitives and single-sample targets. debug markers are checked through a real host debug callback. these cases can run alone with `--pipelines`, `--copy-levels`, `--point-fade` and `--markers`.

the gpu tests also check query results for empty, visible and scissor-rejected draws, immutable 2d and cube storage, mip limits, sync sharing and deletion, debug label reads, vector query bounds, and pending errors. the dispatch test executes real armv7 sync, multisample, clip, palette and draw-texture wrappers, including the fifth argument on the caller stack.

on mesa, verify absent host queries after building the gpu test:

```bash
EGL_PLATFORM=surfaceless \
    MESA_EXTENSION_OVERRIDE='-GL_EXT_occlusion_query_boolean' \
    .build/app-tests/ios-gl-gpu-test --missing-extensions
```

clipping and logic-op capability absence can be checked on mesa after building the gpu test:

```bash
EGL_PLATFORM=surfaceless \
    MESA_EXTENSION_OVERRIDE='-GL_EXT_clip_cull_distance -GL_EXT_shader_framebuffer_fetch' \
    .build/app-tests/ios-gl-gpu-test --missing-fixed-extensions
```

`BrightonIOSUITests` accepts `BRIGHTON_UI_IOS` (a writable copy containing `kernel.macho`, `tree.bin`, `disk.hfs`) and `BRIGHTON_UI_PROBE` (a snapshot and input directory). it writes to the supplied disk. `input.json` is an append-only array of `[kind, x, y]`: 0, 1 and 2 begin, move and end a touch; 3, 4, 5 and 6 press home, power, volume up and volume down, with `x` set to 1 for down or 0 for up. creating `stop` in the probe directory ends the run and flushes storage. `BRIGHTON_UI_WIFI=1` reports a connected wi-fi to the ipad, which has a network service only then. `BRIGHTON_UI_SSH_PORT=N` forwards that host port to the sshd of the ios.
