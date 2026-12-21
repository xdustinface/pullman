#!/bin/sh
# Record the arguments and whether this opener leads its own process group.
group=$(/bin/ps -o pgid= -p $$)
printf '%s %s\n' "$*" "$((group == $$))" > "$OPENED"
