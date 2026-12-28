#!/bin/bash
# Double-click in Finder to build the IPA. Keeps the window open to show the result.
cd "$(dirname "$0")" && bash Scripts/build-ipa.sh
echo; read -r -p "Press Return to close."
