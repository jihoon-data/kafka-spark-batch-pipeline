#!/usr/bin/env bash
# register_connector.sh: debezium/payments-connector.json을 Kafka Connect에 등록
#   PUT 방식: 없으면 만들고, 있으면 같은 설정으로 덮어쓴다. 다시 실행해도 스냅샷을 다시 하지 않는다
#   비밀번호는 JSON에 없고, Connect가 ${env:...}를 자기 환경변수(.env에서 받은 값)로 바꾼다
#   주의: topic.creation.*은 토픽을 처음 만들 때만 적용된다. 나중에 바꾸려면 kafka-configs.sh 사용
#
# 사용법: bash scripts/register_connector.sh
set -euo pipefail
cd "$(dirname "$0")/.."

NAME=payments-connector
URL=http://localhost:8083/connectors
connect_curl() { docker compose exec -T connect curl -sS "$@"; }

echo "Kafka Connect가 준비될 때까지 기다립니다"
ready=no
for _ in $(seq 60); do
    if connect_curl -f -o /dev/null "$URL" 2>/dev/null; then ready=yes; break; fi
    sleep 2
done
[ "$ready" = yes ] || { echo "Kafka Connect가 응답하지 않습니다: docker compose logs connect" >&2; exit 1; }

code=$(connect_curl -o /tmp/register_response.json -w '%{http_code}' \
    -X PUT -H 'Content-Type: application/json' --data-binary @- \
    "$URL/$NAME/config" < debezium/payments-connector.json)
case "$code" in
    201) echo "새로 등록했습니다: $NAME" ;;
    200) echo "이미 있어서 같은 이름으로 설정을 갱신했습니다: $NAME" ;;
    *)   echo "등록 실패 (HTTP $code)" >&2
         docker compose exec -T connect cat /tmp/register_response.json >&2; exit 1 ;;
esac

for _ in $(seq 30); do
    status=$(connect_curl "$URL/$NAME/status" || true)
    case "$status" in
        *'"FAILED"'*) echo "실행 실패: $status" >&2; exit 1 ;;
        *'"tasks":[{'*'"RUNNING"'*) echo "실행 중입니다: $status"; exit 0 ;;
    esac
    sleep 1
done
echo "아직 실행 상태가 아닙니다: $status" >&2
exit 1
