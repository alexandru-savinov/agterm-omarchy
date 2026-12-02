// Test preload only. Recreate the old GTK query and let real Mesa answer the shim's desktop-GL retry.
#define _GNU_SOURCE
#include <EGL/egl.h>
#include <dlfcn.h>
#include <string.h>

#undef epoxy_eglChooseConfig
extern PFNEGLCHOOSECONFIGPROC fixture_compat_choose_config;
void *__real_dlsym(void *handle, const char *symbol);

static const EGLint rgba8_window[] = {
    EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
    EGL_COLOR_BUFFER_TYPE, EGL_RGB_BUFFER,
    EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
    EGL_NONE,
};

static const EGLint *original_gtk_request(const EGLint *attrs)
{
    if (!attrs)
        return NULL;
    size_t expected = 0;
    for (; attrs[0] != EGL_NONE; attrs += 2) {
        // New GTK explicitly requests the API. Recreate the affected request for desktop GL only.
        if (attrs[0] == EGL_RENDERABLE_TYPE && attrs[1] == EGL_OPENGL_BIT)
            continue;
        if (rgba8_window[expected] == EGL_NONE || attrs[0] != rgba8_window[expected] ||
            attrs[1] != rgba8_window[expected + 1])
            return NULL;
        expected += 2;
    }
    return rgba8_window[expected] == EGL_NONE ? rgba8_window : NULL;
}

static EGLBoolean gtk_query(EGLDisplay display, const EGLint *attrs,
                            EGLConfig *configs, EGLint size, EGLint *count)
{
    const EGLint *original = original_gtk_request(attrs);
    return fixture_compat_choose_config(display, original ? original : attrs, configs, size, count);
}

__attribute__((visibility("default")))
PFNEGLCHOOSECONFIGPROC epoxy_eglChooseConfig = gtk_query;

static EGLBoolean choose_with_zero_default(EGLDisplay display, const EGLint *attrs,
                                          EGLConfig *configs, EGLint size, EGLint *count)
{
    if (attrs == rgba8_window && count) {
        *count = 0;
        return EGL_TRUE;
    }

    void *egl = dlopen("libEGL.so.1", RTLD_NOLOAD | RTLD_LAZY);
    if (!egl)
        return EGL_FALSE;
    PFNEGLCHOOSECONFIGPROC choose = (PFNEGLCHOOSECONFIGPROC)__real_dlsym(egl, "eglChooseConfig");
    EGLBoolean result = choose ? choose(display, attrs, configs, size, count) : EGL_FALSE;
    dlclose(egl);
    return result;
}

void *__wrap_dlsym(void *handle, const char *symbol)
{
    if (strcmp(symbol, "eglChooseConfig") == 0)
        return (void *)choose_with_zero_default;
    return __real_dlsym(handle, symbol);
}
