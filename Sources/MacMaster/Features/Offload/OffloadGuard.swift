import Foundation

/// Keeps a job on what the other computer has left over.
///
/// Priority alone isn't enough there: Linux first splits the CPU evenly between groups (services and containers in one, people signed in
/// with ssh in another) and only then looks at priority. So a small script beside each job measures every second what everything else uses,
/// keeps a fifth of the CPU clear, moves the job onto that many cores, pauses it when nothing is spare, and gives up if that lasts.
enum OffloadGuard {
    static let share = 0.8                                  // the most that all work together may reach while a job runs

    /// How many cores a job may use right now, and why none if it may not start.
    static func room(_ d: [String: String], name: String) -> (cores: Double, why: String?) {
        let n = Double(d["cores"] ?? "") ?? 1, total = Double(d["mem"] ?? "") ?? 0
        let spare = n * share - (Double(d["busy"] ?? "") ?? n)
        if spare < min(0.6, n * 0.4) { return (0, "\(name) is busy") }
        if let f = Double(d["free"] ?? ""), f < max(1_500_000, total * 0.25) { return (0, "\(name) is low on memory") }
        if let f = Double(d["disk"] ?? ""), f < 5_000_000 { return (0, "\(name) is low on disk space") }
        if (Int(d["jobs"] ?? "") ?? 0) >= 2 { return (0, "\(name) already has two jobs") }
        return (spare, nil)
    }

    static func explain(_ why: String, name: String) -> String {
        switch why {
        case "memory": "\(name) needed its memory"
        case "disk": "\(name) ran low on disk space"
        case "busy": "\(name) got busy with its own work"
        default: "\(name) stopped the job"
        }
    }

    /// Prints how many cores are in use, measured over a moment.
    static let measure = """
    s() { awk '/^cpu /{t=0; for(k=2;k<=9;k++)t+=$k; print t, t-$5-$6; exit}' /proc/stat; }
    set -- $(s); sleep 0.7; set -- $1 $2 $(s)
    echo "busy=$(awk -v a=$1 -v b=$2 -v c=$3 -v d=$4 -v n="$(grep -c '^cpu[0-9]' /proc/stat)" 'BEGIN{print (c>a)?(d-b)/(c-a)*n:n}')"

    """

    /// `sh guard.sh <job>`. Every process of the job carries MM_OFFLOAD_JOB, so helpers that detach are found too.
    static let script = #"""
    id=$1; J="$HOME/.macmaster/jobs/$id"; pid=$(cat "$J/pid"); n=$(grep -c '^cpu[0-9]' /proc/stat); most=${MM_GUARD_WAIT:-90}
    pids() { grep -lzx "MM_OFFLOAD_JOB=$id" /proc/[0-9]*/environ 2>/dev/null | cut -d/ -f3; }
    sig() { s=$1; set -- $(pids); [ $# -gt 0 ] && kill -$s "$@" 2>/dev/null; }
    cpu() { awk '/^cpu /{t=0; for(k=2;k<=9;k++)t+=$k; print t, t-$5-$6; exit}' /proc/stat; }
    used() { for p in $pid $(pids); do cat /proc/$p/stat 2>/dev/null; done | awk '{sub(/^.*\) /,""); u+=$12+$13+$14+$15} END{print u+0}'; }
    give() { echo "$1" > "$J/moved"; sig KILL; sleep 0.1; sig KILL; }
    trap 'sig CONT; exit' TERM INT HUP
    set -- $(cpu) $(used); t=$1; b=$2; u=$3; o=-1; k=0; on=1; off=0; none=0; i=0
    while [ ! -f "$J/exit" ] && [ ! -f "$J/moved" ] && kill -0 $pid 2>/dev/null; do
      [ $on != 0 ] && { sig CONT; sleep $on; }
      [ $off != 0 ] && { sig STOP; sleep $off; }
      set -- $(cpu) $(used)
      io=$(sed -n 's/^some avg10=\([0-9.]*\).*/\1/p' /proc/pressure/io 2>/dev/null)
      r=$(awk -v n=$n -v dt=$(($1-t)) -v db=$(($2-b)) -v du=$(($3-u)) -v o=$o -v io=${io:-0} 'BEGIN{
        if (dt<1) dt=1; if (du<0) du=0
        x=(db-du)/dt*n; if (x<0) x=0; o=(x>o)?x:0.6*o+0.4*x
        s=n*0.8-o; k=int(s); if (k<1) k=1; if (n>1 && k>n-1) k=n-1
        f=(s>1)?1:s; if (io>25) f*=0.5; f=int(f*10)/10; if (f<0.2) f=0
        printf "%.2f %d %.1f %.1f", o, k, f, 1-f }')
      t=$1; b=$2; u=$3; set -- $r; o=$1; on=$3; off=$4
      [ "$on" = 1.0 ] && off=0; [ "$off" = 1.0 ] && on=0
      if [ "$2" != "$k" ]; then k=$2; for p in $(pids); do taskset -acp $((n-k))-$((n-1)) $p >/dev/null 2>&1; done; fi
      [ -d "$J" ] && echo "others=$o cores=$k on=$on" > "$J/guard.state"
      if [ $on = 0 ]; then none=$((none+1)); else none=0; fi
      [ $none -ge $most ] && give busy
      awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{m=t*0.12; if (m<700000) m=700000; exit !(a<m)}' /proc/meminfo && give memory
      i=$((i+1)); [ $((i%10)) = 0 ] && [ "$(df -Pk "$HOME" | awk 'NR==2{print $4}')" -lt 3000000 ] && give disk
    done
    sleep 0.3; sig KILL
    """#
}
