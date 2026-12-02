#!/bin/bash
set -Eeuo pipefail
umask 077
export LC_ALL=C
B=/root/bf-radacct-universal-v2
[[ $(id -u) == 0 && $(hostname -s) != SW-CORE-DIGITAL ]] || { echo 'Requer root; DIGITAL possui versao independente.'; exit 1; }
mkdir -p -m 700 "$B"
exec 8>"$B/install.lock"; flock -n 8 || exit 1
exec 9>"$B/run.lock"; flock -n 9 || { echo 'Manutencao ativa.'; exit 1; }
if [[ -f $B/job.id ]] && ! command -v atq >/dev/null; then echo 'Nao foi possivel verificar job anterior.'; exit 1; fi
if [[ -f $B/job.id ]] && command -v atq >/dev/null; then
  if atq | awk '{print $1}' | grep -Fx "$(cat "$B/job.id")" >/dev/null; then echo 'Existe job pendente; nao sobrescrevendo.'; exit 1; fi
fi
# Prevent replacing legacy installations while their jobs are pending.
LEGACY=/root/bf-radacct-universal
if [[ -d $LEGACY ]]; then
  exec 6>"$LEGACY/run.lock"; flock -n 6 || { echo 'Manutencao V1 ativa.'; exit 1; }
  if [[ -f $LEGACY/job.id ]] && command -v atq >/dev/null; then
    if atq | awk '{print $1}' | grep -Fx "$(cat "$LEGACY/job.id")" >/dev/null; then echo 'Job V1 pendente. Cancele antes de atualizar.'; exit 1; fi
  fi
fi
T=$(mktemp "$B/fix.XXXXXX")
cat > "$T" <<'SCRIPT'
#!/bin/bash
set -Eeuo pipefail
umask 077
export LC_ALL=C
B=/root/bf-radacct-universal-v2
MODE=${1:-menu}
[[ $(id -u) == 0 && $(hostname -s) != SW-CORE-DIGITAL ]] || exit 1
exec 9>"$B/run.lock"; flock -n 9 || { echo 'Manutencao ativa.'; exit 1; }
trap 'echo "[ERRO] Linha $LINENO, codigo $?" >&2' ERR
trap 'unset MYSQL_PWD' EXIT
unset MYSQL_PWD
AUTO=1
if mysql --defaults-extra-file=/etc/mysql/debian.cnf -NBe 'SELECT 1' >/dev/null 2>&1; then
 DB=(mysql --defaults-extra-file=/etc/mysql/debian.cnf); DUMP=(mysqldump --defaults-extra-file=/etc/mysql/debian.cnf)
elif mysql -u root -NBe 'SELECT 1' >/dev/null 2>&1; then
 DB=(mysql -u root); DUMP=(mysqldump -u root)
else
 [[ $MODE == menu ]] || { echo 'Autenticacao automatica indisponivel.'; exit 1; }
 read -rsp 'Senha MySQL root: ' MYSQL_PWD </dev/tty; echo; export MYSQL_PWD
 DB=(mysql -u root); DUMP=(mysqldump -u root); AUTO=0
