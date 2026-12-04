#include <gtk/gtk.h>
#include <webkit2/webkit2.h>
#include <glib/gstdio.h>
#include <gmodule.h>
#include <errno.h>

#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

static const char *page_uri = "allonsy://app/index.html";
typedef struct _AppIndicator AppIndicator;

// The optional AppIndicator GTK 3 library uses these values in its public ABI.
typedef enum { indicator_application_status = 0 } IndicatorCategory;
typedef enum { indicator_passive = 0, indicator_active = 1 } IndicatorStatus;

typedef struct {
    GtkWindow *window;
    WebKitWebView *view;
    char *engine;
    char *resources;
    char *tray_preference;
    char *tray_icon_path;
    GtkWidget *tray_menu;
    GtkWidget *tray_summary;
    GtkWidget *tray_run;
    GtkWidget *tray_pause;
    GtkWidget *tray_resume;
    GtkStatusIcon *legacy_tray;
    GDBusProxy *tray_watcher;
    AppIndicator *indicator;
    AppIndicator *(*new_indicator)(const gchar *, const gchar *, IndicatorCategory);
    void (*set_indicator_status)(AppIndicator *, IndicatorStatus);
    void (*set_indicator_menu)(AppIndicator *, GtkMenu *);
    gboolean indicator_connected;
    gboolean tray_available;
    gboolean close_to_tray;
    gboolean in_tray;
    gboolean smoke;
} Host;

typedef struct {
    WebKitScriptMessageReply *message;
    JSCContext *context;
} Reply;

static Reply *keep_reply(WebKitScriptMessageReply *message, JSCValue *value) {
    Reply *reply = g_new(Reply, 1);
    reply->message = webkit_script_message_reply_ref(message);
    reply->context = g_object_ref(jsc_value_get_context(value));
    return reply;
}

static void release_reply(Reply *reply) {
    webkit_script_message_reply_unref(reply->message);
    g_object_unref(reply->context);
    g_free(reply);
}

static void reply_data(Reply *reply, JSCValue *data) {
    g_autoptr(JSCValue) result = jsc_value_new_object(reply->context, NULL, NULL);
    g_autoptr(JSCValue) ok = jsc_value_new_boolean(reply->context, TRUE);
    jsc_value_object_set_property(result, "ok", ok);
    jsc_value_object_set_property(result, "data", data);
    webkit_script_message_reply_return_value(reply->message, result);
    release_reply(reply);
}

static void reply_error(Reply *reply, const char *message) {
    webkit_script_message_reply_return_error_message(reply->message, message);
    release_reply(reply);
}

G_GNUC_BEGIN_IGNORE_DEPRECATIONS

static void open_tray_window(Host *host) {
    host->in_tray = FALSE;
    gtk_widget_show(GTK_WIDGET(host->window));
    gtk_window_deiconify(host->window);
    gtk_window_present(host->window);
}

static gboolean tray_is_available(Host *host) {
    return host->indicator_connected ||
        (host->legacy_tray && gtk_status_icon_get_visible(host->legacy_tray) && gtk_status_icon_is_embedded(host->legacy_tray));
}

static void tray_availability_changed(Host *host) {
    const gboolean available = tray_is_available(host);
    if (!available && host->in_tray) open_tray_window(host);
    if (available == host->tray_available) return;
    host->tray_available = available;
    g_autofree char *script = g_strdup_printf("void window.allonsyTrayAvailability?.(%s, %s)",
        available ? "true" : "false", host->close_to_tray ? "true" : "false");
    webkit_web_view_evaluate_javascript(host->view, script, -1, NULL, NULL, NULL, NULL, NULL);
}

#ifdef GDK_WINDOWING_X11
static void embedded_changed(GObject *icon, GParamSpec *property, gpointer context) {
    (void)icon;
    (void)property;
    tray_availability_changed(context);
}
#endif

static void indicator_connection_changed(AppIndicator *indicator, gboolean connected, gpointer context) {
    (void)indicator;
    Host *host = context;
    host->indicator_connected = connected;
    if (host->legacy_tray) gtk_status_icon_set_visible(host->legacy_tray, !connected);
    tray_availability_changed(host);
}

