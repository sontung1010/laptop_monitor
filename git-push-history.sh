#!/usr/bin/env bash
# Show what you have pushed from this machine, using the same local records a
# security team would look at. Read-only: changes nothing.
#
#   sudo ./git-push-history.sh                  # all sources (the audit log needs sudo)
#   ./git-push-history.sh                       # git repos + shell history only
#   sudo ./git-push-history.sh --summary        # only a short list: folder -> repo, count, last push
#   sudo ./git-push-history.sh --days 30        # only the last 30 days (default 90)
#   sudo ./git-push-history.sh --dir ~/work     # where to look for repos (default: your home)
#   sudo ./git-push-history.sh --files          # list every file of every push
#   sudo ./git-push-history.sh --all            # audit log: also clone / fetch / pull
#   sudo ./git-push-history.sh --github         # also ask GitHub (needs `gh auth login`)
#   sudo ./git-push-history.sh | tee ~/push-history.txt
#
# Sources:
#   1. auditd log (/var/log/audit): every program start with its arguments, when
#      a rule like "-a always,exit -S execve" is active. Usually also forwarded
#      to the company SIEM (Splunk), so it is what they can search.
#   2. git reflog of each repo: "update by push" entries -> which commits and
#      files went to which remote. Kept 90 days by git; missing for pushes to a
#      bare URL instead of a named remote.
#   3. shell history (bash/zsh): commands you typed.
#   4. GitHub Events API for your account (--github): last 90 days / 300 events.
# Not readable locally: CrowdStrike / Qualys / McAfee telemetry (kept in their cloud).
set -u

DAYS=90; DIRS=(); FILES=0; SUMMARY=0; ALL=0; GITHUB=0; AUDIT_DIR=/var/log/audit
while (( $# )); do
    case $1 in
        --days) DAYS=$2; shift ;;
        --dir) DIRS+=("$2"); shift ;;
        --files) FILES=1 ;;
        --all) ALL=1 ;;
        --github) GITHUB=1 ;;
        --summary) SUMMARY=1 ;;
        --audit-dir) AUDIT_DIR=$2; shift ;;
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "unknown option: $1"; exit 2 ;;
    esac; shift
done

