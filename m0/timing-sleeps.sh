#!/bin/bash
cd /home/dru/projects/mainframe/nvim-mvs3270
. lib/session.sh
export MVS_USER=HERC01
: "${MVS_PASS:?set MVS_PASS to the TSO password}"
ts() { date +%s.%N; }
d() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.2fs", b-a}'; }
t0=$(ts)
session_start
t1=$(ts); echo "spawn+connect        $(d $t0 $t1)"
act Clear; sleep 1; act 'String("HERC01")'; act Enter; sleep 2; act 'String("$MVS_PASS")'; act Enter; sleep 3
t2=$(ts); echo "userid+password      $(d $t1 $t2)"
for i in 1 2 3 4; do scrn | grep -q "TSO Applications" && break; act Enter; sleep 2; done
t3=$(ts); echo "welcome/fortune/menu $(d $t2 $t3)"
act 'PF(3)'; sleep 2
t4=$(ts); echo "menu -> READY        $(d $t3 $t4)"
echo "  ==> logon total    $(d $t0 $t4)"
mvs_ready
t5=$(ts); echo "ready()              $(d $t4 $t5)"
act 'String("LISTC LEVEL('"'"'HERC01'"'"')")'; act Enter; sleep 2.5
t6=$(ts); echo "LISTC + wait         $(d $t5 $t6)"
t7=$(ts); act Attn; sleep 1; act Clear; sleep 1.2; act 'String("LOGOFF")'; act Enter; sleep 3
t8=$(ts); echo "LOGOFF               $(d $t7 $t8)"
session_stop
t9=$(ts); echo "teardown             $(d $t8 $t9)"
echo "  ==> whole op       $(d $t0 $t9)"
