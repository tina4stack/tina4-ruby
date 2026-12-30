#!/bin/bash
# TEMPORARY (removed before merge): before / after / mutation numbers for the
# fork GC probe on a real engine. usage: bash forksafe-evidence.sh <engine> <url>
engine="$1"; url="$2"; rounds="${3:-200}"
set -u
git fetch --no-tags --depth=1 origin v3 >/dev/null 2>&1
rm -rf /tmp/fs && mkdir -p /tmp/fs/base /tmp/fs/head /tmp/fs/noop /tmp/fs/norecord
git archive FETCH_HEAD lib | tar -x -C /tmp/fs/base
for v in head noop norecord; do cp -r lib /tmp/fs/$v/; done
sed -i 's/Tina4::InheritedSockets.leave!(@inherited_sockets)/nil/' \
  /tmp/fs/noop/lib/tina4/drivers/firebird_driver.rb /tmp/fs/noop/lib/tina4/drivers/mssql_driver.rb
sed -i 's/^      yield$/      yield\n      return []/' /tmp/fs/norecord/lib/tina4/inherited_sockets.rb
grep -c "leave!(@inherited_sockets)" /tmp/fs/noop/lib/tina4/drivers/*.rb
grep -n "return \[\]" /tmp/fs/norecord/lib/tina4/inherited_sockets.rb
for v in base head noop norecord; do
  for pool in 0 default; do
    for run in 1 2; do
      start=$(date +%s)
      out=$(timeout 300 bundle exec ruby spec/support/fork_gc_probe.rb /tmp/fs/$v/lib "$url" $pool $rounds $engine 2>/tmp/fs/err.txt)
      code=$?
      echo "FORKSAFE engine=$engine lib=$v pool=$pool run=$run exit=$code secs=$(( $(date +%s) - start )) $(printf '%s' "$out" | tail -1)"
      [ $code -ne 0 ] && tail -c 600 /tmp/fs/err.txt | grep -v "^$" | tail -5
    done
  done
done
exit 0
