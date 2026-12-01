/* Installing macOS on a fresh virtual Mac, the way Virtualization.framework's
   VZMacOSInstaller does: the machine boots its ROM in DFU mode and shows up
   as a USB device, and a standard restore (personalized with Apple's signing
   server for this machine's ECID, then the restore OS writes the disk) runs
   over that link. The restore tools are the open-source libirecovery,
   usbmuxd and idevicerestore, unmodified apart from the boot-ROM exploit left
   out, talking to the guest through host/libusb_shim.c. Nothing of Apple's is
   decrypted or patched here: encrypted images go to the guest as they are, and
   the restore OS asks for its keys itself (the host just fetches the URL). */

#include "install.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <getopt.h> /* optind, reset for each session's usbmuxd */

#include "idevicerestore/src/idevicerestore.h"
#include "usb_host.h"

int usbmuxd_main(int argc, char **argv);
extern int should_exit; /* usbmuxd's main loop: set it and the loop leaves */

static HvInstallProgress g_progress;
static void *g_progress_user;
static char g_ipsw[1024], g_cache[1024], g_mux[64];
static uint64_t g_ecid;
static volatile int g_result = 1; /* 1 running, 0 done, < 0 failed */
static pthread_t g_mux_thread, g_restore_thread;
static int g_mux_started, g_restore_started;
static unsigned g_session;

static void *mux_thread(void *arg) {
    (void)arg;
    char *argv[] = {"usbmuxd", "-f", "-p", "-P", "NONE", "-S", g_mux, "-C", g_cache, NULL};
    int argc = 9;
    optind = 1; /* a later session parses its options again */
    if (getenv("HV_INSTALL_LOG")) {
        static char *v[] = {"usbmuxd", "-f", "-v", "-v", "-p", "-P", "NONE", "-S", NULL, "-C", NULL, NULL};
        v[8] = g_mux, v[10] = g_cache;
        usbmuxd_main(11, v);
    } else {
        usbmuxd_main(argc, argv);
    }
    fprintf(stderr, "install: usbmuxd stopped\n");
    return NULL;
}

static void progress(int step, double p, void *user) {
    (void)user;
    if (g_progress) g_progress(step, p, g_progress_user);
}

static void *restore_thread(void *arg) {
    (void)arg;
    struct idevicerestore_client_t *c = idevicerestore_client_new();
    if (!c) {
        g_result = -1;
        return NULL;
    }
    int flags = FLAG_ERASE;
    if (getenv("HV_INSTALL_LOG")) {
        flags |= FLAG_DEBUG;
        extern int log_level;
        log_level = 5; /* LL_DEBUG: idevicerestore's own messages to stderr */
        setvbuf(stdout, NULL, _IONBF, 0); /* idevicerestore prints there */
    }
    idevicerestore_set_flags(c, flags);
    idevicerestore_set_ipsw(c, g_ipsw);
    idevicerestore_set_cache_path(c, g_cache);
    if (g_ecid) idevicerestore_set_ecid(c, g_ecid);
    idevicerestore_set_progress_callback(c, progress, NULL);
    int r = idevicerestore_start(c);
    fprintf(stderr, "install: restore finished: %d\n", r);
    idevicerestore_client_free(c);
    g_result = r == 0 ? 0 : -1;
    if (g_progress) g_progress(r == 0 ? HV_INSTALL_DONE : HV_INSTALL_FAILED, 1.0, g_progress_user);
    return NULL;
}

int hv_install_start(HvVirtioUsb *usb, const char *ipsw, const char *workdir, uint64_t ecid, HvInstallProgress cb,
                     void *user) {
    if (!usb) return -1;
    snprintf(g_ipsw, sizeof g_ipsw, "%s", ipsw);
    snprintf(g_cache, sizeof g_cache, "%s", workdir);
    /* A private usbmuxd on loopback; the restore tools find it through this.
       Every session gets its own usbmuxd and port: a stopped one leaves its
       listener open until the process ends, so the next port never collides. */
    if (!g_mux_started) {
        int port = 27100 + (int)((getpid() + g_session++) % 800);
        snprintf(g_mux, sizeof g_mux, "127.0.0.1:%d", port);
    }
    setenv("USBMUXD_SOCKET_ADDRESS", g_mux, 1);
    g_ecid = ecid;
    g_progress = cb;
    g_progress_user = user;
    g_result = 1;
    hv_libusb_shim_attach(usb);
    if (!g_mux_started) {
        if (pthread_create(&g_mux_thread, NULL, mux_thread, NULL) != 0) return -1;
        g_mux_started = 1;
        usleep(300000);
    }
    if (pthread_create(&g_restore_thread, NULL, restore_thread, NULL) != 0) return -1;
    g_restore_started = 1;
    return 0;
}

/* Ends the session's restore and its usbmuxd, and lets go of the USB port so
   the machine can be released and another session (or a normal boot) start.
   The caller must not use the port after this returns 0. Waits up to timeout_ms
   for the restore to end; -1 if it is still running (leave the machine alone). */
int hv_install_stop(int timeout_ms) {
    if (!g_mux_started && !g_restore_started) {
        hv_libusb_shim_detach();
        return 0;
    }
    should_exit = 1;
    if (g_restore_started) {
        for (int t = 0; t < timeout_ms && g_result == 1; t += 10) usleep(10000);
        if (g_result == 1) return -1;
        pthread_join(g_restore_thread, NULL);
        g_restore_started = 0;
    }
    if (g_mux_started) {
        pthread_join(g_mux_thread, NULL);
        g_mux_started = 0;
    }
    hv_libusb_shim_detach();
    return 0;
}

int hv_install_result(void) { return g_result; }
