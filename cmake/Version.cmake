execute_process(COMMAND git rev-parse --verify HEAD WORKING_DIRECTORY "${ROOT}"
    OUTPUT_VARIABLE PT_SHA OUTPUT_STRIP_TRAILING_WHITESPACE RESULT_VARIABLE code)
if(NOT code EQUAL 0)
    set(PT_SHA "unversioned")
endif()
# Native packages must distinguish host-only edits as well as changed shaders.
# Check while building so an incremental build at the same Git HEAD is covered.
if(PT_METAL_BUILD AND code EQUAL 0)
    execute_process(COMMAND git status --porcelain --untracked-files=all --
        CMakeLists.txt CMakePresets.json cmake include src metal
        scripts/metal_package.py scripts/expand_msl.py scripts/package.py
        WORKING_DIRECTORY "${ROOT}" OUTPUT_VARIABLE changes OUTPUT_STRIP_TRAILING_WHITESPACE
        RESULT_VARIABLE status)
    if(NOT status EQUAL 0 OR NOT changes STREQUAL "")
        string(APPEND PT_SHA "-dirty")
    endif()
endif()
file(MAKE_DIRECTORY "${OUT}")
file(CONFIGURE OUTPUT "${OUT}/pt_version.hpp" CONTENT "#pragma once\n#define PT_SHA \"@PT_SHA@\"\n" @ONLY)
