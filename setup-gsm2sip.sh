#!/bin/bash
# setup-gsm2sip.sh — 旧手机 GSM 网关服务器一键安装
# ============================================================
# 用途：在台湾 VPS（Ubuntu 24.04，IP 103.159.207.147）上装好
#   1) Asterisk 20（PJSIP）：GT5 手机（gsm2sip）+ iPhone（Linphone）
#      + 网页电话（101）三方互通，电话走 GSM，短信走 SIP MESSAGE
#   2) ws-scrcpy-web：手机屏幕远程控制（走 ADB）
#   3) 统一网页控制台：拨号盘 + 短信收发 + 手机屏幕，三合一
#
# 运行方法（在 VPS 上以 root 身份，在 Termius 里执行）：
#   bash setup-gsm2sip.sh
#   （将来上传到 GitHub 后也可以用一键命令，见 README）
#
# 重要：这个脚本不会动功夫豬（/opt/gongfu-zhu、Nginx 80/443 的主站）。
#   新服务只用高位端口（5060、8080、8081、8000、8088/8089），
#   Nginx 只在备份 + nginx -t 通过的前提下才加一个 /gateway/ 入口，
#   加失败会自动还原，功夫豬不受影响。
#
# 旧手机：Realme GT5（RMX3823），Android 16，已 root，
#   gsm2sip Magisk 模块已刷，已设为默认电话应用。
#   SIM：18808580109，国际格式 +8618808580109。
#   音频策略已验证：incall_music_uplink + Telephony Tx 都有。
#
# 版本：v1.1.0（一键更新：控制台里点“检查更新”就能装新版，
#   和功夫豬的推送更新一样，见 README 第十节）。
#   控制台源码的事实来源是 src/server.js、src/index.html、src/sms-store.py，
#   改源码只改 src/，再跑 python3 sync-setup.py 同步进这个脚本。
#
# 本脚本可重复跑（幂等）：已装的会跳过，配置文件会先备份再覆盖。
set -euo pipefail

