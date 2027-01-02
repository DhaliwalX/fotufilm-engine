cmake_minimum_required(VERSION 3.24)
if(APPLE AND NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")
    set(CMAKE_OSX_DEPLOYMENT_TARGET "13.0" CACHE STRING "Minimum macOS deployment target")
endif()
project(ModularFilmEngine VERSION 0.1.0 LANGUAGES C CXX)
if(APPLE)
    enable_language(OBJCXX)
endif()

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(IOS OR EMSCRIPTEN)
    set(FILM_DEFAULT_BUILD_TOOLS OFF)
    set(FILM_DEFAULT_BUILD_TESTS OFF)
    set(FILM_DEFAULT_HIDDEN_VISIBILITY ON)
else()
    set(FILM_DEFAULT_BUILD_TOOLS ON)
    set(FILM_DEFAULT_BUILD_TESTS ON)
    set(FILM_DEFAULT_HIDDEN_VISIBILITY OFF)
endif()
option(FILM_BUILD_TOOLS "Build host CLI tools (film-cli)" ${FILM_DEFAULT_BUILD_TOOLS})
option(FILM_BUILD_TESTS "Build CTest verification suites" ${FILM_DEFAULT_BUILD_TESTS})
# Vulkan drives Linux, Android and Windows. On a Mac it is for comparing against Metal through MoltenVK.
if(APPLE OR EMSCRIPTEN)
    set(FILM_DEFAULT_VULKAN OFF)
else()
    set(FILM_DEFAULT_VULKAN ON)
endif()
option(FILM_ENABLE_VULKAN "Build the Vulkan GPU backend (needs the Vulkan headers, not a loader)" ${FILM_DEFAULT_VULKAN})
option(FILM_HIDDEN_VISIBILITY "Compile static libraries with hidden symbol visibility (required for iOS --no-exports)" ${FILM_DEFAULT_HIDDEN_VISIBILITY})

if(FILM_HIDDEN_VISIBILITY)
    set(CMAKE_C_VISIBILITY_PRESET hidden)
    set(CMAKE_CXX_VISIBILITY_PRESET hidden)
    set(CMAKE_OBJCXX_VISIBILITY_PRESET hidden)
    set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)
endif()

