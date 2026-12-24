#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "lvgl/lvgl.h"
#include "logo.h"
#include "platform.h"

enum page { PAGE_WELCOME, PAGE_CHECK, PAGE_MODE, PAGE_WEB, PAGE_TOUCHSCREEN, PAGE_READY,
            PAGE_RUNNING, PAGE_DONE, PAGE_ERROR, PAGE_RESTORE, PAGE_KERNEL,
            PAGE_INSTALLED, PAGE_ROLLBACK, PAGE_UPDATE, PAGE_OFFLINE, PAGE_WIFI_PASS,
            PAGE_TUNNEL_WARN, PAGE_CLEANUP, PAGE_HELIX_WARN, PAGE_EMMC,
            PAGE_TOOLS, PAGE_SYSINFO, PAGE_SERIAL_WARN, PAGE_SERIAL, PAGE_MODEL,
            PAGE_FULL_ROLLBACK };
static enum page page_now;
static enum page cleanup_from;  /* the page Clean up storage was opened from */
static enum page tools_from;    /* the start page Tools was opened from */
static enum page restore_from;  /* where Restore backup was opened from */
static const char *payload_path, *backup_path, *script_path;
static const char *mode = "soc", *web = "fluidd";
static const char *touchscreen = "happy";   /* or "yes" (GrumpyScreen), "helix", "no" */
/* NULL for a real install; otherwise the install runs with
 * OC_DEMO_ROOT set to this path, so every payload script writes under
 * it instead of the real system (see payload-template/common and
 * scripts/install.sh) -- distinct from the OC_DEMO build-time flag
 * above, which fakes the whole flow for the SDL dev build and never
 * touches a filesystem at all. */
static const char *demo_root;
#define OC_DEMO_INSTALL_ROOT "/tmp/opencreator-demo"
static lv_obj_t *step_label, *title_label, *body_label, *summary_box;
static lv_obj_t *spinner, *status_label, *button_row;
static lv_obj_t *brand_label, *splash_logo, *notice_label, *progress_bar;
static lv_obj_t *log_panel, *log_view, *log_label;
static pid_t child_pid = -1;
static int child_fd = -1;
static char linebuf[1024];
static size_t line_len;
static char current_action[16];
static bool kernel_ok;
static char kernel_text[160] = "unknown";
static char installer_version[32] = "?";
/* The release's name for people ("Public Beta 0.1.0"); the
 * version above is the one-word id the install record compares. */
static char release_name[64];
static char mcu_drive[48] = "none", mcu_boards[48] = "none";
/* The printer's own hardware, from install.sh's MEMORY and EMMCDISK lines: 0 = unknown. */
static int hw_mem_mb, hw_emmc_gb;
static lv_obj_t *version_label, *tips_label;
static uint64_t running_since, splash_until;
/* The running step (from install.sh's "Running NN-name.sh" and PROGRESS
 * lines), shown next to the Log button; run_secs is the finished run's time. */
static char step_name[48];
static int step_done, step_total;
static unsigned run_secs;
/* Quit: leave the installer and let the normal boot start what is installed.
 * splash_quit is the same for the Wi-Fi splash (--wait). */
static lv_obj_t *quit_button;
static bool splash_quit;
#define OC_QUIT_FLAG "/tmp/opencreator-quit"
/* No internet (NETWORK DOWN from the check): installing is blocked and the
 * start page lists nearby Wi-Fi networks (wifi-scan) to join (wifi-connect). */
static bool online = true;
struct wifi_net { char ssid[64]; int signal; bool secured; };
static struct wifi_net wifi_nets[15];
static int wifi_count;
static bool wifi_scanned;
static char wifi_ssid[64], wifi_error[200], wifi_current[64];
static lv_obj_t *wifi_list, *wifi_ta, *wifi_back, *wifi_button;
/* One on-screen keyboard, for the Wi-Fi password and the serial number. */
static lv_obj_t *keyboard;
/* Tools: system information (the sysinfo action's INFO label|value lines,
 * also saved to the drive as INFOFILE) and the serial number (SERIAL, set
 * with serial-set). */
struct info_row { char label[32]; char value[96]; };
static struct info_row info_rows[16];
static int info_count;
static bool info_loaded, info_ok;
static char info_file[256];
/* The support-logs result (LOGFILE or its ERROR line), on the same page. */
static char logs_message[256];
static bool logs_error;
static char serial_now[40];
static bool serial_known, serial_error;
static char serial_message[200];
/* The model-set result (its last STAGE or ERROR line), shown on the model page. */
static char model_message[200];
static bool model_error;
static lv_obj_t *info_list, *serial_ta, *serial_back;
/* Tunneled asks for this long on its warning, unless already tunneled. */
#define OC_TUNNEL_WAIT 15
static char machine[32] = "unknown";
static bool model_known;
static char backup_found[512];
static char stock_found[512];
/* From the install record. When it was made by this installer version,
 * the start page offers Recovery (the full setup) or Update Configs (only
 * what changed, via the "reconfigure" action). */
static char prev_version[32], prev_mode[16], prev_web[16], prev_touch[8];
static bool installed_same, update_configs;
/* An install record from a different installer version: the start page is
 * "Update available", which reinstalls with the recorded setup. */
static bool update_available;
static bool space_low;
/* Under 384 MB of RAM (a 256 MB unit, NOHELIX): HelixScreen isn't offered. */
static bool no_helix;
/* HelixScreen is only warned against on a 256 MB printer that runs Klipper
 * itself: tunneled, Klipper and Moonraker are on the SBC and the RAM is free. */
static bool helix_low_memory(void)
{
    return no_helix && strcmp(mode, "soc") == 0;
}
/* A bigger eMMC than stock with unallocated space (EMMC, at the end of an
 * install or Update Configs): PAGE_EMMC asks before the done page. */
static bool emmc_offer, emmc_reboot, emmc_after_reconfigure;
static int emmc_disk_gb, emmc_free_gb;
/* The MCU package on the drive failed its checksum (MCUFORCE); the error
 * page offers to install again and flash it anyway (force_mcu), checked
 * against the md5sum.list inside it instead. */
static bool mcu_forceable, force_mcu;
static int space_mb;
static char warn_text[1024];
static char log_text[12288];
static size_t log_len;
/* Earlier runs' logs kept beside the current one, .1 the newest. */
#define OC_OLD_LOGS 20
static FILE *log_files[2];
/* Where to find the log afterwards, for the Log screen and the error pages. */
static const char *log_where = "";
static lv_obj_t *log_where_label;

#define OC_COLOR_BG       0x11151c
#define OC_COLOR_CARD     0x1c2430
#define OC_COLOR_TRACK    0x2c3646
#define OC_COLOR_ACCENT   0x38bdf8
#define OC_COLOR_PRIMARY  0x3b82f6
#define OC_COLOR_DANGER   0xef5350
#define OC_COLOR_WARN     0xf2c14e
#define OC_COLOR_MUTED    0x8291a6
#define OC_COLOR_TEXT     0xe6edf5
#define OC_COLOR_LOGO     0xf5f2ec

/* Steps shown in the breadcrumb depend on the branch taken: Tunnel
 * skips the web UI and touchscreen questions that SoC mode asks. */
static void step_info(enum page p, int *step, int *total)
{
    bool soc = strcmp(mode, "soc") == 0;
    *total = soc ? 5 : 4;
    switch (p) {
    case PAGE_MODE:     *step = 1; break;
    case PAGE_WEB:        *step = 2; break;
    case PAGE_TOUCHSCREEN:
    case PAGE_HELIX_WARN: *step = soc ? 3 : 2; break;
    case PAGE_TUNNEL_WARN: *step = 1; break;
    case PAGE_READY:    *step = soc ? 4 : 3; break;
    case PAGE_RUNNING:
    case PAGE_DONE:
    case PAGE_ERROR:    *step = *total; break;
    default:            *step = 0; break;
    }
}

static const char *page_icon(enum page p)
{
    switch (p) {
    case PAGE_DONE:  return LV_SYMBOL_OK;
    case PAGE_ERROR:
    case PAGE_HELIX_WARN:
    case PAGE_TUNNEL_WARN:
    case PAGE_EMMC:
    case PAGE_KERNEL: return LV_SYMBOL_WARNING;
    case PAGE_RUNNING: return LV_SYMBOL_DOWNLOAD;
    case PAGE_MODE:  return LV_SYMBOL_SETTINGS;
    case PAGE_WEB:
    case PAGE_TOUCHSCREEN: return LV_SYMBOL_EDIT;
    case PAGE_READY: return LV_SYMBOL_PLAY;
    case PAGE_RESTORE:
    case PAGE_ROLLBACK: return LV_SYMBOL_LOOP;
    case PAGE_CLEANUP: return LV_SYMBOL_TRASH;
    case PAGE_TOOLS: return LV_SYMBOL_SETTINGS;
    case PAGE_SYSINFO: return LV_SYMBOL_LIST;
    case PAGE_SERIAL: return LV_SYMBOL_EDIT;
    case PAGE_SERIAL_WARN:
    case PAGE_FULL_ROLLBACK:
    case PAGE_MODEL: return LV_SYMBOL_WARNING;
    case PAGE_UPDATE: return LV_SYMBOL_UPLOAD;
    case PAGE_OFFLINE:
    case PAGE_WIFI_PASS: return LV_SYMBOL_WIFI;
    default:         return LV_SYMBOL_HOME;
    }
}

static const char *model_name(void)
{
    if (strcmp(machine, "Creator5Pro") == 0) return "Creator 5 Pro";
    if (strcmp(machine, "Creator5") == 0) return "Creator 5";
    return "Unknown model";
}

/* The model Printer model switches to: the other one of the two. */
static const char *other_machine(void)
{
    return strcmp(machine, "Creator5Pro") == 0 ? "Creator5" : "Creator5Pro";
}

static const char *other_model_name(void)
{
    return strcmp(machine, "Creator5Pro") == 0 ? "Creator 5" : "Creator 5 Pro";
}

static void set_title(enum page p, const char *text)
{
    static char buf[176];
    snprintf(buf, sizeof(buf), "%s  %s", page_icon(p), text);
    lv_label_set_text(title_label, buf);
}

static uint64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static void set_status(const char *message)
{
    lv_label_set_text(status_label, message);
    lv_obj_set_style_text_color(status_label, lv_color_hex(OC_COLOR_ACCENT), 0);
}

/* "15-install-moonraker.sh" -> "Moonraker" for the label next to Log. */
static void set_step_name(const char *script)
{
    static const char *const names[][2] = {
        {"install-entware", "Entware"}, {"install-loopscript", "LoopScript"},
        {"install-python", "Python"}, {"install-stack", "Kalico"},
        {"install-moonraker", "Moonraker"}, {"install-timelapse", "Timelapse"},
        {"install-web", "Web UI"},
        {"install-grumpyscreen", "Touchscreen"}, {"install-helixscreen", "Touchscreen"},
        {"install-happyscreen", "Touchscreen"},
        {"install-tunnel", "Tunnel bridge"},
        {"enable-root", "Root login"}, {"enable-sftp", "SFTP"},
        {"activate-loopscript", "Activating"},
        {"flash-mcu-firmware", "MCU firmware"},
        {"flash-camera-firmware", "Camera firmware"},
    };
    const char *base = strrchr(script, '/');
    base = base ? base + 1 : script;
    const char *dash = strchr(base, '-');
    if (dash && dash - base <= 3) base = dash + 1;   /* drop the "NN-" order prefix */
    size_t len = strcspn(base, ".");
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        if (strlen(names[i][0]) == len && strncmp(base, names[i][0], len) == 0) {
            snprintf(step_name, sizeof(step_name), "%s", names[i][1]);
            return;
        }
    }
    snprintf(step_name, sizeof(step_name), "%.*s", (int)(len < 40 ? len : 40), base);
}

static void set_status_error(const char *message)
{
    lv_label_set_text(status_label, message);
    lv_obj_set_style_text_color(status_label, lv_color_hex(OC_COLOR_DANGER), 0);
}

static void refresh_log_view(void)
{
    if (lv_obj_has_flag(log_panel, LV_OBJ_FLAG_HIDDEN)) return;
    lv_label_set_text_static(log_label, log_text);
    lv_obj_update_layout(log_view);
    lv_obj_scroll_to_y(log_view, LV_COORD_MAX, LV_ANIM_OFF);
}

/* Keeps the newest output on screen and appends everything to the log file. */
static uint64_t log_synced;

static void sync_log_files(void)
{
    for (int i = 0; i < 2; i++)
        if (log_files[i]) fsync(fileno(log_files[i]));
    log_synced = now_ms();
}

static void log_line(const char *line)
{
    size_t n = strnlen(line, 512);
    if (log_len + n + 2 > sizeof(log_text)) {
        char *cut = memchr(log_text + log_len / 2, '\n', log_len - log_len / 2);
        size_t drop = cut ? (size_t)(cut - log_text) + 1 : log_len;
        memmove(log_text, log_text + drop, log_len - drop);
        log_len -= drop;
    }
    memcpy(log_text + log_len, line, n);
    log_len += n;
    log_text[log_len++] = '\n';
    log_text[log_len] = '\0';
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    bool urgent = strncmp(line, "ERROR ", 6) == 0;
    for (int i = 0; i < 2; i++) {
        if (!log_files[i]) continue;
        fprintf(log_files[i], "%04d-%02d-%02d %02d:%02d:%02d [%s] %.*s\n",
                tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour,
                tm.tm_min, tm.tm_sec, current_action, (int)n, line);
        fflush(log_files[i]);
    }
    if (urgent || now_ms() - log_synced > 2000) sync_log_files();
    refresh_log_view();
}

/* The log on the USB drive (FAT, page cache) is fsync'd so it survives the
 * drive being pulled or the printer being switched off after an error; the
 * copy on /usr/data (mounted with sync) is written through immediately. */
/* Every run starts a new opencreator-installer.log: the last run's becomes
 * opencreator-installer.1.log and so on, and the oldest is dropped. Numbered,
 * not dated: without internet the printer's clock can be wrong. */
static void rotate_logs(const char *dir)
{
    char from[512], to[512];
    snprintf(from, sizeof(from), "%s/opencreator-installer.log", dir);
    if (access(from, F_OK) != 0) return;
    snprintf(to, sizeof(to), "%s/opencreator-installer.%d.log", dir, OC_OLD_LOGS);
    unlink(to);
    for (int i = OC_OLD_LOGS - 1; i >= 0; i--) {
        if (i > 0) snprintf(from, sizeof(from), "%s/opencreator-installer.%d.log", dir, i);
        else snprintf(from, sizeof(from), "%s/opencreator-installer.log", dir);
        snprintf(to, sizeof(to), "%s/opencreator-installer.%d.log", dir, i + 1);
        rename(from, to);   /* a missing number is only a gap */
    }
}

