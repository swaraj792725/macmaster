#!/bin/zsh
# Tests sending jobs against a real Linux in a throwaway container (no network, removed at the end).
# Needs Docker running and an image that is already here: MM_TEST_IMAGE (default python:3.12-slim). Downloads nothing.
set -u
cd "$(dirname "$0")/.."
T=$(mktemp -d); T=${T:A}; C=mm-offload-test-$$; IMG=${MM_TEST_IMAGE:-python:3.12-slim}
trap 'docker rm -f $C >/dev/null 2>&1; rm -rf $T' EXIT
F=Sources/MacMaster/Features/Offload
swiftc -O -swift-version 5 -sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk -target arm64-apple-macos14 \
  $F/{OffloadCore,OffloadRemote,OffloadRunner,OffloadCLI,OffloadClaude,OffloadGuard,OffloadUsage}.swift Sources/MacMaster/Core/System/Shell.swift scripts/offload-selftest/main.swift -o $T/mm || exit 1
$T/mm --rules || exit 1
docker image inspect $IMG >/dev/null 2>&1 || { echo "SKIPPED the Linux part: no Docker or no $IMG"; exit 0; }
docker run -d --rm --network none --name $C --pull never $IMG sleep 3000 >/dev/null || exit 1

# Stand-ins: ssh that enters the container, and npm/node inside it
cat > $T/ssh <<S
#!/bin/zsh
[ -f $T/offline ] && exit 255
while [ "\$1" != "--" ]; do shift; done; shift 2
exec docker exec -i $C /bin/sh -c "\$*"
S
chmod +x $T/ssh
docker exec -i $C sh -c 'mkdir -p /root/.local/bin; cat > /root/.local/bin/npm; printf "#!/bin/sh\necho v24.0.0\n" > /root/.local/bin/node; chmod +x /root/.local/bin/*' <<'S'
#!/bin/sh
[ "$1" = --version ] && { echo 11; exit; }
[ "$1" = ci ] && { mkdir -p node_modules/dep; echo 1 > node_modules/dep/i; echo ci >> $HOME/installs; exit; }
[ -f node_modules/dep/i ] || { echo "no packages"; exit 9; }
case "${2:-$1}" in
build) echo "building in $PWD/src"; echo "warn" >&2; mkdir -p dist; echo "root=$PWD" > dist/new.json; echo edited >> src/a.txt; echo mine >> src/b.txt; sleep ${SLOW:-1}; cat src/.slow 2>/dev/null && sleep 30; echo ok;;
test) echo "1 failed"; exit 3;;
esac
S
# The "real" npm on this Mac
mkdir -p $T/real $T/shims; printf '#!/bin/sh\necho "LOCAL npm $*"; exit 0\n' > $T/real/npm; chmod +x $T/real/npm
ln -s $T/mm $T/shims/npm
export MM_OFFLOAD_DIR=$T/store MM_OFFLOAD_SHIMS=$T/shims MM_OFFLOAD_SSH=$T/ssh PATH=$T/shims:$T/real:/usr/bin:/bin:${PATH}
P=$T/proj; mkdir -p $P/src $P/dist $T/store; cd $P; git init -q
echo '{"scripts":{"build":"next build","test":"vitest run"}}' > package.json; echo '{}' > package-lock.json
printf 'dist/\nnode_modules/\n.env*\n' > .gitignore; echo a > src/a.txt; echo b > src/b.txt; echo stale > dist/old.js; echo KEY=1 > x.pem; git add package.json
conf() { echo "{\"enabled\":true,\"when\":\"always\",\"allProjects\":false,\"hosts\":[{\"alias\":\"box\",\"name\":\"Box\",\"enabled\":true,\"cores\":1,\"memoryGB\":1,\"system\":\"\",\"tools\":{}}],\"projects\":[{\"path\":\"$P\",\"allowed\":${1:-true}${2:-}}]}" > $T/store/config.json; }
bad=0; ok() { if eval "$2"; then echo "  PASS   $1"; else echo "  FAIL   $1"; bad=1; fi; }
conf
touch .env; npm run build > $T/o 2>&1; ok ".env not decided: stays on the Mac" 'grep -q "LOCAL npm" $T/o'
rm .env
( sleep 0.1; true ); npm run build > $T/o 2> $T/e; code=$?
cat $T/o $T/e | sed 's/^/    /'
ok "exit code 0" '[ $code = 0 ]'
ok "ran there, not here" '! grep -q LOCAL $T/o && grep -q ok $T/o'
ok "stdout and stderr stay apart" '! grep -q warn $T/o && grep -q warn $T/e'
ok "output names the folder on this Mac" 'grep -qx "building in $P/src" $T/o'
ok "build result is here, with this Mac's paths" 'grep -qx "root=$P" dist/new.json'
ok "old output put aside, not deleted" '[ ! -f dist/old.js ] && ls $T/store/aside/*/replaced/dist/old.js >/dev/null'
ok "source changed by the job came back" 'grep -q edited src/a.txt'
ok "no node_modules brought to the Mac" '[ ! -e node_modules ]'
ok "nothing left in the server's jobs folder" '[ -z "$(docker exec $C sh -c "ls /root/.macmaster/jobs 2>/dev/null")" ]'
npm run build >/dev/null 2>&1; ok "packages installed once for two builds" '[ "$(docker exec $C cat /root/installs | wc -l | tr -d " ")" = 1 ]'
( npm run build > $T/o 2>&1 & ); perl -e 'select(undef,undef,undef,0.1)'; until grep -q building $T/o; do perl -e 'select(undef,undef,undef,0.05)'; done; echo "my edit" > src/b.txt
until grep -q '"ended"' $T/store/jobs/$(ls -t $T/store/jobs | head -1); do perl -e 'select(undef,undef,undef,0.2)'; done
ok "a file edited meanwhile is kept, the other version put aside" '[ "$(cat src/b.txt)" = "my edit" ] && grep -q "changed here" $T/o && ls $T/store/aside/*/incoming/src/b.txt >/dev/null'
npm test > $T/o 2>&1; code=$?; ok "unproven command fails there, passes here: exit 0" '[ $code = 0 ] && grep -q "1 failed" $T/o && grep -q "LOCAL npm test" $T/o'
npm test > $T/o 2>&1; ok "and stays here from then on" '! grep -q "Running on Box" $T/o'
$T/mm run npm test > $T/o 2>&1; code=$?; ok "mm run gives the real exit code (3)" '[ $code = 3 ]'
echo slow > src/.slow; npm run build > $T/o 2>&1 & pid=$!; until grep -q building $T/o; do perl -e 'select(undef,undef,undef,0.05)'; done
touch $T/offline; docker exec $C true; perl -e 'select(undef,undef,undef,1)'; rm $T/offline
$T/mm jobs | sed 's/^/    /' | head -3; ok "mm jobs shows it running" '$T/mm jobs | head -1 | grep -q "running on Box"'
kill -TERM $pid; wait $pid; code=$?; perl -e 'select(undef,undef,undef,1.5)'
ok "stopping it here stops it there (exit $code)" '[ $code = 143 ] && [ -z "$(docker exec $C sh -c "cat /proc/[0-9]*/cmdline 2>/dev/null | tr \"\\0\" \" \" | grep -o \"job[.]sh\"")" ]'
rm src/.slow; touch $T/offline; npm run build > $T/o 2>&1; code=$?; rm $T/offline; rm -rf $T/store/offline; ok "server unreachable: runs here" '[ $code = 0 ] && grep -q "LOCAL npm run build" $T/o'
conf false; npm run build > $T/o 2>&1; ok "project not allowed: stays here, silently" '[ "$(cat $T/o)" = "LOCAL npm run build" ]'
conf; npm run build > $T/o 2>&1; ok "a command known to be quick stays here" '[ "$(cat $T/o)" = "LOCAL npm run build" ]'
rm -rf $T/store/history
conf true ',"sendEnv":false'; echo S=1 > .env; docker exec $C sh -c 'sed -i "s/^build) /build) ls -A; /" /root/.local/bin/npm'; npm run build > $T/o 2>&1
ok "secrets never sent (.env, x.pem)" 'grep -q package.json $T/o && ! grep -qE "^\.env|x\.pem" $T/o'
# The guard, against other work in the container
$T/mm --guard | docker exec -i $C sh -c 'cat > /root/guard.sh'
cat > $T/g.sh <<'G'
n=$(grep -c '^cpu[0-9]' /proc/stat); J=$HOME/.macmaster/jobs/job-1; rm -rf $J; mkdir -p $J
MM_OFFLOAD_JOB=job-1 setsid sh -c 'i=0; while [ $i -lt '$n' ]; do sh -c "while :; do :; done" & i=$((i+1)); done; setsid sh -c "while :; do :; done" & wait' & echo $! > $J/pid
MM_GUARD_WAIT=4 setsid sh $HOME/guard.sh job-1 & g=$!
sleep 4; a=$(awk '/^cpu /{print $2+$3+$4+$7+$8+$9, $5+$6}' /proc/stat); sleep 4; b=$(awk '/^cpu /{print $2+$3+$4+$7+$8+$9, $5+$6}' /proc/stat)
echo "$a $b" | awk '{d=$3-$1; i=$4-$2; printf "total=%d\n", d*100/(d+i)}'; cat $J/guard.state
i=0; o=; while [ $i -lt $n ]; do sh -c 'while :; do :; done' & o="$o $!"; i=$((i+1)); done
sleep 9; cat $J/moved; wait $g; kill $o; echo "left=$(grep -lzx MM_OFFLOAD_JOB=job-1 /proc/[0-9]*/environ 2>/dev/null | wc -l)"
G
docker exec -i $C sh < $T/g.sh > $T/g 2>/dev/null; sed 's/^/    /' $T/g
ok "a job that wants every core leaves a fifth clear" '[ "$(sed -n "s/total=//p" $T/g)" -le 88 ] && [ "$(sed -n "s/total=//p" $T/g)" -ge 30 ]'
ok "when other work needs the CPU the job is given back" 'grep -qx busy $T/g'
ok "nothing of it left running, detached helpers included" 'grep -qx left=0 $T/g'
cd /; [ $bad = 0 ] && echo "ALL PASSED" || { echo "SOME FAILED"; exit 1; }
