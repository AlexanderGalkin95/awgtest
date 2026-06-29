C=amnezia-awg2   # ← для второго контейнера поставь amnezia-awg

# авто-определяем путь конфига и имя интерфейса (на awg2 может отличаться)
CONF=$(docker exec $C sh -c "grep -rl 'ListenPort' /opt/amnezia 2>/dev/null | head -n1")
IFACE=$(docker exec $C awg show interfaces | awk '{print $1; exit}')
echo "conf=$CONF  iface=$IFACE"

SERVER_PUB=$(docker exec $C awg show $IFACE public-key)

# ВСЕ параметры обфускации из [Interface], кроме служебных строк
OBF=$(docker exec $C sh -c "awk '/^\[Interface\]/{f=1;next} /^\[/{f=0} f && NF' $CONF" \
  | grep -viE '^(#|Address|ListenPort|PrivateKey|PublicKey|Post(Up|Down)|Pre(Up|Down)|Table|MTU|DNS|SaveConfig)')

ADDR=$(docker exec $C sh -c "grep -m1 '^Address' $CONF" | grep -oE '[0-9.]+' | head -n1)
BASE=${ADDR%.*}

# свободный IP в подсети
USED=$(docker exec $C awg show $IFACE allowed-ips | grep -oE "$BASE\.[0-9]+")
N=2; while echo "$USED" | grep -qx "$BASE.$N"; do N=$((N+1)); done
CLIENT_IP="$BASE.$N"

# ключи клиента
CLIENT_PRIV=$(docker exec $C awg genkey)
CLIENT_PUB=$(echo "$CLIENT_PRIV" | docker exec -i $C awg pubkey)

# добавляем peer вживую + в файл (переживёт рестарт)
docker exec $C awg set $IFACE peer $CLIENT_PUB allowed-ips $CLIENT_IP/32
docker exec $C sh -c "printf '\n[Peer]\nPublicKey = $CLIENT_PUB\nAllowedIPs = $CLIENT_IP/32\n' >> $CONF"

# endpoint
SERVER_IP=$(curl -4 -s ifconfig.me)
PORT=$(docker port $C 2>/dev/null | grep -oE '[0-9]+$' | head -n1)
[ -z "$PORT" ] && PORT=$(docker exec $C awg show $IFACE listen-port)

cat > /root/awg-client.conf <<EOF
[Interface]
Address = $CLIENT_IP/32
DNS = 1.1.1.1
PrivateKey = $CLIENT_PRIV
$OBF

[Peer]
PublicKey = $SERVER_PUB
Endpoint = $SERVER_IP:$PORT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

echo "OK → IP $CLIENT_IP, endpoint $SERVER_IP:$PORT"
