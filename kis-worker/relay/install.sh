#!/usr/bin/env bash
# TICKR 토스 중계 서버 설치 (Oracle Cloud · Ubuntu)
#
# 하는 일: 이 서버를 "고정 IP 출구"로 만들어요.
#   Cloudflare Worker → (HTTPS, 중계 키 확인) → 이 서버 → openapi.tossinvest.com
# 토스증권은 등록된 허용 IP에서만 접속을 받는데, 이 서버의 IP는 바뀌지 않아요.
# 이 서버에는 토스 키를 저장하지 않아요. 요청을 그대로 전달만 해요.
#
# 실행:  curl -fsSL https://raw.githubusercontent.com/juj7673-lab/nagoya-trip/main/kis-worker/relay/install.sh | sudo bash
# 다시 실행해도 안전해요 (중계 키는 그대로 유지돼요).
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "관리자 권한이 필요해요. 명령어 맨 끝을 '| sudo bash' 로 실행해 주세요."
  exit 1
fi
export DEBIAN_FRONTEND=noninteractive

echo "[1/5] 프로그램 설치 중 (1~2분 걸려요)..."
apt-get update -qq
apt-get install -y -qq caddy curl openssl >/dev/null

echo "[2/5] 서버 방화벽에서 80, 443 포트 열기..."
if command -v iptables >/dev/null 2>&1; then
  for port in 80 443; do
    iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p tcp --dport "$port" -j ACCEPT
  done
  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save >/dev/null 2>&1 || true
  elif [ -d /etc/iptables ]; then
    iptables-save > /etc/iptables/rules.v4 2>/dev/null || true
  fi
fi
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
fi

echo "[3/5] 중계 키 준비..."
KEYFILE=/etc/tickr-relay.key
if [ ! -s "$KEYFILE" ]; then
  (umask 077; openssl rand -hex 24 > "$KEYFILE")
fi
KEY=$(tr -d '[:space:]' < "$KEYFILE")