static void clear_indicator(Host *host) {
    if (!host->indicator) return;
    g_signal_handlers_disconnect_by_data(host->indicator, host);
    host->set_indicator_status(host->indicator, indicator_passive);
    g_clear_object(&host->indicator);
    host->indicator_connected = FALSE;
    if (host->legacy_tray) gtk_status_icon_set_visible(host->legacy_tray, TRUE);
}

static void check_tray_watcher(Host *host) {
    g_autofree gchar *owner = g_dbus_proxy_get_name_owner(host->tray_watcher);
    g_autoptr(GVariant) registered = g_dbus_proxy_get_cached_property(host->tray_watcher, "IsStatusNotifierHostRegistered");
    if (owner && registered && g_variant_is_of_type(registered, G_VARIANT_TYPE_BOOLEAN) &&
        g_variant_get_boolean(registered)) {
        if (!host->indicator) {
            host->indicator = host->new_indicator("allonsy", host->tray_icon_path, indicator_application_status);
            if (host->indicator) {
                g_signal_connect(host->indicator, "connection-changed", G_CALLBACK(indicator_connection_changed), host);
                host->set_indicator_menu(host->indicator, GTK_MENU(host->tray_menu));
                host->set_indicator_status(host->indicator, indicator_active);
            }
        }
    } else clear_indicator(host);
    tray_availability_changed(host);
}

static void watcher_owner_changed(GObject *proxy, GParamSpec *property, gpointer context) {
    (void)proxy;
    (void)property;
    check_tray_watcher(context);
}

static void watcher_properties_changed(GDBusProxy *proxy, GVariant *changed, gchar **invalidated, gpointer context) {
    (void)proxy;
    (void)changed;
    (void)invalidated;
    check_tray_watcher(context);
}

static void watcher_host_replied(GObject *source, GAsyncResult *result, gpointer context) {
    GDBusProxy *proxy = G_DBUS_PROXY(source);
    g_autoptr(GVariant) response = g_dbus_proxy_call_finish(proxy, result, NULL);
    if (!response || !g_variant_is_of_type(response, G_VARIANT_TYPE("(v)"))) return;
    g_autoptr(GVariant) registered = NULL;
    g_variant_get(response, "(v)", &registered);
    g_dbus_proxy_set_cached_property(proxy, "IsStatusNotifierHostRegistered", registered);
    check_tray_watcher(context);
}

static void watcher_signal(GDBusProxy *proxy, gchar *sender, gchar *name, GVariant *parameters, gpointer context) {
    (void)sender;
    (void)parameters;
    if (strcmp(name, "StatusNotifierHostRegistered") != 0 && strcmp(name, "StatusNotifierHostUnregistered") != 0) return;
    // KDE's watcher can signal a host change without emitting PropertiesChanged.
    g_dbus_proxy_call(proxy, "org.freedesktop.DBus.Properties.Get",
        g_variant_new("(ss)", "org.kde.StatusNotifierWatcher", "IsStatusNotifierHostRegistered"),
        G_DBUS_CALL_FLAGS_NO_AUTO_START, 2000, NULL, watcher_host_replied, context);
}

static void tray_watcher_ready(GObject *source, GAsyncResult *result, gpointer context) {
    (void)source;
    Host *host = context;
    host->tray_watcher = g_dbus_proxy_new_for_bus_finish(result, NULL);
    if (!host->tray_watcher) return;
    g_signal_connect(host->tray_watcher, "notify::g-name-owner", G_CALLBACK(watcher_owner_changed), host);
    g_signal_connect(host->tray_watcher, "g-properties-changed", G_CALLBACK(watcher_properties_changed), host);
    g_signal_connect(host->tray_watcher, "g-signal", G_CALLBACK(watcher_signal), host);
    check_tray_watcher(host);
}

