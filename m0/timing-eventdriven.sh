#!/bin/bash
cd /home/dru/projects/mainframe/nvim-mvs3270
. lib/session.sh
export MVS_USER=HERC01
: "${MVS_PASS:?set MVS_PASS to the TSO password}"
ts() { date +%s%N; }
ms() { echo $(( ($2 - $1) / 1000000 ))ms; }
# event-driven wait: poll the screen every 50ms
w() { local pat="$1" lim=${2:-100} i=0; while [ $i -lt $lim ]; do scrn | grep -qE "$pat" && return 0; sleep 0.05; i=$((i+1)); done; return 1; }

t0=$(ts); session_start; w "." 
t1=$(ts); echo "spawn+connect        $(ms $t0 $t1)"
act Clear; w "IKJ56700A|Logon"
t2=$(ts); echo "clear->logon panel   $(ms $t1 $t2)"
act 'String("HERC01")'; act Enter; w "PASSWORD"
t3=$(ts); echo "userid->password     $(ms $t2 $t3)"
act 'String("$MVS_PASS")'; act Enter
i=0; while [ $i -lt 40 ]; do scrn | grep -q "TSO Applications" && break; act Enter; sleep 0.3; i=$((i+1)); done
t4=$(ts); echo "password->menu       $(ms $t3 $t4)"
act 'PF(3)'; w "READY"
t5=$(ts); echo "menu->READY          $(ms $t4 $t5)"
echo "  ==> logon          $(ms $t0 $t5)"
act Clear; sleep 0.3; act Enter; w "READY"
t6=$(ts); echo "ready()              $(ms $t5 $t6)"
act 'String("LISTC LEVEL('"'"'HERC01'"'"')")'; act Enter; w "READY|\*\*\*"
t7=$(ts); echo "LISTC                $(ms $t6 $t7)"
act Attn; act Clear; sleep 0.3; act 'String("LOGOFF")'; act Enter; w "ENTER USERID|Hercules"
t8=$(ts); echo "LOGOFF               $(ms $t7 $t8)"
echo "  ==> total          $(ms $t0 $t8)"
session_stop
