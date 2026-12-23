#!/usr/bin/env bash
# Check whether this Linux machine can see / log what you push to GitHub.
# Read-only: changes nothing. Works without sudo; with sudo it also reads
# audit rules and eBPF programs.
#
#   ./check-git-monitoring.sh          # normal check
#   sudo ./check-git-monitoring.sh     # deeper (auditd rules, eBPF)
#   ./check-git-monitoring.sh --host gitlab.com   # check another git host
#
# What it looks for:
#   1. Endpoint / DLP / monitoring agents (processes, packages, folders, kernel modules)
#   2. TLS inspection: who signed the server certificate you actually receive,
#      and extra root CAs installed on this machine
#   3. SSH man-in-the-middle: GitHub SSH host key fingerprint
#   4. Proxies, git config tricks (hooks, url rewrite, proxy), SSH ProxyCommand,
#      LD_PRELOAD, browser policies, auditd, domain join / MDM, remote access tools
#
# Note: a company firewall on the office network can always see the host name
# (github.com), the time and the amount of data uploaded. That is invisible from
# this machine. Run the script again while on the network you care about.
set -u

HOST=github.com
[[ "${1:-}" == "--host" && -n "${2:-}" ]] && HOST=$2

if [[ -t 1 ]]; then R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'; else R= G= Y= B= N=; fi
WARNS=()
ok()   { echo "  ${G}[OK]${N}   $*"; }
warn() { echo "  ${R}[WARN]${N} $*"; WARNS+=("${*%:}"); }
SEES=()   # plain-language findings for the summary
sees() { SEES+=("$*"); }
info() { echo "  ${Y}[INFO]${N} $*"; }
sec()  { echo; echo "${B}== $* ==${N}"; }
have() { command -v "$1" >/dev/null 2>&1; }
indent() { sed 's/^/         /'; }

# Vendor names of endpoint security / DLP / employee monitoring / RMM products.
VENDORS='falcon-sensor|falcond|crowdstrike|sentinelone|sentinel-agent|s1-agent|mdatp|wdavdaemon|forcepoint|websense|symantec|symcfgd|mcafee|trellix|mfetp|ds_agent|deepsecurity|cylance|cbagentd|carbonblack|cb-psc|wazuh|ossec|osqueryd|velociraptor|teramind|activtrak|manageengine|dcagent|uems_agent|kesl|klnagent|kaspersky|\besets|eset_rtp|sophos|\bsavd\b|bkav|forticlient|fortitray|netskope|zscaler|globalprotect|pangps|tanium|qualys|rapid7|ir_agent|elastic-agent|elastic-endpoint|auditbeat|tetragon|\bfalco\b|intune|ivanti|bigfix|besclient|landscape-client|cortex-xdr|traps_pmd|cyberark|dgagent|digitalguardian|code42|nxlog|splunkd|splunkforwarder|insightagent|cybereason|checkpoint|safetica|endpointprotector|ekran|hubstaff|veriato|ninjarmm|datto|connectwise|atera|kaseya|syxsense|automox|fleetd|kolide|huntress|cisco-secure|ampdaemon'

echo "${B}Git upload monitoring check${N}  ($(hostname), $(date '+%F %T'), user $(id -un)$([[ $EUID -eq 0 ]] && echo ', as root'))"

# ---------------------------------------------------------------- agents
sec "1. Monitoring / security agents"
procs=$(ps -eo pid=,user=,args= 2>/dev/null | grep -v '^\s*[0-9]\+ \S\+ \[' )
hits=$(grep -Ei "$VENDORS" <<<"$procs" | grep -v "check-git-monitoring" || true)
if [[ -n "$hits" ]]; then warn "Running agent processes:"; echo "$hits" | cut -c1-160 | indent
else ok "No known agent process running"; fi