IP=$(curl -fsS -m 10 https://checkip.amazonaws.com | tr -d '[:space:]')
if ! echo "$IP" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
  echo "이 서버의 공용 IP를 확인하지 못했어요. 잠시 뒤 다시 실행해 주세요."
  exit 1
fi
HOST="${IP//./-}.sslip.io"   # 168.110.61.138 → 168-110-61-138.sslip.io (IP를 가리키는 무료 주소)

echo "[4/5] 중계 설정 쓰기..."
# $1 = 추가로 지울 헤더 줄, $2 = 실시간(웹소켓) 경로를 넣을지 (yes/no)
write_config() {
  local extra="$1" ws="$2" target="$3"
  {
    echo "# TICKR 토스 중계. install.sh가 만든 파일이에요."
    echo "$HOST {"
    echo "	@relay header X-Relay-Key \"$KEY\""
    echo "	handle @relay {"
    if [ "$ws" = "yes" ]; then
      # 실시간 시세(웹소켓)는 토스의 다른 주소로 보내요
      echo "		handle /ws/* {"
      echo "			reverse_proxy https://openapi-ws.tossinvest.com {"
      echo "				header_up Host {upstream_hostport}"
      echo "				header_up -X-Relay-Key"
      echo "				header_up -X-Forwarded-For"
      echo "				header_up -X-Forwarded-Proto"
      echo "				header_up -X-Forwarded-Host"
      echo "				header_up -Cdn-Loop"
      [ -n "$extra" ] && echo "				$extra"
      echo "			}"
      echo "		}"
    fi
    echo "		handle {"
    echo "			reverse_proxy https://openapi.tossinvest.com {"
    echo "				header_up Host {upstream_hostport}"
    echo "				header_up -X-Relay-Key"
    echo "				header_up -X-Forwarded-For"
    echo "				header_up -X-Forwarded-Proto"
    echo "				header_up -X-Forwarded-Host"
    echo "				header_up -Cdn-Loop"
    [ -n "$extra" ] && echo "				$extra"
    echo "			}"
    echo "		}"
    echo "	}"
    echo "	handle {"
    echo "		respond \"forbidden\" 403"
    echo "	}"
    echo "}"
  } > "$target"
}
# 새 설정을 임시 파일에 쓰고, 검사를 통과한 것만 실제 설정으로 바꿔요 (실패해도 기존 설정은 그대로)
NEW=/etc/caddy/Caddyfile.new
WS_OK=no
CHOSEN=""
for try in "header_up -Cf-*|yes" "|yes" "header_up -Cf-*|no" "|no"; do
  write_config "${try%%|*}" "${try##*|}" "$NEW"
  if caddy validate --config "$NEW" --adapter caddyfile >/tmp/tickr-caddy-validate.log 2>&1; then
    CHOSEN="$try"; WS_OK="${try##*|}"; break
  fi
done
if [ -z "$CHOSEN" ]; then
  echo "중계 설정에 오류가 있어요. 기존 설정은 그대로 뒀어요. 아래 내용을 Claude에게 보여 주세요:"
  tail -5 /tmp/tickr-caddy-validate.log
  rm -f "$NEW"
  exit 1
fi
[ -f /etc/caddy/Caddyfile ] && cp -f /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak
mv -f "$NEW" /etc/caddy/Caddyfile
chown root:caddy /etc/caddy/Caddyfile 2>/dev/null || true
chmod 640 /etc/caddy/Caddyfile
systemctl enable caddy >/dev/null 2>&1 || true
systemctl restart caddy

echo "[5/5] 동작 확인 (보안 인증서 발급에 1분쯤 걸릴 수 있어요)..."
CODE=000
BODY=""
for i in $(seq 1 30); do
  CODE=$(curl -s -m 10 -o /tmp/tickr-relay-test.txt -w '%{http_code}' -H "X-Relay-Key: $KEY" "https://$HOST/api/v1/prices?symbols=005930" || true)
  if [ "$CODE" != "000" ]; then break; fi
  sleep 4
done
BODY=$(head -c 300 /tmp/tickr-relay-test.txt 2>/dev/null || true)
NOKEY=$(curl -s -m 10 -o /dev/null -w '%{http_code}' "https://$HOST/api/v1/prices?symbols=005930" || true)

echo
echo "=================================================="
if [ "$CODE" = "000" ]; then
  echo " 아직 밖에서 접속이 안 돼요."
  echo " Oracle 콘솔의 보안 목록(Security List)에서 80, 443 포트를"
  echo " 열었는지 확인한 뒤, 이 명령어를 한 번 더 실행해 주세요."
  echo " (서버 IP: $IP)"
  echo "=================================================="
  exit 1
fi
echo " 설치 완료!"
echo
echo " 서버 IP      : $IP   ← 토스증권 허용 IP에 등록할 주소"
echo " 중계 주소    : https://$HOST"
echo " 중계 키      : $KEY"
echo
echo " 토스 서버 응답: HTTP $CODE $BODY"
echo " 키 없이 접속  : HTTP $NOKEY (403이면 정상)"
if [ "$WS_OK" = "yes" ]; then echo " 실시간 경로   : 준비됨"; else echo " 실시간 경로   : 설정하지 못했어요 (Claude에게 알려 주세요)"; fi
echo
case "$BODY" in
  *ip-not-allowed*|*"IP address not allowed"*|*access_denied*)
    echo " → 토스가 아직 이 IP를 모른대요. 토스증권 설정 > Open API >"
    echo "   허용 IP 관리에 $IP 를 등록해 주세요." ;;
  *)
    echo " → 중계 서버가 토스까지 잘 연결돼요." ;;
esac
echo
echo " 다음 단계: 연결 페이지를 열고 위의 '중계 키'와 토스 키를 붙여 넣으세요."
echo "   https://tickr-kis.juj7673.workers.dev/setup"
echo " 중계 키는 비밀번호처럼 다뤄 주세요. 채팅에는 올리지 마세요."
echo "=================================================="