static void tray_selected(GtkMenuItem *item, gpointer context) {
    Host *host = context;
    const char *action = g_object_get_data(G_OBJECT(item), "allonsy-tray-action");
    if (strcmp(action, "quit") == 0) {
        gtk_main_quit();
        return;
    }
    if (strcmp(action, "open") == 0 || strcmp(action, "paste") == 0) open_tray_window(host);
    if (strcmp(action, "open") == 0) return;
    g_autofree char *script = g_strdup_printf("void window.allonsyTrayAction?.('%s')", action);
    webkit_web_view_evaluate_javascript(host->view, script, -1, NULL, NULL, NULL, NULL, NULL);
}

static GtkWidget *append_tray_item(Host *host, const char *label, const char *action, gboolean enabled) {
    GtkWidget *item = gtk_menu_item_new_with_label(label);
    if (action) {
        g_object_set_data_full(G_OBJECT(item), "allonsy-tray-action", g_strdup(action), g_free);
        g_signal_connect(item, "activate", G_CALLBACK(tray_selected), host);
    }
    gtk_widget_set_sensitive(item, enabled);
    gtk_menu_shell_append(GTK_MENU_SHELL(host->tray_menu), item);
    return item;
}

#ifdef GDK_WINDOWING_X11
static void legacy_tray_activate(GtkStatusIcon *icon, gpointer context) {
    (void)icon;
    open_tray_window(context);
}

static void legacy_tray_menu(GtkStatusIcon *icon, guint button, guint time, gpointer context) {
    Host *host = context;
    webkit_web_view_evaluate_javascript(host->view, "void window.allonsyTrayRefresh?.()", -1, NULL, NULL, NULL, NULL, NULL);
    gtk_menu_popup(GTK_MENU(host->tray_menu), NULL, NULL, gtk_status_icon_position_menu, icon, button, time);
}
#endif

static void install_tray(Host *host) {
    host->tray_preference = g_build_filename(g_get_user_config_dir(), "allonsy", "close-to-tray", NULL);
    host->close_to_tray = !host->smoke && g_file_test(host->tray_preference, G_FILE_TEST_IS_REGULAR);
    host->tray_icon_path = g_build_filename(host->resources, "allonsy-mark.png", NULL);
    host->tray_menu = g_object_ref_sink(gtk_menu_new());
    host->tray_summary = append_tray_item(host, "Allonsy", NULL, FALSE);
    gtk_menu_shell_append(GTK_MENU_SHELL(host->tray_menu), gtk_separator_menu_item_new());
    append_tray_item(host, "Show Allonsy", "open", TRUE);
    append_tray_item(host, "Review clipboard links", "paste", TRUE);
    host->tray_run = append_tray_item(host, "Run queue", "run", FALSE);
    host->tray_pause = append_tray_item(host, "Pause download", "pause", FALSE);
    host->tray_resume = append_tray_item(host, "Resume paused download", "resume", FALSE);
    gtk_menu_shell_append(GTK_MENU_SHELL(host->tray_menu), gtk_separator_menu_item_new());
    append_tray_item(host, "Quit Allonsy", "quit", TRUE);
    gtk_widget_show_all(host->tray_menu);

#ifdef GDK_WINDOWING_X11
    if (GDK_IS_X11_DISPLAY(gdk_display_get_default())) {
        host->legacy_tray = gtk_status_icon_new_from_file(host->tray_icon_path);
        gtk_status_icon_set_title(host->legacy_tray, "Allonsy");
        g_signal_connect(host->legacy_tray, "activate", G_CALLBACK(legacy_tray_activate), host);
        g_signal_connect(host->legacy_tray, "popup-menu", G_CALLBACK(legacy_tray_menu), host);
        g_signal_connect(host->legacy_tray, "notify::embedded", G_CALLBACK(embedded_changed), host);
    }
#endif
    GModule *module = g_module_open("libayatana-appindicator3.so.1", G_MODULE_BIND_LOCAL);
    if (!module) return;
    gpointer new_indicator, set_status, set_menu;
    if (!g_module_symbol(module, "app_indicator_new", &new_indicator) ||
        !g_module_symbol(module, "app_indicator_set_status", &set_status) ||
        !g_module_symbol(module, "app_indicator_set_menu", &set_menu)) {
        g_module_close(module);
        return;
    }
    // GObject can retain the loaded type even after the last indicator is removed.
    g_module_make_resident(module);
    host->new_indicator = (AppIndicator *(*)(const gchar *, const gchar *, IndicatorCategory))new_indicator;
    host->set_indicator_status = (void (*)(AppIndicator *, IndicatorStatus))set_status;
    host->set_indicator_menu = (void (*)(AppIndicator *, GtkMenu *))set_menu;
    g_dbus_proxy_new_for_bus(G_BUS_TYPE_SESSION, G_DBUS_PROXY_FLAGS_DO_NOT_AUTO_START, NULL,
        "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher", "org.kde.StatusNotifierWatcher", NULL,
        tray_watcher_ready, host);
}

