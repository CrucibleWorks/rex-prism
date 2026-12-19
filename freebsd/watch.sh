#!/bin/sh
# Never inherit a caller's Rex endpoint, config or store. Never autostart Rex.
exec /usr/bin/env -i HOME=/root PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/bin \
  /usr/local/bin/rex --autostart=false do --all -e "assert(loadfile('/root/.config/rex/pane-theme.lua'))().watch()"
