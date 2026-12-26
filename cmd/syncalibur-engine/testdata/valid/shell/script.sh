#!/usr/bin/env bash
shopt -s extglob
case "$1" in
  start) echo "it's (on" ;;
  !(stop|end)) echo ok ;;
esac
rm -f -- !(keep).txt
arr=(a "b)" 'c(')
cat <<END
don't stop (
END
echo "${#arr[@]} $((1 << 3)) $'it\'s'"
