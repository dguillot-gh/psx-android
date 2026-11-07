# Included after every project() call (CMAKE_PROJECT_INCLUDE, set by tools\build-dir.init.gradle).
# The game links with -flto=thin; with a cache folder lld reuses the optimized result of every module
# that did not change, so a rebuild after a small engine edit relinks in a fraction of the time.
# The cache trims itself to 5 GB (this is a work PC: keep the SSD footprint small).
if(PSX_THINLTO_CACHE)
    add_link_options("-Wl,--thinlto-cache-dir=${PSX_THINLTO_CACHE}"
                     "-Wl,--thinlto-cache-policy=cache_size_bytes=5g")
endif()