static void clear_tray(Host *host) {
    if (host->legacy_tray) g_signal_handlers_disconnect_by_data(host->legacy_tray, host);
    g_clear_object(&host->legacy_tray);
    if (host->tray_watcher) g_signal_handlers_disconnect_by_data(host->tray_watcher, host);
    g_clear_object(&host->tray_watcher);
    clear_indicator(host);
    gtk_widget_destroy(host->tray_menu);
    g_clear_object(&host->tray_menu);
    g_free(host->tray_preference);
    g_free(host->tray_icon_path);
}

static gboolean handle_window_delete(GtkWidget *window, GdkEvent *event, gpointer context) {
    (void)event;
    Host *host = context;
    if (!host->close_to_tray || !tray_is_available(host)) return FALSE;
    host->in_tray = TRUE;
    gtk_widget_hide(window);
    return TRUE;
}

static void update_tray_status(Host *host, JSCValue *report) {
    g_autoptr(JSCValue) summary = jsc_value_object_get_property(report, "summary");
    if (jsc_value_is_string(summary)) {
        g_autofree gchar *label = jsc_value_to_string(summary);
        if (strlen(label) <= 100) {
            gtk_menu_item_set_label(GTK_MENU_ITEM(host->tray_summary), label);
            if (host->legacy_tray) gtk_status_icon_set_tooltip_text(host->legacy_tray, label);
        }
    }
    g_autoptr(JSCValue) run = jsc_value_object_get_property(report, "run");
    g_autoptr(JSCValue) pause = jsc_value_object_get_property(report, "pause");
    g_autoptr(JSCValue) resume = jsc_value_object_get_property(report, "resume");
    gtk_widget_set_sensitive(host->tray_run, jsc_value_is_boolean(run) && jsc_value_to_boolean(run));
    gtk_widget_set_sensitive(host->tray_pause, jsc_value_is_boolean(pause) && jsc_value_to_boolean(pause));
    gtk_widget_set_sensitive(host->tray_resume, jsc_value_is_boolean(resume) && jsc_value_to_boolean(resume));
}

G_GNUC_END_IGNORE_DEPRECATIONS

static void reply_tray_setting(Host *host, Reply *reply) {
    g_autoptr(JSCValue) settings = jsc_value_new_object(reply->context, NULL, NULL);
    g_autoptr(JSCValue) available = jsc_value_new_boolean(reply->context, tray_is_available(host));
    g_autoptr(JSCValue) enabled = jsc_value_new_boolean(reply->context, host->close_to_tray);
    jsc_value_object_set_property(settings, "available", available);
    jsc_value_object_set_property(settings, "enabled", enabled);
    reply_data(reply, settings);
}

static void set_tray_setting(Host *host, JSCValue *request, Reply *reply) {
    g_autoptr(JSCValue) enabled_value = jsc_value_object_get_property(request, "enabled");
    const gboolean enabled = jsc_value_is_boolean(enabled_value) && jsc_value_to_boolean(enabled_value);
    if (enabled && !tray_is_available(host)) {
        reply_error(reply, "The system tray is unavailable.");
        return;
    }
    if (!host->smoke) {
        if (enabled) {
            g_autofree gchar *folder = g_path_get_dirname(host->tray_preference);
            g_autoptr(GError) error = NULL;
            if (g_mkdir_with_parents(folder, 0700) != 0 ||
                !g_file_set_contents(host->tray_preference, "", 0, &error)) {
                reply_error(reply, error ? error->message : g_strerror(errno));
                return;
            }
        } else if (g_unlink(host->tray_preference) != 0 && errno != ENOENT) {
            reply_error(reply, g_strerror(errno));
            return;
        }
    }
    host->close_to_tray = enabled;
    reply_tray_setting(host, reply);
}

