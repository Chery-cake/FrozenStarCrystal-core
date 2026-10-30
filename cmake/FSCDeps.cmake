# ==============================================================================
# FSCDeps.cmake - Generic third-party dependency helpers
# ==============================================================================
include_guard(GLOBAL)


# ------------------------------------------------------------------------------
# _fsc_source_pkg_name(<repo> <fallback> <out_var>)   [internal]
#
# Derives a stable source-package name from the repository URL
# (shader-slang/slang -> slang_source). Two fsc_* calls targeting the same
# repo therefore share one CPM source download.
# ------------------------------------------------------------------------------
function(_fsc_source_pkg_name REPO FALLBACK OUT_VAR)
    if(REPO)
        string(REGEX REPLACE "^.*/" "" _base "${REPO}")
        set(${OUT_VAR} "${_base}_source" PARENT_SCOPE)
    else()
        set(${OUT_VAR} "${FALLBACK}_source" PARENT_SCOPE)
    endif()
endfunction()


# ------------------------------------------------------------------------------
# _fsc_resolve_source(<src_pkg> <repo> <tag> <out_var> [CPM_ARGS <args>...])
#
# Returns the on-disk source directory for <src_pkg>. Honors a sibling's
# FETCHCONTENT_SOURCE_DIR_<NAME>; otherwise fetches via CPM (DOWNLOAD_ONLY).
# ------------------------------------------------------------------------------
function(_fsc_resolve_source SRC_PKG REPO TAG OUT_VAR)
    cmake_parse_arguments(ARG "" "" "CPM_ARGS" ${ARGN})

    string(TOUPPER "${SRC_PKG}" _upper)
    if(DEFINED FETCHCONTENT_SOURCE_DIR_${_upper}
       AND EXISTS "${FETCHCONTENT_SOURCE_DIR_${_upper}}/CMakeLists.txt")
        message(STATUS "${SRC_PKG}: using cached source at ${FETCHCONTENT_SOURCE_DIR_${_upper}}")
        set(${OUT_VAR} "${FETCHCONTENT_SOURCE_DIR_${_upper}}" PARENT_SCOPE)
        return()
    endif()

    CPMAddPackage(
        NAME ${SRC_PKG}
        GITHUB_REPOSITORY ${REPO}
        GIT_TAG ${TAG}
        DOWNLOAD_ONLY YES
        ${ARG_CPM_ARGS})
    set(${OUT_VAR} "${${SRC_PKG}_SOURCE_DIR}" PARENT_SCOPE)
endfunction()

# ------------------------------------------------------------------------------
# _fsc_resolve_external_lib(<out_var>
#     NAME <name>
#     INSTALL_DIR <prefix>
#     [LIB_NAME <filename>]           # explicit override (wins)
#     [KIND SHARED|STATIC|AUTO]       # default: follow BUILD_SHARED_LIBS
# )
#
# Returns the full path to an externally-built dependency's primary library
# file. Probes rather than guesses, because:
#   - the external project picks its own CMAKE_INSTALL_LIBDIR (lib / lib64 /
#     lib/<multiarch>) regardless of ours
#   - it may or may not use a DEBUG_POSTFIX
#   - it may install only a versioned .so
#   - it may be static if BUILD_SHARED_LIBS=OFF was forwarded
# ------------------------------------------------------------------------------
function(_fsc_resolve_external_lib OUT_VAR)
    cmake_parse_arguments(ARG "" "NAME;INSTALL_DIR;LIB_NAME;KIND" "" ${ARGN})
    if(NOT ARG_NAME OR NOT ARG_INSTALL_DIR)
        message(FATAL_ERROR "_fsc_resolve_external_lib: NAME and INSTALL_DIR required")
    endif()

    # Directory candidates, in preference order.
    set(_libdirs "lib" "lib64")
    if(CMAKE_LIBRARY_ARCHITECTURE)
        list(APPEND _libdirs "lib/${CMAKE_LIBRARY_ARCHITECTURE}")
    endif()

    # If the caller explicitly named the file, only probe by filename.
    if(ARG_LIB_NAME)
        foreach(_d IN LISTS _libdirs)
            if(EXISTS "${ARG_INSTALL_DIR}/${_d}/${ARG_LIB_NAME}")
                set(${OUT_VAR} "${ARG_INSTALL_DIR}/${_d}/${ARG_LIB_NAME}" PARENT_SCOPE)
                return()
            endif()
        endforeach()
        set(${OUT_VAR} "${ARG_INSTALL_DIR}/lib/${ARG_LIB_NAME}" PARENT_SCOPE)
        return()
    endif()

    # Static vs shared: default to whatever the consumer is building.
    if(NOT ARG_KIND OR ARG_KIND STREQUAL "AUTO")
        if(BUILD_SHARED_LIBS)
            set(_kind SHARED)
        else()
            set(_kind STATIC)
        endif()
    else()
        set(_kind "${ARG_KIND}")
    endif()

    # Filename patterns per platform/kind. Order matters — most-likely first.
    if(WIN32 AND MSVC)
        if(_kind STREQUAL "SHARED")
            set(_names "${ARG_NAME}.lib")            # import lib for the DLL
        else()
            set(_names "${ARG_NAME}.lib")
        endif()
    elseif(WIN32)                                     # MinGW / clang-cl
        if(_kind STREQUAL "SHARED")
            set(_names "lib${ARG_NAME}.dll.a")
        else()
            set(_names "lib${ARG_NAME}.a")
        endif()
    elseif(APPLE)
        if(_kind STREQUAL "SHARED")
            set(_names "lib${ARG_NAME}.dylib" "lib${ARG_NAME}.so")
        else()
            set(_names "lib${ARG_NAME}.a")
        endif()
    else()                                            # Linux / other Unix
        if(_kind STREQUAL "SHARED")
            set(_names "lib${ARG_NAME}.so")
        else()
            set(_names "lib${ARG_NAME}.a")
        endif()
    endif()

    # Put debug-postfix variants first when we're in a Debug build. It's a
    # guess; the probe below will fall back to the unpostfixed name if it's
    # wrong, so we can't get it wrong, only waste one stat().
    if(CMAKE_BUILD_TYPE STREQUAL "Debug" AND CMAKE_DEBUG_POSTFIX)
        set(_preferred "")
        foreach(_n IN LISTS _names)
            string(REGEX REPLACE "^(.+\\.)(so|a|dylib|lib)$" "\\1${CMAKE_DEBUG_POSTFIX}.\\2" _dbg "${_n}")
            if(NOT _dbg STREQUAL _n)
                list(APPEND _preferred "${_dbg}")
            endif()
        endforeach()
        list(PREPEND _names ${_preferred})
    endif()

    # Probe each (libdir, name) pair.
    foreach(_d IN LISTS _libdirs)
        foreach(_n IN LISTS _names)
            if(EXISTS "${ARG_INSTALL_DIR}/${_d}/${_n}")
                set(${OUT_VAR} "${ARG_INSTALL_DIR}/${_d}/${_n}" PARENT_SCOPE)
                return()
            endif()
        endforeach()
    endforeach()

    # Last resort for shared: some deps install only libfoo.so.1.2.3.
    if(_kind STREQUAL "SHARED")
        foreach(_d IN LISTS _libdirs)
            file(GLOB _found "${ARG_INSTALL_DIR}/${_d}/lib${ARG_NAME}.so.*")
            if(_found)
                list(GET _found 0 _first)
                set(${OUT_VAR} "${_first}" PARENT_SCOPE)
                return()
            endif()
        endforeach()
    endif()

    set(${OUT_VAR} "" PARENT_SCOPE)
