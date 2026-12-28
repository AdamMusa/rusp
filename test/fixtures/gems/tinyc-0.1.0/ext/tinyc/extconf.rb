require "mkmf"
$defs << "-DTINYC_SCALE=10"
create_makefile("tinyc/tinyc")