static void clipboard_targets(GtkClipboard *clipboard, GdkAtom *targets, gint count, gpointer context) {
    (void)clipboard;
    Reply *reply = context;
    const gboolean available = count > 0 && (gtk_targets_include_text(targets, count) || gtk_targets_include_uri(targets, count));
    g_autoptr(JSCValue) value = jsc_value_new_boolean(reply->context, available);
    reply_data(reply, value);
}

static void reply_clipboard(Reply *reply, const char *text) {
    if (text && strlen(text) > 48 * 1024) {
        reply_error(reply, "Paste a smaller batch of links.");
        return;
    }
    g_autoptr(JSCValue) value = jsc_value_new_string(reply->context, text ? text : "");
    reply_data(reply, value);
}

static void clipboard_uris(GtkClipboard *clipboard, gchar **uris, gpointer context) {
    (void)clipboard;
    g_autofree gchar *text = uris ? g_strjoinv("\n", uris) : NULL;
    reply_clipboard(context, text);
}

static void clipboard_text(GtkClipboard *clipboard, const gchar *text, gpointer context) {
    if (text) reply_clipboard(context, text);
    else gtk_clipboard_request_uris(clipboard, clipboard_uris, context);
}

static void choose_path(Host *host, Reply *reply, JSCValue *message, GtkFileChooserAction action) {
    const gboolean save = action == GTK_FILE_CHOOSER_ACTION_SAVE;
    const char *title = save ? "Save file" : action == GTK_FILE_CHOOSER_ACTION_OPEN ? "Import a file" : "Choose destination";
    GtkFileChooserNative *dialog = gtk_file_chooser_native_new(
        title, host->window, action, save ? "Save" : "Choose", "Cancel");
    GtkFileChooser *chooser = GTK_FILE_CHOOSER(dialog);
    if (save) {
        gtk_file_chooser_set_do_overwrite_confirmation(chooser, FALSE);
        g_autoptr(JSCValue) name = jsc_value_object_get_property(message, "name");
        if (jsc_value_is_string(name)) {
            g_autofree gchar *value = jsc_value_to_string(name);
            g_autofree gchar *basename = g_path_get_basename(value);
            gtk_file_chooser_set_current_name(chooser, basename);
        }
    }
    const gint selection = gtk_native_dialog_run(GTK_NATIVE_DIALOG(dialog));
    g_autofree gchar *path = selection == GTK_RESPONSE_ACCEPT ? gtk_file_chooser_get_filename(chooser) : NULL;
    g_autoptr(JSCValue) value = path && g_utf8_validate(path, -1, NULL)
        ? jsc_value_new_string(reply->context, path) : jsc_value_new_null(reply->context);
    g_object_unref(dialog);
    reply_data(reply, value);
}

static void engine_replied(GObject *process, GAsyncResult *result, gpointer context) {
    Reply *reply = context;
    g_autofree gchar *output = NULL;
    g_autoptr(GError) error = NULL;
    if (!g_subprocess_communicate_utf8_finish(G_SUBPROCESS(process), result, &output, NULL, &error) ||
        !g_subprocess_get_successful(G_SUBPROCESS(process)) || !output || !*output) {
        reply_error(reply, error ? error->message : "The Allonsy engine exited before replying.");
        return;
    }
    g_autoptr(JSCValue) value = jsc_value_new_string(reply->context, output);
    webkit_script_message_reply_return_value(reply->message, value);
    release_reply(reply);
}

