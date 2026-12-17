#!/bin/bash
# Main-screen scenario: colors + wide characters + emoji + redraw.
printf '\033[2J\033[H'
printf 'PID   COMMAND        CPU\n'
printf '\033[33m  1   launchd        0.1\033[0m\n'
printf '\033[31m 42   imux-spike     12.3\033[0m\n'
printf 'CJK 宽字符测试: 你好世界\n'
printf 'emoji: 🎉 done\n'
printf '\033[6;1Hprogress: [####      ] 40%%\n'
sleep 3600
