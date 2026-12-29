#!/bin/sh
# Regenerate the checked-in Wayland client protocol sources.
# Requires wayland-scanner from the wayland package.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(dirname "$(dirname "$here")")
gen="$root/wayland/gen"
mkdir -p "$gen"
generate() {
  xml=$1
  name=$2
  output=$3
  wayland-scanner client-header "$here/$xml" "$gen/$name.h"
  wayland-scanner private-code "$here/$xml" "$root/$output"
}
generate ext-foreign-toplevel-list-v1.xml ext-foreign-toplevel-list-v1 wayland_proto_ext_foreign_toplevel.c
generate ext-image-capture-source-v1.xml ext-image-capture-source-v1 wayland_proto_ext_image_capture_source.c
generate ext-image-copy-capture-v1.xml ext-image-copy-capture-v1 wayland_proto_ext_image_copy_capture.c
generate wlr-virtual-pointer-unstable-v1.xml wlr-virtual-pointer-unstable-v1 wayland_proto_virtual_pointer.c
generate virtual-keyboard-unstable-v1.xml virtual-keyboard-unstable-v1 wayland_proto_virtual_keyboard.c