fi
sql(){ "${DB[@]}" --batch --skip-column-names --connect-timeout=5 mkradius -e "$1"; }
q(){ sql "SET SESSION lock_wait_timeout=5; SET SESSION max_statement_time=120; SET SESSION unique_checks=1; $1"; }
fail(){ echo "[BLOQUEIO] $*" >&2; exit 1; }
unique(){ sql "SELECT COUNT(*) FROM (SELECT INDEX_NAME FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='mkradius' AND TABLE_NAME='radacct' AND NON_UNIQUE=0 GROUP BY INDEX_NAME HAVING COUNT(*)=1 AND MAX(COLUMN_NAME)='acctuniqueid' AND MAX(SUB_PART IS NOT NULL)=0) u"; }
counts(){ q "SELECT COUNT(*),COUNT(DISTINCT acctuniqueid),COALESCE(SUM(acctuniqueid IS NULL OR acctuniqueid=''),0),COALESCE(SUM(acctstoptime IS NULL),0),COUNT(DISTINCT CASE WHEN acctstoptime IS NULL THEN acctuniqueid END) FROM radacct"; }
estimate(){
 if (( TOTAL <= 100000 && DUP <= 20000 )); then EST='2-8 min'; OUTAGE='1-5 min'; WINDOW='15 min'
 elif (( TOTAL <= 500000 && DUP <= 150000 )); then EST='5-20 min'; OUTAGE='3-15 min'; WINDOW='30 min'
 elif (( TOTAL <= 1500000 )); then EST='10-40 min'; OUTAGE='5-30 min'; WINDOW='60 min'
 else EST='20-90+ min'; OUTAGE='10-60+ min'; WINDOW='120+ min'; fi
 if (( DUP > 500000 )); then EST='20-120+ min (pode abortar por prazo)'; OUTAGE='10-90+ min'; WINDOW='120+ min'; fi
 printf 'Tempo total estimado: %s\nIndisponibilidade:    %s\nJanela sugerida:      %s\n' "$EST" "$OUTAGE" "$WINDOW"
 echo 'Estimativas heuristicas, nao garantidas. Limite de 20 min para iniciar lotes; DDL sem prazo absoluto.'
}
monitor_hint(){ printf '\nAbra outro terminal SSH neste servidor e execute:\n  watch -n 1 bf-radacct-info\nCTRL+C encerra apenas o watch no segundo SSH.\n\n'; }
check(){
 VERSION=$(sql 'SELECT VERSION()'); [[ $VERSION == *MariaDB* ]] || fail 'MariaDB requerido.'
 ENGINE=$(sql "SELECT ENGINE FROM information_schema.TABLES WHERE TABLE_SCHEMA='mkradius' AND TABLE_NAME='radacct'")
 [[ $ENGINE == TokuDB || $ENGINE == InnoDB ]] || fail 'Engine nao suportada.'
 T0=$(date +%s); U=$(unique); R=$(counts); read -r TOTAL DISTINCT INVALID OPEN OPENKEY <<< "$R"; DUP=$((TOTAL-DISTINCT))
 SCAN=$(($(date +%s)-T0)); PCT=$(awk -v d="$DUP" -v t="$TOTAL" 'BEGIN{if(t>0) printf "%.2f",100*d/t;else printf "0.00"}')
 SIZE=$(sql "SELECT CEIL((DATA_LENGTH+INDEX_LENGTH)/1048576) FROM information_schema.TABLES WHERE TABLE_SCHEMA='mkradius' AND TABLE_NAME='radacct'")
 FREE=$(df -Pm "$(sql 'SELECT @@datadir')" | awk 'NR==2{print $4}')
 BF=$(df -Pm "$B" | awk 'NR==2{print $4}')
 RAM=$(free -m | awk '/^Mem:/{print $7}')
 TH=$(sql "SHOW GLOBAL STATUS LIKE 'Threads_running'" | awk '{print $2}')
 printf '\n===== 1. DIAGNOSTICO =====\nServidor:             %s\nMariaDB:              %s\nEngine:               %s\nTabela radacct:       %s MB\nRegistros totais:     %s\nIDs distintos:        %s\nExcedentes:           %s\nPercentual:           %s%%\nAbertos:              %s\nAbertos excedentes:   %s\nIDs invalidos:        %s\nTempo diagnostico:    %ss\n' "$(hostname -s)" "$VERSION" "$ENGINE" "$SIZE" "$TOTAL" "$DISTINCT" "$DUP" "$PCT" "$OPEN" "$((OPEN-OPENKEY))" "$INVALID" "$SCAN"
 if (( U > 0 )); then echo 'Protecao UNIQUE:      ATIVA'; else echo 'Protecao UNIQUE:      AUSENTE'; fi
 printf '\n===== 2. RECURSOS =====\nRAM disponivel:       %s MB\nDisco banco:          %s MB\nDisco backup:         %s MB\nThreads_running:      %s\n' "$RAM" "$FREE" "$BF" "$TH"
 [[ $INVALID == 0 && $DUP -ge 0 && $OPEN -ge $OPENKEY ]] || fail 'Contagem inconsistente ou identificadores invalidos.'
 if (( U > 0 )); then
   (( DUP == 0 )) || fail 'INTEGRIDADE CRITICA: UNIQUE existente com divergencia (caso QUALITYNET). Nao executar DELETE/ALTER automaticamente.'
   echo '[OK] SAUDAVEL: UNIQUE completo e zero duplicidades. Nenhuma manutencao.'; exit 0
 fi
 echo '===== 3. ESTIMATIVA ====='; estimate
 echo '===== 4. VALIDACOES ====='
 [[ $(sql "SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE EVENT_OBJECT_SCHEMA='mkradius' AND EVENT_OBJECT_TABLE='radacct'") == 0 ]] || fail 'Trigger presente; revisar dependencias CGNAT/IPv6.'
 [[ $(sql "SELECT COUNT(*) FROM information_schema.KEY_COLUMN_USAGE WHERE REFERENCED_TABLE_SCHEMA='mkradius' AND REFERENCED_TABLE_NAME='radacct'") == 0 ]] || fail 'Referencias externas presentes.'
 [[ $(sql "SELECT COUNT(*) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='mkradius' AND TABLE_NAME='radacct' AND COLUMN_NAME='acctuniqueid' AND SEQ_IN_INDEX=1 AND SUB_PART IS NULL") -gt 0 ]] || fail 'Indice de pesquisa ausente.'
 for G in /usr/local/sbin/mkauth_mysql_radius_guardian.sh /usr/local/sbin/mkauth_backup_guardian.sh; do
  if [[ -f $G ]]; then grep -q 'mkauth-guardian-action.lock' "$G" || fail "Guardian antigo: $G"; fi
 done
 # Reserve space for two dumps plus working data, including if both paths share disk.
 (( FREE >= SIZE*3+2048 && BF >= SIZE*2+1024 && RAM >= 512 && TH <= 20 )) || fail 'Recursos ou carga fora do limite.'
 if [[ $(df -P "$(sql 'SELECT @@datadir')" | awk 'NR==2{print $1}') == $(df -P "$B" | awk 'NR==2{print $1}') ]]; then
  (( FREE >= SIZE*5+3072 )) || fail 'Espaco compartilhado insuficiente para dois backups e DDL.'
 fi
 echo '[OK] Validacoes preventivas aprovadas.'
}
echo '===== BRUNO FONTES - RADACCT UNIVERSAL V2.1 ====='
check
if [[ $MODE == menu ]]; then
 echo 'Durante a parada, novas autenticacoes e accounting podem falhar. Exclusoes em lotes nao possuem rollback global.'
 printf '\n===== 5. MENU =====\n[1] Executar agora\n[2] Agendar proximas 03h00\n[0] Cancelar\n'; monitor_hint
 read -rp 'Opcao: ' OPT </dev/tty
 case $OPT in
  0) exit 0;;
  1|2) ;;
  *) fail 'Opcao invalida.';;
 esac
 if [[ -f $B/job.id ]] && command -v atq >/dev/null; then
  if atq | awk '{print $1}' | grep -Fx "$(cat "$B/job.id")" >/dev/null; then fail 'Ja existe job pendente.'; fi
 fi
 if [[ $OPT == 2 ]]; then
  (( AUTO == 1 )) || fail 'Agendamento exige autenticacao automatica.'
  command -v at >/dev/null || fail 'at nao instalado.'; service atd status
  WHEN=$(date -d 'today 03:00' +%s); if (( $(date +%s) >= WHEN )); then WHEN=$(date -d 'tomorrow 03:00' +%s); fi
  echo "Execucao prevista: $(date -d "@$WHEN")"
  read -rp 'Confirma agendamento e parada temporaria? [s/N] ' C </dev/tty; [[ $C == s || $C == S ]] || exit 0
  unset MYSQL_PWD
  OUT=$(printf '%s\n' "/bin/bash $B/fix.sh scheduled >> $B/scheduled.log 2>&1" | at -t "$(date -d "@$WHEN" +%Y%m%d%H%M)" 2>&1); echo "$OUT"
  JOB=$(awk '/^job /{print $2}' <<< "$OUT"); [[ $JOB =~ ^[0-9]+$ ]] || fail 'ID de job nao identificado; consulte atq.'
  echo "$JOB" > "$B/job.id"; atq; monitor_hint; exit 0
 fi
 read -rp 'Confirma manutencao imediata e parada temporaria? [s/N] ' C </dev/tty; [[ $C == s || $C == S ]] || exit 0
 monitor_hint
