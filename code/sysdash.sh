#!/usr/bin/env bash
# =============================================================================
# sysdash.sh - Tableau de bord système (monitoring, logs, audit)
#
# Usage : ./sysdash.sh [options]   (voir --help)
#
# Codes de retour :
#   0 succès | 1 erreur générale | 2 usage invalide | 3 fichier introuvable /
#   illisible | 4 système non supporté (/proc absent) | 130 interruption (Ctrl+C)
# =============================================================================

set -u                      # variable non définie = erreur (pas de set -e : grep renvoie 1 si "aucun résultat")
set -o pipefail

VERSION="1.0"
EXIT_OK=0; EXIT_ERR=1; EXIT_USAGE=2; EXIT_NOFILE=3; EXIT_NOPROC=4

# ----------------------------- Paramètres par défaut -------------------------
REFRESH=2          # secondes entre deux rafraîchissements du moniteur
TOP=10             # nombre de processus affichés
SORT_KEY=cpu       # cpu | mem | pid
ITER=0             # nombre d'itérations du moniteur (0 = infini)
MODE=""            # monitor | logs | audit | "" (=menu)
ACCESS_LOG=""      # journal d'accès web (nginx/apache)
AUTH_LOG=""        # journal d'authentification

TMPDIR_SD=""       # répertoire temporaire (nettoyé par le trap)

# ----------------------------- Couleurs (si terminal) ------------------------
if [[ -t 1 ]]; then
  RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; BLU=$'\033[34m'
  BLD=$'\033[1m'; RST=$'\033[0m'
else
  RED=""; GRN=""; YEL=""; BLU=""; BLD=""; RST=""
fi

# ----------------------------- Utilitaires -----------------------------------
err()  { printf '%sErreur:%s %s\n' "$RED" "$RST" "$*" >&2; }
warn() { printf '%sAttention:%s %s\n' "$YEL" "$RST" "$*" >&2; }
title(){ printf '\n%s== %s ==%s\n' "$BLD$BLU" "$*" "$RST"; }

# Nettoyage : appelé à la sortie normale ET sur signal (trap)
cleanup() {
  local code=$?
  [[ -t 1 ]] && tput cnorm 2>/dev/null          # ré-affiche le curseur
  [[ -n "$TMPDIR_SD" && -d "$TMPDIR_SD" ]] && rm -rf -- "$TMPDIR_SD"
  exit "$code"
}
on_signal() { printf '\n%sInterruption : sortie propre.%s\n' "$YEL" "$RST"; exit 130; }
trap cleanup EXIT
trap on_signal INT TERM HUP

usage() {
  cat <<EOF
${BLD}sysdash.sh${RST} v$VERSION - tableau de bord système

Usage : $0 [options]

Sans option, affiche un menu interactif en boucle.

Options :
  -h, --help          Affiche cette aide et quitte
  -m, --monitor       Lance directement le moniteur système
  -l, --logs          Lance directement l'analyse de logs
  -a, --audit         Lance directement l'audit de permissions
  -r, --refresh N     Intervalle de rafraîchissement en secondes (défaut: $REFRESH)
  -s, --sort KEY      Tri des processus : cpu | mem | pid (défaut: $SORT_KEY)
  -t, --top N         Nombre de processus affichés (défaut: $TOP)
  -n, --count N       Nombre de rafraîchissements puis quitter (0 = infini)
      --access FILE   Journal d'accès web (défaut: auto-détection /var/log)
      --auth FILE     Journal d'authentification (défaut: auto-détection)
      --sample        Génère des journaux factices pour la démonstration

Touches dans le moniteur : c = tri CPU, m = tri mémoire, p = tri PID, q = retour

Codes de retour : 0 ok, 1 erreur, 2 usage, 3 fichier introuvable, 4 pas de /proc
EOF
}

is_posint() { [[ ${1:-} =~ ^[0-9]+$ ]]; }

# =============================================================================
# MODULE 2 : MONITEUR SYSTÈME (lecture directe de /proc)
# =============================================================================

# Lit la ligne agrégée "cpu" de /proc/stat -> total et idle (en ticks)
# Champs : user nice system idle iowait irq softirq steal ...
cpu_times() {
  local _c user nice system idle iowait irq softirq steal
  read -r _c user nice system idle iowait irq softirq steal _ < /proc/stat
  CPU_TOTAL=$(( user + nice + system + idle + iowait + irq + softirq + steal ))
  CPU_IDLE=$(( idle + iowait ))
}

