#include "tray.h"

#include <string.h>

#include <string>
#include <utility>
#include <vector>

namespace {

constexpr char kWatcher[] = "org.kde.StatusNotifierWatcher";
constexpr char kWatcherPath[] = "/StatusNotifierWatcher";
constexpr char kItem[] = "org.kde.StatusNotifierItem";
constexpr char kItemPath[] = "/StatusNotifierItem";
constexpr char kMenu[] = "com.canonical.dbusmenu";
constexpr char kMenuPath[] = "/MenuBar";

// StatusNotifierItem clients display the pixmap and use DBusMenu for the
// context menu. Both interfaces run on the GTK main context.
constexpr char kInterfaces[] = R"xml(
<node>
  <interface name="org.kde.StatusNotifierItem">
    <method name="Activate"><arg type="i"/><arg type="i"/></method>
    <method name="SecondaryActivate"><arg type="i"/><arg type="i"/></method>
    <method name="ContextMenu"><arg type="i"/><arg type="i"/></method>
    <method name="Scroll"><arg type="i"/><arg type="s"/></method>
    <property name="Category" type="s" access="read"/>
    <property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="WindowId" type="u" access="read"/>
    <property name="IconName" type="s" access="read"/>
    <property name="IconPixmap" type="a(iiay)" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    <property name="ItemIsMenu" type="b" access="read"/>
    <property name="Menu" type="o" access="read"/>
    <signal name="NewIcon"/>
    <signal name="NewToolTip"/>
  </interface>
  <interface name="com.canonical.dbusmenu">
    <method name="GetLayout">
      <arg type="i"/><arg type="i"/><arg type="as"/>
      <arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/>
    </method>
    <method name="GetGroupProperties"><arg type="ai"/><arg type="as"/>
      <arg type="a(ia{sv})" direction="out"/>
    </method>
    <method name="GetProperty"><arg type="i"/><arg type="s"/>
      <arg type="v" direction="out"/>
    </method>
    <method name="Event"><arg type="i"/><arg type="s"/>
      <arg type="v"/><arg type="u"/>
    </method>
    <method name="EventGroup"><arg type="a(isvu)"/>
      <arg type="ai" direction="out"/>
    </method>
    <method name="AboutToShow"><arg type="i"/><arg type="b" direction="out"/></method>
    <method name="AboutToShowGroup"><arg type="ai"/>
      <arg type="ai" direction="out"/><arg type="ai" direction="out"/>
    </method>
    <property name="Version" type="u" access="read"/>
    <property name="TextDirection" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconThemePath" type="as" access="read"/>
    <signal name="LayoutUpdated"><arg type="u"/><arg type="i"/></signal>
  </interface>
</node>
)xml";

FlValue* lookup(FlValue* map, const char* key) {
  return map != nullptr && fl_value_get_type(map) == FL_VALUE_TYPE_MAP
             ? fl_value_lookup_string(map, key)
             : nullptr;
}

