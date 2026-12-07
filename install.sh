#!/bin/sh
# Only for routers installed before the apk packages: their 'adblock-lean-plus-update' command downloads this
# repository and runs this file, which moves them to the packages. Settings are kept.
# New installations: see get.sh. SPDX-License-Identifier: GPL-2.0-only
exec sh "$(cd "$(dirname "$0")" && pwd)/get.sh"
