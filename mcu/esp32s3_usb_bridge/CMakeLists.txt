# ESP32-S3 input bridge (USB gamepad -> UART -> FPGA)
#
#   idf.py set-target esp32s3
#   idf.py build flash monitor
#   # report-layout discovery mode:
#   idf.py -DRPT_DUMP=1 build flash monitor   # or add RPT_DUMP to CFLAGS
cmake_minimum_required(VERSION 3.16)
include($ENV{IDF_PATH}/tools/cmake/project.cmake)
project(esp32s3_usb_bridge)
