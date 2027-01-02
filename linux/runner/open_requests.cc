#include "open_requests.h"

#include <gio/gio.h>
#include <string.h>

namespace {

// Adds |paths| to |list| as Flutter takes them (see OpenRequests).
void add_to(FlValue* list, const std::vector<std::string>& paths) {
  if (!is_request(paths)) {
    for (const std::string& path : paths) {
      fl_value_append_take(list, fl_value_new_string(path.c_str()));
    }
    return;
  }
  FlValue* request = fl_value_new_list();
  for (const std::string& argument : paths) {
    fl_value_append_take(request, fl_value_new_string(argument.c_str()));
  }
  fl_value_append_take(list, request);
}

// Flutter's strings, and D-Bus's, are UTF-8: a name that is not cannot go.
void add_utf8(std::vector<std::string>& paths, const char* path) {
  if (path != nullptr && path[0] != '\0' &&
      g_utf8_validate(path, -1, nullptr)) {
    paths.push_back(path);
  }
}

}  // namespace

OpenRequests::OpenRequests(const std::vector<std::string>& pending)
    : pending_(fl_value_new_list()) {
  add_to(pending_, pending);
}

OpenRequests::~OpenRequests() {
  if (channel_ != nullptr) {
    fl_method_channel_set_method_call_handler(channel_, nullptr, nullptr,
                                              nullptr);
    g_object_unref(channel_);
  }
  fl_value_unref(pending_);
}

void OpenRequests::attach(FlBinaryMessenger* messenger) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  channel_ =
      fl_method_channel_new(messenger, "baocode/open", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel_, method_call, this,
                                            nullptr);
}

void OpenRequests::method_call(FlMethodChannel*, FlMethodCall* call,
                               gpointer user_data) {
  auto* self = static_cast<OpenRequests*>(user_data);
  const char* method = fl_method_call_get_name(call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (strcmp(method, "takePending") == 0) {
    response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(self->pending_));
    fl_value_unref(self->pending_);
    self->pending_ = fl_value_new_list();
    self->ready_ = true;
  } else if (strcmp(method, "stop") == 0) {
    self->ready_ = false;
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

void OpenRequests::deliver(const std::vector<std::string>& paths) {
  if (paths.empty()) return;
  if (!ready_) {
    add_to(pending_, paths);
    return;
  }
  g_autoptr(FlValue) list = fl_value_new_list();
  add_to(list, paths);
  fl_method_channel_invoke_method(channel_, "open", list, nullptr, nullptr,
                                  nullptr);
}

bool is_request(const std::vector<std::string>& paths) {
  return !paths.empty() &&
         (paths.front() == kCodeRequestFlag ||
          paths.front() == kAgentRequestFlag ||
          paths.front() == kLinkRequestFlag);
}

std::vector<std::string> open_requests_from_arguments(char** arguments) {
  std::vector<std::string> paths;
  if (arguments == nullptr || arguments[0] == nullptr) return paths;
  const char* first = arguments[0];
  // The folder and the arguments as they were typed.
  if (strcmp(first, kCodeRequestFlag) == 0) {
    for (char** argument = arguments; *argument != nullptr; argument++) {
      add_utf8(paths, *argument);
    }
    return paths;
  }
  const char* link = strcmp(first, kLinkRequestFlag) == 0 ? arguments[1]
                     : g_ascii_strncasecmp(first, "baocode:", 8) == 0
                         ? first
                         : nullptr;
  if (link != nullptr) {
    paths.push_back(kLinkRequestFlag);
    add_utf8(paths, link);
    return paths;
  }
  const bool agent = strcmp(first, kAgentRequestFlag) == 0;
  if (agent) paths.push_back(kAgentRequestFlag);
  for (char** argument = arguments + (agent ? 1 : 0); *argument != nullptr;
       argument++) {
    if (**argument == '\0' || **argument == '-') continue;
    if (g_ascii_strncasecmp(*argument, "file:", 5) == 0) {
      g_autofree char* path = g_filename_from_uri(*argument, nullptr, nullptr);
      add_utf8(paths, path);
    } else if (strstr(*argument, "://") != nullptr) {
      // A location elsewhere (ssh://…), for Flutter to know.
      add_utf8(paths, *argument);
    } else {
      g_autoptr(GFile) file = g_file_new_for_commandline_arg(*argument);
      g_autofree char* path = g_file_get_path(file);
      add_utf8(paths, path);
    }
  }
  return paths;
}
