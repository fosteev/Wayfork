# tray_manager 0.5.3 detaches submenus without destroying them. Patch only the
# build copy so local builds, CI and installers use the same fix on a clean SDK.
find_package(Git REQUIRED)
get_target_property(tray_dir tray_manager_plugin SOURCE_DIR)
set(tray_patch "${CMAKE_CURRENT_LIST_DIR}/tray_manager-0.5.3.patch")
set(tray_build "${CMAKE_CURRENT_BINARY_DIR}/tray_manager")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${tray_patch}")
configure_file("${tray_dir}/tray_manager_plugin.cpp"
               "${tray_build}/tray_manager_plugin.cpp" COPYONLY)

# Without an explicit git dir, Git can silently skip paths below a checkout.
execute_process(
  COMMAND "${GIT_EXECUTABLE}" --git-dir=. apply --no-index "${tray_patch}"
  WORKING_DIRECTORY "${tray_build}"
  RESULT_VARIABLE tray_result
)
if(NOT tray_result EQUAL 0)
  message(FATAL_ERROR "Could not apply the tray_manager 0.5.3 HMENU fix")
endif()

set_property(TARGET tray_manager_plugin PROPERTY SOURCES
             "${tray_build}/tray_manager_plugin.cpp")
target_include_directories(tray_manager_plugin PRIVATE "${tray_dir}")
