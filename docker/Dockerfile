# 整合測試用 sshd。基底映像鎖定版本 tag，不使用 latest。
# /opt/many 有 10,000 個空檔案，用於大目錄的列表與排序效能（Phase 2）。
# data/ 內含一個 Big5 編碼（非 UTF-8）檔名「中文.txt」，用於驗證 ADR-14；data-link 為指向 data 的 symlink。
FROM alpine:3.22.2

RUN apk add --no-cache openssh-server openssh-sftp-server \
    && adduser -D -s /bin/sh tester \
    && passwd -u tester \
    && mkdir -p /home/tester/data /home/tester/upload \
    && printf '# 測試檔\n\nhello from docker sshd\n' > /home/tester/data/hello.md \
    && head -c 1048576 /dev/urandom > /home/tester/data/random-1m.bin \
    && printf 'big5 name\n' > "/home/tester/data/$(printf '\244\244\244\345').txt" \
    && ln -s data /home/tester/data-link \
    && mkdir -p /opt/many && cd /opt/many \
    && i=1; while [ $i -le 10000 ]; do : > "file-$i.txt"; i=$((i+1)); done; cd / \
    && chown -R tester:tester /home/tester

# Phase 6：空目錄、無權限目錄、失效或循環的連結、255 bytes 及無法解碼的檔名。
RUN cd /opt && mkdir edge-cases && cd edge-cases \
    && mkdir empty denied && chmod 000 denied \
    && printf 'linked content\n' > body.txt \
    && ln -s body.txt file-link && ln -s empty dir-link \
    && ln -s missing broken-link && ln -s loop-link loop-link \
    && printf 'long name\n' > "$(printf '%0251d' 0).txt" \
    && touch "bad-$(printf '\377').txt" "bad-$(printf '\376').txt" "bad-�.txt"

COPY sshd_config /etc/ssh/sshd_config
# 測試金鑰在 build 時複製進映像（OrbStack 對 ~/Documents 的 bind mount 會受 macOS 隱私權限制而卡住）
COPY keys/server/ /etc/ssh/keys/
RUN chmod 600 /etc/ssh/keys/ssh_host_ed25519_key && chmod 644 /etc/ssh/keys/authorized_keys

EXPOSE 22
CMD ["/usr/sbin/sshd", "-D", "-e"]
