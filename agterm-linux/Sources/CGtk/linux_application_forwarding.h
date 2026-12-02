#pragma once

#include <gio/gio.h>

/* Register for forwarding only. If the owner disappears before registration, the
 * caller can still probe and let g_application_run elect a primary as usual. */
static inline gboolean
agterm_try_register_remote(GApplication *app)
{
    GApplicationFlags flags = g_application_get_flags(app);
    const char *app_id = g_application_get_application_id(app);
    if ((flags & G_APPLICATION_NON_UNIQUE) || app_id == NULL)
        return FALSE;
    if (g_application_get_is_registered(app))
        return g_application_get_is_remote(app);

    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (bus == NULL)
        return FALSE;

    GVariant *reply = g_dbus_connection_call_sync(
        bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
        "NameHasOwner", g_variant_new("(s)", app_id), G_VARIANT_TYPE("(b)"),
        G_DBUS_CALL_FLAGS_NONE, 2000, NULL, NULL);
    gboolean owned = FALSE;
    if (reply != NULL) {
        g_variant_get(reply, "(b)", &owned);
        g_variant_unref(reply);
    }

    if (owned) {
        g_application_set_flags(app, flags | G_APPLICATION_IS_LAUNCHER);
        if (!g_application_register(app, NULL, NULL))
            g_application_set_flags(app, flags);
    }
    g_object_unref(bus);
    return g_application_get_is_registered(app) && g_application_get_is_remote(app);
}