static void open_log_file(void)
{
    char path[512];
    rotate_logs(backup_path);
#ifndef OC_DEMO
    rotate_logs("/usr/data/logs");
#endif
    snprintf(path, sizeof(path), "%s/opencreator-installer.log", backup_path);
    log_files[0] = fopen(path, "a");
    bool on_usb = log_files[0] != NULL;
    if (!log_files[0]) log_files[0] = fopen("/tmp/opencreator-installer.log", "a");
#ifndef OC_DEMO
    log_files[1] = fopen("/usr/data/logs/opencreator-installer.log", "a");
#endif
    log_where = on_usb ? "The log is on the USB drive: opencreator/backups/opencreator-installer.log"
              : log_files[1] ? "The log is on the printer: /usr/data/logs/opencreator-installer.log"
              : "The log could not be saved: the USB drive isn't writable.";
}

static void clear_buttons(void)
{
    lv_obj_clean(button_row);
}

static void show_page(enum page next);
static void format_duration(char *buf, size_t size, unsigned secs);

static void update_brand(void)
{
    static char buf[64];
    if (model_known)
        snprintf(buf, sizeof(buf), "OPENCREATOR  |  %s", model_name());
    else
        snprintf(buf, sizeof(buf), "OPENCREATOR");
    lv_label_set_text(brand_label, buf);
}

/* A version for people: this release's name, else "Installer <version>". */
static const char *release_label(const char *version)
{
    static char buf[2][96];
    static int n;
    char *out = buf[n++ % 2];
    if (release_name[0] && strcmp(version, installer_version) == 0)
        snprintf(out, sizeof(buf[0]), "%s", release_name);
    else
        snprintf(out, sizeof(buf[0]), "Installer %s", version);
    return out;
}

static void update_version(void)
{
    static char buf[352];
    char boards[64] = "", memory[48] = "";
    if (strcmp(mcu_boards, "none") != 0)
        snprintf(boards, sizeof(boards), " (boards %.8s)", mcu_boards);
    if (hw_mem_mb > 0 && hw_emmc_gb > 0)
        snprintf(memory, sizeof(memory), "%d MB, %d GB eMMC  |  ", hw_mem_mb, hw_emmc_gb);
    else if (hw_mem_mb > 0)
        snprintf(memory, sizeof(memory), "%d MB  |  ", hw_mem_mb);
    snprintf(buf, sizeof(buf), "%s  |  MCU firmware %.8s%s  |  Kernel %.40s  |  %sBuilt %s",
             release_label(installer_version), mcu_drive, boards, kernel_text, memory, __DATE__);
    lv_label_set_text(version_label, buf);
}

static void start_action(const char *action)
{
    int fds[2];
    if (pipe(fds) != 0) {
        show_page(PAGE_ERROR);
        set_status("Cannot open status pipe");
        return;
    }
    if (demo_root) setenv("OC_DEMO_ROOT", demo_root, 1);
    else unsetenv("OC_DEMO_ROOT");
    if (strcmp(action, "emmc-expand") != 0) emmc_offer = emmc_reboot = false;
    if (force_mcu) setenv("OC_IGNORE_MCU_CHECKSUM", "1", 1);
    else unsetenv("OC_IGNORE_MCU_CHECKSUM");
    force_mcu = mcu_forceable = false;
    pid_t pid = fork();
    if (pid == 0) {
        close(fds[0]);
        dup2(fds[1], STDOUT_FILENO);
        dup2(fds[1], STDERR_FILENO);
        close(fds[1]);
        execl("/bin/sh", "sh", script_path, action,
              payload_path, backup_path, mode, web, touchscreen, (char *)NULL);
        _exit(127);
    }
    close(fds[1]);
    if (pid < 0) {
        close(fds[0]);
        show_page(PAGE_ERROR);
        set_status("Cannot start installer script");
        return;
    }
    child_pid = pid;
    child_fd = fds[0];
    fcntl(child_fd, F_SETFL, fcntl(child_fd, F_GETFL, 0) | O_NONBLOCK);
    snprintf(current_action, sizeof(current_action), "%s", action);
    line_len = 0;
    if (strcmp(action, "wifi-scan") == 0) {
        wifi_count = 0;
        wifi_scanned = false;
        wifi_current[0] = '\0';
        set_status("Scanning for Wi-Fi networks...");
    } else if (strcmp(action, "wifi-connect") == 0) {
        wifi_error[0] = '\0';
    } else if (strcmp(action, "sysinfo") == 0) {
        info_count = 0;
        info_loaded = info_ok = false;
        info_file[0] = '\0';
        set_status("Reading the printer...");
    } else if (strcmp(action, "support-logs") == 0) {
        set_status("Collecting logs...");
    } else if (strcmp(action, "serial-set") == 0) {
        set_status("Saving the serial number...");
    } else if (strcmp(action, "model-set") == 0) {
        set_status("Changing the printer model...");
    } else if (strcmp(action, "check") == 0) {
        online = true;
        warn_text[0] = '\0';
        splash_until = now_ms() + 1500;
        backup_found[0] = '\0';
        stock_found[0] = '\0';
        installed_same = update_configs = update_available = space_low = false;
        prev_version[0] = '\0';
    } else {
        lv_bar_set_range(progress_bar, 0, 1);
        lv_bar_set_value(progress_bar, 0, LV_ANIM_OFF);
        step_name[0] = '\0';
        step_done = step_total = 0;
        running_since = now_ms();
        show_page(PAGE_RUNNING);
    }
}

/* Ends the installer; runFirmwareExe.sh then lets the normal boot carry on
 * into whatever is installed. Not while an install is running. */
static void quit_installer(void)
{
    if (child_pid > 0) {
        if (strcmp(current_action, "check") != 0) return;
        kill(child_pid, SIGTERM);
        waitpid(child_pid, NULL, 0);
    }
    set_status("Starting the installed firmware...");
    lv_refr_now(NULL);
    sync_log_files();
    exit(0);
}

/* Joins wifi_ssid (psk empty for an open network); the password reaches the
 * backend through the environment only and is never logged. */
static void connect_wifi(const char *psk)
{
    if (child_pid > 0) return;
    setenv("OC_WIFI_SSID", wifi_ssid, 1);
    setenv("OC_WIFI_PSK", psk, 1);
    static char body[120];
    snprintf(body, sizeof(body), "Connecting to %s...", wifi_ssid);
    lv_label_set_text(body_label, body);
    start_action("wifi-connect");
    unsetenv("OC_WIFI_PSK");
    unsetenv("OC_WIFI_SSID");
}

static void wifi_pick(lv_event_t *event)
{
    const struct wifi_net *net = lv_event_get_user_data(event);
    if (child_pid > 0) return;
    snprintf(wifi_ssid, sizeof(wifi_ssid), "%s", net->ssid);
    wifi_error[0] = '\0';
    if (!net->secured) {
        connect_wifi("");
        return;
    }
    lv_textarea_set_text(wifi_ta, "");
    show_page(PAGE_WIFI_PASS);
}

/* Writes the typed serial number (serial-set checks it again); like the
 * Wi-Fi password, it reaches the backend through the environment. */
static void save_serial(const char *serial)
{
    if (child_pid > 0) return;
    /* The field only takes letters, digits and dashes, up to 32. */
    if (strlen(serial) < 4) {
        snprintf(serial_message, sizeof(serial_message),
                 "A serial number is 4 to 32 letters, digits or dashes.");
        serial_error = true;
        show_page(PAGE_SERIAL);
        return;
    }
    setenv("OC_SERIAL", serial, 1);
    snprintf(serial_message, sizeof(serial_message), "Saving %.32s...", serial);
    serial_error = false;
    lv_label_set_text(body_label, serial_message);
    lv_obj_set_style_text_color(body_label, lv_color_hex(OC_COLOR_TEXT), 0);
    start_action("serial-set");
    unsetenv("OC_SERIAL");
}

static void keyboard_event(lv_event_t *event)
{
    lv_event_code_t code = lv_event_get_code(event);
    if (page_now == PAGE_SERIAL) {
        if (code == LV_EVENT_READY) save_serial(lv_textarea_get_text(serial_ta));
        else if (code == LV_EVENT_CANCEL) show_page(PAGE_TOOLS);
        return;
    }
    if (code == LV_EVENT_READY) connect_wifi(lv_textarea_get_text(wifi_ta));
    else if (code == LV_EVENT_CANCEL) show_page(PAGE_OFFLINE);
}

static void action_button(lv_event_t *event)
{
    const char *action = lv_event_get_user_data(event);
    if (strcmp(action, "quit") == 0) { quit_installer(); return; }
    if (strcmp(action, "splash-quit") == 0) { splash_quit = true; return; }
    if (strcmp(action, "welcome-start") == 0) { show_page(PAGE_CHECK); start_action("check"); return; }
    if (strcmp(action, "soc") == 0) { mode = "soc"; show_page(PAGE_WEB); }
    else if (strcmp(action, "tunnel") == 0) {
        if (strcmp(prev_mode, "tunnel") == 0) {
            mode = "tunnel"; web = "none"; show_page(PAGE_TOUCHSCREEN);
        } else {
            show_page(PAGE_TUNNEL_WARN);
        }
    } else if (strcmp(action, "tunnel-accept") == 0) {
        mode = "tunnel"; web = "none"; show_page(PAGE_TOUCHSCREEN);
    } else if (strcmp(action, "tunnel-back") == 0) {
        show_page(PAGE_MODE);
    } else if (strcmp(action, "mainsail") == 0 || strcmp(action, "fluidd") == 0) {
        web = action; show_page(PAGE_TOUCHSCREEN);
    } else if (strcmp(action, "touch-happy") == 0) {
        touchscreen = "happy"; show_page(PAGE_READY);
    } else if (strcmp(action, "touch-yes") == 0) {
        touchscreen = "yes"; show_page(PAGE_READY);
    } else if (strcmp(action, "touch-no") == 0) {
        touchscreen = "no"; show_page(PAGE_READY);
    } else if (strcmp(action, "touch-helix") == 0) {
        /* Only 256 MB printers running Klipper are warned; otherwise it's picked like the others. */
        if (helix_low_memory()) show_page(PAGE_HELIX_WARN);
        else { touchscreen = "helix"; show_page(PAGE_READY); }
    } else if (strcmp(action, "helix-accept") == 0) {
        touchscreen = "helix"; show_page(PAGE_READY);
    } else if (strcmp(action, "touch-back") == 0) {
        /* SoC came here from the web UI page, tunneled from the mode page. */
        show_page(strcmp(mode, "soc") == 0 ? PAGE_WEB : PAGE_MODE);
    } else if (strcmp(action, "helix-back") == 0) {
        show_page(PAGE_TOUCHSCREEN);
    } else if (strcmp(action, "emmc-skip") == 0) {
        show_page(PAGE_DONE);
    } else if (strcmp(action, "emmc-expand") == 0) {
        demo_root = NULL; start_action("emmc-expand");
    } else if (strcmp(action, "install") == 0) {
        demo_root = NULL; unsetenv("OC_SKIP_BACKUP"); start_action("install");
    } else if (strcmp(action, "install-nobackup") == 0) {
        demo_root = NULL; setenv("OC_SKIP_BACKUP", "1", 1); start_action("install");
    } else if (strcmp(action, "install-force-mcu") == 0) {
        /* Same choices and backup setting as the run that stopped. */
        force_mcu = true; start_action("install");
#ifdef OC_DEMO
    } else if (strcmp(action, "demo-install") == 0) {
        demo_root = OC_DEMO_INSTALL_ROOT; unsetenv("OC_SKIP_BACKUP"); start_action("install");
    } else if (strcmp(action, "demo-tips") == 0) {
        demo_root = OC_DEMO_INSTALL_ROOT;
        current_action[0] = '\0';   /* no child action, so poll_child never advances */
        child_pid = -1;
        show_page(PAGE_RUNNING);
#endif
    } else if (strcmp(action, "update") == 0 || strcmp(action, "update-nobackup") == 0) {
        /* Same setup as the install record, no questions asked. */
        mode = prev_mode; web = prev_web; touchscreen = prev_touch;
        demo_root = NULL;
        if (strcmp(action, "update") == 0) unsetenv("OC_SKIP_BACKUP");
        else setenv("OC_SKIP_BACKUP", "1", 1);
        start_action("install");
    } else if (strcmp(action, "update-home") == 0) show_page(PAGE_UPDATE);
    else if (strcmp(action, "recovery") == 0 || strcmp(action, "change-setup") == 0) {
        update_configs = false; show_page(PAGE_MODE);
    } else if (strcmp(action, "update-configs") == 0) {
        update_configs = true;
        mode = prev_mode; web = prev_web; touchscreen = prev_touch;
        show_page(PAGE_MODE);
    } else if (strcmp(action, "reconfigure") == 0) {
        demo_root = NULL; unsetenv("OC_SKIP_BACKUP"); start_action("reconfigure");
    } else if (strcmp(action, "home") == 0) show_page(PAGE_INSTALLED);
    else if (strcmp(action, "back") == 0) show_page(PAGE_MODE);
    else if (strcmp(action, "restore-confirm") == 0) { restore_from = page_now; show_page(PAGE_RESTORE); }
    else if (strcmp(action, "restore-back") == 0) show_page(restore_from);
    else if (strcmp(action, "recover-open") == 0) show_page(PAGE_ROLLBACK);
    else if (strcmp(action, "stock-reset-confirm") == 0) show_page(PAGE_FULL_ROLLBACK);
    else if (strcmp(action, "rollback") == 0) { demo_root = NULL; start_action("rollback"); }
    else if (strcmp(action, "stock-reset") == 0) { demo_root = NULL; start_action("stock-reset"); }
    else if (strcmp(action, "tools-open") == 0) { tools_from = page_now; show_page(PAGE_TOOLS); }
    else if (strcmp(action, "tools-back") == 0) show_page(tools_from);
    else if (strcmp(action, "tools") == 0) show_page(PAGE_TOOLS);
    else if (strcmp(action, "sysinfo-open") == 0) {
        logs_message[0] = '\0';
        show_page(PAGE_SYSINFO);
    } else if (strcmp(action, "sysinfo-refresh") == 0) {
        if (child_pid > 0) return;
        logs_message[0] = '\0';
        info_loaded = false;
        show_page(PAGE_SYSINFO);
    } else if (strcmp(action, "support-logs") == 0) {
        if (child_pid > 0) return;
        snprintf(logs_message, sizeof(logs_message), "Saving the logs to the USB drive...");
        logs_error = false;
        start_action("support-logs");
        show_page(PAGE_SYSINFO);
    } else if (strcmp(action, "serial-open") == 0) {
        show_page(PAGE_SERIAL_WARN);
    } else if (strcmp(action, "serial-edit") == 0) {
        serial_message[0] = '\0';
        serial_error = false;
        lv_textarea_set_text(serial_ta, serial_known ? serial_now : "");
        show_page(PAGE_SERIAL);
    } else if (strcmp(action, "model-open") == 0) {
        model_message[0] = '\0';
        show_page(PAGE_MODEL);
    } else if (strcmp(action, "model-set") == 0) {
        if (child_pid > 0 || !model_known) return;
        setenv("OC_MODEL", other_machine(), 1);
        start_action("model-set");
        unsetenv("OC_MODEL");
    }
    else if (strcmp(action, "cleanup-confirm") == 0) { cleanup_from = page_now; show_page(PAGE_CLEANUP); }
    else if (strcmp(action, "cleanup-back") == 0) show_page(cleanup_from);
    else if (strcmp(action, "cleanup") == 0) { demo_root = NULL; start_action("cleanup"); }
    else if (strcmp(action, "wifi-rescan") == 0) { if (child_pid < 0) start_action("wifi-scan"); show_page(PAGE_OFFLINE); }
    else if (strcmp(action, "wifi-back") == 0) show_page(PAGE_OFFLINE);
    else if (strcmp(action, "wifi-open") == 0) {
        if (child_pid > 0) return;
        wifi_scanned = false;
        show_page(PAGE_OFFLINE);
    }
    else if (strcmp(action, "start") == 0)
        show_page(!online ? PAGE_OFFLINE
                  : installed_same && model_known ? PAGE_INSTALLED
                  : update_available && model_known ? PAGE_UPDATE : PAGE_MODE);
    else if (strcmp(action, "restore") == 0) { demo_root = NULL; start_action("restore"); }
    else if (strcmp(action, "restart") == 0) {
        demo_root = NULL; show_page(PAGE_CHECK); start_action("check");
    } else if (strcmp(action, "log-open") == 0) {
        lv_label_set_text_static(log_where_label, log_where);
        lv_obj_clear_flag(log_panel, LV_OBJ_FLAG_HIDDEN);
        refresh_log_view();
    } else if (strcmp(action, "log-close") == 0) {
        lv_obj_add_flag(log_panel, LV_OBJ_FLAG_HIDDEN);
    }
}