elif [[ $MODE != scheduled ]]; then fail 'Modo invalido.'; fi
check
RUN=$(date +%Y%m%d_%H%M%S); BK=$B/run-$RUN; W=bf_radacct_v2_$RUN
mkdir -m 700 "$BK"; ln -sfn "$BK" "$B/latest"
exec > >(tee -a "$BK/maintenance.log" 9>&-) 2>&1
START=$(date +%s); echo "$START" > "$BK/start.epoch"; DOWN=0; RSTOP=0; ASTOP=0; CSTOP=0; SUCCESS=0
finish(){
 RC=$?; trap - EXIT; set +e
 echo RESTAURANDO > "$BK/phase"; echo '===== RESTAURANDO SERVICOS ====='
 if (( RSTOP )); then service freeradius start 5>&- 7>&- 9>&- || RC=1; service freeradius status || RC=1; fi
 if (( ASTOP )); then service apache2 start 5>&- 7>&- 9>&- || RC=1; service apache2 status || RC=1; fi
 exec 5>&- 7>&-
 if (( CSTOP )); then service cron start 9>&- || RC=1; service cron status || RC=1; fi
 service mysql status || RC=1
 echo "$(date +%s)" > "$BK/end.epoch"
 echo "Duracao: $(($(date +%s)-START))s"
 if (( DOWN )); then echo "Janela dos servicos: $(($(date +%s)-DOWN))s"; fi
 if (( RC == 0 && SUCCESS == 1 )); then echo SUCCESS > "$BK/phase"; echo SUCCESS > "$BK/status"; echo 'UNIQUE ATIVO; SERVICOS RESTAURADOS'; else echo FAILED > "$BK/phase"; echo FAILED > "$BK/status"; RC=1; echo 'Manutencao incompleta. Nao repetir sem avaliar log.'; fi
 unset MYSQL_PWD; exit "$RC"
}
trap finish EXIT; trap 'exit 130' INT; trap 'exit 143' TERM HUP
 echo RUNNING > "$BK/status"