# Instantané des processus : "pid ticks rss_ko état nom"
# /proc/<pid>/stat : "pid (comm) état ppid ... utime(14) stime(15) ... rss(24)"
# Le nom (comm) peut contenir des espaces/parenthèses -> on coupe sur la
# DERNIÈRE ")" ; après elle, le champ 0 = état, 11 = utime, 12 = stime, 21 = rss.
snapshot() {
  local f line pid comm rest a page_kb
  page_kb=$(( $(getconf PAGESIZE 2>/dev/null || echo 4096) / 1024 ))
  for f in /proc/[0-9]*/stat; do
    { line=$(<"$f"); } 2>/dev/null || continue     # le processus a pu disparaître
    pid=${line%% *}
    comm=${line#*(}; comm=${comm%)*}; comm=${comm// /_}
    rest=${line##*) }
    read -ra a <<<"$rest"
    echo "$pid $(( ${a[11]:-0} + ${a[12]:-0} )) $(( ${a[21]:-0} * page_kb )) ${a[0]:-?} $comm"
  done
}

meminfo_val() { awk -v k="$1:" '$1==k {print $2}' /proc/meminfo; }   # valeur en ko

bar() {  # bar POURCENTAGE : barre de 30 caractères
  local pct=${1%.*} w=30 filled i out=""
  (( pct > 100 )) && pct=100
  filled=$(( pct * w / 100 ))
  for (( i=0; i<w; i++ )); do (( i < filled )) && out+="#" || out+="."; done
  printf '[%s] %3d%%' "$out" "$pct"
}

monitor() {
  [[ -r /proc/stat ]] || { err "/proc/stat illisible"; return $EXIT_NOPROC; }
  local key sort_key=$SORT_KEY count=0 ncpu memtot dtotal didle cpu_pct
  local ptotal pidle mt ma st sf mu su swp_pct mem_pct l1 l5 l15 run tot
  ncpu=$(grep -c '^processor' /proc/cpuinfo)
  memtot=$(meminfo_val MemTotal)

  cpu_times; ptotal=$CPU_TOTAL; pidle=$CPU_IDLE
  snapshot > "$TMPDIR_SD/prev"
  [[ -t 1 ]] && tput civis 2>/dev/null          # cache le curseur

  while true; do
    # Attente interruptible : une touche réveille immédiatement la boucle
    read -rsn1 -t "$REFRESH" key; local rc=$?
    if (( rc == 0 )); then
      case $key in
        q|Q) break ;;
        c|C) sort_key=cpu ;;
        m|M) sort_key=mem ;;
        p|P) sort_key=pid ;;
      esac
    elif (( rc <= 128 )); then sleep "$REFRESH"    # stdin fermé (pas de terminal) : simple attente
    fi

    # --- CPU : différence entre deux lectures de /proc/stat ---
    cpu_times
    dtotal=$(( CPU_TOTAL - ptotal )); didle=$(( CPU_IDLE - pidle ))
    (( dtotal > 0 )) && cpu_pct=$(( 100 * (dtotal - didle) / dtotal )) || cpu_pct=0
    ptotal=$CPU_TOTAL; pidle=$CPU_IDLE

    # --- Mémoire / swap (/proc/meminfo) ---
    mt=$(meminfo_val MemTotal); ma=$(meminfo_val MemAvailable)
    st=$(meminfo_val SwapTotal); sf=$(meminfo_val SwapFree)
    mu=$(( mt - ma )); su=$(( st - sf ))
    mem_pct=$(( mt > 0 ? 100 * mu / mt : 0 ))
    swp_pct=$(( st > 0 ? 100 * su / st : 0 ))

    # --- Charge moyenne (/proc/loadavg) : "1min 5min 15min run/total lastpid" ---
    read -r l1 l5 l15 run _ < /proc/loadavg
    tot=${run#*/}; run=${run%/*}

    # --- Processus : états + CPU% par delta de ticks ---
    snapshot > "$TMPDIR_SD/cur"
    local states
    states=$(awk '{c[$4]++} END{for(s in c) printf "%s=%d ", s, c[s]}' "$TMPDIR_SD/cur")

    [[ -t 1 ]] && printf '\033[H\033[2J'
    printf '%ssysdash - moniteur%s  %s  (tri: %s%s%s | c/m/p = tri, q = retour)\n' \
      "$BLD" "$RST" "$(date '+%F %T')" "$BLD" "$sort_key" "$RST"
    printf '\nCPU   (%d coeurs) %s\n' "$ncpu" "$(bar "$cpu_pct")"
    printf 'RAM   %6d / %d Mo  %s\n' $(( mu/1024 )) $(( mt/1024 )) "$(bar "$mem_pct")"
    printf 'SWAP  %6d / %d Mo  %s\n' $(( su/1024 )) $(( st/1024 )) "$(bar "$swp_pct")"
    printf 'Charge (load average) : %s %s %s   [1, 5, 15 min]\n' "$l1" "$l5" "$l15"
    printf 'Processus : %s en exécution / %s au total   états : %s\n\n' "$run" "$tot" "$states"
    printf '%s%7s %6s %6s %-3s %s%s\n' "$BLD" PID "%CPU" "%MEM" ETA COMMANDE "$RST"

    awk -v dt="$dtotal" -v nc="$ncpu" -v mt="$memtot" '
      NR==FNR { prev[$1]=$2; next }
      { d = ($1 in prev) ? $2 - prev[$1] : 0
        cpu = (dt > 0) ? d / (dt / nc) * 100 : 0
        mem = (mt > 0) ? $3 * 100 / mt : 0
        printf "%d %.1f %.1f %s %s\n", $1, cpu, mem, $4, $5 }' \
      "$TMPDIR_SD/prev" "$TMPDIR_SD/cur" |
    case $sort_key in
      cpu) sort -k2,2 -rn ;;
      mem) sort -k3,3 -rn ;;
      *)   sort -k1,1 -n  ;;
    esac | head -n "$TOP" |
    awk '{printf "%7d %6s %6s %-3s %s\n", $1, $2, $3, $4, $5}'

    mv -f "$TMPDIR_SD/cur" "$TMPDIR_SD/prev"
    count=$(( count + 1 ))
    (( ITER > 0 && count >= ITER )) && break
  done
  [[ -t 1 ]] && tput cnorm 2>/dev/null
  return $EXIT_OK
}