static gboolean received_message(WebKitUserContentManager *manager, JSCValue *value,
                                 WebKitScriptMessageReply *message, gpointer context) {
    (void)manager;
    Host *host = context;
    if (g_strcmp0(webkit_web_view_get_uri(host->view), page_uri) != 0 || !jsc_value_is_object(value)) {
        webkit_script_message_reply_return_error_message(message, "Invalid desktop request.");
        return TRUE;
    }
    Reply *reply = keep_reply(message, value);
    g_autoptr(JSCValue) op_value = jsc_value_object_get_property(value, "op");
    g_autofree char *op = jsc_value_to_string(op_value);
    if (g_strcmp0(op, "tray_get") == 0) {
        reply_tray_setting(host, reply);
    } else if (g_strcmp0(op, "tray_set") == 0) {
        set_tray_setting(host, value, reply);
    } else if (g_strcmp0(op, "tray_status") == 0) {
        update_tray_status(host, value);
        g_autoptr(JSCValue) empty = jsc_value_new_null(reply->context);
        reply_data(reply, empty);
    } else if (g_strcmp0(op, "clipboard_available") == 0) {
        gtk_clipboard_request_targets(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), clipboard_targets, reply);
    } else if (g_strcmp0(op, "paste_links") == 0) {
        gtk_clipboard_request_text(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), clipboard_text, reply);
    } else if (g_strcmp0(op, "choose_directory") == 0) {
        choose_path(host, reply, value, GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER);
    } else if (g_strcmp0(op, "choose_file") == 0) {
        choose_path(host, reply, value, GTK_FILE_CHOOSER_ACTION_OPEN);
    } else if (g_strcmp0(op, "save_file") == 0) {
        choose_path(host, reply, value, GTK_FILE_CHOOSER_ACTION_SAVE);
    } else {
        g_autofree char *input = jsc_value_to_json(value, 0);
        if (!input || strlen(input) > 128 * 1024) {
            reply_error(reply, "The desktop request is too large or invalid.");
            return TRUE;
        }
        g_autoptr(GError) error = NULL;
        g_autoptr(GSubprocess) process = g_subprocess_new(
            G_SUBPROCESS_FLAGS_STDIN_PIPE | G_SUBPROCESS_FLAGS_STDOUT_PIPE | G_SUBPROCESS_FLAGS_STDERR_SILENCE,
            &error, host->engine, NULL);
        if (process) g_subprocess_communicate_utf8_async(process, input, NULL, engine_replied, reply);
        else reply_error(reply, error->message);
    }
    return TRUE;
}

static void request_asset(WebKitURISchemeRequest *request, gpointer context) {
    static const struct { const char *path; const char *type; } assets[] = {
        { "/index.html", "text/html" }, { "/app.js", "application/javascript" },
        { "/qrcodegen-v1.8.0-es6.js", "application/javascript" }, { "/transfer.js", "application/javascript" },
        { "/app.css", "text/css" }, { "/brand.css", "text/css" },
        { "/allonsy-mark.png", "image/png" }, { "/navigation-icons.png", "image/png" },
        { "/space-mono-regular.woff2", "font/woff2" }, { "/doto-allonsy.woff2", "font/woff2" },
    };
    Host *host = context;
    const char *uri = webkit_uri_scheme_request_get_uri(request);
    const char *origin = "allonsy://app";
    for (size_t i = 0; i < G_N_ELEMENTS(assets); i++) {
        if (!g_str_has_prefix(uri, origin) || strcmp(uri + strlen(origin), assets[i].path) != 0) continue;
        g_autofree char *path = g_build_filename(host->resources, assets[i].path + 1, NULL);
        char *contents = NULL;
        gsize size;
        g_autoptr(GError) error = NULL;
        if (!g_file_get_contents(path, &contents, &size, &error)) {
            webkit_uri_scheme_request_finish_error(request, error);
            return;
        }
        g_autoptr(GInputStream) stream = g_memory_input_stream_new_from_data(contents, size, g_free);
        webkit_uri_scheme_request_finish(request, stream, size, assets[i].type);
        return;
    }
    g_autoptr(GError) error = g_error_new_literal(G_IO_ERROR, G_IO_ERROR_NOT_FOUND, "Unknown Allonsy resource.");
    webkit_uri_scheme_request_finish_error(request, error);
}