backup(){
 local F=$1
 timeout -k 10 900 "${DUMP[@]}" --single-transaction --quick --skip-lock-tables --skip-add-locks --skip-disable-keys --skip-add-drop-table --skip-triggers --complete-insert --hex-blob mkradius radacct | gzip -1 > "$F.partial"
 gzip -t "$F.partial"; zcat "$F.partial" | tail -5 | grep '^-- Dump completed on'
 mv "$F.partial" "$F"; sha256sum "$F" > "$F.sha256"; sha256sum -c "$F.sha256"
}
echo BACKUP_PREVENTIVO > "$BK/phase"; echo '===== BACKUP PREVENTIVO ====='; backup "$BK/before.sql.gz"
service mysql status; service freeradius status
timeout 30 freeradius -C > "$BK/radius-precheck.log" 2>&1 || fail 'Configuracao RADIUS invalida antes da parada.'
exec 7>/run/mkauth-guardian-action.lock; flock -w 60 7
if [[ -f /opt/mk-auth/scripts/mkauth_radius_ppp_reconcile.php ]]; then
 grep -q 'run.lock' /opt/mk-auth/scripts/mkauth_radius_ppp_reconcile.php || fail 'Lock reconciliador nao reconhecido.'
 [[ -d /var/lib/mkauth_radius_ppp_reconcile ]] || fail 'Diretorio de lock ausente.'
 exec 5>/var/lib/mkauth_radius_ppp_reconcile/run.lock; flock -w 120 5
fi
if service cron status >/dev/null 2>&1; then CSTOP=1; service cron stop 5>&- 7>&- 9>&-; fi
DOWN=$(date +%s); echo "$DOWN" > "$BK/down.epoch"; echo SUSPENDENDO_SERVICOS > "$BK/phase"
if service apache2 status >/dev/null 2>&1; then ASTOP=1; service apache2 stop 5>&- 7>&- 9>&-; fi
PID=$(cat /run/freeradius/freeradius.pid); [[ $PID =~ ^[0-9]+$ && $PID -gt 1 ]] || fail 'PID RADIUS invalido.'
[[ $(readlink -f /proc/$PID/exe) == /usr/sbin/freeradius ]] || fail 'Executavel RADIUS inesperado.'
PSTART=$(awk '{print $22}' /proc/$PID/stat)
RSTOP=1; service freeradius stop 5>&- 7>&- 9>&- || true; sleep 3
if [[ -d /proc/$PID ]]; then
 [[ $(readlink -f /proc/$PID/exe) == /usr/sbin/freeradius && $(awk '{print $22}' /proc/$PID/stat) == "$PSTART" ]] || fail 'Identidade do processo mudou.'
 kill -TERM "$PID" || true