endfunction()

# ------------------------------------------------------------------------------
# _fsc_ep_insert_cmake_args(<list_var> <arg>...)   [internal]
#
# Merges <arg>... into <list_var> as CMAKE_ARGS for ExternalProject_Add().
# If CMAKE_ARGS is already present in <list_var>, the new args are inserted
# immediately after it; otherwise a fresh CMAKE_ARGS section is appended.
# Modifies <list_var> in the caller's scope. No-op on empty <arg> list.
# ------------------------------------------------------------------------------
function(_fsc_ep_insert_cmake_args VAR)
    if(ARGC LESS 2)
        return()
    endif()
    set(_args ${ARGN})

    set(_list ${${VAR}})
    list(FIND _list CMAKE_ARGS _pos)
    if(_pos EQUAL -1)
        list(APPEND _list CMAKE_ARGS ${_args})
    else()
        math(EXPR _pos "${_pos} + 1")
        list(INSERT _list ${_pos} ${_args})
    endif()
    set(${VAR} "${_list}" PARENT_SCOPE)
endfunction()


# ------------------------------------------------------------------------------
# _fsc_ep_forward_args(<out_var> <var_name>...)   [internal]
#
# Builds a list of "-D<var>=<value>" strings for every named variable that is
# actually defined and non-empty. Undefined or empty variables are silently
# skipped — we never emit "-DFOO=" into a sub-build.
#
# Example:
#   _fsc_ep_forward_args(_fw BUILD_SHARED_LIBS CMAKE_BUILD_TYPE)
#   → "-DBUILD_SHARED_LIBS=ON;-DCMAKE_BUILD_TYPE=Debug"
# ------------------------------------------------------------------------------
function(_fsc_ep_forward_args OUT_VAR)
    set(_out "")
    foreach(_var IN LISTS ARGN)
        if(DEFINED ${_var} AND NOT "${${_var}}" STREQUAL "")
            list(APPEND _out "-D${_var}=${${_var}}")
        endif()
    endforeach()
    set(${OUT_VAR} "${_out}" PARENT_SCOPE)
endfunction()

# ------------------------------------------------------------------------------
# fsc_find_shared_install(<name> SUBDIR <dir> HEADER <relpath>)
#
# Scans every registered FSC checkout for <checkout>/build/_deps/<SUBDIR>
# containing <HEADER>. Sets in PARENT_SCOPE:
#   FSC_<name>_INSTALL_DIR  — chosen install prefix
#   FSC_<name>_NEED_BUILD   — TRUE if the prefix is empty
#   FSC_<name>_SHARED_FROM  — checkout that provided it ("" for local)
# ------------------------------------------------------------------------------
function(fsc_find_shared_install NAME)
    cmake_parse_arguments(ARG "" "SUBDIR;HEADER" "" ${ARGN})
    if(NOT ARG_SUBDIR)
        set(ARG_SUBDIR "${NAME}")
    endif()
    if(NOT ARG_HEADER)
        message(FATAL_ERROR "fsc_find_shared_install(${NAME}): HEADER required")
    endif()

    get_property(_checkouts GLOBAL PROPERTY FSC_CHECKOUTS)

    set(_install "")
    set(_owner   "")
    foreach(_co IN LISTS _checkouts)
        set(_c "${_co}/build/_deps/${ARG_SUBDIR}")
        if(EXISTS "${_c}/${ARG_HEADER}")
            set(_install "${_c}")
            set(_owner   "${_co}")
            break()
        endif()
    endforeach()

    set(_need TRUE)
    if(_install STREQUAL "")
        set(_install "${CMAKE_BINARY_DIR}/_deps/${ARG_SUBDIR}")
        if(EXISTS "${_install}/${ARG_HEADER}")
            set(_need FALSE)
            set(_owner "(local)")
        endif()
    else()
        set(_need FALSE)
    endif()

    set(FSC_${NAME}_INSTALL_DIR "${_install}" PARENT_SCOPE)
    set(FSC_${NAME}_NEED_BUILD  "${_need}"    PARENT_SCOPE)
    set(FSC_${NAME}_SHARED_FROM "${_owner}"   PARENT_SCOPE)

    if(_need)
        message(STATUS "${NAME}: build required → ${_install}")
    else()
        message(STATUS "${NAME}: reusing install at ${_install}")
    endif()
