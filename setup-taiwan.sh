#!/bin/bash
# 功夫豬點餐系統 — 台灣新伺服器一鍵安裝（v2.24）
# 用法（以 root 身份，在新伺服器上執行）：
#   curl -fsSL https://cdn.jsdelivr.net/gh/lilang1999/gongfu-zhu-updates@main/setup-taiwan.sh | bash
# 會做：裝 Node 22 + unzip、下載 v2.24 包並驗 SHA-256、解壓到 /opt/gongfu-zhu、
#       跑 install.sh 建 systemd 服務、把端口改成 1001（跟二維碼一致）、啟動、驗證。
set -e
echo "=== 1/6 安裝 Node.js 22 + unzip ==="
apt-get update
apt-get install -y ca-certificates curl gnupg unzip
if ! command -v node >/dev/null 2>&1; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y nodejs
fi
echo "Node.js：$(node --version)"

echo "=== 2/6 下載 v2.24 安裝包 ==="
ZIP_URL="https://cdn.jsdelivr.net/gh/lilang1999/gongfu-zhu-updates@main/gongfu-zhu-deploy-v2.24.zip"
SHA_EXPECTED="9c3bab2a1976ac085b98daf0ccbe7047a23e320a419b1f7b6f3e9048eb67b894"
cd /tmp
curl -fsSL -o gongfu-zhu-deploy-v2.24.zip "$ZIP_URL"
echo "$SHA_EXPECTED  gongfu-zhu-deploy-v2.24.zip" | sha256sum -c -
echo "校驗通過"

echo "=== 3/6 解壓到 /opt/gongfu-zhu ==="
mkdir -p /opt/gongfu-zhu
unzip -o gongfu-zhu-deploy-v2.24.zip -d /opt/gongfu-zhu
rm -f gongfu-zhu-deploy-v2.24.zip

echo "=== 4/6 執行 install.sh（建立 systemd 服務） ==="
cd /opt/gongfu-zhu
chmod +x install.sh
./install.sh

echo "=== 5/6 端口改成 1001（跟二維碼一致） ==="
sed -i 's/Environment=PORT=990/Environment=PORT=1001/' /etc/systemd/system/gongfu-zhu.service
systemctl daemon-reload
systemctl restart gongfu-zhu
sleep 3

echo "=== 6/6 驗證 ==="
systemctl status gongfu-zhu --no-pager | head -5 || true
echo "健康檢查："
curl -s http://localhost:1001/api/health; echo
echo "版本："
curl -s http://localhost:1001/api/version; echo
echo ""
echo "=== 完成 ==="
echo "客人點餐：http://103.159.207.147:1001/"
echo "前台：    http://103.159.207.147:1001/front"
echo "注意：這是新裝的空菜單（46 道基礎菜），舊伺服器的菜單、訂單、前台密碼還要另外搬過來。"
