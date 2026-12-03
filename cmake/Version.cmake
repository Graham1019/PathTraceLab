execute_process(COMMAND git rev-parse --verify HEAD WORKING_DIRECTORY "${ROOT}"
    OUTPUT_VARIABLE PT_SHA OUTPUT_STRIP_TRAILING_WHITESPACE RESULT_VARIABLE code)
if(NOT code EQUAL 0)
    set(PT_SHA "unversioned")
endif()
file(MAKE_DIRECTORY "${OUT}")
file(CONFIGURE OUTPUT "${OUT}/pt_version.hpp" CONTENT "#pragma once\n#define PT_SHA \"@PT_SHA@\"\n" @ONLY)
