#!/bin/bash
# 功夫豬點餐系統 — 台灣正式服 Nginx + HTTPS 一鍵設定（gfz.yukiomi.cn）
# 前置條件：服務已裝好（現在是 80 端口直接跑），且 gfz.yukiomi.cn 的 DNS 已指向本伺服器（103.159.207.147），等 DNS 生效後再跑。
# 用法（以 root 身份）：curl -fsSL https://cdn.jsdelivr.net/gh/lilang1999/gongfu-zhu-updates@main/setup-nginx-https.sh | bash
# 會做：先檢查服務和 DNS，再把點餐服務從 80 移回內部 1001（對外看不見），
#       裝 Nginx + Certbot、申請 Let's Encrypt 免費證書、80 跳 HTTPS、443 代理到本機 1001（SSE 不緩存）、驗證。
set -e
DOMAIN="gfz.yukiomi.cn"
APP_PORT="1001"

echo "=== 1/6 檢查點餐服務 ==="
if curl -fsS "http://127.0.0.1:80/api/health" >/dev/null 2>&1; then
  echo "點餐服務正常（本機 80）。"
elif curl -fsS "http://127.0.0.1:${APP_PORT}/api/health" >/dev/null 2>&1; then
  echo "點餐服務正常（本機 ${APP_PORT}）。"
else
  echo "錯誤：本機 80 和 ${APP_PORT} 的點餐服務都沒反應，請先檢查服務狀態。"
  exit 1
fi
SERVER_IP="$(curl -fsSL --max-time 15 https://ifconfig.me 2>/dev/null || curl -fsSL --max-time 15 https://api.ipify.org 2>/dev/null || echo "")"
DOMAIN_IP="$(getent hosts "$DOMAIN" | awk '{print $1}' | head -1)"
echo "本機公網 IP：${SERVER_IP}；${DOMAIN} 解析到：${DOMAIN_IP}"
if [ -n "$SERVER_IP" ] && [ "$DOMAIN_IP" != "$SERVER_IP" ]; then
  echo "錯誤：${DOMAIN} 還沒指向這台伺服器（或 DNS 還沒生效），請先去改 DNS，等解析到 ${SERVER_IP} 再跑這個腳本。"
  exit 1
fi

echo "=== 2/6 把點餐服務移回內部 1001（騰出 80 給 Nginx，對外看不見 1001） ==="
sed -i 's/Environment=PORT=[0-9]*/Environment=PORT=1001/' /etc/systemd/system/gongfu-zhu.service
systemctl daemon-reload
systemctl restart gongfu-zhu
sleep 3
curl -fsS "http://127.0.0.1:${APP_PORT}/api/health" >/dev/null
echo "點餐服務已在內部 ${APP_PORT} 運行。"

echo "=== 3/6 安裝 Nginx + Certbot ==="
apt-get update
apt-get install -y nginx python3-certbot-nginx
systemctl stop apache2 2>/dev/null || true
systemctl disable apache2 2>/dev/null || true

echo "=== 4/6 先起一個臨時 80 端口設定（只為了讓 Certbot 驗證域名） ==="
mkdir -p /var/www/html
cat > /etc/nginx/sites-available/gongfu-zhu <<'EOF'
server {
    listen 80;
    server_name gfz.yukiomi.cn;
    location /.well-known/acme-challenge/ {
        root /var/www/html;
    }
    location / {
        return 404;
    }
}
EOF
ln -sf /etc/nginx/sites-available/gongfu-zhu /etc/nginx/sites-enabled/gongfu-zhu
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx

echo "=== 5/6 申請 Let's Encrypt 證書 ==="
certbot certonly --webroot -w /var/www/html -d "$DOMAIN" --non-interactive --agree-tos --register-unsafely-without-email

echo "=== 6/6 寫入正式設定（80 跳 HTTPS、443 代理到點餐服務）並驗證 ==="
cat > /etc/nginx/sites-available/gongfu-zhu <<'EOF'
server {
    listen 80;
    server_name gfz.yukiomi.cn;
    location /.well-known/acme-challenge/ {
        root /var/www/html;
    }
    location / {
        return 301 https://$host$request_uri;
    }
}

server {
    listen 443 ssl;
    server_name gfz.yukiomi.cn;
    ssl_certificate /etc/letsencrypt/live/gfz.yukiomi.cn/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/gfz.yukiomi.cn/privkey.pem;
    location / {
        proxy_pass http://127.0.0.1:1001;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Connection '';
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 86400;
        proxy_send_timeout 86400;
    }
}
EOF
nginx -t
systemctl reload nginx
echo "HTTPS 健康檢查："
curl -fsSL --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/api/health"; echo
echo "版本："
curl -fsSL --resolve "${DOMAIN}:443:127.0.0.1" "https://${DOMAIN}/api/version"; echo
echo ""
echo "=== 完成 ==="
echo "客人點餐：https://${DOMAIN}/"
echo "前台：    https://${DOMAIN}/front"
echo "對外沒有端口，內部 1001 看不見；80 會自動跳到 HTTPS；證書到期前會自動續期。"
echo "注意：桌號二維碼要重印，換成 https://gfz.yukiomi.cn/?table=A1 這種地址。"
