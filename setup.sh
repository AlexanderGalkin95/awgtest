#!/usr/bin/env bash
# Генератор клиентских конфигов AmneziaWG из уже развёрнутого Docker-контейнера.
# Запуск:  bash newclient.sh   (именно bash, не sh — используются массивы)

OUTDIR=/root/awg-clients
mkdir -p "$OUTDIR"

command -v qrencode >/dev/null 2>&1 || apt-get install -y qrencode >/dev/null 2>&1 || true

echo "=== Генератор клиентов AmneziaWG ==="

# ── выбор контейнера ───────────────────────────────────────────────
mapfile -t CONTS < <(docker ps --format '{{.Names}}' | grep -iE 'awg|wireguard' || true)
if [ "${#CONTS[@]}" -eq 0 ]; then
  echo "Не нашёл запущенных контейнеров AmneziaWG/WireGuard (docker ps)."; exit 1
fi
echo "Контейнеры:"
i=1; for c in "${CONTS[@]}"; do echo "  $i) $c"; i=$((i+1)); done
read -rp "Выбери контейнер [1-${#CONTS[@]}] (по умолчанию 1): " ci
ci=${ci:-1}
C="${CONTS[$((ci-1))]}"
[ -z "$C" ] && { echo "Неверный выбор."; exit 1; }
echo "→ Контейнер: $C"

# ── инструмент и пути внутри контейнера ────────────────────────────
if docker exec "$C" sh -c 'command -v awg' >/dev/null 2>&1; then WG=awg; else WG=wg; fi
CONF=$(docker exec "$C" sh -c "grep -rl 'ListenPort' /opt/amnezia 2>/dev/null | head -n1")
IFACE=$(docker exec "$C" $WG show interfaces 2>/dev/null | awk '{print $1; exit}')
if [ -z "$CONF" ] || [ -z "$IFACE" ]; then
  echo "Не смог определить конфиг/интерфейс внутри $C."; exit 1
fi
echo "→ conf=$CONF  iface=$IFACE  tool=$WG"

SERVER_PUB=$(docker exec "$C" $WG show "$IFACE" public-key)

# все параметры обфускации из серверного [Interface] (Jc/S/H + для AWG2 I1..I5, Itime и т.д.)
OBF=$(docker exec "$C" sh -c "awk '/^\[Interface\]/{f=1;next} /^\[/{f=0} f && NF' '$CONF'" \
  | grep -viE '^(#|Address|ListenPort|PrivateKey|PublicKey|Post(Up|Down)|Pre(Up|Down)|Table|MTU|DNS|SaveConfig)' \
  || true)

ADDR=$(docker exec "$C" sh -c "grep -m1 '^Address' '$CONF'" | grep -oE '[0-9.]+' | head -n1)
BASE=${ADDR%.*}
SERVER_IP=$(curl -4 -s ifconfig.me)
PORT=$(docker port "$C" 2>/dev/null | grep -oE '[0-9]+$' | head -n1)
[ -z "$PORT" ] && PORT=$(docker exec "$C" $WG show "$IFACE" listen-port)
echo "→ endpoint=$SERVER_IP:$PORT"
echo

# ── параметры от пользователя ──────────────────────────────────────
read -rp "Сколько клиентов создать? (по умолчанию 1): " COUNT
COUNT=${COUNT:-1}
case "$COUNT" in (*[!0-9]*|"") echo "Нужно число."; exit 1;; esac

read -rp "Метка/имя устройства (по умолчанию client): " LABEL
LABEL=${LABEL:-client}
LABEL=$(echo "$LABEL" | tr ' /' '__')

echo "Формат вывода:"
echo "  1) .conf  — для приложения AmneziaWG (и импорта в AmneziaVPN как native config)"
echo "  2) vpn:// — родной ключ приложения AmneziaVPN (.vpn, импорт в один тап)"
echo "  3) оба"
read -rp "Выбор [1-3] (по умолчанию 3): " FMT
FMT=${FMT:-3}

# ── энкодер vpn:// (создаём один раз) ──────────────────────────────
if [ "$FMT" = "2" ] || [ "$FMT" = "3" ]; then
  command -v python3 >/dev/null 2>&1 || apt-get install -y python3 >/dev/null 2>&1
  cat > "$OUTDIR/_mkvpn.py" <<'PY'
import sys, json, zlib, base64, struct
conf = open(sys.argv[1]).read()
host, port, name = sys.argv[2], sys.argv[3], sys.argv[4]
inner = json.dumps({"config": conf})
outer = {
    "containers": [{
        "container": "amnezia-awg",
        "awg": {
            "isThirdPartyConfig": True,
            "last_config": inner,
            "port": port,
            "transport_proto": "udp",
        },
    }],
    "defaultContainer": "amnezia-awg",
    "description": name,
    "hostName": host,
}
data = json.dumps(outer).encode()
blob = struct.pack(">I", len(data)) + zlib.compress(data, 8)
print("vpn://" + base64.urlsafe_b64encode(blob).decode().rstrip("="))
PY
fi

# ── цикл создания ──────────────────────────────────────────────────
for n in $(seq 1 "$COUNT"); do
  # свободный IP (учитывает только что добавленных — peers ставим сразу)
  USED=$(docker exec "$C" $WG show "$IFACE" allowed-ips 2>/dev/null | grep -oE "$BASE\.[0-9]+" || true)
  k=2; while echo "$USED" | grep -qx "$BASE.$k"; do k=$((k+1)); done
  CIP="$BASE.$k"

  CPRIV=$(docker exec "$C" $WG genkey)
  CPUB=$(echo "$CPRIV" | docker exec -i "$C" $WG pubkey)

  # добавляем peer вживую + дописываем в файл (переживёт рестарт контейнера)
  docker exec "$C" $WG set "$IFACE" peer "$CPUB" allowed-ips "$CIP/32"
  docker exec "$C" sh -c "printf '\n[Peer]\nPublicKey = $CPUB\nAllowedIPs = $CIP/32\n' >> '$CONF'"

  NAME="$LABEL-$CIP"
  CONF_FILE="$OUTDIR/$NAME.conf"
  cat > "$CONF_FILE" <<EOF
[Interface]
Address = $CIP/32
DNS = 1.1.1.1
PrivateKey = $CPRIV
$OBF

[Peer]
PublicKey = $SERVER_PUB
Endpoint = $SERVER_IP:$PORT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

  echo
  echo "════════ Клиент $n: $NAME ($CIP) ════════"
  [ "$FMT" = "1" ] || [ "$FMT" = "3" ] && echo "[.conf] $CONF_FILE"

  VPN_FILE=""
  if [ "$FMT" = "2" ] || [ "$FMT" = "3" ]; then
    VPN_FILE="$OUTDIR/$NAME.vpn"
    python3 "$OUTDIR/_mkvpn.py" "$CONF_FILE" "$SERVER_IP" "$PORT" "$NAME" > "$VPN_FILE"
    echo "[.vpn ] $VPN_FILE"
  fi

  if command -v qrencode >/dev/null 2>&1; then
    if [ -n "$VPN_FILE" ]; then
      echo "— QR (vpn:// для AmneziaVPN):"
      qrencode -t ANSIUTF8 < "$VPN_FILE"
    else
      echo "— QR (.conf для AmneziaWG):"
      qrencode -t ANSIUTF8 < "$CONF_FILE"
    fi
  fi
done

echo
echo "Готово. Папка с файлами: $OUTDIR"
ls -lt "$OUTDIR"/*.conf "$OUTDIR"/*.vpn 2>/dev/null | head -n 20
echo "Список peers на сервере: docker exec $C $WG show $IFACE"