# =============================================================================
# MODULE 3 : ANALYSE DE LOGS
# =============================================================================

first_readable() {  # affiche le premier fichier lisible parmi les arguments
  local f; for f in "$@"; do [[ -r $f ]] && { echo "$f"; return 0; }; done; return 1
}

# Génère des journaux factices (pour la démo si /var/log est vide / inaccessible)
gen_sample() {
  local d="$TMPDIR_SD/sample" i ip code url
  mkdir -p "$d"
  local ips=(203.0.113.7 198.51.100.23 192.0.2.44 10.0.0.5 172.16.4.9)
  local codes=(200 200 200 200 404 404 301 500)
  local urls=(/ /index.html /admin /login /wp-login.php /missing.png /api/v1/users)
  for (( i=0; i<400; i++ )); do
    ip=${ips[RANDOM % 3 + (RANDOM % 5 == 0 ? 2 : 0)]}; code=${codes[RANDOM % 8]}; url=${urls[RANDOM % 7]}
    printf '%s - - [14/Nov/2026:10:%02d:%02d +0000] "GET %s HTTP/1.1" %s 512 "-" "curl/8.0"\n' \
      "$ip" $(( i / 60 % 60 )) $(( i % 60 )) "$url" "$code"
  done > "$d/access.log"
  for (( i=0; i<60; i++ )); do
    ip=${ips[RANDOM % 3]}
    if (( RANDOM % 3 )); then
      printf 'Nov 14 10:%02d:%02d srv sshd[%d]: Failed password for invalid user admin from %s port %d ssh2\n' \
        $(( i % 60 )) $(( i % 60 )) $(( 1000 + i )) "$ip" $(( 40000 + i ))
    else
      printf 'Nov 14 10:%02d:%02d srv sshd[%d]: Failed password for root from %s port %d ssh2\n' \
        $(( i % 60 )) $(( i % 60 )) $(( 1000 + i )) "$ip" $(( 40000 + i ))
    fi
  done > "$d/auth.log"
  ACCESS_LOG="$d/access.log"; AUTH_LOG="$d/auth.log"
}