endfunction()


# ------------------------------------------------------------------------------
# fsc_add_library(NAME <name>
#     GITHUB_REPOSITORY <repo> GIT_TAG <tag>
#     [CPM_ARGS <args>...]                          # passed to CPMAddPackage
#     [TEST_TARGET <target>]                        # default: <NAME>
#     [POST_ADD_COMMANDS <cmake code>...]           # run after target exists
#
#   -- External-project mode (shares install trees across FSC checkouts) --
#     [INSTALL_SUBDIR <dir>]                        # presence selects this mode
#     [INSTALL_HEADER <relpath>]                    # sentinel file
#     [INTERFACE_LIB_NAME <filename>]               # override auto-derived lib
#     [INTERFACE_INCLUDE_DIRS <dirs>...]            # extra includes
#     [INTERFACE_COMPILE_DEFINITIONS <defs>...]
#     [INTERFACE_COMPILE_OPTIONS <opts>...]
#     [INTERFACE_LINK_LIBS <libs>...]               # extra links
#     [EXTERNAL_PROJECT_DEPENDS <targets>...]
#     [EXTERNAL_PROJECT_ARGS <args>...]             # CMAKE_ARGS/BUILD_COMMAND/
#                                                   # INSTALL_COMMAND/BYPRODUCTS
# )
# ------------------------------------------------------------------------------
function(fsc_add_library)
    cmake_parse_arguments(ARG
        ""
        "NAME;GITHUB_REPOSITORY;GIT_TAG;TEST_TARGET;INSTALL_SUBDIR;INSTALL_HEADER;INTERFACE_LIB_NAME"
        "CPM_ARGS;POST_ADD_COMMANDS;INTERFACE_INCLUDE_DIRS;INTERFACE_COMPILE_DEFINITIONS;INTERFACE_COMPILE_OPTIONS;INTERFACE_LINK_LIBS;EXTERNAL_PROJECT_DEPENDS;EXTERNAL_PROJECT_ARGS"
        ${ARGN})

    if(NOT ARG_NAME)
        message(FATAL_ERROR "fsc_add_library: NAME is required")
    endif()
    set(NAME "${ARG_NAME}")

    if(NOT ARG_TEST_TARGET)
        set(ARG_TEST_TARGET "${NAME}")
    endif()
    if(TARGET ${ARG_TEST_TARGET})
        message(STATUS "${NAME}: already provided")
        # Publish state so DEPENDS can distinguish "provided externally" (empty
        # prefix = nothing to inject, no build target to wait on) from "not
        # declared at all" (undefined = caller error).
        set(FSC_${NAME}_INSTALL_DIR ""    PARENT_SCOPE)
        set(FSC_${NAME}_NEED_BUILD  FALSE PARENT_SCOPE)
        set(FSC_${NAME}_TARGET      ""    PARENT_SCOPE)
        return()
    endif()

    # --------------------------------------------------------------------------
    # External-project mode (install-tree sharing)
    # --------------------------------------------------------------------------
    if(ARG_INSTALL_SUBDIR)
        if(NOT ARG_INSTALL_HEADER)
            message(FATAL_ERROR
                "fsc_add_library(${NAME}): INSTALL_HEADER required when "
                "INSTALL_SUBDIR is set")
        endif()

        fsc_find_shared_install(${NAME}
            SUBDIR ${ARG_INSTALL_SUBDIR} HEADER ${ARG_INSTALL_HEADER})
        set(_install "${FSC_${NAME}_INSTALL_DIR}")

        # Auto-derive the primary library file (probes the install tree).
        _fsc_resolve_external_lib(_lib
            NAME        "${NAME}"
            INSTALL_DIR "${_install}"
            LIB_NAME    "${ARG_INTERFACE_LIB_NAME}")

        if(FSC_${NAME}_NEED_BUILD)
            # Fetch source, honoring FETCHCONTENT_SOURCE_DIR_* from sibling cache
            _fsc_source_pkg_name("${ARG_GITHUB_REPOSITORY}" "${NAME}" _src_pkg)
            _fsc_resolve_source("${_src_pkg}"
                "${ARG_GITHUB_REPOSITORY}" "${ARG_GIT_TAG}" _source
                CPM_ARGS ${ARG_CPM_ARGS})

            # Default INSTALL_COMMAND that forces --prefix <INSTALL_DIR>. Some
            # projects (e.g. slang) reset CMAKE_INSTALL_PREFIX during configure,
            # so relying on ExternalProject's INSTALL_DIR alone is not enough.
            # --prefix at install time overrides whatever the cache contains.
            # Skipped if the caller supplied their own INSTALL_COMMAND.
            list(FIND ARG_EXTERNAL_PROJECT_ARGS INSTALL_COMMAND _has_install_cmd)
            if(_has_install_cmd EQUAL -1)
                set(_install_cmd_override
                    INSTALL_COMMAND ${CMAKE_COMMAND} --install <BINARY_DIR>
                        --prefix <INSTALL_DIR> --config $<CONFIG>)
            else()
                set(_install_cmd_override "")
            endif()

            # --- Forward BUILD_SHARED_LIBS and CMAKE_BUILD_TYPE into the sub-build ---
            set(_ep_args ${ARG_EXTERNAL_PROJECT_ARGS})
            _fsc_ep_forward_args(_forward_args BUILD_SHARED_LIBS CMAKE_BUILD_TYPE)
            _fsc_ep_insert_cmake_args(_ep_args ${_forward_args})

            include(ExternalProject)
            ExternalProject_Add(
                _${NAME}
                SOURCE_DIR   "${_source}"
                BINARY_DIR   "${CMAKE_BINARY_DIR}/_deps/${NAME}-build"
                INSTALL_DIR  "${_install}"
                DEPENDS      ${ARG_EXTERNAL_PROJECT_DEPENDS}
                BUILD_BYPRODUCTS "${_lib}"
                ${_install_cmd_override}
                ${_ep_args})
        endif()

        # Interface target
        add_library(${NAME} INTERFACE)
        target_include_directories(${NAME} INTERFACE
            "${_install}/include"
            ${ARG_INTERFACE_INCLUDE_DIRS})
        if(ARG_INTERFACE_COMPILE_DEFINITIONS)
            target_compile_definitions(${NAME} INTERFACE ${ARG_INTERFACE_COMPILE_DEFINITIONS})
        endif()
        if(ARG_INTERFACE_COMPILE_OPTIONS)
            target_compile_options(${NAME} INTERFACE ${ARG_INTERFACE_COMPILE_OPTIONS})
        endif()
        target_link_libraries(${NAME} INTERFACE "${_lib}" ${ARG_INTERFACE_LINK_LIBS})

        if(FSC_${NAME}_NEED_BUILD)
            add_dependencies(${NAME} _${NAME})
        endif()

        # Re-export state so downstream fsc_add_external_project() callers can
        # auto-wire us as a DEPENDS without re-deriving anything.
        set(FSC_${NAME}_INSTALL_DIR "${_install}" PARENT_SCOPE)
        set(FSC_${NAME}_NEED_BUILD  "${FSC_${NAME}_NEED_BUILD}" PARENT_SCOPE)
        if(FSC_${NAME}_NEED_BUILD)
            set(FSC_${NAME}_TARGET "_${NAME}" PARENT_SCOPE)
        else()
            set(FSC_${NAME}_TARGET "" PARENT_SCOPE)
        endif()

    # --------------------------------------------------------------------------
    # CPM mode (source sharing only — library builds in-tree)
    # --------------------------------------------------------------------------
    else()

        # --- Forward BUILD_SHARED_LIBS into the dependency's configure -----
        set(_cpm_args ${ARG_CPM_ARGS})
        _fsc_ep_forward_args(_forward_args BUILD_SHARED_LIBS)
        _fsc_ep_insert_cmake_args(_cpm_args ${_forward_args})

        CPMAddPackage(
            NAME ${NAME}
            GITHUB_REPOSITORY ${ARG_GITHUB_REPOSITORY}
            GIT_TAG ${ARG_GIT_TAG}
            ${_cpm_args})
    endif()

    foreach(_cmd IN LISTS ARG_POST_ADD_COMMANDS)
        cmake_language(EVAL CODE "${_cmd}")
    endforeach()