const char* string_value(FlValue* map, const char* key, const char* fallback) {
  FlValue* value = lookup(map, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : fallback;
}

enum class Action { kShow, kOpenAgent, kQuit, kStatus, kSeparator };

struct MenuItem {
  int id;
  Action action;
  std::string label;
  std::string agent;
};

struct Tray {
  GtkWindow* window;
  FlMethodChannel* channel;
  std::string icon_path;
  GDBusConnection* bus = nullptr;
  guint item_export = 0;
  guint menu_export = 0;
  guint watcher = 0;
  guint host_unregistered = 0;
  std::string watcher_owner;
  bool hidden = false;
  bool quitting = false;
  bool dot = false;
  GVariant* icon = nullptr;
  std::string tooltip;
  std::vector<MenuItem> items;
  guint revision = 0;
  int next_id = 1;

  Tray(GtkWindow* window, FlMethodChannel* channel, const char* icon_path)
      : window(window), channel(channel), icon_path(icon_path) {}

  ~Tray() {
    stop();
    g_clear_pointer(&icon, g_variant_unref);
    fl_method_channel_set_method_call_handler(channel, nullptr, nullptr,
                                              nullptr);
    g_object_unref(channel);
  }

  void present() {
    hidden = false;
    gtk_window_present(window);
  }

  void activate(const char* agent = nullptr) {
    present();
    g_autoptr(FlValue) value =
        agent == nullptr ? nullptr : fl_value_new_string(agent);
    fl_method_channel_invoke_method(channel, "open", value, nullptr, nullptr,
                                    nullptr);
  }

  void quit() {
    // Let Flutter handle the usual exit confirmation and cleanup.
    present();
    quitting = true;
    gtk_window_close(window);
  }

  // A watcher can exist without a panel. Check both the host and our entry
  // before hiding, with a short timeout if the panel has stopped responding.
  bool can_hide() const {
    if (bus == nullptr || watcher_owner.empty()) return false;
    g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
        bus, watcher_owner.c_str(), kWatcherPath,
        "org.freedesktop.DBus.Properties", "GetAll",
        g_variant_new("(s)", kWatcher), G_VARIANT_TYPE("(a{sv})"),
        G_DBUS_CALL_FLAGS_NONE, 250, nullptr, nullptr);
    if (reply == nullptr) return false;
    g_autoptr(GVariant) properties = g_variant_get_child_value(reply, 0);
    gboolean hosted = FALSE;
    if (!g_variant_lookup(properties, "IsStatusNotifierHostRegistered", "b",
                          &hosted) ||
        !hosted) {
      return false;
    }
    g_autoptr(GVariant) registered =
        g_variant_lookup_value(properties, "RegisteredStatusNotifierItems",
                               G_VARIANT_TYPE_STRING_ARRAY);
    if (registered == nullptr) return false;
    const char* name = g_dbus_connection_get_unique_name(bus);
    const std::string address = std::string(name) + kItemPath;
    GVariantIter entries;
    g_variant_iter_init(&entries, registered);
    const char* entry;
    while (g_variant_iter_next(&entries, "&s", &entry)) {
      if (entry == address || strcmp(entry, name) == 0) return true;
    }
    return false;
  }

  void stop() {
    if (bus == nullptr) return;
    if (watcher != 0) g_bus_unwatch_name(watcher);
    if (host_unregistered != 0) {
      g_dbus_connection_signal_unsubscribe(bus, host_unregistered);
    }
    if (item_export != 0) g_dbus_connection_unregister_object(bus, item_export);
    if (menu_export != 0) g_dbus_connection_unregister_object(bus, menu_export);
    g_dbus_connection_close(bus, nullptr, nullptr, nullptr);
    g_clear_object(&bus);
    item_export = 0;
    menu_export = 0;
    watcher = 0;
    host_unregistered = 0;
    watcher_owner.clear();
  }

  void update_icon() {
    g_autoptr(GdkPixbuf) source = gdk_pixbuf_new_from_file_at_scale(
        icon_path.c_str(), 48, 48, TRUE, nullptr);
    if (source == nullptr) return;
    const int width = gdk_pixbuf_get_width(source);
    const int height = gdk_pixbuf_get_height(source);
    const int channels = gdk_pixbuf_get_n_channels(source);
    const int stride = gdk_pixbuf_get_rowstride(source);
    const auto* pixels = gdk_pixbuf_read_pixels(source);
    std::vector<guint8> argb;
    argb.reserve(width * height * 4);
    for (int y = 0; y < height; ++y) {
      for (int x = 0; x < width; ++x) {
        const auto* pixel = pixels + y * stride + x * channels;
        const int dx = x - (width - 8);
        const int dy = y - 8;
        if (dot && dx * dx + dy * dy <= 49) {
          argb.insert(argb.end(), {255, 232, 91, 38});
        } else {
          argb.insert(argb.end(), {channels == 4 ? pixel[3] : guint8{255},
                                   pixel[0], pixel[1], pixel[2]});
        }
      }
    }
    GVariantBuilder images;
    g_variant_builder_init(&images, G_VARIANT_TYPE("a(iiay)"));
    g_variant_builder_add(
        &images, "(ii@ay)", width, height,
        g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, argb.data(), argb.size(),
                                  1));
    g_clear_pointer(&icon, g_variant_unref);
    icon = g_variant_ref_sink(g_variant_builder_end(&images));
  }

  void emit(const char* path, const char* interface, const char* signal,
            GVariant* args = nullptr) {
    g_dbus_connection_emit_signal(bus, nullptr, path, interface, signal, args,
                                  nullptr);
  }

  void update_menu(FlValue* state) {
    items.clear();
    auto add = [this](Action action, const char* label = "",
                      const char* agent = "") {
      // DBusMenu treats underscores as mnemonics. Titles are literal text.
      std::string text;
      for (const char* ch = label; *ch != '\0'; ++ch) {
        if (*ch == '_') text += '_';
        text += *ch;
      }
      items.push_back({next_id++, action, std::move(text), agent});
    };
    FlValue* labels = lookup(state, "labels");
    add(Action::kShow, string_value(labels, "show", "Show BaoCode"));
    FlValue* waiting = lookup(state, "waiting");
    if (waiting != nullptr &&
        fl_value_get_type(waiting) == FL_VALUE_TYPE_LIST &&
        fl_value_get_length(waiting) > 0) {
      add(Action::kSeparator);
      add(Action::kStatus, string_value(labels, "waiting", "Waiting for You"));
      for (size_t i = 0; i < fl_value_get_length(waiting); ++i) {
        FlValue* row = fl_value_get_list_value(waiting, i);
        const char* id = string_value(row, "id", nullptr);
        if (id != nullptr)
          add(Action::kOpenAgent, string_value(row, "title", ""), id);
      }
    }
    if (const char* running = string_value(labels, "running", nullptr)) {
      add(Action::kSeparator);
      add(Action::kStatus, running);
    }
    add(Action::kSeparator);
    add(Action::kQuit, string_value(labels, "quit", "Quit BaoCode"));
    ++revision;
  }

  const MenuItem* find(int id) const {
    for (const auto& item : items) {
      if (item.id == id) return &item;
    }
    return nullptr;
  }

  static GVariant* menu_properties(const MenuItem* item, char** filter) {
    GVariantBuilder properties;
    g_variant_builder_init(&properties, G_VARIANT_TYPE_VARDICT);
    auto add = [&properties, filter](const char* name, GVariant* value) {
      if (filter == nullptr || *filter == nullptr ||
          g_strv_contains(filter, name)) {
        g_variant_builder_add(&properties, "{sv}", name, value);
      } else {
        g_variant_unref(value);
      }
    };
    if (item == nullptr) {
      add("children-display", g_variant_new_string("submenu"));
    } else if (item->action == Action::kSeparator) {
      add("type", g_variant_new_string("separator"));
    } else {
      add("label", g_variant_new_string(item->label.c_str()));
      add("enabled", g_variant_new_boolean(item->action != Action::kStatus));
    }
    return g_variant_builder_end(&properties);
  }

  static GVariant* empty_array(const char* child_type) {
    return g_variant_new_array(G_VARIANT_TYPE(child_type), nullptr, 0);
  }

  GVariant* layout(const MenuItem* item, int depth, char** filter) const {
    GVariantBuilder children;
    g_variant_builder_init(&children, G_VARIANT_TYPE("av"));
    if (item == nullptr && depth != 0) {
      for (const auto& row : items) {
        g_variant_builder_add(&children, "v", layout(&row, 0, filter));
      }
    }
    return g_variant_new("(i@a{sv}av)", item == nullptr ? 0 : item->id,
                         menu_properties(item, filter), &children);
  }

  bool menu_event(int id, const char* event) {
    const MenuItem* item = find(id);
    if (item == nullptr) return id == 0;
    if (strcmp(event, "clicked") != 0) return true;
    switch (item->action) {
      case Action::kShow:
        activate();
        break;
      case Action::kOpenAgent:
        activate(item->agent.c_str());
        break;
      case Action::kQuit:
        quit();
        break;
      case Action::kStatus:
      case Action::kSeparator:
        break;
    }
    return true;
  }

  GVariant* menu_call(const char* method, GVariant* args) {
    if (strcmp(method, "GetLayout") == 0) {
      int id, depth;
      g_autofree char** filter = nullptr;
      g_variant_get(args, "(ii^a&s)", &id, &depth, &filter);
      const MenuItem* item = find(id);
      if (id != 0 && item == nullptr) return nullptr;
      return g_variant_new("(u@(ia{sv}av))", revision,
                           layout(item, depth, filter));
    }
    if (strcmp(method, "GetGroupProperties") == 0) {
      g_autoptr(GVariantIter) ids = nullptr;
      g_autofree char** filter = nullptr;
      g_variant_get(args, "(ai^a&s)", &ids, &filter);
      GVariantBuilder group;
      g_variant_builder_init(&group, G_VARIANT_TYPE("a(ia{sv})"));
      int id;
      while (g_variant_iter_next(ids, "i", &id)) {
        const MenuItem* item = find(id);
        if (id == 0 || item != nullptr) {
          g_variant_builder_add(&group, "(i@a{sv})", id,
                                menu_properties(item, filter));
        }
      }
      return g_variant_new("(a(ia{sv}))", &group);
    }
    if (strcmp(method, "GetProperty") == 0) {
      int id;
      const char* name;
      g_variant_get(args, "(i&s)", &id, &name);
      const MenuItem* item = find(id);
      if (id != 0 && item == nullptr) return nullptr;
      g_autoptr(GVariant) props =
          g_variant_ref_sink(menu_properties(item, nullptr));
      g_autoptr(GVariant) value = g_variant_lookup_value(props, name, nullptr);
      return value == nullptr ? nullptr : g_variant_new("(v)", value);
    }
    if (strcmp(method, "Event") == 0) {
      int id;
      const char* event;
      g_variant_get(args, "(i&svu)", &id, &event, nullptr, nullptr);
      return menu_event(id, event) ? g_variant_new("()") : nullptr;
    }
    if (strcmp(method, "EventGroup") == 0 ||
        strcmp(method, "AboutToShowGroup") == 0) {
      g_autoptr(GVariant) entries = g_variant_get_child_value(args, 0);
      const bool events =
          g_variant_is_of_type(entries, G_VARIANT_TYPE("a(isvu)"));
      GVariantBuilder errors;
      g_variant_builder_init(&errors, G_VARIANT_TYPE("ai"));
      GVariantIter iter;
      g_variant_iter_init(&iter, entries);
      int id;
      const char* event;
      while (events ? g_variant_iter_next(&iter, "(i&svu)", &id, &event,
                                          nullptr, nullptr)
                    : g_variant_iter_next(&iter, "i", &id)) {
        if (events ? !menu_event(id, event) : id != 0 && find(id) == nullptr) {
          g_variant_builder_add(&errors, "i", id);
        }
      }
      return events ? g_variant_new("(ai)", &errors)
                    : g_variant_new("(@aiai)", empty_array("i"), &errors);
    }
    return g_variant_new("(b)", FALSE);  // AboutToShow: layout stays current.
  }

  static void method_call(GDBusConnection*, const gchar*, const gchar*,
                          const gchar* interface, const gchar* method,
                          GVariant* args, GDBusMethodInvocation* call,
                          gpointer data) {
    auto* tray = static_cast<Tray*>(data);
    if (strcmp(interface, kItem) == 0) {
      if (strcmp(method, "Activate") == 0 ||
          strcmp(method, "SecondaryActivate") == 0) {
        tray->activate();
      }
      g_dbus_method_invocation_return_value(call, nullptr);
      return;
    }
    if (GVariant* result = tray->menu_call(method, args)) {
      g_dbus_method_invocation_return_value(call, result);
    } else {
      g_dbus_method_invocation_return_error_literal(
          call, G_DBUS_ERROR, G_DBUS_ERROR_INVALID_ARGS,
          "Unknown menu item or property");
    }
  }

  static GVariant* get_property(GDBusConnection*, const gchar*, const gchar*,
                                const gchar* interface, const gchar* property,
                                GError**, gpointer data) {
    auto* tray = static_cast<Tray*>(data);
    if (strcmp(interface, kMenu) == 0) {
      if (strcmp(property, "Version") == 0) return g_variant_new_uint32(3);
      if (strcmp(property, "TextDirection") == 0) {
        return g_variant_new_string(gtk_widget_get_direction(GTK_WIDGET(
                                        tray->window)) == GTK_TEXT_DIR_RTL
                                        ? "rtl"
                                        : "ltr");
      }
      if (strcmp(property, "Status") == 0)
        return g_variant_new_string("normal");
      return empty_array("s");
    }
    if (strcmp(property, "Category") == 0)
      return g_variant_new_string("ApplicationStatus");
    if (strcmp(property, "Id") == 0) return g_variant_new_string("baocode");
    if (strcmp(property, "Title") == 0) return g_variant_new_string("BaoCode");
    if (strcmp(property, "Status") == 0) return g_variant_new_string("Active");
    if (strcmp(property, "WindowId") == 0) return g_variant_new_uint32(0);
    if (strcmp(property, "IconName") == 0) return g_variant_new_string("");
    if (strcmp(property, "IconPixmap") == 0) {
      return tray->icon == nullptr ? empty_array("(iiay)")
                                   : g_variant_ref(tray->icon);
    }
    if (strcmp(property, "ToolTip") == 0) {
      return g_variant_new("(s@a(iiay)ss)", "", empty_array("(iiay)"),
                           tray->tooltip.c_str(), "");
    }
    if (strcmp(property, "ItemIsMenu") == 0)
      return g_variant_new_boolean(FALSE);
    return g_variant_new_object_path(kMenuPath);
  }

  bool start() {
    g_autoptr(GError) error = nullptr;
    g_autofree char* address =
        g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, nullptr, &error);
    if (address != nullptr) {
      // Give the tray its own bus name so turning it off removes the item
      // from panels that track a StatusNotifierItem by the sender's lifetime.
      bus = g_dbus_connection_new_for_address_sync(
          address,
          static_cast<GDBusConnectionFlags>(
              G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
              G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
          nullptr, nullptr, &error);
    }
    if (bus == nullptr) return false;
    g_autoptr(GDBusNodeInfo) interfaces =
        g_dbus_node_info_new_for_xml(kInterfaces, &error);
    static const GDBusInterfaceVTable vtable = {
        method_call, get_property, nullptr, {}};
    if (interfaces != nullptr) {
      item_export = g_dbus_connection_register_object(
          bus, kItemPath, interfaces->interfaces[0], &vtable, this, nullptr,
          &error);
      if (item_export != 0) {
        menu_export = g_dbus_connection_register_object(
            bus, kMenuPath, interfaces->interfaces[1], &vtable, this, nullptr,
            &error);
      }
    }
    if (menu_export == 0) {
      g_warning("BaoCode tray: %s", error->message);
      stop();
      return false;
    }
    watcher = g_bus_watch_name_on_connection(
        bus, kWatcher, G_BUS_NAME_WATCHER_FLAGS_NONE,
        [](GDBusConnection* bus, const gchar*, const gchar* owner,
           gpointer data) {
          auto* tray = static_cast<Tray*>(data);
          tray->watcher_owner = owner;
          g_dbus_connection_call(
              bus, owner, kWatcherPath, kWatcher, "RegisterStatusNotifierItem",
              g_variant_new("(s)", kItemPath), nullptr, G_DBUS_CALL_FLAGS_NONE,
              -1, nullptr, nullptr, nullptr);
        },
        [](GDBusConnection*, const gchar*, gpointer data) {
          auto* tray = static_cast<Tray*>(data);
          tray->watcher_owner.clear();
          if (tray->hidden) tray->present();
        },
        this, nullptr);
    host_unregistered = g_dbus_connection_signal_subscribe(
        bus, kWatcher, kWatcher, "StatusNotifierHostUnregistered", kWatcherPath,
        nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
        [](GDBusConnection*, const gchar*, const gchar*, const gchar*,
           const gchar*, GVariant*, gpointer data) {
          auto* tray = static_cast<Tray*>(data);
          if (tray->hidden && !tray->can_hide()) tray->present();
        },
        this, nullptr);
    return true;
  }

  bool set(FlValue* state) {
    if (state == nullptr || fl_value_get_type(state) == FL_VALUE_TYPE_NULL) {
      if (hidden) present();
      stop();
      return true;
    }
    FlValue* badge = lookup(state, "dot");
    const bool show_dot = badge != nullptr &&
                          fl_value_get_type(badge) == FL_VALUE_TYPE_BOOL &&
                          fl_value_get_bool(badge);
    const bool icon_changed = icon == nullptr || dot != show_dot;
    dot = show_dot;
    if (icon_changed) update_icon();
    if (icon == nullptr) return false;
    const char* title = string_value(state, "tooltip", "BaoCode");
    const bool tooltip_changed = tooltip != title;
    tooltip = title;
    update_menu(state);
    if (bus != nullptr && g_dbus_connection_is_closed(bus)) stop();
    if (bus == nullptr) return start();
    if (icon_changed) emit(kItemPath, kItem, "NewIcon");
    if (tooltip_changed) emit(kItemPath, kItem, "NewToolTip");
    emit(kMenuPath, kMenu, "LayoutUpdated", g_variant_new("(ui)", revision, 0));
    return true;
  }
};

}  // namespace

