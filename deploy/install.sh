#!/bin/bash
# 装「飞书会议纪要」定时任务。
#
# 为什么运行副本放内置盘：
#   ① launchd 不能读、不能写、也不能执行外接卷上的文件（全局错题本 KI-macos-007）；
#   ② launchd 传中文路径参数会乱码（KI-macos-013）。
#   所以程序本体、状态、日志全放内置盘的纯 ASCII 路径，项目里只留这份安装脚本。
#
# 装两个任务：
#   local.meeting-minutes            每 10 分钟跑一次纪要流水线
#   local.meeting-minutes-heartbeat  每天 09:00 检查前一个还活着吗
#
# 用法：
#   bash deploy/install.sh              安装并启动
#   bash deploy/install.sh --uninstall  卸载（保留运行副本和状态）
set -uo pipefail

SRC="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$HOME/Library/Application Support/feishu-meeting-minutes"
PLIST_DIR="$HOME/Library/LaunchAgents"
LABEL="local.meeting-minutes"
HB_LABEL="local.meeting-minutes-heartbeat"
DOMAIN="gui/$(id -u)"

if [ "${1:-}" = "--uninstall" ]; then
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null
  launchctl bootout "$DOMAIN/$HB_LABEL" 2>/dev/null
  rm -f "$PLIST_DIR/$LABEL.plist" "$PLIST_DIR/$HB_LABEL.plist"
  echo "已卸载定时任务。运行副本和状态保留在：$DEST"
  exit 0
fi

mkdir -p "$DEST/logs" "$PLIST_DIR"

# ── 运行副本 ────────────────────────────────────────────────
cp "$SRC/meeting_summary.py" "$SRC/heartbeat.py" "$DEST/"
chmod 700 "$DEST/meeting_summary.py" "$DEST/heartbeat.py"

# 状态文件：第一次装时从项目带过去，别把已经做过的会重做一遍
if [ ! -f "$DEST/state.json" ]; then
  cp "$SRC/state.json" "$DEST/state.json" 2>/dev/null || printf '{}\n' > "$DEST/state.json"
fi

# ── 模型凭据：不在命令行、不进日志、不进 git ─────────────────
if [ ! -f "$DEST/ai.env" ]; then
  KEY="${AI_API_KEY:-}"
  BASE="${AI_BASE_URL:-}"
  MODEL="${AI_MODEL:-}"
  if [ -z "$KEY" ]; then
    KEY="$(sed -n 's/^export DEEPSEEK_API_KEY="\(.*\)"$/\1/p' "$HOME/.zshrc" | head -1)"
  fi
  if [ -z "$BASE" ]; then
    BASE="$(sed -n 's/^export DEEPSEEK_BASE_URL="\(.*\)"$/\1/p' "$HOME/.zshrc" | head -1)"
  fi
  if [ -z "$MODEL" ]; then
    MODEL="$(sed -n 's/^export DEEPSEEK_MODEL="\(.*\)"$/\1/p' "$HOME/.zshrc" | head -1)"
  fi
  if [ -z "$KEY" ]; then
    echo "找不到模型 API key。先设 AI_API_KEY，或在 ~/.zshrc 里放 DEEPSEEK_API_KEY。" >&2
    exit 1
  fi
  umask 077
  {
    echo "AI_BASE_URL=${BASE:-https://api.deepseek.com/anthropic}"
    echo "AI_API_KEY=$KEY"
    echo "AI_MODEL=${MODEL:-deepseek-v4-pro}"
    echo "AI_MAX_TOKENS=32000"
  } > "$DEST/ai.env"
  chmod 600 "$DEST/ai.env"
fi

# ── 入口脚本（纯 ASCII 路径，路径都在脚本里自己解析） ─────────
cat > "$DEST/run.sh" <<'EOF'
#!/bin/bash
# 定时任务入口。launchd 不能用中文路径参数，所以这个文件放在纯 ASCII 路径下。
set -uo pipefail
cd "$(dirname "$0")"

# lark-cli 装在 nvm 下面，cron/launchd 的 PATH 里没有（项目错题本 KI-deploy-001）
export PATH="$HOME/.nvm/versions/node/v22.23.1/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
if [ -z "${LARK_CLI:-}" ]; then
  LARK_CLI="$(command -v lark-cli 2>/dev/null || true)"
fi
if [ -z "${LARK_CLI:-}" ]; then
  for c in "$HOME"/.nvm/versions/node/*/bin/lark-cli; do
    if [ -x "$c" ]; then LARK_CLI="$c"; break; fi
  done
fi
export LARK_CLI="${LARK_CLI:-lark-cli}"

if [ -f ai.env ]; then
  set -a
  . ./ai.env
  set +a
fi

exec /usr/bin/python3 -u meeting_summary.py "$@"
EOF
chmod 700 "$DEST/run.sh"

# ── launchd 配置 ───────────────────────────────────────────
cat > "$PLIST_DIR/$LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$DEST/run.sh</string>
    <string>--lookback</string><string>2</string>
  </array>
  <key>WorkingDirectory</key><string>$DEST</string>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$HOME/.nvm/versions/node/v22.23.1/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
  <key>StartInterval</key><integer>600</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$DEST/logs/run.log</string>
  <key>StandardErrorPath</key><string>$DEST/logs/run.err.log</string>
</dict></plist>
EOF

cat > "$PLIST_DIR/$HB_LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$HB_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>-u</string>
    <string>$DEST/heartbeat.py</string>
    <string>--max-age</string><string>30</string>
  </array>
  <key>WorkingDirectory</key><string>$DEST</string>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$HOME/.nvm/versions/node/v22.23.1/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
    <key>HEARTBEAT_PROFILE</key><string>wpd</string>
  </dict>
  <key>StartCalendarInterval</key><dict>
    <key>Hour</key><integer>9</integer>
    <key>Minute</key><integer>0</integer>
  </dict>
  <key>RunAtLoad</key><false/>
  <key>StandardOutPath</key><string>$DEST/logs/heartbeat.log</string>
  <key>StandardErrorPath</key><string>$DEST/logs/heartbeat.err.log</string>
</dict></plist>
EOF

plutil -lint "$PLIST_DIR/$LABEL.plist" "$PLIST_DIR/$HB_LABEL.plist"

# ── 启动 ───────────────────────────────────────────────────
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null
launchctl bootout "$DOMAIN/$HB_LABEL" 2>/dev/null
launchctl enable "$DOMAIN/$LABEL" 2>/dev/null
launchctl enable "$DOMAIN/$HB_LABEL" 2>/dev/null
launchctl bootstrap "$DOMAIN" "$PLIST_DIR/$LABEL.plist"
launchctl bootstrap "$DOMAIN" "$PLIST_DIR/$HB_LABEL.plist"

echo
echo "装好了："
echo "  运行副本  $DEST"
echo "  凭据      $DEST/ai.env (600)"
echo "  日志      $DEST/logs/"
echo "  定时器    $LABEL (每 10 分钟)"
echo "  心跳      $HB_LABEL (每天 09:00)"
launchctl list | grep "feishu-meeting-minutes" || echo "  ⚠️ launchctl 里没看到，检查上面的输出"
