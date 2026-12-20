cmake_minimum_required(VERSION 3.14)
project(model_plugin_sandbox LANGUAGES CXX)

# baocode-plugin-sandbox.exe, the Windows offline preflight launcher for the
# community model plugin host (main.cpp). It goes beside baocode.exe and is
# started only by lib/models/plugins/windows_plugin_sandbox.dart.
add_executable(baocode-plugin-sandbox "main.cpp")
apply_standard_settings(baocode-plugin-sandbox)
target_compile_options(baocode-plugin-sandbox PRIVATE /utf-8)
target_compile_definitions(baocode-plugin-sandbox PRIVATE
  "NOMINMAX" "WIN32_LEAN_AND_MEAN" "_WIN32_WINNT=0x0A00")
target_link_libraries(baocode-plugin-sandbox PRIVATE
  "advapi32.lib" "userenv.lib" "bcrypt.lib")
