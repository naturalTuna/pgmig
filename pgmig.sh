#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 naturalTuna — https://github.com/naturalTuna/pgmover
# 옛 이름으로 실행하는 경우를 위한 연결 (v1.3.0 에서 pgmover 로 이름 변경)
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pgmover.sh" "$@"
