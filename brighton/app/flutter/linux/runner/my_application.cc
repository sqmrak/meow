#include "my_application.h"

#include <flutter_linux/flutter_linux.h>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  gint saved_width, saved_height;
  gboolean saved_maximized;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView *view)
{
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

static void window_call(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  MyApplication* self = MY_APPLICATION(data);
  GtkWindow* window = self->window;
  const gchar* method = fl_method_call_get_name(call);
  if (g_strcmp0(method, "compact") == 0) {
    double aspect = fl_value_get_float(fl_method_call_get_args(call));
    GtkWidget* widget = GTK_WIDGET(window);
    if (!self->saved_width) {
      gtk_window_get_size(window, &self->saved_width, &self->saved_height);
      self->saved_maximized = gtk_window_is_maximized(window);
      if (self->saved_maximized) gtk_window_unmaximize(window);
    }
    GdkMonitor* monitor = gdk_display_get_monitor_at_window(
        gtk_widget_get_display(widget), gtk_widget_get_window(widget));
    GdkRectangle area;
    gdk_monitor_get_workarea(monitor, &area);
    gint height = static_cast<gint>(0.85 * MIN(area.height, area.width / aspect));
    gtk_widget_set_size_request(widget, 1, 1);
    GdkGeometry geometry{};
    geometry.min_aspect = geometry.max_aspect = aspect;
    gtk_window_set_geometry_hints(window, nullptr, &geometry, GDK_HINT_ASPECT);
    gtk_window_resize(window, static_cast<gint>(height * aspect), height);
  } else if (g_strcmp0(method, "restore") == 0) {
    if (self->saved_width) {
      gtk_window_set_geometry_hints(window, nullptr, nullptr, GdkWindowHints(0));
      gtk_widget_set_size_request(GTK_WIDGET(window), 340, 360);
      gtk_window_resize(window, self->saved_width, self->saved_height);
      if (self->saved_maximized) gtk_window_maximize(window);
      self->saved_width = 0;
    }
  } else if (g_strcmp0(method, "minimize") == 0) {
    gtk_window_iconify(window);
  } else if (g_strcmp0(method, "maximize") == 0) {
    if (gtk_window_is_maximized(window))
      gtk_window_unmaximize(window);
    else
      gtk_window_maximize(window);
  } else if (g_strcmp0(method, "move") == 0) {
    GdkSeat* seat = gdk_display_get_default_seat(gtk_widget_get_display(GTK_WIDGET(window)));
    if (seat != nullptr) {
      GdkDevice* pointer = gdk_seat_get_pointer(seat);
      if (pointer != nullptr) {
        gint x, y;
        gdk_device_get_position(pointer, nullptr, &x, &y);
        gdk_window_begin_move_drag_for_device(
            gtk_widget_get_window(GTK_WIDGET(window)), pointer, 1, x, y,
            GDK_CURRENT_TIME);
      }
    }
  } else if (g_strcmp0(method, "close") == 0) {
    gtk_window_close(window);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  fl_method_call_respond_success(call, nullptr, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  if (self->window != nullptr) {
    gtk_window_present(self->window);
    return;
  }
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = GTK_WINDOW(g_object_ref(window));

  gtk_window_set_title(window, "Brighton");
  gtk_window_set_decorated(window, FALSE);
  gtk_widget_set_size_request(GTK_WIDGET(window), 340, 360);
  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000 for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb), self);
  gtk_widget_realize(GTK_WIDGET(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "dev.brighton.app/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(window_channel, window_call, self, nullptr);
  g_object_set_data_full(G_OBJECT(view), "brighton-window-channel",
                         window_channel, g_object_unref);

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
     g_warning("Failed to register: %s", error->message);
     *exit_status = 1;
     return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

static void my_application_shutdown(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  // flutter detaches the window before quitting, so gtk no longer owns its teardown
  if (self->window != nullptr) {
    gtk_widget_destroy(GTK_WIDGET(self->window));
    g_clear_object(&self->window);
  }
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID,
                                     "flags", G_APPLICATION_NON_UNIQUE,
                                     nullptr));
}