analyse_logs() {
  [[ -z $ACCESS_LOG ]] && ACCESS_LOG=$(first_readable \
    /var/log/nginx/access.log /var/log/apache2/access.log /var/log/httpd/access_log)
  [[ -z $AUTH_LOG ]] && AUTH_LOG=$(first_readable /var/log/auth.log /var/log/secure)

  if [[ -n $ACCESS_LOG && -r $ACCESS_LOG ]]; then
    title "Journal d'accès : $ACCESS_LOG"
    echo "Lignes : $(wc -l < "$ACCESS_LOG")"

    echo; echo "${BLD}Top 10 des adresses IP${RST}"
    # $1 = IP en format Combined Log. sort avant uniq -c (uniq ne compte que les lignes adjacentes)
    awk '{print $1}' "$ACCESS_LOG" | sort | uniq -c | sort -rn | head -n 10 |
      awk '{printf "  %6d  %s\n", $1, $2}'

    echo; echo "${BLD}Réponses 404${RST}"
    # Le code HTTP suit la requête entre guillemets : " 404 "  (ERE)
    local n404; n404=$(grep -cE '" 404 ' "$ACCESS_LOG")
    echo "  Total : $n404"
    echo "  URL les plus demandées en 404 :"
    # sed -E extrait la ressource : GET /chemin HTTP/1.1 -> /chemin
    grep -E '" 404 ' "$ACCESS_LOG" | sed -E 's/.*"[A-Z]+ ([^ ]+) HTTP.*/\1/' |
      sort | uniq -c | sort -rn | head -n 5 | awk '{printf "  %6d  %s\n", $1, $2}'

    echo; echo "${BLD}Répartition des codes HTTP${RST}"
    awk '{ if (match($0, /" [0-9][0-9][0-9] /)) print substr($0, RSTART+2, 3) }' "$ACCESS_LOG" |
      sort | uniq -c | sort -rn | awk '{printf "  %6d  %s\n", $1, $2}'
  else
    warn "aucun journal d'accès lisible (essayez --access FICHIER, ou --sample)"
  fi

  if [[ -n $AUTH_LOG && -r $AUTH_LOG ]]; then
    title "Échecs d'authentification : $AUTH_LOG"
    local nfail
    nfail=$(grep -cE 'Failed password|authentication failure|Invalid user' "$AUTH_LOG")
    echo "Total d'échecs : $nfail"
    echo; echo "${BLD}Top IP sources des échecs${RST}"
    # "from 1.2.3.4" -> on isole l'IP avec sed -E (groupe de capture)
    grep -E 'Failed password|Invalid user' "$AUTH_LOG" |
      sed -nE 's/.* from ([0-9]{1,3}(\.[0-9]{1,3}){3}).*/\1/p' |
      sort | uniq -c | sort -rn | head -n 10 | awk '{printf "  %6d  %s\n", $1, $2}'
    echo; echo "${BLD}Comptes ciblés${RST}"
    grep -E 'Failed password' "$AUTH_LOG" |
      sed -nE 's/.*Failed password for (invalid user )?([^ ]+) from.*/\2/p' |
      sort | uniq -c | sort -rn | head -n 5 | awk '{printf "  %6d  %s\n", $1, $2}'
  else
    warn "aucun journal d'authentification lisible (droits root requis ? --auth FICHIER, ou --sample)"
  fi
  [[ -z ${ACCESS_LOG:-} && -z ${AUTH_LOG:-} ]] && return $EXIT_NOFILE
  return $EXIT_OK
}

# =============================================================================
# MODULE 4 : AUDIT DES PERMISSIONS
# =============================================================================

# Explique un mode octal : 640 -> rw-r----- (r=4, w=2, x=1, somme par classe)
explain_octal() {
  local mode=$1 i d p who=(propriétaire groupe autres)
  mode=$(printf '%03o' "0$mode"); mode=${mode: -3}
  for i in 0 1 2; do
    d=${mode:$i:1}; p=""
    (( d & 4 )) && p+="r" || p+="-"
    (( d & 2 )) && p+="w" || p+="-"
    (( d & 1 )) && p+="x" || p+="-"
    printf '    %-12s chiffre %d = %d+%d+%d => %s\n' "${who[$i]}" "$d" \
      $(( d & 4 )) $(( d & 2 )) $(( d & 1 )) "$p"
  done
}

