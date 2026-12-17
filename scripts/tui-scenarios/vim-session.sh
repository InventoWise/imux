#!/bin/bash
# Simulate a full-screen TUI that enters the alt screen: switch to the alternate screen, draw a frame, enable mouse, position the cursor.
printf '\033[?1049h'          # enter alternate screen
printf '\033[2J\033[H'        # clear screen, home cursor
printf '\033[1;34m'           # bright blue
printf '+----------------------------+\n'
printf '| MUX FIDELITY PANEL         |\n'
printf '+----------------------------+\033[0m\n'
printf '\033[32mgreen row\033[0m normal row\n'
printf '\033[7mreverse\033[27m done\n'
printf '\033[?1003h\033[?1006h'   # enable mouse all + SGR
printf '\033[?25l'                # hide cursor
printf '\033[8;5H'                # move cursor to row 8, column 5
sleep 3600