endfunction()


# ------------------------------------------------------------------------------
# fsc_external_install(<name>
#     GITHUB_REPOSITORY <repo> GIT_TAG <tag>
#     INSTALL_SUBDIR <dir> INSTALL_HEADER <relpath>
#     [CPM_ARGS <args>...]
#     [EXTERNAL_PROJECT_DEPENDS <targets>...]
#     [EXTERNAL_PROJECT_ARGS <args>...]
# )
#
# Builds an ExternalProject into a shareable install prefix
# (build/_deps/<INSTALL_SUBDIR>) and reuses it from any sibling FSC checkout
# that already has it. INSTALL_HEADER is a sentinel file relative to the
# install prefix (e.g. "bin/slang-embed").
#
# Intended for build-time prerequisites that produce tools/headers but no
# linkable target. For libraries that become INTERFACE targets, use
# fsc_add_library() instead.
#
# Exports in PARENT_SCOPE:
#   FSC_<name>_INSTALL_DIR  — chosen install prefix
#   FSC_<name>_NEED_BUILD   — TRUE if this project must build it
#   FSC_<name>_TARGET       — ExternalProject target name ("_<name>") or ""
#                             (empty when reused from a sibling — safe to pass
#                             straight into EXTERNAL_PROJECT_DEPENDS, since
#                             cmake_parse_arguments accepts zero values)
# ------------------------------------------------------------------------------
function(fsc_external_install)
    cmake_parse_arguments(ARG
        ""
        "NAME;GITHUB_REPOSITORY;GIT_TAG;INSTALL_SUBDIR;INSTALL_HEADER"
        "CPM_ARGS;EXTERNAL_PROJECT_DEPENDS;EXTERNAL_PROJECT_ARGS"
        ${ARGN})

    if(NOT ARG_NAME)
        message(FATAL_ERROR "fsc_external_install: NAME is required")
    endif()
    if(NOT ARG_INSTALL_SUBDIR OR NOT ARG_INSTALL_HEADER)
        message(FATAL_ERROR "fsc_external_install(${ARG_NAME}): INSTALL_SUBDIR and INSTALL_HEADER required")
    endif()
    set(NAME "${ARG_NAME}")

    fsc_find_shared_install(${NAME}
        SUBDIR ${ARG_INSTALL_SUBDIR} HEADER ${ARG_INSTALL_HEADER})
    set(_install "${FSC_${NAME}_INSTALL_DIR}")
    set(_target  "")

    if(FSC_${NAME}_NEED_BUILD)
        set(_target "_${NAME}")

        _fsc_source_pkg_name("${ARG_GITHUB_REPOSITORY}" "${NAME}" _src_pkg)
        _fsc_resolve_source("${_src_pkg}"
            "${ARG_GITHUB_REPOSITORY}" "${ARG_GIT_TAG}" _source
            CPM_ARGS ${ARG_CPM_ARGS})

        list(FIND ARG_EXTERNAL_PROJECT_ARGS INSTALL_COMMAND _has_install_cmd)
        if(_has_install_cmd EQUAL -1)
            set(_install_cmd_override
                INSTALL_COMMAND ${CMAKE_COMMAND} --install <BINARY_DIR>
                    --prefix <INSTALL_DIR> --config $<CONFIG>)
        else()
            set(_install_cmd_override "")
        endif()

        # --- Forward BUILD_SHARED_LIBS into the sub-build -------------------
        set(_ep_args ${ARG_EXTERNAL_PROJECT_ARGS})
        _fsc_ep_forward_args(_forward_args BUILD_SHARED_LIBS)
        _fsc_ep_insert_cmake_args(_ep_args ${_forward_args})

        include(ExternalProject)
        ExternalProject_Add(
            ${_target}
            SOURCE_DIR   "${_source}"
            BINARY_DIR   "${CMAKE_BINARY_DIR}/_deps/${NAME}-build"
            INSTALL_DIR  "${_install}"
            DEPENDS      ${ARG_EXTERNAL_PROJECT_DEPENDS}
            ${_install_cmd_override}
            ${_ep_args})
    endif()

    set(FSC_${NAME}_INSTALL_DIR "${_install}"          PARENT_SCOPE)
    set(FSC_${NAME}_NEED_BUILD  "${FSC_${NAME}_NEED_BUILD}" PARENT_SCOPE)
    set(FSC_${NAME}_TARGET      "${_target}"           PARENT_SCOPE)