fi
for ((i=0;i<60;i++)); do if ! pgrep -x freeradius >/dev/null; then break; fi; sleep 1; done
if pgrep -x freeradius >/dev/null || pgrep -x apache2 >/dev/null; then fail 'Servicos nao encerrados.'; fi
if ss -lun | awk '$4 ~ /:(1812|1813|18120)$/ {f=1} END{exit !f}'; then fail 'Portas RADIUS ocupadas.'; fi
[[ $(sql "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE ID<>CONNECTION_ID() AND COMMAND<>'Sleep' AND INFO LIKE '%radacct%'") == 0 ]] || fail 'Consulta concorrente.'
echo BACKUP_FINAL > "$BK/phase"; echo '===== BACKUP FINAL ====='; backup "$BK/final.sql.gz"
[[ $(q "SELECT COUNT(*) FROM radacct WHERE acctuniqueid IS NULL OR acctuniqueid=''") == 0 ]] || fail 'IDs invalidos.'
echo PLANEJAMENTO > "$BK/phase"; echo '===== PLANEJAMENTO ====='
q "CREATE DATABASE \`$W\`; CREATE TABLE \`$W\`.keepers ENGINE=InnoDB AS SELECT acctuniqueid,MAX(radacctid) keeper_id,COUNT(*) n,COUNT(DISTINCT BINARY username) u,COUNT(DISTINCT BINARY nasipaddress) nas,COUNT(DISTINCT BINARY acctsessionid) s FROM radacct GROUP BY acctuniqueid HAVING COUNT(*)>1; ALTER TABLE \`$W\`.keepers ADD PRIMARY KEY(acctuniqueid);"
[[ $(q "SELECT COUNT(*) FROM \`$W\`.keepers WHERE u>1 OR nas>1 OR s>1") == 0 ]] || fail 'Conflito de identidade.'
EXPECTED=$(q "SELECT COALESCE(SUM(n-1),0) FROM \`$W\`.keepers")
q "CREATE TABLE \`$W\`.delete_ids (radacctid BIGINT NOT NULL PRIMARY KEY,keeper_id BIGINT NOT NULL) ENGINE=InnoDB; INSERT INTO \`$W\`.delete_ids SELECT a.radacctid,k.keeper_id FROM \`$W\`.keepers k STRAIGHT_JOIN radacct a ON a.acctuniqueid=k.acctuniqueid WHERE a.radacctid<k.keeper_id;"
PLAN=$(q "SELECT COUNT(*) FROM \`$W\`.delete_ids"); [[ $PLAN == "$EXPECTED" ]] || fail 'Plano divergente.'
echo "$PLAN" > "$BK/planned.count"; echo 0 > "$BK/deleted.count"
echo LIMPEZA > "$BK/phase"; date +%s > "$BK/cleanup.epoch"
LAST=0; DONE=0; DEADLINE=$(($(date +%s)+1200))
while :; do
 (( $(date +%s) < DEADLINE )) || fail 'Limite da limpeza atingido.'
 UP=$(q "SELECT MAX(radacctid) FROM (SELECT radacctid FROM \`$W\`.delete_ids WHERE radacctid>$LAST ORDER BY radacctid LIMIT 500) x")
 [[ $UP != NULL && -n $UP ]] || break
 Q="DELETE a FROM \`$W\`.delete_ids d STRAIGHT_JOIN radacct a ON a.radacctid=d.radacctid STRAIGHT_JOIN radacct b ON b.radacctid=d.keeper_id WHERE d.radacctid>$LAST AND d.radacctid<=$UP AND a.acctuniqueid=b.acctuniqueid AND BINARY a.username=BINARY b.username AND BINARY a.nasipaddress=BINARY b.nasipaddress AND BINARY a.acctsessionid=BINARY b.acctsessionid; SELECT ROW_COUNT();"
 OK=0
 for A in 1 2 3; do
  (( $(date +%s) < DEADLINE )) || fail 'Prazo atingido.'
  if N=$(q "$Q" 2>"$BK/delete-error.log"); then OK=1; break; fi
  cat "$BK/delete-error.log"; grep -Eq 'ERROR (1205|1213) ' "$BK/delete-error.log" || fail 'Erro SQL nao recuperavel.'
  echo "[LOCK] Tentativa $A/3"; sleep $((A*5))
 done
 (( OK )) || fail 'Contencao persistente.'
 [[ $N =~ ^[0-9]+$ ]] || fail 'ROW_COUNT invalido.'
 DONE=$((DONE+N)); LAST=$UP; echo "$DONE" > "$BK/deleted.count"; echo "[LIMPEZA] $DONE/$PLAN"; sleep 0.2
