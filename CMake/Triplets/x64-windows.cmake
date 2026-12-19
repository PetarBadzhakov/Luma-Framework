# vcpkg's x64-windows triplet for non-Windows hosts, where vcpkg can't look for Visual Studio: it uses Luma's toolchain.
# In the folder of the game's vcpkg.json, with <repo> as the path to the repository's root:
#   vcpkg install --triplet x64-windows --overlay-triplets=<repo>/CMake/Triplets --x-install-root=vcpkg_installed/x64-windows
# Each triplet needs its own install root: vcpkg removes the packages of the other one from a shared root.
set(VCPKG_TARGET_ARCHITECTURE x64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE dynamic)
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../Toolchains/ClangCL.cmake")
set(VCPKG_CMAKE_CONFIGURE_OPTIONS "-DLUMA_TARGET_ARCH=x64")