endfunction()


# ------------------------------------------------------------------------------
# fsc_add_external_project(<name>
#     GITHUB_REPOSITORY <repo> GIT_TAG <tag>
#     INSTALL_SUBDIR <dir> INSTALL_HEADER <relpath>
#     [DEPENDS <fsc-dep>...]               # auto-wired (see below)
#     [TEST_TARGET <target>]
#     [INTERFACE_LIB_NAME <file>]
#     [INTERFACE_INCLUDE_DIRS <dirs>...]
#     [INTERFACE_COMPILE_DEFINITIONS <defs>...]
#     [INTERFACE_COMPILE_OPTIONS <opts>...]
#     [INTERFACE_LINK_LIBS <libs>...]
#     [CMAKE_ARGS <arg>...]                # merged with auto-injected args
#     [EXTERNAL_PROJECT_ARGS <arg>...]     # full passthrough
#     [CPM_ARGS <arg>...]
# )
#
# Thin wrapper around fsc_add_library() that removes the boilerplate of
# depending on *other* FSC external projects.
#
# For each name in DEPENDS it looks up FSC_<dep>_INSTALL_DIR (set by a
# previous fsc_add_library(... INSTALL_SUBDIR ...) or fsc_external_install)
# and automatically:
#   - appends -D<dep>_ROOT=<prefix> and -DCMAKE_PREFIX_PATH=<prefix>;...
#   - adds the dep's build target to EXTERNAL_PROJECT_DEPENDS
#     (only when that dep still needs to be built in this project;
#     if a sibling checkout already installed it, only the paths are
#     injected and nothing extra is waited on).
#
# DEPENDS must reference FSC deps added in *external-project* mode — CPM /
# in-project deps have no install prefix, so they can't be consumed by a
# separate ExternalProject. (Pure-in-project deps don't need any of this;
# just target_link_libraries against them normally.)
# ------------------------------------------------------------------------------
function(fsc_add_external_project)
    cmake_parse_arguments(ARG
        ""
        "NAME;GITHUB_REPOSITORY;GIT_TAG;INSTALL_SUBDIR;INSTALL_HEADER;TEST_TARGET;INTERFACE_LIB_NAME"
        "DEPENDS;CMAKE_ARGS;EXTERNAL_PROJECT_ARGS;EXTERNAL_PROJECT_DEPENDS;CPM_ARGS;INTERFACE_INCLUDE_DIRS;INTERFACE_COMPILE_DEFINITIONS;INTERFACE_COMPILE_OPTIONS;INTERFACE_LINK_LIBS"
        ${ARGN})

    if(NOT ARG_NAME)
        message(FATAL_ERROR "fsc_add_external_project: NAME is required")
    endif()
    if(NOT ARG_INSTALL_SUBDIR OR NOT ARG_INSTALL_HEADER)
        message(FATAL_ERROR
            "fsc_add_external_project(${ARG_NAME}): INSTALL_SUBDIR and "
            "INSTALL_HEADER required")
    endif()

    # --- If the target is already provided (find_package, system, sibling),
    #     skip everything: DEPENDS belong to the build-tree path and are
    #     meaningless when we're consuming an external prefix. Must run
    #     BEFORE the DEPENDS loop, which would otherwise FATAL_ERROR on
    #     FSC_<dep>_INSTALL_DIR variables that were never set because the
    #     caller's `if(<pkg>_FOUND)` branch was skipped.
    set(_test_target "${ARG_TEST_TARGET}")
    if(NOT _test_target)
        set(_test_target "${ARG_NAME}")
    endif()
    if(TARGET ${_test_target})
        message(STATUS "${ARG_NAME}: already provided as ${_test_target}, "
                       "skipping external build")
        # Same contract fsc_add_library publishes on the same path: an empty
        # install prefix means "external — inject no paths, wait on nothing".
        set(FSC_${ARG_NAME}_INSTALL_DIR ""    PARENT_SCOPE)
        set(FSC_${ARG_NAME}_NEED_BUILD  FALSE PARENT_SCOPE)
        set(FSC_${ARG_NAME}_TARGET      ""    PARENT_SCOPE)
        return()
    endif()

    # --- Resolve each DEPENDS entry to a prefix + (optional) build target ---
    set(_dep_prefixes "")
    set(_dep_cmake    "")
    set(_dep_targets  "")
    foreach(_dep IN LISTS ARG_DEPENDS)
        if(NOT DEFINED FSC_${_dep}_INSTALL_DIR)
            # Dep was never registered via fsc_* — could be provided by
            # find_package() in a way we can't see (the FSC_*_INSTALL_DIR
            # contract is only published by fsc_add_library /
            # fsc_external_install). If a plausible imported target exists,
            # assume the sub-build will find_package() it and continue.
            if(TARGET ${_dep} OR TARGET ${_dep}::${_dep})
                message(STATUS
                    "${ARG_NAME}: DEPENDS '${_dep}' provided externally, "
                    "not injecting a prefix")
                continue()
            endif()
            message(FATAL_ERROR
                "fsc_add_external_project(${ARG_NAME}): '${_dep}' is in DEPENDS but "
                "FSC_${_dep}_INSTALL_DIR is unset and no target '${_dep}' / "
                "'${_dep}::${_dep}' exists. Add it first with "
                "fsc_add_library(... INSTALL_SUBDIR ...) or fsc_external_install(...), "
                "or find_package(${_dep}) before this call.")
        endif()

        if(FSC_${_dep}_INSTALL_DIR STREQUAL "")
            # Provided externally — sub-build will find it via its own find_package.
            continue()
        endif()

        list(APPEND _dep_prefixes "${FSC_${_dep}_INSTALL_DIR}")
        list(APPEND _dep_cmake    "-D${_dep}_ROOT=${FSC_${_dep}_INSTALL_DIR}")
        if(FSC_${_dep}_TARGET)
            list(APPEND _dep_targets "${FSC_${_dep}_TARGET}")
        endif()
    endforeach()

    # CMAKE_PREFIX_PATH is the universal fallback; _ROOT is per-package.
    # Semicolons between prefix entries must be escaped as "\;" so they
    # survive `set(_ep_args ${ARG_EXTERNAL_PROJECT_ARGS})` and
    # `fsc_add_library(... EXTERNAL_PROJECT_ARGS ${_ep_args})` in one piece.
    # Without the escape, CMake splits on every ; and only the first prefix
    # reaches the sub-build — the rest become bogus positional args.
    if(_dep_prefixes)
        list(JOIN _dep_prefixes "\\;" _prefix_str)
        list(APPEND _dep_cmake "-DCMAKE_PREFIX_PATH=${_prefix_str}")
    endif()

    # --- Merge CMAKE_ARGS (user first, auto-injected after) ----------------
    set(_merged_cmake ${ARG_CMAKE_ARGS} ${_dep_cmake})
    set(_ep_args      ${ARG_EXTERNAL_PROJECT_ARGS})
    if(_merged_cmake)
        list(FIND _ep_args CMAKE_ARGS _cma_pos)
        if(_cma_pos EQUAL -1)
            list(APPEND _ep_args CMAKE_ARGS ${_merged_cmake})
        else()
            math(EXPR _cma_pos "${_cma_pos} + 1")
            list(INSERT _ep_args ${_cma_pos} ${_merged_cmake})
        endif()
    endif()

    # --- Merge DEPENDS (user first, auto-derived targets after) ------------
    set(_merged_depends ${ARG_EXTERNAL_PROJECT_DEPENDS} ${_dep_targets})

    fsc_add_library(
        NAME                          ${ARG_NAME}
        GITHUB_REPOSITORY             ${ARG_GITHUB_REPOSITORY}
        GIT_TAG                        ${ARG_GIT_TAG}
        TEST_TARGET                    ${ARG_TEST_TARGET}
        INSTALL_SUBDIR                 ${ARG_INSTALL_SUBDIR}
        INSTALL_HEADER                 ${ARG_INSTALL_HEADER}
        INTERFACE_LIB_NAME             ${ARG_INTERFACE_LIB_NAME}
        INTERFACE_INCLUDE_DIRS         ${ARG_INTERFACE_INCLUDE_DIRS}
        INTERFACE_COMPILE_DEFINITIONS  ${ARG_INTERFACE_COMPILE_DEFINITIONS}
        INTERFACE_COMPILE_OPTIONS      ${ARG_INTERFACE_COMPILE_OPTIONS}
        INTERFACE_LINK_LIBS            ${ARG_INTERFACE_LINK_LIBS}
        CPM_ARGS                       ${ARG_CPM_ARGS}
        EXTERNAL_PROJECT_DEPENDS       ${_merged_depends}
        EXTERNAL_PROJECT_ARGS          ${_ep_args})

    # fsc_add_library() set FSC_<name>_{INSTALL_DIR,NEED_BUILD,TARGET} in
    # *our* scope (scope B above, via its PARENT_SCOPE). Bump them one level
    # further so a subsequent fsc_add_external_project(... DEPENDS <name> ...)
    # in the same CMakeLists.txt (scope A) sees them.
    set(FSC_${ARG_NAME}_INSTALL_DIR "${FSC_${ARG_NAME}_INSTALL_DIR}" PARENT_SCOPE)
    set(FSC_${ARG_NAME}_NEED_BUILD  "${FSC_${ARG_NAME}_NEED_BUILD}"  PARENT_SCOPE)
    set(FSC_${ARG_NAME}_TARGET      "${FSC_${ARG_NAME}_TARGET}"      PARENT_SCOPE)