done
[[ $DONE == "$PLAN" ]] || fail 'Total removido divergente.'
R=$(counts); read -r TOTAL DISTINCT INVALID OPEN OPENKEY <<< "$R"; [[ $TOTAL == "$DISTINCT" && $INVALID == 0 ]] || fail 'Ainda existem duplicidades ou IDs invalidos.'
echo INSTALANDO_UNIQUE > "$BK/phase"; echo '===== INSTALANDO UNIQUE ====='
sql "SET SESSION lock_wait_timeout=15; SET SESSION max_statement_time=900; SET SESSION unique_checks=1; ALTER TABLE radacct ADD UNIQUE KEY bf_acctuniqueid_unique(acctuniqueid);"
[[ $(unique) -gt 0 ]] || fail 'UNIQUE ausente.'
R=$(counts); read -r TOTAL DISTINCT INVALID OPEN OPENKEY <<< "$R"; [[ $TOTAL == "$DISTINCT" && $INVALID == 0 ]] || fail 'Validacao final divergente.'
echo VALIDACAO > "$BK/phase"; echo "$R" > "$BK/counts.tsv"; timeout 30 freeradius -C > "$BK/radius-check.log" 2>&1
 echo "Registros=$TOTAL Duplicados=0 UNIQUE=ATIVO"; SUCCESS=1
SCRIPT
bash -n "$T"; chmod 700 "$T"; [[ ! -f $B/fix.sh ]] || cp -a "$B/fix.sh" "$B/fix.sh.bak-$(date +%Y%m%d-%H%M%S)"; mv "$T" "$B/fix.sh"
cat > /usr/local/sbin/bf-radacct-fix <<'RUN'
#!/bin/bash
exec /bin/bash /root/bf-radacct-universal-v2/fix.sh
RUN
cat > /usr/local/sbin/bf-radacct-info <<'STATUS'
#!/bin/bash
export LC_ALL=C
B=/root/bf-radacct-universal-v2
printf '===== BRUNO FONTES - RADACCT V2.1 =====\n'; date
command -v atq >/dev/null && atq
if [[ -f $B/monitor.state ]]; then echo '===== VIGILANCIA UNIQUE (ultima checagem) ====='; cat "$B/monitor.state"; fi
printf 'Processos locais (presenca, nao teste funcional): '
for SVC in mysqld freeradius apache2; do
 if pgrep -x "$SVC" >/dev/null; then printf '%s=ATIVO ' "$SVC"; else printf '%s=AUSENTE ' "$SVC"; fi
done
printf '\n'
if [[ -f $B/scheduled.log ]]; then echo '===== LOG AGENDADO ====='; tail -5 "$B/scheduled.log"; fi
if [[ -d $B/latest ]]; then
 K=$B/latest; echo '===== ULTIMA MANUTENCAO ====='
 cat "$K/status" 2>/dev/null; printf 'Etapa: '; cat "$K/phase" 2>/dev/null
 NOW=$(date +%s); END=$(cat "$K/end.epoch" 2>/dev/null || echo "$NOW")
 if [[ -f $K/start.epoch ]]; then S=$(cat "$K/start.epoch"); echo "Inicio: $(date -d "@$S") | Decorrido: $((END-S))s"; fi
 if [[ -f $K/planned.count ]]; then
  P=$(cat "$K/planned.count"); D=$(cat "$K/deleted.count" 2>/dev/null || echo 0)
  awk -v p="$P" -v d="$D" 'BEGIN {if(p>0) printf "Removidos: %d/%d (%.2f%%) | Restantes: %d\n",d,p,(100*d/p),p-d; else print "Sem exclusoes planejadas"}'
  if [[ $(cat "$K/phase" 2>/dev/null) == LIMPEZA && -f $K/cleanup.epoch && $D -gt 0 ]]; then
   E=$((NOW-$(cat "$K/cleanup.epoch"))); awk -v e="$E" -v d="$D" -v p="$P" 'BEGIN{if(e>0 && d>0) printf "ETA somente limpeza: %.0f s (nao inclui UNIQUE)\n",(p-d)*e/d}'
  fi
 fi
 if [[ -f $K/counts.tsv ]]; then echo 'Validacao UNIQUE: registrada'; cat "$K/counts.tsv"; fi
 tail -12 "$K/maintenance.log"