if(CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
    add_compile_options(
        "-ffile-prefix-map=${CMAKE_SOURCE_DIR}=film-engine"
        "-fdebug-prefix-map=${CMAKE_SOURCE_DIR}=film-engine"
        "-fmacro-prefix-map=${CMAKE_SOURCE_DIR}=film-engine"
        "-ffile-prefix-map=${CMAKE_BINARY_DIR}=film-engine-build"
        "-fdebug-prefix-map=${CMAKE_BINARY_DIR}=film-engine-build"
        "-fmacro-prefix-map=${CMAKE_BINARY_DIR}=film-engine-build"
    )
endif()

option(FILM_ENABLE_SANITIZERS "Enable AddressSanitizer and UndefinedBehaviorSanitizer" OFF)
if(FILM_ENABLE_SANITIZERS)
    add_compile_options(-fsanitize=address,undefined -fno-omit-frame-pointer)
    add_link_options(-fsanitize=address,undefined)
endif()

# Locate host FlatBuffers compiler and header-only include directory (works under iOS cross-compile)
find_program(FLATC_EXECUTABLE flatc
    HINTS /opt/homebrew/bin /usr/local/bin
    NO_CMAKE_FIND_ROOT_PATH
    REQUIRED
)
find_path(FLATBUFFERS_INCLUDE_DIR flatbuffers/flatbuffers.h
    HINTS /opt/homebrew/include /usr/local/include
    NO_CMAKE_FIND_ROOT_PATH
    REQUIRED
)

# Locate host Slang compiler (slangc) and Python 3 for single-source GPU shader compilation
find_program(FILM_PYTHON3_EXECUTABLE python3
    HINTS /opt/homebrew/bin /usr/local/bin /usr/bin
    NO_CMAKE_FIND_ROOT_PATH
    REQUIRED
)
find_program(SLANGC_EXECUTABLE slangc
    HINTS
        "$ENV{SLANG_ROOT}/bin"
        "${CMAKE_CURRENT_SOURCE_DIR}/../spike/build/tools/slang/bin"
        "${CMAKE_CURRENT_SOURCE_DIR}/../../spike/build/tools/slang/bin"
        "${CMAKE_CURRENT_SOURCE_DIR}/../../../spike/build/tools/slang/bin"
        /opt/homebrew/bin
        /usr/local/bin
    NO_CMAKE_FIND_ROOT_PATH
)

# Generate C++ header from canonical schemas/film_assets.fbs
set(GEN_INCLUDE_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated/include")
set(FILM_ASSETS_FBS "${CMAKE_CURRENT_SOURCE_DIR}/schemas/film_assets.fbs")
set(FILM_ASSETS_GEN_H "${GEN_INCLUDE_DIR}/film/assets/film_assets_generated.h")

file(MAKE_DIRECTORY "${GEN_INCLUDE_DIR}/film/assets")
add_custom_command(
    OUTPUT "${FILM_ASSETS_GEN_H}"
    COMMAND "${FLATC_EXECUTABLE}" --cpp --scoped-enums -o "${GEN_INCLUDE_DIR}/film/assets" "${FILM_ASSETS_FBS}"
    DEPENDS "${FILM_ASSETS_FBS}"
    COMMENT "Generating FlatBuffers C++ header from schemas/film_assets.fbs"
    VERBATIM
)
add_custom_target(film_assets_schema DEPENDS "${FILM_ASSETS_GEN_H}")

# Leaf package: FilmAssets (Zero-copy FlatBuffers pack loader, 81-band spectral tables, base-aware Status M/A unmixer)
add_library(FilmAssets STATIC
    src/assets/spectral.cpp
    src/assets/status_unmix.cpp
    src/assets/reflectance_prior.cpp
    src/assets/json_value.cpp
    src/assets/stock_json_import.cpp
    src/assets/pack_loader.cpp
    src/physics/halation_physics.cpp
)
# The run-time stock importer mirrors the offline Python importer's double arithmetic operation for
# operation; fused multiply-add contraction would change its results in the last bit.
if(CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
    set_source_files_properties(src/assets/stock_json_import.cpp PROPERTIES COMPILE_OPTIONS "-ffp-contract=off")
endif()
add_dependencies(FilmAssets film_assets_schema)
target_include_directories(FilmAssets
    PUBLIC
        "${CMAKE_CURRENT_SOURCE_DIR}/include"
        "${GEN_INCLUDE_DIR}"
        "${FLATBUFFERS_INCLUDE_DIR}"
)
target_compile_options(FilmAssets PRIVATE -Wall -Wextra -Wpedantic)

# Test-only pointwise FP64 81-band oracle (depends ONLY on FilmAssets; never a frame renderer)
add_library(FilmTestOracle INTERFACE)
target_include_directories(FilmTestOracle INTERFACE "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(FilmTestOracle INTERFACE FilmAssets)

# Phase 1A: Purely-Slang GPU Shader Build (Metal .metallib + Core-Baseline WebGPU .wgsl + Binding Verifier)
set(SHADER_METAL_OUT "${CMAKE_CURRENT_BINARY_DIR}/shaders/metal")
set(SHADER_WGSL_OUT  "${CMAKE_CURRENT_BINARY_DIR}/shaders/wgsl")
set(SHADER_SPIRV_OUT "${CMAKE_CURRENT_BINARY_DIR}/shaders/spirv")
if(NOT DEFINED FILM_METAL_SDK OR FILM_METAL_SDK STREQUAL "")
    if(IOS)
        if(CMAKE_OSX_SYSROOT MATCHES "iphonesimulator|iPhoneSimulator")
            set(FILM_METAL_SDK "iphonesimulator")
        else()
            set(FILM_METAL_SDK "iphoneos")
        endif()
    else()
        set(FILM_METAL_SDK "macosx")
    endif()
endif()
set(FILM_SHADER_EXTRA_ARGS --metal-sdk "${FILM_METAL_SDK}")
if(IOS)
    list(APPEND FILM_SHADER_EXTRA_ARGS --skip-wgsl)
elseif(APPLE AND CMAKE_OSX_DEPLOYMENT_TARGET)
    list(APPEND FILM_SHADER_EXTRA_ARGS --metal-target "air64-apple-macos${CMAKE_OSX_DEPLOYMENT_TARGET}")
endif()
if(NOT APPLE)
    list(APPEND FILM_SHADER_EXTRA_ARGS --no-metal --skip-wgsl)
endif()
if(FILM_ENABLE_VULKAN)
    list(APPEND FILM_SHADER_EXTRA_ARGS --spirv-out "${SHADER_SPIRV_OUT}")
endif()
if(SLANGC_EXECUTABLE AND NOT EMSCRIPTEN)
    file(GLOB_RECURSE SLANG_SHADER_SOURCES CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/shaders/*.slang")
    add_custom_target(film_shaders ALL
        COMMAND "${CMAKE_COMMAND}" -E env PYTHONDONTWRITEBYTECODE=1
            "${FILM_PYTHON3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/tools/compile_slang_shaders.py"
            --slangc "${SLANGC_EXECUTABLE}"
            --shader-dir "${CMAKE_CURRENT_SOURCE_DIR}/shaders"
            --manifest "${CMAKE_CURRENT_SOURCE_DIR}/shaders/manifest.json"
            --metal-out "${SHADER_METAL_OUT}"
            --wgsl-out "${SHADER_WGSL_OUT}"
            ${FILM_SHADER_EXTRA_ARGS}
        DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/shaders/manifest.json" ${SLANG_SHADER_SOURCES}
        COMMENT "Compiling & verifying Phase 1A Slang shaders (Metal ${FILM_METAL_SDK})"
        VERBATIM
    )
endif()

# Leaf GPU HAL package: FilmCompute (single-source FilmGraph + FilmSession + FilmCAPI across Metal, Vulkan & WebGPU)
if(APPLE OR EMSCRIPTEN OR FILM_ENABLE_VULKAN)
    if(APPLE)
        add_library(FilmCompute STATIC
            src/compute/metal_backend.mm
        )
        target_include_directories(FilmCompute PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
        target_compile_options(FilmCompute PRIVATE -fobjc-arc -Wall -Wextra -Wpedantic)
        target_link_libraries(FilmCompute PUBLIC "-framework Metal" "-framework Foundation")
    elseif(EMSCRIPTEN)
        add_library(FilmCompute STATIC
            src/compute/webgpu_backend.cpp
        )
        target_include_directories(FilmCompute PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
        target_compile_options(FilmCompute PRIVATE -Wall -Wextra -Wpedantic)
    else()
        add_library(FilmCompute STATIC)
        target_include_directories(FilmCompute PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
        target_compile_options(FilmCompute PRIVATE -Wall -Wextra -Wpedantic)
    endif()
    if(FILM_ENABLE_VULKAN)
        find_path(FILM_VULKAN_INCLUDE_DIR vulkan/vulkan.h
            HINTS "$ENV{VULKAN_SDK}/include"
            DOC "Folder holding vulkan/vulkan.h (Khronos Vulkan-Headers)"
            REQUIRED)
        find_package(Threads REQUIRED)
        target_sources(FilmCompute PRIVATE src/compute/vulkan_backend.cpp)
        target_include_directories(FilmCompute SYSTEM PRIVATE "${FILM_VULKAN_INCLUDE_DIR}")
        target_compile_definitions(FilmCompute PUBLIC FILM_ENABLE_VULKAN=1)
        # Every Vulkan struct is filled by naming its type and leaving the rest zero.
        set_source_files_properties(src/compute/vulkan_backend.cpp PROPERTIES COMPILE_OPTIONS "-Wno-missing-field-initializers")
        target_link_libraries(FilmCompute PUBLIC Threads::Threads ${CMAKE_DL_LIBS})
    endif()

    # Orchestration & DAG Scheduler package: FilmGraph
    add_library(FilmGraph STATIC
        src/core/stats_and_solvers.cpp
        src/grain/crystal_emulsion.cpp
        src/grain/emulsion_grain_engine.cpp
        src/graph/spectral_lut_cache.cpp
        src/graph/light_leak.cpp
        src/graph/movie_input.cpp
        src/graph/render_graph.cpp
        src/scanner/film_scanner.cpp
        src/print/print_tone.cpp
        src/print/optical_print.cpp
    )
    target_include_directories(FilmGraph PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
    target_link_libraries(FilmGraph PUBLIC FilmCompute FilmAssets)
    target_compile_options(FilmGraph PRIVATE -Wall -Wextra -Wpedantic)
    if(TARGET film_shaders)
        add_dependencies(FilmGraph film_shaders)
    endif()

    # Phase 3: Companion GPU modules (FilmLens, FilmFinishing), Typed Sessions, and Stable Flat C99 ABI
    add_library(FilmSession STATIC
        src/lens/film_lens.cpp
        src/finishing/film_finishing.cpp
        src/session/sessions.cpp
    )
    # Portrait mode: a photograph and its depth taken again through a real lens, before the film.
    if(NOT EMSCRIPTEN)
        target_sources(FilmSession PRIVATE
            src/portrait/taking_lens.cpp
            src/portrait/depth_layers.cpp
            src/portrait/depth_picture.cpp
            src/portrait/portrait_renderer.cpp
        )
    endif()
    target_include_directories(FilmSession PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
    target_link_libraries(FilmSession PUBLIC FilmGraph)
    target_compile_options(FilmSession PRIVATE -Wall -Wextra -Wpedantic)

    add_library(FilmCAPI STATIC
        src/capi/film_capi.cpp
    )
    if(NOT EMSCRIPTEN)
        target_sources(FilmCAPI PRIVATE src/capi/portrait_capi.cpp)
    endif()
    target_include_directories(FilmCAPI PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
    target_link_libraries(FilmCAPI PUBLIC FilmSession)
    target_compile_options(FilmCAPI PRIVATE -Wall -Wextra -Wpedantic)

    if(EMSCRIPTEN)
        add_executable(vogel_wasm src/wasm/vogel_wasm.cpp)
        target_link_libraries(vogel_wasm PRIVATE FilmCAPI)
        target_compile_options(vogel_wasm PRIVATE -Wall -Wextra -Wpedantic)
        set_target_properties(vogel_wasm PROPERTIES
            OUTPUT_NAME "vogel"
            SUFFIX ".mjs"
        )
        target_link_options(vogel_wasm PRIVATE
            -sMODULARIZE=1
            -sEXPORT_ES6=1
            -sENVIRONMENT=web,worker
            -sALLOW_MEMORY_GROWTH=1
            -sINITIAL_MEMORY=33554432
            -sMAXIMUM_MEMORY=2147483648
            -sSTACK_SIZE=2097152
            -sASYNCIFY=1
            -sASYNCIFY_STACK_SIZE=131072
            -sNO_EXIT_RUNTIME=1
            -sFILESYSTEM=0
            "-sEXPORTED_RUNTIME_METHODS=[\"ccall\",\"cwrap\",\"UTF8ToString\",\"stringToUTF8\",\"lengthBytesUTF8\",\"HEAPU8\",\"HEAPU16\",\"HEAPU32\",\"HEAP32\",\"HEAPF32\",\"HEAPF64\"]"
            "-sEXPORTED_FUNCTIONS=[\"_malloc\",\"_free\",\"_vogel_last_error\",\"_vogel_create\",\"_vogel_load_reflectance_prior\",\"_vogel_destroy\",\"_vogel_stock_query\",\"_vogel_add_stock_json\",\"_vogel_remove_stock\",\"_vogel_has_print\",\"_vogel_has_paper\",\"_vogel_has_vc_paper\",\"_vogel_select_input\",\"_vogel_set_input_rgba8\",\"_vogel_set_input_rgba32f\",\"_vogel_desc_reset\",\"_vogel_desc_set_strings\",\"_vogel_desc_set_scanner_arrays\",\"_vogel_desc_set_camera_sensor\",\"_vogel_desc_apply_slots\",\"_vogel_slot_count\",\"_vogel_scanner_unmix_point\",\"_vogel_render_still\",\"_vogel_render_still_gpu\",\"_vogel_upload_linear_master_f32\",\"_vogel_hdr_composite_gpu\",\"_vogel_hdr_compute_histogram\",\"_vogel_readback_composite_rgba8\",\"_vogel_release_hdr_slot\"]"
        )
    endif()

    if(FILM_BUILD_TOOLS AND NOT EMSCRIPTEN)
        # Phase 4: Standalone Vogel GPU CLI & Benchmark Harness
        add_executable(film-cli tools/film_cli.cpp)
        target_link_libraries(film-cli PRIVATE FilmSession)
        target_compile_options(film-cli PRIVATE -Wall -Wextra -Wpedantic)
    endif()
endif()

# Hermetic test AssetPack generation (uses open stock sources if provided or sibling checkout exists;
# falls back to self-contained `--synthetic` profiles so `ctest` always passes on a fresh checkout).
set(FILM_OPEN_STOCKS_DIR "" CACHE PATH "Optional directory containing open film stock JSON profiles")
set(FILM_V2383_SWIFT     "" CACHE FILEPATH "Optional path to Vision2383PrintSpectra.swift")
if(NOT FILM_OPEN_STOCKS_DIR AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/FotufilmCore/Stocks/vision500t.json")
    set(FILM_OPEN_STOCKS_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/FotufilmCore/Stocks")
elseif(NOT FILM_OPEN_STOCKS_DIR AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../fotufilm-engine/Sources/FotufilmCore/Stocks/vision500t.json")
    set(FILM_OPEN_STOCKS_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../fotufilm-engine/Sources/FotufilmCore/Stocks")
endif()
if(NOT FILM_V2383_SWIFT AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/FotufilmCore/Vision2383PrintSpectra.swift")
    set(FILM_V2383_SWIFT "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/FotufilmCore/Vision2383PrintSpectra.swift")
elseif(NOT FILM_V2383_SWIFT AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../fotufilm-engine/Sources/FotufilmCore/Vision2383PrintSpectra.swift")
    set(FILM_V2383_SWIFT "${CMAKE_CURRENT_SOURCE_DIR}/../fotufilm-engine/Sources/FotufilmCore/Vision2383PrintSpectra.swift")
endif()

set(TEST_PACK_PATH "${CMAKE_CURRENT_BINARY_DIR}/test_open_pack.ffpack")
if(FILM_OPEN_STOCKS_DIR AND FILM_V2383_SWIFT AND EXISTS "${FILM_OPEN_STOCKS_DIR}/vision500t.json" AND EXISTS "${FILM_V2383_SWIFT}")
    set(TEST_PACK_MODE_ARGS "--stocks-dir" "${FILM_OPEN_STOCKS_DIR}" "--v2383-swift" "${FILM_V2383_SWIFT}")
    set(PHASE0_EXTRA_ARGS "")
else()
    set(TEST_PACK_MODE_ARGS "--synthetic")
    set(PHASE0_EXTRA_ARGS "--synthetic-pack")
endif()

if(FILM_BUILD_TESTS)
    add_custom_command(
        OUTPUT "${TEST_PACK_PATH}"
        COMMAND "${CMAKE_COMMAND}" -E env PYTHONDONTWRITEBYTECODE=1
            "${FILM_PYTHON3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/tools/ffpack_import.py"
            ${TEST_PACK_MODE_ARGS}
            --schema "${FILM_ASSETS_FBS}"
            --flatc "${FLATC_EXECUTABLE}"
            --output "${TEST_PACK_PATH}"
        DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/tools/ffpack_import.py"
            "${FILM_ASSETS_FBS}"
        COMMENT "Building test AssetPack (${TEST_PACK_PATH})"
        VERBATIM
    )
    add_custom_target(film_test_pack ALL DEPENDS "${TEST_PACK_PATH}")
endif()

# Full 64-profile AssetPack (all catalog stocks, print stocks, and reflection papers when open stocks dir is present)
if(FILM_OPEN_STOCKS_DIR AND FILM_V2383_SWIFT AND EXISTS "${FILM_OPEN_STOCKS_DIR}/vision500t.json" AND EXISTS "${FILM_V2383_SWIFT}")
    set(FULL_CATALOG_PACK_PATH "${CMAKE_CURRENT_BINARY_DIR}/assets/full_catalog.ffpack")
    file(MAKE_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/assets")
    file(GLOB FILM_STOCK_JSONS "${FILM_OPEN_STOCKS_DIR}/*.json")
    add_custom_command(
        OUTPUT "${FULL_CATALOG_PACK_PATH}"
        COMMAND "${CMAKE_COMMAND}" -E env PYTHONDONTWRITEBYTECODE=1
            "${FILM_PYTHON3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/tools/ffpack_import.py"
            --stocks-dir "${FILM_OPEN_STOCKS_DIR}"
            --v2383-swift "${FILM_V2383_SWIFT}"
            --core-swift-dir "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/FotufilmCore"
            --schema "${FILM_ASSETS_FBS}"
            --flatc "${FLATC_EXECUTABLE}"
            --output "${FULL_CATALOG_PACK_PATH}"
        DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/tools/ffpack_import.py"
            "${FILM_ASSETS_FBS}"
            ${FILM_STOCK_JSONS}
        COMMENT "Building full 64-profile AssetPack (${FULL_CATALOG_PACK_PATH})"
        VERBATIM
    )
    add_custom_target(film_full_catalog_pack ALL DEPENDS "${FULL_CATALOG_PACK_PATH}")
endif()

# CTest Verification Suites
if(FILM_BUILD_TESTS)
enable_testing()

# Phase 0 Foundation Tests
add_executable(test_phase0_foundation tests/test_phase0_foundation.cpp)
target_link_libraries(test_phase0_foundation PRIVATE FilmTestOracle)
target_compile_options(test_phase0_foundation PRIVATE -Wall -Wextra -Wpedantic)
add_dependencies(test_phase0_foundation film_test_pack)
add_test(NAME phase0_foundation COMMAND test_phase0_foundation "${TEST_PACK_PATH}" ${PHASE0_EXTRA_ARGS})

# Runs a suite on every GPU backend of this build, handing it that backend's shaders for "@SHADERS@".
# The Metal run keeps the suite's plain name; the Vulkan one is prefixed.
function(film_gpu_test name target)
    if(APPLE)
        string(REPLACE "@SHADERS@" "${SHADER_METAL_OUT}" args "${ARGN}")
        add_test(NAME ${name} COMMAND ${target} ${args})
    endif()
    if(FILM_ENABLE_VULKAN)
        string(REPLACE "@SHADERS@" "${SHADER_SPIRV_OUT}" args "${ARGN}")
        add_test(NAME vulkan_${name} COMMAND ${target} ${args})
    endif()
endfunction()

# Phase 1A GPU + Slang + FilmGraph + Tiling + Oracle Parity Tests (registered only when slangc is available)
if(TARGET FilmGraph AND SLANGC_EXECUTABLE AND NOT EMSCRIPTEN)
    add_executable(test_phase1a_metal_gpu tests/test_phase1a_metal_gpu.cpp)
    target_link_libraries(test_phase1a_metal_gpu PRIVATE FilmGraph FilmTestOracle)
    target_compile_options(test_phase1a_metal_gpu PRIVATE -Wall -Wextra -Wpedantic)
    add_dependencies(test_phase1a_metal_gpu film_test_pack)
    film_gpu_test(phase1a_metal_gpu
        test_phase1a_metal_gpu
            "${TEST_PACK_PATH}"
            "@SHADERS@"
            "${CMAKE_CURRENT_BINARY_DIR}/phase1a_test.metallib.archive"
    )

    # Phase 2 Optical Print Mediums (2383, RA-4, Split-Grade VC B&W), FilmStats, OutputSolvers & 3-Tier FilmScanner
    add_executable(test_phase2_print_and_scanner tests/test_phase2_print_and_scanner.cpp)
    target_link_libraries(test_phase2_print_and_scanner PRIVATE FilmGraph FilmTestOracle)
    target_compile_options(test_phase2_print_and_scanner PRIVATE -Wall -Wextra -Wpedantic)
    add_dependencies(test_phase2_print_and_scanner film_test_pack)
    film_gpu_test(phase2_print_and_scanner
        test_phase2_print_and_scanner
            "${TEST_PACK_PATH}"
            "@SHADERS@"
    )

    # Phase 3 Sessions (Still/Roll/Stream 120-frame zero-alloc soak), FilmLens, FilmFinishing & Pure C99 FilmCAPI
    add_library(test_capi_pure_c OBJECT tests/test_capi_pure_c.c)
    target_include_directories(test_capi_pure_c PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/include")
    set_target_properties(test_capi_pure_c PROPERTIES C_STANDARD 99 C_STANDARD_REQUIRED ON C_EXTENSIONS OFF)
    target_compile_options(test_capi_pure_c PRIVATE -Wall -Wextra -Wpedantic -Werror)

    add_executable(test_phase3_sessions_and_capi
        tests/test_phase3_sessions_and_capi.cpp
        $<TARGET_OBJECTS:test_capi_pure_c>
    )
    target_link_libraries(test_phase3_sessions_and_capi PRIVATE FilmCAPI FilmTestOracle)
    target_compile_options(test_phase3_sessions_and_capi PRIVATE -Wall -Wextra -Wpedantic)
    add_dependencies(test_phase3_sessions_and_capi film_test_pack)
    film_gpu_test(phase3_sessions_and_capi
        test_phase3_sessions_and_capi
            "${TEST_PACK_PATH}"
            "@SHADERS@"
    )

    # Phase 4 Physical Micro-Emulsion Film Grain Verification Suite
    add_executable(test_phase4_emulsion_grain tests/test_phase4_emulsion_grain.cpp)
    target_link_libraries(test_phase4_emulsion_grain PRIVATE FilmCAPI)
    target_compile_options(test_phase4_emulsion_grain PRIVATE -Wall -Wextra -Wpedantic)
    add_dependencies(test_phase4_emulsion_grain film_test_pack)
    film_gpu_test(phase4_emulsion_grain
        test_phase4_emulsion_grain
            "${TEST_PACK_PATH}"
            "@SHADERS@"
    )

    # Phase 5 Stage 1 Print Tone Mapping + Stage 2 SDR Bounded Delivery Verification Suite
    add_executable(test_phase5_print_tonemap tests/test_phase5_print_tonemap.cpp)
    target_link_libraries(test_phase5_print_tonemap PRIVATE FilmCAPI)
    target_compile_options(test_phase5_print_tonemap PRIVATE -Wall -Wextra -Wpedantic)
    add_dependencies(test_phase5_print_tonemap film_test_pack)
    film_gpu_test(phase5_print_tonemap
        test_phase5_print_tonemap
            "${TEST_PACK_PATH}"
            "@SHADERS@"
    )

    # Run-time film stocks: field and render parity with the offline importer over the open stock
    # catalogue, user-made films, malformed documents and live-session replacement.
    if(FULL_CATALOG_PACK_PATH)
        add_executable(test_runtime_stocks tests/test_runtime_stocks.cpp)
        target_link_libraries(test_runtime_stocks PRIVATE FilmCAPI)
        target_compile_options(test_runtime_stocks PRIVATE -Wall -Wextra -Wpedantic)
        add_dependencies(test_runtime_stocks film_full_catalog_pack)
        film_gpu_test(runtime_stocks
            test_runtime_stocks
                "${FULL_CATALOG_PACK_PATH}"
                "@SHADERS@"
                "${FILM_OPEN_STOCKS_DIR}"
                "${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/custom_stocks"
        )

        # Color-Reversal Film Simulation Verification Suite (Model A analytical dyes, spectral donors,
        # diffusing DIR/adjacency Eberhard overshoot, reversal granularity anchors, ISO 3664 D50 & HDR optics)
        add_executable(test_reversal_sota tests/test_reversal_sota.cpp)
        target_link_libraries(test_reversal_sota PRIVATE FilmSession FilmTestOracle)
        target_compile_options(test_reversal_sota PRIVATE -Wall -Wextra -Wpedantic)
        add_dependencies(test_reversal_sota film_full_catalog_pack)
        film_gpu_test(reversal_sota
            test_reversal_sota
                "${FULL_CATALOG_PACK_PATH}"
                "@SHADERS@"
        )

        # A playing movie's stream (real-time tables, sRGB target) against the exact one, on every backend
        add_executable(test_stream_movie tests/test_stream_movie.cpp)
        target_link_libraries(test_stream_movie PRIVATE FilmCAPI)
        target_compile_options(test_stream_movie PRIVATE -Wall -Wextra -Wpedantic)
        add_dependencies(test_stream_movie film_full_catalog_pack)
        film_gpu_test(stream_movie test_stream_movie "${FULL_CATALOG_PACK_PATH}" "@SHADERS@")

        if(APPLE)
            # Table-driven real-time stream against the fused shaders, setting by setting
            add_executable(test_stream_realtime_tables tests/test_stream_realtime_tables.mm)
            target_link_libraries(test_stream_realtime_tables PRIVATE FilmCAPI "-framework Foundation" "-framework Metal")
            target_compile_options(test_stream_realtime_tables PRIVATE -Wall -Wextra -fobjc-arc)
            add_dependencies(test_stream_realtime_tables film_full_catalog_pack)
            add_test(NAME stream_realtime_tables
                COMMAND test_stream_realtime_tables
                    "${FULL_CATALOG_PACK_PATH}"
                    "${SHADER_METAL_OUT}"
            )
        endif()

        # Vogel Emulsion Turbidity, Multi-Component Halation, Output-Medium Optical MTF & Optional 35mm FilmLens Suite
        add_executable(test_vogel_emulsion_optics tests/test_vogel_emulsion_optics.cpp)
        target_link_libraries(test_vogel_emulsion_optics PRIVATE FilmCAPI)
        target_compile_options(test_vogel_emulsion_optics PRIVATE -Wall -Wextra -Wpedantic)
        add_dependencies(test_vogel_emulsion_optics film_full_catalog_pack)
        film_gpu_test(vogel_emulsion_optics
            test_vogel_emulsion_optics
                "${FULL_CATALOG_PACK_PATH}"
                "@SHADERS@"
        )
    endif()

    # Light leak: Vogel's field against the Swift reference, region parity and no-leak identity
    add_executable(test_light_leak tests/test_light_leak.cpp)
    target_link_libraries(test_light_leak PRIVATE FilmCAPI)
    target_compile_options(test_light_leak PRIVATE -Wall -Wextra -Wpedantic)
    add_dependencies(test_light_leak film_test_pack)
    film_gpu_test(light_leak
        test_light_leak
            "${TEST_PACK_PATH}"
            "@SHADERS@"
            "${CMAKE_CURRENT_SOURCE_DIR}/tests/light_leak_reference.txt"
    )

    # A movie decoder's planes read on the GPU, against a CPU reading of the same planes
    add_executable(test_portrait tests/test_portrait.cpp)
    target_link_libraries(test_portrait PRIVATE FilmCAPI)
    target_compile_options(test_portrait PRIVATE -Wall -Wextra -Wpedantic)
    film_gpu_test(portrait test_portrait "@SHADERS@" "${CMAKE_CURRENT_SOURCE_DIR}/lenses")

    add_executable(test_movie_input tests/test_movie_input.cpp)
    target_link_libraries(test_movie_input PRIVATE FilmGraph)
    target_compile_options(test_movie_input PRIVATE -Wall -Wextra -Wpedantic)
    film_gpu_test(movie_input test_movie_input "@SHADERS@")

    # Phase 6 Print HDR Physics, BT.2408 PQ/HLG, Lightroom 384-bin HDR Histogram & ISO 21496-1 Composite Suite
    add_executable(test_phase6_hdr_print tests/test_phase6_hdr_print.cpp)
    target_link_libraries(test_phase6_hdr_print PRIVATE FilmCAPI)
    target_compile_options(test_phase6_hdr_print PRIVATE -Wall -Wextra -Wpedantic)
    add_dependencies(test_phase6_hdr_print film_test_pack)
    film_gpu_test(phase6_hdr_print
        test_phase6_hdr_print
            "${TEST_PACK_PATH}"
            "@SHADERS@"
    )

    # RPR3 (Vogel-Bayes) Tier 1A 3D Relative-Ceiling Manifold & Tier 1B GPU Sensor-Native Direct Inversion Suite
    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/FotufilmCore/Resources/rec2020-reflectance-prior.coeff" AND
       EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/FotufilmCore/CameraProfiles/Sony_ILCE-7M4_380_780_5.json")
        add_executable(test_rpr3_bayes_upsampling tests/test_rpr3_bayes_upsampling.cpp)
        target_link_libraries(test_rpr3_bayes_upsampling PRIVATE FilmCAPI)
        target_compile_options(test_rpr3_bayes_upsampling PRIVATE -Wall -Wextra -Wpedantic)
        add_dependencies(test_rpr3_bayes_upsampling film_test_pack)
        film_gpu_test(rpr3_bayes_upsampling
            test_rpr3_bayes_upsampling
                "${TEST_PACK_PATH}"
                "@SHADERS@"
                "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/FotufilmCore/Resources/rec2020-reflectance-prior.coeff"
                "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/FotufilmCore/CameraProfiles/Sony_ILCE-7M4_380_780_5.json"
        )
    endif()

    if(APPLE)
        add_test(NAME slang_wgsl_core_baseline
            COMMAND "${FILM_PYTHON3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/tools/compile_slang_shaders.py"
                --slangc "${SLANGC_EXECUTABLE}"
                --shader-dir "${CMAKE_CURRENT_SOURCE_DIR}/shaders"
                --manifest "${CMAKE_CURRENT_SOURCE_DIR}/shaders/manifest.json"
                --metal-out "${SHADER_METAL_OUT}"
                --wgsl-out "${SHADER_WGSL_OUT}"
        )
    endif()
endif()
endif()
