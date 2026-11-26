DEBUG ?= 0
FINALPACKAGE ?= 1
# Match the preserved 5.2.0-27 helper ABI; no silently relabelled arm64 binary.
ARCHS = arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME ?= roothide