void linux_tray_register(GtkWindow* window, FlBinaryMessenger* messenger,
                         const char* assets_path) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  auto* channel = fl_method_channel_new(messenger, "baocode/attention",
                                        FL_METHOD_CODEC(codec));
  g_autofree char* icon_path = g_build_filename(
      assets_path, "assets", "branding", "app_icon.png", nullptr);
  auto* tray = new Tray(window, channel, icon_path);
  g_object_set_data_full(
      G_OBJECT(window), "baocode-tray", tray,
      [](gpointer data) { delete static_cast<Tray*>(data); });
  fl_method_channel_set_method_call_handler(
      channel,
      [](FlMethodChannel*, FlMethodCall* call, gpointer data) {
        auto* tray = static_cast<Tray*>(data);
        const char* method = fl_method_call_get_name(call);
        g_autoptr(FlMethodResponse) response = nullptr;
        if (strcmp(method, "setTray") == 0) {
          response =
              tray->set(fl_method_call_get_args(call))
                  ? FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr))
                  : FL_METHOD_RESPONSE(fl_method_error_response_new(
                        "tray", "Could not publish the Linux tray item",
                        nullptr));
        } else if (strcmp(method, "ensureTray") == 0) {
          g_autoptr(FlValue) ready = fl_value_new_bool(tray->can_hide());
          response = FL_METHOD_RESPONSE(fl_method_success_response_new(ready));
        } else {
          response =
              FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
        }
        fl_method_call_respond(call, response, nullptr);
      },
      tray, nullptr);
  g_signal_connect(
      window, "delete-event",
      G_CALLBACK(+[](GtkWidget* widget, GdkEvent*, gpointer data) -> gboolean {
        auto* tray = static_cast<Tray*>(data);
        if (std::exchange(tray->quitting, false) || !tray->can_hide())
          return FALSE;
        tray->hidden = true;
        gtk_widget_hide(widget);
        return TRUE;
      }),
      tray);
  g_signal_connect_swapped(window, "destroy",
                           G_CALLBACK(+[](Tray* tray) { tray->stop(); }), tray);
}