static lv_obj_t *make_button(lv_obj_t *parent, const char *text, const char *action,
                             bool primary, lv_coord_t w, lv_coord_t h)
{
    lv_obj_t *button = lv_btn_create(parent);
    lv_obj_set_size(button, w, h);
    lv_obj_set_style_radius(button, 10, 0);
    lv_obj_set_style_bg_color(button,
        lv_color_hex(primary ? OC_COLOR_PRIMARY : OC_COLOR_CARD), 0);
    lv_obj_set_style_border_width(button, 1, 0);
    lv_obj_set_style_border_color(button,
        lv_color_hex(primary ? OC_COLOR_PRIMARY : OC_COLOR_TRACK), 0);
    lv_obj_add_event_cb(button, action_button, LV_EVENT_CLICKED, (void *)action);
    lv_obj_t *label = lv_label_create(button);
    lv_label_set_text(label, text);
    lv_obj_set_style_text_color(label,
        lv_color_hex(primary ? 0xffffff : OC_COLOR_TEXT), 0);
    lv_obj_center(label);
    return button;
}

/* "Back", "No", "Restore", "Mainsail" and "Install without backup" are
 * secondary; every other action is the page's primary (forward-moving) action. */
static lv_obj_t *add_button(const char *text, const char *action)
{
    bool secondary = strcmp(action, "back") == 0 || strcmp(action, "touch-no") == 0 ||
                     strcmp(action, "touch-yes") == 0 ||
                     strcmp(action, "touch-helix") == 0 || strcmp(action, "helix-back") == 0 ||
                     strcmp(action, "tunnel-back") == 0 ||
                     strcmp(action, "home") == 0 || strcmp(action, "recovery") == 0 ||
                     strcmp(action, "recover-open") == 0 || strcmp(action, "start") == 0 ||
                     strcmp(action, "restore-back") == 0 ||
                     strcmp(action, "rollback") == 0 ||
                     strcmp(action, "restore-confirm") == 0 || strcmp(action, "touch-back") == 0 ||
                     strcmp(action, "install-nobackup") == 0 ||
                     strcmp(action, "update-nobackup") == 0 ||
                     strcmp(action, "update-home") == 0 || strcmp(action, "change-setup") == 0 ||
                     strcmp(action, "cleanup-confirm") == 0 || strcmp(action, "cleanup-back") == 0 ||
                     strcmp(action, "tools-open") == 0 || strcmp(action, "tools-back") == 0 ||
                     strcmp(action, "tools") == 0 ||
                     strcmp(action, "emmc-skip") == 0;
    lv_obj_t *b = make_button(button_row, text, action, !secondary, 220, 58);
    lv_obj_fade_in(b, 160, 60);
    return b;
}

/* Greyed out and not clickable. */
static void disable_button(lv_obj_t *button)
{
    lv_obj_add_state(button, LV_STATE_DISABLED);
    lv_obj_set_style_bg_color(button, lv_color_hex(OC_COLOR_TRACK), LV_STATE_DISABLED);
    lv_obj_set_style_border_width(button, 0, LV_STATE_DISABLED);
    lv_obj_set_style_text_color(lv_obj_get_child(button, 0), lv_color_hex(OC_COLOR_MUTED), 0);
}

static void add_summary_row(const char *label, const char *value)
{
    lv_obj_t *row = lv_label_create(summary_box);
    static char buf[128];
    snprintf(buf, sizeof(buf), "%s  " LV_SYMBOL_RIGHT "  %s", label, value);
    lv_label_set_text(row, buf);
    lv_obj_set_style_text_color(row, lv_color_hex(OC_COLOR_TEXT), 0);
    lv_obj_set_style_pad_bottom(row, 6, 0);
}

/* "Yes, delete" on the cleanup page only works after a 10 s countdown. */
#define OC_CONFIRM_WAIT 10
static lv_timer_t *confirm_timer;
static lv_obj_t *confirm_button;
static const char *confirm_text;
static int confirm_left;

static void confirm_label(void)
{
    static char buf[64];
    if (confirm_left > 0)
        snprintf(buf, sizeof(buf), "%s (%d)", confirm_text, confirm_left);
    else
        snprintf(buf, sizeof(buf), "%s", confirm_text);
    lv_label_set_text(lv_obj_get_child(confirm_button, 0), buf);
}

static void stop_confirm_timer(void)
{
    if (confirm_timer) lv_timer_del(confirm_timer);
    confirm_timer = NULL;
    confirm_button = NULL;
}

static void confirm_tick(lv_timer_t *timer)
{
    (void)timer;
    if (--confirm_left > 0) { confirm_label(); return; }
    confirm_label();
    lv_obj_clear_state(confirm_button, LV_STATE_DISABLED);
    lv_obj_set_style_text_color(lv_obj_get_child(confirm_button, 0), lv_color_hex(0xffffff), 0);
    stop_confirm_timer();
}

/* A primary button that is greyed out for SECONDS. */
static void add_confirm_button_wait(const char *text, const char *action, int seconds)
{
    confirm_text = text;
    confirm_button = add_button(text, action);
    disable_button(confirm_button);
    confirm_left = seconds;
    confirm_label();
    confirm_timer = lv_timer_create(confirm_tick, 1000, NULL);
}

static void add_confirm_button(const char *text, const char *action)
{
    add_confirm_button_wait(text, action, OC_CONFIRM_WAIT);
}

static const char *touch_name(const char *value)
{
    if (strcmp(value, "happy") == 0) return "HappyScreen";
    if (strcmp(value, "yes") == 0) return "GrumpyScreen";
    if (strcmp(value, "helix") == 0) return "HelixScreen";
    return "None";
}

/* Restore backup and the rollbacks to stock, behind one button on the start pages. */
static void add_recover_button(void)
{
    if (backup_found[0] || model_known)
        add_button(LV_SYMBOL_LOOP "  Restore or rollback", "recover-open");
}

/* Tools (system information, serial number, Clean up storage) on the start pages. */
static void add_tools_button(void)
{
    add_button(LV_SYMBOL_SETTINGS "  Tools", "tools-open");
}

/* Tips & tricks shown during the (long) install. */
static const char *const install_tips[] = {
    "Tip: the install is safe to leave alone. Just don't power off.",
    "Tip: a wired network is more reliable than Wi-Fi for the download.",
    "Tip: everything stock is backed up first -- you can roll back any time.",
    "Tip: the live Log (top right) shows exactly which step is running.",
    "Tip: Klipper, Moonraker and the web UI are installed one after another.",
    "Tip: once done, open the printer's IP in your browser to reach the web UI.",
    "Tip: the touchscreen UI starts automatically after the first reboot.",
    "Tip: MCU firmware is flashed last -- that's normal, it takes a moment.",
    "Tip: keep the printer powered and idle until you see the Done page.",
    "Tip: you can rename your printer later in the web UI settings.",
    "Tip: a good first print is a benchy.",
    "Tip: keep your USB stick handy for backups.",
    "Tip: you can use OrcaSlicer instead of FlashStudio.",
    "Tip: set your filaments in AFC!",
    "Fun fact: OpenCreator is real.",
    "Tip: recalibrate offsets if you're first layer is bad, your nozzle might be bent.",
    "Tip: check if your nozzle is bent if you get bad seperation",
    "Fun fact: OpenCreator was started because someone got root.",
    "Fun fact: Talk about OpenCreator, spread it to the world!",
    "Tip: ever in doubt, calibrate.",
    "Tip: if you have any issues, join the Discord.",
    "Fun fact: Klipper runs the motion math on a separate MCU for precision.",
    "Fun fact: this printer has 4 MCUs, and a fifth that could be used for AI detection...",
    "Fun fact: you can download plugins like AI detection and Shake & Tune via the plugin marketplace.",
    "Tip: you can reboot the printer via reboot command or host menu.",
    "Fun fact: if you break your printer, it wont work.",
    "Tip: don't watch, just leave and you'll come back to a ready printer for a reboot into CFW.",
    "Fun fact: CFW means custom firmware.",
    "Tip: SSH in as opencreator, password FlashForge2026 -- change it afterwards.",
    "Tip: oc-plugin search lists the plugins you can install from the catalog.",
    "Tip: oc-plugin install <id> installs a plugin, oc-plugin remove <id> removes it.",
    "Tip: updates for Kalico, Moonraker and plugins show up in Fluidd's update manager.",
    "Tip: prefer HappyScreen, GrumpyScreen or HelixScreen? oc-switchscreen swaps the touchscreen UI.",
    "Tip: in GrumpyScreen, long-press a file to start it, so scrolling never starts a print.",
    "Tip: tool offset calibration preheats the heads and bed, then turns them off again.",
    "Tip: remove the build plate before tool offset calibration -- it checks for you.",
    "Tip: after a Klipper restart, give the docks a minute before homing.",
    "Tip: a Raspberry Pi can run Klipper for the printer in tunneled mode.",
    "Tip: put in a bigger eMMC? The eMMC expand plugin grows /usr/data to fill it.",
    "Tip: MCLIB_RIPPLE_CALIBRATE measures and cancels motor vibration on X and Y.",
    "Tip: an MCU communication error? Grab klippy.log before restarting and ask on Discord.",
    "Tip: FIRMWARE_RESTART reloads printer.cfg and resets the MCUs without a reboot.",
    "Tip: the camera stream is at the printer's IP, in Fluidd's camera panel.",
    "Tip: SAVE_CONFIG writes calibration results into printer.cfg and restarts Klipper.",
    "Tip: put your own changes in a separate .cfg and [include] it, so updates don't clash.",
    "Tip: the Fluidd console has autocomplete -- type part of a command and press Tab.",
    "Tip: HELP in the console lists every G-code command Klipper knows.",
    "Tip: Fluidd's dashboard cards can be rearranged -- drag them where you like.",
    "Tip: Moonraker lets OrcaSlicer upload and start prints straight from the slicer.",
    "Tip: in OrcaSlicer, add the printer as Klipper/Moonraker with the printer's IP.",
    "Tip: the bed mesh is saved in printer.cfg, so it survives a reboot.",
    "Tip: re-run the bed mesh after moving the printer or swapping the build plate.",
    "Tip: input shaper calibration makes fast prints smoother. Shake&Tune draws the graphs.",
    "Tip: pressure advance is set per filament -- tune it once for each material.",
    "Tip: a clean build plate is the easiest first-layer fix. Wash it with dish soap.",
    "Tip: dry your filament. Wet filament strings, pops and prints weak.",
    "Tip: PLA likes a cool chamber; ABS and ASA like it warm and closed.",
    "Tip: check tool offsets after swapping a nozzle or a print head.",
    "Tip: each of the four heads has its own offset -- calibrate them all together.",
    "Tip: AFC tracks which filament is in which tool, set it once and slice by tool.",
    "Tip: name your filaments in AFC so the slicer and the printer agree on colors.",
    "Tip: purge less by putting similar colors on neighbouring tools in the slicer.",
    "Tip: a toolchanger needs no purge tower for tool changes -- each head has its own nozzle.",
    "Tip: unused heads cool down while parked, so they don't ooze on the dock.",
    "Tip: TURN_OFF_HEATERS switches every heater off at once.",
    "Tip: M112 is the emergency stop. FIRMWARE_RESTART brings the printer back.",
    "Tip: G28 homes all axes. Home before moving the toolhead by hand in the UI.",
    "Tip: Klipper's log is klippy.log; Moonraker's is moonraker.log. Both are in Fluidd.",
    "Tip: Fluidd's Machine page lets you edit printer.cfg and download logs.",
    "Tip: read the changelog before updating, so you know what changed.",
    "Tip: don't update in the middle of a print -- wait until it's done.",
    "Tip: Spoolman tracks how much filament is left on each spool. There's a plugin for it.",
    "Tip: notifications to Discord, Telegram and more? Try the Notifier plugin.",
    "Tip: Samba Share puts /usr/data on your network to copy files easily.",
    "Tip: OctoEverywhere gives you remote access to the printer from anywhere.",
    "Tip: Printer Buddy Lite watches prints for failures, right on the printer.",
    "Tip: plugins live in /usr/data/opencreator/plugins and survive updates.",
    "Tip: oc-plugin list shows what's installed, oc-plugin update updates it all.",
    "Tip: oc-plugin logs <id> shows what a plugin has been doing.",
    "Tip: Entware adds extra Linux tools: opkg install <package> once it's set up.",
    "Tip: /usr/data holds your files, configs and plugins. Back it up now and then.",
    "Tip: a static IP (or a DHCP reservation) makes the printer easy to find.",
    "Tip: 2.4 GHz Wi-Fi reaches further; keep the printer close to the router.",
    "Tip: the stock firmware is kept, so going back to stock is always an option.",
    "Tip: tunneled mode moves Klipper to a Pi, freeing the printer's own CPU.",
    "Tip: don't run heavy plugins in SoC mode while printing fast -- the CPU is small.",
    "Tip: a print that stops with 'Timer too close' usually means the host was overloaded.",
    "Tip: 'Lost communication with MCU' right after heating? Check the power supply.",
    "Tip: the chamber heater on the Pro needs the doors closed to work well.",
    "Tip: keep the dock pins clean -- dust there causes failed tool pickups.",
    "Tip: a failed tool pickup? Check the head sits flat in its dock.",
    "Tip: lubricate the rods and lead screws now and then, sparingly.",
    "Tip: belts that are too loose or too tight both hurt print quality.",
    "Tip: first print after install? Start with something small to check everything.",
    "Tip: the Discord has a channel for showing off prints. Share yours!",
    "Tip: found a bug? Report it with your klippy.log, it helps a lot.",
    "Tip: OpenCreator is made by volunteers. Be nice in the support channels.",
    "Fun fact: Kalico is a Klipper fork with extra features, and it's what runs here.",
    "Fun fact: the printer's main chip is an Ingenic X2600, a MIPS processor.",
    "Fun fact: the four MCUs are the mainboard, eboard, eheaterboard and levelboard.",
    "Fun fact: Fluidd is just a web page, served by the printer itself.",
    "Fun fact: Moonraker is the API between Klipper and everything else.",
    "Fun fact: G-code dates back to the 1950s, from early NC milling machines.",
    "Fun fact: Klipper was first released in 2016.",
    "Fun fact: 'benchy' is short for 3DBenchy, a boat made to test printers.",
    "Fun fact: a toolchanger can print four materials in one print with almost no waste.",

};
#define TIP_COUNT (sizeof(install_tips) / sizeof(install_tips[0]))