static gboolean decide_policy(WebKitWebView *view, WebKitPolicyDecision *decision,
                              WebKitPolicyDecisionType type, gpointer context) {
    (void)view;
    (void)context;
    if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) return FALSE;
    WebKitNavigationAction *action = webkit_navigation_policy_decision_get_navigation_action(WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    const char *uri = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));
    if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION && g_strcmp0(uri, page_uri) == 0)
        return FALSE;
    webkit_policy_decision_ignore(decision);
    return TRUE;
}

static gint smoke_status = 1;

static gboolean finish_xembed_smoke(gpointer context) {
    Host *host = context;
    GtkWidget *window = GTK_WIDGET(host->window);
    if (host->in_tray && !gtk_widget_get_visible(window)) {
        g_signal_emit_by_name(host->legacy_tray, "activate");
        if (!host->in_tray && gtk_widget_get_visible(window)) {
            g_print("XEmbed tray registered, hid the window and restored it\n");
            smoke_status = 0;
        }
    }
    if (smoke_status != 0) g_printerr("XEmbed tray failed to hide or restore the window\n");
    gtk_main_quit();
    return G_SOURCE_REMOVE;
}

static gboolean test_xembed_tray(void) {
    return g_strcmp0(g_getenv("ALLONSY_TEST_XEMBED_TRAY"), "1") == 0;
}

static void smoke_replied(GObject *source, GAsyncResult *result, gpointer context) {
    g_autoptr(GError) error = NULL;
    g_autoptr(JSCValue) value = webkit_web_view_call_async_javascript_function_finish(WEBKIT_WEB_VIEW(source), result, &error);
    if (!value || !jsc_value_to_boolean(value)) {
        g_printerr("Desktop smoke test failed: %s\n", error ? error->message : "UI or engine is missing");
    } else if (test_xembed_tray()) {
        Host *host = context;
        if (host->legacy_tray && !host->indicator_connected && tray_is_available(host) && host->close_to_tray) {
            gtk_window_close(host->window);
            g_idle_add(finish_xembed_smoke, host);
            return;
        }
        g_printerr("The close-to-tray preference needs a registered XEmbed icon\n");
    } else smoke_status = 0;
    gtk_main_quit();
}

static void smoke_load(WebKitWebView *view, WebKitLoadEvent event, gpointer context) {
    if (event != WEBKIT_LOAD_FINISHED) return;
    const gboolean test_playback = g_strcmp0(g_getenv("ALLONSY_TEST_PLAYBACK"), "1") == 0;
    const char *bridge_check = "const bridge = window.webkit.messageHandlers.allonsy;"
        "const reply = await bridge.postMessage({ op: 'snapshot' });"
        "const tray = await bridge.postMessage({ op: 'tray_get' });"
        "const snapshot = JSON.parse(reply);"
        "if (!snapshot.ok || !tray.ok || typeof tray.data.available !== 'boolean' || tray.data.enabled ||"
        "    typeof linksIn !== 'function' || document.styleSheets[0].cssRules.length === 0) return false;";
    const char *playback_check = "const [file] = snapshot.data.media;"
        "await refresh();"
        "document.querySelector('[data-page=library]').click();"
        "const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));"
        "const playButton = () => document.querySelector(`[data-control=play-${file.id}]`);"
        "for (let attempt = 0; !playButton() && attempt < 30; attempt++) await sleep(100);"
        "playButton().click();"
        "const video = document.querySelector('#library-player-media');"
        "for (let attempt = 0; video.readyState < 2 && attempt < 100; attempt++) await sleep(100);"
        "if (video.readyState < 2) throw new Error(document.querySelector('#library-player-status').textContent);"
        "const endpoint = video.src.replace(/media$/, 'status');"
        "video.currentTime = 0.25;"
        "video.muted = true;"
        "await video.play();"
        "for (let attempt = 0; video.currentTime < 0.31 && attempt < 30; attempt++) await sleep(100);"
        "if (video.currentTime < 0.31) throw new Error('Playback did not advance');"
        "document.querySelector('#close-library-player').click();"
        "for (let attempt = 0; attempt < 10; attempt++) {"
        "  await sleep(250);"
        "  if (await fetch(endpoint, {cache: 'no-store'}).then(() => false, () => true)) return true;"
        "}"
        "throw new Error('Playback worker stayed active after close');";
    const char *tray_check = "for (let attempt = 0; attempt < 50; attempt++) {"
        "  const state = await bridge.postMessage({ op: 'tray_get' });"
        "  if (state.ok && state.data.available) {"
        "    const enabled = await bridge.postMessage({ op: 'tray_set', enabled: true });"
        "    if (!enabled.ok || !enabled.data.available || !enabled.data.enabled) throw new Error('Close-to-tray was not enabled');"
        "    return true;"
        "  }"
        "  await new Promise(resolve => setTimeout(resolve, 100));"
        "}"
        "throw new Error('No tray registered within five seconds');";
    const char *extra_check = test_xembed_tray() ? tray_check : test_playback ? playback_check : "return true;";
    g_autofree char *script = g_strconcat(bridge_check, extra_check, NULL);
    webkit_web_view_call_async_javascript_function(view, script, -1, NULL, NULL, NULL, NULL, smoke_replied, context);
}

