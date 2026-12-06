#!/bin/sh
# This laptop hosts the lab. Everything about that lives in lab/host/.
set -e
cd "$(dirname "$0")/../.."
lab/host/setup.sh