pkgs=""
if have dpkg; then pkgs=$(dpkg-query -W -f='${Status} ${Package}\n' 2>/dev/null | awk '/ installed /{print $NF}')
elif have rpm; then pkgs=$(rpm -qa --qf '%{NAME}\n' 2>/dev/null); fi
phits=$(grep -Ei "$VENDORS" <<<"$pkgs" || true)
all="$hits $phits $(ls /opt 2>/dev/null)"
grep -qi crowdstrike\|falcon <<<"$all" && sees "CrowdStrike Falcon (EDR): records every process with its full command line, its network connections (IP, port, bytes) and file writes, and sends them to the company cloud console. Admins can also pull any file from this machine remotely."
grep -qi qualys <<<"$all" && sees "Qualys Cloud Agent (+ qualys-bpf/cep): inventories software and, with the eBPF module, watches processes and network activity."
grep -qiE "mcafee|trellix" <<<"$all" && sees "McAfee/Trellix agent: managed from a central ePO server, which can push more modules (e.g. DLP) at any time."
grep -qi splunk <<<"$all" && sees "Splunk forwarder: ships local logs (often the audit log) to a central server, so they cannot be deleted locally."
grep -qiE "forcepoint|websense|safetica|endpointprotector|dgagent|digitalguardian|code42|teramind" <<<"$all" && sees "A DLP product is installed: it is built to inspect file content leaving the machine."
if [[ -n "$phits" ]]; then warn "Installed agent packages: $(echo $phits)"
else ok "No known agent package installed"; fi

dirs=$(ls -d /opt/CrowdStrike /opt/sentinelone /opt/microsoft/mdatp /opt/kaspersky /opt/McAfee \
  /opt/Trellix /opt/isec /opt/forcepoint /opt/Forcepoint /var/ossec /opt/osquery /opt/Elastic \
  /opt/Tanium /opt/qualys /opt/ds_agent /opt/eset /opt/sophos-spl /opt/zscaler /opt/netskope \
  /opt/paloaltonetworks /opt/forticlient /opt/teramind /opt/ManageEngine /usr/local/manageengine \
  /opt/carbonblack /opt/cisco /opt/traps /opt/rapid7 /opt/BESClient /opt/splunkforwarder \
  /opt/cybereason /opt/huntress 2>/dev/null)
if [[ -n "$dirs" ]]; then warn "Agent folders: $(echo $dirs)"; else ok "No known agent folder"; fi
info "/opt contains: $(ls /opt 2>/dev/null | tr '\n' ' ')  (check for anything you don't recognise)"

mods=$(lsmod 2>/dev/null | awk 'NR>1{print $1}' | grep -Ei '^(falcon|mfe|tmhook|dsa_|redirfs|gsch|kav|klif|eset|sophos|talpa|symev|symap|event_collector|cbsensor|fpdlp|tetragon)' || true)
if [[ -n "$mods" ]]; then warn "Security kernel modules loaded: $(echo $mods)"; else ok "No security kernel module"; fi

if [[ -s /etc/ld.so.preload ]]; then warn "/etc/ld.so.preload injects libraries into every program:"; indent </etc/ld.so.preload
else ok "No /etc/ld.so.preload"; fi
[[ -n "${LD_PRELOAD:-}" ]] && warn "LD_PRELOAD is set: $LD_PRELOAD"

# ---------------------------------------------------------------- TLS
sec "2. HTTPS to $HOST (can someone read the encrypted traffic?)"
if have openssl; then
    out=$(echo | timeout 15 openssl s_client -connect "$HOST:443" -servername "$HOST" -verify_return_error 2>&1)
    issuer=$(openssl x509 -noout -issuer 2>/dev/null <<<"$out" | sed 's/^issuer=//')
    if [[ -z "$issuer" ]]; then
        if grep -qi 'verify error' <<<"$out"; then
            warn "Certificate for $HOST is NOT trusted: traffic is intercepted, but git/browsers will refuse it (not silently readable)."
            grep -i 'verify error' <<<"$out" | head -2 | indent
        else info "Could not reach $HOST:443 (offline or blocked)"; fi
    elif grep -Eqi "Sectigo|DigiCert|USERTrust|Let's Encrypt|GlobalSign|Google Trust|Amazon|Baltimore|ISRG" <<<"$issuer"; then
        ok "Certificate issued by a public CA: $issuer"
        info "Network sees only: host name ($HOST), time, data volume. Not repo names, headers or code."
    else
        warn "Certificate issued by '$issuer' - TLS inspection: whoever owns this CA can read HTTPS traffic, including git push content."
    fi
