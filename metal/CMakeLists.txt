# Keep Objective-C++, MSL and Apple frameworks confined to this subdirectory.
set(CMAKE_OBJCXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD_REQUIRED YES)
set(CMAKE_OBJCXX_EXTENSIONS NO)
foreach(tool metal metallib)
    execute_process(COMMAND xcrun --sdk macosx --find ${tool}
        OUTPUT_VARIABLE PT_${tool} OUTPUT_STRIP_TRAILING_WHITESPACE
        RESULT_VARIABLE status ERROR_VARIABLE detail)
    if(NOT status EQUAL 0)
        message(FATAL_ERROR "PT_METAL requires the offline Apple ${tool} tool. Select an installed Xcode with its Metal Toolchain using DEVELOPER_DIR. ${detail}")
    endif()
endforeach()
find_package(Python3 REQUIRED COMPONENTS Interpreter)
set(receipt "${CMAKE_CURRENT_BINARY_DIR}/metal-build.json")
set(shader_receipt "${CMAKE_CURRENT_BINARY_DIR}/metal-shader.json")
set(package_tool "${PROJECT_SOURCE_DIR}/scripts/metal_package.py")
set(shader "${CMAKE_CURRENT_SOURCE_DIR}/pathtrace.metal")
set(air "${CMAKE_CURRENT_BINARY_DIR}/pt.air")
set(library "${CMAKE_CURRENT_BINARY_DIR}/pt.metallib")
add_custom_command(OUTPUT "${library}" "${shader_receipt}"
    COMMAND xcrun --sdk macosx metal -std=macos-metal2.4 -mmacosx-version-min=15.0 -fno-fast-math -c "${shader}" -o "${air}"
    COMMAND xcrun --sdk macosx metallib "${air}" -o "${library}"
    COMMAND "${Python3_EXECUTABLE}" "${package_tool}" record-build "${library}" "${shader_receipt}"
            --source "${PROJECT_SOURCE_DIR}" --cxx "${CMAKE_CXX_COMPILER}" --cmake "${CMAKE_COMMAND}"
    DEPENDS "${PROJECT_BINARY_DIR}/generated/pt_version.hpp" "${package_tool}"
            "${PROJECT_SOURCE_DIR}/scripts/expand_msl.py" "${PROJECT_SOURCE_DIR}/scripts/package.py" "${shader}" mt0.metal scene_types.h geometry.metalh path_film.metalh bsdf.metalh transport.metalh BYPRODUCTS "${air}" VERBATIM)
add_custom_target(pt_metallib DEPENDS "${library}" "${shader_receipt}")
add_dependencies(pt_metallib pt_version)
add_library(pt_metal STATIC probe.mm scene_gpu.mm first_hit.mm path_film.mm metal_output.mm)
target_compile_options(pt_metal PUBLIC -fobjc-arc)
target_include_directories(pt_metal PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}" "${PROJECT_BINARY_DIR}/generated")
target_compile_definitions(pt_metal PUBLIC PT_CONFIG="$<CONFIG>")
target_link_libraries(pt_metal PUBLIC pt_core "-framework Foundation" "-framework Metal")
add_dependencies(pt_metal pt_version pt_metallib)
add_executable(pt_metal_cli cli.mm metal_profile.mm geometry_checks.mm film_checks.mm transport_checks.mm)
target_link_libraries(pt_metal_cli PRIVATE pt_metal)
install(TARGETS pt_metal_cli RUNTIME DESTINATION bin)
if(PT_METAL_VIEWER)
    add_executable(pt_metal_viewer viewer.mm progressive_viewer.mm interaction.mm lifecycle_checks.mm window_receipt.mm)
    target_link_libraries(pt_metal_viewer PRIVATE pt_metal z "-framework MetalKit" "-framework AppKit" "-framework QuartzCore" "-framework CoreGraphics" "-framework ImageIO" "-framework UniformTypeIdentifiers")
    install(TARGETS pt_metal_viewer RUNTIME DESTINATION bin)
endif()
set(receipt_binaries "$<TARGET_FILE:pt_cli>" "$<TARGET_FILE:pt_metal_cli>")
if(PT_METAL_VIEWER)
    list(APPEND receipt_binaries "$<TARGET_FILE:pt_metal_viewer>")
endif()
add_custom_target(pt_build_receipt ALL
    COMMAND "${Python3_EXECUTABLE}" "${package_tool}" seal-build "${shader_receipt}" "${receipt}"
            "${PROJECT_SOURCE_DIR}" ${receipt_binaries}
    BYPRODUCTS "${receipt}" DEPENDS pt_metallib ${receipt_binaries} VERBATIM)
install(FILES "${library}" "${receipt}" DESTINATION share/pathtracelab)
install(PROGRAMS "${PROJECT_SOURCE_DIR}/scripts/with_lab_lock.py" DESTINATION scripts)
install(FILES "${PROJECT_SOURCE_DIR}/docs/metal-package.md" "${PROJECT_SOURCE_DIR}/docs/metal-viewer.md"
    "${PROJECT_SOURCE_DIR}/docs/metal-acceptance.md" DESTINATION docs)