audit() {
  [[ -r /etc/passwd ]] || { err "/etc/passwd illisible"; return $EXIT_NOFILE; }

  title "1. Comptes (/etc/passwd : nom:x:UID:GID:gecos:home:shell)"
  echo "UID 0 (super-utilisateurs) :"
  awk -F: '$3 == 0 {printf "  %s%s%s (UID=%s)%s\n", ($1=="root" ? "" : "'"$RED"'"), $1, "'"$RST"'", $3, ($1=="root" ? "" : "  <-- SUSPECT : UID 0 hors root")}' /etc/passwd

  echo "UID dupliqués :"
  local dups
  dups=$(awk -F: '{c[$3]++; n[$3]=n[$3] " " $1} END{for(u in c) if(c[u]>1) printf "  UID %s :%s\n", u, n[u]}' /etc/passwd)
  echo "${dups:-  aucun}"

  echo "Comptes humains (UID >= 1000) avec shell de connexion :"
  awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ {printf "  %-15s UID=%-6s GID=%-6s %s\n", $1, $3, $4, $7}' /etc/passwd

  echo "Comptes système (UID < 1000) avec un shell interactif :"
  awk -F: '$3 > 0 && $3 < 1000 && $7 !~ /(nologin|false|sync|shutdown|halt)$/ {printf "  %-15s UID=%-6s %s\n", $1, $3, $7}' /etc/passwd

  if [[ -r /etc/shadow ]]; then
    echo "Comptes sans mot de passe (/etc/shadow) :"
    local nopw; nopw=$(awk -F: '$2 == "" {print "  " $1}' /etc/shadow)
    echo "${nopw:-  aucun}"
  else
    echo "  (/etc/shadow illisible sans root : vérification des mots de passe vides ignorée)"
  fi

  title "2. Permissions des fichiers sensibles"
  printf '  %-20s %-6s %-6s %s\n' FICHIER ACTUEL ATTENDU ÉTAT
  local f exp cur own
  for entry in "/etc/passwd:644" "/etc/shadow:640" "/etc/group:644" "/etc/gshadow:640" "/etc/sudoers:440" "/etc/ssh/sshd_config:644"; do
    f=${entry%%:*}; exp=${entry##*:}
    [[ -e $f ]] || continue
    cur=$(stat -c '%a' "$f"); own=$(stat -c '%U:%G' "$f")
    # Un mode est « trop permissif » si l'un de ses bits dépasse ceux attendus :
    # (actuel AND NOT attendu) != 0   (calcul bit à bit en octal)
    if (( (8#$cur & ~8#$exp) != 0 )); then
      printf '  %-20s %-6s %-6s %sFAIBLE%s (%s)\n' "$f" "$cur" "$exp" "$RED" "$RST" "$own"
    else
      printf '  %-20s %-6s %-6s %sOK%s (%s)\n' "$f" "$cur" "$exp" "$GRN" "$RST" "$own"
    fi
  done

  echo; echo "Fichiers modifiables par tous (o+w) dans /etc :"
  local ww; ww=$(find /etc -xdev -type f -perm -0002 2>/dev/null | head -n 10)
  echo "${ww:-  aucun}" | sed 's/^\([^ ]\)/  \1/'

  title "3. Fichiers SUID / SGID"
  echo "  SUID (4000) : s'exécute avec les droits du PROPRIÉTAIRE (souvent root)"
  echo "  SGID (2000) : s'exécute avec les droits du GROUPE propriétaire"
  local sx
  sx=$(find /usr /bin /sbin /opt -xdev -type f \( -perm -4000 -o -perm -2000 \) \
        -printf '%m %u:%g %p\n' 2>/dev/null | sort | head -n 25)
  if [[ -n $sx ]]; then
    printf '%s\n' "$sx" | awk '{printf "  %-5s %-12s %s\n", $1, $2, $3}'
    echo "  (25 premiers résultats ; vérifiez que chacun est attendu)"
  else
    echo "  aucun"
  fi

  title "4. umask et calcul octal"
  local um; um=$(umask)
  local fmask=$(( 8#666 & ~8#$um )) dmask=$(( 8#777 & ~8#$um ))
  echo "  umask actuel : $um"
  printf '  Fichier créé : 666 AND NOT %s = %03o\n' "$um" "$fmask"
  printf '  Dossier créé : 777 AND NOT %s = %03o\n' "$um" "$dmask"
  echo "  (666 et non 777 pour les fichiers : un nouveau fichier n'est jamais exécutable par défaut)"
  echo; echo "  Décodage de $(printf '%03o' "$fmask") :"
  explain_octal "$(printf '%03o' "$fmask")"
  echo "  Rappel : r=4, w=2, x=1 ; 6 = 4+2 = rw- ; 7 = 4+2+1 = rwx ; 4 = r--"
  return $EXIT_OK
}

# =============================================================================
# MODULE 1 : MENU EN BOUCLE
# =============================================================================

pause() { read -rsn1 -p $'\nAppuyez sur une touche pour revenir au menu...' _; echo; }

menu() {
  local choice
  while true; do
    [[ -t 1 ]] && printf '\033[H\033[2J'
    cat <<EOF
${BLD}${BLU}=============================
   SYSDASH - Tableau de bord
=============================${RST}
  1) Moniteur système (CPU / RAM / charge / processus)
  2) Analyse de logs (top IP, 404, échecs d'auth)
  3) Audit de permissions (passwd, SUID/SGID, umask)
  4) Aide
  q) Quitter
EOF
    read -rp "Votre choix > " choice || { echo; break; }      # EOF (Ctrl+D) = quitter
    case ${choice,,} in
      1) monitor ;;
      2) analyse_logs; pause ;;
      3) audit; pause ;;
      4) usage; pause ;;
      q|quit|exit) echo "Au revoir."; break ;;
      "") ;;
      *) warn "choix invalide : '$choice'"; sleep 1 ;;
    esac
  done
}

