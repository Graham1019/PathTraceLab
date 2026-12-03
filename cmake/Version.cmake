execute_process(COMMAND git rev-parse --verify HEAD WORKING_DIRECTORY "${ROOT}"
    OUTPUT_VARIABLE PT_SHA OUTPUT_STRIP_TRAILING_WHITESPACE RESULT_VARIABLE code)
if(NOT code EQUAL 0)
    set(PT_SHA "unversioned")
endif()
# Native packages must distinguish host-only edits as well as changed shaders.
# Check while building so an incremental build at the same Git HEAD is covered.
if(PT_METAL_BUILD AND code EQUAL 0)
    find_program(PT_PYTHON NAMES python3 REQUIRED)
    execute_process(COMMAND "${PT_PYTHON}" "${ROOT}/scripts/metal_identity.py" "${ROOT}"
        OUTPUT_VARIABLE PT_SHA OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
endif()
file(MAKE_DIRECTORY "${OUT}")
file(CONFIGURE OUTPUT "${OUT}/pt_version.hpp" CONTENT "#pragma once\n#define PT_SHA \"@PT_SHA@\"\n" @ONLY)
