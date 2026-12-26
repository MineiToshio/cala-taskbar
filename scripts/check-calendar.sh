#!/bin/zsh
# CalendarService against a stand-in EventKit store. The clock panel itself is covered by check-xctest.sh
# (CalendarPanelTests).
set -eu
cd "$(dirname "$0")/.."
./Checks/CalendarService/run.sh
