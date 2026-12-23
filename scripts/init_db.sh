#!/usr/bin/env bash
# init_db.sh: sql/ 파일을 실행 중인 postgres 컨테이너에서 순서대로 실행
#   볼륨이 이미 초기화돼 있으면 docker-entrypoint-initdb.d가 자동 실행되지 않으므로 직접 실행한다
#   파일은 stdin(표준 입력)으로 넘기므로 볼륨 마운트가 필요 없다
#   접속 정보는 컨테이너 안의 환경변수(POSTGRES_USER, POSTGRES_DB)를 사용한다
#
# 사용법:
#   bash scripts/init_db.sh                      # 01 -> 02 -> 03 전부
#   bash scripts/init_db.sh sql/03_verify.sql    # 지정한 파일만
set -euo pipefail

cd "$(dirname "$0")/.."    # 프로젝트 루트(docker-compose.yml 위치)로 이동

if [ "$#" -gt 0 ]; then
    files=("$@")
else
    files=(sql/01_schema.sql sql/02_seed.sql sql/03_verify.sql)
fi

for f in "${files[@]}"; do
    echo "===== ${f} ====="
    # -X: 개인 설정 파일(.psqlrc) 무시, ON_ERROR_STOP=1: 오류가 나면 바로 멈춤
    docker compose exec -T postgres sh -c \
        'psql -X -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < "$f"
done
