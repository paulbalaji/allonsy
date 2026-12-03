#include <gtk/gtk.h>
#include <webkit2/webkit2.h>

static const char *page_uri = "allonsy://app/index.html";

typedef struct {
    GtkWindow *window;
    WebKitWebView *view;
    char *engine;
    char *resources;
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
    if (g_strcmp0(op, "clipboard_available") == 0) {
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

static void smoke_replied(GObject *source, GAsyncResult *result, gpointer context) {
    (void)context;
    g_autoptr(GError) error = NULL;
    g_autoptr(JSCValue) value = webkit_web_view_call_async_javascript_function_finish(WEBKIT_WEB_VIEW(source), result, &error);
    if (value && jsc_value_to_boolean(value)) smoke_status = 0;
    else g_printerr("Desktop smoke test failed: %s\n", error ? error->message : "UI or engine is missing");
    gtk_main_quit();
}

static void smoke_load(WebKitWebView *view, WebKitLoadEvent event, gpointer context) {
    (void)context;
    if (event != WEBKIT_LOAD_FINISHED) return;
    const char *script = "const reply = await window.webkit.messageHandlers.allonsy.postMessage({ op: 'snapshot' });"
        "return JSON.parse(reply).ok && typeof linksIn === 'function' && document.styleSheets[0].cssRules.length > 0;";
    webkit_web_view_call_async_javascript_function(view, script, -1, NULL, NULL, NULL, NULL, smoke_replied, NULL);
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
    Host host = { GTK_WINDOW(window), WEBKIT_WEB_VIEW(web), engine, resources };
    webkit_web_context_register_uri_scheme(web_context, "allonsy", request_asset, &host, NULL);
    WebKitUserContentManager *manager = webkit_web_view_get_user_content_manager(host.view);
    g_signal_connect(manager, "script-message-with-reply-received::allonsy", G_CALLBACK(received_message), &host);
    if (!webkit_user_content_manager_register_script_message_handler_with_reply(manager, "allonsy", NULL)) return 1;
    g_signal_connect(web, "decide-policy", G_CALLBACK(decide_policy), NULL);
    g_signal_connect(window, "destroy", G_CALLBACK(close_window), NULL);
    if (smoke) g_signal_connect(web, "load-changed", G_CALLBACK(smoke_load), NULL);
    gtk_window_set_title(host.window, "Allonsy");
    gtk_window_set_default_size(host.window, 1090, 750);
    gtk_widget_set_size_request(window, 740, 530);
    gtk_container_add(GTK_CONTAINER(window), web);
    gtk_widget_show_all(window);
    webkit_web_view_load_uri(host.view, page_uri);
    gtk_main();
    return smoke ? smoke_status : 0;
}