/* Rare tips: each has a low chance of appearing. */
static const char *const rare_tips[] = {
    "Fun fact: OpenCreator is open source -- contributions welcome!",
    "Rare tip: you found a rare tip! Lucky you.",
    "Fun fact: MY DOG IS ON MY KEYBOARD PLS HASDFHASDFHUIO!111!!11",
    "Fun fact: Sonic Mania and DOOM plays on this printer at 60 FPS.",
    "Fun fact: deez nuts",
    "Fun fact: this was developed in like 6+ months.",
    "Fun fact: your princess is in another castle.",
    "Rare tip: if you break a nozzle, support might give you a new one.",
    "Fun fact: you're taking too long!",
    "Fun tip: tip fact."
};
#define RARE_COUNT (sizeof(rare_tips) / sizeof(rare_tips[0]))

static uint64_t tip_rng = 0x9e3779b97f4a7c15ULL;
static unsigned tip_next_rand(void)
{
    tip_rng ^= tip_rng << 13; tip_rng ^= tip_rng >> 7; tip_rng ^= tip_rng << 17;
    return (unsigned)(tip_rng >> 32);
}

static uint64_t tip_last_ms;

/* Shuffle bag: every common tip shows once before any repeats. */
static unsigned tip_bag[TIP_COUNT];
static unsigned tip_bag_pos = TIP_COUNT;   /* empty -> refill on first use */

static void tip_bag_shuffle(void)
{
    for (unsigned i = 0; i < TIP_COUNT; i++) tip_bag[i] = i;
    for (unsigned i = TIP_COUNT; i > 1; i--) {
        unsigned j = tip_next_rand() % i;
        unsigned tmp = tip_bag[i - 1]; tip_bag[i - 1] = tip_bag[j]; tip_bag[j] = tmp;
    }
    tip_bag_pos = 0;
}

static void rotate_tip(void)
{
    if (!tips_label) return;
    const char *text;
    /* 1% chance of a rare tip, otherwise the next common tip from the shuffle bag. */
    if (tip_next_rand() % 100 < 1) {
        text = rare_tips[tip_next_rand() % RARE_COUNT];
    } else {
        if (tip_bag_pos >= TIP_COUNT) tip_bag_shuffle();
        text = install_tips[tip_bag[tip_bag_pos++]];
    }
    lv_label_set_text(tips_label, text);
    lv_obj_fade_in(tips_label, 300, 0);
}

