cmake_minimum_required(VERSION 3.13)

# Build from the Pico SDK:
#   export PICO_SDK_PATH=~/pico-sdk
#   cd mcu/pico_usb_bridge
#   git clone https://github.com/sekigon-gonnoc/Pico-PIO-USB pio_usb
#   cmake -B build -DPICO_BOARD=pico && cmake --build build -j
#
# For dump mode (learn your pad's HID report layout):
#   cmake -B build -DPICO_BOARD=pico -DRPT_DUMP=1 && cmake --build build -j
# then open /dev/ttyACM0 at 115200 and press buttons one at a time.

include(${PICO_SDK_PATH}/external/pico_sdk_import.cmake)

project(pico_usb_bridge C CXX ASM)
set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)

pico_sdk_init()

add_subdirectory(pio_usb)

add_executable(pico_usb_bridge main.c)
target_include_directories(pico_usb_bridge PRIVATE ${CMAKE_CURRENT_LIST_DIR}/pio_usb/src)
target_link_libraries(pico_usb_bridge
    pico_stdlib
    pico_pio_usb
    tinyusb_host
    tinyusb_board
)

if(RPT_DUMP)
    target_compile_definitions(pico_usb_bridge PRIVATE RPT_DUMP=1)
endif()

pico_enable_stdio_usb(pico_usb_bridge 1)
pico_enable_stdio_uart(pico_usb_bridge 0)
pico_add_extra_outputs(pico_usb_bridge)