# =============================================================================
# POINT D'ENTRÉE : gestion des arguments
# =============================================================================

main() {
  local want_sample=0
  while (( $# > 0 )); do
    case $1 in
      -h|--help)    usage; exit $EXIT_OK ;;
      -m|--monitor) MODE=monitor ;;
      -l|--logs)    MODE=logs ;;
      -a|--audit)   MODE=audit ;;
      -r|--refresh) shift; is_posint "${1:-}" && (( $1 > 0 )) || { err "--refresh attend un entier > 0"; exit $EXIT_USAGE; }; REFRESH=$1 ;;
      -t|--top)     shift; is_posint "${1:-}" && (( $1 > 0 )) || { err "--top attend un entier > 0"; exit $EXIT_USAGE; }; TOP=$1 ;;
      -n|--count)   shift; is_posint "${1:-}" || { err "--count attend un entier"; exit $EXIT_USAGE; }; ITER=$1 ;;
      -s|--sort)    shift; case ${1:-} in cpu|mem|pid) SORT_KEY=$1 ;; *) err "--sort: cpu|mem|pid"; exit $EXIT_USAGE ;; esac ;;
      --access)     shift; [[ -r ${1:-} ]] || { err "fichier illisible : ${1:-<vide>}"; exit $EXIT_NOFILE; }; ACCESS_LOG=$1 ;;
      --auth)       shift; [[ -r ${1:-} ]] || { err "fichier illisible : ${1:-<vide>}"; exit $EXIT_NOFILE; }; AUTH_LOG=$1 ;;
      --sample)     want_sample=1 ;;
      *) err "option inconnue : $1"; usage >&2; exit $EXIT_USAGE ;;
    esac
    shift
  done

  # Prérequis : Linux avec /proc
  [[ -d /proc && -r /proc/stat && -r /proc/meminfo ]] || { err "/proc indisponible (Linux requis)"; exit $EXIT_NOPROC; }

  TMPDIR_SD=$(mktemp -d "${TMPDIR:-/tmp}/sysdash.XXXXXX") || { err "mktemp a échoué"; exit $EXIT_ERR; }
  (( want_sample )) && gen_sample

  case $MODE in
    monitor) monitor; exit $? ;;
    logs)    analyse_logs; exit $? ;;
    audit)   audit; exit $? ;;
    *)       menu ;;
  esac
}

main "$@"