static void show_page(enum page next)
{
    /* "Tap a network to join it" and the scan results belong to the Wi-Fi pages. */
    if ((page_now == PAGE_OFFLINE || page_now == PAGE_WIFI_PASS) &&
        next != PAGE_OFFLINE && next != PAGE_WIFI_PASS)
        set_status("");
    page_now = next;
    stop_confirm_timer();
    clear_buttons();
    lv_obj_add_flag(summary_box, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(spinner, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(progress_bar, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(splash_logo, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(tips_label, LV_OBJ_FLAG_HIDDEN);
    lv_obj_clean(summary_box);
    if (next == PAGE_WELCOME) lv_obj_add_flag(version_label, LV_OBJ_FLAG_HIDDEN);
    else lv_obj_clear_flag(version_label, LV_OBJ_FLAG_HIDDEN);

    int step, total;
    step_info(next, &step, &total);
    static char step_buf[32];
    if (step > 0 && step < total) {
        snprintf(step_buf, sizeof(step_buf), "Step %d of %d", step, total);
    } else {
        step_buf[0] = '\0';
    }
    if ((next == PAGE_DONE || next == PAGE_ERROR) && strcmp(current_action, "check") != 0) {
        char took[16];
        format_duration(took, sizeof(took), run_secs);
        snprintf(step_buf, sizeof(step_buf), "%s %s",
                 next == PAGE_DONE ? "Finished in" : "Stopped after", took);
    }
    lv_label_set_text(step_label, step_buf);
    /* Fade the new page's title and body in on every transition. */
    lv_obj_fade_in(title_label, 120, 0);
    lv_obj_fade_in(body_label, 160, 30);
    /* Quit only on the start pages, never during or after an install. */
    bool start_page = next == PAGE_WELCOME || next == PAGE_MODE || next == PAGE_INSTALLED || next == PAGE_UPDATE ||
                      next == PAGE_KERNEL || next == PAGE_OFFLINE || next == PAGE_WIFI_PASS;
    lv_obj_add_flag(wifi_list, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(wifi_ta, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(keyboard, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(wifi_back, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(info_list, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(serial_ta, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(serial_back, LV_OBJ_FLAG_HIDDEN);
    lv_obj_set_style_text_color(body_label, lv_color_hex(OC_COLOR_TEXT), 0);
    /* Pages whose keyboard or warning covers the status line. */
    if (next == PAGE_WIFI_PASS || next == PAGE_SERIAL || next == PAGE_SERIAL_WARN ||
        next == PAGE_MODEL || next == PAGE_HELIX_WARN || next == PAGE_TUNNEL_WARN ||
        next == PAGE_CLEANUP || next == PAGE_EMMC || next == PAGE_FULL_ROLLBACK)
        lv_obj_add_flag(status_label, LV_OBJ_FLAG_HIDDEN);
    else lv_obj_clear_flag(status_label, LV_OBJ_FLAG_HIDDEN);
    if (start_page) lv_obj_clear_flag(quit_button, LV_OBJ_FLAG_HIDDEN);
    else lv_obj_add_flag(quit_button, LV_OBJ_FLAG_HIDDEN);
    /* Wi-Fi: on the start pages, to switch networks even while online. */
    bool wifi_shown = start_page && next != PAGE_OFFLINE && next != PAGE_WIFI_PASS;
    if (wifi_shown) lv_obj_clear_flag(wifi_button, LV_OBJ_FLAG_HIDDEN);
    else lv_obj_add_flag(wifi_button, LV_OBJ_FLAG_HIDDEN);
    lv_obj_align(step_label, LV_ALIGN_TOP_RIGHT,
                 wifi_shown ? -328 : start_page ? -226 : -124, 18);
    bool emmc_running = strcmp(current_action, "emmc-expand") == 0;
    bool restoring = strcmp(current_action, "restore") == 0;
    bool reconfiguring = strcmp(current_action, "reconfigure") == 0 ||
                         (emmc_running && emmc_after_reconfigure);
    bool full_rollback = strcmp(current_action, "stock-reset") == 0;
    bool rolling_back = full_rollback || strcmp(current_action, "rollback") == 0;
    bool cleaning = strcmp(current_action, "cleanup") == 0;

    switch (next) {
    case PAGE_WELCOME:
        set_title(next, "Welcome to OpenCreator");
        lv_label_set_text(body_label,
            "A fresh Klipper experience for your Creator 5.\n\n"
            "Sets up Kalico, a web interface, and a touchscreen UI. "
            "Everything is backed up first.\n\n"
            "Also usable as a recovery environment.\n\n"
            "Tap Get started to check your printer and begin.");
        lv_obj_clear_flag(splash_logo, LV_OBJ_FLAG_HIDDEN);
        lv_obj_fade_in(splash_logo, 500, 150);
        add_button("Get started", "welcome-start");
        break;
    case PAGE_CHECK:
        set_title(next, "OpenCreator installer");
        lv_label_set_text(body_label, "Checking the printer...");
        lv_obj_clear_flag(splash_logo, LV_OBJ_FLAG_HIDDEN);
        break;
    case PAGE_KERNEL:
        set_title(next, "Unsupported FlashForge firmware");
        {
            static char buf[480];
            snprintf(buf, sizeof(buf),
                     "This printer's kernel package is %s. OpenCreator needs kernel package "
                     "2.0.1 to 2.0.8 to enable legacy NaN for Entware (FlashForge 1.7.8 to 2.0.0 have one). "
                     "Install a stock FlashForge update, then run this installer again. "
                     "Nothing has been changed.", kernel_text);
            lv_label_set_text(body_label, buf);
        }
        add_button("Check again", "restart");
        add_tools_button();
        break;
    case PAGE_OFFLINE:
        /* Also the Wi-Fi page while online (header Wi-Fi button). */
        if (online) {
            set_title(next, "Wi-Fi");
            lv_label_set_text(body_label,
                "The printer is online. Pick another network to switch to it.");
        } else {
            set_title(next, "No internet connection");
            lv_label_set_text(body_label,
                "OpenCreator downloads everything it installs, so the printer needs internet. "
                "Pick your Wi-Fi network, or Quit to start the printer normally.");
        }
        lv_obj_clean(wifi_list);
        lv_obj_clear_flag(wifi_list, LV_OBJ_FLAG_HIDDEN);
        if (!wifi_scanned && child_pid < 0) start_action("wifi-scan");
        if (!wifi_scanned) {
            lv_list_add_text(wifi_list, "Scanning for networks...");
        } else if (wifi_count == 0) {
            lv_list_add_text(wifi_list, "No networks found. Move closer to the router, then scan again.");
            set_status("No Wi-Fi networks found");
        } else {
            for (int i = 0; i < wifi_count; i++) {
                static char rows[15][96];
                const struct wifi_net *net = &wifi_nets[i];
                const char *strength = net->signal >= -60 ? "strong"
                                     : net->signal >= -72 ? "good" : "weak";
                snprintf(rows[i], sizeof(rows[i]), "%.63s   (%s%s%s)", net->ssid,
                         strcmp(net->ssid, wifi_current) == 0 ? "connected, " : "", strength,
                         net->secured ? "" : ", open");
                lv_obj_t *row = lv_list_add_btn(wifi_list, LV_SYMBOL_WIFI, rows[i]);
                lv_obj_add_event_cb(row, wifi_pick, LV_EVENT_CLICKED, (void *)net);
            }
            set_status("Tap a network to join it");
        }
        if (online) add_button("Back", "start");
        add_button(LV_SYMBOL_REFRESH "  Scan again", "wifi-rescan");
        /* Tools only without internet; online this is just the Wi-Fi switcher. */
        if (!online) add_tools_button();
        break;
    case PAGE_WIFI_PASS:
        {
            static char title[96], body[240];
            snprintf(title, sizeof(title), "Wi-Fi password for %s", wifi_ssid);
            set_title(next, title);
            snprintf(body, sizeof(body), "%s", wifi_error[0] ? wifi_error
                     : "Type the password, then press " LV_SYMBOL_OK " on the keyboard.");
            lv_label_set_text(body_label, body);
            lv_obj_set_style_text_color(body_label, lv_color_hex(wifi_error[0]
                ? OC_COLOR_DANGER : OC_COLOR_TEXT), 0);
            lv_keyboard_set_textarea(keyboard, wifi_ta);
            lv_keyboard_set_mode(keyboard, LV_KEYBOARD_MODE_TEXT_LOWER);
            lv_obj_clear_flag(wifi_ta, LV_OBJ_FLAG_HIDDEN);
            lv_obj_clear_flag(keyboard, LV_OBJ_FLAG_HIDDEN);
            lv_obj_clear_flag(wifi_back, LV_OBJ_FLAG_HIDDEN);
        }
        break;
    case PAGE_TOOLS:
        set_title(next, "Tools");
        lv_label_set_text(body_label,
            "System information shows the printer's model, serial number, RAM, storage and "
            "versions. It can also save the printer's logs to the USB drive.\n\n"
            "Serial number sets the one the stock firmware reports, for example after a mod "
            "or a repair reset it. It's on the label on the back of the printer.\n\n"
            "Printer model switches the printer between Creator 5 and Creator 5 Pro, for "
            "hardware that was converted.");
        add_button("Back", "tools-back");
        add_button(LV_SYMBOL_LIST "  System information", "sysinfo-open");
        add_button(LV_SYMBOL_EDIT "  Serial number", "serial-open");
        if (model_known) add_button(LV_SYMBOL_SHUFFLE "  Printer model", "model-open");
        add_button(LV_SYMBOL_TRASH "  Clean up storage", "cleanup-confirm");
        break;
    case PAGE_SERIAL_WARN:
        set_title(next, "Changing the serial number is dangerous");
        lv_label_set_text(body_label,
            "The stock firmware identifies this printer by its serial number: it sends it with "
            "cloud print jobs, and slicers on the network connect with it and the check code. "
            "A wrong serial number can break FlashForge's app, cloud printing and slicer "
            "connections on the stock firmware, and the installer cannot check that it's "
            "right.\n\n"
            "Only change it when it is wrong, for example after a mod or a repair reset it.");
        lv_label_set_text_static(notice_label,
            LV_SYMBOL_WARNING "  Only enter the serial number printed on the label on the back "
            "of THIS printer. Never copy another printer's serial number. OpenCreator takes no "
            "responsibility for anything this breaks. The old file is saved to the USB drive.");
        lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
        add_button("Back", "tools");
        add_confirm_button(LV_SYMBOL_WARNING "  I understand", "serial-edit");
        break;
    case PAGE_MODEL:
        set_title(next, "Change the printer model?");
        {
            static char body[600];
            snprintf(body, sizeof(body),
                     "This printer is set up as a %s. Changing it to a %s rewrites MACHINE and PID "
                     "in the stock boot script (/usr/prog/app_startup.sh). At its next start "
                     "OpenCreator loads the %s config (%s); FlashForge USB updates look for %s "
                     "update files, and Full rollback downloads that model's firmware.",
                     model_name(), other_model_name(), other_model_name(),
                     strcmp(other_machine(), "Creator5Pro") == 0
                         ? "with the chamber heater, chamber fans and aux fan"
                         : "without the chamber heater, chamber fans or aux fan",
                     other_model_name());
            if (model_message[0]) {
                /* After a change, the result: the model above is already the new one. */
                snprintf(body, sizeof(body), "%s", model_message);
                lv_obj_set_style_text_color(body_label, lv_color_hex(model_error
                    ? OC_COLOR_DANGER : OC_COLOR_TEXT), 0);
            }
            lv_label_set_text(body_label, body);
        }
        lv_label_set_text_static(notice_label,
            LV_SYMBOL_WARNING "  Only change this if the hardware really is the other model. The "
            "wrong model drives hardware that isn't there or leaves fitted hardware unused. "
            "FlashForge's firmwareExe stays the old model's until a Full rollback. The old boot "
            "scripts are saved to the USB drive.");
        lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
        add_button("Back", "tools");
        if (!model_message[0] || model_error) {
            static char change[64];
            snprintf(change, sizeof(change), LV_SYMBOL_SHUFFLE "  Change to %s", other_model_name());
            add_confirm_button(change, "model-set");
        }
        break;
    case PAGE_SYSINFO:
        set_title(next, "System information");
        if (!info_loaded && child_pid < 0) start_action("sysinfo");
        {
            static char body[320];
            if (logs_message[0])
                snprintf(body, sizeof(body), "%s", logs_message);
            else if (!info_loaded)
                snprintf(body, sizeof(body), "Reading the printer...");
            else if (!info_ok)
                snprintf(body, sizeof(body), "Not everything could be read: open the Log for details.");
            else if (info_file[0])
                snprintf(body, sizeof(body), "Also saved to the USB drive: %.250s", info_file);
            else
                snprintf(body, sizeof(body), "The USB drive isn't writable, so this wasn't saved to it.");
            lv_label_set_text(body_label, body);
            if (logs_message[0] ? logs_error : info_loaded && !info_ok)
                lv_obj_set_style_text_color(body_label, lv_color_hex(OC_COLOR_DANGER), 0);
        }
        lv_obj_clean(info_list);
        lv_obj_clear_flag(info_list, LV_OBJ_FLAG_HIDDEN);
        for (int i = 0; i < info_count; i++) {
            lv_obj_t *row = lv_label_create(info_list);
            lv_obj_set_width(row, lv_pct(100));
            lv_label_set_long_mode(row, LV_LABEL_LONG_WRAP);
            lv_label_set_text_fmt(row, "%s  " LV_SYMBOL_RIGHT "  %s", info_rows[i].label,
                                  info_rows[i].value);
            lv_obj_set_style_text_color(row, lv_color_hex(OC_COLOR_TEXT), 0);
        }
        add_button("Back", "tools");
        add_button(LV_SYMBOL_REFRESH "  Refresh", "sysinfo-refresh");
        add_button(LV_SYMBOL_SAVE "  Save logs to USB", "support-logs");
        break;
    case PAGE_SERIAL:
        set_title(next, "Serial number");
        if (!serial_known && child_pid < 0) start_action("sysinfo");
        {
            static char body[240];
            if (serial_message[0])
                snprintf(body, sizeof(body), "%s", serial_message);
            else
                snprintf(body, sizeof(body), "Current: %s. Type the one on the label on the back "
                         "of the printer, then press " LV_SYMBOL_OK ".",
                         !serial_known ? "reading..." : serial_now[0] ? serial_now : "not set");
            lv_label_set_text(body_label, body);
            lv_obj_set_style_text_color(body_label, lv_color_hex(serial_error
                ? OC_COLOR_DANGER : OC_COLOR_TEXT), 0);
        }
        if (serial_known && !lv_textarea_get_text(serial_ta)[0])
            lv_textarea_set_text(serial_ta, serial_now);
        lv_keyboard_set_textarea(keyboard, serial_ta);
        lv_keyboard_set_mode(keyboard, LV_KEYBOARD_MODE_TEXT_UPPER);
        lv_obj_clear_flag(serial_ta, LV_OBJ_FLAG_HIDDEN);
        lv_obj_clear_flag(keyboard, LV_OBJ_FLAG_HIDDEN);
        lv_obj_clear_flag(serial_back, LV_OBJ_FLAG_HIDDEN);
        break;
    case PAGE_TUNNEL_WARN:
        set_title(next, "Tunneled mode: read this first");
        lv_label_set_text(body_label,
            "Tunneled mode moves Klipper off the printer onto your own SBC, connected by "
            "one USB cable. The printer only forwards its boards to the SBC.");
        lv_label_set_text_static(notice_label,
            LV_SYMBOL_WARNING "  You must read the OpenCreator docs (OpenCreator for SBC) "
            "and have a compatible device: an SBC with USB gadget mode, such as a Pi Zero 2 W "
            "or a Pi 4/5 on its USB-C port. Without these, your printer will not work.");
        lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
        add_button("Back", "tunnel-back");
        add_confirm_button_wait(LV_SYMBOL_OK "  I understand", "tunnel-accept", OC_TUNNEL_WAIT);
        break;
    case PAGE_UPDATE:
        {
            static char title[160], from_to[96], setup[96];
            bool tunnel = strcmp(prev_mode, "tunnel") == 0;
            snprintf(title, sizeof(title), "Update available:  %s  " LV_SYMBOL_RIGHT "  %s",
                     prev_version, release_name[0] ? release_name : installer_version);
            set_title(next, title);
            lv_label_set_text(body_label,
                "Updates OpenCreator in place with your current setup. Your configs and "
                "files are kept; OpenCreator files you changed are saved to the backup.");
            lv_obj_clear_flag(summary_box, LV_OBJ_FLAG_HIDDEN);
            add_summary_row("Installed", prev_version);
            snprintf(from_to, sizeof(from_to), "%s (new)", release_label(installer_version));
            add_summary_row("This installer", from_to);
            snprintf(setup, sizeof(setup), "%s%s%s, touchscreen %s",
                     tunnel ? "Tunneled" : "Printer SoC", tunnel ? "" : ", ",
                     tunnel ? "" : prev_web, touch_name(prev_touch));
            add_summary_row("Setup kept", setup);
            if (warn_text[0]) {
                lv_label_set_text_static(notice_label, warn_text);
                lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
            }
            add_button("Change setup", "change-setup");
            add_button("Update without backup", "update-nobackup");
            add_button(LV_SYMBOL_UPLOAD "  Back up and update", "update");
            add_recover_button();
            add_tools_button();
        }
        break;
    case PAGE_INSTALLED:
        set_title(next, "OpenCreator is up to date");
        {
            static char buf[400];
            snprintf(buf, sizeof(buf),
                     "%s is already installed: %s, web UI %s, touchscreen %s.\n"
                     "Update again re-runs the update with this setup. Recovery runs the whole "
                     "setup again. Update Configs lets you pick the settings again and only "
                     "changes what is different.",
                     release_name[0] ? release_name : prev_version,
                     strcmp(prev_mode, "soc") == 0 ? "printer SoC" : "tunneled",
                     prev_web, touch_name(prev_touch));
            lv_label_set_text(body_label, buf);
        }
        add_button("Recovery", "recovery");
        add_button("Update Configs", "update-configs");
        /* The same update as an available one, for re-applying it. */
        add_button(LV_SYMBOL_REFRESH "  Update again", "update");
        add_recover_button();
        add_tools_button();
        break;
    case PAGE_MODE:
        set_title(next, "Where should Klipper run?");
        {
            lv_label_set_text_static(body_label,
                     update_configs
                         ? (strcmp(prev_mode, "soc") == 0 ? "Currently: on the printer SoC."
                                                           : "Currently: tunneled to another host.")
                         : "Choose on-device installation or tunnel to another host.");
        }
        if (warn_text[0]) {
            lv_label_set_text_static(notice_label, warn_text);
            lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
        }
        if (installed_same) add_button("Back", "home");
        else if (update_available && model_known) add_button("Back", "update-home");
        add_button("On printer SoC", "soc");
        add_button("Tunneled", "tunnel");
        if (!installed_same) add_recover_button();
        add_tools_button();
        break;
    case PAGE_WEB:
        set_title(next, "Choose web interface");
        lv_label_set_text(body_label, "This selection is for the on-printer installation.");
        add_button("Fluidd", "fluidd");
        add_button("Mainsail", "mainsail");
        add_button("Back", "back");
        break;
    case PAGE_TOUCHSCREEN:
        set_title(next, "Install touchscreen UI?");
        lv_label_set_text(body_label, strcmp(mode, "soc") == 0
            ? (helix_low_memory()
               ? "HappyScreen is recommended for on-printer control. This printer has "
                 "256 MB of RAM: HelixScreen is meant for 512 MB printers."
               : "HappyScreen is recommended for on-printer control. HelixScreen is not a "
                 "recommended option, and full support for it may not be possible.")
            : "The screen runs on the printer and controls Klipper on your SBC. After "
              "installing HappyScreen or GrumpyScreen, point its config at the SBC. "
              "HelixScreen is not a recommended option, and full support for it may not "
              "be possible.");
        add_button("HappyScreen\nrecommended", "touch-happy");
        add_button("GrumpyScreen", "touch-yes");
        add_button(helix_low_memory() ? "HelixScreen\nnot advised" : "HelixScreen", "touch-helix");
        add_button("No", "touch-no");
        add_button("Back", "touch-back");
        break;
    case PAGE_HELIX_WARN:   /* 256 MB printers running Klipper themselves only */
        set_title(next, "HelixScreen on a 256 MB printer");
        lv_label_set_text(body_label,
            "This printer has only 256 MB of RAM. HelixScreen may use up to 60 MB more than "
            "GrumpyScreen during tasks that use a lot of memory, and with Klipper and "
            "Moonraker running there's little to spare. "
            "If you install plugins, HelixScreen may leave no room for them to run.");
        lv_label_set_text_static(notice_label,
            LV_SYMBOL_WARNING "  Not recommended on this printer: when memory runs out, the "
            "printer can freeze for minutes and stop a print with an MCU shutdown. "
            "On a 256 MB printer you may get no support from OpenCreator for problems it "
            "causes. Install it anyway?");
        lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
        add_button("Back", "helix-back");
        add_confirm_button_wait(LV_SYMBOL_WARNING "  Install anyway", "helix-accept", 5);
        break;
    case PAGE_READY:
        if (update_configs) {
            static char rows[3][96];
            int changes = 0;
            set_title(next, "Update Configs");
            lv_obj_clear_flag(summary_box, LV_OBJ_FLAG_HIDDEN);
            if (strcmp(mode, prev_mode) != 0) {
                snprintf(rows[changes], sizeof(rows[0]), "%s  " LV_SYMBOL_RIGHT "  %s",
                         strcmp(prev_mode, "soc") == 0 ? "Printer SoC" : "Tunneled",
                         strcmp(mode, "soc") == 0 ? "Printer SoC" : "Tunneled");
                add_summary_row("Mode", rows[changes++]);
            }
            if (strcmp(mode, "soc") == 0 && strcmp(web, prev_web) != 0) {
                snprintf(rows[changes], sizeof(rows[0]), "%s  " LV_SYMBOL_RIGHT "  %s",
                         prev_web, web);
                add_summary_row("Web UI", rows[changes++]);
            }
            if (strcmp(touchscreen, prev_touch) != 0) {
                snprintf(rows[changes], sizeof(rows[0]), "%s  " LV_SYMBOL_RIGHT "  %s",
                         touch_name(prev_touch), touch_name(touchscreen));
                add_summary_row("Touchscreen", rows[changes++]);
            }
            lv_label_set_text(body_label, changes == 0
                ? "Nothing is different from the current setup."
                : "Only these changes are applied; nothing is backed up or reinstalled. "
                  "Anything the new setup needs that is not on the printer yet is "
                  "downloaded, so the printer needs internet.");
            add_button("Back", "back");
            if (changes > 0 && model_known) add_button("Apply changes", "reconfigure");
            break;
        }
        set_title(next, "Ready to install");
        lv_label_set_text(body_label, !model_known
            ? "The printer model could not be detected, so installation is blocked. "
              "/usr/prog/app_startup.sh must declare Creator5 (PID 0028) or "
              "Creator5Pro (PID 0029)."
#ifdef OC_DEMO
            : "Existing program and config directories are backed up first. "
              "\"Demo install\" runs every step for real but writes under "
              OC_DEMO_INSTALL_ROOT " instead of the real system, so you can "
              "inspect exactly what it does first."
#else
            : "Existing program and config directories are backed up first. The printer "
              "needs internet: Entware and everything else is downloaded during install."
#endif
        );
        lv_obj_clear_flag(summary_box, LV_OBJ_FLAG_HIDDEN);
        add_summary_row("Printer", model_name());
        add_summary_row("Mode", strcmp(mode, "soc") == 0 ? "Printer SoC" : "Tunneled SBC");
        if (strcmp(mode, "soc") == 0) add_summary_row("Web UI", web);
        add_summary_row("Touchscreen", touch_name(touchscreen));
        if (warn_text[0]) {
            lv_label_set_text_static(notice_label, warn_text);
            lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
        }
        add_button("Back", "back");
#ifdef OC_DEMO
        add_button("Demo install", "demo-install");
        add_button("Demo tips", "demo-tips");
#endif
        /* A new install (no previous OpenCreator) needs 2 GB free. */
        if (space_low && !prev_version[0]) {
            static char buf[256];
            snprintf(buf, sizeof(buf),
                     "Not enough free space: only %d MB free on the printer, and a new install "
                     "needs 2 GB. Free up space on /usr/data, then check again.", space_mb);
            lv_label_set_text(body_label, buf);
            add_button("Check again", "restart");
            add_button(LV_SYMBOL_TRASH "  Clean up storage", "cleanup-confirm");
            break;
        }
#ifndef OC_DEMO
        if (model_known) add_button("Install without backup", "install-nobackup");
#endif
        if (model_known) add_button("Back up and install", "install");
        break;
    case PAGE_RESTORE:
        set_title(next, "Restore previous backup?");
        {
            static char buf[700];
            snprintf(buf, sizeof(buf),
                     "FlashForge's firmwareExe, Klipper, config and web UI folders will be replaced with "
                     "the copies in:\n%s\nMCU firmware is not rolled back.", backup_found);
            lv_label_set_text(body_label, buf);
        }
        add_button("Back", "restore-back");
        add_button("Restore now", "restore");
        break;
    case PAGE_ROLLBACK:
        set_title(next, "Restore or roll back");
        lv_label_set_text_fmt(body_label, "%s%s%s",
            backup_found[0]
                ? "Restore backup puts back the files saved in the newest backup on the USB drive. "
                  "The MCU firmware stays as it is. You're asked again first.\n\n" : "",
            model_known && stock_found[0]
                ? "Quick rollback only puts FlashForge's firmwareExe back, from the copy on the "
                  "printer. The boot logo and MCU firmware stay as they are.\n\n" : "",
            model_known
                ? "Full rollback downloads FlashForge's newest firmware for this model and "
                  "installs it: firmwareExe, Klipper and its config, the boot logo and the MCU "
                  "firmware, which is flashed at the next boot (a few minutes). The files it "
                  "replaces are saved to the USB drive first. OpenCreator's files stay on the "
                  "printer; install again to go back." : "");
        add_button("Back", "start");
        if (backup_found[0]) add_button(LV_SYMBOL_LOOP "  Restore backup", "restore-confirm");
        if (model_known && stock_found[0]) add_button("Quick rollback", "rollback");
        if (model_known) add_button(LV_SYMBOL_DOWNLOAD "  Full rollback", "stock-reset-confirm");
        break;
    case PAGE_FULL_ROLLBACK:
        set_title(next, "Really go back to stock?");
        lv_label_set_text_fmt(body_label,
            "This installs FlashForge's newest firmware for the %s. OpenCreator stops "
            "running: no Klipper web interface, GrumpyScreen or HelixScreen, only "
            "FlashForge's own screen and app.\n\n"
            "To use OpenCreator again you have to run the whole install again.", model_name());
        lv_label_set_text_static(notice_label,
            LV_SYMBOL_WARNING "  Do not power off while it runs, or during the next boot while "
            "the boards are flashed. Losing power then can leave the printer unable to start. "
            "Do you want to continue?");
        lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
        add_button("No, go back", "recover-open");
        add_confirm_button(LV_SYMBOL_DOWNLOAD "  Yes, roll back", "stock-reset");
        break;
    case PAGE_CLEANUP:
        set_title(next, "Clean up storage?");
        lv_label_set_text(body_label,
            "Deletes every print file (.gcode, .3mf, .stl), timelapse video and frame, and log, "
            "leftovers of other mods (ZMOD, Anvil), old Moonraker copies, docs and man "
            "pages, caches and FlashForge update downloads. Git checkouts and the "
            "installer's backups are kept.");
        lv_label_set_text_static(notice_label,
            LV_SYMBOL_WARNING "  These actions are not reversible: nothing deleted can be brought "
            "back. OpenCreator takes no responsibility for anything this breaks or removes. "
            "Do you wish to continue?");
        lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
        add_button("No, go back", "cleanup-back");
        add_confirm_button(LV_SYMBOL_TRASH "  Yes, delete", "cleanup");
        break;
    case PAGE_EMMC: {
        static char text[400];
        set_title(next, "Use the whole eMMC?");
        snprintf(text, sizeof(text),
                 "This printer's eMMC is %d GB, but /usr/data (your files, configs and prints) "
                 "only uses the layout FlashForge made for its 8 GB eMMC: %d GB is unallocated. "
                 "Expanding grows /usr/data onto all of it. Your files stay, and nothing else on "
                 "the eMMC moves.", emmc_disk_gb, emmc_free_gb);
        lv_label_set_text(body_label, text);
        lv_label_set_text_static(notice_label,
            LV_SYMBOL_WARNING "  Only expand with a reliable source of power. If the printer is "
            "turned off or loses power while the partition table and filesystem are being "
            "written, it will brick your unit. If you are not sure, skip: OpenCreator works the "
            "same without it, and you can expand later with the emmc-expand plugin.");
        lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
        add_button("Skip", "emmc-skip");
        add_confirm_button(LV_SYMBOL_OK "  Expand", "emmc-expand");
        break;
    }
    case PAGE_RUNNING:
        set_title(next, emmc_running ? "Expanding storage"
                        : restoring ? "Restoring backup"
                        : rolling_back ? "Rolling back to stock"
                        : cleaning ? "Cleaning up storage"
                        : reconfiguring ? "Applying changes"
                        : demo_root ? "Demo installing" : "Installing");
        lv_label_set_text(body_label, emmc_running
            ? "Growing /usr/data onto the whole eMMC. Do not power off: losing power now "
              "can brick the printer."
            : demo_root
            ? "Follow the live status below. Writing to " OC_DEMO_INSTALL_ROOT
              ", not the real system -- safe to power off."
            : full_rollback ? "Downloading FlashForge's firmware, then installing firmwareExe, "
              "Klipper, the boot logo and the MCU firmware. Do not power off."
            : rolling_back ? "Putting FlashForge's firmwareExe back. Do not power off."
            : cleaning ? "Deleting files. Do not power off."
            : reconfiguring
            ? "Follow the live status below and do not power off. Anything the new "
              "setup needs that is not on the printer yet is downloaded first."
            : "This may take a while (often 30 minutes or more): Entware, Python "
              "packages and the MCU firmware are installed one after another. "
              "Follow the live status below and do not power off.");
        lv_obj_clear_flag(spinner, LV_OBJ_FLAG_HIDDEN);
        lv_obj_clear_flag(progress_bar, LV_OBJ_FLAG_HIDDEN);
        tip_last_ms = now_ms();
        tip_rng ^= (uint64_t)now_ms() * 2654435761u;  /* seed from clock */
        rotate_tip();
        lv_obj_clear_flag(tips_label, LV_OBJ_FLAG_HIDDEN);
        if (demo_root) {
            /* Demo: show ONLY the tips, big and centered, nothing else. */
            lv_obj_set_style_text_font(tips_label, &lv_font_montserrat_24, 0);
            lv_obj_align(tips_label, LV_ALIGN_CENTER, 0, 0);
            lv_obj_add_flag(progress_bar, LV_OBJ_FLAG_HIDDEN);
            lv_obj_add_flag(spinner, LV_OBJ_FLAG_HIDDEN);
            lv_label_set_text(title_label, "");
            lv_label_set_text(body_label, "");
            lv_label_set_text(step_label, "");
        }
        lv_obj_fade_in(tips_label, 300, 0);
        break;
    case PAGE_DONE:
        if (cleaning) {
            set_title(next, "Storage cleaned up");
            lv_label_set_text(body_label, "The freed space is shown below. Continue to check "
                              "the printer again and carry on.");
            add_button("Continue", "restart");
            break;
        }
        if (restoring) {
            set_title(next, "Restore complete");
            lv_label_set_text(body_label, "The backed-up folders are back in place. Unplug the installer "
                              "USB drive, then turn the printer off and on with its power switch to "
                              "start the restored stack.");
        } else if (rolling_back) {
            set_title(next, "Rolled back to stock");
            lv_label_set_text(body_label, full_rollback
                ? "FlashForge's firmwareExe, Klipper, boot logo and MCU firmware are in place. Unplug the "
                  "installer USB drive, then turn the printer off and on with its power switch: "
                  "the stock firmware flashes the MCUs first, which takes a few minutes. Do not "
                  "power off while it does."
                : "FlashForge's firmwareExe is back. Unplug the installer USB drive, then turn "
                  "the printer off and on with its power switch to start the stock firmware.");
        } else {
            set_title(next, demo_root ? "Demo install complete"
                            : reconfiguring ? "Changes applied" : "Installation complete");
            lv_label_set_text(body_label, demo_root
                ? "Nothing on the real system was touched. Inspect the files it would "
                  "have written at " OC_DEMO_INSTALL_ROOT "."
                : reconfiguring
                ? "Unplug the installer USB drive, then turn the printer off and on with its "
                  "power switch to start with the new settings."
                : "Unplug the installer USB drive, then turn the printer off and on with its "
                  "power switch to start OpenCreator. Unplug the drive first: left plugged in, "
                  "it would be picked up again on the next start.");
            if (strcmp(mode, "tunnel") == 0 && strcmp(touchscreen, "happy") == 0) {
                lv_label_set_text_static(notice_label,
                    "Touchscreen: edit /usr/data/happyscreen/happyscreen.cfg and set "
                    "host under [moonraker] to your SBC's IP address, then power cycle the printer. "
                    "Until then the screen can't reach Klipper.");
                lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
            } else if (strcmp(mode, "tunnel") == 0 && strcmp(touchscreen, "yes") == 0) {
                lv_label_set_text_static(notice_label,
                    "Touchscreen: edit /usr/data/grumpyscreen/grumpyscreen.cfg and set "
                    "host under [moonraker] to your SBC's IP address, then power cycle the printer. "
                    "Until then the screen can't reach Klipper.");
                lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
            } else if (strcmp(mode, "tunnel") == 0 && strcmp(touchscreen, "helix") == 0) {
                lv_label_set_text_static(notice_label,
                    "Touchscreen: on its first start HelixScreen's setup wizard asks for "
                    "your SBC's Moonraker address (its IP address, port 7125).");
                lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
            }
            if (emmc_running) {
                lv_label_set_text_static(notice_label, emmc_reboot
                    ? "eMMC: the partition table is updated; /usr/data grows to the whole "
                      "eMMC on its own at the next start."
                    : "eMMC: /usr/data now uses the whole eMMC.");
                lv_obj_clear_flag(notice_label, LV_OBJ_FLAG_HIDDEN);
            }
        }
        break;
    case PAGE_ERROR:
        set_title(next, emmc_running ? "eMMC expansion stopped"
                        : restoring ? "Restore stopped"
                        : rolling_back ? "Rollback stopped"
                        : cleaning ? "Cleanup stopped" : "Installation stopped");
        if (emmc_running) {
            lv_label_set_text_fmt(body_label, "OpenCreator itself is installed. Open the log to see "
                              "how far the expansion got before you power cycle the printer.\n\n%s", log_where);
            add_button("Start over", "restart");
            break;
        }
        if (mcu_forceable && strcmp(current_action, "install") == 0) {
            lv_label_set_text_fmt(body_label, "The MCU firmware package on the USB drive failed its checksum, so "
                              "nothing was flashed. Flash anyway checks every firmware file inside the "
                              "package and stops if any is damaged. Otherwise extract the release to "
                              "the drive again and start over.\n\n%s", log_where);
            add_button("Start over", "restart");
            add_button("Flash anyway", "install-force-mcu");
            break;
        }
        lv_label_set_text_fmt(body_label, "No later stages were run. Open the log for details and check the "
                              "backup before retrying.\n\n%s", log_where);
        add_button("Start over", "restart");
        if (backup_found[0] && strcmp(current_action, "install") == 0 && !demo_root)
            add_button(LV_SYMBOL_LOOP "  Restore backup", "restore-confirm");
        break;
    }

    /* Buttons share the row evenly (220 px max, never below 90 px). */
    uint32_t count = lv_obj_get_child_cnt(button_row);
    if (count > 0) {
        lv_obj_update_layout(button_row);
        lv_coord_t w = (lv_obj_get_content_width(button_row) - (lv_coord_t)(count - 1) * 12) /
                       (lv_coord_t)count;
        if (w > 220) w = 220;
        if (w < 90) w = 90;
        for (uint32_t i = 0; i < count; i++) {
            lv_obj_t *button = lv_obj_get_child(button_row, (int32_t)i);
            lv_obj_t *label = lv_obj_get_child(button, 0);
            lv_obj_set_width(button, w);
            lv_label_set_long_mode(label, LV_LABEL_LONG_WRAP);
            lv_obj_set_width(label, w - 16);
            lv_obj_set_style_text_align(label, LV_TEXT_ALIGN_CENTER, 0);
            lv_obj_center(label);
        }
    }
}

static void process_line(char *line)
{
    log_line(line);
    if (strncmp(line, "KERNEL ", 7) == 0) {
        kernel_ok = strncmp(line + 7, "OK ", 3) == 0;
        const char *ver = strchr(line + 7, ' ');
        snprintf(kernel_text, sizeof(kernel_text), "%.150s", ver ? ver + 1 : "unknown");
        update_version();
    } else if (strncmp(line, "VERSION ", 8) == 0) {
        snprintf(installer_version, sizeof(installer_version), "%.30s", line + 8);
        update_version();
    } else if (strncmp(line, "RELEASE ", 8) == 0) {
        snprintf(release_name, sizeof(release_name), "%.62s", line + 8);
        update_version();
    } else if (strncmp(line, "MCU ", 4) == 0) {
        sscanf(line + 4, "%47s %47s", mcu_drive, mcu_boards);
        update_version();
    } else if (strncmp(line, "MEMORY ", 7) == 0) {
        hw_mem_mb = atoi(line + 7);
        update_version();
    } else if (strncmp(line, "EMMCDISK ", 9) == 0) {
        hw_emmc_gb = atoi(line + 9);
        update_version();
    }
    if (strcmp(line, "NETWORK DOWN") == 0) online = false;
    else if (strcmp(line, "NETWORK OK") == 0) online = true;
    else if (strncmp(line, "WIFINOW ", 8) == 0)
        snprintf(wifi_current, sizeof(wifi_current), "%.63s", line + 8);
    else if (strncmp(line, "WIFI ", 5) == 0 && wifi_count < (int)(sizeof(wifi_nets) / sizeof(wifi_nets[0]))) {
        struct wifi_net *net = &wifi_nets[wifi_count];
        int secured = 0, used = 0;
        if (sscanf(line + 5, "%d %d %n", &net->signal, &secured, &used) >= 2 && used > 0 &&
            line[5 + used]) {
            snprintf(net->ssid, sizeof(net->ssid), "%s", line + 5 + used);
            net->secured = secured != 0;
            wifi_count++;
        }
    }
    if (strncmp(line, "ERROR ", 6) == 0 && strcmp(current_action, "wifi-connect") == 0)
        snprintf(wifi_error, sizeof(wifi_error), "%.190s", line + 6);
    if (strcmp(current_action, "model-set") == 0 &&
        (strncmp(line, "STAGE ", 6) == 0 || strncmp(line, "ERROR ", 6) == 0)) {
        snprintf(model_message, sizeof(model_message), "%.190s", line + 6);
        model_error = line[0] == 'E';
    }
    if (strncmp(line, "ERROR ", 6) == 0 && strcmp(current_action, "support-logs") == 0) {
        snprintf(logs_message, sizeof(logs_message), "%.250s", line + 6);
        logs_error = true;
    }
    if (strncmp(line, "ERROR ", 6) == 0 && strcmp(current_action, "serial-set") == 0) {
        snprintf(serial_message, sizeof(serial_message), "%.190s", line + 6);
        serial_error = true;
    }
    if (strncmp(line, "INFO ", 5) == 0 && info_count < (int)(sizeof(info_rows) / sizeof(info_rows[0]))) {
        const char *bar = strchr(line + 5, '|');
        if (bar) {
            int n = (int)(bar - (line + 5));
            struct info_row *row = &info_rows[info_count++];
            snprintf(row->label, sizeof(row->label), "%.*s", n < 31 ? n : 31, line + 5);
            snprintf(row->value, sizeof(row->value), "%.95s", bar + 1);
        }
    } else if (strncmp(line, "INFOFILE ", 9) == 0) {
        snprintf(info_file, sizeof(info_file), "%.250s", line + 9);
    } else if (strncmp(line, "LOGFILE ", 8) == 0) {
        const char *base = strrchr(line + 8, '/');
        snprintf(logs_message, sizeof(logs_message),
                 "Logs saved. On the USB drive, open the opencreator folder, then backups:\n%.120s",
                 base ? base + 1 : line + 8);
    } else if (strncmp(line, "SERIAL", 6) == 0 && (line[6] == ' ' || line[6] == '\0')) {
        snprintf(serial_now, sizeof(serial_now), "%.39s", line[6] ? line + 7 : "");
        serial_known = true;
    }
    if (strncmp(line, "STAGE Running ", 14) == 0) set_step_name(line + 14);
    if (strncmp(line, "STAGE ", 6) == 0) set_status(line + 6);
    else if (strncmp(line, "ERROR ", 6) == 0) set_status_error(line + 6);
    else if (strncmp(line, "MODEL ", 6) == 0) {
        char m[32] = "", p[16] = "";
        sscanf(line + 6, "%31s %15s", m, p);
        model_known = (strcmp(m, "Creator5Pro") == 0 && strcmp(p, "0029") == 0) ||
                      (strcmp(m, "Creator5") == 0 && strcmp(p, "0028") == 0);
        snprintf(machine, sizeof(machine), "%s", model_known ? m : "unknown");
        update_brand();
    } else if (strncmp(line, "WARN ", 5) == 0) {
        size_t len = strlen(warn_text);
        snprintf(warn_text + len, sizeof(warn_text) - len, "%s" LV_SYMBOL_WARNING "  %.200s",
                 len ? "\n" : "", line + 5);
    } else if (strncmp(line, "PREVIOUS ", 9) == 0) {
        sscanf(line + 9, "%31s %15s %15s %7s", prev_version, prev_mode, prev_web, prev_touch);
        bool valid = (strcmp(prev_mode, "soc") == 0 || strcmp(prev_mode, "tunnel") == 0) &&
                     (strcmp(prev_touch, "happy") == 0 ||
                      strcmp(prev_touch, "yes") == 0 || strcmp(prev_touch, "no") == 0 ||
                      strcmp(prev_touch, "helix") == 0) &&
                     (strcmp(prev_mode, "tunnel") == 0 || strcmp(prev_web, "fluidd") == 0 ||
                      strcmp(prev_web, "mainsail") == 0);
        installed_same = valid && strcmp(prev_version, installer_version) == 0;
        update_available = valid && !installed_same;
    } else if (strcmp(line, "REVERTED") == 0) {
        installed_same = update_available = false;
    } else if (strcmp(line, "MCUFORCE") == 0) {
        mcu_forceable = true;
    } else if (strncmp(line, "SPACE LOW ", 10) == 0) {
        space_low = true;
        space_mb = atoi(line + 10);
    } else if (strcmp(line, "NOHELIX") == 0) {
        no_helix = true;
    } else if (strncmp(line, "EMMC ", 5) == 0) {
        emmc_offer = sscanf(line + 5, "%d %d", &emmc_disk_gb, &emmc_free_gb) == 2;
    } else if (strcmp(line, "EMMCREBOOT") == 0) {
        emmc_reboot = true;
    } else if (strncmp(line, "STOCK ", 6) == 0) {
        snprintf(stock_found, sizeof(stock_found), "%.500s", line + 6);
    } else if (strncmp(line, "BACKUP ", 7) == 0) {
        snprintf(backup_found, sizeof(backup_found), "%.500s", line + 7);
    } else if (strncmp(line, "PROGRESS ", 9) == 0) {
        int n, total;
        if (sscanf(line + 9, "%d %d", &n, &total) == 2 && total > 0 && n >= 0) {
            lv_bar_set_range(progress_bar, 0, total);
            lv_bar_set_value(progress_bar, n > total ? total : n, LV_ANIM_ON);
            step_done = n;
            step_total = total;
        }
    }
}

static void poll_child(void)
{
    if (child_pid < 0) return;
    char buf[256];
    ssize_t count;
    while ((count = read(child_fd, buf, sizeof(buf))) > 0) {
        for (ssize_t i = 0; i < count; i++) {
            if (buf[i] == '\n') {
                linebuf[line_len] = '\0';
                process_line(linebuf);
                line_len = 0;
            } else if (line_len + 1 < sizeof(linebuf)) {
                linebuf[line_len++] = buf[i];
            }
        }
    }
    int status;
    if (strcmp(current_action, "check") == 0 && now_ms() < splash_until) return;
    pid_t result = waitpid(child_pid, &status, WNOHANG);
    if (result != child_pid) return;
    if (line_len) {
        linebuf[line_len] = '\0';
        process_line(linebuf);
        line_len = 0;
    }
    close(child_fd);
    child_fd = -1;
    child_pid = -1;
    run_secs = (unsigned)((now_ms() - running_since) / 1000u);
    sync_log_files();
    bool ok = WIFEXITED(status) && WEXITSTATUS(status) == 0;
    if (strcmp(current_action, "wifi-scan") == 0) {
        wifi_scanned = true;
        if (page_now == PAGE_OFFLINE) show_page(PAGE_OFFLINE);
    } else if (strcmp(current_action, "wifi-connect") == 0) {
        if (ok) {
            /* Online now: run the check again, which carries on as usual. */
            show_page(PAGE_CHECK);
            start_action("check");
        } else {
            if (!wifi_error[0]) snprintf(wifi_error, sizeof(wifi_error), "Could not connect to %s", wifi_ssid);
            show_page(PAGE_WIFI_PASS);
        }
    } else if (strcmp(current_action, "sysinfo") == 0) {
        info_loaded = true;
        info_ok = ok;
        set_status("");
        if (page_now == PAGE_SYSINFO || page_now == PAGE_SERIAL) show_page(page_now);
    } else if (strcmp(current_action, "support-logs") == 0) {
        if (!ok && !logs_error) {
            snprintf(logs_message, sizeof(logs_message),
                     "Could not save the logs. Open the Log for details.");
            logs_error = true;
        }
        set_status("");
        if (page_now == PAGE_SYSINFO) show_page(PAGE_SYSINFO);
    } else if (strcmp(current_action, "serial-set") == 0) {
        if (ok) {
            snprintf(serial_message, sizeof(serial_message),
                     "Saved: %.32s. The stock firmware reads it at its next start.", serial_now);
            info_loaded = false;   /* System information reads it again */
        } else if (!serial_error) {
            snprintf(serial_message, sizeof(serial_message),
                     "Could not save the serial number. Open the Log for details.");
            serial_error = true;
        }
        set_status("");
        if (page_now == PAGE_SERIAL) show_page(PAGE_SERIAL);
    } else if (strcmp(current_action, "model-set") == 0) {
        /* The STAGE or ERROR line stays in the status line. */
        info_loaded = false;
        if (page_now == PAGE_MODEL) show_page(PAGE_MODEL);
    } else if (!ok) {
        show_page(PAGE_ERROR);
    } else if (strcmp(current_action, "check") == 0) {
        show_page(!kernel_ok ? PAGE_KERNEL
                  : !online ? PAGE_OFFLINE
                  : installed_same && model_known ? PAGE_INSTALLED
                  : update_available && model_known ? PAGE_UPDATE : PAGE_MODE);
    } else if (emmc_offer && !demo_root && (strcmp(current_action, "install") == 0 ||
                                            strcmp(current_action, "reconfigure") == 0)) {
        emmc_after_reconfigure = strcmp(current_action, "reconfigure") == 0;
        show_page(PAGE_EMMC);
    } else {
        show_page(PAGE_DONE);
    }
    /* Opened while a Wi-Fi scan was still running: read the printer now. */
    if (child_pid < 0 && !info_loaded &&
        (page_now == PAGE_SYSINFO || (page_now == PAGE_SERIAL && !serial_known)))
        show_page(page_now);
}

/* m:ss, or h:mm:ss from an hour on. */
static void format_duration(char *buf, size_t size, unsigned secs)
{
    if (secs >= 3600u)
        snprintf(buf, size, "%u:%02u:%02u", secs / 3600u, secs / 60u % 60u, secs % 60u);
    else
        snprintf(buf, size, "%u:%02u", secs / 60u, secs % 60u);
}

/* "Moonraker · Step 5/10 · 12:34" next to the Log button while running. */
static void update_elapsed(void)
{
    static char buf[128];
    char took[16];
    format_duration(took, sizeof(took), (unsigned)((now_ms() - running_since) / 1000u));
    if (step_total > 0) {
        /* PROGRESS n means n steps are done, so step n + 1 is running. */
        int step = step_done < step_total ? step_done + 1 : step_total;
        snprintf(buf, sizeof(buf), "%s%sStep %d/%d  " LV_SYMBOL_BULLET "  %s", step_name,
                 step_name[0] ? "  " LV_SYMBOL_BULLET "  " : "", step, step_total, took);
    } else {
        snprintf(buf, sizeof(buf), "Elapsed %s", took);
    }
    if (strcmp(lv_label_get_text(step_label), buf) != 0)
        lv_label_set_text(step_label, buf);
}

/* The touchscreen (goodix-ts) is not always event0; OC_TOUCH_DEV overrides. */
static const char *touch_device(void)
{
    static char path[64] = "/dev/input/event0";
    const char *env = getenv("OC_TOUCH_DEV");
    if (env && env[0]) return env;
    FILE *devices = fopen("/proc/bus/input/devices", "r");
    if (!devices) return path;
    char line[256];
    bool touch = false;
    while (fgets(line, sizeof(line), devices)) {
        if (strncmp(line, "N: Name=", 8) == 0) {
            touch = strstr(line, "goodix") || strstr(line, "ouch");
        } else if (touch && strncmp(line, "H: Handlers=", 12) == 0) {
            const char *event = strstr(line, "event");
            int n;
            if (event && sscanf(event, "event%d", &n) == 1) {
                snprintf(path, sizeof(path), "/dev/input/event%d", n);
                break;
            }
        }
    }
    fclose(devices);
    return path;
}

static void build_log_panel(lv_obj_t *screen, uint32_t width, uint32_t height)
{
    log_panel = lv_obj_create(screen);
    lv_obj_set_size(log_panel, width, height);
    lv_obj_set_pos(log_panel, 0, 0);
    lv_obj_set_style_bg_color(log_panel, lv_color_hex(OC_COLOR_BG), 0);
    lv_obj_set_style_border_width(log_panel, 0, 0);
    lv_obj_set_style_radius(log_panel, 0, 0);
    lv_obj_set_style_pad_all(log_panel, 0, 0);
    lv_obj_clear_flag(log_panel, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_flag(log_panel, LV_OBJ_FLAG_HIDDEN);

    lv_obj_t *title = lv_label_create(log_panel);
    lv_label_set_text(title, LV_SYMBOL_LIST "  Installer log");
    lv_obj_set_style_text_color(title, lv_color_white(), 0);
    lv_obj_set_style_text_font(title, &lv_font_montserrat_24, 0);
    lv_obj_align(title, LV_ALIGN_TOP_LEFT, 30, 12);

    log_where_label = lv_label_create(log_panel);
    lv_label_set_text(log_where_label, "");
    lv_obj_set_style_text_color(log_where_label, lv_color_hex(OC_COLOR_TEXT), 0);
    lv_obj_align(log_where_label, LV_ALIGN_TOP_LEFT, 30, 47);

    lv_obj_t *close = make_button(log_panel, LV_SYMBOL_CLOSE "  Close", "log-close",
                                  true, 130, 44);
    lv_obj_align(close, LV_ALIGN_TOP_RIGHT, -20, 14);

    log_view = lv_obj_create(log_panel);
    lv_obj_set_size(log_view, width - 40, height - 90);
    lv_obj_align(log_view, LV_ALIGN_BOTTOM_MID, 0, -16);
    lv_obj_set_style_bg_color(log_view, lv_color_hex(OC_COLOR_CARD), 0);
    lv_obj_set_style_border_width(log_view, 0, 0);
    lv_obj_set_style_radius(log_view, 10, 0);
    lv_obj_set_style_pad_all(log_view, 12, 0);

    log_label = lv_label_create(log_view);
    lv_obj_set_width(log_label, lv_pct(100));
    lv_label_set_long_mode(log_label, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_color(log_label, lv_color_hex(OC_COLOR_TEXT), 0);
    lv_label_set_text_static(log_label, log_text);
}

/* The Creator 5 panel is a portrait framebuffer; the UI is drawn landscape
 * and rotated (display_rotate: 1).
 * OC_DISPLAY_ROTATE=0..3 overrides it. */
static lv_disp_rot_t display_rotation(uint32_t width, uint32_t height)
{
    const char *env = getenv("OC_DISPLAY_ROTATE");
    if (env && env[0] >= '0' && env[0] <= '3' && env[1] == '\0')
        return (lv_disp_rot_t)(env[0] - '0');
    return width < height ? LV_DISP_ROT_90 : LV_DISP_ROT_NONE;
}

/* Registers the framebuffer and returns the (rotated) UI size. */
static void register_display(uint32_t *width, uint32_t *height)
{
    static lv_disp_draw_buf_t draw_buf;
    static lv_disp_drv_t display;
    uint32_t longest = *width > *height ? *width : *height;
    lv_color_t *buffer = calloc(longest * 32, sizeof(lv_color_t));
    if (!buffer) exit(1);
    lv_disp_draw_buf_init(&draw_buf, buffer, NULL, longest * 32);
    lv_disp_drv_init(&display);
    display.draw_buf = &draw_buf;
    display.flush_cb = platform_flush;
    display.hor_res = *width;
    display.ver_res = *height;
    display.rotated = display_rotation(*width, *height);
    display.sw_rotate = display.rotated != LV_DISP_ROT_NONE;
    lv_disp_drv_register(&display);
    *width = lv_disp_get_hor_res(NULL);
    *height = lv_disp_get_ver_res(NULL);
}

#ifndef OC_DEMO
/* Draws the logo (and an optional status line) to the framebuffer and
 * exits; runFirmwareExe.sh shows it while the printer gets ready. */
/* --splash MESSAGE draws and exits. --wait MESSAGE stays up with a Quit
 * button until it is killed; Quit creates OC_QUIT_FLAG and exits, and
 * runFirmwareExe.sh then skips the installer (for example when Wi-Fi never
 * connects). Without a touchscreen it just shows the message. */
static int show_splash(const char *message, bool wait)
{
    lv_init();
    uint32_t width = 800, height = 480;
    const char *touch = wait ? touch_device() : NULL;
    if (touch && access(touch, R_OK) != 0) touch = NULL;
    if (platform_init("/dev/fb0", touch, &width, &height) != 0) {
        fprintf(stderr, "framebuffer unavailable\n");
        return 1;
    }
    register_display(&width, &height);
    if (touch) {
        static lv_indev_drv_t input;
        lv_indev_drv_init(&input);
        input.type = LV_INDEV_TYPE_POINTER;
        input.read_cb = platform_touch;
        lv_indev_drv_register(&input);
    }
    lv_obj_t *screen = lv_scr_act();
    lv_obj_set_style_bg_color(screen, lv_color_hex(OC_COLOR_BG), 0);
    lv_obj_t *logo = lv_img_create(screen);
    lv_img_set_src(logo, &oc_logo_large);
    lv_obj_set_style_img_recolor(logo, lv_color_hex(OC_COLOR_LOGO), 0);
    lv_obj_set_style_img_recolor_opa(logo, LV_OPA_COVER, 0);
    lv_obj_align(logo, LV_ALIGN_CENTER, 0, message ? -24 : 0);
    if (message) {
        lv_obj_t *label = lv_label_create(screen);
        lv_label_set_text(label, message);
        lv_obj_set_style_text_color(label, lv_color_hex(OC_COLOR_MUTED), 0);
        lv_obj_align_to(label, logo, LV_ALIGN_OUT_BOTTOM_MID, 0, 24);
    }
    if (!wait) {
        lv_refr_now(NULL);
        return 0;
    }
    lv_obj_t *hint = NULL;
    if (touch) {
        lv_obj_t *quit = make_button(screen, LV_SYMBOL_CLOSE "  Quit", "splash-quit",
                                     false, 160, 50);
        lv_obj_align(quit, LV_ALIGN_BOTTOM_MID, 0, -56);
        hint = lv_label_create(screen);
        lv_label_set_text(hint, "Skip the installer and start the printer normally");
        lv_obj_set_style_text_color(hint, lv_color_hex(OC_COLOR_MUTED), 0);
        lv_obj_align(hint, LV_ALIGN_BOTTOM_MID, 0, -24);
    }
    uint64_t last = now_ms();
    while (!splash_quit) {
        uint64_t now = now_ms();
        lv_tick_inc((uint32_t)(now - last));
        last = now;
        lv_timer_handler();
        struct timespec nap = { .tv_sec = 0, .tv_nsec = 20000000 };
        nanosleep(&nap, NULL);
    }
    FILE *flag = fopen(OC_QUIT_FLAG, "w");
    if (flag) fclose(flag);
    lv_label_set_text(hint, "Starting the installed firmware...");
    lv_refr_now(NULL);
    return 0;
}
#endif

int main(int argc, char **argv)
{
#ifndef OC_DEMO
    if (argc >= 2 && strcmp(argv[1], "--splash") == 0)
        return show_splash(argc > 2 ? argv[2] : NULL, false);
    if (argc >= 2 && strcmp(argv[1], "--wait") == 0)
        return show_splash(argc > 2 ? argv[2] : NULL, true);
#endif
#ifdef OC_DEMO
    (void)argc;
    (void)argv;
    payload_path = "payload-template";
    backup_path = "/tmp/opencreator-installer-demo";
    script_path = "scripts/demo.sh";
#else
    if (argc != 4) {
        fprintf(stderr, "usage: %s PAYLOAD_DIR BACKUP_DIR INSTALL_SCRIPT\n", argv[0]);
        return 2;
    }
    payload_path = argv[1];
    backup_path = argv[2];
    script_path = argv[3];
#endif
    open_log_file();
    lv_init();
    uint32_t width = 800, height = 480;
    if (platform_init("/dev/fb0", touch_device(), &width, &height) != 0) {
        fprintf(stderr, "framebuffer or touch input unavailable\n");
        return 1;
    }
    register_display(&width, &height);
    lv_indev_drv_t input;
    lv_indev_drv_init(&input);
    input.type = LV_INDEV_TYPE_POINTER;
    input.read_cb = platform_touch;
    lv_indev_drv_register(&input);
    lv_obj_t *screen = lv_scr_act();
    lv_obj_set_style_bg_color(screen, lv_color_hex(OC_COLOR_BG), 0);

    lv_obj_t *header_logo = lv_img_create(screen);
    lv_img_set_src(header_logo, &oc_logo_small);
    lv_obj_set_style_img_recolor(header_logo, lv_color_hex(OC_COLOR_LOGO), 0);
    lv_obj_set_style_img_recolor_opa(header_logo, LV_OPA_COVER, 0);
    lv_obj_align(header_logo, LV_ALIGN_TOP_LEFT, 30, 10);

    brand_label = lv_label_create(screen);
    lv_obj_set_style_text_color(brand_label, lv_color_hex(OC_COLOR_MUTED), 0);
    update_brand();
    lv_obj_align_to(brand_label, header_logo, LV_ALIGN_OUT_RIGHT_MID, 12, 0);

    lv_obj_t *log_button = make_button(screen, LV_SYMBOL_LIST "  Log", "log-open",
                                       false, 90, 36);
    lv_obj_align(log_button, LV_ALIGN_TOP_RIGHT, -20, 8);
    quit_button = make_button(screen, LV_SYMBOL_CLOSE "  Quit", "quit", false, 90, 36);
    lv_obj_align(quit_button, LV_ALIGN_TOP_RIGHT, -122, 8);
    lv_obj_add_flag(quit_button, LV_OBJ_FLAG_HIDDEN);
    wifi_button = make_button(screen, LV_SYMBOL_WIFI "  Wi-Fi", "wifi-open", false, 90, 36);
    lv_obj_align(wifi_button, LV_ALIGN_TOP_RIGHT, -224, 8);
    lv_obj_add_flag(wifi_button, LV_OBJ_FLAG_HIDDEN);

    step_label = lv_label_create(screen);
    lv_obj_set_style_text_color(step_label, lv_color_hex(OC_COLOR_MUTED), 0);
    lv_obj_align(step_label, LV_ALIGN_TOP_RIGHT, -226, 18);

    title_label = lv_label_create(screen);
    lv_obj_set_width(title_label, width - 60);
    lv_obj_set_style_text_color(title_label, lv_color_white(), 0);
    lv_obj_set_style_text_font(title_label, &lv_font_montserrat_24, 0);
    lv_obj_align(title_label, LV_ALIGN_TOP_LEFT, 30, 54);

    body_label = lv_label_create(screen);
    lv_obj_set_width(body_label, width - 60);
    lv_label_set_long_mode(body_label, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_color(body_label, lv_color_hex(OC_COLOR_TEXT), 0);
    lv_obj_align(body_label, LV_ALIGN_TOP_LEFT, 30, 100);

    splash_logo = lv_img_create(screen);
    lv_img_set_src(splash_logo, &oc_logo_large);
    lv_obj_set_style_img_recolor(splash_logo, lv_color_hex(OC_COLOR_LOGO), 0);
    lv_obj_set_style_img_recolor_opa(splash_logo, LV_OPA_COVER, 0);
    lv_obj_align(splash_logo, LV_ALIGN_CENTER, 0, 90);
    lv_obj_add_flag(splash_logo, LV_OBJ_FLAG_HIDDEN);

    notice_label = lv_label_create(screen);
    lv_obj_set_width(notice_label, width - 60);
    lv_label_set_long_mode(notice_label, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_color(notice_label, lv_color_hex(OC_COLOR_WARN), 0);
    lv_obj_align(notice_label, LV_ALIGN_TOP_LEFT, 30, 312);

    tips_label = lv_label_create(screen);
    lv_obj_set_width(tips_label, width - 60);
    lv_label_set_long_mode(tips_label, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_color(tips_label, lv_color_hex(OC_COLOR_ACCENT), 0);
    lv_obj_set_style_text_align(tips_label, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_align(tips_label, LV_ALIGN_TOP_LEFT, 30, 210);
    lv_obj_add_flag(tips_label, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(notice_label, LV_OBJ_FLAG_HIDDEN);

    summary_box = lv_obj_create(screen);
    lv_obj_set_size(summary_box, width - 60, 140);
    lv_obj_align(summary_box, LV_ALIGN_TOP_LEFT, 30, 168);
    lv_obj_set_style_bg_color(summary_box, lv_color_hex(OC_COLOR_CARD), 0);
    lv_obj_set_style_border_width(summary_box, 1, 0);
    lv_obj_set_style_border_color(summary_box, lv_color_hex(OC_COLOR_TRACK), 0);
    lv_obj_set_style_radius(summary_box, 14, 0);
    lv_obj_set_style_pad_all(summary_box, 16, 0);
    lv_obj_set_flex_flow(summary_box, LV_FLEX_FLOW_COLUMN);
    lv_obj_clear_flag(summary_box, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scrollbar_mode(summary_box, LV_SCROLLBAR_MODE_OFF);
    lv_obj_add_flag(summary_box, LV_OBJ_FLAG_HIDDEN);

    spinner = lv_spinner_create(screen, 1000, 80);
    lv_obj_set_size(spinner, 36, 36);
    lv_obj_align(spinner, LV_ALIGN_TOP_LEFT, 30, 160);
    lv_obj_set_style_arc_color(spinner, lv_color_hex(OC_COLOR_ACCENT), LV_PART_INDICATOR);
    lv_obj_add_flag(spinner, LV_OBJ_FLAG_HIDDEN);

    progress_bar = lv_bar_create(screen);
    lv_obj_set_size(progress_bar, width - 110, 14);
    lv_obj_align(progress_bar, LV_ALIGN_TOP_LEFT, 80, 171);
    lv_obj_set_style_bg_color(progress_bar, lv_color_hex(OC_COLOR_TRACK), LV_PART_MAIN);
    lv_obj_set_style_bg_color(progress_bar, lv_color_hex(OC_COLOR_ACCENT), LV_PART_INDICATOR);
    lv_obj_add_flag(progress_bar, LV_OBJ_FLAG_HIDDEN);

    button_row = lv_obj_create(screen);
    lv_obj_set_size(button_row, width - 40, 74);
    lv_obj_align(button_row, LV_ALIGN_BOTTOM_MID, 0, -16);
    lv_obj_set_style_bg_opa(button_row, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(button_row, 0, 0);
    lv_obj_set_flex_flow(button_row, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(button_row, 12, 0);
    lv_obj_set_flex_align(button_row, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_clear_flag(button_row, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scrollbar_mode(button_row, LV_SCROLLBAR_MODE_OFF);

    status_label = lv_label_create(screen);
    lv_obj_set_width(status_label, width - 60);
    lv_label_set_long_mode(status_label, LV_LABEL_LONG_WRAP);
    lv_obj_align(status_label, LV_ALIGN_BOTTOM_LEFT, 30, -125);

    version_label = lv_label_create(screen);
    lv_obj_set_width(version_label, width - 40);
    lv_label_set_long_mode(version_label, LV_LABEL_LONG_DOT);
    lv_obj_set_style_text_align(version_label, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_style_text_color(version_label, lv_color_hex(OC_COLOR_MUTED), 0);
    lv_obj_align(version_label, LV_ALIGN_BOTTOM_MID, 0, -4);
    lv_obj_add_flag(version_label, LV_OBJ_FLAG_HIDDEN);  // shown once setup begins
    update_version();

    /* No-internet page: nearby networks, then a password with a keyboard. */
    wifi_list = lv_list_create(screen);
    lv_obj_set_size(wifi_list, width - 60, 190);
    lv_obj_align(wifi_list, LV_ALIGN_TOP_LEFT, 30, 150);
    lv_obj_set_style_bg_color(wifi_list, lv_color_hex(OC_COLOR_CARD), 0);
    lv_obj_set_style_border_width(wifi_list, 0, 0);
    lv_obj_set_style_radius(wifi_list, 10, 0);
    lv_obj_add_flag(wifi_list, LV_OBJ_FLAG_HIDDEN);

    wifi_ta = lv_textarea_create(screen);
    lv_textarea_set_one_line(wifi_ta, true);
    lv_textarea_set_password_mode(wifi_ta, true);
    lv_textarea_set_max_length(wifi_ta, 63);
    lv_textarea_set_placeholder_text(wifi_ta, "Password");
    lv_obj_set_size(wifi_ta, width - 270, 50);
    lv_obj_align(wifi_ta, LV_ALIGN_TOP_LEFT, 30, 140);
    lv_obj_add_flag(wifi_ta, LV_OBJ_FLAG_HIDDEN);

    wifi_back = make_button(screen, LV_SYMBOL_LEFT "  Networks", "wifi-back", false, 190, 50);
    lv_obj_align(wifi_back, LV_ALIGN_TOP_RIGHT, -30, 140);
    lv_obj_add_flag(wifi_back, LV_OBJ_FLAG_HIDDEN);

    /* Tools: the system information rows and the serial number field. */
    info_list = lv_obj_create(screen);
    lv_obj_set_size(info_list, width - 60, 190);
    lv_obj_align(info_list, LV_ALIGN_TOP_LEFT, 30, 150);
    lv_obj_set_style_bg_color(info_list, lv_color_hex(OC_COLOR_CARD), 0);
    lv_obj_set_style_border_width(info_list, 0, 0);
    lv_obj_set_style_radius(info_list, 10, 0);
    lv_obj_set_style_pad_all(info_list, 12, 0);
    lv_obj_set_style_pad_row(info_list, 6, 0);
    lv_obj_set_flex_flow(info_list, LV_FLEX_FLOW_COLUMN);
    lv_obj_add_flag(info_list, LV_OBJ_FLAG_HIDDEN);

    serial_ta = lv_textarea_create(screen);
    lv_textarea_set_one_line(serial_ta, true);
    lv_textarea_set_max_length(serial_ta, 32);
    lv_textarea_set_accepted_chars(serial_ta,
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-");
    lv_textarea_set_placeholder_text(serial_ta, "Serial number");
    lv_obj_set_size(serial_ta, width - 270, 50);
    lv_obj_align(serial_ta, LV_ALIGN_TOP_LEFT, 30, 140);
    lv_obj_add_flag(serial_ta, LV_OBJ_FLAG_HIDDEN);

    serial_back = make_button(screen, LV_SYMBOL_LEFT "  Tools", "tools", false, 190, 50);
    lv_obj_align(serial_back, LV_ALIGN_TOP_RIGHT, -30, 140);
    lv_obj_add_flag(serial_back, LV_OBJ_FLAG_HIDDEN);

    keyboard = lv_keyboard_create(screen);
    lv_obj_set_size(keyboard, width, height - 210);
    lv_obj_align(keyboard, LV_ALIGN_BOTTOM_MID, 0, 0);
    lv_keyboard_set_textarea(keyboard, wifi_ta);
    lv_obj_add_event_cb(keyboard, keyboard_event, LV_EVENT_ALL, NULL);
    lv_obj_add_flag(keyboard, LV_OBJ_FLAG_HIDDEN);

    build_log_panel(screen, width, height);

    set_status("");
    show_page(PAGE_WELCOME);
    // The check runs only after the user taps Get started, so the welcome
    // page stays up instead of racing past on a fast printer.
    uint64_t last = now_ms();
    for (;;) {
        uint64_t now = now_ms();
        lv_tick_inc((uint32_t)(now - last));
        last = now;
        poll_child();
        if (page_now == PAGE_RUNNING) {
            update_elapsed();
            if (now_ms() - tip_last_ms > 8000) {
                tip_last_ms = now_ms();
                rotate_tip();
            }
        }
        lv_timer_handler();
        struct timespec nap = { .tv_sec = 0, .tv_nsec = 20000000 };
        nanosleep(&nap, NULL);
    }
}
