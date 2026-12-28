#!/usr/bin/env bash

# Run by the test in the router container, as a user who opens a port.
# Sourcing adds the base rules a second time, which changes nothing.
source "$(dirname "$0")/router-common.sh"

forward_port 8070 "$NODE_IP" 8070 tcp
