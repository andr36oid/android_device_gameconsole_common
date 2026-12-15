#include <stdio.h>
#include <dlfcn.h>

/* Reuse Android's adapter selection and matching shipped module list. */
int main(void) {
    void *library = dlopen("/vendor/lib64/libwifi-hal.so", RTLD_NOW | RTLD_LOCAL);
    if (!library) {
        fprintf(stderr, "native Wi-Fi adapter loader: %s\n", dlerror());
        return 1;
    }
    int (*load_driver)(void) = (int (*)(void))dlsym(library, "wifi_load_driver");
    if (!load_driver || load_driver()) {
        fputs("native Wi-Fi driver could not start\n", stderr);
        return 1;
    }
    dlclose(library);
    return 0;
}
