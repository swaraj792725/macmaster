import Foundation

/// What a connected computer is doing right now, with the part MacMaster's jobs add kept apart.
struct OffloadUsage: Equatable {
    var cores = 1.0, busy = 0.0, jobCores = 0.0             // in cores
    var memory = 0.0, memoryUsed = 0.0, jobMemory = 0.0     // in GB
    var jobs = 0, paused = false

    var own: Double { max(0, busy - jobCores) }
    var spare: Double { max(0, cores * OffloadGuard.share - busy) }

    init() {}
    init?(_ d: [String: String]) {
        func v(_ k: String) -> Double? { d[k].flatMap(Double.init).flatMap { $0.isFinite ? max(0, $0) : nil } }
        guard let c = v("cores"), c >= 1, let b = v("busy"), let m = v("mem"), let f = v("free") else { return nil }
        cores = c; busy = min(b, c); jobCores = min(v("jobcpu") ?? 0, busy)
        memory = m / 1_048_576; memoryUsed = max(0, m - f) / 1_048_576; jobMemory = min((v("jobmem") ?? 0) / 1_048_576, memoryUsed)
        jobs = Int(v("jobs") ?? 0); paused = d["paused"] == "1"
    }

    /// Reads only. Memory counts what a process has for itself, so shared parts aren't added up twice.
    static let script = #"""
    P() { grep -lz '^MM_OFFLOAD_JOB=' /proc/[0-9]*/environ 2>/dev/null | cut -d/ -f3; }
    W() { for f in "$HOME"/.macmaster/jobs/*/pid; do [ -f "$f" ] && cat "$f"; done; }
    c() { awk '/^cpu /{t=0; for(k=2;k<=9;k++)t+=$k; print t, t-$5-$6; exit}' /proc/stat; }
    u() { for p in $(P) $(W); do cat /proc/$p/stat 2>/dev/null; done | awk '{sub(/^.*\) /,""); u+=$12+$13+$14+$15} END{print u+0}'; }
    set -- $(c) $(u); sleep 1; set -- $1 $2 $3 $(c) $(u)
    n=$(grep -c '^cpu[0-9]' /proc/stat); echo "cores=$n"
    awk -v a=$1 -v b=$2 -v c=$3 -v d=$4 -v e=$5 -v f=$6 -v n=$n 'BEGIN{t=d-a; if(t<1)t=1; print "busy=" (e-b)/t*n; print "jobcpu=" (f-c)/t*n}'
    awk '/^MemTotal/{print "mem=" $2} /^MemAvailable/{print "free=" $2}' /proc/meminfo
    for p in $(P); do cat /proc/$p/statm 2>/dev/null; done | awk -v k=$(($(getconf PAGESIZE)/1024)) '{m+=($2-$3)*k} END{print "jobmem=" m+0}'
    r=0; for f in "$HOME"/.macmaster/jobs/*/pid; do [ -f "$f" ] && kill -0 "$(cat "$f")" 2>/dev/null && r=$((r+1)); done; echo "jobs=$r"
    cat "$HOME"/.macmaster/jobs/*/guard.state 2>/dev/null | grep -q 'on=0$' && echo paused=1

    """#
}