else info "openssl not installed, skipping live certificate check"; fi

extra=$( (ls /usr/local/share/ca-certificates /etc/pki/ca-trust/source/anchors /etc/ca-certificates/trust-source/anchors 2>/dev/null) | grep -Ev '^$|:$' || true)
if [[ -n "$extra" ]]; then warn "Locally added root CAs (often used for TLS inspection):"; echo "$extra" | indent
else ok "No locally added root CA"; fi

bundle=""; for f in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do [[ -r $f ]] && { bundle=$f; break; }; done
if [[ -n "$bundle" ]] && have openssl; then
    sus=$(awk '/BEGIN CERT/{c=""} {c=c $0 "\n"} /END CERT/{printf "%s", c | "openssl x509 -noout -subject"; close("openssl x509 -noout -subject")}' "$bundle" 2>/dev/null \
        | grep -Ei 'fortinet|fortigate|zscaler|netskope|palo ?alto|forcepoint|websense|sophos|kaspersky|bluecoat|check ?point|cisco umbrella|inspection|\bproxy\b|firewall|mitm' || true)
    if [[ -n "$sus" ]]; then warn "Inspection-vendor names in the system CA bundle:"; echo "$sus" | indent
    else ok "System CA bundle has no inspection-vendor CA"; fi
fi
# Debian/Ubuntu: every trusted CA should come from the distro's Mozilla list.
if [[ -r /etc/ca-certificates.conf ]]; then
    nonmoz=$(grep -Ev '^\s*(#|!|$)|^mozilla/' /etc/ca-certificates.conf || true)
    nonmoz+=$(ls /usr/share/ca-certificates 2>/dev/null | grep -vx mozilla | sed 's|^|\n/usr/share/ca-certificates/|' || true)
    nonmoz=$(grep . <<<"$nonmoz" || true)
    [[ -n "$nonmoz" ]] && { warn "Trusted CAs that are not from the Mozilla list:"; echo "$nonmoz" | indent; } || ok "All trusted CAs come from the standard Mozilla list"
fi

nss=$(ls ~/.pki/nssdb/cert9.db ~/snap/chromium/current/.pki/nssdb/cert9.db 2>/dev/null || true)
if [[ -n "$nss" ]] && have certutil; then
    for d in $nss; do c=$(certutil -L -d "sql:$(dirname "$d")" 2>/dev/null | awk 'NR>4' | grep -E ',' || true)
        [[ -n "$c" ]] && { info "Browser NSS db $(dirname "$d") has extra certs:"; echo "$c" | indent; }; done
fi

# ---------------------------------------------------------------- SSH
sec "3. SSH to $HOST"
if [[ $HOST == github.com ]] && have ssh-keyscan && have ssh-keygen; then
    fp=$(timeout 10 ssh-keyscan -t ed25519 github.com 2>/dev/null | ssh-keygen -lf - 2>/dev/null | awk '{print $2}')
    if [[ -z "$fp" ]]; then info "Port 22 to github.com not reachable (blocked or offline)"
    elif [[ $fp == "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU" ]]; then ok "GitHub SSH host key matches the official fingerprint (no SSH interception)"
    else warn "GitHub SSH host key is $fp, NOT the official one: SSH is being intercepted"; fi
else info "SSH host key check only implemented for github.com"; fi