# ================= 0. 密码与号码（装好后照着填 App，改密码请改这里） =================
# 注意：改了这里要重跑脚本（会重写 Asterisk 配置并重启），App 里也要跟着改。
# 密码不在仓库里写死：第一次跑时现场生成，存在 /root/gsm2sip-credentials.txt，
# 跑完脚本会打印出来，你再填到 App 里。已生成的密码重跑不会变。
SIM_NUMBER="+8618808580109"          # gsm2sip 里 Own Number 填这个
SIM_DIGITS="8618808580109"
VPS_IP="103.159.207.147"
DOMAIN="gfz.yukiomi.cn"
GW_USER="gateway-gw1"                 # gsm2sip 的 SIP 用户名
IPHONE_USER="100"                     # Linphone 的 SIP 用户名
WEB_USER="101"                        # 网页电话（JsSIP）的 SIP 用户名
AMI_USER="dashboard"                  # 控制台后端连 Asterisk 的 AMI 用户
CRED_FILE="/root/gsm2sip-credentials.txt"
if [ -f "$CRED_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CRED_FILE"
else
  GW_PASS="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)"
  IPHONE_PASS="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)"
  WEB_PASS="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)"
  AMI_PASS="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)"
  cat > "$CRED_FILE" <<EOF
GW_PASS="$GW_PASS"
IPHONE_PASS="$IPHONE_PASS"
WEB_PASS="$WEB_PASS"
AMI_PASS="$AMI_PASS"
EOF
  chmod 600 "$CRED_FILE"
fi
DASH_PORT="8081"                      # 控制台本机端口（Nginx / 8080 对外）
SCREEN_PORT="8000"                    # ws-scrcpy 本机端口
NGINX_DASH_PORT="8080"                # 控制台对外端口（不用 Nginx 也能直接访问）
GW_VERSION="1.1.0"                    # 控制台版本（更新包 version.json 里的版本要和这个一致）
UPDATE_MANIFEST_URL="https://cdn.jsdelivr.net/gh/lilang1999/gongfu-zhu-updates@main/gsm2sip-manifest.json"
AST_SMS_DIR="/var/lib/asterisk/sms"
DASH_DIR="/opt/gsm2sip-dashboard"
SCREEN_DIR="/opt/ws-scrcpy"

log()  { echo "=== $* ==="; }
warn() { echo "!!! WARNING: $*" >&2; }
backup_file() {
  # backup_file <path>：文件存在就备份一份带时间戳的副本
  if [ -f "$1" ]; then
    cp -a "$1" "$1.bak-$(date +%Y%m%d-%H%M%S)"
    echo "已备份 $1"
  fi
}

# ================= 1. 检查身份与系统 =================
log "1/9 检查运行环境"
if [ "$(id -u)" -ne 0 ]; then
  echo "请用 root 跑这个脚本（Termius 里用 root 登录，或前面加 sudo）" >&2
  exit 1
fi
if [ ! -f /etc/os-release ] || ! grep -q 'Ubuntu 24.04' /etc/os-release; then
  warn "不是 Ubuntu 24.04，继续装也可能行，但没验证过"
fi
export DEBIAN_FRONTEND=noninteractive

# ================= 2. 装基础包 + Node 22 + Asterisk =================
log "2/9 安装基础包、Node.js、Asterisk"
apt-get update -y
apt-get install -y ca-certificates curl gnupg git unzip jq python3 \
  android-tools-adb ufw build-essential

if ! command -v node >/dev/null 2>&1; then
  log "装 Node.js 22（控制台和 ws-scrcpy 要用）"
  mkdir -p /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt-get update -y
  apt-get install -y nodejs
else
  log "Node 已装：$(node --version)，跳过"
fi

if ! command -v asterisk >/dev/null 2>&1; then
  log "装 Asterisk 20（apt 自带版）"
  apt-get install -y asterisk
else
  log "Asterisk 已装：$(asterisk -V 2>/dev/null || true)，跳过"
fi
systemctl enable asterisk >/dev/null 2>&1 || true

if ! command -v nginx >/dev/null 2>&1; then
  warn "没找到 nginx（功夫豬应该已经装了），先装一个，功夫豬的站点配置不会被动"
  apt-get install -y nginx
fi

mkdir -p "$AST_SMS_DIR"
chown -R asterisk:asterisk "$AST_SMS_DIR" 2>/dev/null || true
chmod 750 "$AST_SMS_DIR"

# ================= 3. 写 Asterisk 配置 =================
log "3/9 写 Asterisk 配置（PJSIP + 拨号规则 + 短信路由）"
mkdir -p /etc/asterisk
backup_file /etc/asterisk/pjsip.conf
backup_file /etc/asterisk/extensions.conf
backup_file /etc/asterisk/http.conf
backup_file /etc/asterisk/manager.conf
backup_file /etc/asterisk/rtp.conf

# ---- pjsip.conf：三个端点 ----
# 说明：网关来电的 From 是 GSM 主叫号码，不是 gateway-gw1。
#   Asterisk 会先回 401，网关带上账号密码重发，PJSIP 按认证用户名
#   认出是 gateway-gw1，所以不用给网关绑固定 IP。
cat > /etc/asterisk/pjsip.conf <<'PJSIP_EOF'
; pjsip.conf — 由 setup-gsm2sip.sh 生成
; 端点：gateway-gw1（GT5 手机）/ 100（iPhone Linphone）/ 101（网页电话）

[global]
type=global
endpoint_identifier_order=ip,username,auth_username
user_agent=Asterisk-GW

[transport-udp]
type=transport
protocol=udp
bind=0.0.0.0:5060

[transport-ws]
type=transport
protocol=ws
bind=0.0.0.0:8088

; ---- 网关：GT5 手机（gsm2sip）----
[gateway-gw1]
type=endpoint
context=gateway-incoming
disallow=all
allow=g722,ulaw,alaw
auth=gateway-gw1-auth
aors=gateway-gw1
transport=transport-udp
direct_media=no
dtmf_mode=rfc4733
rtp_symmetric=yes
force_rport=yes
rewrite_contact=yes
message_context=sms-incoming

[gateway-gw1-auth]
type=auth
auth_type=userpass
username=gateway-gw1
password=__GW_PASS__

[gateway-gw1]
type=aor
max_contacts=1
remove_existing=yes
qualify_frequency=30

; ---- iPhone：Linphone（分机 100）----
[100]
type=endpoint
context=internal
disallow=all
allow=g722,ulaw,alaw
auth=100-auth
aors=100
direct_media=no
dtmf_mode=rfc4733
rtp_symmetric=yes
force_rport=yes
rewrite_contact=yes
message_context=sms-out

[100-auth]
type=auth
auth_type=userpass
username=100
password=__IPHONE_PASS__

[100]
type=aor
max_contacts=2
remove_existing=yes
qualify_frequency=30

; ---- 网页电话：JsSIP（分机 101）----
[101]
type=endpoint
context=internal
disallow=all
allow=g722,ulaw,alaw
auth=101-auth
aors=101
direct_media=no
dtmf_mode=rfc4733
rtp_symmetric=yes
force_rport=yes
rewrite_contact=yes
message_context=sms-out
webrtc=yes
dtls_auto_generate_cert=yes
ice_support=yes
media_use_received_transport=yes

[101-auth]
type=auth
auth_type=userpass
username=101
password=__WEB_PASS__

[101]
type=aor
max_contacts=2
remove_existing=yes
qualify_frequency=30
PJSIP_EOF

# 有 Let's Encrypt 证书（功夫豬的）才加 WSS，否则网页电话用 WS
CERT_FILE="/etc/letsencrypt/live/${DOMAIN}/fullchain.pem"
KEY_FILE="/etc/letsencrypt/live/${DOMAIN}/privkey.pem"
if [ -f "$CERT_FILE" ] && [ -f "$KEY_FILE" ]; then
  cat >> /etc/asterisk/pjsip.conf <<PJSIP_TLS_EOF

[transport-wss]
type=transport
protocol=wss
bind=0.0.0.0:8089
cert_file=${CERT_FILE}
priv_key_file=${KEY_FILE}
PJSIP_TLS_EOF
  echo "已加 WSS（8089），用功夫豬的证书"
else
  echo "没找到 ${CERT_FILE}，先不配 WSS（网页电话用 WS，见 README）"
fi
sed -i "s/__GW_PASS__/${GW_PASS}/g; s/__IPHONE_PASS__/${IPHONE_PASS}/g; s/__WEB_PASS__/${WEB_PASS}/g" /etc/asterisk/pjsip.conf

# ---- extensions.conf：拨号 + 短信 ----
cat > /etc/asterisk/extensions.conf <<'EXT_EOF'
; extensions.conf — 由 setup-gsm2sip.sh 生成
[general]
static=yes
writeprotect=no

[gateway-incoming]
; 手机来电：Request-URI 是 SIM 号码，From 是 GSM 主叫。
; 同时振 iPhone（100）和网页电话（101）。
exten => _+86X.,1,NoOp(Inbound GSM call for ${EXTEN} from ${CALLERID(num)})
 same => n,Dial(PJSIP/100&PJSIP/101,60,tT)
 same => n,Hangup()

[internal]
; iPhone / 网页电话外呼：经 GSM 网关打出去。
; X-GSM-Forward 告诉网关要拨哪个号。
exten => _+86X.,1,NoOp(Outbound via GSM gateway to ${EXTEN})
 same => n,Set(PJSIP_HEADER(add,X-GSM-Forward)=${EXTEN})
 same => n,Dial(PJSIP/gateway-gw1/${EXTEN},60,tT)
 same => n,Hangup()
; 0 开头的国内号也行，自动补 +86
exten => _0X.,1,NoOp(Outbound via GSM gateway to ${EXTEN})
 same => n,Set(PJSIP_HEADER(add,X-GSM-Forward)=+86${EXTEN:1})
 same => n,Dial(PJSIP/gateway-gw1/+86${EXTEN:1},60,tT)
 same => n,Hangup()
; 内部分机互打
exten => 100,1,Dial(PJSIP/100,30,tT)
 same => n,Hangup()
exten => 101,1,Dial(PJSIP/101,30,tT)
 same => n,Hangup()
; 回声测试（拨 *43，听到自己说话就说明语音通了）
exten => *43,1,Answer()
 same => n,Echo()
 same => n,Hangup()

[sms-incoming]
; 网关 -> 服务器：MESSAGE 的 Request-URI 是 SIM 号码。
; 存一份到文件（控制台读），再转发给 iPhone 和网页电话。
exten => _+86X.,1,NoOp(Incoming SMS for ${EXTEN} from ${MESSAGE(from)})
 same => n,System(/usr/bin/python3 /usr/local/bin/sms-store.py "${EXTEN}" "${MESSAGE(from)}" "${MESSAGE(body)}")
 same => n,MessageSend(PJSIP/100,${MESSAGE(from)},${MESSAGE(body)})
 same => n,MessageSend(PJSIP/101,${MESSAGE(from)},${MESSAGE(body)})
 same => n,Hangup()

[sms-out]
; iPhone / 网页电话 -> 网关：MESSAGE 的 Request-URI 就是收件人号码。
exten => _+86X.,1,NoOp(Outgoing SMS to ${EXTEN} from ${MESSAGE(from)})
 same => n,MessageSend(PJSIP/gateway-gw1/${EXTEN},${MESSAGE(from)},${MESSAGE(body)})
 same => n,Hangup()
EXT_EOF

# ---- http.conf：给网页电话的 WebSocket 用 ----
cat > /etc/asterisk/http.conf <<'HTTP_EOF'
; http.conf — 由 setup-gsm2sip.sh 生成
[general]
enabled=yes
bindaddr=0.0.0.0
bindport=8088
HTTP_EOF
if [ -f "$CERT_FILE" ] && [ -f "$KEY_FILE" ]; then
  cat >> /etc/asterisk/http.conf <<HTTP_TLS_EOF
tlsenable=yes
tlsbindaddr=0.0.0.0:8089
tlscertfile=${CERT_FILE}
tlsprivatekey=${KEY_FILE}
HTTP_TLS_EOF
fi

# ---- manager.conf：控制台后端（本机 AMI）----
cat > /etc/asterisk/manager.conf <<'MGR_EOF'
; manager.conf — 由 setup-gsm2sip.sh 生成（只监听本机，不对外）
[general]
enabled=yes
port=5038
bindaddr=127.0.0.1

[__AMI_USER__]
secret=__AMI_PASS__
deny=0.0.0.0/0.0.0.0
permit=127.0.0.1/255.255.255.255
read=call,system
write=call,message,system
MGR_EOF
sed -i "s/__AMI_USER__/${AMI_USER}/g; s/__AMI_PASS__/${AMI_PASS}/g" /etc/asterisk/manager.conf
chmod 640 /etc/asterisk/manager.conf
chown root:asterisk /etc/asterisk/manager.conf 2>/dev/null || true

# ---- rtp.conf：小范围端口，省资源 ----
cat > /etc/asterisk/rtp.conf <<'RTP_EOF'
; rtp.conf — 由 setup-gsm2sip.sh 生成
[general]
rtpstart=10000
rtpend=10100
icesupport=yes
stunaddr=stun.l.google.com:19302
RTP_EOF

# ---- sms-store.py：把收到的短信追加到 inbox.json ----
cat > /usr/local/bin/sms-store.py <<'PY_EOF'
#!/usr/bin/env python3
"""把 Asterisk 收到的短信追加到 /var/lib/asterisk/sms/inbox.json（JSON 数组）。
用法：sms-store.py <收件 SIM 号> <发件人> <短信内容>。失败也不报错退出，
不影响短信转发（转发是 dialplan 里另外的步骤）。"""
import sys, json, os, datetime
SMS_FILE = "/var/lib/asterisk/sms/inbox.json"
def main():
    if len(sys.argv) < 4:
        return
    to, frm, body = sys.argv[1], sys.argv[2], " ".join(sys.argv[3:])
    entry = {
        "to": to,
        "from": frm,
        "body": body,
        "time": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    try:
        os.makedirs(os.path.dirname(SMS_FILE), exist_ok=True)
        data = []
        if os.path.exists(SMS_FILE):
            with open(SMS_FILE, "r", encoding="utf-8") as f:
                try:
                    data = json.load(f)
                except Exception:
                    data = []
        data.append(entry)
        data = data[-200:]  # 只留最近 200 条
        tmp = SMS_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False)
        os.replace(tmp, SMS_FILE)
    except Exception:
        pass
if __name__ == "__main__":
    main()
PY_EOF
chmod +x /usr/local/bin/sms-store.py
touch "$AST_SMS_DIR/inbox.json" 2>/dev/null || true
[ -s "$AST_SMS_DIR/inbox.json" ] || echo "[]" > "$AST_SMS_DIR/inbox.json"
chown -R asterisk:asterisk "$AST_SMS_DIR" 2>/dev/null || true

# ---- 重启 Asterisk 并验证 ----
log "4/9 重启 Asterisk 并验证"
systemctl restart asterisk
sleep 3
asterisk -rx "core reload" >/dev/null 2>&1 || true
asterisk -rx "pjsip reload" >/dev/null 2>&1 || true
sleep 2
asterisk -rx "pjsip show endpoints" || warn "pjsip show endpoints 失败，看下面日志"

# ================= 5. 统一控制台（Node，无外部依赖） =================
log "5/9 安装统一控制台（拨号盘 + 短信 + 屏幕，三合一）"
mkdir -p "$DASH_DIR/public" "$DASH_DIR/data"
backup_file "$DASH_DIR/server.js"
backup_file "$DASH_DIR/public/index.html"
backup_file "$DASH_DIR/version.json"

cat > "$DASH_DIR/server.js" <<'JS_EOF'
// server.js — gsm2sip 统一控制台后端（只用 Node 内置模块，无 npm 依赖）
// 端口 8081（本机），Nginx 对外是 8080 或 https://gfz.yukiomi.cn/gateway/
// 功能：/api/status 查 Asterisk 和 ADB；/api/sms/* 收发短信（走 AMI）；
//       /api/adb/connect 让服务器连上手机的 ADB（屏幕要用）。
//       /api/version、/api/update/*：一键更新（和功夫豬一样的推送更新：
//       GitHub 上推新版 manifest，控制台里点一下就安装，不用再跑 Termius）。
const http = require('http');
const https = require('https');
const fs = require('fs');
const path = require('path');
const net = require('net');
const crypto = require('crypto');
const { exec } = require('child_process');

const PORT = 8081;
const HOST = '127.0.0.1';
const AMI_HOST = '127.0.0.1';
const AMI_PORT = 5038;
const AMI_USER = 'dashboard';
const AMI_PASS = '__AMI_PASS__';
const SMS_FILE = '/var/lib/asterisk/sms/inbox.json';
const GW_ENDPOINT = 'gateway-gw1';

// ---- 版本与更新（和功夫豬的更新流程一致）----
const VERSION_FILE = path.join(__dirname, 'version.json');
const BAKED_VERSION = '__VERSION__';   // 安装时 setup 脚本替换（只改这一行）
const UPDATE_MANIFEST_URL = process.env.UPDATE_MANIFEST_URL || '__MANIFEST_URL__';  // 安装时 setup 脚本替换（只改这一行），默认 jsDelivr
const MANIFEST_CACHE_MS = 2 * 60 * 1000;  // manifest 缓存 2 分钟
const MAX_ZIP_BYTES = 10 * 1024 * 1024;   // 更新包上限 10MB
const BACKUP_KEEP = 3;                    // 备份只留最近 3 份
const DASH_DIR = __dirname;
const BACKUP_ROOT = path.join(DASH_DIR, 'data');
const CRED_FILE = '/root/gsm2sip-credentials.txt';

function sendJson(res, code, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(body);
}
function readBody(req) {
  return new Promise((resolve) => {
    let data = '';
    req.on('data', (c) => { data += c; if (data.length > 200000) req.destroy(); });
    req.on('end', () => { try { resolve(JSON.parse(data || '{}')); } catch (e) { resolve({}); } });
  });
}
function run(cmd) {
  return new Promise((resolve) => {
    exec(cmd, { timeout: 20000 }, (err, stdout, stderr) => {
      resolve({ ok: !err, out: stdout || '', err: stderr || '' });
    });
  });
}
// AMI：登录后发一个 Action，等 Response 再断开
function amiAction(lines) {
  return new Promise((resolve) => {
    const sock = net.connect(AMI_PORT, AMI_HOST, () => {
      sock.write('Action: Login\r\nUsername: ' + AMI_USER + '\r\nSecret: ' + AMI_PASS + '\r\n\r\n');
    });
    let buf = '';
    let loggedIn = false;
    let done = false;
    const finish = (ok, msg) => {
      if (done) return; done = true;
      try { sock.write('Action: Logoff\r\n\r\n'); } catch (e) {}
      try { sock.destroy(); } catch (e) {}
      resolve({ ok, msg });
    };
    const timer = setTimeout(() => finish(false, 'AMI 超时'), 15000);
    sock.on('data', (chunk) => {
      buf += chunk.toString();
      if (!loggedIn) {
        if (/Response: Success/.test(buf) && /Message: Authentication accepted/.test(buf)) {
          loggedIn = true; buf = '';
          sock.write(lines.join('\r\n') + '\r\n\r\n');
        } else if (/Response: Error/.test(buf)) {
          clearTimeout(timer); finish(false, 'AMI 登录失败');
        }
        return;
      }
      if (/Response: Success/.test(buf)) { clearTimeout(timer); finish(true, '已发送'); }
      else if (/Response: Error/.test(buf)) { clearTimeout(timer); finish(false, 'AMI 返回错误'); }
    });
    sock.on('error', (e) => { clearTimeout(timer); finish(false, 'AMI 连接失败：' + e.message); });
    sock.on('close', () => { if (!done) { clearTimeout(timer); finish(false, 'AMI 连接断开'); } });
  });
}
function isValidPhone(s) {
  return typeof s === 'string' && /^\+?[0-9]{7,15}$/.test(s.trim());
}

// ---- 更新：版本、manifest、比较、下载、校验、安装 ----
function currentVersion() {
  try {
    const v = JSON.parse(fs.readFileSync(VERSION_FILE, 'utf8'));
    if (v && v.version) return String(v.version);
  } catch (e) {}
  return BAKED_VERSION;
}
function cmpVer(a, b) {
  const pa = String(a).split('.').map((x) => parseInt(x, 10) || 0);
  const pb = String(b).split('.').map((x) => parseInt(x, 10) || 0);
  for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
    const d = (pa[i] || 0) - (pb[i] || 0);
    if (d !== 0) return d;
  }
  return 0;
}
function fetchJson(url, timeoutMs) {
  return new Promise((resolve, reject) => {
    const req = https.get(url, { timeout: timeoutMs || 8000 }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        return fetchJson(res.headers.location, timeoutMs).then(resolve, reject);
      }
      if (res.statusCode !== 200) {
        res.resume();
        return reject(new Error('HTTP ' + res.statusCode));
      }
      let data = '';
      res.on('data', (c) => { data += c; if (data.length > 200000) req.destroy(new Error('manifest 太大')); });
      res.on('end', () => {
        try { resolve(JSON.parse(data)); } catch (e) { reject(new Error('manifest 不是合法 JSON')); }
      });
    });
    req.on('timeout', () => req.destroy(new Error('manifest 请求超时')));
    req.on('error', reject);
  });
}
let manifestCache = { at: 0, data: null };
async function fetchManifest(force) {
  const now = Date.now();
  if (!force && manifestCache.data && now - manifestCache.at < MANIFEST_CACHE_MS) return manifestCache.data;
  // 主用 jsDelivr（台湾服务器快），备用 raw.githubusercontent.com
  const urls = [UPDATE_MANIFEST_URL];
  const raw = 'https://raw.githubusercontent.com/lilang1999/gongfu-zhu-updates/main/gsm2sip-manifest.json';
  if (!urls.includes(raw)) urls.push(raw);
  let lastErr = null;
  for (const u of urls) {
    try {
      const m = await fetchJson(u);
      if (!m || !m.version || !m.zipUrl || !m.sha256) throw new Error('manifest 缺 version/zipUrl/sha256');
      manifestCache = { at: now, data: m };
      return m;
    } catch (e) { lastErr = e; }
  }
  throw lastErr || new Error('manifest 拉取失败');
}
let updateState = { updating: false, lastCheck: null, lastError: null };
async function checkUpdate() {
  const cur = currentVersion();
  try {
    const m = await fetchManifest(false);
    const available = cmpVer(m.version, cur) > 0;
    updateState.lastCheck = new Date().toISOString();
    updateState.lastError = null;
    return { ok: true, current: cur, latest: m.version, available, zipUrl: m.zipUrl, sha256: m.sha256, notes: m.notes || '' };
  } catch (e) {
    updateState.lastError = e.message;
    return { ok: false, current: cur, latest: null, available: false, error: e.message };
  }
}
function downloadFile(url, dest, maxBytes) {
  return new Promise((resolve, reject) => {
    const doGet = (u, hops) => {
      if (hops > 3) return reject(new Error('下载跳转太多'));
      https.get(u, { timeout: 60000 }, (res) => {
        if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
          res.resume();
          return doGet(res.headers.location, hops + 1);
        }
        if (res.statusCode !== 200) { res.resume(); return reject(new Error('下载失败 HTTP ' + res.statusCode)); }
        let size = 0;
        const ws = fs.createWriteStream(dest);
        res.on('data', (c) => {
          size += c.length;
          if (size > maxBytes) { res.destroy(); ws.destroy(); fs.unlink(dest, () => {}); return reject(new Error('更新包超过 10MB')); }
          ws.write(c);
        });
        res.on('end', () => { ws.end(); resolve(size); });
        res.on('error', reject);
        ws.on('error', reject);
      }).on('error', reject);
    };
    doGet(url, 0);
  });
}
function sha256File(file) {
  return new Promise((resolve, reject) => {
    const h = crypto.createHash('sha256');
    fs.createReadStream(file).on('data', (c) => h.update(c)).on('end', () => resolve(h.digest('hex'))).on('error', reject);
  });
}
function readCredentials() {
  try {
    const txt = fs.readFileSync(CRED_FILE, 'utf8');
    const out = {};
    for (const line of txt.split('\n')) {
      const m = line.match(/^([A-Z_]+)="([^"]*)"/);
      if (m) out[m[1]] = m[2];
    }
    return out;
  } catch (e) { return {}; }
}
async function doUpdate(res) {
  if (updateState.updating) { sendJson(res, 409, { ok: false, msg: '正在更新，别重复点' }); return; }
  updateState.updating = true;
  const send = (code, obj) => { if (!res.writableEnded) sendJson(res, code, obj); };
  try {
    const chk = await checkUpdate();
    if (!chk.ok) { updateState.updating = false; return send(500, { ok: false, msg: '检查更新失败：' + (chk.error || '') }); }
    if (!chk.available) { updateState.updating = false; return send(200, { ok: false, msg: '已经是最新版 ' + chk.current }); }
    const m = await fetchManifest(true);
    const zipPath = '/tmp/gsm2sip-update-' + m.version + '.zip';
    await downloadFile(m.zipUrl, zipPath, MAX_ZIP_BYTES);
    const sum = await sha256File(zipPath);
    if (sum.toLowerCase() !== String(m.sha256).toLowerCase()) {
      fs.unlink(zipPath, () => {});
      throw new Error('SHA-256 对不上，更新包可能被篡改或没传完');
    }
    // 校验 zip 内容：必须有 version.json / server.js / public/index.html
    const list = await run('unzip -l "' + zipPath + '" 2>&1');
    for (const need of ['version.json', 'server.js', 'public/index.html']) {
      if (!list.out.includes(need)) throw new Error('更新包里缺 ' + need);
    }
    const tmpDir = '/tmp/gsm2sip-update-' + m.version;
    await run('rm -rf "' + tmpDir + '" && mkdir -p "' + tmpDir + '"');
    const un = await run('unzip -o "' + zipPath + '" -d "' + tmpDir + '" 2>&1');
    if (!un.ok) throw new Error('解压失败');
    const zv = JSON.parse(fs.readFileSync(path.join(tmpDir, 'version.json'), 'utf8'));
    if (String(zv.version) !== String(m.version)) throw new Error('包里的版本和 manifest 对不上');
    // 备份当前文件（只留最近 3 份）
    const ts = new Date().toISOString().replace(/[:.]/g, '-');
    const bakDir = path.join(BACKUP_ROOT, 'backup-' + ts);
    fs.mkdirSync(bakDir, { recursive: true });
    const toBak = [
      [path.join(DASH_DIR, 'server.js'), 'server.js'],
      [path.join(DASH_DIR, 'public', 'index.html'), 'index.html'],
      ['/usr/local/bin/sms-store.py', 'sms-store.py'],
      [VERSION_FILE, 'version.json'],
    ];
    for (const [src, name] of toBak) {
      try { if (fs.existsSync(src)) fs.copyFileSync(src, path.join(bakDir, name)); } catch (e) {}
    }
    try {
      const dirs = fs.readdirSync(BACKUP_ROOT).filter((d) => d.startsWith('backup-')).sort();
      while (dirs.length > BACKUP_KEEP) {
        const old = dirs.shift();
        fs.rmSync(path.join(BACKUP_ROOT, old), { recursive: true, force: true });
      }
    } catch (e) {}
    // 覆盖文件（白名单）。永不覆盖：密码文件、短信收件箱、Asterisk 配置、ws-scrcpy。
    fs.copyFileSync(path.join(tmpDir, 'server.js'), path.join(DASH_DIR, 'server.js'));
    fs.copyFileSync(path.join(tmpDir, 'public', 'index.html'), path.join(DASH_DIR, 'public', 'index.html'));
    fs.copyFileSync(path.join(tmpDir, 'version.json'), VERSION_FILE);
    if (fs.existsSync(path.join(tmpDir, 'sms-store.py'))) {
      fs.copyFileSync(path.join(tmpDir, 'sms-store.py'), '/usr/local/bin/sms-store.py');
      fs.chmodSync('/usr/local/bin/sms-store.py', 0o755);
    }
    if (fs.existsSync(path.join(tmpDir, 'setup-gsm2sip.sh'))) {
      fs.copyFileSync(path.join(tmpDir, 'setup-gsm2sip.sh'), '/usr/local/bin/setup-gsm2sip.sh');
      fs.chmodSync('/usr/local/bin/setup-gsm2sip.sh', 0o755);
    }
    // 把密码和版本重新注入新文件。只改赋值行（正则锚定），不用占位符
    // 字符串做替换——占位符字面量一旦出现在注入代码本身，安装时的
    // 全局替换会把注入代码也改掉，下次更新就注不进去了（已验证过的坑）。
    const creds = readCredentials();
    if (!creds.AMI_PASS || !creds.WEB_PASS) {
      throw new Error('没找到 /root/gsm2sip-credentials.txt，密码无法注入，更新已停止（旧文件已备份在 ' + bakDir + '，可手动还原）');
    }
    const repSrv = [
      [/const AMI_PASS = '[^']*';/, "const AMI_PASS = '" + creds.AMI_PASS + "';"],
      [/const BAKED_VERSION = '[^']*';/, "const BAKED_VERSION = '" + m.version + "';"],
      [/const UPDATE_MANIFEST_URL = process\.env\.UPDATE_MANIFEST_URL \|\| '[^']*';/, "const UPDATE_MANIFEST_URL = process.env.UPDATE_MANIFEST_URL || '" + UPDATE_MANIFEST_URL + "';"],
    ];
    let srv = fs.readFileSync(path.join(DASH_DIR, 'server.js'), 'utf8');
    for (const [re, val] of repSrv) {
      if (!re.test(srv)) throw new Error('新版 server.js 里找不到赋值行：' + re);
      srv = srv.replace(re, val);
    }
    fs.writeFileSync(path.join(DASH_DIR, 'server.js'), srv);
    let idx = fs.readFileSync(path.join(DASH_DIR, 'public', 'index.html'), 'utf8');
    if (!/SIP_PASS = '[^']*';/.test(idx)) throw new Error('新版 index.html 里找不到 SIP_PASS 赋值行');
    idx = idx.replace(/SIP_PASS = '[^']*';/, "SIP_PASS = '" + creds.WEB_PASS + "';");
    fs.writeFileSync(path.join(DASH_DIR, 'public', 'index.html'), idx);
    // 清理临时文件
    fs.unlink(zipPath, () => {});
    await run('rm -rf "' + tmpDir + '"');
    updateState.updating = false;
    send(200, { ok: true, version: m.version, msg: '更新已装好，控制台正在重启，10 秒后刷新页面' });
    setTimeout(() => process.exit(0), 600);   // systemd 会自动重启控制台
  } catch (e) {
    updateState.updating = false;
    updateState.lastError = e.message;
    send(500, { ok: false, msg: '更新失败：' + e.message });
  }
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://127.0.0.1');
  if (req.method === 'GET' && url.pathname === '/') {
    fs.readFile(path.join(__dirname, 'public', 'index.html'), (e, data) => {
      if (e) { res.writeHead(500); return res.end('控制台页面缺失'); }
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      res.end(data);
    });
    return;
  }
  if (req.method === 'GET' && url.pathname === '/api/version') {
    return sendJson(res, 200, { version: currentVersion() });
  }
  if (req.method === 'GET' && url.pathname === '/api/update/check') {
    const r = await checkUpdate();
    return sendJson(res, r.ok ? 200 : 500, r);
  }
  if (req.method === 'GET' && url.pathname === '/api/update/status') {
    return sendJson(res, 200, { updating: updateState.updating, current: currentVersion(), lastCheck: updateState.lastCheck, lastError: updateState.lastError });
  }
  if (req.method === 'POST' && url.pathname === '/api/update') {
    return doUpdate(res);
  }
  if (req.method === 'GET' && url.pathname === '/api/status') {
    const [pjsip, adb] = await Promise.all([
      run('asterisk -rx "pjsip show endpoints" 2>&1'),
      run('adb devices 2>&1'),
    ]);
    return sendJson(res, 200, { pjsip: pjsip.out, adb: adb.out });
  }
  if (req.method === 'GET' && url.pathname === '/api/sms/inbox') {
    fs.readFile(SMS_FILE, 'utf8', (e, data) => {
      if (e) return sendJson(res, 200, []);
      try { return sendJson(res, 200, JSON.parse(data || '[]')); }
      catch (err) { return sendJson(res, 200, []); }
    });
    return;
  }
  if (req.method === 'POST' && url.pathname === '/api/sms/send') {
    const body = await readBody(req);
    const to = (body.to || '').trim();
    const text = (body.body || '').trim();
    if (!isValidPhone(to) || !text) {
      return sendJson(res, 400, { ok: false, msg: '号码或内容不对（号码如 +86138xxxx，或 138xxxx）' });
    }
    // 目标号码先补 +86（国内号），再经网关发出去
    const dest = to.startsWith('+') ? to : '+86' + to.replace(/^0/, '');
    const r = await amiAction([
      'Action: MessageSend',
      'To: PJSIP/' + GW_ENDPOINT + '/' + dest,
      'From: sip:101@127.0.0.1',
      'Body: ' + text,
    ]);
    return sendJson(res, r.ok ? 200 : 500, { ok: r.ok, msg: r.msg });
  }
  if (req.method === 'POST' && url.pathname === '/api/adb/connect') {
    const body = await readBody(req);
    const host = (body.host || '').trim();
    if (!/^[0-9a-zA-Z.\-:]+$/.test(host) || host.length > 64) {
      return sendJson(res, 400, { ok: false, msg: '地址不对' });
    }
    const target = host.includes(':') ? host : host + ':5555';
    const r = await run('adb connect ' + target + ' 2>&1');
    return sendJson(res, 200, { ok: /connected to/i.test(r.out), msg: r.out.trim() });
  }
  if (req.method === 'GET' && url.pathname === '/api/adb/devices') {
    const r = await run('adb devices 2>&1');
    return sendJson(res, 200, { out: r.out });
  }
  res.writeHead(404); res.end('not found');
});
server.listen(PORT, HOST, () => {
  console.log('gsm2sip 控制台已启动：http://' + HOST + ':' + PORT + '/（版本 ' + currentVersion() + '）');
});
JS_EOF
# 注入密码与版本：只改赋值行（正则锚定，count=1），不用全局 sed——
# 全局 sed 会把更新器里的注入代码本身也替换掉，导致下次更新注不进密码。
python3 - "$AMI_PASS" "$GW_VERSION" "$UPDATE_MANIFEST_URL" "$WEB_PASS" <<'PY_INJECT_EOF'
import re, sys
ami, ver, url, web = sys.argv[1:5]
p = "/opt/gsm2sip-dashboard/server.js"
s = open(p, encoding="utf-8").read()
s, n1 = re.subn(r"const AMI_PASS = '[^']*';", "const AMI_PASS = '" + ami + "';", s, count=1)
s, n2 = re.subn(r"const BAKED_VERSION = '[^']*';", "const BAKED_VERSION = '" + ver + "';", s, count=1)
s, n3 = re.subn(r"const UPDATE_MANIFEST_URL = process\.env\.UPDATE_MANIFEST_URL \|\| '[^']*';",
                "const UPDATE_MANIFEST_URL = process.env.UPDATE_MANIFEST_URL || '" + url + "';", s, count=1)
