#ifndef RUNNER_OPEN_REQUESTS_H_
#define RUNNER_OPEN_REQUESTS_H_

#include <flutter_linux/flutter_linux.h>

#include <string>
#include <vector>

// What the app is asked to open from outside it — what it is started with,
// and what another copy started later hands it (see my_application.cc) — for
// Flutter, over the `baocode/open` channel, as the Windows runner's
// OpenRequests does (windows/runner/open_requests.h):
//
//   takePending   what was kept so far; Flutter is ready for each as it
//                 comes from then on
//   stop          Flutter stopped listening: kept again until it next asks
//   open (list)   sent to Flutter, once it is ready
//
// A path goes as a string, a request (see is_request) as a list of its own,
// its flag first: the markers the Windows runner sends start with a null,
// which the GTK embedder's codec cuts a string at.
class OpenRequests {
 public:
  explicit OpenRequests(const std::vector<std::string>& pending);
  ~OpenRequests();

  OpenRequests(const OpenRequests&) = delete;
  OpenRequests& operator=(const OpenRequests&) = delete;

  // Starts answering Flutter over |messenger|.
  void attach(FlBinaryMessenger* messenger);

  // Hands |paths| (or the request they are) to Flutter, or keeps them until
  // it is ready.
  void deliver(const std::vector<std::string>& paths);

 private:
  static void method_call(FlMethodChannel* channel, FlMethodCall* call,
                          gpointer user_data);

  FlValue* pending_;
  bool ready_ = false;
  FlMethodChannel* channel_ = nullptr;
};

// The flags that make a request of the command line (lib/window/code_args.dart's
// windowsRequestFlag, windowsAgentFlag, windowsLinkFlag).
constexpr char kCodeRequestFlag[] = "--baocode-cli";
constexpr char kAgentRequestFlag[] = "--baocode-agent";
constexpr char kLinkRequestFlag[] = "--baocode-link";

// Whether |paths| are a request rather than paths: one of the flags first.
bool is_request(const std::vector<std::string>& paths);

// What |arguments| (null-terminated, without the program's name) ask to
// open: paths, made absolute from the folder the app was started in (a
// file:// URL is its path), options left out; or a request, its flag first.
// A baocode: link, which the desktop entry's %U gives as it is, is one.
std::vector<std::string> open_requests_from_arguments(char** arguments);

#endif  // RUNNER_OPEN_REQUESTS_H_
