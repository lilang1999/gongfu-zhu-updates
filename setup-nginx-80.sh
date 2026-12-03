#!/bin/bash
# 功夫豬點餐系統 — 台灣新伺服器 Nginx 80 端口設定（先用 IP，不用域名、不用 HTTPS）
# 前置條件：已跑過 setup-taiwan.sh（服務在 1001 端口正常運行）。
# 用法（以 root 身份）：curl -fsSL https://cdn.jsdelivr.net/gh/lilang1999/gongfu-zhu-updates@main/setup-nginx-80.sh | bash
# 會做：裝 Nginx、80 端口反向代理到本機 1001（SSE 不緩存）、驗證。
# 之後客人直接用 http://103.159.207.147/ 點餐，不用加 :1001。
# 以後有了域名，再跑 setup-nginx-https.sh 升級成 HTTPS。
set -e
APP_PORT="1001"

echo "=== 1/3 檢查前置條件 ==="
if ! curl -fsS "http://127.0.0.1:${APP_PORT}/api/health" >/dev/null 2>&1; then
  echo "錯誤：本機 ${APP_PORT} 端口的點餐服務沒反應，請先跑 setup-taiwan.sh 把服務裝好再回來。"
  exit 1
fi
echo "點餐服務正常（本機 ${APP_PORT}）。"

echo "=== 2/3 安裝 Nginx 並寫入 80 端口設定 ==="
apt-get update
apt-get install -y nginx
systemctl stop apache2 2>/dev/null || true
systemctl disable apache2 2>/dev/null || true
cat > /etc/nginx/sites-available/gongfu-zhu <<'EOF'
server {
    listen 80 default_server;
    server_name _;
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
ln -sf /etc/nginx/sites-available/gongfu-zhu /etc/nginx/sites-enabled/gongfu-zhu
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx
systemctl enable nginx 2>/dev/null || true

echo "=== 3/3 驗證 ==="
echo "健康檢查（經 80 端口）："
curl -fsSL "http://127.0.0.1/api/health"; echo
echo "版本："
curl -fsSL "http://127.0.0.1/api/version"; echo
echo ""
echo "=== 完成 ==="
echo "客人點餐：http://103.159.207.147/"
echo "前台：    http://103.159.207.147/front"
echo "舊地址 http://103.159.207.147:1001/ 照樣能用；以後有了域名再跑 setup-nginx-https.sh 升級 HTTPS。"
