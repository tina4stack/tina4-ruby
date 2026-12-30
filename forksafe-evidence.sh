#!/bin/bash
# TEMPORARY (removed before merge): the fork GC probe on a real engine, for
# origin/v3, this branch and variants. A probe still running after 120s is
# diagnosed (wchan, syscall, descriptors, gdb backtrace) and killed.
# usage: bash forksafe-evidence.sh <engine> <url> <variants...>
engine="$1"; url="$2"; shift 2
rounds=200
git fetch --no-tags --depth=1 origin v3 >/dev/null 2>&1
rm -rf /tmp/fs && mkdir -p /tmp/fs
python3 - $(printf "%s\n" "$@" | cut -d: -f1 | sort -u) <<'PY'
import os, shutil, subprocess, sys
NULL = "IO.for_fd(fd, autoclose: false).reopen(IO::NULL)"
SINKS = {
    "inet": "(s = Socket.new(:INET, :STREAM); IO.for_fd(fd, autoclose: false).reopen(s); s.close)",
    "pair": "(a, b = UNIXSocket.pair; b.close; IO.for_fd(fd, autoclose: false).reopen(a); a.close)",
}
for v in sys.argv[1:]:
    dst = f"/tmp/fs/{v}"
    os.makedirs(dst)
    if v == "base":
        subprocess.run(f"git archive FETCH_HEAD lib | tar -x -C {dst}", shell=True, check=True)
        continue
    shutil.copytree("lib", f"{dst}/lib")
    sock = f"{dst}/lib/tina4/inherited_sockets.rb"
    s = open(sock).read()
    if v in SINKS:
        assert NULL in s; s = s.replace(NULL, SINKS[v])
    if v == "norecord":
        s = s.replace("      yield\n      return [] if before.nil?", "      yield\n      return []", 1)
        assert "      yield\n      return []\n" in s
    open(sock, "w").write(s)
    fb = f"{dst}/lib/tina4/drivers/firebird_driver.rb"
    if v == "nodrop":
        t = open(fb).read(); assert "        drop_leaked_cursors\n        raise\n" in t
        open(fb, "w").write(t.replace("        drop_leaked_cursors\n        raise\n", "        raise\n", 1))
    if v == "dropflush":
        t = open(fb).read(); assert "        drop_leaked_cursors\n        raise\n" in t
        open(fb, "w").write(t.replace("        drop_leaked_cursors\n        raise\n",
            "        drop_leaked_cursors\n        (@connection.query(\"SELECT 1 FROM RDB$DATABASE\") rescue nil)\n        raise\n", 1))
    if v == "noop":
        for d in ("firebird_driver.rb", "mssql_driver.rb"):
            p = f"{dst}/lib/tina4/drivers/{d}"; t = open(p).read()
            assert "Tina4::InheritedSockets.leave!(@inherited_sockets)" in t
            open(p, "w").write(t.replace("Tina4::InheritedSockets.leave!(@inherited_sockets)", "nil"))
    print("variant", v, "ready")
PY
for spec in "$@"; do
  # a spec is variant[:leaks[:exit|exit!]]
  IFS=: read -r v leaks how <<< "$spec"
  leaks=${leaks:-5}; how=${how:-exit}
  for pool in ${POOLS:-0 default}; do
    start=$(date +%s)
    setsid bundle exec ruby spec/support/fork_gc_probe.rb /tmp/fs/$v/lib "$url" $pool $rounds $engine $leaks $how \
      > /tmp/fs/out.txt 2> /tmp/fs/err.txt &
    pid=$!
    for _ in $(seq 1 120); do kill -0 $pid 2>/dev/null || break; sleep 1; done
    if kill -0 $pid 2>/dev/null; then
      echo "FORKSAFE engine=$engine lib=$v leaks=$leaks child=$how pool=$pool HUNG after 120s; the session's processes:"
      for p in $(pgrep -s $pid); do
        echo "--- pid $p ppid $(ps -o ppid= -p $p | tr -d ' ') wchan=$(cat /proc/$p/wchan 2>/dev/null)"
        for t in /proc/$p/task/*; do echo "    task ${t##*/} syscall: $(cat $t/syscall 2>/dev/null)"; done
        ls -l /proc/$p/fd 2>/dev/null | awk 'NR>1 {print "    fd", $9, $10, $11}'
        sudo gdb -batch -ex "thread apply all bt 25" -p $p 2>/dev/null | grep -E "^#|^Thread" | head -60
      done
      kill -9 -- -$pid 2>/dev/null
      wait $pid 2>/dev/null
      sed -n '1,3p' /tmp/fs/out.txt
      continue
    fi
    wait $pid; code=$?
    echo "FORKSAFE engine=$engine lib=$v leaks=$leaks child=$how pool=$pool exit=$code secs=$(( $(date +%s) - start )) $(tail -1 /tmp/fs/out.txt)"
    [ $code -ne 0 ] && tail -5 /tmp/fs/err.txt
  done
done
exit 0
