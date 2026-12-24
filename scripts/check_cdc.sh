#!/usr/bin/env bash
# check_cdc.sh: CDC(변경 데이터 수집)가 잘 되는지 확인 (읽기만 함)
#
# 사용법:
#   bash scripts/check_cdc.sh            # 전부
#   bash scripts/check_cdc.sh status     # connector 상태, publication, slot 지연
#   bash scripts/check_cdc.sh samples    # op=r/c/u 메시지 하나씩
#   bash scripts/check_cdc.sh count      # 토픽 전체를 읽어 payments와 비교 (데이터가 많으면 오래 걸림)
set -euo pipefail
cd "$(dirname "$0")/.."

TOPIC=card.public.payments
CONNECTOR=payments-connector
SLOT=debezium_payments
KAFKA_IMAGE=$(docker compose config --images kafka | grep apache/kafka)
NETWORK=card-pipeline_default

sql() { docker compose exec -T postgres sh -c 'psql -X -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" '"$*"; }
# broker의 메모리를 쓰지 않도록 Kafka 도구는 따로 띄운 임시 컨테이너에서 실행
kafka_sh() { docker run --rm -i -m 1g --network "$NETWORK" -e TOPIC="$TOPIC" -e CUTOFF="${CUTOFF:-0}" --entrypoint sh "$KAFKA_IMAGE" -s; }

check_status() {
    echo "== connector 상태 =="
    docker compose exec -T connect curl -sS "http://localhost:8083/connectors/$CONNECTOR/status"; echo
    echo "== publication(발행 목록)에 들어간 표 =="
    sql <<< "SELECT * FROM pg_publication_tables WHERE pubname = 'debezium_payments_pub';"
    echo "== replication slot 지연 (10초 간격으로 2번) =="
    echo "   Connect가 읽은 위치를 주기적으로(기본 60초) 저장하므로 unconfirmed는 몇 MB까지 오르내릴 수 있음"
    local q="SELECT now()::timestamp(0) AS at, s.active, s.wal_status,
                    pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), r.sent_lsn))            AS unsent,
                    pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), s.confirmed_flush_lsn)) AS unconfirmed,
                    pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), s.restart_lsn))         AS wal_kept,
                    pg_size_pretty(s.safe_wal_size)                                              AS wal_left
             FROM pg_replication_slots s LEFT JOIN pg_stat_replication r ON r.pid = s.active_pid
             WHERE s.slot_name = '$SLOT';"
    sql <<< "$q"; sleep 10; sql <<< "$q"
}

check_samples() {
    echo "== op별 메시지 예시 (r: 스냅샷, c: 실시간 승인, u: 실시간 취소) =="
    kafka_sh <<'SH' | python3 -c '
import json, sys
names = {"r": "스냅샷", "c": "실시간 승인", "u": "실시간 취소"}
found = {}
for line in sys.stdin:
    key, value = line.rstrip("\n").split("\t", 1)
    found.setdefault(json.loads(value)["op"], (key, value))
for op, name in names.items():
    print(f"--- op={op} ({name})")
    if op in found:
        print("key  :", found[op][0])
        print("value:", json.dumps(json.loads(found[op][1]), ensure_ascii=False, indent=2))
    else:
        print("못 찾음")
sys.exit(0 if set(names) <= set(found) else 1)'
B="--bootstrap-server kafka:29092"
read_from() { /opt/kafka/bin/kafka-console-consumer.sh $B --topic "$TOPIC" --partition 0 --offset "$1" \
    --max-messages "$2" --timeout-ms 15000 --formatter-property print.key=true 2>/dev/null; }
begin=$(/opt/kafka/bin/kafka-get-offsets.sh $B --topic "$TOPIC" --partitions 0 --time earliest | cut -d: -f3)
end=$(/opt/kafka/bin/kafka-get-offsets.sh $B --topic "$TOPIC" --partitions 0 --time latest | cut -d: -f3)
read_from "$begin" 1
from=$((end - 1000)); [ "$from" -lt "$begin" ] && from=$begin
read_from "$from" $((end - from))
SH
}

check_count() {
    echo "== 토픽과 payments 건수 비교 =="
    echo "   결제가 계속 늘어나므로 지금의 마지막 tx_id까지만 비교. tx_id 합계도 비교해 누락과 중복이 상쇄되는 경우를 막음"
    echo "   보관 기간(7일)이 지나 오래된 메시지가 지워지면 CHECK가 나오는 것이 정상"
    local out r c u sum bad db_n db_sum
    IFS='|' read -r CUTOFF db_n db_sum < <(sql -At <<< "SELECT max(tx_id), count(*), sum(tx_id) FROM payments;")
    sleep 10    # 기준 tx_id까지의 메시지가 모두 토픽에 도착할 시간
    out=$(kafka_sh <<'SH'
B="--bootstrap-server kafka:29092"
/opt/kafka/bin/kafka-get-offsets.sh $B --topic "$TOPIC" --time earliest | sort > /tmp/begin
/opt/kafka/bin/kafka-get-offsets.sh $B --topic "$TOPIC" --time latest   | sort > /tmp/end
export KAFKA_HEAP_OPTS="-Xmx192m"
while IFS=: read -r _ p end; do     # partition마다 동시에 읽음
    begin=$(grep ":$p:" /tmp/begin | cut -d: -f3)
    n=$((end - begin)); [ "$n" -gt 0 ] || continue
    /opt/kafka/bin/kafka-console-consumer.sh $B --topic "$TOPIC" --partition "$p" --offset "$begin" \
        --max-messages "$n" --timeout-ms 30000 --formatter-property print.key=true \
        --formatter-property print.value=true 2>/dev/null |
    awk -v want="$n" -v cutoff="$CUTOFF" -F'\t' '
        {   seen++
            id = $1; gsub(/[^0-9]/, "", id); id += 0
            if (id > cutoff) next
            if      (index($2, "\"op\":\"r\"")) { r++; sum += id }
            else if (index($2, "\"op\":\"c\"")) { c++; sum += id }
            else if (index($2, "\"op\":\"u\"")) u++
            else bad++ }
        END { printf "%.0f %.0f %.0f %.0f %.0f\n", r, c, u, sum, bad + want - seen }' > "/tmp/out$p" &
done < /tmp/end
wait
cat /tmp/out*
SH
)
    read -r r c u sum bad < <(awk '{r+=$1; c+=$2; u+=$3; s+=$4; b+=$5}
        END {printf "%.0f %.0f %.0f %.0f %.0f\n", r, c, u, s, b}' <<< "$out")
    printf '토픽: r=%s c=%s u=%s | 못 읽은/알 수 없는 메시지=%s\n' "$r" "$c" "$u" "$bad"
    printf '토픽 r+c = %s (tx_id 합 %s)\n' "$((r + c))" "$sum"
    printf 'payments = %s (tx_id 합 %s), tx_id <= %s\n' "$db_n" "$db_sum" "$CUTOFF"
    if [ "$((r + c))" = "$db_n" ] && [ "$sum" = "$db_sum" ] && [ "$bad" = 0 ]; then echo "결과: OK"
    else echo "결과: CHECK"; return 1; fi
}

case "${1:-all}" in
    status)  check_status ;;
    samples) check_samples ;;
    count)   check_count ;;
    all)     check_status; check_samples; check_count ;;
    *)       sed -n '2,8p' "$0"; exit 1 ;;
esac
