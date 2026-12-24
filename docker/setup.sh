#!/bin/sh
# 產生整合測試用金鑰（只在 docker/keys/ 下，不碰 ~/.ssh）。可重複執行；已存在的金鑰不覆寫。
set -eu
cd "$(dirname "$0")"
KEYS="$PWD/keys"
mkdir -p "$KEYS/server"

if [ ! -f "$KEYS/client_ed25519" ]; then
  ssh-keygen -q -t ed25519 -N '' -C 'remotefinder-test-client' -f "$KEYS/client_ed25519"
fi
if [ ! -f "$KEYS/server/ssh_host_ed25519_key" ]; then
  ssh-keygen -q -t ed25519 -N '' -C 'remotefinder-test-host' -f "$KEYS/server/ssh_host_ed25519_key"
fi

cp "$KEYS/client_ed25519.pub" "$KEYS/server/authorized_keys"
chmod 600 "$KEYS/client_ed25519" "$KEYS/server/ssh_host_ed25519_key"
chmod 644 "$KEYS/server/authorized_keys"

# 測試專用 known_hosts（非 22 port 用 [host]:port 格式）
printf '[127.0.0.1]:2222 %s\n' "$(cut -d' ' -f1,2 "$KEYS/server/ssh_host_ed25519_key.pub")" > "$KEYS/known_hosts"

# 測試專用 ssh_config，供 `ssh -F docker/keys/ssh_config -G remotefinder-docker` 使用
cat > "$KEYS/ssh_config" <<CFG
Host remotefinder-docker
  HostName 127.0.0.1
  Port 2222
  User tester
  IdentityFile $KEYS/client_ed25519
  IdentitiesOnly yes
  UserKnownHostsFile $KEYS/known_hosts
  StrictHostKeyChecking yes
CFG

echo "金鑰已就緒：$KEYS"