static void close_window(GtkWidget *widget, gpointer context) {
    (void)widget;
    (void)context;
    gtk_main_quit();
}

int main(int argc, char **argv) {
    const gboolean smoke = argc == 2 && strcmp(argv[1], "--smoke-test") == 0;
    gtk_init(NULL, NULL);
    g_autofree char *executable = g_file_read_link("/proc/self/exe", NULL);
    if (!executable) return 1;
    g_autofree char *directory = g_path_get_dirname(executable);
    g_autofree char *engine = g_build_filename(directory, "allonsy-engine", NULL);
    g_autofree char *resources = g_build_filename(directory, "resources", NULL);
    g_autoptr(WebKitWebContext) web_context = webkit_web_context_new_ephemeral();
    WebKitSecurityManager *security = webkit_web_context_get_security_manager(web_context);
    webkit_security_manager_register_uri_scheme_as_secure(security, "allonsy");
    webkit_security_manager_register_uri_scheme_as_cors_enabled(security, "allonsy");
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    GtkWidget *web = webkit_web_view_new_with_context(web_context);
    Host host = { .window = GTK_WINDOW(window), .view = WEBKIT_WEB_VIEW(web), .engine = engine, .resources = resources, .smoke = smoke };
    webkit_web_context_register_uri_scheme(web_context, "allonsy", request_asset, &host, NULL);
    WebKitUserContentManager *manager = webkit_web_view_get_user_content_manager(host.view);
    WebKitUserScript *tray_script = webkit_user_script_new("window.allonsyHasTray = true;",
        WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START, NULL, NULL);
    webkit_user_content_manager_add_script(manager, tray_script);
    webkit_user_script_unref(tray_script);
    g_signal_connect(manager, "script-message-with-reply-received::allonsy", G_CALLBACK(received_message), &host);
    if (!webkit_user_content_manager_register_script_message_handler_with_reply(manager, "allonsy", NULL)) return 1;
    g_signal_connect(web, "decide-policy", G_CALLBACK(decide_policy), NULL);
    g_signal_connect(window, "destroy", G_CALLBACK(close_window), NULL);
    g_signal_connect(window, "delete-event", G_CALLBACK(handle_window_delete), &host);
    if (smoke) g_signal_connect(web, "load-changed", G_CALLBACK(smoke_load), &host);
    gtk_window_set_title(host.window, "Allonsy");
    gtk_window_set_default_size(host.window, 1090, 750);
    gtk_widget_set_size_request(window, 740, 530);
    gtk_container_add(GTK_CONTAINER(window), web);
    install_tray(&host);
    gtk_widget_show_all(window);
    webkit_web_view_load_uri(host.view, page_uri);
    gtk_main();
    clear_tray(&host);
    return smoke ? smoke_status : 0;
}
