#!/usr/bin/env bash
# 운영 DB 컨테이너 덤프. 7일 지난 파일은 지운다.
# 비밀번호는 컨테이너 환경 변수(MYSQL_ROOT_PASSWORD)를 사용하므로 명령줄·파일에 남지 않는다.
#   cron 예: backup/crontab.txt 참고
set -euo pipefail
# cron 환경은 PATH가 짧으므로 고정한다. docker는 절대 경로로 호출
# (/usr/local/bin/docker는 서버의 사용자 제한용 래퍼라 USER가 없는 cron 환경에서 경고를 낸다)
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
DOCKER=/usr/bin/docker

CONTAINER=app-mysql   # 백업할 DB 컨테이너 이름
DEST="$HOME/backups/mysql"
KEEP_DAYS=7

umask 077
mkdir -p "$DEST"
out="$DEST/mysql-$(date +%Y%m%d-%H%M).sql.gz"
tmp="$out.partial"

"$DOCKER" exec "$CONTAINER" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysqldump -uroot --all-databases --single-transaction --routines --triggers --events' \
  | gzip > "$tmp"
gunzip -t "$tmp"
mv "$tmp" "$out"

find "$DEST" -name 'mysql-*.sql.gz' -mtime +"$KEEP_DAYS" -delete
echo "$(date '+%F %T') 백업 완료: $out ($(du -h "$out" | cut -f1))"
