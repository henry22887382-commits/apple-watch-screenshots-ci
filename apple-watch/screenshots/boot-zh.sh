#!/usr/bin/env bash
# Boot a simulator with the system language set to Traditional Chinese (Taiwan).
set -eu
xcrun simctl bootstatus "$1" -b
xcrun simctl spawn "$1" defaults write -g AppleLanguages -array zh-Hant-TW
xcrun simctl spawn "$1" defaults write -g AppleLocale zh_TW
xcrun simctl shutdown "$1"
xcrun simctl bootstatus "$1" -b