assert n1 == 1 and n2 == 1 and n3 == 1, "server.js 占位符替换失败（%s %s %s）" % (n1, n2, n3)
open(p, "w", encoding="utf-8").write(s)
p2 = "/opt/gsm2sip-dashboard/public/index.html"
h = open(p2, encoding="utf-8").read()
h, n4 = re.subn(r"SIP_PASS = '[^']*';", "SIP_PASS = '" + web + "';", h, count=1)
assert n4 == 1, "index.html 占位符替换失败"
open(p2, "w", encoding="utf-8").write(h)
print("控制台密码与版本已注入")
PY_INJECT_EOF
cat > "$DASH_DIR/version.json" <<EOF
{"version": "${GW_VERSION}", "app": "gsm2sip-dashboard", "updated": "$(date +%Y-%m-%d)"}
EOF

cat > "$DASH_DIR/public/index.html" <<'HTML_EOF'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>云手机控制台 — 电话 / 短信 / 屏幕</title>
<script src="https://unpkg.com/jssip@3.10.1/dist/jssip.min.js"></script>
<style>
body{font-family:system-ui,-apple-system,"PingFang SC","Microsoft YaHei",sans-serif;margin:0;background:#f4f2ee;color:#222}
header{background:#3E2A1E;color:#fff;padding:14px 18px}
header h1{margin:0;font-size:18px}
header p{margin:4px 0 0;font-size:12px;opacity:.85}
main{max-width:1100px;margin:0 auto;padding:14px;display:grid;grid-template-columns:1fr 1fr;gap:14px}
.card{background:#fff;border:1px solid #ddd;border-radius:10px;padding:14px}
.card h2{margin:0 0 10px;font-size:16px}
.card.full{grid-column:1/-1}
button{padding:8px 14px;border-radius:8px;border:1px solid #ccc;background:#2F4F3E;color:#fff;cursor:pointer}
button.ghost{background:#fff;color:#222}
input,textarea,select{width:100%;padding:8px;border:1px solid #ccc;border-radius:8px;box-sizing:border-box}
.pad{display:grid;grid-template-columns:repeat(3,1fr);gap:8px;max-width:300px}
.pad button{font-size:20px;padding:12px 0;background:#F7F5F0;color:#222}
#callStatus{margin:8px 0;font-weight:bold}
#smsList{max-height:300px;overflow:auto}
.sms{border-bottom:1px solid #eee;padding:8px 0}
.sms small{color:#888}
iframe{width:100%;height:520px;border:1px solid #ccc;border-radius:8px;background:#000}
pre{background:#111;color:#0f0;padding:10px;border-radius:8px;overflow:auto;max-height:200px;font-size:12px}
#updateModal{display:none;position:fixed;left:0;top:0;width:100%;height:100%;background:rgba(0,0,0,.5);z-index:99}
#updateModal .box{background:#fff;max-width:420px;margin:120px auto;padding:20px;border-radius:12px}
#updateModal h3{margin:0 0 10px}
#updateModal p{font-size:13px;color:#555}
@media(max-width:700px){main{grid-template-columns:1fr}}
</style>
</head>
<body>
<header>
  <h1>云手机控制台</h1>
  <p>GT5 网关（+8618808580109）· 电话走 GSM · 短信走 SIP · 屏幕走 ADB / scrcpy
  · <span id="verBadge">v…</span>
  <button id="btnCheckUpdate" style="padding:2px 10px;margin-left:6px">检查更新</button></p>
</header>
<main>
  <div class="card">
    <h2>电话（网页电话，分机 101）</h2>
    <div id="callStatus">未注册</div>
    <input id="dialNum" placeholder="要拨的号码，如 +86138xxxxxxxx 或 138xxxxxxxx">
    <div class="pad" id="pad"></div>
    <p>
      <button id="btnCall">拨打</button>
      <button id="btnHang" class="ghost">挂断</button>
      <button id="btnReg" class="ghost">重新注册</button>
    </p>
    <p style="font-size:12px;color:#666">先点“重新注册”，状态变“已注册”才能打。打不通先拨 *43 听回声测试。</p>
  </div>
  <div class="card">
    <h2>短信</h2>
    <input id="smsTo" placeholder="收件人，如 +86138xxxxxxxx">
    <textarea id="smsBody" rows="3" placeholder="短信内容"></textarea>
    <p><button id="btnSendSms">发送短信</button>
    <button id="btnRefreshSms" class="ghost">刷新收件箱</button></p>
    <div id="smsList"></div>
  </div>
  <div class="card full">
    <h2>手机屏幕（scrcpy）</h2>
    <p style="font-size:13px">手机要先连上服务器的 ADB（下面填手机地址点连接，或看 README 的反向隧道 / Tailscale 方法）。连上后点“打开屏幕”。</p>
    <p>
      <input id="adbHost" placeholder="手机地址，如 100.x.x.x（Tailscale）或公网 IP" style="max-width:320px">
      <button id="btnAdb">连接 ADB</button>
      <button id="btnScreen" class="ghost">打开屏幕（新窗口）</button>
      <span id="adbMsg"></span>
    </p>
    <iframe id="screenFrame" src="about:blank" title="手机屏幕"></iframe>
  </div>
  <div class="card full">
    <h2>状态</h2>
    <p><button id="btnStatus" class="ghost">刷新状态</button></p>
    <pre id="statusOut">点“刷新状态”查看 Asterisk 端点和 ADB 设备。</pre>
  </div>
</main>
<div id="updateModal">
  <div class="box">
    <h3>发现新版本 <span id="updVer"></span></h3>
    <p id="updNotes"></p>
    <p>当前版本：<span id="updCur"></span> → 新版本：<span id="updNew"></span></p>
    <p><button id="btnDoUpdate">立即更新</button>
    <button id="btnCloseUpdate" class="ghost">稍后再说</button></p>
    <p id="updMsg"></p>
  </div>
</div>
<script>
(function(){
  var host = window.location.hostname;
  var API_BASE = window.location.pathname.indexOf('/gateway/') === 0 ? '/gateway' : '';
  var isHttps = window.location.protocol === 'https:';
  // 网页电话用 WSS（有证书）或 WS；走 /gateway/ 时经 Nginx 的 /gateway/ws，否则直连 8088/8089
  var wsUrl = API_BASE ? (isHttps ? 'wss://' + host + '/gateway/ws' : 'ws://' + host + '/gateway/ws') : (isHttps ? 'wss://' + host + ':8089/ws' : 'ws://' + host + ':8088/ws');
  var SIP_USER = '101', SIP_PASS = '__WEB_PASS__';
  var ua = null, session = null;
  var statusEl = document.getElementById('callStatus');
  function setStatus(t){ statusEl.textContent = t; }
  function register(){
    if (typeof JsSIP === 'undefined') { setStatus('JsSIP 没加载出来，检查网络后刷新'); return; }
    if (ua) { try { ua.stop(); } catch(e){} }
    var socket = new JsSIP.WebSocketInterface(wsUrl);
    ua = new JsSIP.UA({
      uri: 'sip:' + SIP_USER + '@' + host,
      password: SIP_PASS,
      sockets: [socket],
      session_timers: false,
    });
    ua.on('registered', function(){ setStatus('已注册（分机 101）'); });
    ua.on('registrationFailed', function(){ setStatus('注册失败：检查服务器 WSS/WS 和密码'); });
    ua.on('newRTCSession', function(e){
      session = e.session;
      if (e.originator === 'remote') {
        setStatus('来电：' + (session.remote_identity && session.remote_identity.uri));
        session.answer({ mediaConstraints: { audio: true, video: false } });
      }
      session.on('ended', function(){ setStatus('已注册（分机 101）'); });
      session.on('failed', function(){ setStatus('呼叫失败'); });
    });
    ua.start();
    setStatus('正在注册…');
  }
  // 拨号盘
  var keys = ['1','2','3','4','5','6','7','8','9','*','0','#'];
  var pad = document.getElementById('pad');
  keys.forEach(function(k){
    var b = document.createElement('button');
    b.textContent = k;
    b.onclick = function(){
      document.getElementById('dialNum').value += k;
      if (session) { try { session.sendDTMF(k); } catch(e){} }
    };
    pad.appendChild(b);
  });
  // 拨打：+ 按钮
  var plus = document.createElement('button');
  plus.textContent = '+';
  plus.onclick = function(){ document.getElementById('dialNum').value += '+'; };
  pad.appendChild(plus);
  document.getElementById('btnCall').onclick = function(){
    var num = document.getElementById('dialNum').value.trim();
    if (!num) { alert('先输入号码'); return; }
    if (!ua || !ua.isRegistered()) { alert('先点“重新注册”，等状态变“已注册”'); return; }
    var target = num.startsWith('+') ? num : '+86' + num.replace(/^0/, '');
    session = ua.call('sip:' + target + '@' + host, { mediaConstraints: { audio: true, video: false } });
    setStatus('正在呼叫 ' + target + ' …');
    session.on('progress', function(){ setStatus('振铃中…'); });
    session.on('confirmed', function(){ setStatus('通话中：' + target); });
    session.on('ended', function(){ setStatus('已注册（分机 101）'); });
    session.on('failed', function(){ setStatus('呼叫失败'); });
  };
  document.getElementById('btnHang').onclick = function(){
    if (session) { try { session.terminate(); } catch(e){} }
  };
  document.getElementById('btnReg').onclick = register;
  // 短信
  function loadSms(){
    fetch(API_BASE + '/api/sms/inbox').then(function(r){ return r.json(); }).then(function(list){
      var el = document.getElementById('smsList');
      if (!list || !list.length) { el.innerHTML = '<p style="color:#888">收件箱是空的</p>'; return; }
      el.innerHTML = list.slice().reverse().map(function(m){
        var t = (m.time || '').replace('T',' ').replace('Z','');
        return '<div class="sms"><b>' + (m.from || '') + '</b> <small>' + t + '</small><br>' + (m.body || '') + '</div>';
      }).join('');
    });
  }
  document.getElementById('btnSendSms').onclick = function(){
    var to = document.getElementById('smsTo').value.trim();
    var body = document.getElementById('smsBody').value.trim();
    if (!to || !body) { alert('收件人和内容都要填'); return; }
    fetch(API_BASE + '/api/sms/send', { method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ to: to, body: body }) })
      .then(function(r){ return r.json(); })
      .then(function(j){ alert(j.msg || (j.ok ? '已发送' : '发送失败')); if (j.ok) document.getElementById('smsBody').value=''; });
  };
  document.getElementById('btnRefreshSms').onclick = loadSms;
  // 屏幕与 ADB
  document.getElementById('btnAdb').onclick = function(){
    var h = document.getElementById('adbHost').value.trim();
    if (!h) { alert('先填手机地址（Tailscale IP 或公网 IP）'); return; }
    fetch(API_BASE + '/api/adb/connect', { method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ host: h }) })
      .then(function(r){ return r.json(); })
      .then(function(j){ document.getElementById('adbMsg').textContent = j.msg || ''; });
  };
  document.getElementById('btnScreen').onclick = function(){
    var base = window.location.protocol + '//' + window.location.host;
    var url = base.replace(/:\d+$/, ':8080') + '/screen/';
    // 经 Nginx 8080 的 /screen/ 到 ws-scrcpy；直接开新窗口
    window.open(url, '_blank');
    document.getElementById('screenFrame').src = url;
  };
  document.getElementById('btnStatus').onclick = function(){
    fetch(API_BASE + '/api/status').then(function(r){ return r.json(); }).then(function(j){
      document.getElementById('statusOut').textContent = '--- Asterisk ---\n' + (j.pjsip || '') + '\n--- ADB ---\n' + (j.adb || '');
    });
  };
  loadSms();
  setInterval(loadSms, 15000);
  register();
})();
// ---- 一键更新（和功夫豬一样：推送到 GitHub，控制台里点一下安装）----
(function(){
  var API_BASE = window.location.pathname.indexOf('/gateway/') === 0 ? '/gateway' : '';
  var shownFor = '';
  function loadVer(){
    fetch(API_BASE + '/api/version').then(function(r){ return r.json(); }).then(function(j){
      document.getElementById('verBadge').textContent = 'v' + (j.version || '');
    }).catch(function(){});
  }
  function checkUpdate(showPopup){
    fetch(API_BASE + '/api/update/check').then(function(r){ return r.json(); }).then(function(j){
      if (j.ok && j.available) {
        document.getElementById('updVer').textContent = 'v' + j.latest;
        document.getElementById('updCur').textContent = 'v' + j.current;
        document.getElementById('updNew').textContent = 'v' + j.latest;
        document.getElementById('updNotes').textContent = j.notes || '';
        document.getElementById('updMsg').textContent = '';
        if (showPopup || shownFor !== j.latest) {
          shownFor = j.latest;
          document.getElementById('updateModal').style.display = 'block';
        }
      } else if (showPopup) {
        alert(j.ok ? '已经是最新版 v' + j.current : '检查失败：' + (j.error || ''));
      }
    }).catch(function(){ if (showPopup) alert('检查更新失败，稍后再试'); });
  }
  document.getElementById('btnCheckUpdate').onclick = function(){ checkUpdate(true); };
  document.getElementById('btnCloseUpdate').onclick = function(){
    document.getElementById('updateModal').style.display = 'none';
  };
  document.getElementById('btnDoUpdate').onclick = function(){
    var m = document.getElementById('updMsg');
    m.textContent = '正在下载更新包、校验、备份、安装…别关页面';
    fetch(API_BASE + '/api/update', { method: 'POST' }).then(function(r){ return r.json(); }).then(function(j){
      if (j.ok) {
        m.textContent = '更新已装好，控制台正在重启，10 秒后自动刷新页面…';
        setTimeout(function(){ location.reload(); }, 12000);
      } else {
        m.textContent = '更新失败：' + (j.msg || '');
      }
    }).catch(function(){ m.textContent = '请求失败，控制台可能正在重启，等 10 秒后刷新看看'; });
  };
  loadVer();
  checkUpdate(false);
  setInterval(function(){ checkUpdate(false); }, 60000);
})();
</script>
</body>
</html>
HTML_EOF

# ---- 控制台 systemd 服务 ----
cat > /etc/systemd/system/gsm2sip-dashboard.service <<'SVC_EOF'
[Unit]
Description=GSM gateway dashboard (calls + SMS + screen)
After=network.target asterisk.service
Wants=asterisk.service

[Service]
Type=simple
User=root
WorkingDirectory=/opt/gsm2sip-dashboard
ExecStart=/usr/bin/node /opt/gsm2sip-dashboard/server.js
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SVC_EOF
systemctl daemon-reload
systemctl enable gsm2sip-dashboard
systemctl restart gsm2sip-dashboard
sleep 2
systemctl status gsm2sip-dashboard --no-pager | head -n 15 || true
curl -fsS "http://127.0.0.1:${DASH_PORT}/api/sms/inbox" || warn "控制台 /api/sms/inbox 没回，查 journalctl -u gsm2sip-dashboard"

# ================= 6. 检查控制台路径配置（v1.1.0 起已内置，无需打补丁） =================
log "6/9 检查控制台路径配置（支持 https://gfz.yukiomi.cn/gateway/ 访问）"
# v1.0 的 index.html 需要打补丁才认 /gateway/ 前缀；v1.1.0 起 API_BASE
# 逻辑直接写在源码里（src/index.html），这里只做检查，缺了就报错提醒。
if grep -q "API_BASE" "$DASH_DIR/public/index.html"; then
  echo "index.html 已含 /gateway/ 前缀逻辑，跳过"
else
  warn "index.html 里没找到 API_BASE，走 /gateway/ 访问时 API 会 404，检查源码"
fi
systemctl restart gsm2sip-dashboard
sleep 1

# ================= 7. ws-scrcpy（手机屏幕） =================
log "7/9 安装 ws-scrcpy（手机屏幕远程控制）"
WS_OK=1
if [ ! -d "$SCREEN_DIR/.git" ]; then
  git clone https://github.com/NetrisTV/ws-scrcpy "$SCREEN_DIR" || WS_OK=0
else
  (cd "$SCREEN_DIR" && git pull --ff-only) || WS_OK=0
fi
if [ "$WS_OK" = "1" ]; then
  (cd "$SCREEN_DIR" && npm install --no-audit --no-fund) || WS_OK=0
fi
if [ "$WS_OK" = "1" ]; then
  cat > /etc/systemd/system/ws-scrcpy.service <<'WS_SVC_EOF'
[Unit]
Description=ws-scrcpy screen sharing for GT5 gateway phone
After=network.target
Wants=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/ws-scrcpy
Environment=PORT=8000
ExecStart=/usr/bin/npm start
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
WS_SVC_EOF
  systemctl daemon-reload
  systemctl enable ws-scrcpy
  systemctl restart ws-scrcpy
  sleep 3
  systemctl status ws-scrcpy --no-pager | head -n 12 || true
  curl -fsS -o /dev/null "http://127.0.0.1:${SCREEN_PORT}/" && echo "ws-scrcpy 已响应" || warn "ws-scrcpy 没回，查 journalctl -u ws-scrcpy（不影响电话短信）"
else
  warn "ws-scrcpy 安装失败，电话短信不受影响，屏幕部分按 README 手动重装"
fi

# ================= 8. Nginx（不碰功夫豬主站，只加入口） =================
log "8/9 配 Nginx 入口（功夫豬主站不动，只加新入口）"
# 8a. 单独一个 8080 端口的入口，完全不碰 gfz 站点
cat > /etc/nginx/conf.d/gsm2sip-8080.conf <<'NGINX_8080_EOF'
# gsm2sip 控制台 + 屏幕（8080 端口，不影响功夫豬的 80/443）
server {
    listen 8080;
    server_name _;
    location / {
        proxy_pass http://127.0.0.1:8081/;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_read_timeout 86400;
    }
    location /screen/ {
        proxy_pass http://127.0.0.1:8000/;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_read_timeout 86400;
    }
}
NGINX_8080_EOF

# 8b. 试着给 gfz.yukiomi.cn 加 /gateway/ 入口（备份 + nginx -t，失败自动还原）
GFZ_SITE=""
for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
  [ -f "$f" ] || continue
  if grep -q "gfz.yukiomi.cn" "$f" 2>/dev/null && [ "$f" != "/etc/nginx/conf.d/gsm2sip-8080.conf" ]; then
    GFZ_SITE="$f"
    break
  fi
done
if [ -n "$GFZ_SITE" ] && ! grep -q "location /gateway/" "$GFZ_SITE"; then
  cp -a "$GFZ_SITE" "$GFZ_SITE.bak-$(date +%Y%m%d-%H%M%S)"
  python3 - "$GFZ_SITE" <<'PY_NGINX_EOF'
import sys, re
path = sys.argv[1]
s = open(path, encoding="utf-8").read()
loc = """
    # gsm2sip 控制台（setup-gsm2sip.sh 加的，功夫豬主站不动）
    location /gateway/ {
        proxy_pass http://127.0.0.1:8081/;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_read_timeout 86400;
    }
    location /gateway/ws {
        proxy_pass http://127.0.0.1:8088/ws;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_read_timeout 86400;
    }
    location /screen/ {
        proxy_pass http://127.0.0.1:8000/;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_read_timeout 86400;
    }
"""
# 插到 server 块的最后一个 } 之前
idx = s.rfind("}")
if idx == -1:
    sys.exit(2)
s = s[:idx] + loc + s[idx:]
open(path, "w", encoding="utf-8").write(s)
print("已加 /gateway/ 入口到 " + path)
PY_NGINX_EOF
  if nginx -t 2>&1; then
    systemctl reload nginx
    echo "Nginx 已重载，/gateway/ 可用"
  else
    warn "nginx -t 没过，还原 gfz 站点，/gateway/ 不加，只用 8080 端口"
    LATEST_BAK=$(ls -t "$GFZ_SITE".bak-* 2>/dev/null | head -n 1)
    [ -n "$LATEST_BAK" ] && cp -a "$LATEST_BAK" "$GFZ_SITE"
    nginx -t && systemctl reload nginx || warn "Nginx 还原后仍有问题，手动检查"
  fi
elif [ -n "$GFZ_SITE" ]; then
  echo "gfz 站点已有 /gateway/，跳过"
else
  echo "没找到 gfz 站点文件，跳过 /gateway/，只用 8080 端口（见 README）"
fi
nginx -t && systemctl reload nginx || warn "nginx -t 没过，检查 /etc/nginx/conf.d/gsm2sip-8080.conf"

# ================= 9. 防火墙 + ADB 助手 =================
log "9/9 开防火墙端口 + 写 ADB 助手"
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 5060/udp comment 'gsm2sip SIP' || true
  ufw allow 8080/tcp comment 'gsm2sip dashboard' || true
  ufw allow 8000/tcp comment 'gsm2sip screen direct' || true
  ufw allow 8088/tcp comment 'gsm2sip WS' || true
  ufw allow 8089/tcp comment 'gsm2sip WSS' || true
  ufw allow 10000:10100/udp comment 'gsm2sip RTP' || true
  echo "ufw 已放行 5060、8080、8000、8088、8089、10000-10100"
else
  echo "ufw 没开或没装，跳过（云厂商安全组里也要放行这些端口）"
fi

cat > /usr/local/bin/gateway-adb-connect.sh <<'ADB_EOF'
#!/bin/bash
# gateway-adb-connect.sh — 让 VPS 连上 GT5 的 ADB（屏幕要用）
# 用法：gateway-adb-connect.sh <手机地址>   如：gateway-adb-connect.sh 100.64.1.2
# 手机地址优先用 Tailscale IP（稳定），其次是公网 IP（需手机网络放行 5555）。
# 手机上先跑（Termux，root 下）：adb tcpip 5555
# 如果直连不通，用反向隧道：手机 Termux 里跑
#   ssh -N -R 5555:localhost:5555 root@103.159.207.147
# 再在 VPS 上跑：adb connect localhost:5555
set -e
HOST="${1:-}"
if [ -z "$HOST" ]; then
  echo "用法：gateway-adb-connect.sh <手机地址>" >&2
  exit 1
fi
adb connect "${HOST}:5555"
adb devices
ADB_EOF
chmod +x /usr/local/bin/gateway-adb-connect.sh

# ================= 完成：打印结果 =================
echo ""
echo "============================================================"
echo "  gsm2sip 服务器装好了"
echo "============================================================"
echo "控制台（网页，三合一）："
echo "  http://${VPS_IP}:${NGINX_DASH_PORT}/"
echo "  https://${DOMAIN}/gateway/   （如果 Nginx 那步成功了）"
echo "控制台版本：${GW_VERSION}（以后有新版，控制台顶上点“检查更新”一键安装）"
echo "屏幕直连：http://${VPS_IP}:${NGINX_DASH_PORT}/screen/"
echo ""
echo "gsm2sip App 里填（GT5 手机上，设置齿轮）："
echo "  服务器：${VPS_IP}    端口：5060"
echo "  用户名：${GW_USER}"
echo "  密码：${GW_PASS}"
echo "  Own Number：${SIM_NUMBER}"
echo ""
echo "Linphone 里填（iPhone）："
echo "  服务器：${VPS_IP}    端口：5060"
echo "  用户名：${IPHONE_USER}"
echo "  密码：${IPHONE_PASS}"
echo ""
echo "网页电话是分机 101，密码已写进控制台页面，不用手动填。"
echo "测试：iPhone 拨 *43 听回声；给 SIM 打电话，看 iPhone 响不响。"
echo "屏幕：手机 Termux 里先跑 adb tcpip 5555，再在控制台填手机地址点连接。"
echo "  详细步骤见 README（和脚本放一起）。"
echo "============================================================"