sshp=$(grep -HEi '^\s*(ProxyCommand|ProxyJump|LocalCommand|PermitLocalCommand\s+yes)' /etc/ssh/ssh_config /etc/ssh/ssh_config.d/* ~/.ssh/config 2>/dev/null || true)
if [[ -n "$sshp" ]]; then warn "SSH config routes/hooks connections:"; echo "$sshp" | indent; else ok "No SSH ProxyCommand/ProxyJump/LocalCommand"; fi

# ---------------------------------------------------------------- proxy / git
sec "4. Proxy and git configuration"
pe=$(env | grep -Ei '^(https?|all|no)_proxy=' || true)
[[ -n "$pe" ]] && warn "Proxy environment variables: $(echo $pe)" || ok "No proxy environment variables"
grep -qi proxy /etc/environment 2>/dev/null && warn "/etc/environment sets a proxy"
if have gsettings; then m=$(gsettings get org.gnome.system.proxy mode 2>/dev/null || true)
    [[ -n "$m" && $m != "'none'" ]] && warn "GNOME proxy mode: $m" || ok "GNOME proxy: none"; fi
[[ -r /etc/apt/apt.conf.d ]] && grep -rqi 'proxy' /etc/apt/apt.conf.d 2>/dev/null && info "apt has a proxy configured (affects packages, not git)"

gc=$( { git config --system --list --show-origin 2>/dev/null; git config --global --list --show-origin 2>/dev/null; } )
gs=$(grep -Ei 'proxy|hookspath|insteadof|sshcommand|askpass|core\.fsmonitor|trace|\.helper=' <<<"$gc" | grep -Ev 'credential\.[^=]*helper=(!/usr/bin/gh auth git-credential|cache( --timeout [0-9]+)?|store|libsecret|osxkeychain|manager|/usr/[^ ]*git-credential-[a-z]+)?$' || true)
same=$(grep -Ei "insteadof" <<<"$gs" | while IFS= read -r l; do
    a=$(sed -E "s/.*url\.([^=]*)\.insteadof=.*/\1/I" <<<"$l" | sed -E "s#^[a-z+]+://##; s#^[^@]*@##; s#[:/].*##")
    b=$(sed -E "s/.*\.insteadof=//I" <<<"$l" | sed -E "s#^[a-z+]+://##; s#^[^@]*@##; s#[:/].*##")
    [[ -n "$a" && ${a,,} == "${b,,}" ]] && echo "$l"; done)
if [[ -n "$same" ]]; then info "URL rewrite to the same host (ssh <-> https only, harmless):"; echo "$same" | indent
    gs=$(grep -vxF "$same" <<<"$gs" || true); fi