else echo 'Nenhuma manutencao iniciada.'; fi
STATUS
cat > "$B/monitor.sh" <<'MONITOR'
#!/bin/bash
set -Eeuo pipefail
export LC_ALL=C
umask 077
B=/root/bf-radacct-universal-v2
exec 9>"$B/run.lock"; flock -n 9 || exit 0
exec 7>/run/mkauth-guardian-action.lock; flock -n 7 || exit 0
unset MYSQL_PWD
STATE=UNKNOWN
if timeout 8 mysql --defaults-extra-file=/etc/mysql/debian.cnf -NBe 'SELECT 1' >/dev/null 2>&1; then DB=(mysql --defaults-extra-file=/etc/mysql/debian.cnf)
elif timeout 8 mysql -u root -NBe 'SELECT 1' >/dev/null 2>&1; then DB=(mysql -u root)
else DB=(); STATE=AUTH_INDISPONIVEL; fi
if (( ${#DB[@]} )); then
 if N=$(timeout 10 "${DB[@]}" -NBe "SET SESSION lock_wait_timeout=3; SELECT COUNT(*) FROM (SELECT INDEX_NAME FROM information_schema.STATISTICS WHERE TABLE_SCHEMA='mkradius' AND TABLE_NAME='radacct' AND NON_UNIQUE=0 GROUP BY INDEX_NAME HAVING COUNT(*)=1 AND MAX(COLUMN_NAME)='acctuniqueid' AND MAX(SUB_PART IS NOT NULL)=0) u" 2>/dev/null); then
  if [[ $N =~ ^[0-9]+$ ]]; then if (( N>0 )); then STATE=UNIQUE_PRESENTE; else STATE=UNIQUE_AUSENTE; fi; fi
 else STATE=CONSULTA_FALHOU; fi
fi
UP=/opt/mk-auth/mysql/up_database.sql
HASH=AUSENTE; DDL=0
if [[ -r $UP ]]; then HASH=$(sha256sum "$UP" | awk '{print $1}'); DDL=$(grep -Eic 'ALTER[[:space:]]+TABLE[[:space:]]+`?radacct`?' "$UP" || true); fi
OLD=$(cat "$B/monitor.signature" 2>/dev/null || true)
SIG="$STATE $HASH $DDL"
if [[ $SIG != "$OLD" ]]; then
 MSG="RADACCT $STATE; up_database hash=$HASH; linhas ALTER radacct=$DDL; somente alerta, nenhuma alteracao"
 printf '%s %s\n' "$(date -Is)" "$MSG" >> "$B/monitor.log"
 logger -t bf-radacct-monitor -- "$MSG" || true
 printf '%s\n' "$SIG" > "$B/monitor.signature"
fi
TMP=$(mktemp "$B/monitor-state.XXXXXX")
printf 'Ultima checagem: %s\nIndice: %s\nup_database.sql SHA256: %s\nLinhas ALTER radacct: %s\nModo: somente leitura; nao comprova integridade fisica.\n' "$(date -Is)" "$STATE" "$HASH" "$DDL" > "$TMP"
mv "$TMP" "$B/monitor.state"
MONITOR
chmod 700 "$B/monitor.sh" /usr/local/sbin/bf-radacct-{fix,info}
for F in "$B/fix.sh" "$B/monitor.sh" /usr/local/sbin/bf-radacct-fix /usr/local/sbin/bf-radacct-info; do bash -n "$F"; done
# Cron is installed only on explicit invocation of this installer; no automatic repairs.
CRON=/etc/cron.d/bf-radacct-integrity
TMP=$(mktemp /etc/cron.d/.bf-radacct.XXXXXX)
printf 'SHELL=/bin/bash\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n*/5 * * * * root /bin/bash %s/monitor.sh >/dev/null 2>&1\n' "$B" > "$TMP"
chmod 644 "$TMP"; mv "$TMP" "$CRON"
exec 9>&- 8>&- 6>&-
"$B/monitor.sh" || echo '[AVISO] Verificacao inicial indisponivel.'
echo '[OK] Instalado. Execute bf-radacct-fix para abrir o menu.'
echo 'Monitor UNIQUE a cada 5 minutos (cron ativo requerido). Somente alertas locais.'
echo 'Em outro SSH: watch -n 1 bf-radacct-info'