endfunction()


# ------------------------------------------------------------------------------
# fsc_add_make_project(<name>
#     GITHUB_REPOSITORY <repo> GIT_TAG <tag>
#     INSTALL_SUBDIR <dir> INSTALL_HEADER <relpath>
#     [LINKAGE SHARED|STATIC|AUTO]        # default AUTO → follows BUILD_SHARED_LIBS
#     [DEPENDS <fsc-dep>...]              # build-order only (autotools can't
#                                         # consume -D<dep>_ROOT; use --with-*
#                                         # in CONFIGURE_ARGS with the dep's
#                                         # already-published FSC_<dep>_INSTALL_DIR)
#     [CONFIGURE_ARGS <arg>...]           # appended AFTER the auto-derived
#                                         # --enable-shared/--disable-static pair,
#                                         # so caller wins on conflicts
#     [CONFIGURE_COMMAND <cmd>...]        # full override; supports the
#                                         # <SOURCE_DIR> / <BINARY_DIR> /
#                                         # <INSTALL_DIR> placeholders
#     [BUILD_COMMAND <cmd>...]            # default: "make -j<N>"
#     [INSTALL_COMMAND <cmd>...]          # default: "make install"
#     [IN_SOURCE]                         # force in-tree build (for the rare
#                                         # autotools project that refuses
#                                         # out-of-source)
#     [INTERFACE_LIB_NAME <file>]         # primary lib filename for
#                                         # BUILD_BYPRODUCTS; else auto-probed
#                                         # against LINKAGE
#     [INTERFACE_INCLUDE_DIRS <dirs>...]
#     [INTERFACE_COMPILE_DEFINITIONS <defs>...]
#     [INTERFACE_COMPILE_OPTIONS <opts>...]
#     [INTERFACE_LINK_LIBS <libs>...]
#     [CPM_ARGS <args>...]
# )
#
# Same install-tree sharing and INTERFACE-target wiring as
# fsc_add_external_project, but for autotools / Makefile projects whose build
# is not driven by CMake. It NEVER injects CMAKE_ARGS. ExternalProject's
# default BINARY_DIR (set by fsc_add_external_project) is deliberately omitted
# here, so BUILD_IN_SOURCE can be used when required — that combination is
# the reason a CMake-project helper can't drive FFmpeg directly.
#
# Static vs shared is resolved in this order:
#   1. Explicit LINKAGE=SHARED / LINKAGE=STATIC
#   2. LINKAGE=AUTO (the default) → BUILD_SHARED_LIBS (ON → SHARED, OFF → STATIC)
# The resolved kind drives (a) the auto-derived --enable-shared /
# --disable-static pair and (b) the primary-library filename the interface
# target links against. Callers can always override the flags via
# CONFIGURE_ARGS (e.g. FFmpeg needs --enable-pic on some toolchains).
# ------------------------------------------------------------------------------
function(fsc_add_make_project)
    cmake_parse_arguments(ARG
        "IN_SOURCE"
        "NAME;GITHUB_REPOSITORY;GIT_TAG;INSTALL_SUBDIR;INSTALL_HEADER;INTERFACE_LIB_NAME;LINKAGE"
        "DEPENDS;CONFIGURE_ARGS;CONFIGURE_COMMAND;BUILD_COMMAND;INSTALL_COMMAND;INTERFACE_INCLUDE_DIRS;INTERFACE_COMPILE_DEFINITIONS;INTERFACE_COMPILE_OPTIONS;INTERFACE_LINK_LIBS;CPM_ARGS;CFLAGS;CXXFLAGS;CPPFLAGS;LDFLAGS;LIBS"
        ${ARGN})

    if(NOT ARG_NAME)
        message(FATAL_ERROR "fsc_add_make_project: NAME is required")
    endif()
    if(NOT ARG_INSTALL_SUBDIR OR NOT ARG_INSTALL_HEADER)
        message(FATAL_ERROR
            "fsc_add_make_project(${ARG_NAME}): INSTALL_SUBDIR and "
            "INSTALL_HEADER required")
    endif()
    set(NAME "${ARG_NAME}")

    if(TARGET ${NAME})
        message(STATUS "${NAME}: already provided")
        set(FSC_${NAME}_INSTALL_DIR ""    PARENT_SCOPE)
        set(FSC_${NAME}_NEED_BUILD  FALSE PARENT_SCOPE)
        set(FSC_${NAME}_TARGET      ""    PARENT_SCOPE)
        return()
    endif()

    # --- Resolve static-vs-shared (same rule as the CMake helper) ----------
    if(ARG_LINKAGE)
        string(TOUPPER "${ARG_LINKAGE}" _linkage)
        if(NOT _linkage MATCHES "^(SHARED|STATIC|AUTO)$")
            message(FATAL_ERROR
                "fsc_add_make_project(${NAME}): LINKAGE must be SHARED, STATIC "
                "or AUTO (got '${ARG_LINKAGE}')")
        endif()
    else()
        set(_linkage AUTO)
    endif()

    if(_linkage STREQUAL "AUTO")
        if(BUILD_SHARED_LIBS)
            set(_linkage SHARED)
        else()
            set(_linkage STATIC)
        endif()
        set(_linkage_from "AUTO→BUILD_SHARED_LIBS")
    else()
        set(_linkage_from "explicit")
    endif()

    if(_linkage STREQUAL "SHARED")
        set(_linkage_args --enable-shared --disable-static)
    else()
        set(_linkage_args --disable-shared --enable-static)
    endif()

    # --- Shared install tree (identical contract to CMake-project mode) ----
    fsc_find_shared_install(${NAME}
        SUBDIR ${ARG_INSTALL_SUBDIR} HEADER ${ARG_INSTALL_HEADER})
    set(_install "${FSC_${NAME}_INSTALL_DIR}")

    _fsc_resolve_external_lib(_lib
        NAME        "${NAME}"
        INSTALL_DIR "${_install}"
        LIB_NAME    "${ARG_INTERFACE_LIB_NAME}"
        KIND        "${_linkage}")

    if(FSC_${NAME}_NEED_BUILD)
        # Build-order-only dep resolution. No -D*_ROOT injection: autotools
        # discovers deps via --with-<dep>=${FSC_<dep>_INSTALL_DIR} (or
        # PKG_CONFIG_PATH) that the caller writes explicitly in CONFIGURE_ARGS.
        set(_dep_targets "")
        foreach(_dep IN LISTS ARG_DEPENDS)
            if(NOT DEFINED FSC_${_dep}_INSTALL_DIR)
                if(TARGET ${_dep} OR TARGET ${_dep}::${_dep})
                    continue()
                endif()
                message(FATAL_ERROR
                    "fsc_add_make_project(${NAME}): '${_dep}' is in DEPENDS but "
                    "FSC_${_dep}_INSTALL_DIR is unset and no target '${_dep}' / "
                    "'${_dep}::${_dep}' exists.")
            endif()
            if(FSC_${_dep}_TARGET)
                list(APPEND _dep_targets "${FSC_${_dep}_TARGET}")
            endif()
        endforeach()

        _fsc_source_pkg_name("${ARG_GITHUB_REPOSITORY}" "${NAME}" _src_pkg)
        _fsc_resolve_source("${_src_pkg}"
            "${ARG_GITHUB_REPOSITORY}" "${ARG_GIT_TAG}" _source
            CPM_ARGS ${ARG_CPM_ARGS})

        # ----- Configure -----
        if(ARG_CONFIGURE_COMMAND)
            set(_configure "${ARG_CONFIGURE_COMMAND}")
        else()
            set(_configure "<SOURCE_DIR>/configure" "--prefix=<INSTALL_DIR>")
            list(APPEND _configure ${_linkage_args})
            list(APPEND _configure ${ARG_CONFIGURE_ARGS})
        endif()

        # ----- Build (default make -j<N>) -----
        if(ARG_BUILD_COMMAND)
            set(_build "${ARG_BUILD_COMMAND}")
        else()
            include(ProcessorCount)
            ProcessorCount(_nproc)
            if(NOT _nproc OR _nproc EQUAL 0)
                set(_nproc 4)
            endif()
            set(_build make -j${_nproc})
        endif()

        # ----- Install (default make install) -----
        if(ARG_INSTALL_COMMAND)
            set(_install_cmd "${ARG_INSTALL_COMMAND}")
        else()
            set(_install_cmd make install)
        endif()

        # ----- Source/Binary layout -----
        # BINARY_DIR and BUILD_IN_SOURCE are mutually exclusive in
        # ExternalProject; pick one based on IN_SOURCE.
        if(ARG_IN_SOURCE)
            # NOTE: this writes into <SOURCE_DIR>. If a sibling checkout
            # pre-fetched the source via FETCHCONTENT_SOURCE_DIR_*, building
            # in-source will pollute that shared copy. Set IN_SOURCE only
            # when the project genuinely refuses out-of-tree builds, and
            # disable source sharing for it if needed.
            set(_layout_args BUILD_IN_SOURCE 1)
        else()
            set(_layout_args BINARY_DIR "${CMAKE_BINARY_DIR}/_deps/${NAME}-build")
        endif()

        message(STATUS
            "${NAME}: linkage ${_linkage} (${_linkage_from}); "
            "configure args: ${_linkage_args} ${ARG_CONFIGURE_ARGS}")

        # ----- Byproducts -----
        # Genexes are not supported for ExternalProject keywords — build the
        # argument list conditionally instead, or BINARY_DIR swallows the
        # literal token "BUILD_BYPRODUCTS" as another directory.
        set(_byproducts "")
        if(_lib)
            set(_byproducts BUILD_BYPRODUCTS "${_lib}")
        endif()

        # ----- Build the configure/build environment ---------------------
        # autotools honors CFLAGS/CXXFLAGS/CPPFLAGS/LDFLAGS/LIBS from the
        # environment, and many projects' configure tests depend on them
        # (e.g. FFmpeg's stdatomic check with clang+libstdc++). Forward them
        # only when the caller actually supplied them.
        set(_env_args "")
        foreach(_v CFLAGS CXXFLAGS CPPFLAGS LDFLAGS LIBS)
            if(ARG_${_v})
                list(APPEND _env_args "${_v}=${ARG_${_v}}")
            endif()
        endforeach()

        if(_env_args)
            set(_configure
                ${CMAKE_COMMAND} -E env ${_env_args} ${_configure})
            # make also needs CFLAGS/LDFLAGS for any sources configure did
            # not record (some autotools projects compile at build time)
            set(_build
                ${CMAKE_COMMAND} -E env ${_env_args} ${_build})
        endif()

        include(ExternalProject)
        ExternalProject_Add(
            _${NAME}
            SOURCE_DIR        "${_source}"
            INSTALL_DIR       "${_install}"
            DEPENDS           ${_dep_targets}
            CONFIGURE_COMMAND "${_configure}"
            BUILD_COMMAND     "${_build}"
            INSTALL_COMMAND   "${_install_cmd}"
            ${_layout_args}
            ${_byproducts})
    endif()

    # --- Interface target (same contract as fsc_add_external_project) -----
    add_library(${NAME} INTERFACE)
    target_include_directories(${NAME} INTERFACE
        "${_install}/include"
        ${ARG_INTERFACE_INCLUDE_DIRS})
    if(ARG_INTERFACE_COMPILE_DEFINITIONS)
        target_compile_definitions(${NAME} INTERFACE ${ARG_INTERFACE_COMPILE_DEFINITIONS})
    endif()
    if(ARG_INTERFACE_COMPILE_OPTIONS)
        target_compile_options(${NAME} INTERFACE ${ARG_INTERFACE_COMPILE_OPTIONS})
    endif()
    if(_lib)
        target_link_libraries(${NAME} INTERFACE "${_lib}")
    endif()
    if(ARG_INTERFACE_LINK_LIBS)
        target_link_libraries(${NAME} INTERFACE ${ARG_INTERFACE_LINK_LIBS})
    endif()

    if(FSC_${NAME}_NEED_BUILD)
        add_dependencies(${NAME} _${NAME})
    endif()

    set(FSC_${NAME}_INSTALL_DIR "${_install}"          PARENT_SCOPE)
    set(FSC_${NAME}_NEED_BUILD  "${FSC_${NAME}_NEED_BUILD}" PARENT_SCOPE)
    if(FSC_${NAME}_NEED_BUILD)
        set(FSC_${NAME}_TARGET "_${NAME}" PARENT_SCOPE)
    else()
        set(FSC_${NAME}_TARGET ""          PARENT_SCOPE)
    endif()
endfunction()