if [[ -t 1 ]]; then R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[1m'; D=$'\e[2m'; N=$'\e[0m'; else R= G= Y= B= D= N=; fi
sec()  { echo; echo "${B}== $* ==${N}"; }
info() { echo "  ${Y}[INFO]${N} $*"; }
flag() { echo "  ${R}[!]${N} $*"; FLAGS+=("$*"); }
FLAGS=()
have() { command -v "$1" >/dev/null 2>&1; }

TUSER=${SUDO_USER:-$(id -un)}
THOME=$(getent passwd "$TUSER" | cut -d: -f6); THOME=${THOME:-$HOME}
as_user() { if [[ $EUID -eq 0 && $TUSER != root ]]; then sudo -u "$TUSER" -H "$@"; else "$@"; fi; }
(( ${#DIRS[@]} )) || DIRS=("$THOME")
CUTOFF=$(date -d "-$DAYS days" '+%F %T')
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
SECRET_RE='(^|/)(\.env(\.[^/]*)?|id_(rsa|dsa|ecdsa|ed25519)|[^/]*\.(pem|key|p12|pfx|jks|keystore|kdbx|ovpn)|credentials(\.json)?|[^/]*secrets?\.(ya?ml|json|toml)|\.npmrc|\.pypirc|\.netrc|\.git-credentials|service[-_]account[^/]*\.json)$'

(( SUMMARY )) && exec 3>&1 >/dev/null   # details hidden, table printed at the end
echo "${B}Git push history${N} for user $TUSER on $(hostname), last $DAYS days (since $CUTOFF)"

# ======================================================== 1. audit log
sec "1. Audit log ($AUDIT_DIR) - what the security team can search"
mapfile -t LOGS < <(ls "$AUDIT_DIR"/audit.log* 2>/dev/null)
if [[ ${#LOGS[@]} -eq 0 ]]; then
    info "No audit log found (auditd not installed)."
elif [[ ! -r ${LOGS[0]} ]]; then
    info "Audit log not readable: run with sudo to see this part."
else
    python3 -I - "$DAYS" "$ALL" "$TMP/audit-repos" "$TMP/pushes" "${LOGS[@]}" <<'PY'
import sys, os, re, gzip, time, pwd
days, show_all, repo_out, push_out, files = int(sys.argv[1]), sys.argv[2] == '1', sys.argv[3], sys.argv[4], sys.argv[5:]
cut = time.time() - days * 86400
head = re.compile(r'^type=(\w+) msg=audit\((\d+)\.(\d+):(\d+)\): ?(.*)$')
kv = re.compile(r'(\w+)=("[^"]*"|\S+)')
def unq(v): return v[1:-1] if len(v) >= 2 and v[0] == '"' and v[-1] == '"' else v
def dec(v):  # EXECVE args / cwd: quoted text, or hex when it has spaces etc.
    if len(v) >= 2 and v[0] == '"' and v[-1] == '"': return v[1:-1]
    if v == '(null)': return ''
    if re.fullmatch(r'(?:[0-9A-F]{2})+', v):
        try: return bytes.fromhex(v).decode('utf-8', 'replace').replace('\x00', ' ')
        except ValueError: pass
    return v
def user(uid):
    try: return pwd.getpwuid(int(uid)).pw_name
    except (KeyError, ValueError): return uid
ev, oldest, newest = {}, None, None
for f in sorted(files, key=lambda p: os.path.getmtime(p)):
    op = gzip.open if f.endswith('.gz') else open
    try: fh = op(f, 'rt', errors='replace')
    except OSError: continue
    with fh:
        for line in fh:
            m = head.match(line.split('\x1d')[0].rstrip('\n'))
            if not m: continue
            t, sec_, ms, ser, rest = m.groups()
            ts = int(sec_)
            oldest = ts if oldest is None or ts < oldest else oldest
            newest = ts if newest is None or ts > newest else newest
            if ts < cut: continue
            key = (sec_, ms, ser)
            if t == 'SYSCALL':
                d = {k: unq(v) for k, v in kv.findall(rest)}
                exe = os.path.basename(d.get('exe', ''))
                if d.get('syscall') not in ('59', 'execve', '322', 'execveat'): continue
                if not (exe.startswith('git') or exe == 'ssh'): continue
                ev[key] = dict(ts=ts, exe=exe, pid=d.get('pid'), ppid=d.get('ppid'),
                               auid=d.get('auid'), uid=d.get('uid'), ok=d.get('success'), args=[], cwd='')
            elif key in ev and t == 'EXECVE':
                d = dict(kv.findall(rest))
                n = int(d.get('argc', '0') or 0)
                ev[key]['args'] = [dec(d.get('a%d' % i, '')) for i in range(n)]
            elif key in ev and t == 'CWD':
                ev[key]['cwd'] = dec(dict(kv.findall(rest)).get('cwd', ''))
if oldest:
    f = lambda x: time.strftime('%F %T', time.localtime(x))
    print('  [INFO] Audit log on this machine covers %s -> %s (older entries were rotated away locally,' % (f(oldest), f(newest)))
    print('         but may still exist on the central log server).')
evs = sorted(ev.values(), key=lambda e: e['ts'])
def sub(args):
    i = 1
    while i < len(args):
        a = args[i]
        if a in ('-C', '-c', '--git-dir', '--work-tree', '--namespace'): i += 2; continue
        if a.startswith('-'): i += 1; continue
        return a
    return ''
def mask(u): return re.sub(r'(https?://)([^/@]+)@', lambda m: m.group(1) + m.group(2).split(':')[0] + ':***@', u)
gits = [e for e in evs if e['exe'] == 'git']
for e in gits: e['sub'] = sub(e['args']); e['targets'] = []
def parent(e):
    best = None
    for g in gits:
        if g['pid'] == e['ppid'] and g['ts'] <= e['ts'] and (best is None or g['ts'] >= best['ts']): best = g
    return best
orphans = []
for e in evs:
    a = e['args']
    if e['exe'].startswith('git-remote-http') or (e['exe'] == 'git' and len(a) > 2 and a[1].startswith('remote-http')):
        tgt = mask(a[-1]); kind = None
    elif e['exe'] == 'ssh' and any('git-receive-pack' in x or 'git-upload-pack' in x for x in a):
        host = next((x for x in a[1:] if '@' in x or '.' in x and not x.startswith('-')), '?')
        cmd = next(x for x in a if 'git-receive-pack' in x or 'git-upload-pack' in x)
        tgt = 'ssh %s %s' % (host, cmd); kind = 'push' if 'receive-pack' in cmd else 'fetch'
    else: continue
    p = parent(e)
    if p is not None:
        if tgt not in p['targets']: p['targets'].append(tgt)
    elif kind == 'push': orphans.append(dict(e, sub='push', targets=[tgt]))
NET = {'push', 'clone', 'fetch', 'pull', 'ls-remote', 'submodule'}
rows = [g for g in gits if g['sub'] == 'push' or (show_all and g['sub'] in NET)] + orphans
rows.sort(key=lambda e: e['ts'])
if not rows:
    print('  No git push recorded in the audit log for this period.')
    print('  (If the rules do not log every execve, git is simply not recorded here.)')
repos = set()
for e in rows:
    who = user(e['auid'] if e['auid'] not in ('4294967295', '-1', 'unset', '') else e['uid'])
    status = '' if e['ok'] in ('yes', '') else '  (exec failed)'
    print('  %s  %-8s %-5s %s%s' % (time.strftime('%F %T', time.localtime(e['ts'])), who, e['sub'], e['cwd'] or '?', status))
    print('      $ %s' % ' '.join(mask(x) for x in e['args']))
    for t in e['targets']: print('      -> %s' % t)
    if e['cwd']: repos.add(e['cwd'])
print('  %d push command(s) found.' % sum(1 for e in rows if e['sub'] == 'push'))
with open(repo_out, 'w') as fh: fh.write('\n'.join(sorted(repos)))
with open(push_out, 'a') as fh:
    for e in rows:
        if e['sub'] != 'push': continue
        a = e['args']; i = a.index('push') + 1 if 'push' in a else len(a)
        rest = [x for x in a[i:] if not x.startswith('-')]
        dest = ' | '.join(e['targets']) or 'remote:' + (rest[0] if rest else '')
        fh.write('%s\t%s\t%s\taudit\n' % (time.strftime('%F %T', time.localtime(e['ts'])), e['cwd'] or '?', dest))
PY
fi

# ======================================================== 2. repos
sec "2. Pushes recorded by git in each repo (commits and files sent)"
{
    for d in "${DIRS[@]}"; do
        find "$d" \( -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /snap -o -path /tmp -o -path /var/lib/docker -o -path /var/lib/containerd -o -path /opt/containerd -o -path /var/lib/snapd -o -name node_modules -o -name .cache -o -name snap -o -name .local -o -name build -o -name .venv \) -prune -o \
            -name .git -print 2>/dev/null | sed 's#/\.git$##'
    done
    [[ -s $TMP/audit-repos ]] && while IFS= read -r c; do
        [[ -d $c ]] && git -c safe.directory='*' -C "$c" rev-parse --show-toplevel 2>/dev/null; done <"$TMP/audit-repos"
} | sort -u >"$TMP/repos"
info "Repos scanned: $(wc -l <"$TMP/repos") (in ${DIRS[*]}$([[ -s $TMP/audit-repos ]] && echo ' + folders from the audit log'))"

total=0
while IFS= read -r repo; do
    [[ -n $repo ]] || continue
    g() { git -c safe.directory='*' -C "$repo" "$@"; }
    out=""
    while IFS= read -r ref; do
        rname=${ref#refs/remotes/}; remote=${rname%%/*}
        url=$(g remote get-url --push "$remote" 2>/dev/null | sed -E 's#(https?://)([^/@:]+):[^/@]+@#\1\2:***@#')
        mapfile -t ent < <(g log -g --date=format-local:'%F %T' --format='%H%x09%gd%x09%gs' "$ref" -- 2>/dev/null)
        for i in "${!ent[@]}"; do
            IFS=$'\t' read -r new gd msg <<<"${ent[$i]}"
            [[ $msg == "update by push" ]] || continue
            when=${gd#*@\{}; when=${when%\}}
            [[ "$when" < "$CUTOFF" ]] && continue
            old=""; (( i + 1 < ${#ent[@]} )) && old=${ent[$((i+1))]%%$'\t'*}
            if [[ -n $old ]]; then
                logr=("$old..$new"); range="${old:0:9}..${new:0:9}"; n=$(g rev-list --count "$range" 2>/dev/null || echo ?)
                g merge-base --is-ancestor "$old" "$new" 2>/dev/null || range="$range ${R}(force push)${N}"
                files=$(g diff --name-status "$old" "$new" 2>/dev/null)
                stat=$(g diff --shortstat "$old" "$new" 2>/dev/null)
            else
                others=$(g for-each-ref --format='%(refname)' "refs/remotes/$remote" | grep -vx "$ref")
                n=$(g rev-list --count "$new" --not $others 2>/dev/null || echo ?)
                range="new branch at ${new:0:9}"; logr=("$new" --not $others)
                files=$(g log --format= --name-status "$new" --not $others 2>/dev/null | sort -u -k2)
                stat="(first push of this branch; counted: commits not on other $remote branches today)"
            fi
            nf=$(grep -c . <<<"$files")
            out+="    $when  $rname  $range  ${n} commit(s), ${nf} file(s) ${D}${stat}${N}"$'\n'
            out+=$(g log --format='      %h %ad %s' --date=format:'%F' -n 5 "${logr[@]}" 2>/dev/null)$'\n'
            [[ $n =~ ^[0-9]+$ ]] && (( n > 5 )) && out+="      ... and $((n-5)) more commit(s)"$'\n'
            if (( FILES )); then out+=$(sed 's/^/        /' <<<"$files")$'\n'
            elif (( nf > 0 )); then
                out+=$(head -12 <<<"$files" | sed 's/^/        /')$'\n'
                (( nf > 12 )) && out+="        ... $((nf-12)) more file(s) (use --files)"$'\n'
            fi
            sec_files=$(awk '{print $NF}' <<<"$files" | grep -Ei "$SECRET_RE" | grep -Evi '\.(example|sample|template|dist|tmpl)$' || true)
            [[ -n $sec_files ]] && { out+="      ${R}[!] secret-like files pushed: $(echo $sec_files)${N}"$'\n'; FLAGS+=("$repo -> $url: secret-like files $(echo $sec_files)"); }
            total=$((total+1)); printf '%s\t%s\t%s\tgit\n' "$when" "$repo" "$url" >>"$TMP/pushes"
        done
    done < <(g for-each-ref --format='%(refname)' refs/remotes 2>/dev/null | grep -v '/HEAD$')
    [[ -z $out ]] && continue
    echo; echo "  ${B}$repo${N}"
    g remote -v | awk '$3=="(push)"{print "    remote " $1 ": " $2}' | sed -E 's#(https?://)([^/@:]+):[^/@]+@#\1\2:***@#'
    hosts=$(g remote -v | awk '{print $2}' | sed -E 's#^[a-z+]+://##; s#^[^@]*@##; s#[:/].*##' | sort -u)
    if (( $(grep -c . <<<"$hosts") > 1 )); then
        flag "$repo has remotes on several hosts ($(echo $hosts)): same code may have gone to two places"
    fi
    printf '%s' "$out"
done <"$TMP/repos"
(( total == 0 )) && info "No 'update by push' entry in any repo for this period."

# ======================================================== 3. shell history
sec "3. Shell history (commands you typed)"
CUT_EPOCH=$(date -d "$CUTOFF" +%s)
hist=$(
    [[ -r $THOME/.bash_history ]] && awk -v c="$CUT_EPOCH" '/^#[0-9]+$/{t=substr($0,2); next} /git( .*)? push|git-receive-pack|gh repo (create|sync)/{ if (t && t >= c) printf "%s  %s\n", strftime("%F %T", t), $0; else if (!t) printf "%-19s  %s\n", "(no time)", $0; t="" }' "$THOME/.bash_history"
    [[ -r $THOME/.zsh_history ]] && awk -F';' -v c="$CUT_EPOCH" '/git( .*)? push|gh repo (create|sync)/{ split($1,a,":"); t=a[2]+0; if (t && t < c) next; printf "%s  %s\n", (t ? strftime("%F %T", t) : "(no time)          "), substr($0, index($0,";")+1) }' "$THOME/.zsh_history"
)
if [[ -n $hist ]]; then echo "$hist" | tail -40 | sed 's/^/  /'; (( $(wc -l <<<"$hist") > 40 )) && info "showing last 40 of $(wc -l <<<"$hist")"
else info "No git push in shell history (or history has no such lines)."; fi
info "Pushes from VS Code / IDEs do not appear here; they do appear in the audit log."

# ======================================================== 4. GitHub
if (( GITHUB )); then
    sec "4. GitHub: push events of your account (from GitHub itself)"
    if ! have gh; then info "gh not installed"
    elif ! login=$(as_user gh api user --jq .login 2>/dev/null); then info "gh is not logged in for $TUSER"
    else
        info "Account: $login (GitHub keeps 90 days / 300 events)"
        as_user gh api "users/$login/events?per_page=100" --paginate \
            --jq '.[] | select(.type=="PushEvent" or .type=="CreateEvent") | [(.created_at|fromdateiso8601|strflocaltime("%F %T")), .type, .repo.name, (.payload.ref // .payload.ref_type // ""), ((.payload.head // "")[0:9])] | @tsv' 2>/dev/null \
            | sort | tee >(awk -F'\t' '$2=="PushEvent"{printf "%s\t(GitHub account %s)\tgithub.com/%s\tgithub\n", $1, L, $3}' L="$login" >>"$TMP/pushes") \
            | awk -F'\t' '{printf "  %s  %-11s %-40s %s %s\n", $1, $2, $3, $4, $5}'
        sleep 0.2
    fi
fi

# ======================================================== 5. what leaves the machine
sec "5. Where these records go"
if [[ -r /etc/audit/auditd.conf ]]; then
    info "auditd keeps: $(grep -E '^\s*(max_log_file|num_logs|max_log_file_action)\s*=' /etc/audit/auditd.conf | tr -s ' ' | tr '\n' ' ')"
fi
sp=/opt/splunkforwarder/etc
if [[ -d $sp ]]; then
    mon=$(cat "$sp"/system/local/inputs.conf "$sp"/apps/*/local/inputs.conf "$sp"/apps/*/default/inputs.conf 2>/dev/null | grep -E '^\[(monitor|journald|script)://' | sort -u)
    if [[ -n $mon ]]; then info "Splunk forwards these to the company server:"; echo "$mon" | sed 's/^/         /'
    else info "Splunk forwarder present; its config is not readable (run with sudo)"; fi
fi
[[ -d /opt/CrowdStrike ]] && info "CrowdStrike Falcon: process + network telemetry goes to the CrowdStrike cloud; not readable on this machine."
[[ -d /usr/local/qualys || -d /opt/qualys ]] && info "Qualys: telemetry goes to the Qualys cloud; not readable on this machine."

# ======================================================== summary
if (( SUMMARY )); then
    exec 1>&3
    echo "${B}Pushes from $(hostname), user $TUSER, since $CUTOFF${N}  (source: a=audit log, g=git reflog, h=GitHub)"
    touch "$TMP/pushes"
    python3 -I - "$TMP/pushes" <<'PY'
import sys, re, subprocess, os
def git(d, *a):
    try: return subprocess.run(['git', '-c', 'safe.directory=*', '-C', d] + list(a), capture_output=True, text=True, timeout=10).stdout.strip()
    except Exception: return ''
def norm(u):
    u = u.strip()
    m = re.match(r"ssh (?:\S+@)?(\S+) git-(?:receive|upload)-pack '?/?([^']*)'?", u)
    if m: u = m.group(1) + '/' + m.group(2)
    u = re.sub(r'^[a-z+]+://', '', u); u = re.sub(r'^[^/@]+@', '', u)
    u = re.sub(r'^([^/:]+):(?!\d)', r'\1/', u)
    return re.sub(r'\.git/?$', '', u)
g = {}
for line in open(sys.argv[1]):
    p = line.rstrip('\n').split('\t')
    if len(p) < 4: continue
    when, folder, dest, src = p
    if folder.startswith('/') and os.path.isdir(folder):
        folder = git(folder, 'rev-parse', '--show-toplevel') or folder
    if dest.startswith('remote:'):
        r = dest[7:] or 'origin'
        dest = git(folder, 'remote', 'get-url', '--push', r) if os.path.isdir(folder) and '/' not in r and ':' not in r else r
        dest = dest or '? (remote %s)' % r
    for d in dest.split(' | '):
        k = (folder, norm(d))
        e = g.setdefault(k, dict(n={}, last='', first='9'))
        e['n'][src] = e['n'].get(src, 0) + 1
        e['last'] = max(e['last'], when); e['first'] = min(e['first'], when)
if not g:
    print('  No push found in any source.'); sys.exit()
hosts = {}
for (f, d) in g: hosts.setdefault(f, set()).add(d.split('/')[0])
w = max(len(f) for f, _ in g); w2 = max(len(d) for _, d in g)
print('  %-*s  %-*s  %-7s %s' % (w, 'FOLDER ON THIS MACHINE', w2, 'PUSHED TO', 'PUSHES', 'FIRST -> LAST'))
for (f, d), e in sorted(g.items(), key=lambda x: x[1]['last'], reverse=True):
    cnt = ' '.join('%s%d' % (s[0], n) for s, n in sorted(e['n'].items()))
    mark = '  [!] several hosts' if len(hosts.get(f, ())) > 1 else ''
    print('  %-*s  %-*s  %-7s %s -> %s%s' % (w, f, w2, d, cnt, e['first'][:10], e['last'][:10], mark))
PY
    (( ${#FLAGS[@]} )) && { echo "  ${R}Flags:${N}"; printf '   - %s\n' "${FLAGS[@]}"; }
    exit 0
fi
echo; echo "${B}== Summary ==${N}"
if (( ${#FLAGS[@]} )); then echo "  ${R}Things a reviewer would likely ask about:${N}"; printf '   - %s\n' "${FLAGS[@]}"
else echo "  ${G}No pushed secret-like file and no repo with remotes on several hosts.${N}"; fi
echo "  Check yourself: any push of company code (repos from the company Bitbucket/GitLab, or"
echo "  folders under work projects) to a personal GitHub account is what policies usually forbid."