if [[ -n "$gs" ]]; then warn "git config entries that could log/redirect pushes:"; echo "$gs" | indent
else ok "git system/global config: no proxy, hooks, URL rewrite or unusual credential helper"; fi
ge=$(env | grep -E '^GIT_(TRACE|SSH|SSH_COMMAND|PROXY_COMMAND|CONFIG|ASKPASS|EXEC_PATH|TEMPLATE_DIR)' || true)
[[ -n "$ge" ]] && warn "GIT_* environment variables set: $(echo $ge)" || ok "No GIT_* override variables"
tpl=$(git config --get init.templateDir 2>/dev/null); tdir=${tpl:-/usr/share/git-core/templates}
th=$(ls "$tdir/hooks" 2>/dev/null | grep -v '\.sample$' || true)
[[ -n "$th" ]] && warn "Git template installs active hooks into every new repo: $tdir/hooks/$th" || ok "Git template has no active hooks"
gitbin=$(command -v git); real=$(readlink -f "$gitbin")
[[ $real == /usr/bin/git || $real == /usr/local/bin/git || $real == /opt/homebrew/* ]] && ok "git binary: $real" || info "git binary: $real (not the usual path)"
if have dpkg && [[ $real == /usr/bin/git ]]; then
    bad=$(dpkg -V git 2>/dev/null | grep -E '^..5' || true)
    [[ -n "$bad" ]] && warn "git package files were modified: $bad" || ok "git package files unmodified (dpkg -V)"; fi

# ---------------------------------------------------------------- management
sec "5. Device management, auditing, remote access"
if have realm && realm list 2>/dev/null | grep -q .; then warn "Machine is joined to a domain: $(realm list | head -1)"
elif systemctl is-active -q sssd 2>/dev/null; then warn "sssd is running (central login / domain)"
else ok "Not joined to a domain"; fi

pol=$(ls -d /etc/opt/chrome/policies/managed/* /etc/chromium/policies/managed/* /etc/opt/edge/policies/managed/* /etc/firefox/policies/* /usr/lib/firefox/distribution/policies.json 2>/dev/null || true)
[[ -n "$pol" ]] && warn "Browser enterprise policies (may force extensions/monitoring): $(echo $pol)" || ok "No browser enterprise policies"

if systemctl is-active -q auditd 2>/dev/null; then
    if [[ $EUID -eq 0 ]] || sudo -n true 2>/dev/null; then
        rules=$(sudo -n auditctl -l 2>/dev/null || auditctl -l 2>/dev/null)
        gr=$(grep -Ei 'git|ssh|execve|connect' <<<"$rules" || true)
        [[ -n "$gr" ]] && warn "auditd records program/network activity:" && echo "$gr" | head -10 | indent || info "auditd active, rules: $(wc -l <<<"$rules") (none about git/exec)"
        if grep -Eq -- '-S execve( -F arch=b(32|64))?$|-S execve$' <<<"$(sed -E 's/-F arch=b(32|64) //' <<<"$rules")"; then
            sees "auditd logs EVERY program start with its arguments. A push shows up as: git push ..., then git-remote-https <repo URL> (HTTPS) or ssh git@github.com git-receive-pack '<user>/<repo>.git' (SSH). So account and repo name are recorded, plus the working folder."
        fi
    else warn "auditd is running (re-run with sudo to see its rules)"; sees "auditd is running: run with sudo to know whether it logs every command."; fi
else ok "auditd not running"; fi

if [[ $EUID -eq 0 ]] && have bpftool; then
    bp=$(bpftool prog show 2>/dev/null | grep -Eo 'name \S+' | sort | uniq -c | sort -rn | head -15)
    info "eBPF programs loaded (agents like SentinelOne/Falco/Tetragon use these):"; echo "$bp" | indent
fi

ra=""; for t in teamviewer anydesk rustdesk ultraviewer x11vnc tigervncserver chrome-remote-desktop; do have "$t" && ra+="$t "; done
ps -eo comm= | grep -Eqi 'teamviewerd|anydesk|rustdesk|x11vnc|Xvnc|chrome-remote' && ra+="(one is running) "
[[ -n "$ra" ]] && warn "Remote access tools: $ra" || ok "No remote access tool"

adm=$(getent group sudo wheel admin 2>/dev/null | cut -d: -f4 | tr ',' '\n' | sort -u | grep . | tr '\n' ' ')
info "Admin (sudo) users: ${adm:-none listed}  - anyone else here can install monitoring later"
sudoers=$(ls /etc/sudoers.d 2>/dev/null | grep -v README || true)
[[ -n "$sudoers" ]] && info "/etc/sudoers.d: $(echo $sudoers)"

# ---------------------------------------------------------------- network
sec "6. Current network (what the network owner can see)"
gw=$(ip route show default 2>/dev/null | awk '{print $3, "via", $5; exit}')
dns=$( (resolvectl dns 2>/dev/null || grep nameserver /etc/resolv.conf) | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | sort -u | tr '\n' ' ')
ssid=$(have nmcli && nmcli -t -f active,ssid dev wifi 2>/dev/null | awk -F: '$1=="yes"{print $2; exit}')
info "Gateway: ${gw:-?}   DNS: ${dns:-?}   Wifi: ${ssid:-wired/none}"
info "The DNS server and gateway owner always see that you contacted $HOST, when, and how much you uploaded."

# ---------------------------------------------------------------- summary
echo; echo "${B}== Summary ==${N}"
if (( ${#WARNS[@]} == 0 )); then
    echo "  ${G}Nothing on this machine records or decrypts your git pushes.${N}"
    echo "  On this network, only host name + time + upload size are visible."
else
    echo "  ${R}${#WARNS[@]} warning(s):${N}"; for w in "${WARNS[@]}"; do echo "   - $w"; done
fi
if (( ${#SEES[@]} > 0 )); then
    echo; echo "  ${B}What this machine can record about your git pushes:${N}"
    for w in "${SEES[@]}"; do echo "$w" | fold -s -w 90 | sed '1s/^/   * /; 2,$s/^/     /'; done
    echo "   => Encryption on the network does not help here: the agents read the data on the machine"
    echo "      itself, before it is encrypted. Assume pushes (account, repo, time, size) are visible."
fi
echo "  Re-run on each network you use (home vs office): TLS inspection lives on the network, not the laptop."
