# sysdash.sh - Tableau de bord système (Projet 1)

Script Bash interactif (menu en boucle) qui interroge le système réel :
moniteur temps réel via `/proc`, analyse de logs, audit de permissions.

## Structure du dépôt
```
code/sysdash.sh   script principal (commenté)
README.md         ce fichier
rapport.pdf       rapport (introduction, approche, difficultés, explication du code)
demo.mp4          vidéo de démonstration
```

## Prérequis
Linux, Bash >= 4, utilitaires standard (`awk`, `sed`, `grep`, `find`, `stat`, `sort`, `getconf`).
Certaines vérifications (`/etc/shadow`, `/var/log/auth.log`) demandent les droits root.

## Utilisation
```bash
chmod +x code/sysdash.sh
./code/sysdash.sh                 # menu interactif
./code/sysdash.sh --help          # aide
./code/sysdash.sh -m -s mem -r 1  # moniteur, tri mémoire, rafraîchi chaque seconde
./code/sysdash.sh -l --sample     # logs factices pour la démo
sudo ./code/sysdash.sh -a         # audit complet
```
| Option | Rôle |
|---|---|
| `-h, --help` | aide |
| `-m, --monitor` / `-l, --logs` / `-a, --audit` | accès direct à un module |
| `-r N`, `-t N`, `-s cpu\|mem\|pid`, `-n N` | rafraîchissement, nb de lignes, tri, nb d'itérations |
| `--access F`, `--auth F` | fichiers de logs à analyser |
| `--sample` | génère des logs factices (démo) |

Touches du moniteur : `c` tri CPU, `m` tri mémoire, `p` tri PID, `q` retour.

## Fonctionnement (par jalon)
1. **Menu / arguments** : boucle `while` + `case`, `getopts`-like manuel, validation des entrées.
2. **Moniteur** : `/proc/stat` (CPU% = delta des ticks entre deux lectures), `/proc/meminfo`
   (RAM utilisée = `MemTotal - MemAvailable`, swap séparé), `/proc/loadavg`, `/proc/<pid>/stat`
   (état, utime+stime, RSS). Le nom `(comm)` est isolé sur la dernière `)` car il peut contenir des espaces.
3. **Logs** : `awk '{print $1}' | sort | uniq -c | sort -rn` (top IP), `grep -E '" 404 '`,
   `sed -E` pour extraire URL / IP / compte des échecs `sshd`.
4. **Audit** : `/etc/passwd` (UID 0 multiples, doublons, shells), modes attendus des fichiers
   sensibles, `find -perm` pour SUID/SGID et fichiers `o+w`, calcul de l'umask.
5. **Robustesse** : `trap` sur `EXIT/INT/TERM/HUP` (curseur restauré, dossier temporaire supprimé),
   codes de retour documentés, tests de lisibilité des fichiers.

## Codes de retour
`0` ok · `1` erreur · `2` usage · `3` fichier introuvable/illisible · `4` `/proc` absent · `130` Ctrl+C

## Notes de calcul octal (pour la soutenance)
- r=4, w=2, x=1 ; un chiffre = somme par classe (propriétaire, groupe, autres). `640` = `rw-` `r--` `---`.
- Permission faible = `(actuel AND NOT attendu) != 0` : un bit présent en plus du mode attendu.
- umask : fichier = `666 AND NOT umask`, dossier = `777 AND NOT umask`. Avec `022` : 644 et 755.
- SUID (4000) : exécution avec les droits du propriétaire ; SGID (2000) : ceux du groupe.

## Limites connues
Les logs `auth.log`/`secure` peuvent être absents sur les systèmes `journald` seuls ; utiliser `--auth`
avec un export (`journalctl -u ssh > /tmp/auth.txt`). CPU par processus en % d'un coeur.
